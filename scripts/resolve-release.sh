#!/usr/bin/env bash
# Find the newest stable Seerr release, pin it to the exact commit its tag
# points to, download the source archive of that commit and checksum it.
# Also pins the pnpm release that Seerr's package.json asks for
# (packageManager): its npm registry tarball is checked against the registry's
# SHA-512 integrity value and its SHA-256 is recorded.
# Prints version, major, tag, commit, url, sha256, pnpm_version and
# pnpm_sha256 as GitHub Actions outputs. The Dockerfile downloads the same
# URLs again and refuses them unless the SHA-256 matches (ADD --checksum).
# Needs: gh (authenticated with GH_TOKEN), curl, jq, sha256sum, openssl.
set -euo pipefail

REPO="seerr-team/seerr"

# Newest release that is neither a draft nor a pre-release.
tag="$(gh api "repos/${REPO}/releases/latest" --jq 'select(.draft == false and .prerelease == false) | .tag_name')"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad or missing release tag: '$tag'" >&2; exit 1; }
version="${tag#v}"
major="${version%%.*}"

# Tag -> commit. Annotated tags point to a tag object first; follow it.
read -r type sha < <(gh api "repos/${REPO}/git/ref/tags/${tag}" --jq '"\(.object.type) \(.object.sha)"')
for _ in 1 2 3; do
  [ "$type" = tag ] || break
  read -r type sha < <(gh api "repos/${REPO}/git/tags/${sha}" --jq '"\(.object.type) \(.object.sha)"')
done
[ "$type" = commit ] || { echo "tag ${tag} does not resolve to a commit (got ${type})" >&2; exit 1; }
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "bad commit SHA: '$sha'" >&2; exit 1; }
commit="$sha"

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

url="https://github.com/${REPO}/archive/${commit}.tar.gz"
curl -fsSL --retry 5 --retry-delay 5 -o "$work/seerr.tar.gz" "$url"
sha256="$(sha256sum "$work/seerr.tar.gz" | cut -d' ' -f1)"
[[ "$sha256" =~ ^[0-9a-f]{64}$ ]] || { echo "bad sha256: '$sha256'" >&2; exit 1; }

# The archive must really be that release: its top directory is
# seerr-<commit>/ and its package.json carries the release version.
pkg="$(tar -xzOf "$work/seerr.tar.gz" "seerr-${commit}/package.json")" \
  || { echo "archive does not contain seerr-${commit}/package.json" >&2; exit 1; }
[ "$(jq -r .version <<<"$pkg")" = "$version" ] \
  || { echo "package.json version is not ${version}" >&2; exit 1; }

# pnpm version from "packageManager": "pnpm@x.y.z" (an optional +hash suffix
# is ignored; the registry integrity value is checked instead).
pm="$(jq -r '.packageManager // empty' <<<"$pkg")"
pnpm_version="${pm#pnpm@}"
pnpm_version="${pnpm_version%%+*}"
[[ "$pnpm_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "bad packageManager: '$pm'" >&2; exit 1; }

meta="$(curl -fsSL --retry 5 --retry-delay 5 "https://registry.npmjs.org/pnpm/${pnpm_version}")"
pnpm_url="https://registry.npmjs.org/pnpm/-/pnpm-${pnpm_version}.tgz"
[ "$(jq -r .dist.tarball <<<"$meta")" = "$pnpm_url" ] || { echo "unexpected pnpm tarball URL" >&2; exit 1; }
integrity="$(jq -r .dist.integrity <<<"$meta")"
[[ "$integrity" == sha512-* ]] || { echo "no sha512 integrity for pnpm ${pnpm_version}" >&2; exit 1; }
curl -fsSL --retry 5 --retry-delay 5 -o "$work/pnpm.tgz" "$pnpm_url"
actual="sha512-$(openssl dgst -sha512 -binary "$work/pnpm.tgz" | base64 -w0)"
[ "$actual" = "$integrity" ] || { echo "pnpm tarball does not match the registry integrity" >&2; exit 1; }
pnpm_sha256="$(sha256sum "$work/pnpm.tgz" | cut -d' ' -f1)"

{
  echo "version=$version"
  echo "major=$major"
  echo "tag=$tag"
  echo "commit=$commit"
  echo "url=$url"
  echo "sha256=$sha256"
  echo "pnpm_version=$pnpm_version"
  echo "pnpm_sha256=$pnpm_sha256"
} | tee -a "${GITHUB_OUTPUT:-/dev/stdout}"
