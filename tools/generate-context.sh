#!/usr/bin/env bash
# generate-context.sh: LOW SIDE. Render execution-environment.yaml + lock files into a
# plain podman build context (./context) using `ansible-builder create`.
# The context is committed to Git and reviewed; the build itself never needs ansible-builder.
#
# Inputs: execution-environment.yaml (repo root) and the lock files in pkgs/.
#
# Usage: tools/generate-context.sh
# Env:   PY=python3.12   BUILDER_SPEC="ansible-builder>=3.1,<4"   BUILDER_VENV=~/.venvs/ansible-builder
set -euo pipefail
cd "$(dirname "$0")/.."

PY="${PY:-python3.12}"
BUILDER_SPEC="${BUILDER_SPEC:-ansible-builder>=3.1,<4}"
VENV="${BUILDER_VENV:-$HOME/.venvs/ansible-builder}"

for f in execution-environment.yaml pkgs/requirements.lock.yaml pkgs/requirements.txt pkgs/bindep.txt; do
  [[ -f "$f" ]] || { echo "ERROR: missing $f (run tools/resolve-deps.sh first)" >&2; exit 1; }
done

if [[ ! -x "$VENV/bin/ansible-builder" ]]; then
  echo ">> Creating ansible-builder venv at $VENV"
  "$PY" -m venv "$VENV"
  "$VENV/bin/pip" install -q --upgrade pip "$BUILDER_SPEC"
fi

echo ">> Regenerating ./context (previous content is discarded by design)"
rm -rf context
"$VENV/bin/ansible-builder" create -f execution-environment.yaml --context context -v 2
"$VENV/bin/ansible-builder" --version > context/BUILDER_VERSION

echo
echo "Context generated. Review and commit it:"
echo "  git status -- context/"
echo "  git diff   -- context/Containerfile"
