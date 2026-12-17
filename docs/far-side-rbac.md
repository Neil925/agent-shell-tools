# Far-side RBAC (phase C) — the boundary that can't be talked around

Status: **design only, not built.** This is the long-term answer to
"what if the agent-side stack is fully bypassed" — a grammar bug, a rubber-
stamped prompt, a future tool with no grammar coverage. The permission
layers (`docs/permissions.md`) protect the *command text*; this protects the
*account on the other side of the socket*, where sudo matches **argv**, not
shell string. Nothing the agent types can talk around an argv rule.

## The current trust picture

The human opens the ControlMaster socket as their admin user. Everything
`ast`/`pct`/`qm`/`sshq` do runs with that admin's full authority. Today the
only net under that is agent-side (grammar + prompt + deny). Phase C puts a
second net under it.

## Design

1. **Dedicated `agent` user on the PVE host.** The human's admin socket stays
   as-is for the human. The agent's tooling talks over a socket owned by
   `agent`, whose key is authorized for the admin account via
   `/etc/ssh/sshd_config.d/` + `Match User agent` restrictions
   (`ForceCommand`, `PermitTunnel no`, no port forwarding) — or simpler:
   `agent` logs in directly with its own key and gets privileges only via
   sudo. The `agent-shell-tools` conf gains a target pointing at the
   agent-user socket; nothing in the tools changes — they never authenticate.

2. **sudoers verb allowlist (the core).** `agent` may run only named
   binaries with fixed argument prefixes:

   ```
   agent ALL=(root) NOPASSWD: /usr/sbin/pct exec * -- sh -c *,
   agent ALL=(root) NOPASSWD: /usr/bin/qm guest exec * -- *,
   agent ALL=(root) NOPASSWD: /usr/sbin/pvesh get *,
   agent ALL=(root) NOPASSWD: /usr/bin/systemctl status *,
   agent ALL=(root) NOEXEC: /usr/bin/sudo
   ```

   - `pct exec 103 -- sh -c '<payload>'` matches on argv: the *shape* is
     fixed; the payload is one argv element sudo never re-parses. Writes
     inside the payload still execute in the guest as root — so pair this
     with guest-side least privilege for anything that matters, and keep the
     agent-side grammar as the *intent* check. The sudoers net's real job is
     making host-level destruction impossible, not guest semantics.
   - Read-only verbs (`pvesh get`, `systemctl status`) get full prefixes;
     mutating verbs (`pct set`, `qm stop`) are simply absent → fail remotely
     even if every agent-side layer is defeated.
   - `NOEXEC: sudo` blocks `sudo sudo -sh` tricks.

3. **The `ast` session runs as `agent`, not the admin.** The tmux session
   `ast` drives is just a shell — start it under the agent account
   (`sudo -iu agent` once at session start, or the socket's ForceCommand
   lands there directly). The `{ payload }` protocol, nonce files, and trap
   semantics are account-agnostic; `docs/modules.md` exceptions in `ast.sh`
   would need the tmp dir chosen per-user (`/tmp/agent-shell-tools-<uid>`,
   already the convention).

4. **Write ops cross a different line.** `push`/`pull` under phase C ride
   `sudo tee`/`sudo cat` on fixed paths instead of whole-disk reach, e.g.
   `sudo tee /srv/agent-drop/*` — a directory whitelist enforced by sudoers,
   not by prompt discipline.

## What this buys, precisely

| Bypass of agent-side layer | Today | With phase C |
|---|---|---|
| grammar bug marks `pct destroy` safe | prompt gone, host destroyed | sudo refuses: verb absent from argv list |
| rubber-stamped prompt ("yes to all") | full admin | only allowlisted verbs |
| new future tool with zero grammar | unprotected | account still can't write outside sudoers |
| payload writes inside a guest | guest root | guest root — unchanged; mitigate per-guest |

## Open questions for the real host (do them in phase C, not here)

- Does the human want the agent socket as a *second* ControlPath (shared
  sshd session semantics) or a plain second login? Second login is simpler
  and survives admin reboots of their socket.
- `pct exec … -- sh -c *` as a sudoers wildcard: `*` matches one argv
  element — verify `sudoers(5)` glob behavior against payloads containing
  spaces *within* one element (it does match; re-verify on the host's sudo
  version before trusting).
- Audit: `agent`'s sudo runs already land in `/var/log/auth.log`; wire a
  cheap alert on refused lines — refusals are exactly "the agent-side net
  leaked."
