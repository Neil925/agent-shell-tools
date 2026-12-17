# Handoff: testing agent-shell-tools against real hosts

You are testing the repo at `agent-shell-tools/` (a generalized fork of
`pve-tools`). Everything here was verified **offline** (171 assertions against
stub `ssh`/`pct`/`qm`/`tmux` — run `./tests/run-tests.sh`; it needs no network
and must stay green, including its `shellcheck` pass when shellcheck is
installed, and the `node --test` permission-grammar suite when node is
installed; the `ast` protocol was additionally verified against real tmux
3.4 locally). What it has NOT been tested against is a real PVE host.
Your job is that part. Report each numbered item PASS/FAIL with exact output
on failure.

## What this tool is, in one paragraph

Six commands — `ast`, `sshq`, `pct`, `qm`, `push`, `pull` — run work on a
remote host and its guests over an SSH **ControlMaster socket that a human
opens first**. The scripts never authenticate and never open a connection: no
live master means exit 90 plus a printed `ssh -M -S ... -fN ...` hint. `ast`
keeps ONE persistent shell session (tmux underneath, target `local` = the
machine you're on): commands run as complete reviewed strings, streams and
exit codes round-trip faithfully through nonce files fetched over the socket,
state (`cd`, `export`) persists between calls, and `ast attach` lets a human
watch the pane. `pct` wraps
Proxmox `pct exec <vmid> -- sh -c`; `qm` wraps `qm guest exec` (QEMU guest
agent — needs `agent=1` in the VM config and `qemu-guest-agent` inside the
guest) and decodes the agent's JSON answer (out-data/err-data base64,
exit-code) on the **host** with a perl one-liner (`JSON::PP`,
`MIME::Base64` — core modules). `push`/`pull` stream bytes: containers via
`pct exec`, VMs by staging a temp file on the host then `qm filemap` in /
guest-exec `cat` out, and probe the host (`pct status` → `qm status`) to learn
which a numeric id is, unless `--ct`/`--vm` is given.

## Setup on the test machine

```
cd agent-shell-tools
./tests/run-tests.sh                 # must be all green before real-host work
./setup.sh                           # symlinks, socket dir, bashrc line
$EDITOR agent-shell-tools.conf         # HOST_pve=root@<your pve>, SOCK_pve=...
./setup.sh --ssh-config              # optional; tested in item 10
ssh -M -S ~/.ssh/sockets/pve.sock -fN root@<your pve>   # YOU open this, once
```

`ast` (items 15–19) needs `tmux` installed on the machine you run it from.

Record up front: `pveversion`, `perl -v` (on the PVE host), `bash --version`
(client and host), `tmux -V`.

## Checklist

1. **sshq basics** — `sshq 'pct list'`; `sshq 'df -h / | tail -1'`. Expect
   clean text, exit 0.
2. **pct** — `pct <ctid> 'id'`; exit passthrough: `pct <ctid> 'exit 7'` must
   exit 7; guest-side redirection: `pct <ctid> 'echo x > /root/ast-t && cat
   /root/ast-t && rm /root/ast-t'` (file must land in the **container**).
3. **qm preconditions** — `qm config <vmid> | grep -o agent=1` (else
   `qm set <vmid> --agent enabled=1` on a VM you own, and install
   qemu-guest-agent inside it).
