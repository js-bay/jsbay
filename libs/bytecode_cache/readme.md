# bytecode_cache

Content-addressed storage for serialized bytecode. It does not import or run a JavaScript engine. Callers provide an I/O capability and decide how to compile and execute cache payloads. Files are published through a unique sibling and rename so readers do not observe a partial artifact.

`artifactPath` accepts only full, lowercase SHA-256 hex values for its source and filename identities. The version and build fingerprint must each contain 1 to 64 ASCII letters, digits, periods, hyphens or underscores. Exact `.` and `..` are rejected. Dotted versions such as `v1.2.3` and names like `..hidden` remain allowed. An empty directory is rejected because joining it with a slash would produce a root-absolute `/<version>-...bc` path.
