# Ansible Runtime Container (`ansible-rt`): Design

| | |
|---|---|
| **Status** | Draft 2.0: GitOps-controlled build on the low side, shared multi-user runtime on the high side |
| **Date** | December 2026 |
| **Companions** | `README.md` (operator guide by role, script reference), `docs/open-items.md` (resolutions, implementation actions, open decisions, risks) |

---

## 1. Purpose and scope

`ansible-rt` is a self-contained Ansible control runtime delivered as a Podman image. It lets the team control and upgrade its own Ansible, Python libraries and collections **without touching the system-wide Ansible and Python** on the jump host, which other projects depend on.

The design covers four things:
- how package versions in the image are controlled and updated (§7)
- how the image is resolved, generated, built and self-tested on the low side under Git control (§6, §7)
- how it crosses the air gap (§8)
- how **all users** of the jump host share one installation (§9)

Inventory management (YAML in Git) and the high-side Nexus operation (owned by the transfer team) are out of scope. High-side automation is also out of scope: adoption on the jump host is a manual administrator task.

---

## 2. Constraints

| Area | Constraint |
|---|---|
| Air gap | Low side has internet access; high side has none. Media are carried physically and handed to a separate transfer team |
| Low side | One Oracle Linux 9 build host with Podman. It is also the CI runner. Internet access to `container-registry.oracle.com`, PyPI and Ansible Galaxy |
| High side | Sonatype Nexus (transfer team). One jump host, Oracle Linux 8 today and OL9 later, used by **several users at once**. Other projects on it depend on the system Ansible and Python |
| Managed estate | OL 8/9/10 and Windows 10/11, all over SSH with key-pair authentication |
| Integrations | HashiCorp Vault, Infoblox NIOS, Microsoft AD, Podman on managed hosts, VMware vSphere |

---

## 3. Solution overview

```
LOW SIDE  (OL9 build host = CI runner, internet)
  Maintainer: branch, edit inputs only ──► merge request
     MR pipeline:  regenerate (resolve-deps.sh, generate-context.sh, bot commit if changed)
                   verify (no hand-edited generated files, no context drift)
                   build-image.sh mr-<id>  (includes rt-selftest)  →  scan-image.sh
  Review and approval ──► merge to protected main
  Release manager: protected Git tag <tag> ──► release pipeline:
                   build-image.sh <tag>  →  scan-image.sh  →  package-low.sh → staging
  Release manager: verify, sign SHA256SUMS, copy bundle to media
  Schedules:       dependency refresh MR (monthly) · re-scan of released images (weekly)
══════════════════════════════ physical media ══════════════════════════════
HIGH SIDE  (air-gapped)
  Transfer team: verify ──► push to Nexus
  Administrator: pull into the shared store /opt/ansible-rt/storage, verify IMAGE_ID,
                 set the active tag in /opt/ansible-rt/bin/ansible-rt.cfg
  Every user:    ansible-rt <command>  ──►  podman run --rm as that user
                 (own repository at /work, own keys, host network)
                     │ SSH                               │ HTTPS
                     ▼                                   ▼
        OL 8/9/10 and Windows 10/11 VMs        Vault, Infoblox, vCenter, AD
```

The image carries Python 3.12, ansible-core, collections, Python libraries and helper tools. The jump host needs only Podman, `fuse-overlayfs`, Git and Bash. Each command runs a short-lived container as the invoking user and shares the jump host's network stack, so managed VMs see no difference.

---

## 4. Key decisions

