// Codex-free contract cases for debugger_gate.regexSearch alternation.
// CDP urlRegex is a JavaScript regular expression. An unescaped '|' separates
// alternatives. A '|' is escaped only when it is preceded by an odd number of
// backslashes. The splitter currently treats any immediately preceding
// backslash as an escape, so an even run (literal backslash then alternation)
// is not split.

test "url-regex-alt: odd backslash before pipe is a literal pipe" {
    // Pattern bytes: \ |
    try std.testing.expect(regexSearch("\\|", "|"));
    try std.testing.expect(!regexSearch("\\|", "x"));
}

test "url-regex-alt: even backslashes before pipe separate alternatives" {
    // Pattern bytes: \ \ |
    // JavaScript: literal backslash OR empty alternative.
    try std.testing.expect(regexSearch("\\\\|", "\\"));
    try std.testing.expect(regexSearch("\\\\|", "zzz"));
}

test "url-regex-alt: even backslashes before pipe in a longer alternative" {
    // Pattern bytes: a \ \ | b
    // JavaScript alternatives: "a\" and "b".
    try std.testing.expect(regexSearch("a\\\\|b", "b"));
    try std.testing.expect(regexSearch("a\\\\|b", "a\\"));
    try std.testing.expect(!regexSearch("a\\\\|b", "zzz"));
}

test "url-regex-alt: three backslashes before pipe stay a literal pipe" {
    // Pattern bytes: \ \ \ |
    // JavaScript: literal backslash followed by literal pipe.
    try std.testing.expect(regexSearch("\\\\\\|", "\\|"));
    try std.testing.expect(!regexSearch("\\\\\\|", "|"));
}
