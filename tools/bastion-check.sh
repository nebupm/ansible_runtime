#!/usr/bin/env bash
# Print the OS and package versions that matter for moving a Podman container to
# another Oracle Linux 9 host (e.g. the bastion), so they can be compared with the lab.
#
# READ-ONLY: no sudo, no dnf, no installs, no service changes, no network calls. It only
# runs rpm queries, version and list commands, and reads of files. The only thing it
# creates is a temporary directory under /tmp for the Ansible tools, removed on exit.
# Safe to run on a production host.
# Run the same script on the lab VM and the bastion and compare the two outputs.
set -uo pipefail

section() { printf '\n== %s\n' "$1"; }

section "OS"
head -n 2 /etc/oracle-release 2>/dev/null || head -n 2 /etc/os-release 2>/dev/null
uname -r
getenforce 2>/dev/null || echo "getenforce: not available"

section "Packages (rpm query only)"
rpm -q podman crun conmon netavark aardvark-dns slirp4netns passt containers-common \
  openssl-libs openssh-server glibc python3 2>&1

section "Running versions"
podman --version 2>&1
ssh -V 2>&1
python3 --version 2>&1

section "sshd vs OpenSSL (a mismatch here breaks new SSH logins)"
rpm -q --queryformat '%{NAME} %{VERSION}-%{RELEASE} installed %{INSTALLTIME:date}\n' openssl-libs openssh-server 2>&1
systemctl is-active sshd 2>&1

section "Rootless Podman prerequisites (current user)"
id -un
echo "subuid: $(grep -c "^$(id -un):" /etc/subuid 2>/dev/null || echo 0) entries"
echo "subgid: $(grep -c "^$(id -un):" /etc/subgid 2>/dev/null || echo 0) entries"
grep -E '^\s*driver\s*=' /etc/containers/storage.conf 2>/dev/null || echo "storage driver: default"

section "Free space for images"
df -h /var/lib/containers "$HOME" 2>/dev/null

section "Recent package changes (last 5)"
rpm -qa --last 2>/dev/null | head -5

# --- Ansible and Python inventory (for building a requirements file) ---------------
# Only listing commands are used: no pip install, no `pip list --outdated`, no
# ansible-galaxy install, no playbook or module runs, and nothing is contacted over the
# network. Ansible tools create a temporary directory while they run; it is placed under
# /tmp and removed on exit.
ANSIBLE_TMP="$(mktemp -d)"
trap 'rm -rf "${ANSIBLE_TMP}"' EXIT
export ANSIBLE_LOCAL_TEMP="${ANSIBLE_TMP}"

section "Ansible"
if command -v ansible >/dev/null 2>&1; then
  ansible --version 2>&1
else
  echo "ansible: not found on PATH for $(id -un)"
fi

section "Ansible collections (every collection search path, as listed by ansible-galaxy)"
GALAXY_OUT=""
if command -v ansible-galaxy >/dev/null 2>&1; then
  GALAXY_OUT="$(ansible-galaxy collection list 2>&1)"
  # With no collection directory ansible-galaxy prints "None of the provided paths were
  # usable" plus its usage text; treat any ERROR! output as "no collections".
  if [[ "${GALAXY_OUT}" == *"ERROR!"* ]]; then
    echo "No collections found. ansible-galaxy reported:"
    printf '%s\n' "${GALAXY_OUT}" | grep -m1 'ERROR!'
    echo "Search paths: $(ansible --version 2>/dev/null | sed -n 's/^ *ansible collection location = //p')"
    GALAXY_OUT=""
  else
    printf '%s\n' "${GALAXY_OUT}"
  fi
else
  echo "ansible-galaxy: not found on PATH for $(id -un)"
fi

section "Collections as requirements.yml entries"
if [[ -n "${GALAXY_OUT}" ]]; then
  echo "collections:"
  printf '%s\n' "${GALAXY_OUT}" | awk '$1 ~ /^[a-z0-9_]+\.[a-z0-9_]+$/ && $2 ~ /^[0-9]/ { printf "  - name: %s\n    version: \"%s\"\n", $1, $2 }'
else
  echo "(no collection data)"
fi

section "Ansible roles"
if command -v ansible-galaxy >/dev/null 2>&1; then
  ansible-galaxy role list 2>&1
fi

section "Dependencies declared by installed collections (requirements.txt / bindep.txt)"
if [[ -n "${GALAXY_OUT}" ]]; then
  found=0
  while IFS= read -r cpath; do
    [[ -d "${cpath}" ]] || continue
    while IFS= read -r depfile; do
      found=1
      echo "--- ${depfile}"
      cat "${depfile}" 2>&1
    done < <(find "${cpath}" -mindepth 3 -maxdepth 3 \( -name requirements.txt -o -name bindep.txt \) 2>/dev/null | sort)
  done < <(printf '%s\n' "${GALAXY_OUT}" | sed -n 's/^# \(\/.*\)$/\1/p')
  [[ ${found} -eq 1 ]] || echo "(none found)"
fi

section "Python interpreters"
for py in /usr/bin/python3*; do
  [[ -x "${py}" && ! -d "${py}" ]] && printf '%s  %s\n' "${py}" "$("${py}" --version 2>&1)"
done

section "Python packages: system python3 (pip freeze; not a list of direct dependencies)"
python3 -m pip --disable-pip-version-check freeze 2>&1 || echo "pip not available for python3"

section "Python packages: virtual environments (~/venvs/* and the active venv)"
venvs=()
for d in "${HOME}"/venvs/*/; do
  [[ -x "${d}bin/python" ]] && venvs+=("${d%/}")
done
if [[ -n "${VIRTUAL_ENV:-}" && -x "${VIRTUAL_ENV}/bin/python" ]]; then
  already=0
  for v in "${venvs[@]:-}"; do [[ "${v}" == "${VIRTUAL_ENV}" ]] && already=1; done
  [[ ${already} -eq 1 ]] || venvs+=("${VIRTUAL_ENV}")
fi
if [[ ${#venvs[@]} -eq 0 ]]; then
  echo "(none found)"
else
  for v in "${venvs[@]}"; do
    echo "--- ${v}  ($("${v}/bin/python" --version 2>&1))"
    "${v}/bin/python" -m pip --disable-pip-version-check freeze 2>&1
  done
fi
echo "Other venvs under \$HOME (listed, not inspected):"
find "${HOME}" -maxdepth 4 -name pyvenv.cfg -not -path "${HOME}/venvs/*" 2>/dev/null | sed 's|/pyvenv.cfg$||' | head -10

section "Ansible-related tools on PATH"
for t in ansible-builder ansible-runner ansible-navigator ansible-lint; do
  if command -v "${t}" >/dev/null 2>&1; then
    printf '%s: %s\n' "${t}" "$("${t}" --version 2>&1 | head -1)"
  else
    echo "${t}: not found"
  fi
done

section "What this inventory did NOT look at"
echo "Other users' homes and /root, venvs outside ~/venvs, execution-environment images,"
echo "and Python or collections inside containers. Run the script as those users, or inspect"
echo "the images, to cover them."
