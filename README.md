# Seerr, hardened

A small, hardened, multi-arch (linux/amd64, linux/arm64) container image of
[Seerr](https://github.com/seerr-team/seerr), the media request manager for
Plex, Jellyfin and Emby. Built on native runners (no emulation) from the
upstream source of each release, vulnerability-scanned, signed and published
to GHCR. Not affiliated with or supported by the Seerr project.

What is different from the upstream image:

- runs as an unprivileged user by default (UID 65532), and as any UID/GID you
  pass with `--user`; no root entrypoint, no `chown` at start
- works with a read-only root filesystem, all capabilities dropped and
  `no-new-privileges`; only `/app/config` and `/tmp` need to be writable
- `FROM scratch` with a fresh Alpine root containing only Node.js 22 and the
  libraries it links, full ICU data, tini, tzdata, the CA bundle and
  busybox: no npm, no pnpm, no corepack, no package manager, no compilers,
  no setuid files
- the source is pinned to the exact commit of the release tag and checked
  against its SHA-256 before it is used; pnpm is the exact release Seerr
  names, checked the same way
- third-party Node.js dependencies are scanned and fixed here (pnpm
  overrides) instead of waiting for a Seerr release
- the SQLite driver is compiled against Alpine's SQLite, so SQLite security
  fixes arrive with every rebuild

## How the image is made

The [build workflow](.github/workflows/build.yaml), which calls the shared
[container-ci](https://github.com/thedudearinoabides/container-ci) pipeline, runs on every push, every
pull request, daily, and on demand:

1. Asks the GitHub API for the newest Seerr release (drafts and pre-releases
   are skipped), resolves its tag to the commit it points to (following
   annotated tags), downloads the source archive of exactly that commit and
   records its SHA-256. It reads the pnpm version from the release's
   `package.json` (`packageManager`), checks the pnpm tarball against the
   npm registry's SHA-512 integrity value and records its SHA-256
   ([resolve-release.sh](scripts/resolve-release.sh)).
2. Builds the image ([Dockerfile](Dockerfile)). The Dockerfile downloads the
   same archives again with `ADD --checksum`, so the build fails unless they
   are byte for byte the ones that were resolved. Seerr is built the way its
   own Dockerfile builds it: `pnpm install --frozen-lockfile`, `pnpm build`,
   then a production-only install from the same store. Native modules
   (sqlite3, bcrypt, sharp) are prepared in the build stage only; compilers
   never reach the final image. Two checked edits are made to
   `package.json`: the `preinstall` guard (`npx only-allow pnpm`) is
   dropped because there is no npm, and the overrides in
   [pnpm-overrides.json](pnpm-overrides.json) are added, after which only
   the overridden packages are re-resolved in the lockfile. Seerr's own code
   is not modified.
3. Runs the image with the hardened options below, an unprivileged UID and an
   empty `/app/config`, waits for `/api/v1/status`, checks it reports the
   release and commit, restarts it with `--init`, and checks both stop
   cleanly. A runtime report (processes and users, listening sockets,
   capabilities, setuid files, packages, size) goes to the run summary and
   the `trivy-report-*` artifact.
4. **Fails the run if Trivy finds any fixable vulnerability rated MEDIUM or
   higher outside Seerr's own files.** Seerr's compiled server, web UI and
   static files (`/app/dist`, `/app/.next`, `/app/public`, listed in
   [.trivy-vendor-paths](.trivy-vendor-paths)) change only with a new Seerr
   release, so they do not block the build; they are still scanned and
   reported. Everything else blocks: Alpine packages including Node.js, and
   every Node.js package in `/app/node_modules`.
5. On `main` only, in a protected environment: pushes each architecture by
   digest with SLSA build provenance, an SPDX SBOM attestation and a signed
   vulnerability attestation, then tags the multi-arch manifest, attests its
   provenance, signs it with Sigstore (keyless, tied to this repository's
   workflow) and verifies the signatures.

The image is about 102 MiB compressed per architecture (about 365 MiB
unpacked), most of it Seerr's production Node.js dependencies.

Each architecture builds on its own native GitHub runner (`ubuntu-24.04` and
`ubuntu-24.04-arm`). A failed run never touches the tags already published.
On the daily schedule, if the newest release is already published, nothing
is rebuilt: the published image is rescanned with the latest vulnerability
database instead.

Alpine 3.22 is used because it is the newest Alpine release whose `nodejs`
package is Node.js 22, the major version Seerr supports (`engines` in its
`package.json`, enforced by its `.npmrc`).

## Tags

| Tag | Meaning |
|---|---|
| `latest` | newest Seerr release |
| `<major>` e.g. `3` | newest release in that major version |
| `<version>` e.g. `3.5.2` | that release |
| `<version>-<yyyymmdd>` | immutable build of that day, for pinning and rollback |

Image labels record the upstream release: `dev.seerr.tag`,
`dev.seerr.commit`, `dev.seerr.archive-sha256` and `dev.seerr.pnpm-version`.

## Verify before running

```sh
cosign verify ghcr.io/thedudearinoabides/seerr:latest \
  --certificate-identity-regexp '^https://github\.com/thedudearinoabides/container-ci/\.github/workflows/image\.yaml@' \
  --certificate-github-workflow-repository thedudearinoabides/seerr \
  --certificate-github-workflow-ref refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

Build provenance (SLSA, from this repository's workflow on `main`) can also
be checked with the GitHub CLI:

```sh
gh attestation verify oci://ghcr.io/thedudearinoabides/seerr:latest \
  --owner thedudearinoabides
```

SBOM attestation (one per architecture):

```sh
gh attestation verify oci://ghcr.io/thedudearinoabides/seerr:latest \
  --owner thedudearinoabides --predicate-type https://spdx.dev/Document/v2.3
```

Upstream release the image was built from:

```sh
docker buildx imagetools inspect ghcr.io/thedudearinoabides/seerr:latest \
  --format '{{json .Image}}' | jq '."linux/amd64".config.Labels'
```

## Run

```sh
docker run -d --name seerr \
  --init \
  --user 99:100 \
  --read-only \
  --cap-drop ALL \
  --security-opt no-new-privileges \
  --tmpfs /tmp \
  -v /path/to/seerr/config:/app/config \
  -p 5055:5055 \
  -e TZ=America/New_York \
  --restart unless-stopped \
  ghcr.io/thedudearinoabides/seerr:latest
```

or with Compose:

```yaml
services:
  seerr:
    image: ghcr.io/thedudearinoabides/seerr:latest
    init: true
    user: "99:100"
    read_only: true
    cap_drop: [ALL]
    security_opt: [no-new-privileges:true]
    tmpfs: [/tmp]
    volumes:
      - /path/to/seerr/config:/app/config
    ports:
      - "5055:5055"
    environment:
      TZ: America/New_York
    restart: unless-stopped
```

- `/app/config` must be writable by the UID/GID you run as (for example
  `chown -R 99:100 /path/to/seerr/config`). It holds `settings.json`, the
  SQLite database (`db/`), logs (`logs/`, which can be its own mount at
  `/app/config/logs`) and the image cache. A config directory from the upstream
  image works as it is (same path, `/app/config`).
- Under `--read-only`, nothing is written outside `/app/config` and `/tmp`:
  Next.js's cache directory (`/app/.next/cache`) is a link to `/tmp`, and
  `HOME` is `/tmp`. Give `/tmp` a tmpfs as shown.
- The web UI is on port 5055 (`PORT`). The health check calls
  `/api/v1/status` on `127.0.0.1:5055` with busybox `wget`.
- tini is the entrypoint, so `docker stop` works at once with or without
  `--init`.
- Update by pulling a newer image. `PUID` and `PGID` are not used; use
  `--user` instead. Postgres (`DB_TYPE=postgres` and the `DB_*` variables)
  works as in the upstream image.

## Known vulnerabilities

Every image is scanned in full, including Seerr's own files, and the results
are published so you can decide for yourself:

- each run's summary has a table of findings by severity, split into
  Seerr's own files and everything else;
- the repository's **Security** tab lists every finding;
- every published image carries a signed vulnerability attestation:

  ```sh
  cosign verify-attestation --type vuln \
    --certificate-identity-regexp '^https://github\.com/thedudearinoabides/container-ci/\.github/workflows/image\.yaml@' \
    --certificate-github-workflow-repository thedudearinoabides/seerr \
    --certificate-oidc-issuer https://token.actions.githubusercontent.com \
    ghcr.io/thedudearinoabides/seerr:latest | jq -r .payload | base64 -d | jq .predicate
  ```

Findings in Seerr's compiled code (`/app/dist`, `/app/.next`, `/app/public`)
can only be fixed by a Seerr release, so they are reported but do not block
a release. Fixable findings anywhere else do, including Seerr's Node.js
dependencies; those are fixed with [pnpm overrides](pnpm-overrides.json),
each listed there with its advisory and reason.

## License

The build files in this repository are provided as they are. Seerr is
licensed under the MIT License; its license is included in the image at
`/app/LICENSE`.
