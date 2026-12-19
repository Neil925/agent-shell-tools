# Handoff: testing agent-shell-tools against real hosts

You are testing the repo at `agent-shell-tools/` (a generalized fork of
`pve-tools`). Everything here was verified **offline** (249 assertions against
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

### Context frames (issue #12 — the offline suite cannot prove these)

`ast in <ctid>` / `ast su <user>` / `ast ssh <target>` stack a hop in front of
every later payload; `ast out` pops one. Stubs prove the argv chain and the
guards; only a real host proves the chain works through a live `pct exec`, a
real `sudo -iu`, and that a container's filesystem is really the one being
written. Items F1–F3 need the master open and a container with a second user.

F1. **frame in, frame out** — `ast in 103` prints `context now container 103`;
    `ast 'id'` reports uid 0 and the GUEST hostname (not the host's);
    `ast contexts` prints `contexts=ct:103`. Then `ast out`, `ast 'id'`
    → the host's uid and hostname again.

F2. **stacked frame + per-frame cwd** — `ast in 103`, `ast su deploy`,
    `ast 'id'` → `uid=…(deploy)` inside the guest; `ast 'cd /tmp'` then
    `ast pwd` → `/tmp` (cwd survives between calls inside a frame);
    `ast out` → `ast 'id'` is root in the guest again, `ast pwd` is NOT `/tmp`
    (each frame keeps its own directory); `ast out` → session shell, and the
    host cwd is whatever it was before the frames.

F3. **bad context fails where it is created** — `ast in 999` (or `ast su
    nosuchuser`) prints `… is not usable (probe failed, exit N); context
    unchanged`, exits 1, `ast contexts` shows nothing new, and the next
    `ast 'id'` works as if nothing happened. Nothing later should ever inherit a
    broken frame.

F4. **interactive child, no hang** — `ast 'sudo -iu deploy'` and, on the host,
    `pct enter 103` as a payload: each must return promptly (EOF on the payload's
    stdin), never hang, never leave the pane sitting at a foreign prompt. If the
    pane DOES end up inside a shell, `ast 'echo ok'` must still answer — report
    otherwise, that is the bug this item exists to catch.

F5. **stdin data inside a frame** — `printf x | ast 'cat > /tmp/f'` inside a
    frame exits 2 with the "stdin data cannot reach a payload inside a context"
    note and does NOT create `/tmp/f`; the same call after `ast out` writes it.

F6. **ssh frame** — with a LOCAL session (`ast up -H local` or the default),
    `ast ssh pve` rides the human's control socket and `ast 'hostname'` prints
    the PVE host; from a REMOTE session it must first print the note that the
    hop uses the session host's own ssh keys. `ast ssh nosuchtarget` → exit 2.

F7. **timeout and residue inside a frame** — `ast --timeout 1 'sleep 30'` inside
    a frame: exit 124 with the Ctrl-C note, next call answers immediately; after
    `ast out`/`ast down`, the session workdir holds no nonce files. Check the
    workdir WITHOUT `ast` (e.g. `sshq 'ls -A …'`): an `ast` probe lists its own
    in-flight plumbing and proves nothing. The only residue inside the guest
    should be `$HOME/.ast/d*.state` (one small `cd` line per frame) — report
    anything else.

F8. **frames do not survive the session** — with a frame stacked, `ast down`
    then `ast up` → `ast contexts` says `contexts=none`; `ast up` on a session
    that already has frames clears them too.


### Permission stack (live harness)

Moved to the guard's repo: `../opencode-harness/docs/human-tests.md`, items
20–45. It covers the same ground (plugin load, clean-silent, dirty-prompt,
neutered saved approvals, final denies, compound split, grammar edges, scanner
coupling) plus the curl/wget flag list, the modes, and deployment.

Two changes since these items were written here, both in the guard: `ast up`
now **asks** instead of running silently (it opens a session on another
machine), and a plain `curl`/`wget` GET is silent on a flag allow-list.

History, kept where it was recorded:

- **2026-12-16 bring-up on NeilDesktop (OpenCode v2.4.2):** stack merged into
  the global config (`~/.config/opencode/opencode.jsonc`), plugin loads with no
  `failed to load plugin`, offline suites green, `setup.sh` linked
  `~/.local/bin`, tmux 3.8a installed. Prompts confirmed firing on this host.
- **2026-12-17: items 20–27 all PASS** in-container on v2.0.32 (target `local`,
  real tmux). Evidence, corrections to 22/23, and OpenCode-side findings (UI
  message rendering, batch-reject cascade, saved-approval shape, mid-session
  hot-reload of plugin and config): `docs/harness-test-results.md`.
- **2026-12-18:** the guard, its config and its tests moved to
  `../opencode-harness`; this repo's `tests/run-tests.sh` runs them from there.


## Verified 2026-12-19 — live PVE (`pve` master open), full F-run

| item | result |
|---|---|
| F1 | PASS — both directions: `ast in 100` → `context now container 100`, `id` → `uid=0(root)`, `hostname` → guest name, `contexts=ct:100`; `ast out` → session shell, `hostname` → `pve`. Everything silent except the switch itself |
| F2 | PASS — `ast in 104` + `ast su deploy` (test user created first, removed after): `contexts=ct:104 > su:deploy`, `id` → `uid=1000(deploy)`; `cd /tmp` survived between calls; `out` → root again, pwd `/root` — not `/tmp`: per-frame cwd; final `out` → host cwd untouched |
| F3 | PASS ×3 — a `su` frame where the guest has no sudo: `… is not usable (probe failed, exit 127); context unchanged`, exit 1; `in 104` stacked inside `ct:104` nested to `pct exec 104 -- pct exec 104`, and the probe refused it for the same reason (no `pct` inside the guest); payloads kept working after both |
| F4 | PASS — `ast 'pct enter 103'` and `ast 'bash'` as payloads each returned exit 0 promptly (EOF on the child's stdin); `echo ok` right after answered silent-and-fast — the pane was never hijacked |
| F5 | PASS after fix `d0cb4e3` — inside a frame, `printf x | ast 'cat > f5proof'`: exit 2 with the exact note, and the payload did NOT run (fresh filename; `ls` shows absence). Outside a frame the bytes round-trip faithfully. The old code staged stdin remotely and tested the remote path with `-s` locally — the refusal was dead in remote mode, framed payloads ran with empty stdin. Suite now covers refusal + empty-stdin-not-refused |
| F7 | PASS — `ast --timeout 1 'sleep 30'` inside a frame: exit 124 + Ctrl-C note within ~1s; the next call answered immediately; `sshq` (ast-free probe) shows the session workdir genuinely empty; guest residue only `$HOME/.ast/d1.state`, one `cd` line. Footnote found live: `ast 'ls'` on the workdir lists its OWN current call's plumbing — residue checks must not use `ast` itself |
| F8 | PASS after fix `75f6fe3` — `in 104`, `ast down`, `ast up` → `contexts=none`; `ast up` on a live session now prints `already up on pve — cleared 1 context frame(s)` and does clear (it used to leave frames behind — the bug F8 exists to catch); suite covers clearing a 2-frame stack |
| F6 | PASS — remote session (`pve`): `ast ssh dhs` printed the keys note first (`this hop uses that host's own ssh keys — there is no control socket there`), rode pve's own keys, `ast 'hostname'` → `dhs`, `contexts=ssh:dhs`. Local session (`ast up -H local`): same switch with NO note, riding the human's `dhs.sock`. `ast ssh nosuchtarget` → exit 2 with the `define HOST_x/SOCK_x` message; stack unchanged. Session restored to pve clean |

Setup mutations (all reverted): `useradd -m -s /bin/bash deploy` in ct:104, then `userdel -r deploy`. Guest `d*.state` files are the documented allowed residue.

## Report format

For each item: `PASS` or `FAIL` + the exact command + exact output. For item
5, always paste the raw JSON even on PASS. Note any command that hung,
prompted, or printed file contents (the last one is a security bug).
