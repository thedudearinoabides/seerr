#!/usr/bin/env bash
# Newest Seerr release in the shape container-ci's image.yaml expects:
# version, tags, summary and build arguments, written to $GITHUB_OUTPUT
# (stdout when run by hand). See
# https://github.com/thedudearinoabides/container-ci#using-it
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# One output, single- or multi-line (heredoc form with a random delimiter).
emit() {
  local d
  d="EOF_$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
  printf '%s<<%s\n%s\n%s\n' "$1" "$d" "$2" "$d" >> "${GITHUB_OUTPUT:-/dev/stdout}"
}
# Value of key $2 in the outputs file $1 written by resolve-release.sh.
get() { sed -n "s/^$2=//p" "$1" | tail -n 1; }

GITHUB_OUTPUT="$work/out" bash "$here/resolve-release.sh" >/dev/null
version="$(get "$work/out" version)"
tag="$(get "$work/out" tag)"
commit="$(get "$work/out" commit)"
sha256="$(get "$work/out" sha256)"
pnpm="$(get "$work/out" pnpm_version)"

emit version "$version"
emit tags "$(get "$work/out" major)"
emit summary "Tag \`$tag\`, commit \`$commit\`, source archive SHA-256 \`$sha256\`, built with pnpm $pnpm."
emit build_args "SEERR_VERSION=$version
SEERR_TAG=$tag
SEERR_COMMIT=$commit
SEERR_SHA256=$sha256
PNPM_VERSION=$pnpm
PNPM_SHA256=$(get "$work/out" pnpm_sha256)"
