# Permissions: how the agent gets to run commands without babysitting

The one-line summary:

> **Wildcards never touch a re-parsed payload. Anything the grammar does not
> positively recognize goes to a human.**

Goal (the user's words, kept faithful): never rely on auto-mode, yet only ever
be prompted for things that can *truly* be dangerous. The threat model is
"agent makes mistakes or gets tricked", not "agent is malicious".

## Why plain rules cannot do this

Permission rules match the raw command text with whole-value wildcards. Every
tool in `bin/` takes a quoted PAYLOAD that a shell re-parses later — in a tmux
session (`ast`), in a guest via `pct exec … sh -c` (`pct`), over SSH (`sshq`).
A rule like:

```
shell: ast *            # "allow ast with anything"
```

happily matches `ast 'sudo rm -rf /'` — the wildcard never sees through the
quotes, and the session shell re-parses the payload later. Pattern rules
cannot be the security boundary for payloads. Exact-match rules (no wildcards
in payload position) are safe but unusable as a daily surface.

So the boundary is a **grammar hook plus the human prompt**, and rules only
ever *widen the gate for provably clean commands* or *close doors outright*.

## The three layers

| # | Layer | Lives in | Job |
|---|-------|----------|-----|
| 1 | Config rules | `opencode.jsonc` → `permissions` | Fail-closed floor (`shell * -> ask`) + final denies (`tmux`, `ssh`) |
| 2 | Grammar hook | `plugins/opencode-permission-guard/` | Silently allow provably read-only commands; downgrade anything dirty that a wildcard or saved approval let through |
| 3 | Policies | `opencode.jsonc` → `policies` | Hard-deny `tmux`/`ssh` after saved approvals; immune to repo-config tampering |

OpenCode's merge order makes this stack: project rules append after global
(last match wins); saved "always allow" approvals act like appended project
allows; policies evaluate after all of that and only ever turn things into
`deny`; then the `evaluate` hook may rewrite `allow`↔`ask` — a configured
`deny` is final and the hook never sees it.

### Layer 1 — config rules (the floor)

```jsonc
{ "action": "shell", "resource": "*", "effect": "ask" }     // fail-closed floor
{ "action": "shell", "resource": "tmux *", "effect": "deny" }  // ast is the only door
{ "action": "shell", "resource": "ssh *",  "effect": "deny" }  // to the PVE host
```

- The `ask` floor means **if the plugin ever dies, every shell command asks.**
  Silence is earned by the hook, never by the fallback.
- `deny` rules are final: the hook is not invoked for them, and a saved
  approval can never override them. A pattern ending in ` *` also matches the
  bare command.
- Scanner coupling caveat (V2 docs, softened in practice): the docs say that
  with any `shell` deny rule present, commands the scanner *cannot* parse
  fail with a scanner error instead of asking as one whole command. Tested
  on v2.0.32 in-container: `eval "…"` and heredocs and `$(…)` and `bash -c`
  all parse and run fine with the denies active — so the practical cost is
  smaller than the docs imply; genuinely malformed syntax is the remaining
  suspect. Worth checking live (human-tests item 27).
- "Allow always" at a prompt saves a **shell prefix** (e.g. `ast *`) for the
  project. That is exactly the wildcard-hole reopening — which is why layer 2
  re-checks payloads on every call, not just at approval time.

### Layer 2 — the grammar hook (the decider)

`plugins/opencode-permission-guard/` registers a `ctx.permission.hook("evaluate")`
callback: it runs *after* configured rules and saved approvals, *before* the
action runs or the prompt is shown, and may rewrite `effect` in either
direction. `grammar.js` is a pure, dependency-free module — the whole safety
decision is one inspectable page.

Per resource string it produces one verdict:

| Verdict | When | Effect |
|---------|------|--------|
| `safe` | Session verbs (`ast up [-H t]`, `ast down/status`); tool calls whose payload parses strictly: every segment a read-only verb, no substitutions, redirections, backgrounding, newlines, `#`, or credential paths; local read commands | upgrades `ask` → `allow` (silence) |
| `dirty` | Tool call fails the strict parse; destructive tokens (`sudo`, `rm`, `curl`, `bash`, …); write subcommands (`systemctl stop`, `git push`, `docker exec`, …); `find -exec`; credential paths (`~/.ssh`, `.env`, `*.pem`, …); substitution anywhere; `push`; `ast attach` | downgrades `allow` → `ask`, with the reason shown in the prompt |
| `safe` (sed) | `sed` only through its script parser: `-n '1,20p'`, `s/x/y/`-style filtering whose script provably contains no `w`/`W`/`e` command | upgrades like any read |
| `unknown` | Ordinary local commands the vocabulary doesn't cover | whatever the rules decided stands (`ask` stays `ask`) |

Consequences worth internalizing:

- **A saved `ast *` approval is neutered**: the next `ast 'sudo …'` is dirty →
  downgraded → prompted, with "a wildcard or saved approval allowed this…"
  as the reason. The prompt only ever appears for genuinely dangerous or
  unrecognized payloads.
- **Clean compound commands split fairly**: the scanner gives the hook one
  resource per subcommand; ALL must be clean for silence; one dirty resource
  forces a human on the whole operation.
- **Fail-closed everywhere**: plugin fails to load → no hook → floor asks;
  registration fails → asks; a crash *inside* evaluate escalates that command
  to `ask` with a message instead of trusting the rules. The verdict logic is
  idempotent, so even a double-registered hook decides the same thing twice.
- `decideShell` never returns `deny` — that's the rules'/policies' job; the
  hook's whole power is "silence the clean, expose the dirty".

The vocabulary deliberately mirrors the tools' own surface: the payload
allowlist matches what `lib/modules/ast.sh`, `pct.sh`, `sshq` accept as reads.
**If a module's surface changes, the grammar tables AND
`grammar.test.js` change in the same commit** — same rule as the module
contract in `docs/modules.md`.

### Layer 3 — policies (tamper-resistance)

```jsonc
"policies": [
  { "action": "tool.use", "resource": "shell:tmux *", "effect": "deny" },
  { "action": "tool.use", "resource": "shell:ssh *",  "effect": "deny" },
]
```

A cloned repo could ship its own `opencode.jsonc` inside a subdirectory and
append permission *allows* — outer-scope policies are evaluated later than
inner-scope rules and after saved approvals, so these denies survive that.
For full-machine strength, put the same entries in the **global** config
(`~/.config/opencode/opencode.jsonc`).

Note: the `policies` config shape is newer than the rest of this design;
verify it loads on the running version during the live harness (the plain
deny rules in layer 1 carry the same commands regardless).

## What always asks, by design

- `push` (writes files), `ast attach` (a human action), `exit` payloads
- any payload naming a credential path, even with `cat`
- payloads the grammar can't parse, and verbs it doesn't know (`env`,
  `export`, interactive tools…)
- `sed -i` / `sed -f` (rewrites files, or runs a program we can't inspect),
  and any sed script holding `w`, `W`, `e` (write-file, execute) or a shape
  the script parser can't fully trace
- `ping` without `-c` (would hang the session), `tail -f`, `docker logs -f`
- raw `scp`/`sftp` (deny them in config too if you want them gone)

False asks are expected occasionally (e.g. `grep sudo notes.txt` trips the
danger-word list). A false ask costs one keypress; a false allow costs a
server. The tables lean strict on purpose.

## Testing

```sh
cd plugins/opencode-permission-guard
node --test        # table tests: safe table, bypass checklist, contract (~110 cases)
node fuzz.js       # classify() must never throw, whatever the scanner hands it
```

Both run automatically in `tests/run-tests.sh` when `node` exists. The bypass
list in `grammar.test.js` is a checklist, not a smoke test: any new row that
lands on `safe` without a human reading it is a bug.

The live end-to-end harness (real prompts, auto-mode off) is Phase 5 — items
20+ of `docs/human-tests.md`.

## Known limits — honest

- The grammar is a **gate, not a sandbox**. `ast`/`pct`/`qm` run with the
  identity of the human-opened session; a grammar bug or a prompt rubber-stamp
  means the agent has whatever that shell can do. Far-side RBAC (dedicated
  user + sudoers allowlist, phase C) is the hard boundary; `docs/modules.md`
  keeps the door open for it.
- The hook sees one evaluation per tool call — it cannot correlate a
  *sequence* of individually clean payloads into an escalating story.
- Verdicts are about *text*, not semantics: `cat /var/log/consent.txt` is a
  read of whatever that file happens to contain.
- Far-side RBAC (phase C, designed in `docs/far-side-rbac.md`) is the hard
  boundary under all of this; until it is built, `ast`/`pct`/`qm` run with
  the human session's full authority.
