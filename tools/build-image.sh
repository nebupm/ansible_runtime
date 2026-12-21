#!/usr/bin/env bash
# build-image.sh: LOW SIDE. Build the image from the committed ./context with plain podman,
# stamp it with version/revision labels, and run the self-test.
#
# Usage: tools/build-image.sh <tag>          e.g. tools/build-image.sh 2.21-1
# Env:   IMAGE_NAME=localhost/ansible-rt    ALLOW_DIRTY=1 (not for release builds)
#        FORCE=1 (replace an existing local tag; never for a tag already shipped)
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?usage: $0 <tag>   e.g. 2.21-1}"
IMAGE="${IMAGE_NAME:-localhost/ansible-rt}:${TAG}"

[[ -f context/Containerfile ]] || { echo "ERROR: no context/Containerfile (run tools/generate-context.sh)" >&2; exit 1; }

# Traceability: a release image must come from a clean, committed tree.
if [[ -n "$(git status --porcelain 2>/dev/null)" && "${ALLOW_DIRTY:-0}" != 1 ]]; then
  echo "ERROR: uncommitted changes; commit first (or ALLOW_DIRTY=1 for a throwaway build)" >&2
  git status --short >&2
  exit 1
fi

# Tags are immutable once shipped.
if podman image exists "$IMAGE" && [[ "${FORCE:-0}" != 1 ]]; then
  echo "ERROR: $IMAGE already exists locally; bump the tag (or FORCE=1 if it was never shipped)" >&2
  exit 1
fi

rev="$(git rev-parse --short HEAD 2>/dev/null || echo unknown)"
echo ">> Building $IMAGE from context/ (git $rev)"
podman build \
  --label "org.opencontainers.image.version=${TAG}" \
  --label "org.opencontainers.image.revision=${rev}" \
  --label "org.opencontainers.image.created=$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -f context/Containerfile -t "$IMAGE" context

echo ">> Self-test"
podman run --rm "$IMAGE" rt-selftest

echo ">> Built and verified: $IMAGE  (ID $(podman image inspect --format '{{.Id}}' "$IMAGE" | cut -c1-12))"