| ID | Decision | Section |
|---|---|---|
| D1 | **Hybrid build.** ansible-builder resolves dependencies and generates the build context; plain `podman build` builds from the committed context | §6 |
| D2 | **Git is the only way to change the image.** Package versions change only through a reviewed, approved merge request. Lock files and the build context are produced by the pipeline, never by hand | §7 |
| D3 | **Releases are protected Git tags.** Tag name = image tag. The release pipeline builds, self-tests, scans and packages; a person signs and carries the media | §7.3, §8 |
| D4 | **Updates are deliberate or scheduled, never implicit.** A scheduled job proposes refreshes as merge requests; nothing is merged automatically | §7.1 |
| D5 | **One shared installation per jump host.** One wrapper, one configuration, one read-only image store for all users. No per-user installation | §9 |
| D6 | **The shared store uses Podman's documented sharing mechanism**: root-owned store, `force_mask = "shared"`, `fuse-overlayfs`, and a dedicated storage configuration for ansible-rt runs that leaves the host's global Podman configuration untouched | §9.2 |
| D7 | **Controller-side work runs in the container.** Tasks that must change the jump host itself address it over SSH as a managed node | §9.6 |
| D8 | **Tags are immutable**, `latest` is never used, and the administrator keeps the current and previous tag for rollback | §5.3, §9.3 |

---

## 5. Runtime image

### 5.1 Base, Python and ansible-core

| Component | Choice | Rationale |
|---|---|---|
| Base | `container-registry.oracle.com/os/oraclelinux:9-slim`, pinned by digest | Same vendor and OS family as the hosts and the build host; supported on the OL8 jump host (§10); small (`microdnf`) |
| Python | `python3.12` from OL9 AppStream | ansible-core 2.20+ requires Python ≥ 3.12 on the controller; 2.21 supports 3.12 to 3.14 |
| ansible-core | `2.21.x` | Restores `ansible.builtin.dnf` on EL8 managed nodes (with Python ≥ 3.9 on those nodes) |

### 5.2 Contents and conventions

| Item | Content |
|---|---|
| Collections | Exactly `pkgs/requirements.lock.yaml` |
| Python libraries | Exactly `pkgs/requirements.txt` |
| OS packages | `openssh-clients`, `rsync`, `git-core`, `jq`, `util-linux`, `ca-certificates`, plus what collections declare (`pkgs/bindep.txt`) |
| Tools | `rt-selftest`, `list-my-inventory` and anything else in `scripts/` |
| Metadata | `/etc/ansible-rt/requirements.lock.yaml` (used by `rt-selftest`); OCI labels `version`, `revision`, `created` |
| Environment | `ANSIBLE_HOME=/tmp/.ansible`, `ANSIBLE_LOCAL_TEMP=/tmp/.ansible/tmp`, `XDG_CACHE_HOME=/tmp/.cache` (writable for any UID); `REQUESTS_CA_BUNDLE=/etc/pki/tls/certs/ca-bundle.crt` (so hvac and infoblox-client use the system trust store) |

The image deliberately contains **no** inventory, playbooks, secrets, SSH keys or CA certificates. Everything user-specific is supplied at run time, which is what lets one image serve every user. It is also why the store's world-readable permission model (§9.2) is acceptable.

### 5.3 Tags and labels

Tags take the form `<ansible-core major.minor>-<build>`: `2.21-1`, `2.21-2` (refresh), `2.22-1` (core upgrade). A release tag is created once, as a protected Git tag, and is never rebuilt or reused. Merge-request builds use throwaway tags (`mr-<id>-<sha>`) that never leave the build host.

---

## 6. Build: hybrid approach

### 6.1 How it works

ansible-builder's value is **dependency discovery**: collections declare their own Python and system requirements, and `ansible-builder introspect` merges them with ours. In the hybrid approach, ansible-builder is used only to *generate*; Podman *builds*.

| Step | Tool | Output |
|---|---|---|
| Resolve | `tools/resolve-deps.sh`: `ansible-galaxy` (collections and their collection dependencies), `ansible-builder introspect` (declared Python/OS deps), `uv pip compile` (pins for CPython 3.12, x86_64, `manylinux_2_28`) | Lock files in `pkgs/` |
| Generate | `tools/generate-context.sh`: `ansible-builder create` | `context/` (Containerfile + `_build/`) |
| Build | `tools/build-image.sh`: `podman build` from `context/`, then `rt-selftest` | Image `localhost/ansible-rt:<tag>` |
| Scan | `tools/scan-image.sh`: Trivy; fails on HIGH/CRITICAL findings with a fix; exceptions in a committed `.trivyignore` | Pass/fail plus report |
| Package | `transfer/package-low.sh` | Transfer bundle (§8) |

