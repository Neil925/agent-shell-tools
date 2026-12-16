# lib/modules/ast.sh — one persistent shell session; run commands inside it.
#
#   ast up [-H <target>]          start the session (target `local` = this box)
#   ast down                      end it
#   ast 'cmd'                     run cmd IN the session — state (cd, env) persists
#   ast --timeout 120 'make'      run with a longer leash (default 30s)
#   ast status                    is it up, on what, doing what
#   ast attach                    humans only: watch or take over the pane
#
# The whole point: `ast 'whoami' | grep -o neil` behaves exactly like the
# local pipeline. stdout, stderr, stdin and the exit code round-trip faithfully,
# and the agent's command line stays short and permission-shaped: the scanner
# sees `ast 'whoami'` and `grep -o neil` as two resources, same as local.
#
# How: a tmux session is a STATEFUL EXECUTOR only — command output never
# travels through the pane. Each call runs, inside the session's shell,
#     cmd > wd/nonce.out 2> wd/nonce.err < wd/nonce.in ; rc=$?
# written atomically to wd/nonce.rc, and the wrapper fetches the files over the
# control socket (locally in local mode). No pane scraping, no prompt parsing,
# no scrollback limit. The pane exists so a human can `ast attach` and watch.
#
# The payload is always wrapped as a brace group with the protocol on its OWN
# line: `{ payload\n} > out 2> err ...` — so a '#' comment inside the payload
# cannot swallow the redirections, and multi-line payloads stay captured.
# (Known edge: a payload line that is a bare `}` ends the group early; the
# permission grammar forbids newlines anyway.)
#
# Exit codes: payload status passed through; 2 usage (incl. payloads ending in
# '&', '|' or '\' — they would break the protocol line); 3 tmux missing; 90 no
# live master socket (remote targets); 91 session down or never started;
# 124 timeout (after Ctrl-C is sent to it).
#
# This module is ERGONOMICS, not enforcement. The session runs whatever it is
# given; safety is the permission hook's payload grammar plus far-side RBAC.
# A bare `tmux` must stay non-allowed so `ast` remains the only door.
#
# AST_STATE_FILE overrides the session state file (used by the test suite).

# shellcheck shell=bash disable=SC2154

_ast_session=ast
_ast_state=${AST_STATE_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-shell-tools/session}

ast_usage() {
    printf "usage: ast up [-H <target>]\n       ast down | status | attach\n       ast [--timeout <s>] '<command>'   (state persists between calls)\n" >&2
}

_ast_need_tmux() {
    command -v tmux >/dev/null 2>&1 || {
        printf 'ast: tmux is not installed; the session needs it\n' >&2
        exit 3
    }
}

_ast_alive() { tmux has-session -t "$_ast_session" 2>/dev/null; }

_ast_state_get() {
    [ -f "$_ast_state" ] || return 1
    sed -n "s/^$1=//p" "$_ast_state" | head -n1
}

_ast_state_write() { # target mode host sock wd
    install -d -- "$(dirname -- "$_ast_state")"
    {
        printf 'target=%s\nmode=%s\nhost=%s\nsock=%s\nwd=%s\nstarted=%s\n' \
            "$1" "$2" "$3" "$4" "$5" "$(date '+%Y-%m-%d %H:%M:%S')"
    } >"$_ast_state"
}

# Read a file from the session's world: direct in local mode, over the
# master socket otherwise. Missing file prints nothing, fails soft (polling).
_ast_cat() { # $1=path $2=mode
    if [ "$2" = local ]; then
        cat -- "$1" 2>/dev/null || true
    else
        sock_ssh "[ -f $(rq "$1") ] && cat $(rq "$1")" 2>/dev/null || true
    fi
}

_ast_rm() { # $1=mode, rest: paths
    local mode=$1 p q=""
    shift
    if [ "$mode" = local ]; then
        rm -f -- "$@" 2>/dev/null || true
    else
        for p in "$@"; do q="$q $(rq "$p")"; done
        sock_ssh "rm -f$q" 2>/dev/null || true
    fi
}

_ast_down() {
    _ast_need_tmux
    if _ast_alive; then
        tmux kill-session -t "$_ast_session" 2>/dev/null || true
        printf 'ast: session ended\n'
    else
        printf 'ast: no session running\n'
    fi
    rm -f "$_ast_state"
}

