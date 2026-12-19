# agent-shell-tools

Six commands that run work on a remote host and its guests, over an SSH
control socket that **a human** opened. The original set targeted a Proxmox
box; nothing in the core is Proxmox-specific — `pct`, `qm` and friends are
just modules on top of one SSH socket.

```
ast  'whoami' | grep -o neil      # persistent session: pipes, rc and stdout
                                  # behave exactly like a local shell
sshq 'df -h /'
pct  103 'ls -l /root'          # LXC container on a Proxmox target
qm   101 'apt update'           # full VM on a Proxmox target (guest agent)
push 103 stage/search.conf /etc/nginx/sites-available/search.conf
pull 100 /etc/nginx/sites-available/somehost.conf
```

## Why this exists

The alternative is pasting commands into a terminal panel and reading the screen
back. That path is lossy in measured ways: long input is silently truncated,
the first character of a burst is eaten, trailing newlines disappear, `pct exec`
stdout does not appear, and reading the screen re-sends the whole scrollback
every time. Over a control socket there are no keystrokes to mangle. Commands
stay short enough to review before they run, and output arrives as text.

## The invariant

**Only a person opens the connection.** Nothing here authenticates. If the socket
is not live, the commands exit 90 and print the exact command you need:

```
pct: no live SSH master on /home/neil/.ssh/sockets/pve.sock
open it first, as yourself:  ssh -M -S /home/neil/.ssh/sockets/pve.sock -fN root@pve.example.internal
```

The socket convention is `~/.ssh/sockets/<target>.sock`, mode-700 directory. Not
`/tmp`: systemd sweeps `/tmp` entries idle for 10 days, so a socket path there
silently stops working.

## Targets

A target is a name with a host and a socket. `agent-shell-tools.conf` (per
machine, gitignored) holds the registry:

```
DEFAULT_TARGET=pve

HOST_pve=root@pve.example.internal
SOCK_pve=$HOME/.ssh/sockets/pve.sock

HOST_home=admin@home.example.internal
SOCK_home=$HOME/.ssh/sockets/home.sock
```

Every command takes `-H <target>`; without it, `$AST_TARGET` or
`DEFAULT_TARGET` decides. The host behind the socket can be anything that
speaks SSH — Proxmox is only required for the `pct`/`qm` modules, because
`pct` and `qm` themselves are Proxmox commands running on that host.
`local` is reserved for `ast`: this machine, no HOST/SOCK pair, no socket
needed.

## Layout

```
agent-shell-tools/
├── README.md
├── shell-env.sh                  source it to put bin/ on PATH
├── setup.sh                    symlinks + bashrc line + dirs; idempotent; --ssh-config
├── agent-shell-tools.conf        real hosts + socket paths — gitignored
├── agent-shell-tools.conf.example placeholders — committed
├── lib/
│   ├── common.sh               target registry + the one function that talks to a host
│   └── modules/                one file per command; lib/modules/ast.sh and friends
├── bin/{ast,sshq,pct,qm,push,pull}  three lines each: load core, load module, run
├── docs/patterns.md            recipes, and the panel traps this removes
├── docs/modules.md             how to add a command — one file, one entrypoint
├── docs/permissions.md         what the permission layer lets these tools run
├── docs/far-side-rbac.md       phase C design: host-side sudo argv allowlist
├── docs/human-tests.md         checklist for verifying against a real host
├── tests/run-tests.sh          offline test suite against stub ssh/pct/qm/tmux
└── stage/                      files being pushed in — gitignored, created on setup
```

The OpenCode side — payload grammar, permission modes, the global config — is a
sibling repo: `../opencode-harness` (`Neil925/opencode-harness`). It guards the
commands above; `tests/run-tests.sh` runs its suites when that checkout exists.

## Setup

```
git clone https://github.com/Neil925/agent-shell-tools.git
cd agent-shell-tools
./setup.sh
$EDITOR agent-shell-tools.conf        # targets: HOST_x, SOCK_x
```

One dependency, only for `ast`: `tmux` on the machine the session runs on
(`apt install tmux`). The other five commands need nothing but ssh.

Optional, closes the loop for plain ssh too — `./setup.sh --ssh-config`
appends a marked block to `~/.ssh/config` so a bare `ssh root@pve` reuses the
master a human opened:

```
# >>> agent-shell-tools >>>
Host pve.example.internal
    ControlPath ~/.ssh/sockets/pve.sock
# <<< agent-shell-tools <<<
```

`ControlMaster auto` stays deliberately **off**: with it on, a client can
silently open a new master and sit on a password prompt nobody sees.

Then, as yourself, once per target — this is the only authentication in the
design:

```
ssh -M -S ~/.ssh/sockets/pve.sock -fN root@pve.example.internal
```

Smoke test:

```
sshq 'pct list'
pct 103 'id'
```

The master survives until it is closed or the host reboots. Check with
`ssh -S "$SOCK_pve" -O check "$HOST_pve"`, close with `-O exit` instead of
`kill`, which can leave the remote session running.

