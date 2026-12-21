#!/usr/bin/env bash
# discover-usage.sh: inventory what your EXISTING Ansible setup actually uses. 
# You don't need to run this on the new image, just on your current jump host.
# Only Run on the current jump host, from the root of your Ansible repo.
# Results go to ./discovery/ - use them to write pkgs/requirements.yaml / pkgs/requirements.in.
set -euo pipefail
OUT=./discovery
mkdir -p "$OUT"

echo ">> Current Ansible and the Python it runs on"
ansible --version > "$OUT/ansible-version.txt" 2>&1 || true
py="$(sed -n 's/^ *python version = .*(\(\/[^)]*\))$/\1/p' "$OUT/ansible-version.txt" | head -1)"
if [[ -n "$py" && -x "$py" ]]; then
  "$py" -m pip list --format=freeze > "$OUT/pip-freeze.txt" 2>/dev/null || true
fi

echo ">> Installed collections"
ansible-galaxy collection list > "$OUT/collections-installed.txt" 2>&1 || true
awk 'NF>=2 && $1 ~ /^[a-z0-9_]+\.[a-z0-9_]+$/ {print $1}' "$OUT/collections-installed.txt" \
  | sort -u > "$OUT/.installed-names"

echo ">> FQCN references in your code (modules, lookups, filters, plugins)"
grep -rhoE --include='*.yaml' --include='*.yaml' --include='*.j2' \
     '\b[a-z0-9_]+\.[a-z0-9_]+\.[a-z0-9_]+\b' . 2>/dev/null \
  | grep -vE '^(ansible\.builtin|ansible\.legacy)\.' \
  | awk -F. 'NR==FNR {ok[$0]=1; next} ($1"."$2) in ok' "$OUT/.installed-names" - \
  | sort | uniq -c | sort -rn > "$OUT/fqcn-usage.txt" || true

awk '{split($2,p,"."); print p[1]"."p[2]}' "$OUT/fqcn-usage.txt" | sort | uniq -c | sort -rn \
  > "$OUT/collections-used.txt"

echo ">> Declared requirements already in the repo"
find . -path ./discovery -prune -o \( -name 'requirements.yaml' -o -name 'requirements.txt' \) -print \
  > "$OUT/existing-requirements-files.txt"

rm -f "$OUT/.installed-names"
echo
echo "Collections referenced by FQCN (count, collection):"
cat "$OUT/collections-used.txt"
echo
echo "NOTE: short, non-FQCN module names (e.g. 'win_copy:') are not caught here."
echo "      Run ansible-lint (fqcn rule) or --syntax-check in the new image to find them."
echo "Results go to ./discovery/ - use them to write pkgs/requirements.yaml / pkgs/requirements.in."
echo "Note: This is only a starting point, you may need to add/remove collections based on your actual usage."