4. **qm basics** — `qm <vmid> 'id'`; `qm <vmid> 'exit 5'` must exit 5 (that is
   the **guest's** code, decoded from JSON); stderr separation:
   `qm <vmid> 'echo a; echo b >&2; exit 0'` → stdout has `a`, stderr has `b`,
   exit 0.
5. **JSON field names — the riskiest assumption.** Run
   `qm guest exec <vmid> -- sh -c 'echo hi'` raw and **paste the JSON**. The
   decoder accepts `out-data`/`out_data`/`outdata` (same for err/exit-code)
   and errors loudly on any shape it cannot read — if real PVE uses a form
   outside those, that is a bug to report with the JSON.
6. **agent-off failure path** — against a VM with the agent disabled,
   `qm <vmid> 'id'` must exit 1 and print the "no parseable JSON ... agent=1"
   hint, and must NOT hang or prompt.
7. **push/pull, container** — `push <ctid> /etc/hostname /root/ast-t --mode
   0640` then `pct <ctid> 'stat -c "%a %s" /root/ast-t'` (mode 640, size
   match) and `pct <ctid> 'md5sum /root/ast-t'` vs local `md5sum`; then
   `pull <ctid> /root/ast-t /tmp/ast-back && md5sum /tmp/ast-back` (identical)
   and cleanup.
8. **push/pull, VM** — same round for a `<vmid>`. First `qm filemap --help` to
   confirm the subcommand exists (PVE ≥ 6.3). Then truncation honesty: create
   a ~50 MB file (`dd if=/dev/urandom of=/tmp/big bs=1M count=50`),
   `pull <vmid> /tmp/big /tmp/big-back` — it must **fail loudly** (SIZE
   MISMATCH or the agent-cap message), never return a silently short file.
   (A 50 MB push via filemap is fine to test too.) The offline suite already
   simulates a truncated agent answer (`FAKE_QM_TRUNCATE=100`, see
   `tests/stubs/qm`); what only a real host can prove is the **actual cap
   size** and whether PVE also sets `out-data-truncated` — note both.
9. **auto-detection** — `push`/`pull` with no `--ct`/`--vm` against a CT id
   and a VM id; against a nonexistent id expect exit 1 and
   `neither a container nor a VM`.
10. **ssh config block** — after `./setup.sh --ssh-config`: the marked block
    has `ControlPath` and **no ControlMaster line**; with the master live,
    `ssh -v root@pve 'hostname'` logs it reusing the existing master; with the
    master closed it connects normally (or fails normally) — never prompts for
    a master.
11. **exit 90 invariant** — close the master (`ssh -S $SOCK -O exit host`),
    run `pct 103 'id'`: exit 90, prints the exact `ssh -M -S ... -fN ...`
    command, no prompt of any kind. Reopen afterwards.
12. **PATH guards on a real PVE host** — from the PVE host itself (ssh in as
    usual, not via these tools) with `~/.local/bin` in PATH: `pct list` must
    reach **the real binary** — `/usr/sbin/pct` on PVE 9, verify with
    `command -v pct` (PATH is appended, real binary wins) and even if
    shadowed, this repo's `pct list` exits 2 with a "this is agent-shell-tools"
    message rather than doing anything. Same two checks for `qm status`.
13. **multi-target** — add a second, plain-Linux target (any sshd box, no
    Proxmox) to the conf, open its socket, then `sshq -H <that> 'uname -a'`
    and `pull -H <that> ...`-style file round trip is *not* expected to work
    (guest semantics needed) — sshq + the exit-90 hint on it are the test.
14. **nothing ever authenticates interactively** — with no master open for ANY
    target, run every command with a timeout: all must exit 90 within ~1s, no
    password prompts, no hanging (`BatchMode=yes` is baked into `sock_ssh`).

### `ast` on the real machine / host

15. **ast local basics** — `ast up -H local`; state: `ast 'cd /etc'` then
    `ast 'pwd'` → `/etc`; `ast 'FOO=bar'` then `ast 'echo $FOO'` → `bar`;
    pipe: `ast 'whoami' | grep -o .` behaves like a local pipeline; stdin:
    `printf x | ast 'cat'` → `x`; `ast 'echo o; echo e >&2; (exit 9)'` →
    stdout `o`, stderr `e`, exit 9. `ast status` must show `cwd=/etc`.
    `ast attach` in another terminal: the pane must show a CLEAN transcript
    (no echoed input lines — `stty -echo` — and no shell prompts); detach
    Ctrl-B d. Finish: `ast down`.
16. **ast remote through the master** — `ast up -H pve` must NOT prompt or
    authenticate (it rides the human's socket via `ssh -tt`); then items-15
    state/pipe/rc checks against the remote session; `ast status` shows
    `host=` and the session cwd.
17. **Ctrl-C semantics** — `ast --timeout 1 'sleep 30'`: exits 124 after ~1s
    with the Ctrl-C note, then `ast 'echo ok'` answers IMMEDIATELY (the sleep
    must be dead, the session alive — this is the real-tty behavior the
    offline stub cannot emulate; note the delay if any).
18. **socket death mid-session** — with a REMOTE session up, close the master
    (`ssh -S $SOCK -O exit host`). Next `ast 'echo x'` must fail fast and
    honestly: 90 (master check) or 91 (session already gone) — report which,
    and that it neither hung nor prompted. Reopen the master; `ast up` again.
19. **exit and residue** — `ast 'exit 3'` → exit 3, next call 91, `ast up`
    works again; after timeouts and exits, `ls` the session workdir
    (`~/.ast-tmp` on the remote, `${TMPDIR:-/tmp}/agent-shell-tools-<uid>`
    local) — no nonce files should accumulate across clean runs.

### Permission stack (live harness — auto-mode OFF)

Preconditions: `Shared/opencode.jsonc` in place (draft shipped), plugin
configured, config reloaded (`/reload`), and the client switched OFF auto
mode. These items test the three layers end-to-end (see
`docs/permissions.md`); run them in a session located at `Shared/`.

**2026-12-16 bring-up on NeilDesktop (OpenCode v2.4.2):** stack merged into
the global config (`~/.config/opencode/opencode.jsonc`), plugin loads with no
`failed to load plugin`, offline suites green (171 bash + 18 grammar),
`setup.sh` linked `~/.local/bin`, tmux 3.8a installed. Prompts confirmed
firing on this host. Items 20–27 still need re-verification with auto-mode
OFF; items 1–19 still need the real PVE host.

**2026-12-17: all items PASS** in-container on v2.0.32 (target `local`,
real tmux). Full evidence, corrections to 22/23, and OpenCode-side
findings (UI message rendering, batch-reject cascade, saved-approval
shape, mid-session hot-reload of plugin AND config): see
`docs/harness-test-results.md`.

20. **plugin loaded** — server log shows `loading plugin …
    opencode-permission-guard` and NO `failed to load plugin …permission-guard`
    line after it.
21. **clean = silent** (proves the ask→allow upgrade): `ast up`, `ast status`,
    `ast 'uptime'`, `ls`, `git status` — all run with NO prompt.
22. **dirty = prompt**: `ast 'sudo id'` prompts. Under the config floor the
    prompt is the plain ask (the guard's "wildcard or saved approval"
    message only appears when a dirty payload arrives with effect=allow,
    which item 23b proves). Reject it; nothing runs.
23. **saved approvals are neutered** (the core promise): clean commands
    never prompt, so they can never be "always allowed" — saved approvals
    can only be born dirty. "Always allow" on a prompted `ast` command
    stores the exact command (v2.0.32), so no wildcard may silently stand
    over anything. To exercise the downgrade directly: temporarily add
    `{ "action": "shell", "resource": "ast *", "effect": "allow" }`, verify
    `ast 'uptime'` is still silent AND `ast 'sudo id'` still prompts (the
    hook downgrades the wildcard) — then remove the line.
24. **denies are final**: `tmux ls` and `ssh anything date` are blocked
    outright — no prompt, and the denial text must NOT contain
    "permission-guard" (proves config deny never reaches the hook).
25. **compound split**: `ast 'uptime' && rm -rf /tmp/ast-perm-test2` prompts
    even though the first half is clean (one dirty resource poisons the op).
26. **grammar edges**: `ast attach` prompts (human action); `push 103 a b`
    prompts (write); `pull <ctid> /etc/hostname` silent; `ast 'cat /etc/shadow'`
    prompts (credential path); `ast 'ping -c 1 127.0.0.1'` silent, plain
    `ast 'ping 127.0.0.1'` prompts (no `-c`).
27. **scanner coupling** (documented as a possible cost of the deny rules):
    try `eval "ls /tmp | head -1"`. Observed on v2.0.32 in-container: it
    **runs** (scanner parses `eval`'s subcommands; no hard fail) — but with
    auto-mode OFF it should land on a whole-command prompt. Report which of
    prompt / silent-run / scanner-error occurs on your version; do not
    "fix" the config over any of the first two.

## Report format

For each item: `PASS` or `FAIL` + the exact command + exact output. For item
5, always paste the raw JSON even on PASS. Note any command that hung,
prompted, or printed file contents (the last one is a security bug).
