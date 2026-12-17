// fuzz.js — crash-resistance check: classify() must NEVER throw, whatever
// the scanner hands it. Verdict correctness is grammar.test.js's job; this
// only proves total functions. Not part of node --test (no .test.js name);
// run manually: node fuzz.js
import { classify } from "./grammar.js";

const nasty = [
    "'", '"', "\\", "${", "$( ", "ast ", 'ast ""', "ast ''",
    "ast '\"'", "pct", 'pct ""', "pull", 'pull ""', "push",
    "ast '`'", ">>> f", "<<<x", ";;", "&&", "||", "|", "&", "``",
    'ast "a', "ast 'a", "ast $(", 'qm ""', 'sshq ""', "ast up -H",
    "ast -H", "--timeout", "ast --timeout", "ast 'x' --timeout",
    "${x}", "a".repeat(5000), "ast " + "'".repeat(200), "rm".repeat(50),
    "ast 'echo $(echo $(x))'", "\x00ls",
    "ast 'unterminated with ' inside", 'a"b\'c$d;e|f&g<h>i$(j)`k`',
];

let crashes = 0;
const verdicts = {};
for (const s of nasty) {
    try {
        const v = classify(s).verdict;
        verdicts[v] = (verdicts[v] || 0) + 1;
    } catch (e) {
        crashes++;
        console.log("CRASH on [" + JSON.stringify(s) + "]:", e.message);
    }
}

// random-byte fuzz around the tool verbs
const chars = "abc;|&<>()\"'\\$ \t{}#`x0/.-=";
for (let i = 0; i < 20000; i++) {
    let s = "";
    for (let j = 0; j < 1 + Math.floor(Math.random() * 30); j++)
        s += chars[Math.floor(Math.random() * chars.length)];
    if (Math.random() < 0.5) s = ["ast ", "pct ", "sshq ", "pull ", "push "][i % 5] + s;
    try { classify(s); } catch (e) {
        crashes++;
        if (crashes < 5) console.log("CRASH:", JSON.stringify(s), e.message);
    }
}

console.log("nasty-corpus verdicts:", verdicts, "| crashes:", crashes);
process.exit(crashes ? 1 : 0);
