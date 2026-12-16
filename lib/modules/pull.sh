# lib/modules/pull.sh — stream a file out of a guest to here, byte for byte.
#
#   pull [-H pve] <vmid> <remote-path> [local-path] [--ct|--vm]
#
#   pull 100 /etc/nginx/sites-available/somehost.conf stage/somehost.conf
#   pull 103 /root/app/core-config/settings.yml
#   pull 101 /etc/app/settings.yml                      # a full VM
#
# With no local path the file lands in ./stage/<basename>, which
# agent-shell-tools creates and gitignores.
#
# This is how a big remote file gets read properly: the panel can only show you
# a screenful at a time and re-shows its whole scrollback on every read. Pull the
# file and open it with a real reader instead.
#
# The remote size is measured before and compared to the local size after, so a
# truncated transfer is visible rather than silent. Contents are never printed.
# For VMs the bytes ride inside the guest agent's JSON answer, which truncates
# at a hard cap; the size comparison catches that (exit 1) rather than leaving
# you with a silently short file. Very large files: split them, or stage to the
# host with sshq first and move them from there.

# shellcheck shell=bash disable=SC2154

pull_usage() {
    printf 'usage: pull [-H <target>] <vmid> <remote-path> [local-path] [--ct|--vm]\n' >&2
    printf 'the first argument must be a numeric VMID (container or VM)\n' >&2
}

pull_main() {
    load_module pct
    load_module qm

    parse_pre_opts "$@"
    set -- "${_ast_argv[@]}"

    vmid=${1:-}
    case $vmid in
        ''|*[!0-9]*) pull_usage; exit 2 ;;
    esac
    [ $# -ge 2 ] || { printf 'pull: no remote path given\n' >&2; exit 2; }
    remote_path=$2
    shift 2

    local_path=""
    forced_type=$_opt_guesttype
    while [ $# -gt 0 ]; do
        case $1 in
            --ct) forced_type=ct; shift ;;
            --vm) forced_type=vm; shift ;;
            -*)   printf 'pull: unknown option %s\n' "$1" >&2; exit 2 ;;
            *)
                [ -z "$local_path" ] || { pull_usage; exit 2; }
                local_path=$1
                shift ;;
        esac
    done
    if [ -z "$local_path" ]; then
        mkdir -p "$here/stage"
        local_path="$here/stage/$(basename -- "$remote_path")"
    fi

    resolve_target "$_opt_target"
    require_master

    case $forced_type in
        ct|vm) _guest_type=$forced_type ;;
        *)     detect_guest_type "$vmid" ;;
    esac

    # transport chosen per guest kind; the size compare below is shared
    mkdir -p -- "$(dirname -- "$local_path")"
    if [ "$_guest_type" = ct ]; then
        remote_size=$(pct_pull_size "$vmid" "$remote_path")
        pct_pull_cat "$vmid" "$remote_path" > "$local_path"
    else
        remote_size=$(qm_pull_size "$vmid" "$remote_path")
        qm_pull_cat "$vmid" "$remote_path" > "$local_path"
    fi

    local_size=$(wc -c < "$local_path")
    printf 'remote: bytes=%s path=%s\n' "$remote_size" "$remote_path"
    printf 'local:  bytes=%s path=%s\n' "$local_size" "$local_path"
    if [ "$remote_size" != "$local_size" ]; then
        printf 'pull: SIZE MISMATCH — the transfer did not complete\n' >&2
        exit 1
    fi
}
