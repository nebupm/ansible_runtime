# ansible-rt: Operator Guide

`ansible-rt` is a containerised Ansible control runtime: Python 3.12, ansible-core 2.21, collections, libraries and helper tools in one Podman image. It is built on the low side, carried across the air gap, and run on the high-side jump host without touching the system Ansible.

This guide explains every script (**what it does, how to run it, its key failure points, and how to do the same thing by hand**) and walks through the three release scenarios and the shared installation for all users. For the reasoning behind the design, see [`docs/design.md`](docs/design.md). Future work, risks and open decisions are in [`docs/open-items.md`](docs/open-items.md).

---

## Contents

- [Repository layout](#repository-layout)
- [Where each script runs](#where-each-script-runs)
- [Prerequisites](#prerequisites)
- [Release scenarios](#release-scenarios)
  - [Scenario 1: first release](#scenario-1-first-release)
  - [Scenario 2: update and re-release](#scenario-2-update-and-re-release)
  - [Scenario 3: full re-create (clean slate)](#scenario-3-full-re-create-clean-slate)
- [Shared installation for all users](#shared-installation-for-all-users)
- Script reference:
  - [tools/discover-usage.sh](#toolsdiscover-usagesh)
  - [tools/resolve-deps.sh](#toolsresolve-depssh)
  - [tools/generate-context.sh](#toolsgenerate-contextsh)
  - [tools/build-image.sh](#toolsbuild-imagesh)
  - [tools/scan-image.sh](#toolsscan-imagesh)
  - [scripts/rt-selftest](#scriptsrt-selftest-inside-the-image)
  - [transfer/package-low.sh](#transferpackage-lowsh)
  - [bin/ansible-rt](#binansible-rt)
  - [scripts/list-my-inventory](#scriptslist-my-inventory-inside-the-image)
- [Common changes](#common-changes)
- [Troubleshooting quick checks](#troubleshooting-quick-checks)

---

## Repository layout

```
ansible-rt/
├── execution-environment.yaml   HAND   image definition (ansible-builder v3 schema)
├── pkgs/                               dependency inputs and lock files
│   ├── requirements.yaml        HAND   collections we use directly
│   ├── requirements.in          HAND   Python packages we need directly
│   ├── bindep.in                HAND   OS packages we need directly
│   ├── requirements.lock.yaml   GEN    all collections, exact versions
│   ├── requirements.combined.txt GEN   all Python requirements + which collection asked (review only)
│   ├── requirements.txt         GEN    fully pinned Python set
│   └── bindep.txt               GEN    merged OS packages
├── context/                     GEN    build context from `ansible-builder create` (never hand-edit)
├── scripts/                     HAND   tools baked into the image
│   ├── rt-selftest
│   └── list-my-inventory
├── tools/                       HAND   low-side workflow (+ discovery on the current jump host)
│   ├── discover-usage.sh
│   ├── resolve-deps.sh
│   ├── generate-context.sh
│   ├── build-image.sh
│   ├── scan-image.sh            Trivy vulnerability check of the built image (run after build-image.sh)
│   └── bastion-check.sh         read-only host check (compare lab vs bastion)
├── transfer/
│   ├── package-low.sh           HAND   build the air-gap transfer bundle
│   └── publish-high.sh          HAND   verify a bundle and push it to Nexus
├── bin/
│   ├── ansible-rt               HAND   jump host wrapper
│   └── ansible-rt.cfg           HAND   wrapper settings: registry, image name, tag
├── docs/
│   ├── design.md                design and decisions
│   └── open-items.md            future work, risks and open decisions
└── README.md                    this guide
```

`HAND` files are edited by people. `GEN` files are produced by scripts and committed. Never edit `GEN` files by hand: change an input and regenerate.

---

## Where each script runs

| Script | Runs on | Needs internet | Phase (design §7.4) |
|---|---|---|---|
| `tools/discover-usage.sh` | Current high-side jump host | No | 0 (one-off) |
| `tools/resolve-deps.sh` | Low-side OL9 build host | **Yes** (Galaxy, PyPI) | 2 |
| `tools/generate-context.sh` | Low-side OL9 build host | Yes, first run only (installs ansible-builder) | 3 |
| `tools/build-image.sh` | Low-side OL9 build host | **Yes** (base image, OL repos, PyPI, Galaxy) | 5 |
| `tools/scan-image.sh` | Low-side OL9 build host | Yes, to update the Trivy database (`SKIP_DB_UPDATE=1` uses the cached one) | 5a |
| `transfer/package-low.sh` | Low-side OL9 build host | Only for the optional Trivy DB | 7 |
| `bin/ansible-rt` | High-side jump host (also usable on the low side for testing) | No | 6, 9 and daily use |
| `rt-selftest` | Inside the image | No | 5, 7, 9 |
| `list-my-inventory` | Inside the image | No | Daily use |

---

## Prerequisites

**Low-side build host (OL9):**

```bash
sudo dnf install -y podman python3.12 git jq
# required for the vulnerability check (tools/scan-image.sh):
#   trivy (vuln scan)  https://github.com/aquasecurity/trivy
# optional, recommended for the bundle:
#   syft  (SBOM)       https://github.com/anchore/syft
#   gpg   (signing)    sudo dnf install -y gnupg2
```

Podman must be able to pull from `container-registry.oracle.com`, and Python must be able to reach PyPI and Ansible Galaxy (configure `HTTPS_PROXY`, `pip.conf` or `ansible.cfg` Galaxy settings if a proxy is used).

**High-side jump host (OL8 now, OL9 later):**

```bash
sudo dnf install -y podman git podman-catatonit    # on OL9 the package is 'catatonit'
grep "^$USER:" /etc/subuid /etc/subgid             # rootless ID ranges must exist
podman info --format '{{.Store.GraphDriverName}}'  # if 'vfs': sudo dnf install -y fuse-overlayfs
touch ~/.ssh/known_hosts                           # must exist so the wrapper can mount it writable
```

Also needed:
- The Nexus CA certificate at `/etc/containers/certs.d/<nexus-host:port>/ca.crt`.
- A one-time `podman login <nexus-host:port>`.

---

## Release scenarios

Three situations cover everything the team does with this repository. Pick the one that matches, then follow it top to bottom. Each scenario uses the scripts described in the [Script reference](#script-reference); the reasoning is in [`docs/design.md`](docs/design.md) §7.

| Scenario | Use it when | Tag |
|---|---|---|
| [1. First release](#scenario-1-first-release) | Nothing has been built or shipped yet | `2.21-1` |
| [2. Update and re-release](#scenario-2-update-and-re-release) | A shipped image must change: collection, library, OS package, helper tool, base image refresh, or an ansible-core minor upgrade | Previous build number + 1 (or `<new minor>-1`) |
| [3. Full re-create](#scenario-3-full-re-create-clean-slate) | Build state is untrusted, the build host changes, or everything must be proven from nothing | A new tag, never a shipped one |

Rules that apply to all three:
- Edit only `HAND` files. Generated files are never edited; change an input and regenerate.
- One change, one commit, one tag. Commit generated files in the same commit as the input change.
- A shipped tag is never reused, and `latest` is never used.
- Nothing is packaged unless `rt-selftest` has passed.

### Scenario 1: first release

```mermaid
flowchart TD
    A["Declare inputs: pkgs/requirements.yaml, requirements.in, bindep.in, execution-environment.yaml"] --> B["tools/resolve-deps.sh"]
    B --> C["tools/generate-context.sh"]
    C --> D{"Diff review OK?"}
    D -- no --> A
    D -- yes --> E["git commit"]
    E --> F["tools/build-image.sh 2.21-1"]
    F --> G{"rt-selftest passed?"}
    G -- no --> A
    G -- yes --> SC["tools/scan-image.sh 2.21-1"]
    SC --> SG{"No HIGH or CRITICAL findings?"}
    SG -- no --> A
    SG -- yes --> H["transfer/package-low.sh"]
    H --> I[["Physical media to the transfer team"]]
    I --> J["Transfer team verifies and pushes to Nexus"]
    J --> K["Jump host: pull, check IMAGE_ID, rt-selftest"]
    K --> L["Install the wrapper and ansible-rt.cfg"]
```

Low side, from the repository root:

```bash
git init                                                # once only, if the directory is not yet a Git repository
tools/resolve-deps.sh                                   # 1. resolve and lock dependencies
tools/generate-context.sh                               # 2. render ./context
git add -A                                              # 3. stage everything so the review can see it
git diff --cached -- pkgs/ context/                     #    review the baseline (see the table below)
git commit -m "ansible-rt 2.21-1: initial release"      # 4. commit only after the review is clean
tools/build-image.sh 2.21-1                             # 5. build + self-test
tools/scan-image.sh 2.21-1                              # 6. independent vulnerability check (Trivy)
transfer/package-low.sh localhost/ansible-rt:2.21-1 /media/transfer      # 7. bundle
```

**Why the review uses `git diff --cached` and why `git init` comes first**

| Point | Explanation |
|---|---|
| The review is a gate | The commit becomes the permanent record of exactly what goes into the image. Every later release is compared against it, so a first release is a baseline review, not a diff. |
| Plain `git diff` shows nothing | On a first release every file in `pkgs/` and `context/` is new and untracked, and `git diff` ignores untracked files. Staging first with `git add -A` makes `git diff --cached` show the whole baseline as additions. |
| A repository must exist | Without one, `tools/build-image.sh` still builds: its clean-tree check is silently skipped and the revision label becomes `unknown`. `transfer/package-low.sh` then writes no `source.tar.gz` or `SOURCE_REVISION`. The image can no longer be traced to one commit. |
| Later releases | The same step is a true diff. It shows only what moved, and anything not explained by the input you changed points to generator drift or an unexpected dependency. |

**What to check in the review**

| File | What to check on a first release |
|---|---|
| `pkgs/requirements.lock.yaml` | The collections are the ones intended (compare with `discovery/collections-used.txt`). There are no surprise transitive collections, and the versions are sensible. |
| `pkgs/requirements.combined.txt` | Every Python package has a reason, and the collection that asked for it is named. Look for anything unexpected, and check that the libraries you rely on are present (for example `hvac`, `infoblox-client`, `netaddr`, `jmespath`). |
| `pkgs/requirements.txt` | The fully pinned set is what you expect, for example ansible-core 2.21.x and no odd major versions. |
| `pkgs/bindep.txt` | The OS packages are the ones you expect. The `[compile]` entries (gcc, `-devel`) exist only in the build stage, never in the final image. |
| `context/Containerfile` | The base image is `oraclelinux:9-slim` (pinned by digest for release builds), Python is 3.12, and the `additional_build_steps` are present (lock file copy, `ENV` settings, `scripts/` copy). Nothing in it is unexplained. |
| `context/BUILDER_VERSION` | Records the ansible-builder version that generated the context, so a later upgrade shows up as a diff. |

If anything looks wrong, fix the input in `pkgs/` or `execution-environment.yaml`, regenerate, and review again. Never edit a generated file.

**Test the local image on the low side before packaging (recommended).** The wrapper runs the image that `tools/build-image.sh` just built in local Podman storage (tagged `localhost/ansible-rt:<tag>`). It needs only a Git checkout of the playbooks, with no inventory secrets. Point it at the local image through the config, never by editing the script:

```bash
# one shell only, no file edits:
export ANSIBLE_RT_REGISTRY=localhost ANSIBLE_RT_TAG=2.21-1
# or permanently on the low side: in bin/ansible-rt.cfg comment the Nexus registry line and enable
#   registry = localhost
bin/ansible-rt --show-config                            # image: localhost/ansible-rt:2.21-1
bin/ansible-rt rt-selftest
cd ~/my-ansible-repo
~/path/to/bin/ansible-rt ansible-playbook --syntax-check site.yaml
~/path/to/bin/ansible-rt ansible-lint
```

Do not commit the cfg with `registry = localhost` active: the high-side copy must point at Nexus.

Hand the media to the transfer team with the target reference, for example `nexus.example.internal:8443/ansible/ansible-rt:2.21-1`. Then, on the high-side jump host, verify the image:

```bash
IMG=nexus.example.internal:8443/ansible/ansible-rt:2.21-1
podman pull "$IMG"
podman image inspect --format '{{.Id}}' "$IMG"          # must equal IMAGE_ID from the bundle
podman run --rm --pull=never "$IMG" rt-selftest
```

Then make it available to users:
- **One user only (quick start):** install the wrapper in that user's home.

  ```bash
  mkdir -p ~/bin
  install -m 0755 bin/ansible-rt ~/bin/ansible-rt        # from the repo or source.tar.gz in the bundle
  install -m 0644 bin/ansible-rt.cfg ~/bin/ansible-rt.cfg  # set registry and tag here
  ansible-rt --show-config                                # confirm the image that will run
  ansible-rt ansible all -i inventories/prod --list-hosts
  ```

- **All users on the jump host:** follow [Shared installation for all users](#shared-installation-for-all-users) instead.

### Scenario 2: update and re-release

The image is rebuilt from the same repository with one input changed. Only the starting point differs by change type.

```mermaid
flowchart TD
    S(["Change needed"]) --> Q{"What changes?"}
    Q -- "Collection, Python library, OS package, base image digest" --> E1["Edit pkgs/ inputs or the base image in execution-environment.yaml"]
    Q -- "ansible-core minor upgrade" --> E2["Read the porting guide, then edit CORE in resolve-deps.sh and ansible_core in execution-environment.yaml"]
    Q -- "Helper script, build step, or ansible-builder version" --> E3["Edit scripts/, additional_build_steps, or BUILDER_SPEC"]
    E1 --> R["tools/resolve-deps.sh"]
    E2 --> R
    R --> G["tools/generate-context.sh"]
    E3 --> G
    G --> V{"Diff review OK?"}
    V -- no --> S
    V -- yes --> C["git commit with the generated files"]
    C --> B["tools/build-image.sh with the next tag"]
    B --> T{"rt-selftest passed?"}
    T -- no --> S
    T -- yes --> SC["tools/scan-image.sh next tag"]
    SC --> SG{"No HIGH or CRITICAL findings?"}
    SG -- no --> S
    SG -- yes --> F["Optional functional test: syntax-check and ansible-lint"]
    F --> P["transfer/package-low.sh"]
    P --> H[["Handover, Nexus push by the transfer team"]]
    H --> A["Jump host: pull, verify IMAGE_ID, rt-selftest, switch the tag in ansible-rt.cfg"]
    A --> OK{"Healthy?"}
    OK -- no --> RB["Rollback: set the tag in ansible-rt.cfg to the previous tag"]
    OK -- yes --> D(["Done; remove old tags later"])
```

| Change | Edit | Start at | Tag |
|---|---|---|---|
| Add or upgrade a collection | `pkgs/requirements.yaml` | `resolve-deps.sh` | `-N+1` |
| Add a Python library | `pkgs/requirements.in` | `resolve-deps.sh` | `-N+1` |
| Add an OS package | `pkgs/bindep.in` | `resolve-deps.sh` | `-N+1` |
| Security refresh, no input change | Base image digest in `execution-environment.yaml` | `resolve-deps.sh` (picks up newer releases inside the allowed ranges) | `-N+1` |
| Add or modify a helper tool | `scripts/<tool>` | `generate-context.sh` | `-N+1` |
| Custom build step | `additional_build_steps` in `execution-environment.yaml` | `generate-context.sh` | `-N+1` |
| ansible-builder upgrade | `BUILDER_SPEC` in `generate-context.sh` | `generate-context.sh`; read the `context/Containerfile` diff with care | `-N+1` |
| ansible-core minor upgrade | `CORE` in `resolve-deps.sh` and `ansible_core` in `execution-environment.yaml` | `resolve-deps.sh` | `<new minor>-1` |

**Choosing the next tag.** List what exists and take the next build number for the same ansible-core minor:

```bash
podman images localhost/ansible-rt --format '{{.Tag}}'    # local tags on the build host
git log --oneline --grep='^ansible-rt '                   # one commit per tag
```

**Low side**, from the repository root (skip `resolve-deps.sh` if only `scripts/` or `execution-environment.yaml` changed):

```bash
# 1. edit the input(s) from the table above
tools/resolve-deps.sh
tools/generate-context.sh
git diff -- pkgs/ context/                                # review (what to look for: docs/design.md §7.4 Phase 4)
git add -A && git commit -m "ansible-rt 2.21-2: <reason>"
tools/build-image.sh 2.21-2                               # refuses a dirty tree or an existing tag; runs rt-selftest
tools/scan-image.sh 2.21-2                               # independent Trivy check; a failure means do not package

# 2. optional functional test with a copy of the playbooks (no secrets)
export ANSIBLE_RT_REGISTRY=localhost ANSIBLE_RT_TAG=2.21-2     # the local build; see Scenario 1
ansible-rt ansible-playbook --syntax-check site.yaml
ansible-rt ansible-lint

# 3. bundle and hand over
transfer/package-low.sh localhost/ansible-rt:2.21-2 /media/transfer
```

**High side.** After the transfer team confirms the push, the administrator (or each user, in the per-user model) pulls and verifies the new tag:

```bash
IMG=nexus.example.internal:8443/ansible/ansible-rt:2.21-2
podman pull "$IMG"
podman image inspect --format '{{.Id}}' "$IMG"            # must equal IMAGE_ID from the bundle
podman run --rm --pull=never "$IMG" rt-selftest
```

Then switch: change `tag` in `ansible-rt.cfg` (`/opt/ansible-rt/bin/ansible-rt.cfg` for the shared installation, `~/bin/ansible-rt.cfg` or `~/.ansible-rt.cfg` for a single user). It applies to the next command.

**Rollback.** Set `tag` in `ansible-rt.cfg` back to the previous tag. The previous tag stays in Nexus and in local storage, so nothing else changes. Remove old tags only after the new one has proven itself.

### Scenario 3: full re-create (clean slate)

Use this when the build state cannot be trusted, or when the build host is replaced. It is Scenario 1 preceded by a cleanup, and it ends with a **new tag**: regenerating the lock files can move versions inside the allowed ranges, so the result is not the same image as the previous release.

```mermaid
flowchart TD
    A(["Decide: full re-create"]) --> B["Record state: shipped tags and IMAGE_ID. Keep the previous tag and its bundle"]
    B --> C["Low side cleanup: generated pkgs files, context, discovery, builder venv, caches"]
    C --> D["Low side images: remove unshipped tags, prune dangling layers, optionally the base image"]
    D --> E["Run Scenario 1 steps with a NEW tag"]
    E --> F["Hand over, push to Nexus, pull and verify on the jump host"]
    F --> G{"Verified?"}
    G -- no --> H["Rollback: set the tag in ansible-rt.cfg to the previous tag"]
    G -- yes --> I["High side cleanup: remove old tags and unused installs"]
    I --> J(["Done"])
```

**What is safe to delete**

| Category | Delete and regenerate | Never delete |
|---|---|---|
| Hand-maintained inputs | | `pkgs/requirements.yaml`, `pkgs/requirements.in`, `pkgs/bindep.in`, `execution-environment.yaml`, `scripts/`, `tools/`, `transfer/`, `bin/`, `docs/` |
| Generated files | `pkgs/requirements.lock.yaml`, `pkgs/requirements.combined.txt`, `pkgs/requirements.txt`, `pkgs/bindep.txt`, `context/` | |
| Data | `discovery/`, bundles that were never handed over (a partial bundle blocks a retry), the ansible-builder venv, pip, uv and Trivy caches, old scan reports (`~/.local/state/ansible-rt/scans`) | The bundle of the shipped tag, until Nexus and the jump host are verified |
| Images | Local `localhost/ansible-rt` tags that were never shipped, dangling layers, build leftovers, optionally the base image | The previous shipped tag (rollback target); anything in Nexus (owned by the transfer team) |

**Step 1: record the current state.**

```bash
podman images localhost/ansible-rt                       # tags on the build host
cat /media/transfer/ansible-rt-<tag>/IMAGE_ID            # identity of what shipped
```

**Step 2: clean the low side**, from the repository root. Inputs are not touched.

```bash
# generated dependency files
rm -f pkgs/requirements.lock.yaml pkgs/requirements.combined.txt \
      pkgs/requirements.txt pkgs/bindep.txt
rm -rf context discovery                                 # generate-context.sh clears context/ again anyway

# tooling state
rm -rf ~/.venvs/ansible-builder                          # recreated by the next generate-context.sh run
rm -rf ~/.cache/pip ~/.cache/uv ~/.cache/trivy                          # forces fresh downloads
rm -rf ~/.local/state/ansible-rt/scans                    # old Trivy reports

# bundles that were never handed over (package-low.sh will not overwrite one)
rm -rf /media/transfer/ansible-rt-<tag>

# images
podman rmi localhost/ansible-rt:<tag>                    # only tags that were never shipped
podman image prune -f                                    # dangling layers
podman system prune -f                                   # stopped containers and unused networks
podman rmi container-registry.oracle.com/os/oraclelinux:9-slim   # optional: forces a fresh base pull
```

`podman system reset` removes **every** image and container of the account. Use it only on a build account that is dedicated to this project.

**Step 3: rebuild.** Run the [Scenario 1](#scenario-1-first-release) commands with the next tag (for example `2.21-3`), commit, and hand over.

**Step 4: adopt and verify** on the jump host as in Scenario 2, and keep the previous tag until the new one is verified.

**Step 5: clean the high side** only after verification. Which commands apply depends on how the image was installed:

```bash
# per-user storage (each user)
podman images
podman rmi nexus.example.internal:8443/ansible/ansible-rt:2.21-1       # an old tag
podman system reset                                                      # whole local storage of that user

# shared store (administrator)
sudo podman --root /opt/ansible-rt/storage --runroot /run/ansible-rt rmi nexus.example.internal:8443/ansible/ansible-rt:2.21-1
```

To retire the installation completely: remove `~/bin/ansible-rt` and any tool symlinks, delete `~/.ansible-rt.cfg` and any `ANSIBLE_RT_*` lines from `~/.bashrc`, and for the shared installation delete `/opt/ansible-rt`, `/etc/profile.d/ansible-rt.sh` and the `additionalimagestores` line in `/etc/containers/storage.conf`.

---

## Shared installation for all users

The runtime provides only the **execution environment**. Each user keeps playbooks, roles and inventory in their own repository, in their own login, and passes them on the command line. One installation serves everyone.

```mermaid
flowchart LR
    subgraph shared["Installed once by the administrator"]
        W["/opt/ansible-rt/bin/ansible-rt"]
        ST[("/opt/ansible-rt/storage: read-only image store")]
        PR["/opt/ansible-rt/bin/ansible-rt.cfg: registry and tag; /etc/profile.d/ansible-rt.sh: PATH"]
    end
    subgraph u1["User A"]
        R1["~/repo-a: playbooks and inventory"]
        K1["~/.ssh, vault files"]
    end
    subgraph u2["User B"]
        R2["~/repo-b: playbooks and inventory"]
        K2["~/.ssh, vault files"]
    end
    W --> C1["podman run --rm as User A"]
    W --> C2["podman run --rm as User B"]
    ST --> C1
    ST --> C2
    R1 -- "mounted as /work" --> C1
    K1 -- "read-only" --> C1
    R2 -- "mounted as /work" --> C2
    K2 -- "read-only" --> C2
    C1 --> M["Managed VMs and APIs"]
    C2 --> M
```

**Why a shared image store and not `/opt/ansible`.** The Python environment is built on OL9 against OL9 libraries. Copying it to the OL8 jump host would depend on host packages again, would need a rebuild after the OL9 upgrade, and would undo the isolation from the system Ansible. Only the small wrapper script lives under `/opt`; the runtime stays in the image. See `docs/design.md` §10.7.

> **Validation pending.** The shared store has not yet been tested on the jump host's Podman. Run the checks in [`docs/open-items.md`](docs/open-items.md) (OI-2) first. If they fail, use the per-user fallback below.

### How the shared installation works

#### What the shared image store is for

Rootless Podman keeps images in **each user's own storage** (`~/.local/share/containers/storage`). Without sharing, every user would need to `podman login` and `podman pull`, and each would hold a full copy of the image. A tag switch would then need every user to act.

The shared store removes that. The administrator pulls the image **once** into a separate, read-only graph root, and registers it for every user:

| Piece | Where | Who writes it |
|---|---|---|
| Image layers (read-only) | `/opt/ansible-rt/storage` | The administrator, once per release: `podman --root /opt/ansible-rt/storage ... pull` |
| Registration | `additionalimagestores` in `/etc/containers/storage.conf` | The administrator, once |
| What a running container writes (its writable layer and state) | The invoking user's own storage | Each user's own Podman |

Podman treats an image in an additional store as already present. That is why the wrapper's `--pull=never` finds it, with no pull and no `podman login` for users. The image never changes after build, so sharing it read-only is safe: no user can alter it for anyone else.

```mermaid
flowchart TB
    ST[("/opt/ansible-rt/storage<br/>image layers, read-only, one copy")]
    subgraph a["User A (own storage and namespace)"]
        CA["container A<br/>writable layer, discarded on exit"]
    end
    subgraph b["User B (own storage and namespace)"]
        CB["container B<br/>writable layer, discarded on exit"]
    end
    ST -- "read" --> CA
    ST -- "read" --> CB
```

#### How each user's repository reaches the container

The wrapper is one shared script, but it holds **no user data**. It runs as the invoking user and works everything out from that user's own context when it starts:

| Step | What happens |
|---|---|
| 1 | The user runs `ansible-rt ...` from inside their own repository, for example `/home/alice/ansible` |
| 2 | The wrapper finds the Git root of the current directory and adds `-v /home/alice/ansible:/work` |
| 3 | It adds that user's own `~/.ssh`, `$SSH_AUTH_SOCK`, vault password file and `~/.vault-token`, and passes through their `ANSIBLE_*` and `VAULT_*` variables |
| 4 | It calls `podman run` **as that user** with `--userns=keep-id`, so the container process has the user's own UID |

Rootless Podman can only mount what the calling user may already read, and the kernel enforces the file permissions. Alice's container sees Alice's repository, and Bob's sees Bob's. Alice's container cannot see Bob's repository unless the filesystem permissions already let Alice read it. See [What `/work` is](#what-work-is) for the mount details.

#### Several users at the same time

Nothing has to coordinate concurrent users, because there is nothing shared to contend over. Every command is its own `podman run --rm` process, and each user's Podman is separate.

| Area | Behaviour with concurrent runs |
|---|---|
| Containers | Independent per run. The wrapper sets no `--name`, so Podman picks a random name each time and there are no name clashes. The same user can also run several commands at once |
| Storage and namespaces | Each user has their own container storage, user namespace and runtime directory (`/run/user/<uid>`) |
| Scratch state | Facts, caches and SSH ControlPersist sockets live under `/tmp` **inside each container** (`ANSIBLE_HOME=/tmp/.ansible`), so runs do not collide |
| Shared image store | Read-only. Many containers reading the same layers at once is the normal case |
| Network | `--network=host` is shared, but Ansible only makes outbound connections, so there are no ports to clash over |

What is **not** isolated or protected:

| Area | Detail | What to do |
|---|---|---|
| Files both runs write | Two runs, by one user or two, that write the same files in the same repository (for example two `ansible-vault edit` runs on a shared checkout) conflict exactly as they would with a host-installed Ansible | Give each user their own checkout, as this design intends |
| CPU and memory | The wrapper sets no limits, so many heavy runs share the jump host's resources. Ansible's default `forks` is 5, and a large value multiplies the load | Agree a `forks` guideline for the team. If needed, the administrator can limit each user's total with the system's resource controls (for example a systemd user slice limit; verify on the OL8 host) |

Per-user prerequisites. The shared store supplies the image, but **each user still needs their own rootless setup**:

```bash
grep "^$USER:" /etc/subuid /etc/subgid    # namespace ranges must exist for this user
echo "$XDG_RUNTIME_DIR"                    # a normal login session: /run/user/<uid>
touch ~/.ssh/known_hosts                   # so the wrapper can mount it writable
```

A user without `/etc/subuid` and `/etc/subgid` entries gets namespace or `newuidmap` errors on every run, even though the image is shared. Other users are not affected.

> **Not yet tested with several users.** Nothing here has been run with two users at once. The check is listed in [`docs/open-items.md`](docs/open-items.md) under OI-2.

### Install (administrator, once per release)

```bash
IMG=nexus.example.internal:8443/ansible/ansible-rt:2.21-1

# 1. wrapper
sudo install -d -m 0755 /opt/ansible-rt/bin /opt/ansible-rt/storage
sudo install -m 0755 bin/ansible-rt /opt/ansible-rt/bin/ansible-rt
sudo install -m 0644 bin/ansible-rt.cfg /opt/ansible-rt/bin/ansible-rt.cfg   # registry = Nexus, tag = this release

# 2. image into the shared store (root, separate graph root; run podman login first)
sudo mkdir -p /run/ansible-rt
sudo podman login nexus.example.internal:8443
sudo podman --root /opt/ansible-rt/storage --runroot /run/ansible-rt pull "$IMG"
sudo podman --root /opt/ansible-rt/storage --runroot /run/ansible-rt \
     image inspect --format '{{.Id}}' "$IMG"             # must equal IMAGE_ID from the bundle
sudo chmod -R a+rX /opt/ansible-rt

# 3. register the store for every user: add to /etc/containers/storage.conf
#      [storage.options]
#      additionalimagestores = ["/opt/ansible-rt/storage"]

# 4. SELinux (only if enforcing)
sudo semanage fcontext -a -e /var/lib/containers/storage /opt/ansible-rt/storage
sudo restorecon -R /opt/ansible-rt/storage

# 5. PATH for every login shell. The image reference is NOT set here: it comes from
#    /opt/ansible-rt/bin/ansible-rt.cfg (an ANSIBLE_RT_IMAGE variable would override it)
sudo tee /etc/profile.d/ansible-rt.sh >/dev/null <<'PROFILE'
export PATH=/opt/ansible-rt/bin:$PATH
PROFILE
```

Verify as an ordinary user who has never pulled the image:

```bash
podman images                       # the image is listed from the read-only store
ansible-rt --show-config            # config file: /opt/ansible-rt/bin/ansible-rt.cfg, the expected image
ansible-rt rt-selftest              # == PASS
```

Optional, for users who want the familiar names (affects only that user's `PATH`): `ln -s /opt/ansible-rt/bin/ansible-rt ~/bin/ansible` and likewise for `ansible-playbook` and `ansible-lint`.

### Release and rollback in the shared model

| Step | Command or action |
|---|---|
| New release | Pull the new tag into the shared store (the same `podman --root ... pull` as above); the old tag stays |
| Switch everyone | Change `tag` in `/opt/ansible-rt/bin/ansible-rt.cfg`; it applies to the next command of every user, unless that user overrides it with an environment variable or their own `~/.ansible-rt.cfg` |
| Roll back | Change that value back to the previous tag |
| Remove an old tag | `sudo podman --root /opt/ansible-rt/storage --runroot /run/ansible-rt rmi <ref>`, after the new tag is verified |
| Try a tag without switching others | `ANSIBLE_RT_TAG=<tag> ansible-rt ...` (or `ANSIBLE_RT_IMAGE=<ref>`) in your own shell |

### Per-user fallback

If the shared store is not usable, each user pulls into their own rootless storage. It needs no administrator setup, but every user holds a full copy, and every tag switch needs every user to act.

```bash
podman login nexus.example.internal:8443
podman pull "$IMG"
install -m 0755 /opt/ansible-rt/bin/ansible-rt ~/bin/ansible-rt   # or run it from /opt/ansible-rt/bin
install -m 0644 /opt/ansible-rt/bin/ansible-rt.cfg ~/.ansible-rt.cfg
```

### What a user supplies, and what persists

Users run the wrapper from inside their own Git checkout:

```bash
cd ~/my-ansible-repo
ansible-rt ansible-playbook -i inventories/prod site.yaml --check
```

| Item | Where it lives | How the container sees it |
|---|---|---|
| Playbooks, roles, inventory, group_vars | The user's Git repository | The Git root of the current directory is mounted as `/work`; the working directory is kept relative to it |
| SSH keys and agent | The user's `~/.ssh` and `SSH_AUTH_SOCK` | Read-only mount; the private key never enters the container |
| Vault password file, Vault token | The user's files | Read-only mounts (`ANSIBLE_VAULT_PASSWORD_FILE`, `~/.vault-token`) |
| `ANSIBLE_*` and `VAULT_*` settings | The user's shell | Passed through; paths must make sense under `/work` |
| TLS trust | The jump host's trust store | Read-only mount |
| Anything written under `/work` | The user's repository | Persists, owned by the user (`--userns=keep-id`) |
| Anything written elsewhere in the container, such as facts and caches under `/tmp` | Inside the container only | **Discarded** when the run ends |

Consequences:
- Inputs must be inside the repository, or mounted explicitly. For example, `-i /srv/shared/inventory` fails with "inventory not found" unless the path is mounted: `export ANSIBLE_RT_EXTRA="-v /srv/shared:/srv/shared:ro"`.
- Outside a Git repository the wrapper mounts only the current directory.
- Runs of different users do not interact: each run is its own container in that user's own namespace.
- Nothing from a user's repository, keys or secrets is stored in the shared installation.

### Troubleshooting (shared installation)

| Symptom | Likely cause | Fix |
|---|---|---|
| `image not known` with `--pull=never` | Store not registered, or the configured image differs from the pulled reference | Check `additionalimagestores` in `/etc/containers/storage.conf`; compare `podman images` with the `image:` line of `ansible-rt --show-config` |
| Permission denied reading the store | Store not world-readable | `sudo chmod -R a+rX /opt/ansible-rt` |
| SELinux denial on the store | File context not applied | Run the `semanage fcontext` and `restorecon` commands above; check `ausearch -m avc -ts recent` |
| Works for the admin, not for users | The image is only in the admin's own storage | Pull with `--root /opt/ansible-rt/storage` as shown, not a plain `sudo podman pull` |
| `ansible-rt: command not found` | Old shell, or profile script not loaded | Open a new login shell; check `/etc/profile.d/ansible-rt.sh` |
| `cannot set up namespace` or `newuidmap` errors for one user only | That user has no `/etc/subuid` and `/etc/subgid` entries, or no login session | Ask an administrator to add the entries; the shared image store does not replace them |
| `inventory not found` | Path is outside the mounted repository | Move it into the repository or add a mount through `ANSIBLE_RT_EXTRA` |

---

## Script reference

### `tools/discover-usage.sh`

**1. What it does**

It takes an inventory of what your existing Ansible setup really uses, as input for `pkgs/requirements.yaml` and `pkgs/requirements.in`. From the repository you run it in, it records:

| Output in `./discovery/` | Content |
|---|---|
| `ansible-version.txt` | `ansible --version` of the current installation |
| `pip-freeze.txt` | Python packages of the interpreter that Ansible actually runs on |
| `collections-installed.txt` | `ansible-galaxy collection list` |
| `fqcn-usage.txt` | Every `namespace.collection.name` referenced in `*.yaml`, `*.yaml` and `*.j2`, with a count, filtered to installed collections so hostnames and IP addresses are ignored |
| `collections-used.txt` | The above, rolled up per collection: what you use rather than what is installed |
| `existing-requirements-files.txt` | Any `requirements.yaml` / `requirements.txt` already in the repo |

It changes nothing on the host.

**2. How to run it**

On the **current** jump host, from the root of your Ansible code repository:

```bash
/path/to/ansible-rt/tools/discover-usage.sh
cat discovery/collections-used.txt
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| `ansible` not on `PATH` | Empty or error-only `ansible-version.txt`; no `pip-freeze.txt` | Run as the user/profile that normally runs Ansible |
| `ansible --version` format not parsed | `pip-freeze.txt` missing | Run the pip command manually (below) against the path shown in `ansible-version.txt` |
| Collections installed in a custom path not known to `ansible-galaxy` | Those collections are filtered out of `fqcn-usage.txt` | Export the same `ANSIBLE_COLLECTIONS_PATH` / `ansible.cfg` used for real runs |
| Legacy short module names (`win_copy:`) | Not counted | Expected blind spot; caught later by `--syntax-check` and `ansible-lint` against the new image |
| Names built dynamically in Jinja (`{{ ... }}`) | Not counted | Review `lookup(`/`query(` usage manually |
| Roles and collections outside the repo | Not scanned | Run it again in each relevant repo |

**4. Running it manually**

```bash
ansible --version                                   # note the interpreter path in the last bracket
/usr/bin/python3 -m pip list --format=freeze        # use that interpreter path
ansible-galaxy collection list
grep -rhoE --include='*.yaml' --include='*.yaml' --include='*.j2' \
     '\b[a-z0-9_]+\.[a-z0-9_]+\.[a-z0-9_]+\b' . \
  | grep -vE '^(ansible\.builtin|ansible\.legacy)\.' | sort | uniq -c | sort -rn
# keep only lines whose first two parts match an installed collection
```

---

### `tools/resolve-deps.sh`

**1. What it does**

It turns the three hand-maintained inputs into reviewable, pinned outputs. It needs internet access and works in a throwaway temporary directory that is deleted on exit:

| Step | Action | Output |
|---|---|---|
| 1 | Creates a temporary Python 3.12 venv with `ansible-core 2.21.x`, `ansible-builder` and `uv` | (temp) |
| 2 | `ansible-galaxy collection install -r pkgs/requirements.yaml`, which resolves collection-to-collection dependencies | (temp) |
| 3 | Lists the installed collections with exact versions; **fails if the list is empty** | `pkgs/requirements.lock.yaml` |
| 4 | `ansible-builder introspect` merges the Python/system requirements every collection declares with `pkgs/requirements.in` and `pkgs/bindep.in` | `pkgs/requirements.combined.txt`, `pkgs/bindep.txt` |
| 5 | `uv pip compile` pins the full Python tree for CPython 3.12 on x86_64 (`manylinux_2_28`) | `pkgs/requirements.txt` |

It prints counts and the `git diff` command for review.

**2. How to run it**

On the low-side build host, from the repo root:

```bash
tools/resolve-deps.sh
git diff -- pkgs/requirements.lock.yaml pkgs/requirements.combined.txt pkgs/requirements.txt pkgs/bindep.txt
```

These environment overrides are available:

```bash
PY=python3.12                              # interpreter for the tooling venv
CORE='ansible-core>=2.21,<2.22'            # ansible-core range; change only for a core upgrade
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| `python3.12` or `jq` missing | `command not found` | `sudo dnf install -y python3.12 jq` |
| No internet or proxy not configured | pip or galaxy timeouts or connection errors | Set `HTTPS_PROXY`/`pip.conf`; configure the Galaxy server in `ansible.cfg` |
| Galaxy rate-limit or outage | Collection install fails mid-way | Re-run later; the script is idempotent |
| Collection dependency conflict | `ansible-galaxy` resolution error | Relax or adjust pins in `pkgs/requirements.yaml` |
| Empty collection list (path mismatch) | `ERROR: pkgs/requirements.lock.yaml has no collections` | Check the step 2 output; run the manual steps to see what `collection list -p` returns |
| `ansible-builder introspect` options differ by version | `unrecognized arguments` | Check `ansible-builder introspect --help` for the installed version and adjust |
| A collection doesn't declare a dependency | Not in the lock; import error later | Add it to `pkgs/requirements.in` (check `ansible-doc` requirements) and re-run |
| Python version conflict (for example ansible-lint vs core range) | `uv` reports *no solution found* | Pin a compatible version in `pkgs/requirements.in` |
| Package without a wheel for the target platform | Resolves, but the build compiles from source | Ensure `pkgs/bindep.in` has the needed `-devel` / `gcc` `[compile]` entries |

**4. Running it manually**

```bash
python3.12 -m venv /tmp/rd && source /tmp/rd/bin/activate
pip install --upgrade pip 'ansible-core>=2.21,<2.22' ansible-builder uv

# collections
ansible-galaxy collection install -r pkgs/requirements.yaml -p /tmp/rd/col
ansible-galaxy collection list -p /tmp/rd/col
#   -> write each collection under /tmp/rd/col/ansible_collections with its exact
#      version into pkgs/requirements.lock.yaml (same format as the generated file)

# collection-declared dependencies merged with ours
ansible-builder introspect /tmp/rd/col \
  --user-pip pkgs/requirements.in --user-bindep pkgs/bindep.in \
  --write-pip pkgs/requirements.combined.txt --write-bindep pkgs/bindep.txt

# lock Python
echo 'ansible-core>=2.21,<2.22' > /tmp/rd/core.in
uv pip compile --python-version 3.12 --python-platform x86_64-manylinux_2_28 \
  /tmp/rd/core.in pkgs/requirements.combined.txt -o pkgs/requirements.txt

deactivate && rm -rf /tmp/rd
```

---

### `tools/generate-context.sh`

**1. What it does**

It renders the image definition into a plain Podman build context with `ansible-builder create`. This is the core of the hybrid approach: ansible-builder *generates*, and Podman *builds*.

- It checks that the inputs exist: `execution-environment.yaml`, `pkgs/requirements.lock.yaml`, `pkgs/requirements.txt` and `pkgs/bindep.txt`.
- It creates (once) a pinned ansible-builder venv at `~/.venvs/ansible-builder`.
- It **deletes** `./context` and regenerates it. Anything hand-edited there is lost by design.
- It writes the ansible-builder version to `context/BUILDER_VERSION`, so a generator upgrade shows up in review.

The result is `context/Containerfile` plus `context/_build/`, which holds the requirement files, the `scripts/` tools, the lock file and the helper scripts. Commit it.

**2. How to run it**

```bash
tools/generate-context.sh
git status -- context/
git diff   -- context/Containerfile context/BUILDER_VERSION
git add -A && git commit -m "ansible-rt <tag>: <reason>"
```

These environment overrides are available:

```bash
BUILDER_SPEC='ansible-builder>=3.1,<4'     # change deliberately; review the Containerfile diff after
BUILDER_VENV=~/.venvs/ansible-builder
PY=python3.12
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Lock files missing | `ERROR: missing ... (run tools/resolve-deps.sh first)` | Run `resolve-deps.sh` |
| `execution-environment.yaml` schema error | ansible-builder validation error | Fix the YAML; the schema is v3 |
| `additional_build_files` source missing | Error about `scripts` or `pkgs/requirements.lock.yaml` | Make sure `scripts/` exists and the lock file was generated |
| ansible-builder version changed (venv recreated, spec changed) | Large unexpected `Containerfile` diff | Review it; pin `BUILDER_SPEC` to the previous version if unintended |
| Stale venv broken after an OS Python update | Venv Python errors | `rm -rf ~/.venvs/ansible-builder` and re-run |
| Someone hand-edited `context/` | Edits disappear | Move the change into `additional_build_steps` in `execution-environment.yaml` |

**4. Running it manually**

```bash
python3.12 -m venv ~/.venvs/ansible-builder
~/.venvs/ansible-builder/bin/pip install 'ansible-builder>=3.1,<4'
rm -rf context
~/.venvs/ansible-builder/bin/ansible-builder create -f execution-environment.yaml --context context -v 2
~/.venvs/ansible-builder/bin/ansible-builder --version > context/BUILDER_VERSION
git add context && git diff --cached -- context/Containerfile
```

---

### `tools/build-image.sh`

**1. What it does**

It builds the image from the committed `./context` with plain `podman build`, then proves it with `rt-selftest`. Before building it enforces two rules:

- **Clean tree.** It refuses if `git status` shows uncommitted changes, so the image always maps to exactly one commit. `ALLOW_DIRTY=1` overrides this, for throwaway builds only.
- **Immutable tags.** It refuses if the tag already exists locally. `FORCE=1` overrides this, only for a tag that was never shipped.

It adds the OCI labels `version` (the tag), `revision` (the Git short SHA) and `created` (UTC timestamp), runs `rt-selftest` in the new image, and prints the image ID. A non-zero exit means the image must not be packaged.

**2. How to run it**

```bash
tools/build-image.sh 2.21-1
# env: IMAGE_NAME=localhost/ansible-rt  ALLOW_DIRTY=1  FORCE=1
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| No context | `ERROR: no context/Containerfile` | Run `generate-context.sh` |
| Uncommitted changes | `ERROR: uncommitted changes` plus a file list | Commit (or `ALLOW_DIRTY=1` for a test build) |
| Tag exists | `ERROR: ... already exists locally` | Bump the build number |
| Base image pull fails | Registry or DNS error from `container-registry.oracle.com` | Check proxy and registry reachability; pull manually to test |
| `microdnf` package not found | `No package matches 'xyz'` | Fix the package name in `pkgs/bindep.in` (OL9 naming, for example `python3.12-devel`), then resolve and generate again |
| Source build of a Python package fails | gcc or headers missing in the builder stage | Add `-devel`/`gcc` `[compile platform:rpm]` entries to `pkgs/bindep.in` |
| Galaxy/PyPI unreachable during the build | Galaxy or builder stage fails | The build downloads from the internet: low side only; check the proxy |
| Disk space | `no space left on device` | `podman system prune`; check `/var/tmp` and `~/.local/share/containers` |
| `rt-selftest` fails | `== FAIL` lines | See the [rt-selftest](#scriptsrt-selftest-inside-the-image) failure table |

**4. Running it manually**

```bash
git status --short                                  # must be empty
podman image exists localhost/ansible-rt:2.21-1 && echo "tag exists: bump it"
podman build \
  --label org.opencontainers.image.version=2.21-1 \
  --label org.opencontainers.image.revision="$(git rev-parse --short HEAD)" \
  --label org.opencontainers.image.created="$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
  -f context/Containerfile -t localhost/ansible-rt:2.21-1 context
podman run --rm localhost/ansible-rt:2.21-1 rt-selftest
podman image inspect --format '{{.Id}}' localhost/ansible-rt:2.21-1
```

---

### `tools/scan-image.sh`

**1. What it does**

It is an **independent vulnerability check** of an image that `tools/build-image.sh` has already built and self-tested. It reads the image and never changes, re-tags or deletes it, and `build-image.sh` does not call it. Run it as its own step, after the build and before packaging.

| Step | Action |
|---|---|
| 1 | Checks that `trivy`, `podman` and `jq` exist and that the image exists locally |
| 2 | Exports the image to a temporary OCI archive (no Podman socket needed) |
| 3 | Runs `trivy image` for vulnerabilities at the chosen severities, writes a JSON report, then a readable table from the same database |
| 4 | Counts findings from the JSON report and decides **pass or fail** from that count |
| 5 | Writes a summary (image, image ID, severities, Trivy version, counts) next to the reports |

The default policy fails on **HIGH and CRITICAL findings that have a fix available**. Findings with no fix yet (typical for base-image packages) are ignored, because they cannot be acted on. Both settings can be changed.

| Exit code | Meaning | What to do |
|---|---|---|
| 0 | No findings at or above the severity | Continue to packaging |
| 1 | Findings at or above the severity | Do not package this image. Read the table, update the inputs and rebuild with a new tag, or record an accepted risk in `.trivyignore` |
| 2 | The scan could not run (missing tool or image, Trivy error such as a failed database download) | Fix the cause and run it again. This is never treated as a pass |

Reports go **outside the repository**, to `~/.local/state/ansible-rt/scans/` by default. If they were written into the repository, the untracked files would make `build-image.sh` refuse the next build, because it requires a clean Git tree. Each run writes `trivy-<tag>-<UTC time>.json`, `.txt` (table) and `.summary.txt`.

**2. How to run it**

On the low-side build host, after `tools/build-image.sh <tag>` succeeds:

```bash
tools/scan-image.sh 2.21-1
```

These environment overrides are available:

```bash
IMAGE_NAME=localhost/ansible-rt            # image name used by build-image.sh
SEVERITY=HIGH,CRITICAL                     # severities that fail the check (for example CRITICAL only)
IGNORE_UNFIXED=1                           # 0 also counts findings that have no fix yet
SKIP_DB_UPDATE=1                           # use the cached Trivy database, no network
REPORT_DIR=~/.local/state/ansible-rt/scans # where the reports are written
```

**Accepted risks.** A finding that cannot be fixed and has been judged acceptable is listed in `.trivyignore` at the repository root, one CVE ID per line, each with a comment that says why and until when. The file is read automatically. Commit it, so the exception is reviewed like any other change:

```
# CVE-2026-0000  not reachable: the affected feature is not used by ansible-rt. Review by 2027-03-01.
CVE-2026-0000
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Trivy not installed | `ERROR: trivy not found on PATH` (exit 2) | Install it (see Prerequisites) |
| Image not built | `ERROR: ... not found locally` (exit 2) | Run `tools/build-image.sh <tag>` first, and use the same `IMAGE_NAME` |
| Database download fails | `ERROR: trivy failed to scan ...` (exit 2) | Fix the proxy or registry access (the build host needs internet for the Trivy database). With a database cached by an earlier run, use `SKIP_DB_UPDATE=1` |
| Findings reported | `FAIL: N finding(s)` (exit 1) | Read the `.txt` report. Update the dependency or refresh the base image, then rebuild with a new tag. Only for a justified exception, add the CVE to `.trivyignore` |
| Counts differ from `trivy.json` in the bundle | Different totals | Expected. `package-low.sh` runs its own informational scan with Trivy's defaults (all severities, unfixed findings included). The pass/fail decision is this script's |
| Next build refuses to run | `ERROR: uncommitted changes` after a scan | Reports were redirected into the repository with `REPORT_DIR`. Point it outside the repository again |
| Result changed with no code change | A new CVE was published, or the database moved | Normal. The scan reflects the database at the time of the run. Re-scan before each release |

**4. Running it manually**

```bash
podman save --format oci-archive -o /tmp/ansible-rt-2.21-1.oci.tar localhost/ansible-rt:2.21-1
trivy image --input /tmp/ansible-rt-2.21-1.oci.tar --scanners vuln \
  --severity HIGH,CRITICAL --ignore-unfixed --exit-code 1
echo $?          # 0 = pass; 1 = findings (Trivy also returns non-zero on its own errors)
rm /tmp/ansible-rt-2.21-1.oci.tar
```

---

### `scripts/rt-selftest` (inside the image)

**1. What it does**

It proves the image is complete. It is baked in at `/usr/local/bin/rt-selftest` and runs automatically from `build-image.sh` and `package-low.sh`. It checks:

| Check | Pass criterion |
|---|---|
| Collections | Every collection in `/etc/ansible-rt/requirements.lock.yaml` is installed at **exactly** the locked version, and in **one place only** (a second copy, for example bundled by the `ansible` pip package, fails the test) |
| Python imports | `hvac`, `infoblox_client`, `netaddr`, `jmespath` (plus any extras) import successfully |
| Dependency consistency | `pip check` reports no conflicts |
| SSH client | `ssh -V` works |
| Execution | `ansible localhost -m ansible.builtin.ping` succeeds |
| Linting | `ansible-lint --version` runs |

It prints `ok`/`FAIL` per line and ends with `== PASS` or `== FAIL`. The exit code is non-zero on any failure.

**2. How to run it**

```bash
podman run --rm localhost/ansible-rt:2.21-1 rt-selftest              # low side
ansible-rt rt-selftest                                               # via the wrapper
podman run --rm localhost/ansible-rt:2.21-1 rt-selftest pyVmomi      # extra imports as arguments
RT_IMPORTS="hvac netaddr" ansible-rt rt-selftest                     # replace the default import list
```

`RT_IMPORTS` set on the host does not pass through the wrapper (only `ANSIBLE_*`/`VAULT_*` are passed). Use `podman run -e RT_IMPORTS=...` or pass modules as arguments.

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Lock file not baked in | Python traceback opening `/etc/ansible-rt/requirements.lock.yaml` | Check the `additional_build_files` / `append_final` entries in `execution-environment.yaml`; regenerate |
| Collection version mismatch | `FAIL collection x want A got B` | A second copy on another collections path, or a stale context; regenerate and rebuild |
| Collection installed more than once | `FAIL collection x installed 2 times: ... at .../site-packages/ansible_collections` | A pip package is bundling its own collections, typically the full `ansible` package. Remove it from `pkgs/requirements.in`, then re-run `resolve-deps.sh` and `generate-context.sh`, review, and rebuild |
| Collection version differs | `FAIL collection x want A got B` | The baked lock and the installed set disagree: regenerate with `resolve-deps.sh` and `generate-context.sh` so `context/` is current, then rebuild |
| Import fails | `FAIL import x: No module named ...` | Missing from `pkgs/requirements.in`; or the import name differs from the package name (for example `infoblox-client` imports as `infoblox_client`) |
| `pip check` fails | Conflicting requirement lines | Resolve the conflict in `pkgs/requirements.in`, re-lock |
| Localhost ping fails | `FAIL ansible localhost ping` | Run it verbosely inside the image (`ansible localhost -m ping -vvv`) |

**4. Running it manually**

```bash
podman run --rm -it localhost/ansible-rt:2.21-1 bash
ansible --version
ansible-galaxy collection list              # compare with /etc/ansible-rt/requirements.lock.yaml
python3.12 -c 'import hvac, infoblox_client, netaddr, jmespath; print("imports ok")'
python3.12 -m pip check
ssh -V
ansible localhost -m ansible.builtin.ping
ansible-lint --version
```

---

### `transfer/package-low.sh`

**1. What it does**

It turns a built image into a self-contained, verifiable bundle for the air gap:

| Step | Action | Output |
|---|---|---|
| 1 | Refuses to overwrite an existing bundle directory | — |
| 2 | Runs `rt-selftest`; **aborts on failure** | — |
| 3 | `podman save --format oci-archive` | `<name>-<tag>.oci.tar` |
| 4 | Records identity and metadata | `IMAGE_ID`, `image-inspect.json` |
| 5 | Records the contents in human-readable form | `CONTENTS.txt` (ansible version, collections, pip list) |
| 6 | Archives the exact Git tree, including the wrapper | `source.tar.gz`, `SOURCE_REVISION` |
| 7 | SBOM, if `syft` is installed | `sbom.spdx.json` |
| 8 | Vulnerability scan, if `trivy` is installed (informational only: it does not stop packaging; the pass/fail check is `tools/scan-image.sh`) | `trivy.json` |
| 9 | Checksums of every file | `SHA256SUMS` |
| 10 | GPG detached signature, if `GPG_KEY` is set | `SHA256SUMS.asc` |

**2. How to run it**

```bash
transfer/package-low.sh localhost/ansible-rt:2.21-1 /media/transfer
GPG_KEY=<key-id> transfer/package-low.sh localhost/ansible-rt:2.21-1 /media/transfer   # signed
# bundle: /media/transfer/ansible-rt-2.21-1/
```

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Bundle directory exists | `ERROR: ... refusing to overwrite a bundle` | Remove it deliberately, or use a new tag |
| Self-test fails | Script stops after `== FAIL` | Fix the image; never package a failing image |
| Image not found | `image not known` | Check the name and tag (`podman images`) |
| Media full or not writable | Write errors during `podman save` | The image is typically several hundred MB to 1 GB; check space and mount options |
| Not run inside the Git repo | No `source.tar.gz` / `SOURCE_REVISION` | Run from inside the repo working tree |
| Uncommitted changes | `source.tar.gz` reflects `HEAD`, not the working tree | Always package images built by `build-image.sh` from a clean tree |
| `trivy` cannot fetch its DB | Scan step fails and the script stops | Fix the proxy, or uninstall/skip Trivy for that run |
| `GPG_KEY` invalid or no secret key | `gpg: signing failed` | Check `gpg --list-secret-keys` |

**4. Running it manually**

```bash
IMG=localhost/ansible-rt:2.21-1
B=/media/transfer/ansible-rt-2.21-1
mkdir -p "$B"
podman run --rm "$IMG" rt-selftest
podman save --format oci-archive -o "$B/ansible-rt-2.21-1.oci.tar" "$IMG"
podman image inspect "$IMG" > "$B/image-inspect.json"
podman image inspect --format '{{.Id}}' "$IMG" > "$B/IMAGE_ID"
podman run --rm "$IMG" sh -c 'ansible --version; ansible-galaxy collection list; python3.12 -m pip list' > "$B/CONTENTS.txt"
git -C /path/to/ansible-rt archive --format=tar.gz -o "$B/source.tar.gz" HEAD
git -C /path/to/ansible-rt rev-parse HEAD > "$B/SOURCE_REVISION"
syft "$IMG" -o spdx-json > "$B/sbom.spdx.json"                                    # optional
trivy image --input "$B/ansible-rt-2.21-1.oci.tar" --format json -o "$B/trivy.json"   # optional
( cd "$B" && find . -type f ! -name 'SHA256SUMS*' -printf '%P\n' | sort | xargs sha256sum > SHA256SUMS )
( cd "$B" && gpg --local-user <key-id> --armor --detach-sign SHA256SUMS )           # optional
```

---

### `bin/ansible-rt`

**1. What it does**

It runs any command from the image as a short-lived container (`podman run --rm`), wired to the jump host, so Ansible behaves as if it were installed locally:

| Provides | How |
|---|---|
| Your code | Mounts the **Git repo root** at `/work` and keeps your relative working directory |
| Network identical to the host | `--network=host` |
| Your identity and file ownership | `--userns=keep-id` |
| SSH auth | ssh-agent socket (if running); `~/.ssh` read-only; `~/.ssh/known_hosts` writable |
| TLS trust for Vault, Infoblox, vCenter | Host trust store `/etc/pki/ca-trust/extracted` read-only |
| Ansible Vault password | `ANSIBLE_VAULT_PASSWORD_FILE` mounted at `/run/secrets/vault-pass` |
| HashiCorp Vault auth | `~/.vault-token` read-only; `VAULT_*` variables passed through |
| Your Ansible settings | All `ANSIBLE_*` variables passed through |
| Safe defaults | `--init` (signals, process reaping), `--pull=never` (only pulled images), TTY only when interactive |

It works in two modes:
- **Prefix:** `ansible-rt <command> [args]`.
- **Transparent:** symlink a tool name to it, for example `ln -s ansible-rt ~/bin/ansible`, then run `ansible ...`. The wrapper dispatches on the name it was called by.

**How a command runs, step by step**

For `ansible-rt ansible-playbook -i inventories/prod site.yaml`, run from inside your Ansible repository:

| Step | What the wrapper does |
|---|---|
| 1. Pick the image | Builds `<registry>/<image_name>:<tag>` from environment variables, then `ansible-rt.cfg`, then the built-in defaults (see Configuration below) |
| 2. Find your code | Finds the Git root of the current directory, for example `~/ansible`. Outside a Git repository it uses the current directory |
| 3. Mount it | Mounts that root at `/work` in the container and starts in the same relative folder (see [What `/work` is](#what-work-is)) |
| 4. Add identity and access | Runs as your own user ID, and mounts the SSH agent socket, `~/.ssh` (read-only, `known_hosts` writable), the host TLS trust store, your Vault password file and `~/.vault-token`. Passes through `ANSIBLE_*` and `VAULT_*` variables |
| 5. Share the network | `--network=host`: connections come from the jump host's own IP, DNS and routes, so managed VMs see no difference |
| 6. Run and discard | `podman run --rm --init --pull=never <image> ansible-playbook ...`. The container is removed when the command ends |

What it deliberately does not do:
- The image contains no playbooks, inventory, keys or secrets. They come from your repository and your account at run time, so one image serves every user and rotating a key needs no rebuild.
- Nothing persists in the container. Files written under `/work` land in your repository, and anything else is thrown away.
- It does not touch the system Ansible on the host.
- `localhost` and `delegate_to: localhost` in a playbook mean the **container**, not the jump host (see `docs/design.md` §10.5 and open item OI-1 in `docs/open-items.md`).

#### What `/work` is

`/work` is the folder **inside the container** where your Git repository appears. The wrapper bind-mounts the repository root from the host onto it (`-v <git root>:/work`), so the container reads and writes the **same files** as the host. Nothing is copied.

For a repository at `~/ansible`:

```
Host                                   Container
~/ansible/                         ->  /work/
~/ansible/site.yaml                ->  /work/site.yaml
~/ansible/inventories/prod/        ->  /work/inventories/prod/
~/ansible/roles/                   ->  /work/roles/
~/ansible/ansible.cfg              ->  /work/ansible.cfg
```

| Question | Answer |
|---|---|
| What is mounted? | The **whole Git root**: playbooks, roles, inventory, `group_vars`/`host_vars`, `ansible.cfg`, collections or vars files kept in the repository. Everything under `~/ansible` is visible |
| Which folder do I start in? | The same relative folder. From `~/ansible/inventories/prod` the container starts in `/work/inventories/prod`. Relative paths such as `-i ../prod` or `roles/` resolve exactly as on the host |
| Why the whole repository and not just the current folder? | So `../` paths, shared roles and `group_vars` in parent folders resolve, wherever in the repository you run the command |
| Is `ansible.cfg` picked up? | Yes, as on the host: Ansible reads `ansible.cfg` from the **current directory** (or `ANSIBLE_CONFIG`), so run from the folder that holds it. Ansible ignores it if that folder is world-writable |
| What if I run it outside a Git repository? | The wrapper mounts only the current directory as `/work`, so keep the run's files in it |
| Is it read-only? | No. It is read-write, so `ansible-vault edit`, generated files and `ansible-lint --fix` change your real files |
| Who owns files written to `/work`? | You. The container runs as your user ID (`--userns=keep-id`), so there are no root-owned files in your repository |
| What persists? | Only what is written under `/work`. Anything written elsewhere, such as facts and caches under `/tmp/.ansible`, is discarded when the command ends |
| What paths appear in output and errors? | Container paths (`/work/...`). Map them to `~/ansible/...` on the host |
| What is **not** visible? | Anything outside the Git root, for example `/srv/shared/inventory`, a symlink in the repository whose target is outside it, or a host path in an `ANSIBLE_*` variable |

If something Ansible needs lives outside the repository, either move it into the repository or mount it explicitly, using the **same absolute path** as on the host so existing references keep working:

```bash
export ANSIBLE_RT_EXTRA="-v /srv/shared:/srv/shared:ro"
ansible-rt ansible-playbook -i /srv/shared/inventory site.yaml
```

Use repository-relative paths in `ANSIBLE_*` variables (for example `ANSIBLE_ROLES_PATH=roles`), because those variables are evaluated inside the container, where `/work` is the root.

**2. How to run it**

Install once (the config file travels with the wrapper):

```bash
mkdir -p ~/bin
install -m 0755 bin/ansible-rt ~/bin/ansible-rt
install -m 0644 bin/ansible-rt.cfg ~/bin/ansible-rt.cfg     # edit registry and tag if needed
ansible-rt --show-config                                    # shows the config file and the image that will run
```

Daily use, from anywhere inside the Ansible repo:

```bash
ansible-rt ansible all -i inventories/prod --list-hosts
ansible-rt ansible-playbook -i inventories/prod site.yaml --check
ansible-rt ansible-lint site.yaml roles/webserver/
ansible-rt list-my-inventory -i inventories/prod
ansible-rt bash                                   # shell inside the runtime
```

Optional transparent mode affects only your user. Don't use it on an account that also runs projects needing the system Ansible.

```bash
for t in ansible ansible-playbook ansible-inventory ansible-lint ansible-doc ansible-vault; do
  ln -sf ansible-rt ~/bin/$t
done
```

**Configuration (`bin/ansible-rt.cfg`).** Which image runs is configured, not hard-coded. The image reference is `<registry>/<image_name>:<tag>`. The precedence follows Ansible: environment variables, then the first config file found, then built-in defaults.

| Setting | Config key | Environment variable | Default |
|---|---|---|---|
| Registry and path (empty means no prefix) | `registry` | `ANSIBLE_RT_REGISTRY` | `nexus.example.internal:8443/ansible` |
| Image name | `image_name` | `ANSIBLE_RT_IMAGE_NAME` | `ansible-rt` |
| Tag (pin it, never `latest`) | `tag` | `ANSIBLE_RT_TAG` | `2.21-1` |
| Full reference, overrides the three above | none | `ANSIBLE_RT_IMAGE` | none |
| Config file to use instead of the search below | none | `ANSIBLE_RT_CONFIG` | none |
| Extra `podman run` arguments, for example `"-v /srv/keys:/srv/keys:ro"` | none | `ANSIBLE_RT_EXTRA` | none |

The config file is searched in this order, and the **first one found is used** (files are not merged, as with `ansible.cfg`):

| Order | Location | Use |
|---|---|---|
| 1 | `$ANSIBLE_RT_CONFIG` | One-off or scripted use |
| 2 | `./ansible-rt.cfg` | Per project (ignored if the directory is world-writable) |
| 3 | `~/.ansible-rt.cfg` | Per user |
| 4 | `ansible-rt.cfg` next to the wrapper | Team default; for the shared installation, `/opt/ansible-rt/bin/ansible-rt.cfg` |

Notes:
- The file is **parsed, not executed**. Only `key = value` lines for the three keys above are read; comments (`#` or `;`), `[defaults]` and unknown keys are ignored.
- In transparent mode the wrapper resolves the symlink, so `~/bin/ansible` still reads the cfg next to the real script.
- `ansible-rt --show-config` prints the config file in use and the resulting image, which is the first thing to check when the wrong image runs.
- Low-side test of a local build: `ANSIBLE_RT_REGISTRY=localhost ansible-rt rt-selftest`, or set `registry = localhost` in a cfg that is not committed.

To roll back, set `tag` to the previous tag.

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Image not pulled | `image not known` (because of `--pull=never`) | `ansible-rt --show-config`, then `podman pull <image shown>`; for a local build use `registry = localhost` |
| The wrong image or tag runs | `--show-config` shows an unexpected `image:` | An environment variable (`ANSIBLE_RT_*`) or a higher-priority cfg is overriding the file you edited; the `config file:` line shows which one is used |
| `catatonit` missing | Error about the init binary | `sudo dnf install podman-catatonit` (OL8) / `catatonit` (OL9) |
| No subuid/subgid | `cannot set up namespace` / `newuidmap` errors | Ask an admin to add `/etc/subuid` and `/etc/subgid` entries |
| SSH agent not running | `Permission denied (publickey)` with a passphrase key | `eval $(ssh-agent) && ssh-add`, or use a key file |
| Container home differs from host home | ssh can't find `~/.ssh` | Check with `ansible-rt bash -c 'getent passwd $(id -u)'`; set `ansible_ssh_private_key_file` and `-o UserKnownHostsFile=` explicitly |
| `known_hosts` doesn't exist | New host keys can't be recorded | `touch ~/.ssh/known_hosts` |
| Path outside the repo | `file not found` for inventory, keys or vars | Keep it in the repo, or mount it via `ANSIBLE_RT_EXTRA` |
| `ANSIBLE_*` variable holds a host-only path | Ansible can't find a config or file | Use repo-relative paths |
| Vault password *script* | Interpreter not found inside the image | Use a plain password file, or a script whose interpreter exists in the image |
| Internal CA not trusted | TLS errors to Vault, Infoblox or vCenter | Add the CA to the host trust (`update-ca-trust`); the wrapper mounts it |
| Play targets `localhost` | Changes land in the container, not the jump host | Address the jump host by hostname over SSH |
| SELinux denial | `permission denied` on mounts or the socket | Confirm `label=disable` is present; check `ausearch -m avc` |

**4. Running it manually**

This is the exact equivalent of `ansible-rt ansible all -i inventories/prod --list-hosts`:

```bash
podman run --rm --init --userns=keep-id --network=host \
  --security-opt label=disable --pull=never -it \
  -v "$(git rev-parse --show-toplevel)":/work -w /work \
  -v "$SSH_AUTH_SOCK":/run/ssh-agent.sock -e SSH_AUTH_SOCK=/run/ssh-agent.sock \
  -v "$HOME/.ssh":"$HOME/.ssh":ro \
  -v "$HOME/.ssh/known_hosts":"$HOME/.ssh/known_hosts":rw \
  -v /etc/pki/ca-trust/extracted:/etc/pki/ca-trust/extracted:ro \
  nexus.example.internal:8443/ansible/ansible-rt:2.21-1 \
  ansible all -i inventories/prod --list-hosts
```

---

### `scripts/list-my-inventory` (inside the image)

**1. What it does**

It prints a sorted table of every host with its group, address (`ansible_host`) and connection type (`ansible_connection`, defaulting to `ssh`), built from `ansible-inventory --list` with `jq` and `column`. It also serves as the template for adding your own tools to the image.

```
GROUP     HOST         ADDRESS      CONNECTION
linux     ol9-web01    10.1.2.11    ssh
windows   win11-pc01   10.1.3.21    ssh
```

**2. How to run it**

```bash
ansible-rt list-my-inventory -i inventories/prod
ansible-rt list-my-inventory -i inventories/prod --vault-password-file .vault-pass   # vaulted vars
```

Any `ansible-inventory` option is passed through.

**3. Key failure points**

| Failure | Symptom | Fix |
|---|---|---|
| Inventory has vaulted variables | `Attempting to decrypt but no vault secrets found` | Pass a vault password file or set `ANSIBLE_VAULT_PASSWORD_FILE` |
| Inventory parse error | `ansible-inventory` error, empty table | Validate with `ansible-rt ansible-inventory -i <inv> --graph` |
| Hosts only in `all` | Listed under `ungrouped` | Expected behaviour |
| Very large inventory | Slow | Normal: it renders full hostvars; use `--limit` patterns or `--graph` |

**4. Running it manually**

```bash
ansible-rt ansible-inventory -i inventories/prod --graph          # quick tree view
ansible-rt bash -c "ansible-inventory -i inventories/prod --list | jq -r '
  ._meta.hostvars as \$hv | to_entries[]
  | select(.key != \"_meta\" and ((.value.hosts // []) | length) > 0)
  | .key as \$g | .value.hosts[]
  | [\$g, ., (\$hv[.].ansible_host // \"-\"), (\$hv[.].ansible_connection // \"ssh\")] | @tsv' | sort | column -t"
```

**Adding your own tool:** drop an executable into `scripts/`, then run `generate-context.sh` and `build-image.sh` with a new tag. It is then callable as `ansible-rt <tool>`.

---

## Common changes

| I want to… | Edit | Run |
|---|---|---|
| Add or upgrade a collection | `pkgs/requirements.yaml` | `resolve-deps` → `generate-context` → review/commit → `build-image <tag+1>` → `package-low` |
| Add a Python library | `pkgs/requirements.in` | same as above |
| Add an OS package | `pkgs/bindep.in` | same as above |
| Add a helper tool | `scripts/<tool>` | `generate-context` → commit → `build-image <tag+1>` → `package-low` |
| Change build steps | `additional_build_steps` in `execution-environment.yaml` | `generate-context` → commit → build → package |
| Security refresh | Base image digest in `execution-environment.yaml` | Full chain from `resolve-deps` |
| Upgrade ansible-core minor | `CORE` in `resolve-deps.sh` and `ansible_core` in `execution-environment.yaml` | Full chain; new tag `<minor>-1` |
| Roll back on the jump host | `tag` in `ansible-rt.cfg` | — |

See docs/design.md §7.5 for the full rules.

---

## Troubleshooting quick checks

```bash
# Which image am I running, and is it healthy?
ansible-rt --show-config; ansible-rt rt-selftest

# Identity in the container, home dir, agent keys
ansible-rt bash -c 'id; getent passwd $(id -u); ssh-add -l'

# What ssh will actually use for a host
ansible-rt ssh -G ol9-web01 | grep -Ei '^(user|identityfile|userknownhostsfile) '

# Connectivity
ansible-rt ansible linux   -i inventories/prod -m ansible.builtin.ping
ansible-rt ansible windows -i inventories/prod -m ansible.windows.win_ping

# Podman health on the jump host
podman info --format '{{.Host.OCIRuntime.Name}} {{.Store.GraphDriverName}} cgroups-{{.Host.CgroupsVersion}}'
```
