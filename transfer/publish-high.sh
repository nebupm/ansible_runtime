#!/usr/bin/env bash
# publish-high.sh: verify a transfer bundle and push the image straight into Nexus.
#
# Usage: publish-high.sh <bundle-dir> <nexus-host:port>/<path>/<name>:<tag>
#   e.g. publish-high.sh /media/transfer/ansible-rt-2.20-1 \
#          nexus.example.internal:8443/ansible/ansible-rt:2.20-1
#
# Prereqs: skopeo + jq; `podman login nexus.example.internal:8443` (skopeo shares the auth file);
#          Nexus CA cert at /etc/containers/certs.d/<host:port>/ca.crt
set -euo pipefail

BUNDLE="${1:?usage: $0 <bundle-dir> <dest-ref>}"
DEST="${2:?usage: $0 <bundle-dir> <dest-ref>}"
cd "$BUNDLE"

[[ -f SHA256SUMS.asc ]] && { echo ">> Verifying signature"; gpg --verify SHA256SUMS.asc SHA256SUMS; }
echo ">> Verifying checksums"
sha256sum -c --quiet SHA256SUMS

archive="$(ls -1 ./*.oci.tar | head -n1)"
echo ">> Pushing ${archive} -> ${DEST}"
skopeo copy "oci-archive:${archive}" "docker://${DEST}"

echo ">> Confirming identity in Nexus"
expected="$(cat IMAGE_ID)"
actual="$(skopeo inspect --raw "docker://${DEST}" | jq -r '.config.digest' | sed 's/^sha256://')"
if [[ "$expected" == "$actual" ]]; then
  echo "OK: image ID ${expected:0:12} matches the low-side build"
else
  echo "MISMATCH: expected ${expected}, Nexus has ${actual}" >&2; exit 1
fi
