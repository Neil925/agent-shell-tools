# lib/modules/sshq.sh — run a command on the target host itself.
#
#   sshq [-H pve] 'pct list'
#   sshq [-H pve] 'pvesh get /version'
#   sshq [-H home] 'uptime'
#
# Whatever you write runs in a shell on the HOST. To work inside a container
# use pct(1), and inside a VM qm(1) — those also put your pipes and
# redirections inside the guest.
#
# The one host-side command that is not Proxmox-specific: it works against any
# SSH target reachable through a control socket a human opened.

# shellcheck shell=bash disable=SC2154

sshq_usage() {
    printf "usage: sshq [-H <target>] <command>\n" >&2
}

sshq_main() {
    parse_pre_opts "$@"
    set -- "${_ast_argv[@]}"
    [ $# -ge 1 ] || { sshq_usage; exit 2; }
    resolve_target "$_opt_target"
    require_master
    sock_ssh "$*"
}
