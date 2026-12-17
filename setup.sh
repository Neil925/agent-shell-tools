#!/usr/bin/env bash
# setup.sh — make agent-shell-tools usable from any shell on this machine.
#
#   ./setup.sh [--ssh-config]
#
# Does five things, all idempotent: creates the socket directory, writes a
# per-machine agent-shell-tools.conf if one is missing, symlinks bin/* into
# ~/.local/bin, adds one source line to ~/.bashrc, and — only with --ssh-config —
# appends a marked block to ~/.ssh/config so a bare `ssh <host>` reuses the
# control socket a human opened.
#
# It never opens a connection and never installs anything system-wide.
set -euo pipefail

# shellcheck disable=SC1007
here=$(CDPATH= cd -- "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")" && pwd)

ssh_config_wanted=""
for arg in "$@"; do
    case $arg in
        --ssh-config) ssh_config_wanted=1 ;;
        *) printf 'setup.sh: unknown option %s (usage: setup.sh [--ssh-config])\n' "$arg" >&2; exit 2 ;;
    esac
done

bindir=$HOME/.local/bin
sockdir=$HOME/.ssh/sockets

install -d -m 700 "$sockdir"
echo "socket dir   $sockdir"

install -d "$bindir"
for cmd in ast sshq pct qm push pull; do
    ln -sfn "$here/bin/$cmd" "$bindir/$cmd"
    echo "linked       $bindir/$cmd"
done

# Also link /usr/local/bin when writable: non-login service shells (systemd
# user services, containers) often lack ~/.local/bin on PATH, and permission
# prompts show the command exactly as invoked, so the bare name should resolve
# everywhere. It also keeps human approval prompts short ("ast 'uptime'")
# instead of full paths.
if [ -w /usr/local/bin ]; then
    for cmd in ast sshq pct qm push pull; do
        ln -sfn "$here/bin/$cmd" /usr/local/bin/$cmd
    done
    echo "linked       /usr/local/bin/<cmds>"
fi

if [ ! -f "$here/agent-shell-tools.conf" ]; then
    install -m 600 "$here/agent-shell-tools.conf.example" "$here/agent-shell-tools.conf"
    echo "config       EDIT THIS BEFORE USE: $here/agent-shell-tools.conf"
else
    echo "config       kept: $here/agent-shell-tools.conf"
fi

install -d "$here/stage"
echo "stage dir    $here/stage (gitignored)"

marker='# agent-shell-tools (added by setup.sh)'
rc=$HOME/.bashrc
if [ -f "$rc" ] && grep -qF "$marker" "$rc"; then
    echo "bashrc       already sourced"
else
    {
        printf '\n%s\n' "$marker"
        printf '. "%s/shell-env.sh"\n' "$here"
    } >> "$rc"
    echo "bashrc       sourced from $rc"
fi

. "$here/agent-shell-tools.conf" 2>/dev/null || . "$here/agent-shell-tools.conf.example"

if [ -n "$ssh_config_wanted" ]; then
    # A bare `ssh <host>` reuses a master a human opened. ControlMaster auto is
    # deliberately absent: with it, a client can silently open a NEW master and
    # sit on a password prompt nobody is watching.
    begin='# >>> agent-shell-tools >>>'
    end='# <<< agent-shell-tools <<<'
    sshrc=$HOME/.ssh/config
    install -d -m 700 "$HOME/.ssh"
    if [ -f "$sshrc" ]; then
        tmp=$(mktemp)
        awk -v b="$begin" -v e="$end" \
            'index($0,b)==1{skip=1} !skip{print} index($0,e)==1{skip=0}' \
            "$sshrc" > "$tmp"
        cat "$tmp" > "$sshrc"
        rm -f "$tmp"
    fi
    {
        printf '\n%s\n' "$begin"
        printf '# agent-shell-tools: reuse the control socket a human opened.\n'
        printf '# ControlMaster auto stays OFF on purpose — ssh may then only\n'
        printf '# join an existing master, never open one and prompt.\n'
        for var in "${!HOST_@}"; do
            t=${var#HOST_}
            hv=${!var}
            sockvar=SOCK_$t
            sock=${!sockvar:-}
            [ -n "$sock" ] || continue
            printf 'Host %s\n' "${hv#*@}"
            printf '    ControlPath %s\n' "${sock/#$HOME/\~}"
        done
        printf '%s\n' "$end"
    } >> "$sshrc"
    echo "ssh config   managed block refreshed in $sshrc"
fi

echo
echo "next: edit agent-shell-tools.conf, then open each control socket yourself —"
for var in "${!HOST_@}"; do
    t=${var#HOST_}
    hv=${!var}
    sockvar=SOCK_$t
    sock=${!sockvar:-}
    [ -n "$sock" ] || continue
    printf '  ssh -M -S %s -fN %s\n' "$sock" "$hv"
done
printf 'then smoke test:  sshq %s  ->  pct 103 %s\n' "'pct list'" "'id'"
