#!/bin/bash
# Deploy ayla-bridge to k3s:
#   1. make sure this checkout is not behind GitHub
#   2. copy json/devices.json to the live data folder the pod mounts (if it changed)
#   3. build, push and roll out the image (build-image.sh)
# Can be run on either Pi (both have podman and see /srv/k3s-data).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIVE_DIR="${LIVE_DIR:-/srv/k3s-data/storage/AylaLocalAPI/data}"
SRC_JSON="${SCRIPT_DIR}/json/devices.json"
LIVE_JSON="${LIVE_DIR}/devices.json"
KEEP_BAK="${KEEP_BAK:-3}"
GIT=(git -C "${SCRIPT_DIR}" -c safe.directory='*' -c core.fileMode=false)

echo "=== 1. Checking repository against origin ==="
"${GIT[@]}" fetch --quiet origin
BEHIND=$("${GIT[@]}" rev-list --count 'HEAD..@{u}')
if [ "${BEHIND}" -gt 0 ]; then
  echo "ERROR: local checkout is ${BEHIND} commit(s) behind origin. Run 'git pull' first." >&2
  exit 1
fi
if ! "${GIT[@]}" diff --quiet; then
  echo "WARNING: uncommitted changes will be built:"
  "${GIT[@]}" diff --stat | sed 's/^/  /'
fi

echo "=== 2. Syncing devices.json -> ${LIVE_DIR} ==="
[ -f "${SRC_JSON}" ] || { echo "ERROR: ${SRC_JSON} not found" >&2; exit 1; }
python3 -m json.tool "${SRC_JSON}" >/dev/null || { echo "ERROR: ${SRC_JSON} is not valid JSON" >&2; exit 1; }
[ -d "${LIVE_DIR}" ] || { echo "ERROR: ${LIVE_DIR} not found (is /srv/k3s-data mounted?)" >&2; exit 1; }
if [ -f "${LIVE_JSON}" ] && cmp -s "${SRC_JSON}" "${LIVE_JSON}"; then
  echo "  devices.json unchanged"
else
  if [ -f "${LIVE_JSON}" ]; then
    cp -p "${LIVE_JSON}" "${LIVE_JSON}.bak-$(date +%Y%m%d-%H%M%S)"
    ls -1t "${LIVE_JSON}".bak-* | tail -n +"$((KEEP_BAK + 1))" | xargs -r rm -f --
  fi
  cp "${SRC_JSON}" "${LIVE_JSON}"
  echo "  devices.json updated (previous copy kept as .bak-*)"
fi

echo "=== 3. Building and rolling out the image ==="
"${SCRIPT_DIR}/build-image.sh"
