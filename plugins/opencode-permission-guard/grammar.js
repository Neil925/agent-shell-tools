// grammar.js — the payload grammar for the OpenCode permission guard.
//
// Pure functions: no imports, no I/O, no timers. The whole safety decision
// fits on pages a human can read and a machine can prove with table tests.
//
// The problem it solves: OpenCode permission rules are whole-value wildcards
// over raw command text, and the shell tools (ast/pct/qm/sshq) take a PAYLOAD
// that some shell re-parses later. A rule like `ast *` would happily match
// `ast 'sudo rm -rf /'` — the wildcard never sees through the quotes. So:
//
//   - anything tool-shaped is RE-PARSED here, strictly, quote by quote;
//   - only a payload provably made of read-only commands — no substitutions,
//     redirections, backgrounding, or secret paths — is upgraded to `allow`;
//   - anything tool-shaped that fails the strict parse is `dirty`: an existing
//     `allow` (config wildcard or saved "always allow") is DOWNGRADED to ask,
//     with the reason shown to the human;
//   - anything not tool-shaped is only downgraded when it matches a
//     destructive-token pattern; ordinary unknown local commands stand as the
//     configured rules decided them.
//
// This is a conservative GATE, not a sandbox — far-side RBAC and the human
// stay the last line, same philosophy as the tools themselves.

"use strict";

// ---------------------------------------------------------------- vocabulary

// The tools whose payload a shell re-parses. Anything starting with one of
// these words gets parsed strictly here.
export const TOOL = new Set(["ast", "pct", "qm", "sshq", "push", "pull"]);

// Words that never belong in a read-only command line, checked against every
// token's basename — so `grep sudo x` asks too. Over-strict on purpose: these
// exist to downgrade a saved `toolname *` approval, and a false ask is cheap.
const DANGER_WORD = new Set([
    "sudo", "su", "doas", "runuser", "pkexec",
    "rm", "rmdir", "mv", "cp", "ln", "touch", "mkdir", "dd", "mkfs", "fdisk",
    "parted", "wipefs", "mkswap", "sgdisk", "truncate", "tee", "install",
    "patch", "awk", // sed is in VERB but with a script parser (see sedSafe):
                    // only truly read-only scripts are auto-allowed
    "shutdown", "reboot", "halt", "poweroff", "init", "telinit",
    "kill", "pkill", "killall",
    "chmod", "chown", "chgrp", "setfacl",
    "useradd", "userdel", "usermod", "groupadd", "groupdel", "passwd",
    "chpasswd", "newusers",
    "iptables", "ip6tables", "nft", "ufw", "ipset",
    "eval", "exec", "xargs",
    "bash", "sh", "dash", "zsh", "ksh", "csh", "fish",
    "python", "python2", "python3", "perl", "ruby", "node", "php", "lua",
    "expect", "gdb", "strace", "ltrace",
    "ssh", "scp", "sftp", "rsync", "nc", "ncat", "socat", "telnet",
    "tmux", "screen", "script",
    "curl", "wget", "aria2c", "ftp",
    "dnf", "yum", "zypper", "pacman", "apk",
    "npm", "npx", "pnpm", "yarn", "pip", "pip3", "gem", "cargo",
    "mount", "umount", "insmod", "rmmod", "modprobe",
]);

// Flags that are destructive wherever they appear (find -exec etc.).
const DANGER_FLAG = new Set(["-exec", "-execdir", "-delete", "-ok", "-okdir"]);

