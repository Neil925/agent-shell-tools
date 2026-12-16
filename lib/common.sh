# lib/common.sh — the core shared by every command in bin/.
# Sourced, never run directly.
#
# Resolves the repo even when the caller reached us through a symlink in
# ~/.local/bin, loads agent-shell-tools.conf, resolves the target (host + socket
# pair), and defines the ONLY places that talk to a host. Modules in
# lib/modules/ build commands on top of these; nothing else opens a socket.

# shellcheck shell=bash disable=SC1090

# shellcheck disable=SC1007
_libdir=$(CDPATH= cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)
here=$(dirname "$_libdir")

die() {
    printf '%s: %s\n' "${0##*/}" "$*" >&2
    exit 1
}

# Config precedence: environment > agent-shell-tools.conf > agent-shell-tools.conf.example.
# Both conf files assign as ${VAR:-default}, so an exported variable still wins.
_conf=""
if [ -f "$here/agent-shell-tools.conf" ]; then
    _conf="$here/agent-shell-tools.conf"
elif [ -f "$here/agent-shell-tools.conf.example" ]; then
    _conf="$here/agent-shell-tools.conf.example"
    printf '%s: using the example target; copy agent-shell-tools.conf.example to agent-shell-tools.conf\n' "${0##*/}" >&2
fi
if [ -n "$_conf" ]; then . "$_conf"; fi

: "${DEFAULT_TARGET:?DEFAULT_TARGET is unset: copy agent-shell-tools.conf.example to agent-shell-tools.conf}"

# A module is lib/modules/<name>.sh defining <name>_main (plus transports other
# modules may reuse). bin/<name> is always: load common, load_module, call main.
# Adding a command = one module file + one thin bin entry. See docs/modules.md.
load_module() {
    [ -f "$here/lib/modules/$1.sh" ] || die "no module: $1"
    . "$here/lib/modules/$1.sh"
}

# Consume leading option flags, in any order, stopping at the first positional:
# -H <target>, --ct, --vm. Sets _opt_target and _opt_guesttype (empty when not
# given) and _ast_argv to the remaining arguments; the caller restores them:
#     parse_pre_opts "$@"; set -- "${_ast_argv[@]}"
_opt_target="" _opt_guesttype="" _ast_argv=()
parse_pre_opts() {
    _opt_target=""
    _opt_guesttype=""
    _ast_argv=("$@")
    while [ ${#_ast_argv[@]} -gt 0 ]; do
        case ${_ast_argv[0]} in
            -H)
                if [ ${#_ast_argv[@]} -lt 2 ] || [ -z "${_ast_argv[1]}" ]; then
                    printf "usage: %s [-H <target>] ...\n" "${0##*/}" >&2
                    exit 2
                fi
                _opt_target=${_ast_argv[1]}
                _ast_argv=("${_ast_argv[@]:2}") ;;
            --ct) _opt_guesttype=ct; _ast_argv=("${_ast_argv[@]:1}") ;;
            --vm) _opt_guesttype=vm; _ast_argv=("${_ast_argv[@]:1}") ;;
            *)  break ;;
        esac
    done
}

# Resolve a target name (from -H, else $AST_TARGET, else $DEFAULT_TARGET) into
# TARGET_HOST and TARGET_SOCK. Names are restricted to word characters, which
# keeps the indirect expansion below safe whatever the caller typed.
resolve_target() {
    local t=${1:-${AST_TARGET:-$DEFAULT_TARGET}}
    case $t in
        ''|*[!A-Za-z0-9_]*)
            printf '%s: bad target name: %s\n' "${0##*/}" "$t" >&2
            exit 2 ;;
    esac
    local v=HOST_$t w=SOCK_$t
    TARGET_HOST=${!v:-}
    TARGET_SOCK=${!w:-}
    if [ -z "$TARGET_HOST" ] || [ -z "$TARGET_SOCK" ]; then
        printf '%s: no target %s: define HOST_%s and SOCK_%s in agent-shell-tools.conf\n' \
            "${0##*/}" "$t" "$t" "$t" >&2
        exit 2
    fi
    TARGET=$t
}

# The socket the human opens. Never opened by these scripts.
open_hint() {
    printf 'open it first, as yourself:  ssh -M -S %s -fN %s\n' "$TARGET_SOCK" "$TARGET_HOST" >&2
}

# Fail closed: if the master is gone, stop. Without this ssh would silently
# open a NEW connection and sit waiting for a password nobody is watching.
require_master() {
    if ! ssh -S "$TARGET_SOCK" -O check "$TARGET_HOST" 2>/dev/null; then
        printf '%s: no live SSH master on %s\n' "${0##*/}" "$TARGET_SOCK" >&2
        open_hint
        exit 90
    fi
}

# One call to the host over the existing master. -T: no tty, so output is raw.
sock_ssh() {
    ssh -S "$TARGET_SOCK" -T -o BatchMode=yes -o ConnectTimeout=5 "$TARGET_HOST" "$@"
}

# Quote one string so it survives arrival in a remote sh unchanged.
rq() { printf '%q' "$1"; }

# Classify a numeric guest id on a Proxmox target: sets _guest_type to ct or vm,
# exits 1 if the id is neither. Skipped when the caller already passed --ct/--vm.
detect_guest_type() {
    local vmid=$1 probe
    case $vmid in
        ''|*[!0-9]*)
            printf '%s: the first argument must be a numeric VMID\n' "${0##*/}" >&2
            exit 2 ;;
    esac
    probe=$(sock_ssh "if pct status $vmid >/dev/null 2>&1; then echo ct; elif qm status $vmid >/dev/null 2>&1; then echo vm; else echo none; fi")
    case $probe in
        ct|vm) _guest_type=$probe ;;
        *)
            printf '%s: no guest %s on target %s: neither a container nor a VM\n' \
                "${0##*/}" "$vmid" "$TARGET" >&2
            exit 1 ;;
    esac
}
