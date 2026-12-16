# Adding a module

A module is one file in `lib/modules/<name>.sh` plus a three-line entrypoint in
`bin/<name>`. Everything else — the socket, the config, the target registry,
the fail-closed check — is core and already written.

## The entrypoint

Every `bin/<name>` is exactly this:

```bash
#!/usr/bin/env bash
# <name> — one-line description.
set -euo pipefail

. "$(dirname -- "$(readlink -f -- "${BASH_SOURCE[0]}")")/../lib/common.sh"

load_module <name>
<name>_main "$@"
```

Then add `<name>` to the `for cmd in ...` list in `setup.sh`.

## The module

`lib/modules/<name>.sh` is sourced by `common.sh` (so `load_module` nests: a
module may load other modules — `push` loads `pct` and `qm` to borrow their
transports). It defines:

- **`<name>_main`** — the whole command. If the command takes flags, call
  `parse_pre_opts "$@"` first and restore the positionals with
  `set -- "${_ast_argv[@]}"`. It consumes `-H <target>`, `--ct` and `--vm` in
  any leading order, sets `$_opt_target` and `$_opt_guesttype` (empty when the
  flag was not given), and leaves everything else in `_ast_argv`. Flags that
  belong to one command only (`--mode` for `push`) are parsed in that command's
  own loop instead, and may sit after the positionals. Then validate arguments
  (usage errors: print to stderr, `exit 2`), call `resolve_target
  "$_opt_target"`, then `require_master`, then do the work.
- **transport functions** named `<name>_*` if other commands should be able to
  reuse them. The two contracts `push`/`pull` already consume:

  | function | contract |
  |---|---|
  | `<t>_push_stream <vmid> <remote-path> <mode>` | bytes arrive on stdin, land at remote-path with that mode, print a `remote: mode= bytes= path=` line |
  | `<t>_pull_size <vmid> <remote-path>` | print the remote byte count |
  | `<t>_pull_cat <vmid> <remote-path>` | stream the remote file to stdout |
  | `<t>_sh <vmid> <command>` | run a shell string inside the guest (pct/qm both define one) |

  A new guest dialect (LXD, Incus, a plain ssh'd VM…) is one module defining
  these four, plus a branch in `detect_guest_type` so the id gets classified.

## Rules the core enforces by convention

- **Only `sock_ssh` talks to the host** — with one documented exception:
  `ast`'s session spawn (`tmux new-session ... ssh -tt -S ...`), because a
  ControlMaster multiplexed session needs its own `ssh` call shape. It is one
  call site in `_ast_up`, it still resolves through `resolve_target`/
  `require_master`, and every fetch/poll `ast` does goes through `sock_ssh`.
- **Commands take one argument string in single quotes**; quote it into the
  remote with `rq`, never by hand. Compose remote scripts with a heredoc the
  way `pct_push_stream` does — the bytes of the script are then local, the
  execution is remote, and no second quoting layer appears inside the guest
  unless a transport asks for one (`qm guest exec` passes argv for exactly
  this reason).
- **Exit codes**: 90 no live master (from `require_master`), 2 usage, 1 local
  failure, anything else is the remote command's own status passed through.
  `ast` extends the contract with 3 (tmux missing), 91 (session down) and 124
  (timeout, after Ctrl-C).
- **Never print file contents**, never open a connection, never touch a tty —
  the single sanctioned tty is the `ast` tmux session itself: the agent never
  reads the pane (streams round-trip through nonce files); only a human who
  runs `ast attach` looks at the screen.

## Session state, not just calls

`ast` is the first module with state between invocations: a tmux session plus
a state file (`$AST_STATE_FILE`, default under `$XDG_CONFIG_HOME`). The
pattern to copy if you ever need another: state written once at `up`, read
per call, every failure path exits with the documented code rather than
guessing, and the readiness probe at `up` time means a broken session never
pretends to be up.

## Help

`common.sh` also exports `$here` (repo root — use it for repo-relative paths
like `stage/`) and `die`. Read `lib/common.sh` first; it is short and it is
the whole core.
