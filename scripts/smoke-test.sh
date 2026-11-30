#!/usr/bin/env bash
# Run the built image the way it is meant to be run (hardened options from
# the README, an unprivileged UID that is not the image default, an empty
# /app/config) and wait for Seerr's /api/v1/status. Then stop it, start it
# again on the same config with docker run --init, and check both stop
# cleanly. Writes a runtime report: what runs and as whom, what listens, what
# has elevated rights, how big the image is.
# Usage: smoke-test.sh <image>
set -euo pipefail

image="$1"
name="seerr-smoke"
report="runtime-report.md"
port=15055
hardened=(--read-only --cap-drop ALL --security-opt no-new-privileges --user 1000:1000 --tmpfs /tmp)

config="$(mktemp -d)"
chmod 0777 "$config"
trap 'docker rm -f "$name" >/dev/null 2>&1 || true; sudo rm -rf "$config" 2>/dev/null || rm -rf "$config" || true' EXIT

# Start the container with the hardened options (plus any extra docker run
# options given) and wait up to 3 minutes for /api/v1/status to answer 200.
start() {
  docker rm -f "$name" >/dev/null 2>&1 || true
  docker run -d --name "$name" "${hardened[@]}" "$@" \
    -v "$config":/app/config \
    -p 127.0.0.1:${port}:5055 \
    "$image" >/dev/null
  local deadline=$((SECONDS + 180)) began=$SECONDS code=""
  until code="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/api/v1/status")" && [ "$code" = 200 ]; do
    if ! docker inspect -f '{{.State.Running}}' "$name" | grep -q true; then
      echo "container exited" >&2; docker logs --tail 200 "$name" >&2; exit 1
    fi
    if [ "$SECONDS" -ge "$deadline" ]; then
      echo "/api/v1/status did not return 200 within 3 minutes (last HTTP code: ${code:-none})" >&2
      docker logs --tail 200 "$name" >&2
      exit 1
    fi
    sleep 2
  done
  ready=$((SECONDS - began))
}

# docker stop sends SIGTERM and waits up to 10 s before SIGKILL. A clean stop
# is quick and does not end in SIGKILL (exit code 137).
stop() {
  local began=$SECONDS
  docker stop "$name" >/dev/null
  stopped=$((SECONDS - began))
  exitcode="$(docker inspect -f '{{.State.ExitCode}}' "$name")"
  if [ "$stopped" -ge 8 ] || [ "$exitcode" = 137 ]; then
    echo "container did not stop cleanly (${stopped}s, exit code ${exitcode})" >&2
    docker logs --tail 50 "$name" >&2
    exit 1
  fi
}

start
ready1=$ready
echo "/api/v1/status answered HTTP 200 after ${ready1}s"

# The answer must name the release and commit the image was built from.
status="$(curl -s "http://127.0.0.1:${port}/api/v1/status")"
echo "status: $status"
want_version="$(docker image inspect -f '{{index .Config.Labels "org.opencontainers.image.version"}}' "$image")"
want_commit="$(docker image inspect -f '{{index .Config.Labels "dev.seerr.commit"}}' "$image")"
[ "$(jq -r .version <<<"$status")" = "$want_version" ] || { echo "status reports the wrong version" >&2; exit 1; }
[ "$(jq -r .commitTag <<<"$status")" = "$want_commit" ] || { echo "status reports the wrong commit" >&2; exit 1; }

# The SQLite database must have been created and migrated.
docker exec "$name" test -s /app/config/db/db.sqlite3 || { echo "no database in /app/config/db" >&2; exit 1; }

# The web UI must render, and the HEALTHCHECK command must pass from inside.
ui="$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:${port}/")"
[[ "$ui" =~ ^(200|307|308)$ ]] || { echo "web UI answered HTTP $ui" >&2; exit 1; }
docker exec "$name" wget -q -O /dev/null http://127.0.0.1:5055/api/v1/status \
  || { echo "in-container health check failed" >&2; exit 1; }

# Nothing outside /app/config and /tmp may have been written.
changed="$(docker diff "$name" | grep -vE '^[ACD] /(app/config|tmp)(/|$)' || true)"

# Seerr must not log errors on a clean start (console output, colours removed).
errors() { docker logs "$name" 2>&1 | sed 's/\x1b\[[0-9;]*m//g' | grep -iE '\[(error|crit|alert|emerg)\]|Error in seerr file transport|EROFS|EACCES' || true; }
errors1="$(errors)"

