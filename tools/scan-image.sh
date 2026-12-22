#!/usr/bin/env bash
# scan-image.sh: LOW SIDE. Independent vulnerability check of a built image, using Trivy.
# Run it after tools/build-image.sh has succeeded. It reads the image and never changes,
# tags or deletes it, and build-image.sh does not call it.
#
# Usage: tools/scan-image.sh <tag>            e.g. tools/scan-image.sh 2.21-1
# Env:   IMAGE_NAME=localhost/ansible-rt      image name used by build-image.sh
#        SEVERITY=HIGH,CRITICAL               severities that fail the check
#        IGNORE_UNFIXED=1                     ignore findings that have no fix yet (0 = count them)
#        SKIP_DB_UPDATE=1                     use the cached Trivy database, no network
#        REPORT_DIR=~/.local/state/ansible-rt/scans   where reports go (kept outside the repo so
#                                             build-image.sh still sees a clean Git tree)
#
# Accepted risks: list the CVE IDs in ./.trivyignore (one per line, with a comment saying why
# and until when) and commit it, so the exception is reviewed like any other change.
#
# Exit codes: 0 = no findings at or above SEVERITY
#             1 = findings at or above SEVERITY (do not package this image)
#             2 = the scan could not run (missing tool or image, Trivy error)
set -euo pipefail
cd "$(dirname "$0")/.."

TAG="${1:?usage: $0 <tag>   e.g. 2.21-1}"
IMAGE="${IMAGE_NAME:-localhost/ansible-rt}:${TAG}"
SEVERITY="${SEVERITY:-HIGH,CRITICAL}"
IGNORE_UNFIXED="${IGNORE_UNFIXED:-1}"
REPORT_DIR="${REPORT_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/ansible-rt/scans}"

die() { echo "ERROR: $*" >&2; exit 2; }

for t in trivy podman jq; do
  command -v "$t" >/dev/null 2>&1 || die "$t not found on PATH (see README, Prerequisites)"
done
podman image exists "$IMAGE" || die "$IMAGE not found locally (run tools/build-image.sh $TAG first)"

mkdir -p "$REPORT_DIR"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
base="${REPORT_DIR}/trivy-${TAG}-${stamp}"
image_id="$(podman image inspect --format '{{.Id}}' "$IMAGE")"

# Scan an exported archive: it needs no Podman socket, and it is the same form that
# transfer/package-low.sh puts in the bundle.
echo ">> Exporting $IMAGE for scanning"
podman save --format oci-archive -o "$WORK/image.oci.tar" "$IMAGE"

common=(--quiet --scanners vuln --severity "$SEVERITY")
[[ "$IGNORE_UNFIXED" == 1 ]] && common+=(--ignore-unfixed)
[[ -f .trivyignore ]] && common+=(--ignorefile .trivyignore)

db=()
[[ "${SKIP_DB_UPDATE:-0}" == 1 ]] && db+=(--skip-db-update)

echo ">> Scanning (severity: $SEVERITY; unfixed ignored: $IGNORE_UNFIXED)"
# Machine-readable report first. Exit code 0 here: the pass/fail decision below is made
# from the report, so a Trivy failure (exit 2) is never mistaken for "no findings".
trivy image "${common[@]}" ${db[@]+"${db[@]}"} --format json -o "${base}.json" \
  --input "$WORK/image.oci.tar" || die "trivy failed to scan $IMAGE (database download or archive error)"

# Human-readable table from the same, already-updated database.
trivy image "${common[@]}" --skip-db-update --format table -o "${base}.txt" \
  --input "$WORK/image.oci.tar" || die "trivy failed to render the report"

count="$(jq '[.Results[]? | .Vulnerabilities[]?] | length' "${base}.json")"
critical="$(jq '[.Results[]? | .Vulnerabilities[]? | select(.Severity=="CRITICAL")] | length' "${base}.json")"
high="$(jq '[.Results[]? | .Vulnerabilities[]? | select(.Severity=="HIGH")] | length' "${base}.json")"

{
  echo "image:        $IMAGE"
  echo "image ID:     $image_id"
  echo "scanned (UTC): $stamp"
  echo "severity:     $SEVERITY   ignore unfixed: $IGNORE_UNFIXED   ignorefile: $([[ -f .trivyignore ]] && echo .trivyignore || echo none)"
  echo "trivy:        $(trivy --version | tr '\n' ' ')"
  echo "findings:     $count   (CRITICAL $critical, HIGH $high)"
} > "${base}.summary.txt"

echo
cat "${base}.summary.txt"
echo "reports:      ${base}.{json,txt,summary.txt}"
echo

if [[ "$count" -gt 0 ]]; then
  echo "FAIL: $count finding(s) at severity $SEVERITY. Read ${base}.txt," >&2
  echo "      then rebuild with updated inputs (a new tag), or record an accepted risk in .trivyignore." >&2
  exit 1
fi
echo "PASS: no findings at severity $SEVERITY in $IMAGE"
