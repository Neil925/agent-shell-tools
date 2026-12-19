# lib/modules/ast.sh — one persistent shell session; run commands inside it.
#
#   ast up [-H <target>]          start the session (target `local` = this box)
#   ast down                      end it
#   ast 'cmd'                     run cmd IN the session — state (cd, env) persists
#   ast --timeout 120 'make'      run with a longer leash (default 30s)
#   ast status                    is it up, on what, doing what
#   ast attach                    humans only: watch or take over the pane
#   ast in <ctid>                 run every later payload inside container <ctid>
#   ast su <user>                 ... as that user (sudo -iu)
#   ast ssh <target>              ... on another target's host
#   ast out                       leave one context;  ast contexts  show the stack
#
# Changing context: `ast in 100` then `ast 'cd /var/log'` then `ast 'pwd'` prints
# /var/log — inside container 100. What does NOT work is typing an interactive
# context change as a payload (`pct enter 100`, a bare `ssh host`, `sudo -iu`):
# the payload's stdin is a file, so an interactive child sees EOF and exits, and
# the protocol's rc marker lives on the SESSION host, whose filesystem a nested
# shell cannot reach. So context is one argv-level hop per frame — the shape
# `pct` and `sshq` already use — chained in front of every later payload, with
# that context's cwd saved inside the context itself. See "context frames" below.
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
# Residue: a payload that outruns its timeout writes its rc marker after the
# wrapper gave up and cleaned up, so one stale file can survive per abandoned
# run; `ast up` sweeps anything in the workdir older than 10 minutes.
#
# This module is ERGONOMICS, not enforcement. The session runs whatever it is
# given; safety is the permission hook's payload grammar plus far-side RBAC.
# A bare `tmux` must stay non-allowed so `ast` remains the only door.
#
# AST_STATE_FILE overrides the session state file (used by the test suite).

# shellcheck shell=bash disable=SC2154

_ast_session=ast
_ast_state=${AST_STATE_FILE:-${XDG_CONFIG_HOME:-$HOME/.config}/agent-shell-tools/session}
_ast_ctx=${_ast_state}.ctx

ast_usage() {
    printf "usage: ast up [-H <target>]\n       ast down | status | attach | contexts\n       ast in <ctid> | ast su <user> | ast ssh <target> | ast out\n       ast [--timeout <s>] '<command>'   (state persists between calls)\n" >&2
}

_ast_need_tmux() {
    command -v tmux >/dev/null 2>&1 || {
        printf 'ast: tmux is not installed; the session needs it\n' >&2
        exit 3
    }
}

# Live session, or an honest exit. Sets _ast_run_mode/_ast_run_wd for the
# caller; a remote target also needs its control master (fail closed, 90).
_ast_run_mode="" _ast_run_wd=""
_ast_need_session() {
    _ast_run_mode=$(_ast_state_get mode) || _ast_run_mode=""
    if [ -z "$_ast_run_mode" ]; then
        printf 'ast: no session running (start one: ast up)\n' >&2
        exit 91
    fi
    _ast_run_wd=$(_ast_state_get wd) || _ast_run_wd=""
    _ast_alive || {
        printf 'ast: session is gone; a human may need to reopen the socket, then: ast up\n' >&2
        exit 91
    }
    if [ "$_ast_run_mode" != local ]; then
        resolve_target "$(_ast_state_get target)"
        require_master
    fi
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
    rm -f "$_ast_ctx"
}

# ------------------------------------------ context frames (issue #12)
#
# A frame is one NON-INTERACTIVE hop recorded in the ctx file, one per line:
#
#   ct|<vmid>|          pct exec <vmid> --
#   su|<user>|          sudo -iu <user> --
#   ssh|<target>|<host>|<sock>   ssh -o BatchMode=yes <host>
#
# With a stack, every payload runs through the whole chain, reading the payload
# script from stdin, so the context survives between calls:
#
#   ast in 100; ast 'cd /var/log'; ast 'pwd'   # still the container, still /var/log
#
# An INTERACTIVE context change cannot work in this protocol, and that is the
# whole design point: the payload's stdin is a file (so an interactive child
# sees EOF and exits), and the rc marker lives on the SESSION host's filesystem
# (so a nested shell cannot write it). `pct enter`, a bare `ssh` and `sudo -iu`
# typed as payloads are therefore dead ends, and the frames are the supported
# way to change context: each hop is one argv-level executor, the same shape
# `pct` and `sshq` already use.
#
# Per-frame state (cwd) lives INSIDE the context, at $HOME/.ast/d<N>.state,
# written by the payload script itself — the session host cannot see into a
# container's filesystem, and no extra round trip is needed to keep cwd.

