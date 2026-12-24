#!/bin/bash
# Build the ayla-bridge image, push it to the cluster registry, keep a tar copy,
# and roll the k3s deployment to the new tag.
#
#   Registry : manifests/platform/registry  (nodes pull registry.local/<name>:<tag>
#              via /etc/rancher/k3s/registries.yaml)
#   Tar copies: /srv/k3s-data/images/ayla-bridge (last $KEEP builds, excluded from backups)
#
# Every setting below can be overridden from the environment.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="${IMAGE_NAME:-ayla-bridge}"
IMAGE_DIR="${IMAGE_DIR:-/srv/k3s-data/images/ayla-bridge}"
REGISTRY_PUSH="${REGISTRY_PUSH:-192.168.1.21:5000}"  # floating cluster IP (Traefik TCP pass-through), works from any node
REGISTRY_PULL="${REGISTRY_PULL:-registry.local}"     # name the nodes pull from
MANIFEST="${MANIFEST:-/srv/k3s-data/manifests/apps/ayla-bridge.yaml}"
NAMESPACE="${NAMESPACE:-smart-home}"
DEPLOYMENT="${DEPLOYMENT:-ayla-bridge}"
KEEP="${KEEP:-3}"
KUBECTL=(sudo k3s kubectl)

GIT_SHA=$(git -C "${SCRIPT_DIR}" -c safe.directory='*' rev-parse --short HEAD 2>/dev/null || echo nogit)
TAG="$(date +%Y%m%d-%H%M%S)-${GIT_SHA}"   # sorts chronologically
LOCAL_REF="localhost/${IMAGE_NAME}:${TAG}"
PUSH_REF="${REGISTRY_PUSH}/${IMAGE_NAME}:${TAG}"
PULL_REF="${REGISTRY_PULL}/${IMAGE_NAME}:${TAG}"
TAR="${IMAGE_DIR}/${IMAGE_NAME}_${TAG}.tar"

# 0. Builder (Podman preferred; Docker needs ${REGISTRY_PUSH} listed as an insecure registry)
if command -v podman >/dev/null 2>&1; then
  BUILDER="podman"; PUSH_OPTS=(--tls-verify=false)
elif command -v docker >/dev/null 2>&1; then
  BUILDER="docker"; PUSH_OPTS=()
else
  echo "ERROR: Neither podman nor docker is installed." >&2
  exit 1
fi
[ -f "${MANIFEST}" ] || { echo "ERROR: manifest not found: ${MANIFEST}" >&2; exit 1; }
if [ "$(grep -c -E '^[[:space:]]*image:' "${MANIFEST}")" -ne 1 ]; then
  echo "ERROR: expected exactly one 'image:' line in ${MANIFEST}" >&2; exit 1
fi
# Fail before building if this host cannot manage the cluster (e.g. no kubeconfig),
# so the manifest is never changed without being applied.
if ! "${KUBECTL[@]}" get deployment "${DEPLOYMENT}" -n "${NAMESPACE}" >/dev/null 2>&1; then
  echo "ERROR: cannot reach deployment ${NAMESPACE}/${DEPLOYMENT} with '${KUBECTL[*]}'." >&2
  echo "       This host needs a kubeconfig at /etc/rancher/k3s/k3s.yaml." >&2
  exit 1
fi

echo "=== 1. Building ${LOCAL_REF} with ${BUILDER} ==="
${BUILDER} build -t "${LOCAL_REF}" "${SCRIPT_DIR}"

echo "=== 2. Saving ${TAR} (keeping last ${KEEP}) ==="
mkdir -p "${IMAGE_DIR}"
${BUILDER} save -o "${TAR}" "${LOCAL_REF}"
ls -1t "${IMAGE_DIR}/${IMAGE_NAME}"_*.tar | tail -n +"$((KEEP + 1))" | xargs -r rm -f --

echo "=== 3. Pushing ${PUSH_REF} ==="
${BUILDER} tag "${LOCAL_REF}" "${PUSH_REF}"
${BUILDER} push "${PUSH_OPTS[@]}" "${PUSH_REF}"

echo "=== 4. Rolling ${NAMESPACE}/${DEPLOYMENT} to ${PULL_REF} ==="
sed -i -E "s#^([[:space:]]*image:[[:space:]]*).*#\1${PULL_REF}#" "${MANIFEST}"
sed -i -E "s#^([[:space:]]*imagePullPolicy:[[:space:]]*)Never#\1IfNotPresent#" "${MANIFEST}"
"${KUBECTL[@]}" apply --server-side --force-conflicts -f "${MANIFEST}"
"${KUBECTL[@]}" rollout status "deployment/${DEPLOYMENT}" -n "${NAMESPACE}" --timeout=180s

echo "=== 5. Pruning registry to the last ${KEEP} tags ==="
ACCEPT="application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json"
OLD_TAGS=$(curl -fsS "http://${REGISTRY_PUSH}/v2/${IMAGE_NAME}/tags/list" \
  | python3 -c 'import json,sys; print("\n".join(sorted(json.load(sys.stdin).get("tags") or [])))' \
  | head -n -"${KEEP}")
for t in ${OLD_TAGS}; do
  digest=$(curl -fsSI -H "Accept: ${ACCEPT}" "http://${REGISTRY_PUSH}/v2/${IMAGE_NAME}/manifests/${t}" \
    | awk -F': ' 'tolower($1)=="docker-content-digest"{print $2}' | tr -d '\r')
  [ -n "${digest}" ] && curl -fsS -X DELETE "http://${REGISTRY_PUSH}/v2/${IMAGE_NAME}/manifests/${digest}" \
    && echo "  removed ${t}"
done
if [ -n "${OLD_TAGS}" ]; then
  "${KUBECTL[@]}" exec -n registry deploy/registry -- \
    registry garbage-collect --delete-untagged /etc/distribution/config.yml >/dev/null 2>&1
fi

echo "=== 6. Cleaning up local ${BUILDER} images ==="
${BUILDER} rmi "${PUSH_REF}" >/dev/null 2>&1 || true
${BUILDER} images --format '{{.Repository}}:{{.Tag}}' \
  | grep -E "^localhost/${IMAGE_NAME}:" | sort | head -n -"${KEEP}" \
  | xargs -r ${BUILDER} rmi >/dev/null 2>&1 || true

echo "Done! ${PULL_REF} is live; tar saved to ${TAR} ($(du -h "${TAR}" | cut -f1))."
