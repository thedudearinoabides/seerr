# Seerr, hardened and minimal, built from the upstream source of one exact
# release commit.
#
#   alpine  Alpine 3.22, pinned by digest. 3.22 is the newest Alpine release
#           whose nodejs package is Node.js 22, the major version Seerr
#           supports (package.json "engines", enforced by its .npmrc).
#   rootfs  a fresh Alpine root with only what Seerr needs at run time
#           (Node.js and the libraries it links, full ICU data, tini, tzdata,
#           the CA bundle, busybox). No package manager, no npm, no pnpm, no
#           corepack, no compilers.
#   build   the release commit's source archive and the pnpm release named in
#           its package.json, both verified against the SHA-256 that CI
#           recorded when it resolved the release. Seerr is built the way its
#           own Dockerfile does it (pnpm install --frozen-lockfile, pnpm build,
#           production dependencies only), and native modules are compiled
#           here against Alpine's Node.js and SQLite.
# The final image is FROM scratch with rootfs and the built app copied in.

FROM alpine:3.22.8@sha256:49340b346798875b5592e5d420241f2f9cfba5f47e62ebb1446a1b34734e898f AS alpine

# Run-time root. Package versions come from the digest-pinned Alpine release
# branch. Exact package revisions are not pinned (DL3018) because Alpine
# removes old revisions from its mirrors when it ships a fix, which would
# break every build; the vulnerability gate in CI is the control instead.
# APK_REFRESH changes every CI run so this layer is never served stale from
# the build cache and each build picks up Alpine's latest security fixes.
# icu-data-full: Seerr renders pages for many languages on the server.
# Only three accounts remain (root, nobody, seerr), none with a login shell.
# The seerr account (65532) is only the default; any UID/GID works with
# --user.
FROM alpine AS rootfs
ARG APK_REFRESH=manual
# hadolint ignore=DL3018
RUN echo "apk refresh ${APK_REFRESH}" >/dev/null \
 && apk upgrade --no-cache \
 && apk add --no-cache --initdb --root /rootfs \
      --keys-dir /etc/apk/keys --repositories-file /etc/apk/repositories \
      alpine-baselayout-data alpine-release busybox ca-certificates-bundle \
      icu-data-full musl nodejs tini tzdata \
 && apk upgrade --no-cache --root /rootfs \
      --keys-dir /etc/apk/keys --repositories-file /etc/apk/repositories \
 && rm -rf /rootfs/var/cache/apk /rootfs/etc/apk/cache \
      /rootfs/usr/lib/node_modules /rootfs/usr/share/doc /rootfs/usr/share/man \
 && for f in npm npx pnpm pnpx corepack yarn; do \
      if [ -e "/rootfs/usr/bin/$f" ] || [ -e "/rootfs/usr/local/bin/$f" ]; then echo "unexpected $f" >&2; exit 1; fi; \
    done \
 && printf '%s\n' 'root:x:0:0:root:/root:/sbin/nologin' \
      'nobody:x:65534:65534:nobody:/:/sbin/nologin' \
      'seerr:x:65532:65532:seerr:/app/config:/sbin/nologin' > /rootfs/etc/passwd \
 && printf '%s\n' 'root:x:0:' 'nobody:x:65534:' 'seerr:x:65532:' > /rootfs/etc/group \
 && rm -f /rootfs/etc/shadow /rootfs/etc/shadow- \
 && mkdir -p /rootfs/tmp \
 && chmod 1777 /rootfs/tmp

# Build. Compilers, headers, pnpm and the pnpm store never leave this stage.
FROM alpine AS build
SHELL ["/bin/ash", "-eo", "pipefail", "-c"]
ARG APK_REFRESH=manual
# hadolint ignore=DL3018
RUN echo "apk refresh ${APK_REFRESH}" >/dev/null \
 && apk upgrade --no-cache \
 && apk add --no-cache build-base nodejs nodejs-dev python3 sqlite-dev

# pnpm exactly as Seerr's package.json names it (packageManager), from the
# npm registry. ADD refuses the download unless it matches the SHA-256
# recorded after CI checked the tarball against the registry's SHA-512
# integrity value. Run by Alpine's Node.js.
ARG PNPM_VERSION
ARG PNPM_SHA256
ADD --checksum=sha256:${PNPM_SHA256} \
    https://registry.npmjs.org/pnpm/-/pnpm-${PNPM_VERSION}.tgz /tmp/pnpm.tgz