_ast_ctx_depth() {
    [ -f "$_ast_ctx" ] || { printf '0\n'; return; }
    local n
    n=$(grep -c '[^[:space:]]' "$_ast_ctx" 2>/dev/null || true)
    printf '%s\n' "${n:-0}"
}

_ast_ctx_show() { # one frame per line, human-readable
    [ -f "$_ast_ctx" ] || return 0
    local kind arg rest
    while IFS='|' read -r kind arg rest; do
        [ -n "$kind" ] || continue
        case $kind in
            ct)  printf 'ct:%s\n' "$arg" ;;
            su)  printf 'su:%s\n' "$arg" ;;
            ssh) printf 'ssh:%s\n' "$arg" ;;
        esac
    done <"$_ast_ctx"
}

# One frame line: kind|f1|f2|f3. Unused fields stay empty; the reader always
# gets four fields, so a missing socket can never shift into another slot.
_ast_ctx_push() { # kind arg [extra] [extra] — caller has validated every field
    [ -f "$_ast_state" ] || return 0
    printf '%s|%s|%s|%s\n' "$1" "${2:-}" "${3:-}" "${4:-}" >>"$_ast_ctx"
}

_ast_ctx_pop() { # drop the last frame; 0 = nothing was popped
    local n
    n=$(_ast_ctx_depth)
    [ "$n" -ge 1 ] || return 0
    if [ "$n" -eq 1 ]; then rm -f "$_ast_ctx"; else sed -i '$d' "$_ast_ctx"; fi
    printf '%s\n' "$n"
}

# Build the executor chain for the pane shell. $1 = innermost command,
# $2 = session mode (an ssh frame uses the control socket only when the socket
# is on the machine the pane runs on, i.e. a local session).
_ast_ctx_chain() {
    local cmd=$1 mode=${2:-remote} kind arg host sock line i
    local -a lines=()
    if [ -f "$_ast_ctx" ]; then
        while IFS= read -r line; do [ -n "$line" ] && lines+=("$line"); done <"$_ast_ctx"
    fi
    for ((i = ${#lines[@]} - 1; i >= 0; i--)); do
        IFS='|' read -r kind arg host sock <<<"${lines[i]}"
        case $kind in
            ct)  cmd="pct exec $arg -- $cmd" ;;
            su)  cmd="sudo -iu $arg -- $cmd" ;;
            ssh)
                if [ "$mode" = local ] && [ -n "$sock" ]; then
                    cmd="ssh -S $(rq "$sock") -T -o BatchMode=yes -o ConnectTimeout=5 $(rq "$host") $(rq "$cmd")"
                else
                    # From a remote session the control socket is not on this
                    # machine: the hop uses the session host's own ssh keys.
                    cmd="ssh -o BatchMode=yes -o ConnectTimeout=5 $(rq "$host") $(rq "$cmd")"
                fi ;;
        esac
    done
    printf '%s' "$cmd"
}

# The payload script, on stdout. Its own cwd state, saved on exit even when the
# payload calls `exit` (bash keeps the payload's status after an EXIT trap).
_ast_script() { # $1=depth — payload on stdin
    local depth=$1
    cat <<PRELUDE
_astd=\${HOME:-/tmp}/.ast
mkdir -p "\$_astd" 2>/dev/null
_asts="\$_astd/d${depth}.state"
{ . "\$_asts"; } 2>/dev/null
trap '{ printf "cd %q\\n" "\$PWD" >"\$_asts.t" 2>/dev/null && mv -f "\$_asts.t" "\$_asts" 2>/dev/null; }' EXIT
PRELUDE
    cat
}

# Prove a frame works when it is created, not on some later call: a wrong id, a
# missing sudo, an unreachable host fails here, and the frame is dropped again.
# `ast in 999` must fail loudly, not leave a context every later call dies in.
_ast_frame_probe() { # $1 = what the context now is
    local rc=0
    ( _ast_run true 15 ) </dev/null || rc=$?
    if [ "$rc" -ne 0 ]; then
        _ast_ctx_pop >/dev/null
        printf 'ast: %s is not usable (probe failed, exit %s); context unchanged\n' "$1" "$rc" >&2
        exit 1
    fi
    printf 'ast: context now %s\n' "$1"
}

