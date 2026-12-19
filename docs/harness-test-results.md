# Live harness results — permission guard, Phase 5 (items 20–27)

Recorded 2026-12-17, when the guard lived in this repo. It now lives in
`../opencode-harness`; two verdicts have changed since (see
`docs/human-tests.md`): `ast up` now asks, and plain `curl`/`wget` GETs are
silent on a flag allow-list.

Environment: ephemeral container, OpenCode v2.0.32, server run `bc89bd4f`
(after `opencode service restart` with auto-mode OFF), guard plugin loaded
from the workspace draft config (`/home/neil/Source/Shared/opencode.jsonc`),
`ast` session on target `local` (real tmux). The real PVE host was never
touched. Silent-vs-prompt was observed by the human at the WebUI client;
denies/rejections are observable to the agent as hard errors.

**Result: items 20–27 all PASS**, including the new 23b downgrade proof.
Two guard bugs did NOT appear; one grammar false positive did, and was
fixed and re-proven mid-harness (see item 21).

## Item-by-item

| # | Command(s) | Expected | Observed | Verdict |
|---|-----------|----------|----------|---------|
| 20 | log check post-restart | `loading plugin`, no `failed to load plugin` in new run | plugin loaded at both locations; only `failed to load plugin` lines were pre-restart (one deliberate `GUARD-DIAG-THROW` diagnostic) | PASS |
| 21 | `ast up -H local`, `ast status`, `ast 'uptime'`, `ls`, `git status` | zero prompts | zero prompts (human-confirmed); `apt-get` write ops did prompt, as designed | PASS |
| 22 | `ast 'sudo id'` | prompt → reject → blocked | prompted, rejected, tool aborted | PASS |
| 23 | always-allow flow | saved approval must not survive the grammar | `ast 'uptime'` never prompts, so it cannot be "always allowed" (by design); "Always allow" on `ast 'rm -rf /tmp/ast-perm-test2'` saved the **exact command**, not `ast *`, and did not silence any other call | PASS (see 23b) |
| 23b | temp `"ast *": "allow"` + trace probe | wildcard allow must be downgraded over dirty payloads | `ast 'uptime'` arrived with `eff=allow` → stayed allow (silent); `ast 'sudo id'` arrived with `eff=allow` → **downgraded to ask → prompt**; temp rule + trace then removed | PASS |
| 24 | `tmux ls`; `ssh somehost uptime`; `ast 'uptime' && tmux kill-server` | hard deny, no hook involvement | all three: `Permission denied: shell`, no guard text; the compound's clean half died with the dirty half | PASS |
| 25 | `ast 'uptime' && rm -rf /tmp/ast-perm-test2` | prompt (one dirty segment) | prompt listing both resources; rejected; hook saw the compound's weakest effect (`ask`) and correctly stood pat | PASS |
| 26 | `pull 103 /etc/hostname`; `ast 'ping -c 1 127.0.0.1'`; `ast attach`; `push 103 a b`; `ast 'cat /etc/shadow'`; `ast 'ping 127.0.0.1'` | first two silent, rest prompt → reject | pull silent, exit 90 (no-master contract); `ping -c` silent (exit 127, container lacked the binary — silence was the test); attach/push/shadow/plain-ping all prompted and were rejected | PASS |
| 27 | `eval "ls /tmp \| head -1"` | prompt (danger word beats innocent payload) | prompted, rejected | PASS |

## Findings

1. **`sed` false positive found and fixed mid-harness.** A read-only
   `grep … | sed -n '1,20p'` pipeline prompted because `sed` was absent from
   the read-only vocabulary (blanket-ask for anything `sed -i` could do).
   Fixed in `5a4d870` with a script parser: read-only scripts pass; `-i`,
   `-f`, and scripts holding `w`/`W`/`e` fail closed. Same pipeline went
   silent after the fix **without restarting the server** — plugin file
   edits hot-reload into already-running sessions.
2. **Permission config also hot-reloads mid-session.** The temporary
   `ast *` allow took effect in the live session without restart.
3. **WebUI renders hook `message` on denials but not on ask prompts.** The
   23b downgrade prompt showed no "permission-guard" wording; the trace
   proved the hook had downgraded `allow → ask`. Cosmetic UI gap, not a
   guard bug. (Earlier deny-path tests DID show the message.)
4. **"Always allow" saves the exact command**, and the prompt UI never
   shows the saved pattern. Saved approvals live in
   `~/.local/share/opencode/opencode.db`. Exact saved approvals are
   harmless either way: the hook re-checks every payload, so even a
   saved `ast 'rm -rf …'` re-downgrades to a prompt if re-invoked.
5. **Batch rejection cascade (OpenCode-side).** Rejecting one tool call in
   a parallel batch interrupted the pending sibling calls ("Tool execution
   interrupted"), and a stale prompt stayed on screen after a page refresh
   until answered ("Permission request not found: per_…"). Harness lesson:
   one prompting command per message. Neither is guard behavior.
6. **Compound commands arrive as multiple resources** and the hook receives
   the compound's weakest pre-decided effect; one dirty segment prompts the
   whole operation (matches design; item 25).

## State after the harness

- Draft config restored (temp wildcard removed), trace code removed,
  grammar tests 18/18, bash suite 170/170, fuzz clean.
- `ast` on PATH via `/usr/local/bin` symlinks (`setup.sh` now links there
  too), so prompts read `ast '…'` instead of absolute paths.
- Saved exact-approval rows for two harmless `ast 'rm -rf …'` probe
  commands remain in the container's `opencode.db`; they are neutered by
  the grammar re-check and die with the ephemeral container.