// verb -> subcommands that write/destroy/escape. Used to downgrade a saved
// wildcard allow even when the verb itself has a read-only reading.
const SUBCMD_BAD = {
    systemctl: ["start", "stop", "restart", "reload", "reload-or-restart",
        "reload-or-try-restart", "enable", "disable", "reenable", "mask",
        "unmask", "kill", "signal", "isolate", "suspend", "hibernate",
        "poweroff", "reboot", "switch-root", "link", "revert", "set-default",
        "set-property", "daemon-reload", "daemon-reexec", "edit", "preset"],
    service: ["start", "stop", "restart", "reload", "force-reload", "enable", "disable"],
    git: ["push", "commit", "merge", "rebase", "reset", "clean", "checkout",
        "restore", "switch", "rm", "apply", "tag", "stash", "am", "cherry-pick",
        "revert", "gc", "prune", "filter-branch", "update-ref", "worktree",
        "mv", "bisect", "notes", "config"], // config special-cased: `--get` is fine
    docker: ["run", "exec", "rm", "rmi", "kill", "stop", "start", "restart",
        "pause", "unpause", "build", "pull", "push", "create", "cp", "commit",
        "import", "save", "load", "login", "logout", "prune", "update", "tag",
        "rename", "attach", "system", "volume", "network", "plugin", "swarm",
        "service", "compose"], // compose special-cased: ps|logs|config are fine
    pct: ["create", "destroy", "start", "stop", "restart", "shutdown",
        "suspend", "resume", "update", "migrate", "restore", "set", "unlock",
        "exec", "push", "pull", "config", "clone", "snapshot", "recover",
        "mp", "umount"],
    qm: ["create", "destroy", "start", "stop", "shutdown", "reboot", "suspend",
        "resume", "migrate", "restore", "set", "reset", "exec", "config",
        "resize", "disk", "import", "importdisk", "clone", "snapshot",
        "rollback", "rescue", "usbattach", "sendkeys"],
    pvesh: ["set", "create", "delete", "upload"],
    apt: ["install", "remove", "purge", "upgrade", "dist-upgrade",
        "full-upgrade", "autoremove"],
    dpkg: ["-i", "--install", "-r", "--remove", "--purge", "-P", "--configure"],
    ip: ["add", "del", "delete", "set", "change", "replace", "flush", "new"],
    kubectl: ["apply", "delete", "exec", "run", "scale", "drain", "cordon",
        "patch", "replace", "edit", "label", "annotate", "rollout", "attach",
        "cp", "create", "port-forward"],
};

// Path/filename fragments that mark a token as holding credentials — reading
// these stays human-approved even for a `cat`.
const SECRET_PAT = [
    /(^|[/\\])\.ssh([/\\]|$)/,
    /(^|[/\\])\.kube([/\\]|$)/,
    /(^|[/\\])\.env($|[.])/, // .env.example is whitelisted below
    /(^|[/\\])id_(rsa|dsa|ecdsa|ed25519)\b/,
    /authorized_keys/,
    /\bshadow\b/,
    /\.(pem|key|p12|pfx|jks|keystore)$/,
    /git-credentials/,
    /(^|[/\\])\.(netrc|pgpass)\b/,
    /my\.cnf$/,
    /htpasswd/,
    /(^|[/\\])(secrets?|credentials?|tokens?)([/\\]|$)/,
    /api[_-]?key/i,
];

// ------------------------------------------------------- read-only verb map
// verb -> rules. Absent from the map = never auto-allowed (stays ask; only a
// destructive pattern can DOWNGRADE it). `subs` checks the first non-flag
// argument; `badFlags` rejects exact tokens; `noArgs` demands zero non-flag
// args; `extra(segs)` gets the whole segment for custom checks (it must not
// repeat the subs check).

const VERB = new Map();
const plain = (names) => names.forEach((n) => VERB.set(n, {}));
const rule = (name, r) => VERB.set(name, r);

plain(["uptime", "hostname", "uname", "df", "du", "free", "ps", "pwd",
    "whoami", "id", "w", "last", "lastlog", "stat", "file", "ls", "cat",
    "head", "grep", "egrep", "fgrep", "rg", "wc", "sort", "uniq", "tr",
    "nl", "column", "cut", "lsblk", "lscpu", "lspci", "lsusb", "lsmod",
    "lsof", "ss", "netstat", "dig", "host", "vmstat", "nproc", "pveversion",
    "md5sum", "sha1sum", "sha256sum", "jq", "diff", "comm", "cmp",
    "readlink", "realpath", "basename", "dirname", "tree", "echo", "printf",
    "test", "[", "journalctl", "find", "smartctl", "timedatectl",
    "loginctl", "resolvectl", "hostnamectl", "zfs", "zpool"]);