_ast_frame_ct() { # ast in <vmid>
    local id=${1:-}
    case $id in
        ''|*[!0-9]*) printf 'ast: in wants a numeric container id:  ast in 103\n' >&2; exit 2 ;;
    esac
    _ast_need_session
    _ast_ctx_push ct "$id"
    _ast_frame_probe "container $id (every call runs via pct exec $id)"
}

_ast_frame_su() { # ast su <user>
    local u=${1:-}
    case $u in
        ''|*[!A-Za-z0-9._-]*) printf 'ast: su wants a plain username:  ast su deploy\n' >&2; exit 2 ;;
    esac
    _ast_need_session
    _ast_ctx_push su "$u"
    _ast_frame_probe "user $u (every call runs via sudo -iu $u)"
}

_ast_frame_ssh() { # ast ssh <target>
    local t=${1:-}
    case $t in
        ''|*[!A-Za-z0-9_]*) printf 'ast: bad target name: %s\n' "$t" >&2; exit 2 ;;
    esac
    _ast_need_session
    resolve_target "$t"
    # A local session's pane runs on this machine, so the human's control socket
    # is right there and fail-closed. A remote session's host has no such
    # socket: the hop then rides that host's own ssh keys, which is a different
    # trust path — say so instead of pretending it used the master.
    if [ "$_ast_run_mode" = local ]; then
        require_master
    else
        printf 'ast: the session runs on %s, so this hop uses that host'"'"'s own ssh keys — there is no control socket there\n' "$(_ast_state_get target)" >&2
    fi
    case $TARGET_HOST$TARGET_SOCK in
        *'|'*) printf 'ast: target %s has a | in its host or socket\n' "$t" >&2; exit 2 ;;
    esac
    _ast_ctx_push ssh "$t" "$TARGET_HOST" "$TARGET_SOCK"
    _ast_frame_probe "host $TARGET_HOST (target $t)"
}

_ast_frame_out() { # ast out
    local last="" kind arg rest label now
    if [ -f "$_ast_ctx" ]; then
        last=$(tail -n1 "$_ast_ctx" 2>/dev/null)
    fi
    if [ -z "$last" ]; then
        printf 'ast: no context to leave — payloads already run in the session shell\n' >&2
        exit 2
    fi
    IFS='|' read -r kind arg rest <<<"$last"
    case $kind in
        ct)  label="container $arg" ;;
        su)  label="user $arg" ;;
        ssh) label="host $arg" ;;
        *)   label="$kind" ;;
    esac
    _ast_ctx_pop >/dev/null
    now=$(_ast_ctx_show | tr '\n' ' ')
    if [ -z "$now" ]; then
        printf 'ast: left %s — back in the session shell\n' "$label"
    else
        printf 'ast: left %s — context now %s\n' "$label" "$now"
    fi
}

