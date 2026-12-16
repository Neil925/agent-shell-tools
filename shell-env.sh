# shell-env.sh — source this to get ast, sshq, pct, qm, push and pull on PATH.
#
#   . /path/to/agent-shell-tools/shell-env.sh
#
# Normally unnecessary: setup.sh symlinks the commands into ~/.local/bin,
# which is already on PATH. Use this for a shell that does not have them, or for
# a one-off session where you do not want to install anything.
#
# PATH is APPENDED, not prepended. On a real Proxmox host that keeps the genuine
# /usr/sbin/pct and /usr/sbin/qm ahead of these wrappers, so the wrappers can
# never shadow them.

# shellcheck shell=bash disable=SC1090,SC2154

# shellcheck disable=SC1007
_tools=$(CDPATH= cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)

case ":$PATH:" in
    *":$_tools/bin:"*) ;;
    *) PATH=$PATH:$_tools/bin ;;
esac
export PATH

if [ -f "$_tools/agent-shell-tools.conf" ]; then
    . "$_tools/agent-shell-tools.conf"
elif [ -f "$_tools/agent-shell-tools.conf.example" ]; then
    . "$_tools/agent-shell-tools.conf.example"
fi

# Export every target pair so a plain `ssh -S "$SOCK_pve" -O check "$HOST_pve"`
# works in this shell too.
export DEFAULT_TARGET
for _v in "${!HOST_@}" "${!SOCK_@}"; do
    export "${_v?}"
done
export AST_TARGET=${AST_TARGET:-$DEFAULT_TARGET}

unset _tools _v