_ast_up() {
    _ast_need_tmux
    local t=${_opt_target:-${AST_TARGET:-$DEFAULT_TARGET}}
    case $t in
        ''|*[!A-Za-z0-9_]*)
            printf 'ast: bad target name: %s\n' "$t" >&2
            exit 2 ;;
    esac
    if [ -f "$_ast_state" ] && _ast_alive; then
        local cur
        cur=$(_ast_state_get target) || cur=""
        if [ "$cur" = "$t" ]; then
            printf 'ast: already up on %s (see: ast status)\n' "$t"
            exit 0
        fi
        printf 'ast: session is busy on target %s; run: ast down\n' "$cur" >&2
        exit 2
    fi
    local mode="" host="" sock="" wd="" home
    if [ "$t" = local ]; then
        mode=local
        wd=${TMPDIR:-/tmp}/agent-shell-tools-$(id -u)
        install -d -m 700 -- "$wd"
        tmux new-session -d -x 200 -y 50 -c "$HOME" -s "$_ast_session" -- \
            bash --norc --noprofile
    else
        resolve_target "$t"
        require_master
        mode=remote host=$TARGET_HOST sock=$TARGET_SOCK
        home=$(sock_ssh 'printf %s "$HOME"')
        if [ -z "$home" ]; then
            printf 'ast: could not resolve $HOME on the target\n' >&2
            exit 1
        fi
        wd=$home/.ast-tmp
        sock_ssh "install -d -m 700 -- $(rq "$wd")"
        tmux new-session -d -x 200 -y 50 -s "$_ast_session" -- \
            ssh -tt -S "$TARGET_SOCK" -o BatchMode=yes "$TARGET_HOST" bash --norc --noprofile
    fi
    _ast_state_write "$t" "$mode" "$host" "$sock" "$wd"
    # Make a real pane human-watchable: no echo of typed text, fresh files
    # private. Both are no-ops in the offline stub (no pty there).
    tmux send-keys -t "$_ast_session" -l ' umask 077; stty -echo 2>/dev/null'
    tmux send-keys -t "$_ast_session" Enter
    local probe_rc=0
    ( _ast_run 'true' 10 ) || probe_rc=$?
    if [ "$probe_rc" -ne 0 ]; then
        tmux kill-session -t "$_ast_session" 2>/dev/null || true
        rm -f "$_ast_state"
        printf 'ast: session started but failed its readiness probe (rc %s)\n' "$probe_rc" >&2
        exit 1
    fi
    printf 'ast: session up on %s (%s)\n' "$t" "$mode"
}

_ast_status() {
    if [ ! -f "$_ast_state" ]; then
        printf 'ast: no session recorded (start one: ast up)\n'
        exit 1
    fi
    local t mode host wd started sock cwd alive=no
    t=$(_ast_state_get target); mode=$(_ast_state_get mode)
    host=$(_ast_state_get host); wd=$(_ast_state_get wd)
    started=$(_ast_state_get started); sock=$(_ast_state_get sock)
    if command -v tmux >/dev/null 2>&1 && _ast_alive; then alive=yes; fi
    cwd=$(tmux display-message -p -t "$_ast_session" '#{pane_current_path}' 2>/dev/null || true)
    printf 'target=%s mode=%s alive=%s\n' "${t:-?}" "${mode:-?}" "$alive"
    if [ -n "$host" ]; then printf 'host=%s\n' "$host"; fi
    if [ -n "$cwd" ]; then printf 'cwd=%s\n' "$cwd"; fi
    printf 'workdir=%s started=%s\n' "$wd" "$started"
    if [ "${mode:-}" = remote ] && [ "$alive" = yes ] && [ -n "$sock" ]; then
        if ! ssh -S "$sock" -O check "$host" 2>/dev/null; then
            printf 'warning: master socket for %s is not live (ast will exit 90)\n' "${t:-?}"
        fi
    fi
    [ "$alive" = yes ]
}

_ast_attach() {
    _ast_need_tmux
    _ast_alive || { printf 'ast: no session running (start one: ast up)\n' >&2; exit 91; }
    exec tmux attach -t "$_ast_session"
}