_ast_frame_list() { # ast contexts — one line, shaped like `ast status`
    local list
    list=$(_ast_ctx_show | tr '\n' ' ')
    list=${list% }
    if [ -z "$list" ]; then
        printf 'contexts=none (payloads run in the session shell)\n'
    else
        printf 'contexts=%s\n' "${list// / > }"
    fi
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
    rm -f "$_ast_state" "$_ast_ctx"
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
            # `up` means a clean slate: a re-up on a live session resets
            # session state, so stale frames go, same as a down/up cycle
            # (human-tests F8).
            local frames
            frames=$(grep -c '[^[:space:]]' "$_ast_ctx" 2>/dev/null || true)
            case $frames in
                ''|0) printf 'ast: already up on %s (see: ast status)\n' "$t" ;;
                *)
                    rm -f "$_ast_ctx"
                    printf 'ast: already up on %s — cleared %s context frame(s)\n' "$t" "$frames" ;;
            esac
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
    # A payload that outruns its timeout writes its rc marker AFTER the wrapper
    # gave up and cleaned up, so one stale file can survive per abandoned run.
    # Nothing else removes it: sweep anything old when a session is created.
    case $mode in
        local) find "$wd" -maxdepth 1 -type f -mmin +10 -delete 2>/dev/null || true ;;
        *) sock_ssh "find $(rq "$wd") -maxdepth 1 -type f -mmin +10 -delete" 2>/dev/null || true ;;
    esac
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
    local contexts
    contexts=$(_ast_ctx_show | tr '\n' ' ')
    contexts=${contexts% }
    if [ -n "$contexts" ]; then
        # Each context keeps its own cwd inside itself; `cwd=` above is the
        # session shell's, which a human sees in `ast attach`.
        printf 'contexts=%s\n' "${contexts// / > }"
    fi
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
    local payload=$1 timeout=$2 mode wd n rc="" ticks waited=0 line depth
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
    depth=$(_ast_ctx_depth)
    local _ast_stdin=""
    if [ ! -t 0 ]; then
        # The payload's own input, captured LOCALLY first: that is the only
        # place its presence can be tested. The remote path used to stage it
        # straight to $wd/$n.in and test that path with -s from here — but the
        # path is on the session host, so the test was always false and a
        # framed payload ran with empty stdin instead of refusing (F5 found
        # this live).
        _ast_stdin=$(mktemp "${TMPDIR:-/tmp}/ast-stdin.XXXXXX") || {
            printf 'ast: cannot create a temp file for stdin\n' >&2; exit 1; }
        cat >"$_ast_stdin"
        if [ "$depth" -gt 0 ] && [ -s "$_ast_stdin" ]; then
            rm -f "$_ast_stdin"
            printf 'ast: stdin data cannot reach a payload inside a context — stdin carries the payload there. Put the data in the command itself, or: ast out\n' >&2
            exit 2
        fi
        if [ "$depth" -eq 0 ]; then
            # No frame: stdin must ride along with the payload, faithfully.
            if [ "$mode" = local ]; then
                cat "$_ast_stdin" >"$wd/$n.in"
            else
                sock_ssh "cat >$(rq "$wd/$n.in")" <"$_ast_stdin"
            fi
        fi
        rm -f "$_ast_stdin"
    fi

    local body="" redirect="" script="$wd/$n.sh"
    if [ "$depth" -gt 0 ]; then
        # The script is written on the SESSION host and its bytes flow through
        # the chain into the innermost shell: no quoting per hop, and the
        # payload can still contain '#', quotes and newlines.
        if [ "$mode" = local ]; then
            _ast_script "$depth" <<<"$payload" >"$script"
        else
            _ast_script "$depth" <<<"$payload" | sock_ssh "cat >$(rq "$script")"
        fi
        redirect=" < $(rq "$script")"
        body=$(_ast_ctx_chain "bash -s" "$mode")
    elif [ ! -t 0 ]; then
        redirect=" < $(rq "$wd/$n.in")"
        body=$payload
    else
        redirect=' < /dev/null'
        body=$payload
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
    line=" { trap $(rq "$trapcmd") EXIT; $body
} > $(rq "$wd/$n.out") 2> $(rq "$wd/$n.err")$redirect; __ast_rc=\$?; printf '%s' \"\$__ast_rc\" > $(rq "$wd/$n.rc.tmp"); mv $(rq "$wd/$n.rc.tmp") $(rq "$wd/$n.rc")"
    tmux send-keys -t "$_ast_session" -l "$line"
    tmux send-keys -t "$_ast_session" Enter

    ticks=$((timeout * 5))
    while :; do
        rc=$(_ast_cat "$wd/$n.rc" "$mode")
        case $rc in ''|*[!0-9]*) : ;; *) break ;; esac
        if [ "$waited" -ge "$ticks" ]; then
            tmux send-keys -t "$_ast_session" C-c
            _ast_rm "$mode" "$wd/$n.out" "$wd/$n.err" "$wd/$n.in" "$wd/$n.rc" "$wd/$n.rc.tmp" "$script"
            printf 'ast: no result after %ss; sent Ctrl-C to the session\n' "$timeout" >&2
            exit 124
        fi
        waited=$((waited + 1))
        sleep 0.2
    done

    _ast_cat "$wd/$n.out" "$mode"
    _ast_cat "$wd/$n.err" "$mode" >&2
    _ast_rm "$mode" "$wd/$n.out" "$wd/$n.err" "$wd/$n.in" "$wd/$n.rc" "$script"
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
        in)       [ $# -eq 2 ] || { ast_usage; exit 2; }; _ast_frame_ct "${2:-}" ;;
        su)       [ $# -eq 2 ] || { ast_usage; exit 2; }; _ast_frame_su "${2:-}" ;;
        ssh)      [ $# -eq 2 ] || { ast_usage; exit 2; }; _ast_frame_ssh "${2:-}" ;;
        out)      [ $# -eq 1 ] || { ast_usage; exit 2; }; _ast_frame_out ;;
        contexts) [ $# -eq 1 ] || { ast_usage; exit 2; }; _ast_frame_list ;;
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