The generated `context/` is committed. Reviewers therefore see the exact Containerfile that produced each image, and ansible-builder is not needed to rebuild a commit.

### 6.2 Inputs and generated files

| File | Kind | Changed by |
|---|---|---|
| `pkgs/requirements.yaml` (collections), `pkgs/requirements.in` (Python), `pkgs/bindep.in` (OS) | Input | Maintainer, via merge request |
| `execution-environment.yaml` (base image digest, Python, build hooks), `scripts/` | Input | Maintainer, via merge request; the refresh job for the base digest |
| `.trivyignore` (accepted vulnerabilities, each with a reason and review date) | Input | Maintainer, via merge request; security approval |
| `pkgs/requirements.lock.yaml`, `pkgs/requirements.combined.txt`, `pkgs/requirements.txt`, `pkgs/bindep.txt` | Generated | Pipeline (bot commit) only |
| `context/` | Generated | Pipeline (bot commit) only |

### 6.3 Rules

- Generated files are never edited by hand. To change them, change an input; the pipeline regenerates.
- Customisations to the Containerfile go in `additional_build_steps` in `execution-environment.yaml`, never in `context/`.
- Every image maps to exactly one commit (`revision` label, `SOURCE_REVISION` in the bundle).
- Nothing is packaged without passing `rt-selftest` and the scan.

---

## 7. Package update control (GitOps)

### 7.1 Control model

Control is layered. Each layer answers a different question.

| Question | Control |
|---|---|
| **What may change?** | The inputs. A direct dependency pinned exactly (`==` in `requirements.in`, an exact version in `requirements.yaml`) is frozen. A range lets it move only within that range. Direct collections are pinned exactly; Python libraries may use ranges where moving is acceptable |
| **What is in the image?** | The lock files and `context/`. Every build uses only what is committed |
| **When does it change?** | Only when a merge request changing lock files is merged. There are three sources: a maintainer's deliberate change, the monthly refresh MR, and an urgent security MR |
| **Who approves?** | Code owners of `pkgs/`, `execution-environment.yaml` and `.trivyignore` (security sign-off for `.trivyignore`). The protected `main` branch requires an approval and a green pipeline |
| **What exactly moved?** | The MR diff of the lock files, plus `requirements.combined.txt` naming the collection that pulled each Python package in. Between releases: `git diff <prev-tag> <new-tag> -- pkgs/ context/`, plus a diff of `CONTENTS.txt` and the SBOM of the two bundles |
| **When is it shipped?** | Only when a release manager creates a protected Git tag |

**Minimal-change resolution.** For an ordinary change, only what the change requires should move. `resolve-deps.sh` compiles into the existing `pkgs/requirements.txt`, and `uv` keeps the versions already pinned there unless asked to upgrade. The monthly job needs a refresh mode that upgrades (IA-4), and the output must be byte-identical when nothing changed, so that an empty refresh produces no MR (IA-14). Direct collections are pinned, so they move only when the maintainer edits them. Transitive collections can move to the newest version their parents allow, which the lock-file diff exposes.

**OS packages** are not version-pinned. They are fixed by the base image digest and by the moment the release image is built. Because a release tag is built once and never rebuilt, the shipped image *is* the frozen record. Its SBOM and the bundle diff show what moved.

### 7.2 Repository, roles and identities

| Role | Who | Rights |
|---|---|---|
| Maintainer | Team members | Branches and merge requests; edit inputs only |
| Code owner / approver | Named team members; security for `.trivyignore` | Approve MRs touching `pkgs/`, `execution-environment.yaml`, `.trivyignore`, `scripts/` |
| Release manager | Named team members | Create protected release tags; read the staging area; hold the bundle signing key |
| Pipeline bot | Service identity of the CI runner | Push generated-file commits to MR branches (never to `main`); open refresh MRs |
| Build host administrator | Platform team | Runner account, disk, Trivy cache, Podman storage of the runner |

