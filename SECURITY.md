# Security Policy

## Supported versions

Security fixes target the latest published release of JS Bay. Maintainers develop fixes on the default branch, which may contain changes beyond that release. Older tags may not receive backports unless maintainers explicitly say so for a given advisory.

## Reporting a vulnerability

Please **do not** open a public issue for security vulnerabilities.

Report vulnerabilities privately through [GitHub Security Advisories](https://docs.github.com/en/code-security/security-advisories/guidance-on-reporting-and-writing/privately-reporting-a-security-vulnerability) in this repository.

If private reporting is unavailable, contact the maintainers privately through GitHub and mark the message as a security report. Do not include proof-of-concept details in public channels.

When you report, include:

- Affected version, commit, or release artifact when known
- Backend involved (`quickjs`, `quickjs_ng`, or `jsc`) if relevant
- Steps to reproduce or a minimal test case
- Impact you expect (crash, memory safety, sandbox escape, information disclosure, and so on)

We will acknowledge reports as soon as maintainers can review them and will coordinate disclosure after a fix is available or the risk is otherwise addressed.