_ast_run() { # $1=payload $2=timeout-seconds — needs a live session + state
    local payload=$1 timeout=$2 mode wd n rc="" ticks waited=0 redirect="" line
    [ -n "$payload" ] || { ast_usage; exit 2; }
    [ -n "$timeout" ] || timeout=30
    while [[ $payload == *[[:space:]] ]]; do payload=${payload%?}; done
    [ -n "$payload" ] || { ast_usage; exit 2; }
    # Trailing operators would break the brace group: '&' backgrounds the job
    # (the rc marker would be written before the job finishes), '|' and '\'
    # leave the parser mid-statement and the marker line never runs.
    case $payload in
        *'&') printf "ast: payload must not end in & (background jobs have no session)\n" >&2; exit 2 ;;
        *'|') printf "ast: payload must not end in | (dangling pipe)\n" >&2; exit 2 ;;
        *\\) printf 'ast: payload must not end with a line continuation\n' >&2; exit 2 ;;
    esac
    mode=$(_ast_state_get mode) || { printf 'ast: no session running (start one: ast up)\n' >&2; exit 91; }
    wd=$(_ast_state_get wd)
    _ast_alive || {
        printf 'ast: session is gone; a human may need to reopen the socket, then: ast up\n' >&2
        exit 91
    }
    if [ "$mode" != local ]; then
        # sock_ssh/require_master need TARGET_HOST/TARGET_SOCK: rebuild them
        # from the recorded target (resolve_target reads the same conf pairs).
        resolve_target "$(_ast_state_get target)"
        require_master
    fi

    n=a$$-$RANDOM
    if [ ! -t 0 ]; then
        redirect=" < $(rq "$wd/$n.in")"
        if [ "$mode" = local ]; then
            cat >"$wd/$n.in"
        else
            sock_ssh "cat >$(rq "$wd/$n.in")"
        fi
    else
        redirect=' < /dev/null'
    fi

    # The EXIT trap is the protocol's safety net: if the payload runs `exit`
    # (which ends the session), the trap still writes the rc marker, so the
    # wrapper reports the payload's code faithfully; the NEXT call then says
    # 91 (session gone) — honest, not a hang.
    local trapcmd rcf
    rcf=$(rq "$wd/$n.rc")
    trapcmd="printf '%s' \"\$?\" > ${rcf}.tmp; mv ${rcf}.tmp ${rcf}"
    # Brace group + protocol on its own second line: a '#' anywhere in the
    # payload cannot comment the protocol out, and multi-line payloads keep
    # all their output inside the redirects.
    line=" { trap $(rq "$trapcmd") EXIT; $payload
} > $(rq "$wd/$n.out") 2> $(rq "$wd/$n.err")$redirect; __ast_rc=\$?; printf '%s' \"\$__ast_rc\" > $(rq "$wd/$n.rc.tmp"); mv $(rq "$wd/$n.rc.tmp") $(rq "$wd/$n.rc")"
    tmux send-keys -t "$_ast_session" -l "$line"
    tmux send-keys -t "$_ast_session" Enter

    ticks=$((timeout * 5))
    while :; do
        rc=$(_ast_cat "$wd/$n.rc" "$mode")
        case $rc in ''|*[!0-9]*) : ;; *) break ;; esac
        if [ "$waited" -ge "$ticks" ]; then
            tmux send-keys -t "$_ast_session" C-c
            _ast_rm "$mode" "$wd/$n.out" "$wd/$n.err" "$wd/$n.in" "$wd/$n.rc" "$wd/$n.rc.tmp"
            printf 'ast: no result after %ss; sent Ctrl-C to the session\n' "$timeout" >&2
            exit 124
        fi
        waited=$((waited + 1))
        sleep 0.2
    done

    _ast_cat "$wd/$n.out" "$mode"
    _ast_cat "$wd/$n.err" "$mode" >&2
    _ast_rm "$mode" "$wd/$n.out" "$wd/$n.err" "$wd/$n.in" "$wd/$n.rc"
    exit "$rc"
}

ast_main() {
    [ $# -ge 1 ] || { ast_usage; exit 2; }
    local timeout="" argv=()
    while [ $# -gt 0 ]; do
        case $1 in
            --timeout)
                [ $# -ge 2 ] || { ast_usage; exit 2; }
                timeout=${2:-}
                case $timeout in ''|*[!0-9]*)
                    printf 'ast: --timeout wants whole seconds\n' >&2
                    exit 2 ;;
                esac
                shift 2 ;;
            *) argv+=("$1"); shift ;;
        esac
    done
    parse_pre_opts "${argv[@]}"
    set -- "${_ast_argv[@]}"
    [ $# -ge 1 ] || { ast_usage; exit 2; }
    case $1 in
        up)
            shift
            # `ast up [-H t]` and `ast -H t up` both work: leading flags were
            # already taken by parse_pre_opts; these are the trailing ones.
            while [ $# -gt 0 ]; do
                case $1 in
                    -H)
                        [ $# -ge 2 ] || { ast_usage; exit 2; }
                        _opt_target=${2:-}
                        shift 2 ;;
                    *) ast_usage; exit 2 ;;
                esac
            done
            _ast_up ;;
        down)   [ $# -eq 1 ] || { ast_usage; exit 2; }; _ast_down ;;
        status) [ $# -eq 1 ] || { ast_usage; exit 2; }; _ast_status ;;
        attach) [ $# -eq 1 ] || { ast_usage; exit 2; }; _ast_attach ;;
        *)
            # One quoted payload = one argument. Dispatch on verbs is exact-match,
            # so a command literally named "up" is spelled ' ast' (leading space).
            [ $# -eq 1 ] || {
                printf "ast: the command is ONE quoted argument, not separate words\n" >&2
                exit 2
            }
            _ast_run "$1" "${timeout:-30}" ;;
    esac
}
