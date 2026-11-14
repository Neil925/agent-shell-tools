# lib/modules/push.sh — stream a file from here into a guest, byte for byte.
#
#   push [-H pve] <vmid> <local-file|-> <remote-path> [--mode 0600] [--ct|--vm]
#
#   push 103 stage/app.env /root/app/.env --mode 0600
#   push 100 stage/search.conf /etc/nginx/sites-available/search.conf
#   echo 'literal line' | push 103 - /root/ddns/notes
#   push 101 stage/app.env /etc/app/.env --mode 0600        # a full VM
#
# This exists because typing file contents into a terminal is lossy: bursts get
# truncated, first characters are eaten, trailing newlines vanish. Here the bytes
# travel on stdin instead of as keystrokes, so they cannot be mangled. No size
# limit, no quoting hazards, no heredoc.
#
# A numeric id may be a container or a VM. Unless --ct/--vm says otherwise,
# detect_guest_type asks the host which, then the pct or qm module does the
# transfer. Both stage through a temp file and land the file complete or not at
# all, and print only mode and byte counts — never contents.

# shellcheck shell=bash disable=SC2154

push_usage() {
    printf 'usage: push [-H <target>] <vmid> <local-file|-> <remote-path> [--mode 0600] [--ct|--vm]\n' >&2
    printf 'the first argument must be a numeric VMID (container or VM)\n' >&2
}

push_main() {
    load_module pct
    load_module qm

    parse_pre_opts "$@"
    set -- "${_ast_argv[@]}"

    vmid=${1:-}
    case $vmid in
        ''|*[!0-9]*) push_usage; exit 2 ;;
    esac
    [ $# -ge 3 ] || { printf 'push: need a local file and a remote path\n' >&2; exit 2; }
    local_path=$2
    remote_path=$3
    shift 3

    mode=0600
    forced_type=$_opt_guesttype
    while [ $# -gt 0 ]; do
        case $1 in
            --mode) mode=${2:-}; shift 2 ;;
            --ct)   forced_type=ct; shift ;;
            --vm)   forced_type=vm; shift ;;
            *)      printf 'push: unknown option %s\n' "$1" >&2; exit 2 ;;
        esac
    done
    case $mode in
        0[0-7][0-7][0-7]|[0-7][0-7][0-7]) ;;
        *) printf 'push: --mode wants an octal mode, e.g. 0600 or 0644\n' >&2; exit 2 ;;
    esac

    case $local_path in
        -) ;;
        *) [ -f "$local_path" ] || { printf 'push: no such local file: %s\n' "$local_path" >&2; exit 1; } ;;
    esac

    resolve_target "$_opt_target"
    require_master

    case $forced_type in
        ct|vm) _guest_type=$forced_type ;;
        *)     detect_guest_type "$vmid" ;;
    esac

    # the one line where bytes move: stdin travels the socket untouched
    if [ "$_guest_type" = ct ]; then
        if [ "$local_path" = - ]; then
            pct_push_stream "$vmid" "$remote_path" "$mode"
        else
            pct_push_stream "$vmid" "$remote_path" "$mode" < "$local_path"
        fi
    else
        if [ "$local_path" = - ]; then
            qm_push_stream "$vmid" "$remote_path" "$mode"
        else
            qm_push_stream "$vmid" "$remote_path" "$mode" < "$local_path"
        fi
    fi

    if [ "$local_path" != - ]; then
        printf 'local:  bytes=%s path=%s\n' "$(wc -c < "$local_path")" "$local_path"
    fi
    printf 'compare the two byte counts above, or verify with:\n'
    case $_guest_type in
        ct) echo_cmd=pct ;;
        vm) echo_cmd=qm ;;
    esac
    printf "  %s %s 'md5sum %s'\n" "$echo_cmd" "$vmid" "$remote_path"
}