# Upstream source of exactly the release commit, checked the same way.
ARG SEERR_COMMIT
ARG SEERR_SHA256
ADD --checksum=sha256:${SEERR_SHA256} \
    https://github.com/seerr-team/seerr/archive/${SEERR_COMMIT}.tar.gz /tmp/seerr.tar.gz

COPY pnpm-overrides.json /tmp/pnpm-overrides.json

ARG SEERR_VERSION
# COMMIT_TAG is compiled into the web UI by next build (next.config.mjs) and
# read back at run time from committag.json, as in Seerr's own image.
# npm_config_*: read by the native module installers, not by npm (there is
# none). sqlite3 is compiled from source against Alpine's SQLite (patched by
# Alpine, visible to the scanner) instead of downloading a prebuilt binary;
# node-gyp uses Alpine's Node.js headers instead of downloading them.
ENV CI=true \
    HUSKY=0 \
    CYPRESS_INSTALL_BINARY=0 \
    NEXT_TELEMETRY_DISABLED=1 \
    COMMIT_TAG=${SEERR_COMMIT} \
    npm_config_build_from_source=sqlite3 \
    npm_config_sqlite=/usr \
    npm_config_nodedir=/usr \
    npm_config_manage_package_manager_versions=false

WORKDIR /src

# Two edits to package.json, both checked:
#  - the "preinstall" guard (npx only-allow pnpm) is dropped: it needs npm,
#    which is not installed, and pnpm is what runs the install anyway;
#  - pnpm.overrides from pnpm-overrides.json are added (dependency security
#    fixes, each documented there). Only when there are any, the lockfile is
#    re-resolved for those packages before the frozen install.
RUN case "${SEERR_COMMIT}" in \
      *[!0-9a-f]*|'') echo "bad commit: ${SEERR_COMMIT}" >&2; exit 1 ;; \
    esac \
 && [ "${#SEERR_COMMIT}" -eq 40 ] \
 && mkdir -p /opt/pnpm \
 && tar -xzf /tmp/pnpm.tgz -C /opt/pnpm --strip-components=1 \
 && ln -s /opt/pnpm/bin/pnpm.cjs /usr/local/bin/pnpm \
 && [ "$(pnpm --version)" = "${PNPM_VERSION}" ] \
 && tar -xzof /tmp/seerr.tar.gz -C /src --strip-components=1 \
 && node -e ' \
      const fs = require("fs"); \
      const p = JSON.parse(fs.readFileSync("package.json", "utf8")); \
      if (p.version !== process.env.SEERR_VERSION) throw new Error("package.json version " + p.version); \
      if (p.packageManager.split("+")[0] !== "pnpm@" + process.env.PNPM_VERSION) throw new Error("packageManager " + p.packageManager); \
      if (p.scripts.preinstall !== "npx only-allow pnpm") throw new Error("unexpected preinstall: " + p.scripts.preinstall); \
      delete p.scripts.preinstall; \
      const j = JSON.parse(fs.readFileSync("/tmp/pnpm-overrides.json", "utf8")); \
      const o = j.overrides; \
      for (const k of Object.keys(o)) if (!j.reasons[k]) throw new Error("override without a reason: " + k); \
      p.pnpm.overrides = Object.assign({}, p.pnpm.overrides, o); \
      fs.writeFileSync("package.json", JSON.stringify(p, null, 2) + "\n"); \
      fs.writeFileSync("/tmp/override-count", String(Object.keys(o).length)); \
    ' \
 && if [ "$(cat /tmp/override-count)" != 0 ]; then pnpm install --lockfile-only; fi \
 && pnpm install --frozen-lockfile \
 && pnpm build \
 && rm -rf node_modules \
 && pnpm install --prod --frozen-lockfile --offline

# Assemble /app with only what runs: the compiled server (dist), the built
# web UI (.next), static files, production dependencies, the API spec and
# package.json (Seerr reads its version from it). Left out, as in Seerr's own
# image: build-only native packages (SWC, TypeScript, ts-node), glibc
# binaries pnpm installs alongside the musl ones, unused ace-builds,
# country-flag-icons and heroicons variants, and source maps. Also left out
# here: native build leftovers, prebuilt binaries for other platforms, and
# TypeScript declarations and Markdown docs in node_modules (license files
# stay). The Next.js cache directory points to /tmp, the only
# writable place besides /app/config. config/DOCKER tells Seerr when no
# volume is mounted over /app/config, so it can warn that data is not kept.
RUN mkdir -p /out/app \
 && cp -a dist .next public node_modules package.json seerr-api.yml next.config.mjs LICENSE /out/app/