## Commands

| Command | What it does |
|---|---|
| `ast up [-H t]` · `ast '<cmd>'` | runs `<cmd>` in a **persistent shell session** — `cd`, `export`, everything survives between calls; `down`/`status`/`attach` manage the session |
| `ast in <ctid>` · `ast su <user>` · `ast ssh <t>` | every later payload runs inside that container, as that user, on that host — a **context frame**, stacked; `ast out` leaves one, `ast contexts` lists them |
| `sshq [-H t] '<cmd>'` | runs `<cmd>` in a shell on the **host** |
| `pct [-H t] <vmid> '<cmd>'` | runs `<cmd>` in a shell inside the **container** |
| `qm [-H t] <vmid> '<cmd>'` | runs `<cmd>` in a shell inside the **VM**, via the QEMU guest agent |
| `push [-H t] <vmid> <file\|-> <remote-path> [--mode 0600] [--ct\|--vm]` | streams a file in; mkdir -p, atomic, sets mode |
| `pull [-H t] <vmid> <remote-path> [local-path] [--ct\|--vm]` | streams a file out to `stage/`; compares byte counts |

All commands take one argument string in single quotes. Inside those single
quotes write whatever you like: double quotes, `$vars`, pipes, redirections,
heredocs.

`push`/`pull` route themselves: the numeric id is probed against the host
(`pct status`, else `qm status`) unless `--ct`/`--vm` says otherwise.

## The persistent session: `ast`

`ast` gives you one standing shell — on a target host or on this machine
(`ast up -H local`) — where state survives: `ast 'cd /var/log'` then
`ast 'pwd'` prints `/var/log`. And it behaves like a local command:

```
ast 'whoami' | grep -o neil        # local pipes, real stdout
ast 'make' --timeout 600           # long commands get a longer leash
printf data | ast 'cat > /tmp/f'   # stdin arrives too
ast 'test -f /tmp/f' && echo yes   # the exit code is the payload's exit code
```

