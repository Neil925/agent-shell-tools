// index.js — OpenCode server plugin: wires grammar.js to the permission
// evaluate hook.
//
// Contract (OpenCode V2 docs + live-verified on v2.0.32):
//   - the hook runs AFTER the configured permission rules and BEFORE the
//     tool action or the confirmation prompt;
//   - it sees every `allow` and `ask` decision — a configured `deny` is
//     final and the hook is never invoked for it;
//   - the hook may rewrite the effect in either direction: upgrade a clean
//     `ask` to `allow`, or downgrade a wildcard/saved-approval `allow` back
//     to `ask` with a `message` the human sees;
//   - compound commands arrive as MULTIPLE resources (one per split
//     subcommand) — decideShell requires all of them clean for silence, and
//     one dirty resource poisons the whole operation.
//
// So the layering is: config baseline `shell * -> ask` (fail closed if this
// plugin ever dies), policies deny tmux/ssh (untouchable by repo configs),
// and this hook is the only thing that grants silence — and it grants it
// only for payloads grammar.js can PROVE read-only. A saved "always allow"
// stores a shell prefix like `ast *`; the hook is what neuters it, checking
// every payload against the grammar on every call.
//
// Exports the plain {id, setup} shape (what Plugin.define returns) and
// imports nothing but grammar.js — a local plugin dir needs no npm install.
// Verified live: the loader resolves this via package.json exports, calls
// setup, and logs thrown setup errors as `failed to load plugin` — which is
// why registration failures below are NOT swallowed: a silently missing
// guard is worse than a loudly failed load that falls back to baseline ask.

import { decideShell } from "./grammar.js";

const log = (...a) => console.log("[permission-guard]", ...a);

export default {
    id: "agent-shell-tools.permission-guard",
    async setup(ctx) {
        const reg = await ctx.permission.hook("evaluate", async (event) => {
            try {
                if (event.action !== "shell") return;
                const d = decideShell(event.resources, event.effect);
                if (!d) return; // rules already decided; nothing to say
                event.effect = d.effect;
                event.message = d.message;
                log(`${event.effect}: ${event.resources.join(" ; ")} — ${d.message}`);
            } catch (err) {
                // Fail closed: a grammar crash must never hand out an allow.
                // Escalate to ask and tell the human why.
                event.effect = "ask";
                event.message =
                    "permission-guard: could not evaluate this command (" +
                    (err && err.message ? err.message : String(err)) +
                    ") — asking instead of trusting the rules.";
                log("evaluate crashed:", err);
            }
        });
        log("active: grammar decides every shell allow/ask");
        return async () => {
            if (reg) { try { await reg.dispose(); } catch { /* teardown is best-effort */ } }
        };
    },
};