WORKDIR /out/app
RUN for p in '*-linux-x64-gnu@*' '*-linux-arm64-gnu@*' '@img+sharp-linux-*' '@img+sharp-libvips-linux-*' \
      '@next+swc-*' '@swc+core*' 'ts-node@*' 'typescript@*'; do \
      find node_modules/.pnpm -mindepth 1 -maxdepth 1 -name "$p" -exec rm -rf {} +; \
    done \
 && find node_modules/.pnpm \( \
         -path '*/ace-builds/src' -o -path '*/ace-builds/src-noconflict' -o -path '*/ace-builds/src-min' \
      -o -path '*/country-flag-icons/react' -o -path '*/country-flag-icons/string' -o -path '*/country-flag-icons/1x1' \
      -o -path '*/@heroicons/react/16' \
      -o -path '*/build/Release/obj.target' -o -path '*/build/Release/.deps' -o -path '*/build/Release/obj' \
      -o -path '*/sqlite3/deps' -o -path '*/sqlite3/src' \
    \) -prune -exec rm -rf {} + \
 && arch="$(node -p process.arch)" \
 && find node_modules/.pnpm -type d -name prebuilds -prune | while read -r d; do \
      find "$d" -mindepth 1 -maxdepth 1 ! -name "linux-${arch}" -exec rm -rf {} +; \
      find "$d" -name '*.glibc.node' -delete; \
    done \
 && find /out/app -name '*.map' -type f -delete \
 && find node_modules/.pnpm -type f \( -name '*.d.ts' -o -name '*.d.mts' -o -name '*.d.cts' \
      -o -name '*.tsbuildinfo' -o -name '*.md' -o -name '*.markdown' \) \
      ! -iname 'licen[cs]e*' -delete \
 && find /out/app -name '*.node' -type f -exec strip --strip-unneeded {} + \
 && rm -rf .next/cache .next/trace \
 && ln -s /tmp .next/cache \
 && printf '{"commitTag": "%s"}\n' "${SEERR_COMMIT}" > committag.json \
 && mkdir -p config \
 && touch config/DOCKER \
 && chown -R 0:0 /out/app \
 && chmod -R a+rX,go-w /out/app \
 && chown 65532:65532 /out/app/config

FROM scratch
ARG SEERR_VERSION
ARG SEERR_TAG
ARG SEERR_COMMIT
ARG SEERR_SHA256
ARG PNPM_VERSION
COPY --from=rootfs /rootfs/ /
COPY --from=build /out/app /app

LABEL org.opencontainers.image.title="Seerr" \
      org.opencontainers.image.description="Hardened, minimal Seerr image built from the upstream release source" \
      org.opencontainers.image.licenses="MIT" \
      org.opencontainers.image.version="${SEERR_VERSION}" \
      dev.seerr.tag="${SEERR_TAG}" \
      dev.seerr.commit="${SEERR_COMMIT}" \
      dev.seerr.archive-sha256="${SEERR_SHA256}" \
      dev.seerr.pnpm-version="${PNPM_VERSION}"

ENV NODE_ENV=production \
    PORT=5055 \
    CONFIG_DIRECTORY=/app/config \
    COMMIT_TAG=${SEERR_COMMIT} \
    NEXT_TELEMETRY_DISABLED=1 \
    HOME=/tmp \
    TZ=UTC \
    PATH=/usr/bin:/bin:/usr/sbin:/sbin

USER 65532:65532
WORKDIR /app
VOLUME ["/app/config"]
EXPOSE 5055

# /api/v1/status needs no login. Uses busybox wget, so nothing extra is
# installed.
HEALTHCHECK --interval=60s --timeout=10s --start-period=90s --retries=3 \
  CMD ["wget", "-q", "-O", "/dev/null", "http://127.0.0.1:5055/api/v1/status"]

# Seerr does not handle SIGTERM itself, and a process that is PID 1 ignores
# signals it has no handler for, so tini runs first and passes signals on.
# -s keeps it working under docker run --init too.
ENTRYPOINT ["/sbin/tini", "-s", "--", "/usr/bin/node", "/app/dist/index.js"]