The agent never sees the machinery (that's the point): under the hood one
tmux session runs each call as a brace group with the streams redirected to
nonce files, and the wrapper fetches those files back — over the control
socket for remote targets, directly for `local`. No pane scraping, no prompt
parsing, no scrollback limit: binary stays byte-exact, stdout and stderr stay
separate, and arbitrary output sizes stay intact. The pane exists so a human
can `ast attach` and watch everything the session does, un-buffered.

Two semantic edges worth knowing:

- **bare `exit` in a payload** returns its exit code faithfully (a per-call
  EXIT trap writes the result marker), and the session ends. The next call
  says 91 and `ast up` restarts it.
- **timeout** sends Ctrl-C into the session first — the running command dies,
  the session survives — then exits 124.

And one that is not a bug: **an interactive child cannot hold the session**.
`pct enter`, `sudo -i`, a bare `bash` — their stdin is the payload file, so they
see EOF and exit, and a nested shell's files sit where the wrapper cannot read
them. That is why context changes are verbs here, not children.

## Changing context: `ast in`, `ast su`, `ast ssh`

`cd` and `export` survive because the shell survives. Context survives the same
way: `ast in`, `ast su`, `ast ssh` push a **frame**, `ast out` pops the top one,
`ast contexts` lists the stack.

```
ast in 103                      # every later call runs via pct exec 103
ast su deploy                   # … as deploy, inside the container
ast 'cd /srv/app && git pull'   # cwd is kept per frame, so the next call starts here
ast contexts                    # contexts=ct:103 > su:deploy
ast out                         # leaves the su frame; still container 103
ast out                         # leaves the container; back in the session shell
ast contexts                    # contexts=none (payloads run in the session shell)
```

Frames are plain argv hops — `sudo -iu deploy -- bash -s`, `pct exec 103 --
sudo -iu deploy -- bash -s` — and the payload still arrives as a script on
stdin, so no quoting is added or lost on the way through. Which means:

- **the frame is proven when it is created.** `ast in 999`, a user with no
  sudo, an unreachable host: the probe fails, the frame is dropped again, exit
  1, `context unchanged`. A wrong id never leaves a stack that every later call
  dies in.
- **each frame keeps its own cwd** (a state file inside that context), and
  leaving it does not touch the frame below.
- **stdin data cannot reach a payload inside a frame** — stdin carries the
  payload there — so `printf x | ast 'cat > f'` inside a frame is refused
  (exit 2) instead of quietly writing nothing. Put the data in the command, or
  `push` it.
- Frames belong to the `ast` session only. `pct`/`qm`/`sshq`/`push`/`pull` still
  name their own target, and `ast up`/`ast down` clear the stack.
- `ast ssh <target>` from a **local** session goes through the human's control
  socket (fail-closed, exit 90 without it). From a remote session there is no
  socket on the session's host, so the hop rides that host's own ssh keys — and
  `ast ssh` says so on stderr before it starts.

`ast` needs `tmux` (the other five commands do not). And it is **ergonomics,
not enforcement**: the session executes whatever payload it is handed. Safety
comes from the permission layer around it (`docs/permissions.md`) and from
far-side RBAC — not from the wrapper.

## `pct` and `qm`, and the real `pct` and `qm`

These wrappers share names with Proxmox's own binaries, deliberately, because
that is the shape people reach for. Two guards keep it honest:

- `setup.sh` and `shell-env.sh` put this directory at the **end** of PATH, so on
  a genuine Proxmox host `/usr/sbin/pct` and `/usr/sbin/qm` win.
- both refuse unless argument 1 is numeric, so `pct list` or `qm list` fails
  loudly instead of quietly doing something else.

`pct` guarantees the `--` that Proxmox's `pct exec` needs, and puts your shell
inside the guest. `pct exec 103 -- printf x > /root/f` writes the file on the
**host**; `pct 103 'printf x > /root/f'` writes it in the **container**. That
single distinction caused most of the pain in the session that motivated this.

## Full VMs: the guest agent is the door

`qm terminal <vmid>` is an interactive console — outside this design (no tty,
no typing). The headless counterpart is `qm guest exec`, and `qm '<cmd>'` wraps
it: the guest agent runs the command and answers with one JSON blob, which the
host end decodes so stdout, stderr and the guest's **exit code** all arrive
like they do for `pct`. It needs two things:

- `agent=1` in the VM config (Devices → QEMU Guest Agent), and
- `qemu-guest-agent` installed and running inside the guest.

If either is missing the command fails with a message saying so — it does not
fall back to guessing.

`push` to a VM stages the bytes on the host, then copies them in with
`qm filemap`; `pull` fetches the file through the agent. One caveat: the agent
caps command output, so a VM `pull` of a very large file fails the byte-count
check rather than returning a silently short file. Split it, or stage to the
host first.

## Streaming files, not typing them

Files get authored locally, staged, then pushed in one piece:

```
push 103 stage/app.env /root/app/.env --mode 0600
push 100 stage/search.conf /etc/nginx/sites-available/search.conf --mode 0644
push 101 stage/app.env /etc/app/.env --mode 0600      # a VM
pull  100 /etc/nginx/sites-available/somehost.conf
```

`push` stages into a temp file on the guest and `install`s it, so a file appears
complete or not at all, and prints only mode and byte counts — never contents.
`pull` measures the remote size first and errors out if the local file is short.

## Secrets

- `agent-shell-tools.conf` is gitignored; the committed example has placeholders.
- `stage/` is gitignored. A secret belongs in a staged file with mode 0600, or
  typed by a human. Never in a command line, a README, or chat.
- Neither `push` nor `pull` prints file contents, so piping a secret through
  them does not expose it.

## Exit codes

| Code | Meaning |
|---|---|
| 90 | no live master socket — a human must open it |
| 91 | the `ast` session is down or gone (`ast up` to start, human re-opens the socket if the target is remote) |
| 124 | `ast` payload exceeded its timeout; Ctrl-C was sent to the session first |
| 3 | `ast` needs tmux and it is not installed |
| 2 | usage error: bad flags, non-numeric VMID, unknown target, payloads ending in `&`, `\|` or `\`, stdin data inside a context |
| 1 | local failure (missing file, size mismatch, bad `--mode`, id is neither CT nor VM, guest agent down, a context that failed its probe) |
| other | the remote command's own status, passed through (for `qm`: the **guest's** status, decoded from the agent's JSON) |

## Not here, on purpose

No connection handling, no credentials, no writes to Proxmox configuration.
Changing a running stack stays a human decision; these commands make the
human's typing cheaper, not optional. Interactive consoles (`qm terminal`,
`pct console`, `su -`) stay outside too — context changes go through `ast in`/
`ast su`/`ast ssh` instead, which keep every call a complete command. The line
`ast` does not cross: every call is still one **complete, reviewable command
string** and output comes back as data, never as a screen to re-read. Nobody in
this design types keystrokes into a pane and guesses what happened.

## Tests

`tests/run-tests.sh` needs no network and no live socket: it puts stub `ssh`,
`pct`, `qm` and `tmux` on PATH, points a fake target at them, and exercises
argument guards, the exit-90 path, both transports' push/pull (including
paths with spaces, single quotes and binary bytes), exit-code passthrough,
the size-mismatch failure when the guest agent's output cap bites, the full
`ast` protocol (streams, state, stdin, timeout, session death, remote target),
context frames (the hop chain, per-frame cwd, probe failure, stdin refusal),
and — when shellcheck is installed — a static pass over every script. For
real-host checks see `docs/human-tests.md`.

## Adding commands

One file in `lib/modules/`, three lines in `bin/` — `docs/modules.md` is the
contract. The `pct`/`qm` transports (`*_push_stream`, `*_pull_size`,
`*_pull_cat`) are the seam a new guest dialect plugs into.