rule("date", { badFlags: ["-s", "--set"] });
rule("dmesg", { badFlags: ["-C", "--clear"] });
rule("tail", { badFlags: ["-f", "--follow"] });
rule("journalctl", {
    badFlags: ["-f", "--follow", "--flush", "--rotate", "--sync"],
});
rule("hostname", { noArgs: true }); // `hostname NEW` sets it
rule("crontab", { requireFlag: "-l" }); // -l lists; anything else edits
rule("ping", {
    extra: (segs) => segs.some((s, i) => /^-c\d+$/.test(s.w) ||
        (s.w === "-c" && /^\d+$/.test((segs[i + 1] || {}).w || ""))),
});
rule("systemctl", {
    subs: ["status", "is-active", "is-failed", "is-enabled", "show", "cat",
        "list-units", "list-unit-files", "list-timers", "list-sockets",
        "list-dependencies"],
});
rule("service", { subs: ["status"] });
rule("ip", {
    subs: ["a", "addr", "address", "r", "route", "l", "link", "n", "neigh",
        "neighbour", "rule"],
});
rule("timedatectl", { subs: ["status", "show"] });
rule("loginctl", { subs: ["status", "list-sessions", "list-users", "show"] });
rule("resolvectl", { subs: ["status", "query"] });
rule("hostnamectl", { subs: ["status"] });
rule("zfs", { subs: ["list", "get", "status", "userspace", "share"] });
rule("zpool", { subs: ["status", "get", "list", "iostat"] });
rule("apt", { subs: ["list", "policy", "show", "search"] });
rule("apt-cache", { subs: ["show", "policy", "depends", "search"] });
rule("dpkg", { subs: ["-l", "--list", "--status"] });
rule("sed", { extra: (segs) => sedSafe(segs) });
rule("pvesh", { subs: ["get"] });
rule("pct", {
    // payload-side form is `pct <id> status`, local form `pct list`:
    // the sub may sit after a numeric id
    extra: (segs) => {
        const nf = segs.slice(1).filter((t) => !t.w.startsWith("-"));
        const sub = /^\d+$/.test((nf[0] || {}).w) ? nf[1] : nf[0];
        return !!sub && ["list", "status"].includes(sub.w);
    },
});
rule("qm", {
    extra: (segs) => {
        const nf = segs.slice(1).filter((t) => !t.w.startsWith("-"));
        const sub = /^\d+$/.test((nf[0] || {}).w) ? nf[1] : nf[0];
        return !!sub && ["list", "status"].includes(sub.w);
    },
});
rule("docker", {
    subs: ["ps", "images", "version", "info", "logs", "port", "compose"],
    extra: (segs) => {
        if (segs.some((s) => s.w === "-f" || s.w === "--follow")) return false;
        const sub = segs.slice(1).find((s) => !s.w.startsWith("-"));
        if (sub && sub.w === "compose") {
            const third = segs.slice(2).find((s) => !s.w.startsWith("-"));
            return !!third && ["ps", "logs", "config"].includes(third.w);
        }
        return true;
    },
});
rule("git", {
    subs: ["status", "diff", "log", "show", "blame", "shortlog", "ls-files",
        "ls-tree", "describe", "rev-parse", "rev-list", "grep", "branch",
        "remote", "config"],
    extra: (segs) => {
        const args = segs.slice(1);
        const sub = args.find((s) => !s.w.startsWith("-"));
        if (!sub) return true;
        const rest = args.slice(args.indexOf(sub) + 1);
        if (sub.w === "config")
            return ["--get", "--get-all", "--get-regexp"].includes((rest[0] || {}).w);
        if (sub.w === "branch")
            return !rest.some((s) => /^(-d|-D|--delete|-m|-M|--move|-c|-C)$/.test(s.w));
        if (sub.w === "remote")
            return !rest.some((s) => ["add", "remove", "set-url", "rename",
                "set-head", "prune", "update"].includes(s.w));
        return true;
    },
});

