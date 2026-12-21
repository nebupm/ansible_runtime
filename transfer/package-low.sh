#!/usr/bin/env bash
# package-low.sh: export a built image as a self-contained, verifiable transfer bundle.
#
# Usage: package-low.sh <image:tag> [outdir]
#   e.g. package-low.sh localhost/ansible-rt:2.21-1 /media/transfer
#
# Optional: GPG_KEY=<key-id> signs the checksum file; syft/trivy are used if installed.
set -euo pipefail

IMAGE="${1:?usage: $0 <image:tag> [outdir]}"
OUTROOT="${2:-./transfer-out}"
TAG="${IMAGE##*:}"
NAME="$(basename "${IMAGE%:*}")"
mkdir -p "$OUTROOT"
BUNDLE="$(cd "$OUTROOT" && pwd)/${NAME}-${TAG}"
if [[ -e "$BUNDLE" ]]; then
  echo "ERROR: $BUNDLE already exists; refusing to overwrite a bundle" >&2
  exit 1
fi
mkdir -p "$BUNDLE"

echo ">> Self-test (refuse to package a broken image)"
podman run --rm "$IMAGE" rt-selftest

echo ">> Exporting ${IMAGE} as OCI archive"
podman save --format oci-archive -o "${BUNDLE}/${NAME}-${TAG}.oci.tar" "$IMAGE"

echo ">> Recording identity and contents"
podman image inspect "$IMAGE" > "${BUNDLE}/image-inspect.json"
podman image inspect --format '{{.Id}}' "$IMAGE" > "${BUNDLE}/IMAGE_ID"   # config digest: survives save/push/pull
podman run --rm "$IMAGE" sh -c \
  'ansible --version; echo; ansible-galaxy collection list; echo; (pip list 2>/dev/null || python3.12 -m pip list)' \
  > "${BUNDLE}/CONTENTS.txt" 2>&1

if top="$(git rev-parse --show-toplevel 2>/dev/null)"; then
  echo ">> Archiving build source at $(git -C "$top" rev-parse --short HEAD)"
  git -C "$top" archive --format=tar.gz -o "${BUNDLE}/source.tar.gz" HEAD
  git -C "$top" rev-parse HEAD > "${BUNDLE}/SOURCE_REVISION"
fi

command -v syft  >/dev/null && { echo ">> SBOM";  syft "$IMAGE" -o spdx-json > "${BUNDLE}/sbom.spdx.json"; }
command -v trivy >/dev/null && { echo ">> Scan";  trivy image --input "${BUNDLE}/${NAME}-${TAG}.oci.tar" \
                                                    --format json -o "${BUNDLE}/trivy.json"; }

echo ">> Checksums"
( cd "$BUNDLE" && find . -type f ! -name 'SHA256SUMS*' -printf '%P\n' | sort | xargs sha256sum > SHA256SUMS )
if [[ -n "${GPG_KEY:-}" ]]; then
  ( cd "$BUNDLE" && gpg --local-user "$GPG_KEY" --armor --detach-sign SHA256SUMS )
fi

echo ">> Bundle ready: ${BUNDLE}"
ls -lh "$BUNDLE"
