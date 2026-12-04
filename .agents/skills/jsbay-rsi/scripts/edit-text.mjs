#!/usr/bin/env node
// Exact text edits for RSI helper scripts. Official check-tooling forbids
// Python interpreters in the project tree, so these mutations stay on Node.
import fs from "node:fs";

function usage(message) {
    if (message) process.stderr.write(`${message}\n`);
    process.stderr.write(
        "usage:\n" +
            "  edit-text.mjs replace-once <file> <old-file> <new-file> <label>\n" +
            "  edit-text.mjs replace-first <file> <old-file> <new-file>\n" +
            "  edit-text.mjs remove-first <file> <needle-file> <label>\n" +
            "  edit-text.mjs delete-from-until <file> <start-file> <until-file> <label>\n",
    );
    process.exit(2);
}

const [cmd, ...args] = process.argv.slice(2);
if (!cmd) usage("missing command");

function read(path) {
    return fs.readFileSync(path, "utf8");
}

function countNonOverlap(text, needle) {
    if (needle.length === 0) return 0;
    let n = 0;
    let from = 0;
    while (true) {
        const at = text.indexOf(needle, from);
        if (at < 0) return n;
        n += 1;
        from = at + needle.length;
    }
}

function replaceFirst(text, old, neu) {
    const at = text.indexOf(old);
    if (at < 0) return text;
    return text.slice(0, at) + neu + text.slice(at + old.length);
}

switch (cmd) {
    case "replace-once": {
        if (args.length !== 4) usage("replace-once: expected file old-file new-file label");
        const [file, oldFile, newFile, label] = args;
        const text = read(file);
        const old = read(oldFile);
        const neu = read(newFile);
        const n = countNonOverlap(text, old);
        if (n !== 1) {
            process.stderr.write(`anchor count for ${label} is ${n}\n`);
            process.exit(1);
        }
        fs.writeFileSync(file, replaceFirst(text, old, neu));
        break;
    }
    case "replace-first": {
        if (args.length !== 3) usage("replace-first: expected file old-file new-file");
        const [file, oldFile, newFile] = args;
        fs.writeFileSync(file, replaceFirst(read(file), read(oldFile), read(newFile)));
        break;
    }
    case "remove-first": {
        if (args.length !== 3) usage("remove-first: expected file needle-file label");
        const [file, needleFile, label] = args;
        const text = read(file);
        const needle = read(needleFile);
        if (!text.includes(needle)) {
            process.stderr.write(`${label} mutation anchor not found\n`);
            process.exit(1);
        }
        fs.writeFileSync(file, replaceFirst(text, needle, ""));
        break;
    }
    case "delete-from-until": {
        if (args.length !== 4) usage("delete-from-until: expected file start-file until-file label");
        const [file, startFile, untilFile, label] = args;
        const text = read(file);
        const startNeedle = read(startFile);
        const untilNeedle = read(untilFile);
        const start = text.indexOf(startNeedle);
        if (start < 0) {
            process.stderr.write(`${label} start missing\n`);
            process.exit(1);
        }
        const end = text.indexOf(untilNeedle, start + 1);
        if (end < 0) {
            process.stderr.write(`${label} next marker missing\n`);
            process.exit(1);
        }
        fs.writeFileSync(file, text.slice(0, start) + text.slice(end + 1));
        break;
    }
    default:
        usage(`unknown command: ${cmd}`);
}
