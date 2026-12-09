# Security Policy

## Supported versions

Security fixes are made on `main` and released in the next version. Loom is pre-1.0:
only the latest release receives fixes.

## Reporting a vulnerability

Please do not open a public issue for a security problem. Report it privately through
[GitHub security advisories](https://github.com/absmach/loom/security/advisories/new).

Include what you found, the affected version or commit, steps to reproduce and the
impact you expect. We acknowledge reports within three working days, keep you informed
while we work on a fix, and credit you in the advisory unless you prefer otherwise.

## Scope

Loom stores workflow state and credentials for the applications that use it. Of
particular interest are authentication and authorization bypasses across scopes,
token or payload disclosure, replay of effects that should not repeat, and anything that
lets a worker or agent act beyond the role it was given.
