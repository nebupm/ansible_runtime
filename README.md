# ansible-rt: Operator Guide

`ansible-rt` is a containerised Ansible control runtime: Python 3.12, ansible-core 2.21, collections, libraries and helper tools in one Podman image. It is built and released on the low side under Git control, carried across the air gap, and installed **once** on the high-side jump host for **all users**, without touching the system Ansible.

This guide is organised by role. It also holds the reference for every script: what it does, how it is run, its key failure points, and how to run it by hand. Reasons are in [`docs/design.md`](docs/design.md); resolutions, implementation actions and open decisions are in [`docs/open-items.md`](docs/open-items.md).

---

## Contents

- [Roles at a glance](#roles-at-a-glance)
- [Repository layout](#repository-layout)
- [Prerequisites](#prerequisites)
- Workflows
  - [W1. Change a package (maintainer)](#w1-change-a-package-maintainer)
  - [W2. Handle a refresh merge request (maintainer, code owner)](#w2-handle-a-refresh-merge-request-maintainer-code-owner)
  - [W3. Release (release manager)](#w3-release-release-manager)
  - [W4. Adopt a release on the jump host (administrator)](#w4-adopt-a-release-on-the-jump-host-administrator)
  - [W5. Daily use (users)](#w5-daily-use-users)
  - [W6. Onboard a user (administrator)](#w6-onboard-a-user-administrator)
  - [W7. Onboard a repository (users)](#w7-onboard-a-repository-users)
  - [W8. Full re-create](#w8-full-re-create)
- [Shared installation (administrator, once)](#shared-installation-administrator-once)
- [Script reference](#script-reference)
- [Troubleshooting quick checks](#troubleshooting-quick-checks)

---

## Roles at a glance

| Role | Works in | Does | Workflow |
|---|---|---|---|
| Maintainer | Git (low side) | Edits inputs on a branch, opens merge requests | W1, W2 |
| Code owner | Git (low side) | Reviews and approves changes to packages, build definition and accepted risks | W1, W2 |
| Release manager | Git and the build host staging area | Creates the release tag, checks the release report, signs and carries the bundle | W3 |
| Pipeline (runner account) | Build host | Resolves, generates, builds, self-tests, scans, packages. The **only** builder | W1 to W3 |
| Transfer team | Both sides | Verifies the bundle and pushes it to Nexus | — |
| Jump host administrator | Jump host | Maintains the shared installation and store, activates and rolls back tags, onboards users | W4, W6, Shared installation |
| User | Jump host | Runs Ansible through `ansible-rt` from their own repository | W5, W7 |

---

## Repository layout

```
ansible-rt/
├── execution-environment.yaml   INPUT  image definition (ansible-builder v3 schema), base image digest
├── .trivyignore                 INPUT  accepted vulnerabilities, each with reason and review date
├── <ci pipeline file>           INPUT  MR, release, refresh, re-scan, housekeeping pipelines (platform per OD-1)
├── CODEOWNERS                   INPUT  approvers for pkgs/, execution-environment.yaml, scripts/, .trivyignore
├── pkgs/
│   ├── requirements.yaml        INPUT  direct collections, pinned exactly
│   ├── requirements.in          INPUT  direct Python packages
│   ├── bindep.in                INPUT  direct OS packages
│   ├── requirements.lock.yaml   GEN    all collections, exact versions
│   ├── requirements.combined.txt GEN   all Python requirements + which collection asked (review aid)
│   ├── requirements.txt         GEN    fully pinned Python set
│   └── bindep.txt               GEN    merged OS packages
├── context/                     GEN    build context from `ansible-builder create`
├── scripts/                     INPUT  tools baked into the image (rt-selftest, list-my-inventory, …)
├── tools/                       INPUT  discover-usage.sh, resolve-deps.sh, generate-context.sh,
│                                       build-image.sh, scan-image.sh, bastion-check.sh
├── transfer/                    INPUT  package-low.sh; publish-high.sh (reference for the transfer team)
├── bin/
│   ├── ansible-rt               INPUT  shared wrapper  → /opt/ansible-rt/bin/
│   └── ansible-rt.cfg           INPUT  registry, image name, active tag  → /opt/ansible-rt/bin/
├── etc/
│   ├── storage-admin.conf       INPUT  shared store, administrator side  → /opt/ansible-rt/etc/
│   └── storage-user.conf        INPUT  shared store, user side           → /opt/ansible-rt/etc/
├── docs/
│   ├── design.md
│   └── open-items.md
└── README.md
```

`INPUT` files are changed by people through merge requests. `GEN` files are changed **only** by the pipeline bot. A merge request that edits a `GEN` file by hand fails the verify stage. Files marked `→` are installed on the jump host from `source.tar.gz` in the bundle.

---

## Prerequisites

**Build host (OL9), runner account** (set up once by the build host administrator):

```bash
sudo dnf install -y podman python3.12 git jq skopeo gnupg2
# trivy (required, scan gate) and syft (SBOM) from their releases
# runner: shell executor under a dedicated account (e.g. ansible-rt-ci) with rootless Podman,
#         subuid/subgid entries, lingering enabled, one job at a time
# staging: /srv/ansible-rt/bundles owned by the runner account, readable by release managers
```

Internet access is needed to `container-registry.oracle.com`, PyPI, Ansible Galaxy and the Trivy database (configure `HTTPS_PROXY`, `pip.conf` and the Galaxy server in `ansible.cfg` for the runner account if a proxy is used).

**Jump host (OL8 now, OL9 later)**, once, by the administrator:

```bash
sudo dnf install -y podman fuse-overlayfs git podman-catatonit   # on OL9: catatonit
```

Also needed: the Nexus CA at `/etc/containers/certs.d/<nexus-host:port>/ca.crt`, and a `podman login` for **root** (the administrator pulls into the shared store). Users need no Nexus access.

**Each user**: see [W6](#w6-onboard-a-user-administrator).

---

## W1. Change a package (maintainer)

Use this for any change to the image: a collection, a Python library, an OS package, a helper tool, a build step, or an ansible-core upgrade.

```mermaid
flowchart TD
    A["Branch: edit INPUT files only"] --> B["Push, open merge request"]
    B --> C["MR pipeline: regenerate"]
    C -- "generated files changed" --> D["Bot commit to the branch"]
    D --> C
    C -- "nothing to regenerate" --> E["verify, build + rt-selftest, scan, report"]
    E -- fail --> A
    E -- pass --> F["Code owner review of the lock and context diff"]
    F -- changes needed --> A
    F -- approved --> G["Merge to main"]
```

| Change | Edit (INPUT) |
|---|---|
| Add or upgrade a collection | `pkgs/requirements.yaml` (exact version) |
| Add or change a Python library | `pkgs/requirements.in` (`==` to freeze, a range to allow movement) |
| Add an OS package | `pkgs/bindep.in` |
| Add or change a helper tool | `scripts/<tool>` |
| Custom build step | `additional_build_steps` in `execution-environment.yaml` |
| ansible-core minor upgrade | Core version in `execution-environment.yaml` and the `CORE` setting used by `resolve-deps.sh` (read the porting guide first) |
| Accept a vulnerability | `.trivyignore` (reason and review date; security approval) |

```bash
git switch -c change/add-netbox-collection
$EDITOR pkgs/requirements.yaml
git commit -am "Add netbox.netbox 3.21.0"
git push -u origin HEAD          # open the merge request; the pipeline does the rest
```

**Review checklist for code owners.** The pipeline's report stage posts the lock-file diff against `main`.

| File | Look for |
|---|---|
| `pkgs/requirements.lock.yaml` | Only the intended collections moved; no surprise transitive collections |
| `pkgs/requirements.combined.txt` | Every new Python package has a reason (the collection that pulled it in is named) |
| `pkgs/requirements.txt` | Only what the change needs moved; no unexpected major-version jumps |
| `pkgs/bindep.txt` | New OS packages are expected |
| `context/Containerfile`, `context/BUILDER_VERSION` | Nothing unexplained by the inputs (generator drift) |
| Scan summary | Pass; any new `.trivyignore` entry is justified |

**Pipeline failures in W1:**

| Stage | Symptom | Fix |
|---|---|---|
| regenerate | Resolution error (collection conflict, `uv` "no solution found") | Adjust pins in the input; see the [`resolve-deps.sh`](#toolsresolve-depssh) failure table |
| regenerate | Bot push rejected | Branch protection or bot permissions (IA-7) |
| verify | "generated file changed outside a bot commit" | Revert the manual edit of the `GEN` file; change the input instead |
| verify | Context drift | Someone edited `context/`, or `BUILDER_SPEC` changed; regenerate through an input change |
| build | Build or `rt-selftest` failure | See [`build-image.sh`](#toolsbuild-imagesh) and [`rt-selftest`](#scriptsrt-selftest-inside-the-image) |
| scan | Findings | Raise the fixed version in the input, or refresh the base digest; `.trivyignore` only with approval |

---

## W2. Handle a refresh merge request (maintainer, code owner)

The monthly refresh job opens a merge request named like `Dependency refresh YYYY-MM-DD`. It contains:
- Python packages upgraded within the ranges in `pkgs/requirements.in`;
- the current `oraclelinux:9-slim` digest in `execution-environment.yaml`;
- the regenerated `context/`.

Direct collections are pinned, so they never move in a refresh; upgrade them deliberately with W1.

Review it with the W1 checklist. The pipeline has already built, self-tested and scanned it. Then:
- **Accept:** approve and merge. The next release picks it up.
- **Partially accept:** push a commit to the refresh branch that pins anything that should not move (`==` in `pkgs/requirements.in`). The pipeline regenerates.
- **Reject:** close it. Nothing changes.

If the weekly re-scan reports a fixable vulnerability in a released tag, a maintainer starts a refresh by hand: run the refresh job on demand, or make a W1 change that raises the affected package.

---

## W3. Release (release manager)

```mermaid
flowchart TD
    A["main is green and contains the wanted changes"] --> B["Create protected tag, e.g. 2.21-3"]
    B --> C["Release pipeline: guard, build + rt-selftest, scan, package to staging, report"]
    C -- fail --> X["Fix with W1; new tag number"]
    C -- pass --> D["Read the release report"]
    D --> E["Sign SHA256SUMS, copy the bundle to media"]
    E --> F[["Handover to the transfer team"]]
```

**1. Choose the tag.** Use the next build number for the current core minor (`2.21-2` → `2.21-3`), or `<new minor>-1` after a core upgrade. A tag that has ever been pushed is never reused, even if its pipeline failed.

```bash
git fetch --tags && git tag --list '2.21-*' | sort -V | tail -1
git tag -a 2.21-3 -m "ansible-rt 2.21-3" origin/main
git push origin 2.21-3
```

**2. Check the release report** published by the pipeline:
- `git diff <previous tag> 2.21-3 -- pkgs/ context/`
- the `CONTENTS.txt` diff and the SBOM package diff against the previous bundle
- the scan summary

**3. Sign and copy.** The bundle is at `/srv/ansible-rt/bundles/ansible-rt-2.21-3/`.

```bash
cd /srv/ansible-rt/bundles/ansible-rt-2.21-3
sha256sum -c SHA256SUMS                                  # integrity before signing
gpg --armor --detach-sign --output /tmp/SHA256SUMS.asc SHA256SUMS
cp -r . /media/transfer/ansible-rt-2.21-3/ && cp /tmp/SHA256SUMS.asc /media/transfer/ansible-rt-2.21-3/
```

The staging directory is owned by the runner account, which is why the signature is written to `/tmp` and copied onto the media.

**4. Hand over** the media with the target reference `<nexus>/ansible/ansible-rt:2.21-3` (naming per OD-2), the `IMAGE_ID` value, and the public key if it changed.

**Optional: test on a low-side OL8 VM** that mirrors the jump host before handover:

```bash
podman load -i /media/transfer/ansible-rt-2.21-3/ansible-rt-2.21-3.oci.tar
podman run --rm --pull=never localhost/ansible-rt:2.21-3 rt-selftest
```

---

## W4. Adopt a release on the jump host (administrator)

All store operations use the administrator storage configuration. For readability:

```bash
ADM='env CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-admin.conf'
NEW=nexus.example.internal:8443/ansible/ansible-rt:2.21-3
```

| Step | Command | Who is affected |
|---|---|---|
| 1. Pull into the shared store | `sudo $ADM podman pull "$NEW"` | Nobody (additive) |
| 2. Verify identity | `sudo $ADM podman image inspect --format '{{.Id}}' "$NEW"` must equal `IMAGE_ID` from the bundle | Nobody |
| 3. Self-test as an ordinary user | `ANSIBLE_RT_TAG=2.21-3 ansible-rt rt-selftest` → `== PASS` | Only you |
| 4. Pilot (optional) | Selected users export `ANSIBLE_RT_TAG=2.21-3` in their shell for a few days | Only pilots |
| 5. Activate | Edit `tag = 2.21-3` in `/opt/ansible-rt/bin/ansible-rt.cfg` | Every user's **next** command |
| 6. Announce | Tell users the new tag and what changed (the release report) | — |

**Rollback:** set `tag` back to the previous value in `/opt/ansible-rt/bin/ansible-rt.cfg`. It takes effect at once for the next command.

**Retention:** always keep the active and the previous tag. Remove only older tags, in an announced window, because a run still using a removed tag would fail:

```bash
sudo $ADM podman images                                   # what is in the shared store
sudo $ADM podman rmi nexus.example.internal:8443/ansible/ansible-rt:2.21-1
```

**Wrapper or configuration changes** arrive in `source.tar.gz` of the bundle. Install them in the same window as the tag activation:

```bash
sudo install -m 0755 bin/ansible-rt              /opt/ansible-rt/bin/ansible-rt
sudo install -m 0644 etc/storage-user.conf       /opt/ansible-rt/etc/storage-user.conf
```

Keep the existing `ansible-rt.cfg`, and change only its `tag` line.

---

## W5. Daily use (users)

Run every command from inside **your own** Git checkout. The wrapper mounts that checkout as `/work`, runs as your own user, and uses your own keys and settings.

```bash
cd ~/my-ansible-repo
ansible-rt --show-config                                   # active image and configuration
ansible-rt ansible all -i inventories/prod --list-hosts
ansible-rt ansible-playbook -i inventories/prod site.yaml --check
ansible-rt ansible-lint site.yaml roles/webserver/
ansible-rt list-my-inventory -i inventories/prod
ansible-rt bash                                            # shell inside the runtime
```

Always prefix commands with `ansible-rt`. Plain `ansible` on the jump host is the system Ansible that other projects use. Do not create symlinks named `ansible` or `ansible-playbook` anywhere on a shared `PATH`.

| What you supply | Where it lives | In the container |
|---|---|---|
| Playbooks, roles, inventory, `ansible.cfg` | Your Git checkout | `/work` (read-write; files you write stay yours) |
| SSH keys, agent | `~/.ssh`, `SSH_AUTH_SOCK` | Read-only; the private key never enters the container |
| Ansible Vault password file, HashiCorp Vault token | `ANSIBLE_VAULT_PASSWORD_FILE`, `~/.vault-token` | Read-only |
| `ANSIBLE_*`, `VAULT_*` settings | Your shell | Passed through; paths must be repository-relative |
| Anything outside the repository | — | Not visible unless mounted: `export ANSIBLE_RT_EXTRA="-v /srv/shared:/srv/shared:ro"` |

Things to know:
- `localhost` in a playbook is the **container**. API calls work there unchanged (same network identity as the jump host). Tasks that must change the jump host itself use `delegate_to: jumphost` (see W7).
- Write persistent output under the repository, for example `{{ playbook_dir }}/artifacts/` (ignored by Git). Anything written elsewhere is discarded.
- To try a tag that is not yet active: `ANSIBLE_RT_TAG=<tag> ansible-rt …` in your own shell only.
- Your runs never interfere with other users' runs. Two runs in the **same** checkout can conflict on files, exactly as with a host-installed Ansible.
- Keep `forks` within the team guideline (OD-4); everyone shares the jump host's CPU and memory.

---

## W6. Onboard a user (administrator)

| Check | Command | Fix |
|---|---|---|
| Rootless ID ranges | `grep "^<user>:" /etc/subuid /etc/subgid` | Local users usually have them. **Domain (sssd) users do not**: add a non-overlapping 65536 range to both files (IA-10) |
| Real login session | As the user: `echo $XDG_RUNTIME_DIR` → `/run/user/<uid>` | Log in over SSH or at the console. `su` or `sudo -u` sessions are not supported for rootless Podman |
| `known_hosts` exists | As the user: `touch ~/.ssh/known_hosts` | — |
| Works end to end | As the user: `ansible-rt rt-selftest` → `== PASS` | See [Shared installation troubleshooting](#troubleshooting-shared-installation) |

No Nexus login, pull or installation is needed per user.

---

## W7. Onboard a repository (users)

Before a repository is run through ansible-rt for the first time, list every task that runs on `localhost`:

```bash
grep -rnE --include='*.yaml' --include='*.yml' \
  'delegate_to:\s*(localhost|127\.0\.0\.1)|connection:\s*local|hosts:\s*localhost|local_action' .
```

Classify each hit (design §9.6):

| The task… | Action |
|---|---|
| Only calls an API (Vault, Infoblox, vCenter, AD, REST) | Nothing. It runs in the container |
| Writes files that must persist | Write under the repository (`{{ playbook_dir }}/artifacts/`), or a team path mounted with `ANSIBLE_RT_EXTRA` |
| Calls a CLI with `command`/`shell` | Request the CLI in the image (W1), or move the task to the jump host |
| Uses `become` or changes the jump host's own packages, files or services | Add a `jumphost` inventory host (SSH, Python ≥ 3.9 interpreter on the jump host) and use `delegate_to: jumphost` |

Also run, once: `ansible-rt ansible-playbook --syntax-check site.yaml` and `ansible-rt ansible-lint`. These find legacy short module names whose collection is missing from the image (request it with W1).

---

## W8. Full re-create

Use this when the build state cannot be trusted, after a long gap, or when the build host is replaced. Everything needed is in Git.

| Step | Where | Action |
|---|---|---|
| 1 | Git | Branch; delete all `GEN` files (`pkgs/requirements.lock.yaml`, `pkgs/requirements.combined.txt`, `pkgs/requirements.txt`, `pkgs/bindep.txt`, `context/`); open a merge request. The pipeline regenerates everything from the inputs |
| 2 | Build host (administrator) | Clear the runner account's state: the ansible-builder venv, pip, uv and Trivy caches, unshipped `localhost/ansible-rt` tags, dangling images (`podman system reset` only if the account is dedicated to this runner) |
| 3 | Git | Review (it is a full baseline, not a small diff), merge, release with a **new** tag (W3). Re-resolving can move versions within the allowed ranges, so this is never the same image as before |
| 4 | Jump host | Adopt with W4. Keep the previous tag until the new one is verified |

A new build host is the same procedure: register it as the runner (IA-7), then steps 1 to 4.

---

## Shared installation (administrator, once)

The design and the reasons are in `docs/design.md` §9.1–§9.3. In short, there is one wrapper, one configuration and one read-only image store, and every user runs their own rootless container from it.

```mermaid
flowchart LR
    subgraph shared["Installed once (root)"]
        W["/opt/ansible-rt/bin/ansible-rt + ansible-rt.cfg"]
        CF["/opt/ansible-rt/etc/storage-*.conf"]
        ST[("/opt/ansible-rt/storage: read-only image store")]
    end
    subgraph a["User A"]
        RA["~/repo-a, ~/.ssh"]
        CA["podman run --rm as A\n~/.local/share/ansible-rt/storage"]
    end
    subgraph b["User B"]
        RB["~/repo-b, ~/.ssh"]
        CB["podman run --rm as B\n~/.local/share/ansible-rt/storage"]
    end
    W --> CA
    W --> CB
    CF --> CA
    CF --> CB
    ST -- "read" --> CA
    ST -- "read" --> CB
    RA -- "/work, keys read-only" --> CA
    RB -- "/work, keys read-only" --> CB
```

### Install

From the extracted `source.tar.gz` of the first bundle:

```bash
# 1. layout
sudo install -d -m 0755 /opt/ansible-rt/bin /opt/ansible-rt/etc /opt/ansible-rt/storage
sudo install -m 0755 bin/ansible-rt            /opt/ansible-rt/bin/ansible-rt
sudo install -m 0644 bin/ansible-rt.cfg        /opt/ansible-rt/bin/ansible-rt.cfg      # registry = Nexus, tag = first release
sudo install -m 0644 etc/storage-admin.conf    /opt/ansible-rt/etc/storage-admin.conf
sudo install -m 0644 etc/storage-user.conf     /opt/ansible-rt/etc/storage-user.conf

# 2. SELinux label for the store (enforcing hosts)
sudo semanage fcontext -a -e /var/lib/containers/storage /opt/ansible-rt/storage
sudo restorecon -R /opt/ansible-rt/storage

# 3. first image into the store (root logs in to Nexus once)
ADM='env CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-admin.conf'
sudo podman login nexus.example.internal:8443
sudo $ADM podman pull nexus.example.internal:8443/ansible/ansible-rt:2.21-1
sudo $ADM podman image inspect --format '{{.Id}}' nexus.example.internal:8443/ansible/ansible-rt:2.21-1   # = IMAGE_ID

# 4. PATH for every login shell (the image is selected by ansible-rt.cfg, not here)
echo 'export PATH=/opt/ansible-rt/bin:$PATH' | sudo tee /etc/profile.d/ansible-rt.sh >/dev/null
```

Do **not** `chmod -R` the store, and do **not** add the store to `/etc/containers/storage.conf`. The first would destroy the real file modes inside the image. The second would change Podman's behaviour for other projects, and users with their own `storage.conf` would ignore it anyway.

### Acceptance test

Run this on the low-side OL8 test VM first, then on the jump host. It is also re-run after every Podman upgrade and after the OL9 upgrade. It closes IA-8 when every row passes.

| # | Check | How | Pass |
|---|---|---|---|
| 1 | Admin store settings | `sudo $ADM podman info --format '{{.Store.GraphRoot}} {{.Store.GraphDriverName}}'` | `/opt/ansible-rt/storage overlay` |
| 2 | Real modes kept | `sudo getfattr -n user.containers.override_stat -R /opt/ansible-rt/storage/overlay 2>/dev/null \| head` | Attributes present on layer files |
| 3 | User storage settings | As a user: `CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf podman info --format '{{.Store.GraphRoot}} {{.Store.RunRoot}}'` | Per-user paths from `storage-user.conf`, not the user's default storage |
| 4 | Visibility | As a user who never pulled: `CONTAINERS_STORAGE_CONF=… podman images` | The tag is listed, marked read-only |
| 5 | Run | As that user: `ansible-rt rt-selftest` | `== PASS`, no lock, storage, `newuidmap` or permission errors |
| 6 | Ownership seen in the container | `ansible-rt bash -c 'stat -c "%U %a" /etc/shadow /usr/bin/python3.12'` | `/etc/shadow` shows `root` with its original restrictive mode (not 755); `python3.12` is executable |
| 7 | No per-user image copy | `du -sh ~/.local/share/ansible-rt/storage` after several runs | Small (megabytes, not the image size) |
| 8 | SELinux | `sudo ausearch -m avc -ts recent` | No denials for the store or user storage |
| 9 | Concurrency | Two users, each in their own repository, repeatedly run `ansible-rt rt-selftest` and `--syntax-check` at the same time; meanwhile the administrator pulls a second tag | No errors; each container sees only its own user's repository |
| 10 | Tag switch | Change `tag` in `ansible-rt.cfg` | Next command uses the new tag; the old tag still runs with `ANSIBLE_RT_TAG` |
| 11 | No side effects | As a user, plain `podman images` and `podman ps -a`; as root, `podman images` | Each user's own Podman and root's default storage are unchanged |
| 12 | Missing subuid | A test user without `/etc/subuid` entries runs `ansible-rt rt-selftest` | Clear namespace error; other users unaffected |

If rows 2, 5 or 6 fail and configuration changes do not fix them, follow the fallback in `docs/open-items.md` §3.

### Troubleshooting (shared installation)

| Symptom | Likely cause | Fix |
|---|---|---|
| `image not known` | The wrapper is not using `storage-user.conf` (IA-1 missing), the store path in it is wrong, or the active tag is not in the store | `ansible-rt --show-config`; `sudo $ADM podman images` |
| Permission denied inside the container on image files | Store populated without `force_mask`, or the user side has no `mount_program` | Check both `.conf` files; rebuild the store (design §9.3) |
| `/etc/shadow` shows mode `755` in the container | `fuse-overlayfs` not used on the user side | Check `mount_program` in `storage-user.conf`, and that `fuse-overlayfs` is installed |
| Works for root, not for users | Image pulled without `$ADM` (it went to root's default storage) | Pull again with `$ADM` |
| Namespace or `newuidmap` errors for one user | No `/etc/subuid`/`/etc/subgid` entry, or not a real login session | W6 |
| `ansible-rt: command not found` | Profile script not loaded | New login shell; check `/etc/profile.d/ansible-rt.sh` |
| Runs fail right after an old tag was removed | A user was still on that tag (`ANSIBLE_RT_TAG`) | Re-pull the tag if still needed; follow the retention rule |

---
## Script reference

Every low-side script is normally run by the pipeline under the runner account. To debug a stage by hand, use a proper login session of that account (`sudo machinectl shell ansible-rt-ci@`, not `su`), so that the pipeline's own Podman storage and caches are used. The jump host scripts are run by users or the administrator.

| Script | Runs where | Run by | Pipeline stage |
|---|---|---|---|
| `tools/discover-usage.sh` | Jump host, in a user's repository (system Ansible) | User, once per repository | — |
| `tools/resolve-deps.sh` | Build host | Pipeline | MR regenerate; monthly refresh (refresh mode) |
| `tools/generate-context.sh` | Build host | Pipeline | MR regenerate; MR verify (drift check) |
| `tools/build-image.sh` | Build host | Pipeline | MR build; release build |
| `tools/scan-image.sh` | Build host | Pipeline | MR scan; release scan; weekly re-scan |
| `transfer/package-low.sh` | Build host | Pipeline | Release package |
| `scripts/rt-selftest` | Inside the image | `build-image.sh`, `package-low.sh`, administrator, users | Build, package |
| `bin/ansible-rt` | Jump host (`/opt/ansible-rt/bin`) | Users, administrator | — |
| `scripts/list-my-inventory` | Inside the image | Users | — |
| `tools/bastion-check.sh` | Low-side OL8 test VM and jump host | Administrator (and any user, to check their own rootless setup) | — |
| `transfer/publish-high.sh` | High side, transfer team's host | Transfer team (reference implementation) | — |

---

### `tools/discover-usage.sh`

**What it does.** It reports what an existing repository actually uses with the system Ansible, to decide what belongs in `pkgs/requirements.yaml` and `pkgs/requirements.in`. It changes nothing.

| Output in `./discovery/` | Content |
|---|---|
| `ansible-version.txt`, `pip-freeze.txt` | Current Ansible and the packages of its Python |
| `collections-installed.txt` | `ansible-galaxy collection list` |
| `fqcn-usage.txt`, `collections-used.txt` | Every `namespace.collection.name` referenced in `*.yaml` and `*.j2` files (not yet `*.yml`, IA-13), filtered to installed collections, and rolled up per collection |
| `existing-requirements-files.txt` | `requirements.yaml` and `requirements.txt` files already in the repository (not yet `requirements.yml`, IA-13) |

**How it is run.** On the jump host, by a user, from the root of their repository, using the script from an extracted `source.tar.gz` (for example `/tmp/ansible-rt-src/tools/discover-usage.sh`), then `cat discovery/collections-used.txt`. Anything missing from the image becomes a W1 merge request.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| `ansible` not on `PATH` | Empty `ansible-version.txt`, no `pip-freeze.txt` | Run in the shell profile normally used for Ansible |
| Collections in a custom path | Missing from `fqcn-usage.txt` | Export the same `ANSIBLE_COLLECTIONS_PATH` / `ansible.cfg` as real runs |
| Legacy short module names, Jinja-built names | Not counted | Expected; W7's `--syntax-check` and `ansible-lint` catch them |
| Roles or collections outside the repository | Not scanned | Run it in each repository |
| Playbooks named `*.yml` | Collections used only there are missing from the report | Known defect: the script includes `*.yaml` twice and never `*.yml` (IA-13). Until fixed, run the manual `grep` below |
| `ansible-galaxy collection list` fails | `fqcn-usage.txt` is empty, with no warning | Check `collections-installed.txt`; an empty installed list filters out everything (IA-13) |

**By hand.**

```bash
ansible --version; ansible-galaxy collection list
"$(ansible --version | sed -n 's/^ *python version = .*(\(\/[^)]*\))$/\1/p')" -m pip list --format=freeze
grep -rhoE --include='*.yaml' --include='*.yml' --include='*.j2' '\b[a-z0-9_]+\.[a-z0-9_]+\.[a-z0-9_]+\b' . \
  | grep -vE '^(ansible\.builtin|ansible\.legacy)\.' | sort | uniq -c | sort -rn
```

---

### `tools/resolve-deps.sh`

**What it does.** It turns the inputs into pinned, reviewable lock files, working in a temporary directory that is deleted on exit.

| Step | Action | Output |
|---|---|---|
| 1 | Temporary Python 3.12 venv with ansible-core (`CORE`), ansible-builder (currently unpinned, IA-15) and uv | — |
| 2 | `ansible-galaxy collection install -r pkgs/requirements.yaml` (resolves collection dependencies) | — |
| 3 | Lists installed collections with exact versions; fails if empty | `pkgs/requirements.lock.yaml` |
| 4 | `ansible-builder introspect` merges collection-declared deps with `pkgs/requirements.in` and `pkgs/bindep.in` | `pkgs/requirements.combined.txt`, `pkgs/bindep.txt` |
| 5 | `uv pip compile` for CPython 3.12 / x86_64 / `manylinux_2_28`, keeping existing pins (minimal change); refresh mode upgrades within ranges (IA-4) | `pkgs/requirements.txt` |

**How it is run.** By the MR pipeline's regenerate stage when a maintainer commit changed `pkgs/*.yaml`, `pkgs/*.in` or the core version, and by the monthly refresh in refresh mode. Settings: `PY=python3.12`, `CORE='ansible-core>=2.21,<2.22'`, and the refresh switch from IA-4.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| No internet or proxy not set for the runner account | pip or Galaxy timeouts | Runner account `HTTPS_PROXY`, `pip.conf`, Galaxy server in `ansible.cfg` |
| Galaxy outage or rate limit | Collection install fails | Re-run the pipeline; the script is idempotent |
| Collection dependency conflict | `ansible-galaxy` resolution error | Adjust pins in `pkgs/requirements.yaml` |
| Empty collection list | `ERROR: … has no collections` | Check step 2 output; run the manual steps |
| Python conflict | `uv` reports no solution | Pin a compatible version in `pkgs/requirements.in` |
| Undeclared collection dependency | Import fails later in `rt-selftest` | Add it to `pkgs/requirements.in` (see `ansible-doc` requirements) |
| No wheel for the platform | Resolves, but the build compiles from source | Add `-devel`/`gcc` `[compile platform:rpm]` entries to `pkgs/bindep.in` |
| Unrelated packages moved in an ordinary MR | Large `requirements.txt` diff | The script keeps existing pins because `uv` prefers the versions already in `pkgs/requirements.txt`; check nobody deleted the file before the run |
| `requirements.txt` changes on every run with no input change | Only the `uv` header or `# via` lines differ (temporary path of `core.in`) | Determinism fix (IA-14). Until then the refresh job would open an MR every month even with nothing to update |

**By hand** (runner account, repository root):

```bash
python3.12 -m venv /tmp/rd && . /tmp/rd/bin/activate
pip install --upgrade pip 'ansible-core>=2.21,<2.22' ansible-builder uv
ansible-galaxy collection install -r pkgs/requirements.yaml -p /tmp/rd/col
ansible-galaxy collection list -p /tmp/rd/col            # transcribe exact versions into pkgs/requirements.lock.yaml
ansible-builder introspect /tmp/rd/col --user-pip pkgs/requirements.in --user-bindep pkgs/bindep.in \
  --write-pip pkgs/requirements.combined.txt --write-bindep pkgs/bindep.txt
echo 'ansible-core>=2.21,<2.22' > /tmp/rd/core.in
uv pip compile --python-version 3.12 --python-platform x86_64-manylinux_2_28 \
  /tmp/rd/core.in pkgs/requirements.combined.txt -o pkgs/requirements.txt   # add --upgrade for a refresh
deactivate && rm -rf /tmp/rd
```

---

### `tools/generate-context.sh`

**What it does.** It renders the build context with `ansible-builder create`: it checks the inputs exist, creates an ansible-builder venv **if none exists** (installing `BUILDER_SPEC` at that moment only), deletes and regenerates `context/`, and records the builder version actually used in `context/BUILDER_VERSION`.

**How it is run.** By the MR pipeline's regenerate stage (when inputs, lock files, `execution-environment.yaml` or `scripts/` changed), and by the verify stage, which regenerates from the committed lock files and fails on any diff. Settings: `BUILDER_SPEC='ansible-builder>=3.1,<4'`, `BUILDER_VENV`, `PY`.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Lock files missing | `ERROR: missing …` | The regenerate stage must run `resolve-deps.sh` first |
| `execution-environment.yaml` schema error | Validation error | Fix the YAML (schema v3) |
| `additional_build_files` source missing | Error naming `scripts` or the lock file | Check `scripts/` and the lock file exist |
| Verify stage reports drift | Diff in `context/` | A person edited `context/`, or the builder version changed; change an input instead |
| Builder venv broken after an OS Python update | Venv errors | Remove the runner's builder venv (W8 step 2) |
| `BUILDER_SPEC` changed but `BUILDER_VERSION` did not | The new spec was ignored | An existing venv is never upgraded (IA-15). Remove the runner's venv so it is recreated |

**By hand.**

```bash
python3.12 -m venv ~/.venvs/ansible-builder && ~/.venvs/ansible-builder/bin/pip install 'ansible-builder>=3.1,<4'
rm -rf context
~/.venvs/ansible-builder/bin/ansible-builder create -f execution-environment.yaml --context context -v 2
~/.venvs/ansible-builder/bin/ansible-builder --version > context/BUILDER_VERSION
git status --short -- context/                            # verify stage: must be empty
```

---

### `tools/build-image.sh`

**What it does.** It builds from the committed `context/` with `podman build`. It refuses a dirty tree and an existing tag, adds the `version`, `revision` and `created` labels, runs `rt-selftest`, and prints the image ID. A non-zero exit means the image is not used.

**How it is run.** The MR build runs `tools/build-image.sh mr-<id>-<sha>`, and the release build runs `tools/build-image.sh <tag>`. `ALLOW_DIRTY=1` and `FORCE=1` are never set in pipelines.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| No context | `ERROR: no context/Containerfile` | The regenerate stage did not run |
| Dirty tree | `ERROR: uncommitted changes` | A pipeline step wrote into the checkout; write reports outside the repository |
| Tag exists | `ERROR: … already exists` | Release: a tag number is never reused, so create the next one. MR: housekeeping did not remove an old `mr-` image |
| Base image pull fails | Registry or DNS error | Runner account proxy and access to `container-registry.oracle.com` |
| `microdnf` package not found | `No package matches` | Fix the name in `pkgs/bindep.in` (OL9 naming) |
| Python source build fails | Compiler or headers missing | `[compile platform:rpm]` entries in `pkgs/bindep.in` |
| Disk full | `no space left on device` | Housekeeping; runner storage and `/var/tmp` |
| Base image never refreshes | Scans keep reporting fixed base-image CVEs | `podman build` reuses a cached base image. Pin the base by digest in `execution-environment.yaml` (the monthly refresh updates it), so a new digest forces a new pull |
| `rt-selftest` fails | `== FAIL` | See [`rt-selftest`](#scriptsrt-selftest-inside-the-image) |

**By hand.**

```bash
git status --short                                        # must be empty
podman build --label org.opencontainers.image.version=2.21-3 \
  --label org.opencontainers.image.revision="$(git rev-parse --short HEAD)" \
  --label org.opencontainers.image.created="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -f context/Containerfile -t localhost/ansible-rt:2.21-3 context
podman run --rm localhost/ansible-rt:2.21-3 rt-selftest
podman image inspect --format '{{.Id}}' localhost/ansible-rt:2.21-3
```

---

### `tools/scan-image.sh`

**What it does.** It is an independent Trivy vulnerability check of a built image, and it never modifies the image. It exports the image, scans it, and decides pass or fail from the JSON report. The default policy fails on HIGH and CRITICAL findings **that have a fix**; findings listed in `.trivyignore` are excluded. Reports and a summary go outside the repository (`~/.local/state/ansible-rt/scans/` of the runner account).

| Exit | Meaning |
|---|---|
| 0 | Pass |
| 1 | Findings: do not release; fix through W1, or accept a risk in `.trivyignore` with security approval |
| 2 | The scan could not run (never a pass) |

**How it is run.** By the MR scan and release scan stages, and by the weekly re-scan of the current and previous released tags. Settings: `IMAGE_NAME`, `SEVERITY=HIGH,CRITICAL`, `IGNORE_UNFIXED=1`, `SKIP_DB_UPDATE=1` (cached database), `REPORT_DIR`.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Trivy missing | Exit 2, `trivy not found` | Install on the build host |
| Image not built | Exit 2 | Same `IMAGE_NAME` as `build-image.sh` |
| Database download fails | Exit 2 | Runner proxy; `SKIP_DB_UPDATE=1` uses the cache |
| Findings | Exit 1 | Read the table report; W1 or `.trivyignore` |
| Counts differ from the bundle's `trivy.json` | — | Expected: the bundle scan is informational, with Trivy's defaults |
| A previously passing image fails | New CVE published | Normal; this is what the weekly re-scan is for |

**By hand.**

```bash
podman save --format oci-archive -o /tmp/rt.oci.tar localhost/ansible-rt:2.21-3
trivy image --input /tmp/rt.oci.tar --scanners vuln --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1
rm /tmp/rt.oci.tar
```

---

### `scripts/rt-selftest` (inside the image)

**What it does.** It proves the image is complete. It prints `ok`/`FAIL` per check and ends with `== PASS` or `== FAIL`.

| Check | Pass criterion |
|---|---|
| Collections | Every collection in `/etc/ansible-rt/requirements.lock.yaml` is installed at exactly the locked version, in one place only |
| Python imports | `hvac`, `infoblox_client`, `netaddr`, `jmespath` (plus any given as arguments) |
| Consistency | `pip check` clean |
| SSH client | `ssh -V` |
| Execution | `ansible localhost -m ansible.builtin.ping` |
| Linting | `ansible-lint --version` |

**How it is run.** Automatically by `build-image.sh` and `package-low.sh`. By the administrator when adopting a tag (W4), and by users to check their setup: `ansible-rt rt-selftest`. Extra imports can be given as arguments, for example `ansible-rt rt-selftest pyVmomi`.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Lock file not baked in | Traceback opening `/etc/ansible-rt/requirements.lock.yaml` | Check `additional_build_files` / `append_final` in `execution-environment.yaml` |
| Version mismatch | `FAIL collection x want A got B` | Stale context; an input change must regenerate it |
| Installed twice | `FAIL collection x installed 2 times` | A pip package bundles collections (typically the full `ansible` package); remove it from `pkgs/requirements.in` |
| Import fails | `FAIL import x` | Add the package to `pkgs/requirements.in`; note import names differ (`infoblox-client` → `infoblox_client`) |
| `pip check` fails | Conflict lines | Resolve in `pkgs/requirements.in` |
| Passes in the pipeline, fails for a user | Namespace, storage or permission errors | A jump host setup issue: [Shared installation troubleshooting](#troubleshooting-shared-installation) |

**By hand.**

```bash
ansible-rt bash        # or on the build host: podman run --rm -it localhost/ansible-rt:<tag> bash
ansible --version; ansible-galaxy collection list
python3.12 -c 'import hvac, infoblox_client, netaddr, jmespath'; python3.12 -m pip check
ssh -V; ansible localhost -m ansible.builtin.ping; ansible-lint --version
```

---

### `transfer/package-low.sh`

**What it does.** It turns a released image into a self-contained bundle, and refuses to overwrite an existing one. It runs `rt-selftest`, then writes:
- the OCI archive
- `IMAGE_ID` and `image-inspect.json`
- `CONTENTS.txt`
- `source.tar.gz` and `SOURCE_REVISION` (including the wrapper and storage configurations)
- an SBOM and an informational Trivy report
- `SHA256SUMS`

Signing is done afterwards by the release manager (W3), so `GPG_KEY` is not set in the pipeline.

**How it is run.** By the release pipeline's package stage: `transfer/package-low.sh localhost/ansible-rt:<tag> /srv/ansible-rt/bundles`.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Bundle exists | `refusing to overwrite a bundle` | The tag was released before; create the next tag |
| Self-test fails | Stops after `== FAIL` | Never package a failing image |
| Staging full | Write errors | About 1 GB per bundle; housekeeping of handed-over bundles |
| No `source.tar.gz` | Not run inside the Git checkout | The pipeline runs it from the checkout root |
| Informational Trivy fails | Packaging stops | Runner proxy or Trivy database |
| Any step fails after the bundle directory was created | A partial bundle remains; a re-run of the same tag is refused (`already exists`) | Remove the partial bundle by hand before re-running. A transient failure must not burn a tag: IA-16 makes the bundle appear only when complete |

**By hand.**

```bash
IMG=localhost/ansible-rt:2.21-3; B=/srv/ansible-rt/bundles/ansible-rt-2.21-3; mkdir -p "$B"
podman run --rm "$IMG" rt-selftest
podman save --format oci-archive -o "$B/ansible-rt-2.21-3.oci.tar" "$IMG"
podman image inspect "$IMG" > "$B/image-inspect.json"
podman image inspect --format '{{.Id}}' "$IMG" > "$B/IMAGE_ID"
podman run --rm "$IMG" sh -c 'ansible --version; ansible-galaxy collection list; python3.12 -m pip list' > "$B/CONTENTS.txt"
git archive --format=tar.gz -o "$B/source.tar.gz" HEAD && git rev-parse HEAD > "$B/SOURCE_REVISION"
syft "$IMG" -o spdx-json > "$B/sbom.spdx.json"
( cd "$B" && find . -type f ! -name 'SHA256SUMS*' -printf '%P\n' | sort | xargs sha256sum > SHA256SUMS )
```

---

### `bin/ansible-rt`

**What it does.** It is the one shared wrapper in `/opt/ansible-rt/bin`. For each command it starts a short-lived container **as the invoking user**:

| Provides | How |
|---|---|
| Image | `<registry>/<image_name>:<tag>` from `ANSIBLE_RT_*` variables (pilots), else `/opt/ansible-rt/bin/ansible-rt.cfg` (IA-2) |
| Storage | `CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf`: shared read-only store, per-user run state (IA-1) |
| Code | Git root of the current directory at `/work`, same relative folder |
| Identity | `--userns=keep-id`; ssh-agent socket; `~/.ssh` read-only, `known_hosts` writable; vault password file and `~/.vault-token` read-only; `ANSIBLE_*`, `VAULT_*` passed through |
| Trust and network | Host trust store read-only; `--network=host` |
| Safety | `--rm`, `--init`, `--pull=never`, `--security-opt label=disable` |

| Setting | Source | Use |
|---|---|---|
| `registry`, `image_name`, `tag` | `/opt/ansible-rt/bin/ansible-rt.cfg` (root) | The active image for everyone |
| `ANSIBLE_RT_TAG` / `ANSIBLE_RT_IMAGE` | User's shell | Pilot or test a tag for that user only |
| `ANSIBLE_RT_EXTRA` | User's shell | Extra mounts, e.g. `"-v /srv/shared:/srv/shared:ro"` |
| `--show-config` | Command | Prints the config file, storage configuration and image in use |

**How it is run.** Users run `ansible-rt <command> [args]` from inside their repository (W5). The administrator runs it for acceptance and adoption checks (W4, Shared installation).

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Tag not in the shared store | `image not known` | `ansible-rt --show-config`; administrator pulls it (W4) |
| Wrong image runs | `--show-config` shows an unexpected image | An `ANSIBLE_RT_*` variable is set in the user's shell |
| Shared store not used | `image not known` while `sudo $ADM podman images` lists it | `CONTAINERS_STORAGE_CONF` not set by the wrapper (IA-1) |
| `catatonit` missing | Init binary error | Install `podman-catatonit` (OL8) / `catatonit` (OL9) |
| Namespace errors | `newuidmap` / `cannot set up namespace` | W6 |
| SSH auth fails | `Permission denied (publickey)` | Start an agent and `ssh-add`, or use a key file; check `ansible-rt bash -c 'ssh-add -l'` |
| ssh cannot find `~/.ssh` | Home in the container differs | `ansible-rt bash -c 'getent passwd $(id -u)'`; set `ansible_ssh_private_key_file` and `UserKnownHostsFile` explicitly |
| File not found | Path outside the repository | Move it into the repository or `ANSIBLE_RT_EXTRA` |
| Internal CA not trusted | TLS errors to Vault, Infoblox or vCenter | Add the CA to the host trust store (`update-ca-trust`) |
| Change landed in the container | Task used `localhost` to change the jump host | W7: `delegate_to: jumphost` |
| Shared `ansible-rt.cfg` missing or unreadable | Silently runs the built-in default tag (`2.21-1`), or `image not known` | `--show-config` shows `config file: (none; built-in defaults)`; fix the file permissions (`0644`). IA-17 makes this an error |
| `ANSIBLE_RT_EXTRA` with spaces in a path | Mount fails or is split | Arguments are split on spaces with no quoting support; use paths without spaces |
| `ANSIBLE_VAULT_PASSWORD_FILE` points to a missing file | Podman error about the bind mount source | Fix the path; it is resolved relative to the current directory |

**By hand** (the equivalent of `ansible-rt ansible all -i inventories/prod --list-hosts`):

```bash
CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf \
podman run --rm --init --userns=keep-id --network=host --security-opt label=disable --pull=never -it \
  -v "$(git rev-parse --show-toplevel)":/work -w /work \
  -v "$SSH_AUTH_SOCK":/run/ssh-agent.sock -e SSH_AUTH_SOCK=/run/ssh-agent.sock \
  -v "$HOME/.ssh":"$HOME/.ssh":ro -v "$HOME/.ssh/known_hosts":"$HOME/.ssh/known_hosts":rw \
  -v /etc/pki/ca-trust/extracted:/etc/pki/ca-trust/extracted:ro \
  nexus.example.internal:8443/ansible/ansible-rt:2.21-3 ansible all -i inventories/prod --list-hosts
```

---

### `scripts/list-my-inventory` (inside the image)

**What it does.** It prints a sorted table of every host with its group, address (`ansible_host`) and connection type, built from `ansible-inventory --list`. It is also the template for adding tools to the image: add an executable to `scripts/` through W1.

**How it is run.** `ansible-rt list-my-inventory -i inventories/prod` (any `ansible-inventory` option is passed through, for example `--vault-password-file`).

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Vaulted variables | `no vault secrets found` | Pass a vault password file or set `ANSIBLE_VAULT_PASSWORD_FILE` |
| Inventory parse error | Empty table | `ansible-rt ansible-inventory -i <inv> --graph` |
| Large inventory | Slow | Expected: it renders all host variables |

**By hand.** `ansible-rt ansible-inventory -i inventories/prod --graph`

---

### `tools/bastion-check.sh`

**What it does.** It is a **read-only** host report, used to compare the low-side test VM with the jump host before adoption and after any OS or Podman change. It uses no sudo, installs nothing, changes no service and makes no network calls; the only thing it creates is a temporary directory for Ansible's local temp, removed on exit. It does not stop on errors (`set -uo pipefail` without `-e`), so every section is always printed.

| Section | Content |
|---|---|
| OS | Release, kernel, SELinux mode |
| Packages | `rpm -q` for podman, crun, conmon, netavark, aardvark-dns, slirp4netns, passt, containers-common, openssl-libs, openssh-server, glibc, python3 |
| Running versions | `podman`, `ssh`, `python3` |
| sshd vs OpenSSL | Install dates of `openssl-libs` and `openssh-server`, and whether `sshd` is active (a mismatch breaks new SSH logins) |
| Rootless prerequisites | Current user, `/etc/subuid` and `/etc/subgid` entry counts, storage driver from `/etc/containers/storage.conf` |
| Free space | `/var/lib/containers` and `$HOME` |
| Recent package changes | Last five installed packages |
| Ansible inventory | System `ansible --version`, collections in every search path (also as `requirements.yml` entries), roles, `requirements.txt`/`bindep.txt` declared by installed collections, Python interpreters, `pip freeze` of the system Python and of `~/venvs/*` and the active venv, ansible-builder/runner/navigator/lint versions |
| Not covered | Other users' homes, `/root`, venvs outside `~/venvs`, Python inside container images |

Its package list and header are still written for an OL9 target. It does not yet report the items the shared installation depends on: `fuse-overlayfs`, `podman-catatonit`/`catatonit`, `runc` on OL8, free space in `/opt/ansible-rt`, and the ansible-rt storage configuration (IA-18).

**How it is run.** On the low-side OL8 test VM and on the jump host, once as the administrator and once as an ordinary user (the rootless section is per user). Take it from an extracted `source.tar.gz`. Save both outputs and compare them:

```bash
tools/bastion-check.sh > bastion-check-$(hostname -s)-$(id -un).txt 2>&1
diff bastion-check-labvm-alice.txt bastion-check-jumphost-alice.txt
```

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| OL8 vs OL9 package differences | `package netavark is not installed`, `passt`, `crun` absent on OL8 | Expected on OL8 (runc and CNI are the defaults there); compare like with like |
| Missing shared-store prerequisites go unnoticed | Report looks clean, but `ansible-rt` fails on the jump host | Check `rpm -q fuse-overlayfs podman-catatonit` by hand until IA-18 |
| Storage driver line misleading | Shows `default` or the global driver | It reads only `/etc/containers/storage.conf`; ansible-rt uses its own configuration (design §9.2). Use the acceptance test rows 1 and 3 |
| `df` error for `/var/lib/containers` | Path missing for a user who never ran rootful Podman | Harmless |
| Output contains internal package names and paths | `pip freeze`, venv paths, collection paths | Treat the file as internal; do not attach it to external tickets |
| Run as root | Rootless section describes root, not users | Run again as an ordinary user |

**By hand.**

```bash
head -n2 /etc/oracle-release; uname -r; getenforce
rpm -q podman runc crun conmon containers-common fuse-overlayfs podman-catatonit catatonit
podman --version; grep "^$(id -un):" /etc/subuid /etc/subgid
podman info --format '{{.Store.GraphDriverName}} {{.Host.OCIRuntime.Name}} cgroups-{{.Host.CgroupsVersion}}'
df -h /opt/ansible-rt "$HOME"
```

---

### `transfer/publish-high.sh`

**What it does.** It is the **reference implementation** for the transfer team's verify-and-push step. The transfer team owns and runs its own process; this script documents what we expect from it (design §8.3).

| Step | Action |
|---|---|
| 1 | If `SHA256SUMS.asc` exists, `gpg --verify` it against `SHA256SUMS` |
| 2 | `sha256sum -c --quiet SHA256SUMS`: every file in the bundle is intact |
| 3 | `skopeo copy oci-archive:<bundle>/*.oci.tar docker://<dest>`: pushes the archive unmodified to Nexus |
| 4 | Reads the manifest back from Nexus and compares its `config.digest` with `IMAGE_ID`; prints `OK` or `MISMATCH` (exit 1) |

**How it is run.** On a high-side host with `skopeo`, `jq` and `gpg`, the release public key imported, `podman login <nexus>` done (skopeo shares the auth file) and the Nexus CA in `/etc/containers/certs.d/<host:port>/ca.crt`:

```bash
transfer/publish-high.sh /media/transfer/ansible-rt-2.21-3 \
  nexus.example.internal:8443/ansible/ansible-rt:2.21-3
```

The usage example in the script header still shows `2.20-1`; use the current tag.

**Key failure points.**

| Failure | Symptom | Fix |
|---|---|---|
| Signature file missing | Verification is **skipped** without warning | Bundles are always signed (design §8.2); IA-19 makes a missing signature an error |
| Signed by an unexpected key | Accepted if that key is in the keyring | `gpg --verify` accepts any key in the keyring; IA-19 pins the release key fingerprint |
| Public key not imported | `gpg: Can't check signature: No public key` | Import the release public key |
| Checksum mismatch | `sha256sum: WARNING: … did NOT match` | Media corruption or tampering; do not push, request a new copy |
| Authentication | `unauthorized` / `401` | `podman login`; Docker Bearer Token Realm enabled in Nexus |
| TLS | `x509: certificate signed by unknown authority` | Nexus CA in `/etc/containers/certs.d/<host:port>/ca.crt` |
| Tag already in Nexus | Push refused (redeploy disabled) | Correct: tags are immutable. A real re-release needs a new tag |
| `MISMATCH` | Exit 1 after the push | Wrong archive or an overwritten tag; investigate before anyone pulls it |

**By hand.**

```bash
cd /media/transfer/ansible-rt-2.21-3
gpg --verify SHA256SUMS.asc SHA256SUMS && sha256sum -c --quiet SHA256SUMS
skopeo copy oci-archive:ansible-rt-2.21-3.oci.tar docker://nexus.example.internal:8443/ansible/ansible-rt:2.21-3
skopeo inspect --raw docker://nexus.example.internal:8443/ansible/ansible-rt:2.21-3 | jq -r .config.digest
cat IMAGE_ID                                             # must equal the digest above, without "sha256:"
```

---

## Troubleshooting quick checks

```bash
# Which image and storage configuration am I using, and is it healthy?
ansible-rt --show-config; ansible-rt rt-selftest

# Identity, home directory and agent keys inside the container
ansible-rt bash -c 'id; getent passwd $(id -u); ssh-add -l'

# What ssh will use for a host
ansible-rt ssh -G ol9-web01 | grep -Ei '^(user|identityfile|userknownhostsfile) '

# Connectivity
ansible-rt ansible linux   -i inventories/prod -m ansible.builtin.ping
ansible-rt ansible windows -i inventories/prod -m ansible.windows.win_ping

# Shared store (administrator)
sudo env CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-admin.conf podman images
```
