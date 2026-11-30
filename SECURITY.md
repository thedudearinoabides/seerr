# Security policy

## Reporting a vulnerability

Please report security problems in this repository's build pipeline,
scripts or image configuration privately through GitHub's
[private vulnerability reporting](https://github.com/thedudearinoabides/seerr/security/advisories/new).
Do not open a public issue.

Vulnerabilities in Seerr itself (its own code) must be reported to the Seerr
project as described in
[its security policy](https://github.com/seerr-team/seerr/security/policy);
this project cannot fix them. Vulnerable third-party Node.js packages that
Seerr depends on can often be fixed here with a pnpm override; reports about
those are welcome.

## What is scanned

- **Image:** every build and a daily rescan, with Trivy. Fixable MEDIUM or
  higher findings outside Seerr's own files (Alpine packages including
  Node.js, and every Node.js package in `/app/node_modules`) block a
  release; all findings are published (run summary, Security tab, signed
  `vuln` attestation on every image).
- **Code:** every push and pull request: ShellCheck (shell scripts),
  Hadolint (Dockerfile), zizmor and CodeQL (GitHub Actions workflows), and
  Trivy (secrets, misconfiguration). Results are in the Security tab.
- **Practices:** OpenSSF Scorecard, published at scorecard.dev.

## Release integrity

The Seerr source is fetched for the exact commit that the release tag
points to, and the build refuses it unless its SHA-256 matches the one
recorded when the release was resolved. pnpm is the release Seerr's
`package.json` names, checked against the npm registry's SHA-512 integrity
value and then pinned by SHA-256 the same way. Dependencies are installed
from Seerr's lockfile (`--frozen-lockfile`); only the packages named in
`pnpm-overrides.json` are re-resolved first. Tag, commit, checksum and pnpm
version are image labels. Images are only built and pushed from `main`, by
this repository's workflow, in a protected environment. Every image is
signed with Sigstore (keyless) and carries SLSA build provenance, an SBOM
and a vulnerability attestation; see the README for the verify commands.