Nobody builds images by hand on the build host. The runner account is the only builder, so there is one Podman storage, one set of caches and one ansible-builder installation.

### 7.3 Pipelines

**Merge request pipeline** (every MR, serialised on the runner):

| Stage | What runs | Fails when |
|---|---|---|
| regenerate | If the newest maintainer commit changed `pkgs/*.yaml`/`pkgs/*.in` or the core version: `resolve-deps.sh`. If inputs, lock files, `execution-environment.yaml` or `scripts/` changed: `generate-context.sh`. If anything changed, a bot commit is pushed to the branch and this pipeline stops; the new commit starts a fresh pipeline | Resolution fails |
| verify | Generated files changed only in bot commits; `generate-context.sh` on the committed lock files produces no diff in `context/` (no drift, no hand edits) | A generated file was edited by a person, or the context drifts |
| build | `build-image.sh mr-<id>-<sha>` (includes `rt-selftest`) | Build or self-test fails |
| scan | `scan-image.sh mr-<id>-<sha>` | HIGH/CRITICAL findings with a fix, not covered by `.trivyignore` |
| report | Publishes the lock-file diff against `main` and the scan summary on the MR | — |
| cleanup | Removes the `mr-` image | — |

**Release pipeline** (protected tag on `main`):

| Stage | What runs | Fails when |
|---|---|---|
| guard | Tag format `^[0-9]+\.[0-9]+-[0-9]+$`; major.minor matches the ansible-core pin in `pkgs/requirements.txt`; tagged commit is on `main`; no bundle exists yet for the tag | Any check fails |
| build | `build-image.sh <tag>` (includes `rt-selftest`) | Build or self-test fails |
| scan | `scan-image.sh <tag>` with a fresh vulnerability database | Findings |
| package | `package-low.sh localhost/ansible-rt:<tag> <staging>` | Packaging fails |
| report | Diff against the previous release: `git diff`, `CONTENTS.txt`, SBOM package list | — |

The release manager then checks the report, signs `SHA256SUMS` with their own key (§8.2), copies the bundle to media and hands it over.

**Scheduled pipelines:**

| Schedule | What runs | Outcome |
|---|---|---|
| Dependency refresh, monthly | On a new branch: `resolve-deps.sh` in refresh mode (upgrades within ranges), base image digest updated to the current `oraclelinux:9-slim`, `generate-context.sh` | If anything changed, a refresh MR goes through the normal MR pipeline and review. Nothing merges automatically |
| Re-scan, weekly | `scan-image.sh` on the current and previous released tags with a fresh database | On failure, the team is notified and raises a refresh or security MR |
| Housekeeping, weekly | Prune dangling images, build cache and old `mr-` tags; keep the last two release images for re-scan | — |

### 7.4 Build runner

The CI runner is the OL9 build host, using a shell executor under a dedicated account with rootless Podman. Jobs are serialised (one at a time) because they share local image tags, caches and disk. The account holds only: Git credentials for the bot, an API token for opening refresh MRs, and the Trivy database cache. It holds no signing key and no high-side credentials. The staging area for bundles is owned by the runner account and readable by release managers.

---

## 8. Air-gap transfer

### 8.1 Bundle and identity

| File | Purpose |
|---|---|
| `ansible-rt-<tag>.oci.tar` | The image, self-contained |
| `IMAGE_ID` | The image's config digest. It is unchanged by save, push and pull, so it is the identity checked at every hop (build, Nexus, jump host) |
| `image-inspect.json`, `CONTENTS.txt` | Metadata; ansible version, collections and pip list, readable without loading the image |
| `source.tar.gz`, `SOURCE_REVISION` | The exact Git tree and commit, including the wrapper and the storage configurations |
| `sbom.spdx.json`, `trivy.json` | SBOM and informational scan |
| `SHA256SUMS`, `SHA256SUMS.asc` | Checksums and the release manager's signature |

