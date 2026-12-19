# Permissions: what this layer lets these tools run

The guard itself — payload grammar, permission modes, the `evaluate` hook, the
global config — lives in the sibling repo **`../opencode-harness`**
(`Neil925/opencode-harness`). Read it there:

- `docs/permissions.md` — the four layers and why each exists
- `docs/matrix.md` — every action × mode, decided
- `plugins/permission-guard/` — grammar, modes, tests

This page is the contract from the tools' side: what the verbs of `ast`, `sshq`,
`pct`, `qm`, `push`, `pull` are allowed to look like.

## Why pattern rules cannot be the boundary

Every tool here takes a quoted payload that a shell re-parses later — in a tmux
session (`ast`), in a guest (`pct exec … sh -c`), over SSH (`sshq`).

```
shell: ast *          # "allow ast with anything"
```

matches `ast 'sudo rm -rf /'`: the wildcard never sees through the quotes and
the session re-parses the payload later. So the boundary is a grammar hook plus
the human prompt, and pattern rules only widen the gate for provably clean
commands or close doors outright.

`ast` and `sshq` are never blocked by the `tmux *` / `ssh *` denies: those match
command text beginning with `tmux `/`ssh `, and these tools reach the host over
a control socket the human opened, not through the shell tool.

## Verbs

| invocation | verdict | note |
|---|---|---|
| `ast status`, `ast down`, `ast out`, `ast contexts` | allow | read-only, or one step back |
| `ast up` | ask | opens a session on another machine; dirty, so no wildcard silences it |
| `ast in <ctid>`, `ast su <user>`, `ast ssh <t>` | ask | every later payload runs there; dirty, so no saved approval silences the switch |
| `ast attach` | ask | a human takes the pane |
| `pct`/`qm <id> enter`, a payload that starts a shell | ask | an interactive child sees EOF; the reason names the frame verbs |
| `ast '<cmd>'`, `sshq '<cmd>'`, `pct`/`qm <id> '<cmd>'` | verdict of `<cmd>` | the payload is what gets judged |
| `push …` | ask | always a write |
| `pull <id> <path>` | verdict of the read | silent for ordinary paths |

Payloads are stricter than bare commands on purpose: they are re-parsed inside a
live session, so `$`, newlines and `#` are banned there, and a secret path in a
payload (`/etc/shadow`, `~/.ssh/*`) is always dirty.

A frame does not change any verdict. After `ast in 103`, `ast 'rm -rf /'` is as
dirty as it was on the host. What it changes is where the payload runs, which the
card cannot show — so the switch itself asks, and `ast contexts` is the first
thing to check in a session you did not set up.

## Always asks

- `push`, `ast up`, `ast attach`
- any payload naming a credential path, even with `cat`
- payloads the grammar cannot parse, and verbs it does not know
- `sed -i` / `sed -f`, and any sed script holding `w`, `W`, `e`
- `ping` without `-c`, `tail -f`, `docker logs -f` — they would hang the session

A false ask costs one keypress; a false allow costs a server. The tables lean
strict deliberately.

## If the guard dies

The global config keeps `shell * -> ask` as a floor, so a missing or crashed
plugin means every shell command asks. Silence is earned by the grammar, never
by fallback — and the far side (a dedicated user plus a sudoers argv allowlist,
phase C in `docs/far-side-rbac.md`) is the boundary under all of it.
