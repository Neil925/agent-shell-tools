# lib/modules/pct.sh — run commands inside LXC containers on a Proxmox host.
#
#   pct [-H pve] 103 'ls -l /root'
#   pct [-H pve] 100 'cd /root/app && docker compose up -d'
#
# Wraps `pct exec <vmid> -- sh -c '<command>'`, which changes two things about
# the raw Proxmox command:
#
#   1. `--` is always present, so a flag meant for the container's command is
#      never parsed by pct itself.
#   2. The command runs in a shell INSIDE the guest, so pipes, redirections and
#      globs apply there. `pct exec 103 -- printf x > /root/f` writes on the
#      host; `pct 103 'printf x > /root/f'` writes in the container.
#
# This is NOT Proxmox's pct. It refuses anything whose first argument is not a
# numeric VMID, so `pct list` on a real Proxmox host is never quietly hijacked:
# there, the real binary also wins, because setup.sh keeps this dir at the
# END of PATH.
#
# bin/push and bin/pull reuse the transports below (pct_push_stream,
# pct_pull_size, pct_pull_cat).

# shellcheck shell=bash disable=SC2154

pct_usage() {
    printf "usage: pct [-H <target>] <vmid> '<command>'    e.g.  pct 103 'ls -l /root'\n" >&2
    printf 'the first argument must be a numeric VMID; this is agent-shell-tools, not Proxmox pct\n' >&2
}

# --- transports (container side) ---------------------------------------------

pct_sh() {  # vmid, command — runs the command in a shell inside the container
    sock_ssh "pct exec $1 -- sh -c $(rq "$2")"
}

pct_push_stream() {  # vmid remote_path mode — stdin carries the bytes
    local vmid=$1 remote_path=$2 mode=$3 dir
    dir=$(dirname -- "$remote_path")
    local remote_cmd
    remote_cmd=$(cat <<EOF
set -eu
mkdir -p -- $(rq "$dir")
tmp=\$(mktemp /tmp/push.XXXXXX)
trap 'rm -f "\$tmp"' EXIT
cat > "\$tmp"
install -m $mode "\$tmp" $(rq "$remote_path")
stat -c 'remote: mode=%a bytes=%s path=%n' $(rq "$remote_path")
EOF
)
    sock_ssh "pct exec $vmid -- sh -c $(rq "$remote_cmd")"
}

pct_pull_size() {  # vmid remote_path — prints the remote byte count
    sock_ssh "pct exec $1 -- sh -c $(rq "stat -c %s $(rq "$2")")"
}

pct_pull_cat() {  # vmid remote_path — streams the remote file to stdout
    sock_ssh "pct exec $1 -- sh -c $(rq "cat -- $(rq "$2")")"
}

# --- entry --------------------------------------------------------------------

pct_main() {
    parse_pre_opts "$@"
    set -- "${_ast_argv[@]}"
    vmid=${1:-}
    case $vmid in
        ''|*[!0-9]*) pct_usage; exit 2 ;;
    esac
    [ $# -ge 2 ] || { printf 'pct: no command given\n' >&2; exit 2; }
    resolve_target "$_opt_target"
    shift
    require_master
    pct_sh "$vmid" "$*"
}
