#!/usr/bin/env node
// Extract failing Zig test names from a suite log. Codex is not invoked.
// Handles zig build listener output, same-line "...FAIL", and next-line FAIL.

import fs from "node:fs";

function usage() {
    process.stderr.write("usage: parse-zig-test-log.mjs failing-tests FILE\n");
    process.exit(2);
}

const argv = process.argv.slice(2);
if (argv.length !== 2 || argv[0] !== "failing-tests") usage();

let text;
try {
    text = fs.readFileSync(argv[1], "utf8");
} catch {
    process.stderr.write(`parse-zig-test-log: cannot read ${argv[1]}\n`);
    process.exit(1);
}

const names = [];
const seen = new Set();
function add(name) {
    const trimmed = name.trim();
    if (!trimmed || seen.has(trimmed)) return;
    seen.add(trimmed);
    names.push(trimmed);
}

const lines = text.split(/\r?\n/);
const counted = /^[ \t]*\d+\/\d+[ \t]+(.+?)\.{3,}(.*)$/;
const quoted = /error:\s+'([^']+)'\s+failed:/;
const failToken = /^[ \t]*FAIL(?:[ \t(]|$)/;

for (let i = 0; i < lines.length; i += 1) {
    const line = lines[i];
    const quotedMatch = line.match(quoted);
    if (quotedMatch) add(quotedMatch[1]);
    const countedMatch = line.match(counted);
    if (countedMatch) {
        const rest = countedMatch[2];
        if (/^FAIL(?:[ \t(]|$)/.test(rest)) add(countedMatch[1]);
        else if (/^OK(?:[ \t]|$)/.test(rest)) {
            // passed
        } else {
            for (let j = i + 1; j < lines.length; j += 1) {
                if (counted.test(lines[j])) break;
                if (failToken.test(lines[j])) {
                    add(countedMatch[1]);
                    break;
                }
            }
        }
    }
}

process.stdout.write(names.map((name) => `${name}\n`).join(""));