Layers use Podman's default gzip compression (not `zstd:chunked`, which an older OL8 Podman may not handle). Bundles are never overwritten.

### 8.2 Signing

Bundles are **signed**. The release manager signs `SHA256SUMS` with a personal or team release key held by people, not by the runner. This keeps the signing key off the build host, and it makes the signature an explicit act of release approval. The public key is given to the transfer team once and on every rotation.

### 8.3 Interface with the transfer team

**We provide:** the signed bundle on media, the target reference `<nexus>/ansible/ansible-rt:<tag>`, the expected `IMAGE_ID`, and the public signing key.

**We need:**
- Signature and checksum verification.
- An unmodified push of the OCI archive, for example `skopeo copy oci-archive:<file> docker://<ref>`.
- Confirmation that the config digest in Nexus equals `IMAGE_ID`.
- Immutable tags.
- Pull access for the jump host administrator account.

`transfer/publish-high.sh` is our reference implementation of this step for the transfer team (README; hardening in IA-19).

**Nexus prerequisites:** a Docker *hosted* repository with an HTTPS connector, the Docker Bearer Token Realm enabled, and the Nexus CA on the jump host at `/etc/containers/certs.d/<host:port>/ca.crt`.

---

## 9. Multi-user runtime on the jump host

### 9.1 Model

The runtime is installed **once** per jump host by an administrator and used by every user. It provides only the execution environment. Playbooks, inventory, keys and secrets stay in each user's own account and repository.

| Component | Location | Owner | Purpose |
|---|---|---|---|
| Wrapper | `/opt/ansible-rt/bin/ansible-rt` | root, `0755` | One script for everyone; on every user's `PATH` via `/etc/profile.d/ansible-rt.sh` |
| Active image | `/opt/ansible-rt/bin/ansible-rt.cfg` (`registry`, `image_name`, `tag`) | root, `0644` | One line selects the tag for all users |
| Shared image store | `/opt/ansible-rt/storage` | root | One read-only copy of each released tag |
| Store configuration (administrator) | `/opt/ansible-rt/etc/storage-admin.conf` | root | Used only to pull into and remove from the shared store |
| Store configuration (users) | `/opt/ansible-rt/etc/storage-user.conf` | root, `0644` | Used by the wrapper for every user run (§9.2) |
| Per-user run state | `~/.local/share/ansible-rt/storage` | each user | Writable container layers (discarded after each run) and Podman's metadata for that user |

Users do not log in to Nexus, do not pull, and do not install anything. The only per-user prerequisites are rootless Podman basics (§9.8).

### 9.2 The shared image store: how it works

Rootless Podman normally keeps images in each user's own storage. The shared store replaces that with one root-owned copy that every user reads. Podman supports this through **additional image stores**: extra, read-only image locations that Podman treats as already present. This is why the wrapper's `--pull=never` finds the image with no pull and no login.

There are two problems with naively sharing a root-owned store with rootless users, and three settings solve them:

| Problem | Setting | Effect |
|---|---|---|
| Files inside image layers keep their original owners and modes. Many are root-owned and not world-readable, and in a rootless user namespace host root is not mapped, so users could not read them | `force_mask = "shared"` in the **administrator's** store configuration | Layer files are written readable by everyone (`0755`). Each file's real owner and mode are kept in an extended attribute (`user.containers.override_stat`) |
| Containers must still see the real owners and modes, not the mask | `mount_program = "/usr/bin/fuse-overlayfs"` in **both** configurations | `fuse-overlayfs` presents the stored real owners and modes to processes in the container, and maps IDs for the user namespace. `force_mask` requires a mount program |
| Changing the host's global `/etc/containers/storage.conf` would affect other projects' rootful Podman, and is silently ignored by any user who has their own `~/.config/containers/storage.conf` | A **dedicated** storage configuration, passed by the wrapper with `CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf` | ansible-rt runs always use the same settings for every user. The host's global configuration, other projects and users' own Podman use are untouched |