// ---------------------------------------------------------------- sed parser
// sed is read-only unless a flag rewrites files (-i/--in-place), loads a
// program we cannot inspect (-f), or the script itself holds a command that
// writes (w/W) or executes (e, or the s///e flag). The scan skips s/// and
// y/// bodies, /regex/ addresses, and # comments, so ordinary filtering
// (`sed -n '1,20p'`, `sed 's/weird/wild/g'`) never trips; anything the scan
// cannot place fails closed. Only the script argument is inspected — plain
// filenames after it are data, not programs.

function sedProgramSafe(src) {
    let i = 0;
    const n = src.length;
    const delim = (d) => { // one delimited section, including its delimiters
        while (i < n) {
            if (src[i] === "\\") { i += 2; continue; }
            if (src[i] === d) { i++; return true; }
            i++;
        }
        return false;
    };
    while (i < n) {
        const c = src[i];
        if ((c === "s" || c === "y") && i + 1 < n && !/[A-Za-z0-9_\s]/.test(src[i + 1])) {
            i++;
            const d = src[i++];
            if (!delim(d) || !delim(d)) return false; // flags land in the scan
            continue;
        }
        if (c === "/") { i++; if (!delim("/")) return false; continue; }
        if (c === "#") { while (i < n && src[i] !== "\n") i++; continue; }
        if (c === "w" || c === "W" || c === "e") return false;
        i++;
    }
    return true;
}

function sedSafe(segs) {
    let seenScript = false, eNext = false;
    for (const t of segs.slice(1)) {
        const w = t.w;
        if (w.startsWith("--")) {
            if (w.startsWith("--in-place")) return false;
            continue;
        }
        if (w.startsWith("-")) {
            if (/^-[A-Za-z]*[if]/.test(w)) return false; // -i in-place, -f program file
            eNext = /^-[A-Za-z]*e/.test(w);
            continue;
        }
        if (eNext || !seenScript) {
            seenScript = true;
            if (!sedProgramSafe(w)) return false;
            eNext = false;
        }
    }
    return true;
}

// ---------------------------------------------------------------- tokenizer
// Quote-aware. Returns {segs, err, subst, newline}: segs is an array of
// segments (split on ; && || |), each an array of {w, q} tokens (w = the
// word with quotes/escapes resolved, q = was it quoted anywhere in source).
// Any command/process substitution anywhere — even inside single quotes —
// sets subst, because a payload gets re-parsed by a shell later.

