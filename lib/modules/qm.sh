# lib/modules/qm.sh — run commands inside full VMs on a Proxmox host.
# shellcheck shell=bash disable=SC2154
#
#   qm [-H pve] 101 'apt update'
#   qm [-H pve] 101 'journalctl -b -p err | tail -20'
#
# This is the VM counterpart of pct, and it has a different shape, as the old
# pve-tools README promised: `qm terminal <vmid>` is an interactive console,
# which is outside this design (no tty, no typing). The headless path is
# `qm guest exec`, which runs a command through the QEMU guest agent:
#
#   * the VM config must have `agent=1` (Devices -> QEMU Guest Agent), and
#   * qemu-guest-agent must be running inside the guest.
#
# `qm guest exec` answers with one JSON object, not a raw stream, so the host
# end pipes it through a tiny perl filter (-MJSON::PP -MMIME::Base64: both are
# core modules, present on every PVE host) which streams out-data to stdout,
# err-data to stderr, and exits with the guest command's own exit code. Guest
# output is then indistinguishable from pct's. Cap to know: the guest agent
# truncates very large output (see the pull caveat in README).
#
# Like pct, this is NOT Proxmox's qm: it refuses anything whose first argument
# is not a numeric VMID, and setup.sh keeps this dir at the END of PATH, so
# `qm list` on a real Proxmox host reaches the real binary.
#
# bin/push and bin/pull reuse the transports below (qm_push_stream,
# qm_pull_size, qm_pull_cat); push/pull classify the guest first via
# detect_guest_type in lib/common.sh.

qm_usage() {
    printf "usage: qm [-H <target>] <vmid> '<command>'    e.g.  qm 101 'apt update'\n" >&2
    printf 'the first argument must be a numeric VMID; this is agent-shell-tools, not Proxmox qm\n' >&2
    printf 'requires the QEMU guest agent: agent=1 in the VM config, qemu-guest-agent running inside\n' >&2
}

# Perl filter, run on the HOST, decoding one qm guest exec JSON stream. Kept as
# a single-quoted local string so it can be shell-quoted wholesale (rq) into a
# remote command; it therefore contains no single quotes. Field-name variants
# (out-data / out_data / outdata) are all accepted across PVE versions.
_qm_decoder_pl='
my $in = do { local $/; <STDIN> };
my $j = (defined($in) && length($in)) ? eval { decode_json($in) } : undef;
if (!ref $j) {
    print STDERR "qm: qm guest exec returned no parseable JSON - is the guest running with the agent enabled (VM config agent=1, qemu-guest-agent installed)?\n";
    exit 1;
}
my $get = sub { my %h = %$j; for my $k (@_) { if (exists $h{$k}) { return $h{$k} } } return undef };
my $err = $get->("err-data", "err_data", "errdata");
print STDERR decode_base64($err) if defined($err) && length($err);
my $out = $get->("out-data", "out_data", "outdata");
print decode_base64($out) if defined($out);
if ($get->("out-data-truncated", "out_data_truncated", "outdata-truncated")
    || $get->("err-data-truncated", "err_data_truncated", "errdata-truncated")) {
    print STDERR "qm: guest output hit the qemu-guest-agent size cap\n";
    exit 1;
}
if (!$get->("exited")) {
    print STDERR "qm: guest command was killed by a signal\n";
    exit 1;
}
my $rc = $get->("exit-code", "exit_code", "exitcode");
exit($rc // 1);
'

# The perl invocation, shell-quoted and ready to paste after a `|` into any
# remote command string.
qm_json_pipe() {
    printf '| perl -MMIME::Base64 -MJSON::PP -0777 -e %s' "$(rq "$_qm_decoder_pl")"
}

# --- transports ---------------------------------------------------------------

qm_guest_exec_sh() {  # vmid, command — runs it in a guest shell, streams output
    sock_ssh "qm guest exec $1 -- sh -c $(rq "$2") $(qm_json_pipe)"
}

qm_push_stream() {  # vmid remote_path mode — stdin carries the bytes
    local vmid=$1 remote_path=$2 mode=$3 dir
    dir=$(dirname -- "$remote_path")
    # One round trip: bytes land in a host temp file (the pipe cannot cross
    # qm filemap, so the host is staged first), filemap copies them into the
    # guest, chmod fixes the mode, stat proves the result. Guest-side commands
    # get argv, not a shell — nothing to quote wrong in the guest.
    local remote_cmd
    remote_cmd=$(cat <<EOF
set -eu
tmp=\$(mktemp /tmp/qm-push.XXXXXX)
trap 'rm -f "\$tmp"' EXIT
cat > "\$tmp"
qm guest exec $vmid -- mkdir -p $(rq "$dir") $(qm_json_pipe) >/dev/null
qm filemap $vmid "\$tmp" $(rq "$remote_path")
qm guest exec $vmid -- chmod $mode $(rq "$remote_path") $(qm_json_pipe) >/dev/null
qm guest exec $vmid -- stat -c $(rq 'remote: mode=%a bytes=%s path=%n') $(rq "$remote_path") $(qm_json_pipe)
EOF
)
    sock_ssh "$remote_cmd"
}

qm_pull_size() {  # vmid remote_path — prints the remote byte count
    sock_ssh "qm guest exec $1 -- stat -c %s $(rq "$2") $(qm_json_pipe)"
}

qm_pull_cat() {  # vmid remote_path — streams the remote file (out-data) to stdout
    sock_ssh "qm guest exec $1 -- cat -- $(rq "$2") $(qm_json_pipe)"
}

# --- entry ----------------------------------------------------------------------

qm_main() {
    parse_pre_opts "$@"
    set -- "${_ast_argv[@]}"
    vmid=${1:-}
    case $vmid in
        ''|*[!0-9]*) qm_usage; exit 2 ;;
    esac
    [ $# -ge 2 ] || { printf 'qm: no command given\n' >&2; exit 2; }
    resolve_target "$_opt_target"
    shift
    require_master
    qm_guest_exec_sh "$vmid" "$*"
}