x() { docker exec "$name" sh -c "$1" 2>/dev/null || true; }
arch="$(x 'uname -m')"
procs="$(x 'ps -o user,pid,args')"
ident="$(x 'id')"
caps="$(x "grep -E '^(Cap(Inh|Prm|Eff|Bnd|Amb)|NoNewPrivs)' /proc/1/status")"
sockets="$(x 'netstat -lntu')"
setuid="$(x 'find / -xdev -perm /6000 -type f 2>/dev/null')"
shells="$(x "awk -F: '\$7 !~ /(nologin|false)\$/ {print \$1\":\"\$7}' /etc/passwd")"
pkgmgrs="$(x "for f in apk npm npx pnpm pnpx corepack yarn gcc cc make python3; do command -v \"\$f\"; done")"
packages="$(x "awk -F: '/^P:/{p=\$2} /^V:/{print p\" \"\$2}' /lib/apk/db/installed")"
du="$(x "for d in /usr/lib /usr/share /app /app/node_modules /app/.next /app/dist /app/public; do du -sh \"\$d\"; done")"
biggest="$(x 'du -sk /app/node_modules/.pnpm/* | sort -rn | head -25')"
written="$(x 'find /app/config -maxdepth 2 | sort')"
nodever="$(x 'node --version')"

stop
stop1="${stopped}s, exit code ${exitcode}"

# Second start on the now initialised config, under docker run --init.
start --init
ready2=$ready
errors2="$(errors)"
stop
stop2="${stopped}s, exit code ${exitcode}"

size="$(docker image inspect -f '{{.Size}}' "$image")"
{
  echo "### Runtime report (${arch})"
  echo
  echo "- run with: \`${hardened[*]} -v <empty dir>:/app/config\`"
  echo "- \`/api/v1/status\`: HTTP 200 after ${ready1}s: \`${status}\`; web UI: HTTP ${ui}; in-container health check: ok"
  echo "- Node.js ${nodever}; process identity: \`${ident}\`"
  echo "- docker stop: ${stop1}; again with \`--init\` (ready after ${ready2}s): ${stop2}"
  echo "- image size (uncompressed): $((size / 1024 / 1024)) MiB"
  echo "- writes outside /app/config and /tmp: ${changed:-none}"
  echo "- setuid / setgid files: ${setuid:-none}"
  echo "- package managers, compilers or interpreters other than node: ${pkgmgrs:-none}"
  echo "- errors in the log: ${errors1:-none}${errors2:+; with --init: ${errors2}}"
  echo
  echo "<details><summary>Processes and users</summary>"; echo; echo '```'
  echo "$procs"; echo; echo "$ident"
  echo '```'; echo "</details>"
  echo "<details><summary>Capabilities of PID 1</summary>"; echo; echo '```'
  echo "$caps"
  echo '```'; echo "</details>"
  echo "<details><summary>Listening sockets</summary>"; echo; echo '```'
  echo "$sockets"
  echo '```'; echo "</details>"
  echo "<details><summary>setuid / setgid files</summary>"; echo; echo '```'
  echo "${setuid:-none}"
  echo '```'; echo "</details>"
  echo "<details><summary>Accounts with a login shell</summary>"; echo; echo '```'
  echo "${shells:-none}"
  echo '```'; echo "</details>"
  echo "<details><summary>Installed Alpine packages</summary>"; echo; echo '```'
  echo "$packages"
  echo '```'; echo "</details>"
  echo "<details><summary>Disk use</summary>"; echo; echo '```'
  echo "$du"
  echo '```'; echo "</details>"
  echo "<details><summary>Largest Node.js packages (KiB)</summary>"; echo; echo '```'
  echo "$biggest"
  echo '```'; echo "</details>"
  echo "<details><summary>Files written to /app/config</summary>"; echo; echo '```'
  echo "$written"
  echo '```'; echo "</details>"
} > "$report"
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then cat "$report" >> "$GITHUB_STEP_SUMMARY"; fi
cat "$report"

fail=0
if [ -n "$changed" ]; then
  echo "files changed outside /app/config and /tmp:" >&2; echo "$changed" >&2; fail=1
fi
if [ -n "$errors1$errors2" ]; then
  echo "Seerr logged errors:" >&2; echo "$errors1" >&2; echo "$errors2" >&2; fail=1
fi
if [ -n "$setuid" ]; then
  echo "setuid / setgid files found" >&2; fail=1
fi
if [ -n "$pkgmgrs" ]; then
  echo "unexpected tools in the image: $pkgmgrs" >&2; fail=1
fi
exit "$fail"