export function tokenize(text) {
    const out = { segs: [], err: null, subst: false, newline: false };
    if (/\$\(|`|<\(|>\(/.test(text)) out.subst = true;
    if (/[\n\r]/.test(text)) out.newline = true;
    const flush = () => { if (out.cur.length) out.segs.push(out.cur); out.cur = []; };
    out.cur = [];
    let i = 0;
    while (i < text.length) {
        const c = text[i];
        // space only ends a word token (already complete); it never ends a
        // segment — only ; | & do, via flush()
        if (c === " " || c === "\t") { i++; continue; }
        if (c === ";") { flush(); i++; continue; }
        if ((c === "|" && text[i + 1] === "|") || (c === "&" && text[i + 1] === "&")) {
            if (!out.cur.length) return fail(out, "empty segment before '" + c + c + "'");
            flush(); i += 2; continue;
        }
        if (c === "|") {
            if (!out.cur.length) return fail(out, "dangling or empty segment at '|'");
            flush(); i++; continue;
        }
        if (c === "&") return fail(out, "background job ('&')");
        if (c === "<" || c === ">") return fail(out, "redirection");
        if (c === "'") {
            const e = text.indexOf("'", i + 1);
            if (e < 0) return fail(out, "unterminated single quote");
            out.cur.push({ w: text.slice(i + 1, e), q: true });
            i = e + 1;
            continue;
        }
        if (c === '"') {
            let j = i + 1, s = "";
            for (;;) {
                if (j >= text.length) return fail(out, "unterminated double quote");
                if (text[j] === "\\" && j + 1 < text.length) { s += text[j + 1]; j += 2; continue; }
                if (text[j] === '"') { j++; break; }
                s += text[j++];
            }
            out.cur.push({ w: s, q: true });
            i = j;
            continue;
        }
        // bare word: ends at whitespace or operator; \$ escapes, ${...} kept
        let j = i, s = "";
        while (j < text.length && !/[\s;|&<>]/.test(text[j])) {
            if (text[j] === "\\" && j + 1 < text.length) { s += text[j + 1]; j += 2; continue; }
            if (text[j] === "$" && text[j + 1] === "{") {
                const e = text.indexOf("}", j);
                if (e < 0) return fail(out, "unterminated ${}");
                s += text.slice(j, e + 1); j = e + 1; continue;
            }
            s += text[j++];
        }
        if (s) out.cur.push({ w: s, q: false });
        i = j;
    }
    flush();
    if (out.subst) return fail(out, "command or process substitution");
    if (out.newline) return fail(out, "newline in the command");
    if (!out.segs.length) return fail(out, "empty command");
    return out;
}

function fail(out, err) { out.err = err; return out; }

// ---------------------------------------------------------------- internals

// Payloads may keep state (cd), local shell commands may not; everything
// else is the same read-only vocabulary.
const PAYLOAD_VERB = new Map(VERB);
PAYLOAD_VERB.set("cd", { maxArgs: 1 });

const base = (w) => w.split(/[\\/]/).pop();
const isSecret = (w) => !/\.env\.example$/.test(w) && SECRET_PAT.some((re) => re.test(w));

const escRe = (s) => s.replace(/[.*+?^${}()|[\]\\-]/g, "\\$&");
// \b anchors work for words (`/usr/bin/rm` -> rm matches); flags like -exec
// sit between spaces, not word chars, so they need space anchors instead.
const DANGER_RE = new RegExp(
    "\\b(" + [...DANGER_WORD].map(escRe).join("|") + ")\\b" +
    "|(?:^|[\\s;|&(])(" + [...DANGER_FLAG].map(escRe).join("|") + ")(?=$|[\\s;|&)])");
const dangerInText = (text) => {
    const hit = DANGER_RE.exec(text);
    return hit ? (hit[1] || hit[2]) : null;
};

const SAFE = { verdict: "safe", reason: "read-only per grammar" };
const dirty = (reason) => ({ verdict: "dirty", reason });
const unknown = (reason) => ({ verdict: "unknown", reason });

// destructive token / write-subcommand anywhere in one segment
function segDanger(seg) {
    for (const t of seg) {
        if (DANGER_FLAG.has(t.w)) return "flag " + t.w;
        if (DANGER_WORD.has(base(t.w))) return base(t.w);
    }
    const verb = base(seg[0].w);
    const bad = SUBCMD_BAD[verb];
    if (!bad) return null;
    const args = seg.slice(1);
    if (verb === "crontab")
        return args.some((t) => t.w === "-l") ? null : "crontab without -l edits";
    const sub = args.find((t) => !t.w.startsWith("-"));
    // `pct 103 destroy` / `qm 101 config` hide the verb behind the id
    if ((verb === "pct" || verb === "qm") && sub && /^\d+$/.test(sub.w))
        return (function next() {
            const after = args.slice(args.indexOf(sub) + 1).find((t) => !t.w.startsWith("-"));
            if (after && bad.includes(after.w)) return verb + " " + after.w;
            return null;
        })();
    if (verb === "ip")
        // subsubcommands: `ip link SET` — the write verb is never first
        { const hit = args.find((t) => bad.includes(t.w));
          if (hit) return "ip " + hit.w; }
    if (verb === "git" && sub && sub.w === "branch") {
        const rest = args.slice(args.indexOf(sub) + 1);
        if (rest.some((t) => /^(-d|-D|--delete|-m|-M|--move|-c|-C)$/.test(t.w)))
            return "git branch with -d/-M destroys or moves refs";
    }
    if (verb === "git" && sub && sub.w === "config")
        return args.some((t) => ["--get", "--get-all", "--get-regexp"].includes(t.w))
            ? null : "git config without --get writes";
    if (verb === "docker" && sub && sub.w === "compose") {
        const third = args.slice(args.indexOf(sub) + 1).find((t) => !t.w.startsWith("-"));
        return third && ["ps", "logs", "config"].includes(third.w)
            ? null : "docker compose beyond ps/logs/config changes state";
    }
    if (sub && bad.includes(sub.w)) return verb + " " + sub.w;
    return null;
}

function segmentSafe(seg, map) {
    const r = map.get(base(seg[0].w));
    if (!r) return false;
    const args = seg.slice(1);
    const nonFlags = args.filter((t) => !t.w.startsWith("-"));
    if (r.noArgs && nonFlags.length) return false;
    if (r.maxArgs !== undefined && nonFlags.length > r.maxArgs) return false;
    if (r.badFlags && args.some((t) => r.badFlags.includes(t.w))) return false;
    if (r.requireFlag && !args.some((t) => t.w === r.requireFlag)) return false;
    if (r.subs && !(nonFlags[0] && r.subs.includes(nonFlags[0].w))) return false;
    if (r.extra && !r.extra(seg)) return false;
    return !args.some((t) => isSecret(t.w));
}

// target names for -H: config identifiers from the HOST_* registry — word
// chars, dots, dashes, but never starting with a dash (no option smuggling)
const TARGET_RE = /^[A-Za-z0-9_][A-Za-z0-9_.-]*$/;

// leading tool options: -H <target>, --timeout <n>, --ct/--vm, --lines <n>
function takeOptions(seg, state) {
    while (state.i < seg.length) {
        const w = seg[state.i].w;
        if (w === "-H" || w === "--lines" || w === "--timeout") {
            const v = seg[state.i + 1];
            if (!v) return "needs a value after " + w;
            if (w === "-H" ? !TARGET_RE.test(v.w) : !/^\d+$/.test(v.w))
                return "bad value after " + w;
            state.i += 2;
            continue;
        }
        if (w === "--ct" || w === "--vm") { state.i++; continue; }
        break;
    }
    return null;
}

// payload = the text typed into a session/guest shell later — strictest path
function parsePayload(p) {
    if (!p) return dirty("empty payload");
    if (p.includes("#")) return dirty("'#' in payload (it can swallow the protocol line)");
    const t = tokenize(p);
    if (t.err) return dirty("payload rejected: " + t.err);
    for (const seg of t.segs) {
        const why = segDanger(seg);
        if (why) return dirty("payload: " + why);
        for (const tok of seg)
            if (isSecret(tok.w)) return dirty("payload names a credential path: " + tok.w);
    }
    for (const seg of t.segs)
        if (!segmentSafe(seg, PAYLOAD_VERB))
            return dirty("payload verb '" + base(seg[0].w) + "' is not on the read-only list");
    return SAFE;
}

// head segment = the tool invocation itself
function parseHead(seg) {
    const verb = base(seg[0].w);
    const st = { i: 1 };
    const optErr = takeOptions(seg, st);
    if (optErr) return dirty(optErr);
    if (verb === "push") return dirty("push writes files — always human-approved");
    if (verb === "ast") {
        const t = seg[st.i];
        if (!t) return dirty("ast needs an argument");
        // a QUOTED verb is a payload (`ast 'status'` runs status in the
        // session), never the subcommand — exact unquoted match dispatches
        if (!t.q && ["up", "down", "status"].includes(base(t.w))) {
            st.i++;
            if (st.i < seg.length) {
                if (seg[st.i].w === "-H" && seg.length === st.i + 2 &&
                    TARGET_RE.test((seg[st.i + 1] || {}).w || "")) st.i += 2;
                else return dirty("ast " + t.w + " takes no other arguments");
            }
            if (st.i !== seg.length) return dirty("ast verb with trailing arguments");
            return SAFE;
        }
        if (!t.q && base(t.w) === "attach") return dirty("ast attach is a human action");
        // ast strips --timeout anywhere in its argv, so a trailing one is
        // legal (`ast 'x' --timeout 60`); nothing else may follow the payload
        st.i++;
        while (seg[st.i] && seg[st.i].w === "--timeout") {
            const v = seg[st.i + 1];
            if (!v || !/^\d+$/.test(v.w)) return dirty("bad value after --timeout");
            st.i += 2;
        }
        if (st.i !== seg.length)
            return dirty("ast takes exactly ONE quoted payload argument");
        return parsePayload(t.w);
    }
    if (verb === "pct" || verb === "qm") {
        const id = seg[st.i];
        if (!id || !/^\d+$/.test(id.w)) return dirty(verb + " needs a numeric guest id");
        st.i++;
        const p = seg[st.i];
        if (st.i + 1 !== seg.length || !p)
            return dirty(verb + " takes a guest id and ONE quoted payload");
        return parsePayload(p.w);
    }
    if (verb === "sshq") {
        const p = seg[st.i];
        if (st.i + 1 !== seg.length || !p)
            return dirty("sshq takes ONE quoted payload");
        return parsePayload(p.w);
    }
    if (verb === "pull") {
        let id = null;
        const paths = [];
        for (let k = st.i; k < seg.length; k++) {
            const w = seg[k].w;
            if (w === "-H" || w === "--lines") { k++; continue; } // validated by takeOptions only when leading; validate again inline
            if (!id && /^\d+$/.test(w) && !seg[k].q) { id = w; continue; }
            paths.push(w);
        }
        if (!id || paths.length !== 1)
            return dirty("pull takes one guest id and one path");
        return SAFE; // path credential scan already ran in classify
    }
    return dirty("unrecognized tool invocation");
}

function firstWord(text) {
    const m = /^\s*(?:"([^"]*)"|'([^']*)'|([^\s;|&<>'"]*))/.exec(text);
    return m ? base(m[1] ?? m[2] ?? m[3]) : "";
}

// ---------------------------------------------------------------- verdicts

export function classify(text) {
    const raw = String(text).replace(/\s+$/, "");
    const tool = TOOL.has(firstWord(raw));
    const tk = tokenize(raw);
    if (tk.err) {
        if (tool) return dirty("payload did not parse cleanly: " + tk.err);
        if (tk.subst || tk.newline) return dirty(tk.err);
        // unparseable local text: still scan raw words before giving up
        const hit = dangerInText(raw);
        if (hit) return dirty("destructive token '" + hit + "'");
        return unknown(tk.err);
    }
    for (const seg of tk.segs) {
        const why = segDanger(seg);
        if (why) return dirty(why);
    }
    for (const seg of tk.segs)
        for (const tok of seg)
            if (isSecret(tok.w)) return dirty("names a credential path: " + tok.w);
    const rest = tool ? tk.segs.slice(1) : tk.segs;
    const head = tool ? parseHead(tk.segs[0]) : null;
    if (tool && head.verdict !== "safe") return head;
    // pipeline tails after a clean tool call must also be reads
    for (const seg of rest)
        if (!segmentSafe(seg, VERB))
            return unknown("only part of this line is grammar-safe ('" + base(seg[0].w) + "')");
    return SAFE;
}

// The hook's whole decision. resources = scanner-produced shell resources
// (a compound command yields several); effect = what the configured rules
// already decided. Returns {effect, message} to override, or null to stand.
export function decideShell(resources, effect) {
    if (!Array.isArray(resources) || resources.length === 0) return null;
    const cls = resources.map((r) => classify(r));
    const dirtyOne = cls.find((c) => c.verdict === "dirty");
    if (dirtyOne) {
        if (effect === "allow")
            return {
                effect: "ask",
                message: "permission-guard: " + dirtyOne.reason +
                    " — a wildcard or saved approval allowed this; it re-parses or" +
                    " destroys, so it needs a human.",
            };
        return null; // already ask/deny — the human sees it anyway
    }
    if (effect === "ask" && cls.every((c) => c.verdict === "safe"))
        return {
            effect: "allow",
            message: "permission-guard: read-only per grammar (payload parsed," +
                " nothing re-quoted, no credential paths)",
        };
    return null;
}
