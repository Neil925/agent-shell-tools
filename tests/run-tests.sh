#!/usr/bin/env bash
# tests/run-tests.sh — exercise bin/* offline: no network, no live socket.
#
# A stub ssh treats every master as live (and as dead on FAKE_SSH_DOWN=1), and
# stub pct/qm turn the local filesystem into the guest, qm answering with the
# same JSON shape the real qemu guest agent gives. Requires perl on PATH for
# the qm decode tests (core modules only: JSON::PP, MIME::Base64).
#
# Guest id conventions the stubs implement: 1xx = container, 2xx = VM,
# anything else = neither.
set -uo pipefail

tests=$(cd -- "$(dirname -- "$(readlink -f -- "$0")")" && pwd)
root=$(dirname "$tests")
scratch=$(mktemp -d "${TMPDIR:-/tmp}/agent-shell-tools-tests.XXXXXX")
trap 'kill $(cat "$scratch"/tmux/*/pid 2>/dev/null) 2>/dev/null; rm -rf "$scratch"' EXIT

export PATH="$tests/stubs:$PATH"
export HOST_pve=root@fake-host SOCK_pve=$scratch/fake.sock

pass=0 fail=0
OUT="" RC=0

try() {  # [VAR=val...] cmd args... — captures merged output into OUT/RC
    OUT=$(env "$@" 2>&1); RC=$?
}

want_rc() {  # desc expected
    if [ "$RC" -eq "$2" ]; then
        pass=$((pass+1)); printf 'ok    %-62s exit %s\n' "$1" "$RC"
    else
        fail=$((fail+1))
        printf 'FAIL  %-62s exit %s, want %s\n%s\n' "$1" "$RC" "$2" "$OUT"
    fi
}

want_has() {  # desc substring
    if grep -qF -- "$2" <<<"$OUT"; then   # herestring, not a pipe: SC2337 race
        pass=$((pass+1)); printf 'ok    %-62s matched %s\n' "$1" "[$2]"
    else
        fail=$((fail+1))
        printf 'FAIL  %-62s missing %s\n%s\n' "$1" "[$2]" "$OUT"
    fi
}

check() {  # desc command... — plain file assertions
    local desc=$1; shift
    if "$@" >/dev/null 2>&1; then
        pass=$((pass+1)); printf 'ok    %s\n' "$desc"
    else
        fail=$((fail+1)); printf 'FAIL  %s\n' "$desc"
    fi
}

# ast runs get an isolated world: HOME/TMPDIR into scratch (session workdir
# and .ast-tmp land there), a stub tmux state dir, and an explicit state file.
ast_env=(HOME="$scratch" TMPDIR="$scratch" FAKE_TMUX_DIR="$scratch/tmux"
         AST_STATE_FILE="$scratch/ast-state")
try_ast() { try "${ast_env[@]}" "$root/bin/ast" "$@"; }
try_to() {  # stdout -> file $1, stderr -> OUT, RC: try_to <file> VAR=... cmd...
    local f=$1; shift
    OUT=$( { env "$@" >"$f"; } 2>&1 ); RC=$?
}