The two configurations:

```toml
# /opt/ansible-rt/etc/storage-admin.conf  (administrator: populate and prune the store)
[storage]
driver   = "overlay"
graphroot = "/opt/ansible-rt/storage"
runroot   = "/run/ansible-rt-store"

[storage.options.overlay]
mount_program = "/usr/bin/fuse-overlayfs"
force_mask    = "shared"
```

```toml
# /opt/ansible-rt/etc/storage-user.conf  (every user, via the wrapper)
[storage]
driver    = "overlay"
graphroot = "$HOME/.local/share/ansible-rt/storage"
runroot   = "$XDG_RUNTIME_DIR/ansible-rt/storage"

[storage.options]
additionalimagestores = ["/opt/ansible-rt/storage"]

[storage.options.overlay]
mount_program = "/usr/bin/fuse-overlayfs"
```

The per-user `graphroot` is deliberately separate from the user's default Podman storage, so ansible-rt never conflicts with whatever else a user runs with Podman. It holds only short-lived writable layers and Podman's metadata. With `fuse-overlayfs` mapping IDs on the fly, no per-user copy of the image is expected; the acceptance test confirms this (README, Shared installation). If home directories are on NFS, point `graphroot` at a local path instead (open-items.md, IA-9).

**Consequence of `force_mask`.** Every file inside the image is readable by every user of the jump host. That is acceptable only because the image contains no secrets (§5.2), and it must stay that way: never bake credentials or keys into the image. `force_mask` is marked experimental in containers/storage, which is why it has an acceptance test and a recorded fallback (open-items.md).

### 9.3 The shared image store: how it is managed

Only the administrator writes to the store, always with `storage-admin.conf`. Users only read it.

| Operation | How | Effect on users |
|---|---|---|
| Add a release | `sudo env CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-admin.conf podman pull <ref>`; then verify `IMAGE_ID`; then run `rt-selftest` **as an ordinary user** with `ANSIBLE_RT_TAG=<tag>` | None. Additive; the active tag is unchanged |
| Pilot a release | Selected users run with `ANSIBLE_RT_TAG=<new tag>` in their own shell | Only those users |
| Activate | Change `tag` in `/opt/ansible-rt/bin/ansible-rt.cfg` | Every user's **next** command; running commands finish on the old tag |
| Roll back | Set `tag` back to the previous value | Next command |
| Retain | Keep the **active** and the **previous** tag at all times | Rollback is always one line |
| Remove | Only tags older than the previous one, in an announced window: `podman rmi` with `storage-admin.conf` | A container still running on a removed tag would lose its layers. Never remove the active or previous tag |
| Capacity | About 1 GB per tag; plan for three tags plus headroom in `/opt` | — |
| Backup | None needed. Every tag can be re-pulled from Nexus | — |
| Rebuild the store | Stop announcing runs, remove `/opt/ansible-rt/storage`, re-pull the active and previous tags (for example after the OL9 upgrade) | Brief outage |

Locking is handled by Podman. A pull takes a short write lock on the store while user runs take read locks, so a run that starts during a pull may wait briefly but never sees a partial image.

### 9.4 How a user's command runs

For `ansible-rt ansible-playbook -i inventories/prod site.yaml`, run from inside the user's own Git checkout:

| Step | What the wrapper does |
|---|---|
| Select the image | `<registry>/<image_name>:<tag>` from `ANSIBLE_RT_*` environment variables (pilots only), else `/opt/ansible-rt/bin/ansible-rt.cfg` |
| Select storage | `CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf` |
| Mount the code | The Git root of the current directory at `/work`, starting in the same relative folder; outside a repository, only the current directory |
| Add identity | `--userns=keep-id` (the user's own UID); ssh-agent socket; `~/.ssh` read-only with `known_hosts` writable; host trust store read-only; vault password file and `~/.vault-token` read-only; `ANSIBLE_*` and `VAULT_*` passed through |
| Network | `--network=host`: the jump host's own IP, DNS and routes |
| Run | `podman run --rm --init --pull=never --security-opt label=disable …`; the container is removed when the command ends |

Files written under `/work` persist in the user's repository and stay owned by that user. Everything else written in the container is discarded.

### 9.5 Isolation and concurrency

| Area | Behaviour |
|---|---|
| Between users | Each run is the invoking user's own rootless container in their own user namespace and storage. Podman can mount only what that user can already read, so one user's container never sees another user's repository, keys or secrets |
| Concurrent runs | No coordination needed. Containers are unnamed and independent; scratch state (facts, caches, SSH control sockets) lives inside each container |
| Shared store | Read-only to users; concurrent reads are the normal case |
| Not isolated | Files in a checkout two runs both write (give each user their own checkout), and CPU and memory: no limits are set, so the team agrees a `forks` guideline. If needed, the administrator limits per-user resources with systemd user slices |

### 9.6 Controller-side tasks (resolution of OI-1)

Lookups, filters and inventory plugins (for example the `community.hashi_vault` and Infoblox lookups) **always** run in the Ansible process, which is the container. They cannot be delegated anywhere else. Keeping the matching modules (`delegate_to: localhost`) in the container too means one environment, one lock file and one self-test.

The container already *is* the jump host on the network: same source IP, DNS, routes, firewall path and TLS trust. What it does not share is the host's filesystem, CLIs, sudo, services and hostname.

| A task with `localhost` / `delegate_to: localhost` that… | Runs |
|---|---|
| Only calls an API (Vault, Infoblox, vCenter, AD, REST) | In the container (standard) |
| Writes files that must persist | In the container, writing under the repository (`/work`, for example `{{ playbook_dir }}/artifacts/`, ignored by Git). For a team location, the administrator provides a group-writable path and users mount it with `ANSIBLE_RT_EXTRA` |
| Calls a CLI | In the container, after the CLI is added to the image through an MR |
| Uses `become`, or changes the jump host's own packages, files or services | **On the jump host over SSH**, as an ordinary managed node: a `jumphost` inventory entry and `delegate_to: jumphost`. It needs only a supported Python on the jump host (≥ 3.9, installed alongside the system Python), no API libraries |

Redirecting `localhost` itself to the jump host is **not** used. It would place `localhost` in the `all` group and split API work across two environments.

Every repository is checked once before it moves to ansible-rt (README, "Onboarding a repository").

### 9.7 Behaviour differences from a host-installed Ansible

| Area | Difference | Action |
|---|---|---|
| `localhost` | Is the container | §9.6 |
| Visible files | Only the repository plus explicit mounts | Keep inputs in the repository, or `ANSIBLE_RT_EXTRA="-v /path:/path:ro"` |
| Paths in `ANSIBLE_*` variables | Resolved inside the container | Use repository-relative paths |
| Vault password scripts | Run inside the container | Use a plain password file, or an interpreter present in the image |
| `known_hosts` | Must exist to be mountable writable | `touch ~/.ssh/known_hosts` once per user |
| SSH ControlPersist | Not kept between runs | None |

### 9.8 User onboarding

Each user needs, once:
- entries in `/etc/subuid` and `/etc/subgid`. Local users usually receive them at creation; **domain (sssd) users do not**, so the administrator adds non-overlapping ranges.
- a real login session (`XDG_RUNTIME_DIR` set). Running as another user through `su` or `sudo -u` is not supported for rootless Podman.
- `~/.ssh/known_hosts` present.

No Nexus login, pull or installation is needed.

---

## 10. Platform compatibility

| Topic | Position |
|---|---|
| OL9 image on the OL8 jump host | Supported by Red Hat's container compatibility matrix as "workload specific" (host and image majors differ): the container must be unprivileged and must not depend on kernel-version-specific interfaces. This runtime is rootless and runs only Python, an SSH client and HTTPS calls |
| Jump host packages | Podman from the latest `container-tools` stream on the mirror; `fuse-overlayfs`; `podman-catatonit` (OL8) / `catatonit` (OL9) for `--init`; `tools/bastion-check.sh` reports the versions (shared-store prerequisites added by IA-18) |
| OL8 vs OL9 Podman defaults | runc/CNI/cgroups v1 vs crun/Netavark/cgroups v2; irrelevant here (host network, no limits) |
| Jump host upgrade to OL9 | Image, wrapper and configurations unchanged. Rebuild the shared store (§9.3) and re-run the acceptance test |
| Build host | OL9 building an OL9 image: fully compatible. A low-side OL8 test VM can load a bundle (`podman load`) to reproduce the high-side combination before handover |

---

## 11. Managed node prerequisites

These are owned by the estate owners. ansible-rt depends on them.

| Platform | Requirement |
|---|---|
| OL8 | Python ≥ 3.9 from AppStream and `ansible_python_interpreter` set (the 3.6 platform Python is unsupported); with 2.21, `dnf` works again |
| OL9, OL10 | Default Python (3.9, 3.12) is sufficient |
| Windows 10/11 | OpenSSH, `ansible_shell_type: powershell`. Windows 10 must be LTSC or ESU (22H2 left general servicing in October 2025). Use `win_shell`/`win_powershell` rather than `raw` (changed in 2.18). Key-based logons cannot delegate credentials (double hop) |

---

## 12. Security

| Concern | Control |
|---|---|
| Change control | Inputs change only via approved MR; generated files only via the bot; protected `main` and protected release tags |
| Supply chain | Exact collection pins, pinned Python tree, base image by digest; every image traceable to one commit |
| Vulnerabilities | Scan gates every MR and every release; weekly re-scan of released tags; accepted risks only in a reviewed `.trivyignore` |
| Transfer | Signed checksums (key held by people), `IMAGE_ID` checked at every hop |
| Secrets | Never in the image (required by the shared store's permission model); supplied per run, read-only, from the user's own account |
| Privilege | Rootless and unprivileged; no added capabilities. `label=disable` is needed for the ssh-agent socket (accepted trade-off) |
| Shared store | Root-owned; users have read access only; only the administrator configuration can write; the global Podman configuration is untouched |
| Drift | `--pull=never`, immutable tags, active tag set in one root-owned file |

---

## 13. Responsibilities

| Activity | Owner |
|---|---|
| Input changes, reviews, refresh MRs | Maintainers and code owners |
| Release tags, release review, signing, media | Release managers |
| Runner account, build host capacity | Build host administrator |
| Transport, verification, Nexus push | Transfer team |
| Shared installation, store lifecycle, tag activation and rollback, user onboarding | Jump host administrator |
| Daily use, repository onboarding check | Users |
| Managed node prerequisites | Estate owners |

---

## 14. References

- Red Hat Enterprise Linux Container Compatibility Matrix: https://access.redhat.com/support/policy/rhel-container-compatibility
- containers-storage.conf(5) (`additionalimagestores`, `force_mask`, `mount_program`): https://github.com/containers/storage/blob/main/docs/containers-storage.conf.5.md
- Oracle Linux Podman User's Guide, storage: https://docs.oracle.com/en/operating-systems/oracle-linux/podman/storage.html
- Ansible releases and maintenance: https://docs.ansible.com/projects/ansible/latest/reference_appendices/release_and_maintenance.html
- ansible-core 2.21 and EL8 targets: https://forum.ansible.com/t/cfgmgmtcamp-2026-discussion-1-12-supported-python-versions-or-supporting-older-operating-systems/45288
- Windows SSH: https://docs.ansible.com/projects/ansible-core/devel/os_guide/windows_ssh.html
- ansible-builder: https://ansible.readthedocs.io/projects/builder/en/latest/