echo "== syntax =="
for f in "$root"/bin/* "$root"/lib/common.sh "$root"/lib/modules/*.sh \
         "$root"/shell-env.sh "$root"/setup.sh "$tests/run-tests.sh" "$tests"/stubs/*; do
    check "bash -n: ${f#"$root"/}" bash -n "$f"
done
if command -v shellcheck >/dev/null 2>&1; then
    check 'shellcheck: clean at warning level' \
        env LANG=C.UTF-8 shellcheck -S warning -e SC1091 \
        "$root"/bin/* "$root"/lib/common.sh "$root"/lib/modules/*.sh \
        "$root"/setup.sh "$root"/shell-env.sh "$tests/run-tests.sh" "$tests"/stubs/*
else
    printf 'SKIP  shellcheck not installed: static pass skipped\n'
fi

# The grammar and the permission modes live in the sibling opencode-harness
# repo (this repo's tools are what they guard). Plain node, no deps. SKIP so
# the bash suite stays runnable on boxes without node or without that checkout.
GUARD="$root/../opencode-harness/plugins/permission-guard"
if ! command -v node >/dev/null 2>&1; then
    printf 'SKIP  node not installed: permission-guard tests skipped\n'
elif [[ -d "$GUARD" ]]; then
    check 'permission-guard: node --test green' node --test "$GUARD"
    check 'permission-guard: fuzz finds no crash' node "$GUARD/fuzz.js"
else
    printf 'SKIP  %s not checked out: permission-guard tests skipped\n' "$GUARD"
fi

echo
echo "== usage guards (all exit 2) =="
try "$root/bin/pct";                      want_rc 'pct: no arguments' 2
try "$root/bin/pct" list 'x';             want_rc 'pct: non-numeric vmid guards real pct list' 2
try "$root/bin/pct" 103;                  want_rc 'pct: no command' 2
try "$root/bin/qm";                       want_rc 'qm: no arguments' 2
try "$root/bin/qm" status 101;            want_rc 'qm: non-numeric vmid guards real qm status' 2
try "$root/bin/qm" 201;                   want_rc 'qm: no command' 2
try "$root/bin/sshq";                     want_rc 'sshq: no arguments' 2
try "$root/bin/sshq" -H;                  want_rc 'sshq: -H without a target' 2
try "$root/bin/pct" -H nosuch 103 'id';   want_rc 'unknown target' 2
try "$root/bin/push";                     want_rc 'push: no arguments' 2
try "$root/bin/push" 103 "$scratch/src.txt"; want_rc 'push: missing remote path' 2
try "$root/bin/push" 103 "$scratch/nope" /tmp/x; want_rc 'push: missing local file' 1
try "$root/bin/push" 103 x /tmp/y --mode 9; want_rc 'push: bad --mode' 2
try "$root/bin/push" 103 x /tmp/y --bogus;  want_rc 'push: unknown option' 2
try "$root/bin/pull";                     want_rc 'pull: no arguments' 2
try "$root/bin/pull" 103;                 want_rc 'pull: no remote path' 2
try "$root/bin/pull" 103 /x --nope;       want_rc 'pull: unknown option' 2

echo
echo "== the invariant: no master, exit 90 with the exact command =="
try FAKE_SSH_DOWN=1 "$root/bin/sshq" 'id'
want_rc 'no live master -> 90' 90
want_has 'exit 90 prints the ssh -M hint' 'ssh -M -S'

echo
echo "== sshq =="
try "$root/bin/sshq" 'echo hi; echo bad >&2; exit 5'
want_rc 'sshq passes the remote exit code through' 5
want_has 'sshq stdout' 'hi'
want_has 'sshq stderr' 'bad'

echo
echo "== pct (container transport) =="
try "$root/bin/pct" 103 'echo hi'
want_rc 'pct run' 0
want_has 'pct stdout arrives' 'hi'
try "$root/bin/pct" 103 'exit 7'
want_rc 'pct guest exit code passthrough' 7
try "$root/bin/pct" 103 "printf x > $scratch/pct-redir; ls $scratch/pct-redir"
want_rc 'pct redirections happen on the far side' 0

echo
echo "== qm (VM transport, real perl decodes the stub JSON) =="
if command -v perl >/dev/null 2>&1 && perl -MJSON::PP -MMIME::Base64 -e 1 2>/dev/null; then
    try "$root/bin/qm" 201 'echo vm-hi'
    want_rc 'qm run' 0
    want_has 'qm stdout arrives through the JSON decode' 'vm-hi'
    try "$root/bin/qm" 201 'exit 5'
    want_rc 'qm guest exit code from JSON exit-code' 5
    try FAKE_QM_NOAGENT=1 "$root/bin/qm" 201 'id'
    want_rc 'qm with the agent off fails loudly' 1
    want_has 'qm no-agent hint names the fix' 'agent=1'
else
    printf 'SKIP  qm decode tests: perl with JSON::PP/MIME::Base64 required\n'
fi

echo
echo "== push: container target (auto-detected) =="
printf 'line one\nline two\n' > "$scratch/src.txt"
try "$root/bin/push" 103 "$scratch/src.txt" "$scratch/ct/dest.conf" --mode 0640
want_rc 'push ct auto-detect' 0
want_has 'push prints the remote stat line' 'remote: mode=640'
want_has 'push prints the local byte count' 'local:  bytes=18'
want_has 'push verify hint uses pct shape' "pct 103 'md5sum"
check 'push landed the bytes intact' cmp -s "$scratch/src.txt" "$scratch/ct/dest.conf"
check 'push set the mode' test "$(stat -c %a "$scratch/ct/dest.conf")" = 640

try "$root/bin/push" 103 "$scratch/src.txt" "$scratch/ct/default-mode.conf"
check 'push default mode is 0600' test "$(stat -c %a "$scratch/ct/default-mode.conf")" = 600
try bash -c 'printf "from stdin\n" | "$0/bin/push" 103 - "$1/stdin-dest"' "$root" "$scratch"
want_rc 'push from stdin dash' 0
check 'push stdin bytes arrived' cmp -s <(printf 'from stdin\n') "$scratch/stdin-dest"

echo
echo "== push: VM target (filemap + guest exec) =="
try "$root/bin/push" 201 "$scratch/src.txt" "$scratch/vm/dest.conf" --mode 0644
want_rc 'push vm auto-detect (pct fails, qm answers)' 0
want_has 'push vm prints the remote stat line' 'remote: mode=644'
check 'push vm bytes landed intact' cmp -s "$scratch/src.txt" "$scratch/vm/dest.conf"
check 'push vm set the mode' test "$(stat -c %a "$scratch/vm/dest.conf")" = 644
try "$root/bin/push" --vm 103 "$scratch/src.txt" "$scratch/vm/forced.conf"
want_rc '--vm forces the VM path even for a CT id' 0

echo
echo "== pull: both transports, byte counts verified =="
try "$root/bin/pull" 103 "$scratch/src.txt" "$scratch/back-ct.txt"
want_rc 'pull ct' 0
check 'pull ct bytes identical' cmp -s "$scratch/src.txt" "$scratch/back-ct.txt"
try "$root/bin/pull" 201 "$scratch/src.txt" "$scratch/back-vm.txt"
want_rc 'pull vm (base64 JSON round trip)' 0
check 'pull vm bytes identical, trailing newline intact' cmp -s "$scratch/src.txt" "$scratch/back-vm.txt"
try "$root/bin/pull" 201 "$scratch/src.txt"
want_rc 'pull default lands in stage/' 0
check 'pull default basename in stage/' cmp -s "$scratch/src.txt" "$root/stage/src.txt"
rm -f "$root/stage/src.txt"

echo
echo "== detection failures =="
try "$root/bin/pull" 999 /etc/hostname "$scratch/x"
want_rc 'unknown guest id fails' 1
want_has 'unknown guest id message' 'neither a container nor a VM'

echo
echo "== stub sanity: real pct exec failure passes through =="
try FAKE_PCT_FAIL=1 "$root/bin/pct" 103 'id'
want_rc 'remote pct failure status passes through' 3

echo
echo "== hostile paths: spaces, single quotes, nested quoting =="
sp="$scratch/a dir with spaces"
mkdir -p "$sp"
printf 'spaced path content\n' > "$scratch/spaced src.txt"
try "$root/bin/push" 103 "$scratch/spaced src.txt" "$sp/dest file.conf"
want_rc 'push ct: spaces in local AND remote paths' 0
check 'push ct: spaced remote path landed' cmp -s "$scratch/spaced src.txt" "$sp/dest file.conf"
try "$root/bin/pull" 103 "$sp/dest file.conf" "$scratch/spaced back.txt"
want_rc 'pull ct: spaces both sides' 0
check 'pull ct: spaced path round trip' cmp -s "$scratch/spaced src.txt" "$scratch/spaced back.txt"
try "$root/bin/push" --vm 201 "$scratch/spaced src.txt" "$sp/vm dest.conf" --mode 0644
want_rc 'push vm: spaces in remote path (filemap + guest exec)' 0
check 'push vm: spaced remote path landed' cmp -s "$scratch/spaced src.txt" "$sp/vm dest.conf"

printf 'quote content\n' > "$scratch/it's-src.txt"
try "$root/bin/push" 103 "$scratch/it's-src.txt" "$scratch/it's-ct.conf"
want_rc "push ct: single quote survives the two sh -c layers" 0
check "push ct: quoted remote path landed" cmp -s "$scratch/it's-src.txt" "$scratch/it's-ct.conf"
try "$root/bin/pull" 103 "$scratch/it's-ct.conf" "$scratch/it's-back.txt"
want_rc "pull ct: single-quote remote path" 0
check "pull ct: quoted round trip identical" cmp -s "$scratch/it's-src.txt" "$scratch/it's-back.txt"
try "$root/bin/push" --vm 201 "$scratch/it's-src.txt" "$sp/it's-vm.conf"
want_rc "push vm: single quote in remote path" 0
check "push vm: quoted remote path landed" cmp -s "$scratch/it's-src.txt" "$sp/it's-vm.conf"

try "$root/bin/pct" 103 "echo done > \"$sp/quoted out\"; cat \"$sp/quoted out\""
want_rc 'pct: far-side quoting with spaces' 0

try "$root/bin/push" 103 "$scratch/src.txt" "$scratch/money\$ho\$name.conf"
want_rc 'push ct: $ in remote path stays literal through every layer' 0
check 'push ct: literal $ path landed' cmp -s "$scratch/src.txt" "$scratch/money\$ho\$name.conf"
try "$root/bin/pull" --vm 201 "$scratch/src.txt" "$scratch/money\$back.conf" --vm
want_rc 'pull vm: trailing --vm flag accepted' 0
try "$root/bin/push" 103 "$scratch/src.txt" "$scratch/trailing-ct.conf" --ct --mode 0600
want_rc 'push ct: trailing --ct wins over the probe' 0

echo
echo "== binary bytes ride both transports =="
head -c 4096 /dev/urandom > "$scratch/blob.bin"
try "$root/bin/push" 103 "$scratch/blob.bin" "$sp/blob ct.bin"
want_rc 'push ct: 4 KiB binary' 0
check 'push ct: binary exact' cmp "$scratch/blob.bin" "$sp/blob ct.bin"
try "$root/bin/pull" 103 "$sp/blob ct.bin" "$scratch/blob ct back.bin"
want_rc 'pull ct: binary back' 0
check 'pull ct: binary exact after round trip' cmp "$scratch/blob.bin" "$scratch/blob ct back.bin"
try "$root/bin/push" --vm 201 "$scratch/blob.bin" "$sp/blob vm.bin"
want_rc 'push vm: 4 KiB binary via filemap' 0
check 'push vm: binary exact' cmp "$scratch/blob.bin" "$sp/blob vm.bin"
try "$root/bin/pull" --vm 201 "$sp/blob vm.bin" "$scratch/blob vm back.bin"
want_rc 'pull vm: binary back through base64 JSON' 0
check 'pull vm: binary exact after JSON round trip' cmp "$scratch/blob.bin" "$scratch/blob vm back.bin"

echo
echo "== the size check catches silent truncation (agent cap simulation) =="
try FAKE_QM_TRUNCATE=100 "$root/bin/pull" --vm 201 "$scratch/blob.bin" "$scratch/blob-cut.bin"
want_rc 'VM pull cut by the agent cap must fail, not lie' 1
want_has 'size mismatch is reported' 'SIZE MISMATCH'
check 'the short file is still visible on disk for inspection' test -f "$scratch/blob-cut.bin"
check 'it really is short (the failure is honest)' test "$(wc -c < "$scratch/blob-cut.bin")" = 100

echo
echo "== ast: usage guards =="
try "$root/bin/ast";                     want_rc 'ast: no arguments' 2
try "$root/bin/ast" ls -l;               want_rc 'ast: separate words instead of one payload' 2
try_ast up extra;                        want_rc 'ast: up takes no extra arguments' 2
try_ast --timeout x 'true';              want_rc 'ast: non-numeric --timeout' 2
try_ast up -H 'bad name';                want_rc 'ast: bad target name' 2
try_ast 'true';                          want_rc 'ast run with no session at all' 91
try_ast attach;                          want_rc 'ast attach with no session' 91
try_ast 'sleep 1 &';                     want_rc 'ast refuses trailing & before touching a session' 2
try_ast 'echo hi |';                     want_rc 'ast refuses dangling |' 2
try_ast 'echo hi\';                      want_rc 'ast refuses trailing backslash' 2

echo
echo "== ast: local session lifecycle =="
try_ast up -H local
want_rc 'ast up local' 0
want_has 'up reports the session' 'session up on local'
try_ast up -H local
want_rc 'ast up again is idempotent' 0
want_has 'second up says already up' 'already up'
try_ast status
want_rc 'ast status reports alive' 0
want_has 'status shows target mode liveness' 'target=local mode=local alive=yes'

echo
echo "== ast: faithful streams, rc, and state that persists =="
try_ast 'echo ast-hi'
want_rc 'ast run in session' 0
want_has 'ast stdout arrives' 'ast-hi'
try_ast 'echo out-line; echo err-line >&2'
want_rc 'ast streams cleanly' 0
want_has 'ast stdout' 'out-line'
want_has 'ast stderr arrives separately' 'err-line'
try_ast '(exit 6)'
want_rc 'subshell exit code passthrough, session survives' 6
try_ast 'echo still-alive'
want_rc 'session alive after (exit 6)' 0
want_has 'post-subshell run works' 'still-alive'
try_ast 'cd /etc'
want_rc 'ast cd accepted' 0
try_ast 'pwd'
want_rc 'ast cwd carried over' 0
want_has 'ast state: cwd is now /etc' '/etc'
try_ast 'AST_PERSIST=kept'
try_ast 'echo "val=$AST_PERSIST"'
want_has 'ast state: variable carried over' 'val=kept'
try_ast 'echo keep # trailing comment'
want_rc 'ast survives # inside the payload' 0
want_has '# did not eat the protocol' 'keep'
try_ast "$(printf 'echo ml-one\necho ml-two\nfalse')"
want_rc 'ast multi-line payload: rc of the last command' 1
want_has 'ast multi-line line one captured' 'ml-one'
want_has 'ast multi-line line two captured' 'ml-two'
printf 'hello stdin\n' > "$scratch/ast-in.txt"
try_ast 'cat' <"$scratch/ast-in.txt"
want_rc 'ast stdin arrives' 0
want_has 'ast stdin content' 'hello stdin'

head -c 4096 /dev/urandom > "$scratch/astblob.bin"
try_ast 'cat > "$HOME/ast-stored.bin"' <"$scratch/astblob.bin"
want_rc 'ast stores 4 KiB binary from stdin' 0
try_to "$scratch/ast-back.bin" "${ast_env[@]}" "$root/bin/ast" 'cat "$HOME/ast-stored.bin"'
want_rc 'ast binary fetch exits 0' 0
check 'ast binary fetch is byte exact (no command substitution in the path)' \
    cmp -s "$scratch/astblob.bin" "$scratch/ast-back.bin"

try_ast 'mkdir -p "$HOME/a s"; echo hi > "$HOME/a s/f"'
want_rc 'ast: spaces inside payload paths' 0
check 'ast: spaced file landed in the session world' test -f "$scratch/a s/f"
try_ast "echo quoted > \"\$HOME/it's f\""
want_rc "ast: single quote inside payload" 0
check "ast: quoted file landed" test -f "$scratch/it's f"

try_ast --timeout 1 'sleep 2'
want_rc 'ast timeout exits 124' 124
want_has 'timeout says Ctrl-C was sent' 'Ctrl-C'
try_ast 'echo after-timeout'
want_rc 'session survives a timeout' 0
want_has 'post-timeout run works' 'after-timeout'

echo
echo "== ast: bare exit in a payload returns its code, then the session is gone =="
try_ast 'echo out-line; echo err-line >&2; exit 4'
want_rc 'payload exit code passthrough' 4
want_has 'stdout from the exiting payload' 'out-line'
want_has 'stderr from the exiting payload' 'err-line'
try_ast 'echo back'
want_rc 'session is gone after payload exit' 91
try_ast up -H local
want_rc 're-up after session death' 0
try_ast down
want_rc 'clean slate before the remote section' 0

echo
echo "== ast: remote target over the fake master =="
try_ast up -H pve
want_rc 'ast up remote (session through fake ssh -tt)' 0
check 'state file records remote mode' grep -q '^mode=remote$' "$scratch/ast-state"
try_ast 'echo remote-ok'
want_rc 'ast run on remote target' 0
want_has 'remote session output' 'remote-ok'
try FAKE_SSH_DOWN=1 "${ast_env[@]}" "$root/bin/ast" 'echo x'
want_rc 'remote run with a dead master is 90' 90
try_ast 'cd /var/log'
try_ast 'pwd'
want_rc 'remote session keeps state' 0
want_has 'remote state: cwd is /var/log' '/var/log'
try_ast up -H local
want_rc 'second target is refused while busy' 2
want_has 'busy message says run ast down' 'ast down'
try_ast down
want_rc 'ast down ends the session' 0
want_has 'down reports it' 'session ended'
try_ast down
want_rc 'ast down twice is fine' 0
try_ast 'echo gone'
want_rc 'ast run after down is 91' 91
try_ast status
want_rc 'status with no state fails' 1

echo
echo "== ast: context frames — where a payload runs (issue #12) =="
# The stubs log every hop they receive, which is how these tests prove a payload
# really ran through `pct exec` / `sudo -iu` / `ssh` rather than in the pane. The
# env belongs to the SESSION, so the session is started with it; failure is
# flipped by flag file, because a later call cannot change the pane's env.
ctx_env=("${ast_env[@]}" FAKE_ARGV_LOG="$scratch/ctx-log"
         FAKE_PCT_FAIL_FILE="$scratch/pct-fail"
         FAKE_SUDO_FAIL_FILE="$scratch/sudo-fail"
         FAKE_SSH_FAIL_FILE="$scratch/ssh-fail")
try_ctx() { try "${ctx_env[@]}" "$root/bin/ast" "$@"; }

try_ctx contexts
want_rc 'contexts with no session is a harmless question' 0
want_has 'no contexts yet' 'contexts=none'
try_ctx in
want_rc 'ast in with no id is usage' 2
try_ctx in abc
want_rc 'ast in wants a numeric container id' 2
try_ctx in 103
want_rc 'ast in with no session is 91' 91
try_ctx su 'bad user!'
want_rc 'ast su rejects a non-username' 2
try_ctx out
want_rc 'ast out with no session has nothing to leave' 2

try_ctx up -H local
want_rc 'a session for the context tests' 0
try_ctx ssh 'bad name'
want_rc 'ast ssh rejects a bad target name' 2
try_ctx ssh nosuchtarget
want_rc 'ast ssh rejects an unknown target' 2
try_ast 'cd /etc'
try_ctx 'echo no-context'
want_rc 'payload with no frame runs in the session shell' 0
want_has 'no-frame payload output' 'no-context'

try_ctx in 103
want_rc 'ast in 103 succeeds' 0
want_has 'in says what the context is now' 'container 103'
check 'the frame really hops through pct exec' \
    grep -qF 'pct exec 103 -- bash -s' "$scratch/ctx-log"
try_ctx contexts
want_has 'contexts lists the frame' 'ct:103'
try_ast status
want_has 'status shows the context stack' 'contexts=ct:103'

try_ctx 'echo in-ct; cd /var/log'
want_rc 'payload inside a context succeeds' 0
want_has 'output from inside the context' 'in-ct'
try_ctx 'pwd'
want_rc 'cwd question inside the context' 0
want_has 'cwd persists across calls INSIDE the context' '/var/log'
try_ctx 'echo ctx-out; echo ctx-err >&2'
want_rc 'out and err inside a context' 0
want_has 'stdout through the hop' 'ctx-out'
want_has 'stderr through the hop' 'ctx-err'
try_ctx 'echo ctx-rc; exit 7'
want_rc 'rc round-trips through the hop' 7
want_has 'stdout before the exit' 'ctx-rc'
try_ctx 'echo keep # a comment inside'
want_rc '# inside a payload still works in a context' 0
want_has '# did not eat anything' 'keep'
try_ctx "$(printf 'echo c-one\necho c-two\nfalse')"
want_rc 'multi-line payload inside a context' 1
want_has 'multi-line one inside a context' 'c-one'
want_has 'multi-line two inside a context' 'c-two'
try_ctx 'cat' <"$scratch/ast-in.txt"
want_rc 'stdin data is refused inside a context' 2
want_has 'refusal explains why and gives the way out' 'stdin data cannot reach'
try_ctx 'echo empty-ok' </dev/null
want_rc 'EMPTY stdin inside a frame is not refused' 0
want_has 'empty stdin still runs the payload' 'empty-ok'

printf '' >"$scratch/ctx-log"
try_ctx su deploy
want_rc 'ast su pushes a second frame' 0
want_has 'su says what the context is now' 'user deploy'
try_ctx contexts
want_has 'the stack shows both frames, innermost last' 'ct:103 > su:deploy'
check 'the chain nests: sudo inside pct exec' \
    grep -qF 'pct exec 103 -- sudo -iu deploy -- bash -s' "$scratch/ctx-log"
try_ctx 'echo who=$FAKE_WHOAMI'
want_rc 'nested payload ran through the sudo hop' 0
want_has 'payload really ran as the framed user' 'who=deploy'
try_ctx 'cd /tmp; echo d2'
try_ctx pwd
want_has 'inner frame keeps its own cwd' '/tmp'
try_ctx out
want_rc 'ast out pops one frame' 0
want_has 'out names what was left' 'left user deploy'
try_ctx pwd
want_has 'outer frame still has its own cwd (per-frame state)' '/var/log'
try_ctx out
want_rc 'ast out returns to the session shell' 0
want_has 'out says it is back in the session shell' 'session shell'
try_ctx out
want_rc 'ast out with no context left is usage' 2
try_ast pwd
want_rc 'the session shell is unchanged by contexts' 0
want_has 'session cwd survived the frames' '/etc'

touch "$scratch/pct-fail"
try_ctx in 103
want_rc 'a frame that cannot run is refused' 1
want_has 'refused frame explains the probe failed' 'not usable'
try_ctx contexts
want_has 'refused frame left nothing behind' 'contexts=none'
rm -f "$scratch/pct-fail"
try_ctx 'echo after-refused'
want_rc 'session still works after a refused frame' 0
want_has 'output after a refused frame' 'after-refused'

try_ctx in 103
want_rc 'retry the frame with a working pct' 0
touch "$scratch/sudo-fail"
try_ctx su someone
want_rc 'a sudo frame needing a password is refused' 1
want_has 'refused sudo frame names the probe' 'not usable'
rm -f "$scratch/sudo-fail"
try_ctx contexts
want_has 'refused sudo frame left only the ct frame' 'ct:103'
touch "$scratch/ssh-fail"
try_ctx ssh pve
want_rc 'an ssh frame to an unreachable host is refused' 1
rm -f "$scratch/ssh-fail"
try_ctx contexts
want_has 'refused ssh frame left only the ct frame' 'ct:103'
try_ctx out
want_rc 'clean up the ct frame' 0

try_ctx ssh pve
want_rc 'ast ssh pushes a host frame (local session, control socket)' 0
want_has 'ssh frame names the host' 'root@fake-host'
check 'the host hop runs bash -s over the socket' \
    grep -qE 'cmd=bash -s' "$scratch/ctx-log"
try_ctx 'echo on-host'
want_rc 'payload runs on the framed host' 0
want_has 'output from the host hop' 'on-host'
try_ctx out
want_rc 'leave the host frame' 0

try_ctx in 103
try_ctx --timeout 1 'sleep 2'
want_rc 'timeout inside a context is 124' 124
try_ctx 'echo alive-in-ct'
want_rc 'session survives a timeout inside a context' 0
want_has 'output after a context timeout' 'alive-in-ct'
try_ctx out

try_ctx in 103
want_rc 'stack a frame for the re-up test' 0
try_ctx up -H local
want_rc 're-up on the live target succeeds' 0
want_has 're-up clears stale frames' 'cleared 1 context frame'
try_ctx contexts
want_has 'after a re-up no frames remain' 'contexts=none'
try_ctx in 103
try_ctx in 104
try_ctx up -H local
want_rc 're-up clears a stack, not just one frame' 0
want_has 'both frames counted as cleared' 'cleared 2 context frame(s)'
try_ctx out
want_rc 'nothing survived the re-up to pop' 2

try_ast down
want_rc 'down clears everything' 0
try_ast up -H local
want_rc 'a fresh session starts clean' 0
try_ctx contexts
want_has 'contexts do not survive a session restart' 'contexts=none'
wd_now=$(sed -n 's/^wd=//p' "$scratch/ast-state" | head -n1)
# Hygiene, two separate promises. A timed-out payload writes its marker AFTER
# the wrapper gave up, so a stale file can survive — creating a session sweeps
# anything older than 10 minutes. And a clean run must leave nothing of its own.
: >"$wd_now/stale.rc"
touch -d '20 minutes ago' "$wd_now/stale.rc" 2>/dev/null || true
try_ast down
want_rc 'down before the hygiene checks' 0
try_ctx up -H local
want_rc 'a new session starts' 0
check 'a new session sweeps a stale marker from an abandoned run' \
    test ! -e "$wd_now/stale.rc"
try_ctx 'echo before-snapshot'
ls -A "$wd_now" | sort >"$scratch/wd-before"
try_ctx 'echo clean-a'
try_ctx in 103
try_ctx 'echo clean-b'
try_ctx su deploy
try_ctx 'echo clean-c'
try_ctx out
try_ctx out
ls -A "$wd_now" | sort >"$scratch/wd-after"
check 'clean runs leave no nonce files or payload scripts behind' \
    cmp -s "$scratch/wd-before" "$scratch/wd-after"
try_ast down

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
