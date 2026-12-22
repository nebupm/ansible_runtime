# Ansible Runtime Container (`ansible-rt`): Design

| | |
|---|---|
| **Status** | Draft 1.0: manual operation |
| **Date** | December 2026 |
| **Scope** | Build, transfer and use of a containerised Ansible control runtime across an air gap |
| **Companion** | `README.md` (operator guide for every script and release scenario), `open-items.md` (future work, risks and open decisions) |

---

## 1. Purpose and scope

This document describes how the team builds, packages, transfers and runs a self-contained Ansible control runtime as a Podman container image. The aim is to let the team upgrade the Ansible version used for its own automation **without touching the system-wide Ansible and Python installation** on the jump host, which other projects depend on.

**In scope:** image content and dependency management, the build approach, packaging for the air gap, the interface with the team that moves media to the high side, runtime use on the jump host (including availability to all users), the three release scenarios, and platform compatibility.

Future work (GitOps automation), risks and open decisions are tracked in `open-items.md`.

At this stage the whole process is **manual**. Each step is a script that a person runs and whose output a person reviews. `README.md` documents every script's purpose, usage, failure points and manual equivalent.

---

## 2. Background and constraints

| Area | Constraint |
|---|---|
| Network separation | Air gap between low side (internet access) and high side (none). Artefacts cross on external media, carried physically and handed to a separate team. |
| Low-side build host | Oracle Linux 9 with Podman. Has internet access to `container-registry.oracle.com`, PyPI and Ansible Galaxy. |
| High-side registry | Sonatype Nexus, operated by another team. |
| High-side jump host | Oracle Linux 8 today, with an upgrade to Oracle Linux 9 planned. Hosts other projects that depend on the system-wide Ansible and Python, which must not change. All managed VMs are reachable from it. |
| Managed Windows estate | Windows 10/11, managed over **OpenSSH** with key-pair authentication. |
| Managed Linux estate | Oracle Linux 8, 9 and 10, managed over SSH with key-pair authentication. |
| Integrations | HashiCorp Vault, Infoblox NIOS, Microsoft Active Directory, Podman on managed hosts, VMware vSphere. |
| Inventory | YAML in Git (decided). |

---

## 3. Goals and non-goals

| ID | Goal |
|---|---|
| G1 | Isolate the team's Ansible runtime completely from system packages on the jump host. |
| G2 | Reproducible builds: the same Git commit produces a functionally identical image. |
| G3 | Every artefact crossing the air gap is reviewable and verifiable, with a provable identity. |
| G4 | Familiar CLI: `ansible`, `ansible-playbook`, `ansible-lint` and custom tools are invoked much as they are today. |
| G5 | Simple, low-risk upgrade and rollback. |
| G6 | No change needed to the image or the process when the jump host moves from OL8 to OL9. |
| G7 | One installation serves every user on the jump host. Users keep their playbooks and inventory in their own repositories and supply them on the command line (§10.7). |

**Non-goals:** AWX/AAP adoption, `ansible-navigator`, dynamic inventory, operation of the high-side registry, CI/CD or GitOps automation.

---

## 4. Solution overview

```
LOW SIDE  (OL9 build host, internet)
  pkgs/requirements.yaml / pkgs/requirements.in / pkgs/bindep.in    hand-maintained
        │  tools/resolve-deps.sh  (ansible-galaxy + ansible-builder introspect + uv)
        ▼
  pkgs/requirements.lock.yaml / pkgs/requirements.txt / pkgs/bindep.txt    generated, committed
        │  tools/generate-context.sh  (ansible-builder create)
        ▼
  context/  (Containerfile + _build/)                          generated, committed, reviewed
        │  tools/build-image.sh <tag>  (podman build + rt-selftest)
        ▼
  localhost/ansible-rt:<tag>
        │  tools/scan-image.sh <tag>  (Trivy vulnerability check; must pass before packaging)
        │  transfer/package-low.sh
        ▼
  transfer bundle  (OCI archive, IMAGE_ID, SBOM, scan, source, SHA256SUMS[.asc])
═══════════════════════════════ physical media ════════════════════════════════
HIGH SIDE  (air-gapped)
  Transfer team: verify checksums/signature ──► push to Nexus (Docker hosted repo)
        │  podman pull
        ▼
  Jump host (OL8 → OL9)    bin/ansible-rt ──► podman run --rm  (host network)
        │  OpenSSH, key auth                       │  HTTPS
        ▼                                          ▼
  OL 8/9/10 VMs, Windows 10/11 VMs           Vault, Infoblox, vCenter, AD
```

The image carries its own Python 3.12, ansible-core, collections, Python libraries and helper tools. The jump host needs only Podman, Git and Bash. Every invocation runs a short-lived container that shares the jump host's network stack, so from the managed VMs' point of view nothing changes.

---

## 5. Runtime image design

### 5.1 Base image

`container-registry.oracle.com/os/oraclelinux:9-slim`, pinned by digest for release builds. The reasons for this choice:
- It is the same vendor and OS family as the hosts.
- It matches the OL9 build host.
- It is supported on the OL8 jump host (§11).
- The `slim` variant ships `microdnf` and keeps the image small.

### 5.2 Python and Ansible versions

| Component | Choice | Rationale |
|---|---|---|
| Python | `python3.12` from OL9 AppStream | ansible-core 2.20 and later require Python ≥ 3.12 on the controller. 2.21 supports 3.12 to 3.14. |
| ansible-core | `2.21.x` | 2.21 restores `ansible.builtin.dnf` on EL8 managed nodes (broken in 2.17 to 2.20), provided Python ≥ 3.9 is installed on those nodes (§12). |

### 5.3 Image contents

| Layer | Content |
|---|---|
| OS | OL9 slim, `openssh-clients`, `rsync`, `git-core`, `jq`, `util-linux`, `ca-certificates` (plus anything collections declare in bindep) |
| Interpreter | `/usr/bin/python3.12` |
| Ansible | ansible-core 2.21.x, ansible-runner, ansible-lint |
| Collections | Exactly the set in `pkgs/requirements.lock.yaml` (§8) |
| Python libraries | Exactly the set in `pkgs/requirements.txt` (§8) |
| Helper tools | `/usr/local/bin/rt-selftest`, `/usr/local/bin/list-my-inventory`, plus any future tools added to `scripts/` |
| Metadata | `/etc/ansible-rt/requirements.lock.yaml`, used by the self-test. OCI labels for title, version, Git revision and build time. |

### 5.4 Runtime conventions baked into the image

| Variable | Value | Why |
|---|---|---|
| `ANSIBLE_HOME` | `/tmp/.ansible` | Writable for any UID. The container runs as the invoking user (`--userns=keep-id`), whose home is not writable inside. |
| `ANSIBLE_LOCAL_TEMP` | `/tmp/.ansible/tmp` | Same reason. |
| `XDG_CACHE_HOME` | `/tmp/.cache` | ansible-lint cache. |
| `REQUESTS_CA_BUNDLE` | `/etc/pki/tls/certs/ca-bundle.crt` | `requests`-based libraries (hvac, infoblox-client) otherwise use certifi's bundled CA list and reject internal certificates. |

**Deliberately not in the image:** inventory, playbooks, secrets, SSH keys, vault passwords and internal CA certificates. All of these are supplied at runtime from the jump host (§10). As a result, the image is the same for every environment, and rotating a key or CA never requires a rebuild.

### 5.5 Naming, tagging and labels

The image name is `ansible-rt`, and tags take the form `<ansible-core major.minor>-<build>`:

| Tag | Meaning |
|---|---|
| `2.21-1` | First build on ansible-core 2.21 |
| `2.21-2` | Same core minor; collections, libraries or base image refreshed |
| `2.22-1` | ansible-core minor upgrade |

Tags are **immutable** once shipped, and `latest` is never used. `tools/build-image.sh` refuses to overwrite an existing tag and stamps these labels: `org.opencontainers.image.version`, `.revision` (Git commit) and `.created`.

---

## 6. Build approaches considered

### 6.1 ansible-builder

`ansible-builder` is a Python tool that turns a declarative definition (`execution-environment.yaml`, schema v3) into a container build. Its key capability is **dependency discovery**. Collections declare their own Python requirements (`pkgs/requirements.txt`) and system packages (`pkgs/bindep.txt`). ansible-builder's `introspect` step finds these across every installed collection and merges them with the user's own lists.

It works in two phases. `ansible-builder create` only renders a build context: a generated multi-stage `Containerfile` plus a `_build/` directory holding the requirement files and helper scripts. `ansible-builder build` runs `create` and then invokes Podman.

The generated Containerfile has four stages:

| Stage | Purpose |
|---|---|
| base | Base image plus the Python interpreter |
| galaxy | Installs the collections |
| builder | Has compilers; introspects collection dependencies and builds Python wheels |
| final | Copies in only the installed results. Packages marked `[compile]` in bindep never reach the final image. |

Customisation is done through hooks: `additional_build_steps` (`prepend_base`, `append_final`, and so on) and `additional_build_files`.

**Strengths:** automatic, collection-aware dependency resolution; an image layout compatible with AAP and `ansible-navigator` if those are adopted later; a standard, documented format.

**Weaknesses:** an extra tool in the build path. The real Containerfile is hidden behind a YAML abstraction unless deliberately exposed. Its output can change between ansible-builder versions.

### 6.2 Hybrid (selected)

ansible-builder is used as a **dependency resolver and Containerfile generator**, never as the build tool:
- `ansible-builder introspect` resolves collection-declared dependencies into committed lock files.
- `ansible-builder create` renders a plain build context, which is **committed to Git and reviewed** like code.
- The image is built from that committed context with **plain `podman build`**.

### 6.3 Comparison

| Criterion | ansible-builder (`build`) | **Hybrid** |
|---|---|---|
| Collection dependency discovery | Automatic | **Automatic** |
| Exact build instructions visible in Git | No (generated at build time) | **Yes (committed `context/`)** |
| Tooling required at build time | ansible-builder + Podman | **Podman** |
| Reviewable diff on every change | Partial (inputs only) | **Yes (inputs, locks and Containerfile)** |
| Protection against generator-version drift | No | **Yes (output diff is reviewed)** |
| AAP / navigator compatible image | Yes | **Yes** |
| Evidence for air-gap reviewers | Weak | **Strong** |

### 6.4 Decision

**The hybrid approach is adopted.** It keeps ansible-builder's automatic dependency resolution, which is the hardest part to get right by hand. It also gives reviewers the exact Containerfile that produced the image, and it removes ansible-builder from the build step. The Containerfile is always the generated `context/Containerfile`; there is no hand-written alternative. If ansible-builder is unavailable, the committed `context/` can still be built with Podman, but dependencies and the context cannot be regenerated until it is restored.

---

## 7. Hybrid approach in detail

### 7.1 Principles

| ID | Principle |
|---|---|
| P1 | **Inputs are hand-maintained; outputs are generated.** A generated file is never edited by hand. To change it, change an input and regenerate. |
| P2 | **Everything that determines the image is in Git:** inputs, lock files and the generated `context/`. |
| P3 | **ansible-builder generates; Podman builds.** The build step depends only on the committed context. |
| P4 | **One change, one commit, one tag.** Every shipped image maps to exactly one Git commit (enforced by the `revision` label and `SOURCE_REVISION` in the bundle). |
| P5 | **Nothing leaves the low side without passing `rt-selftest` and the Trivy scan (Phase 5a).** The release procedure enforces this; `package-low.sh` does not check the scan result. |

### 7.2 File roles

| File | Kind | Produced by | Consumed by |
|---|---|---|---|
| `pkgs/requirements.yaml` | Hand-maintained | Team | `resolve-deps.sh` |
| `pkgs/requirements.in` | Hand-maintained | Team | `resolve-deps.sh` |
| `pkgs/bindep.in` | Hand-maintained | Team | `resolve-deps.sh` |
| `execution-environment.yaml` | Hand-maintained | Team | `generate-context.sh` |
| `scripts/*` | Hand-maintained | Team | `generate-context.sh` (copied into `context/_build/scripts`) |
| `pkgs/requirements.lock.yaml` | Generated | `resolve-deps.sh` | `generate-context.sh`; baked into image for `rt-selftest` |
| `pkgs/requirements.combined.txt` | Generated | `resolve-deps.sh` | Review only (provenance: which collection asked for what) |
| `pkgs/requirements.txt` | Generated | `resolve-deps.sh` | `generate-context.sh` |
| `pkgs/bindep.txt` | Generated | `resolve-deps.sh` | `generate-context.sh` |
| `context/` | Generated | `generate-context.sh` | `build-image.sh` |

### 7.3 Tool responsibilities

| Tool | Responsibility | Where |
|---|---|---|
| `ansible-galaxy` | Resolve collections, including collection-to-collection dependencies | Low side, `resolve-deps.sh` |
| `ansible-builder introspect` | Collect the Python and system dependencies each collection declares, merged with ours | Low side, `resolve-deps.sh` |
| `uv pip compile` | Pin the full Python dependency tree for CPython 3.12 on x86_64 glibc | Low side, `resolve-deps.sh` |
| `ansible-builder create` | Render the build context | Low side, `generate-context.sh` |
| `podman build` | Build the image from the committed context | Low side, `build-image.sh` |
| `trivy image` | Independent vulnerability check of the built image | Low side, `scan-image.sh` |
| `rt-selftest` | Prove image completeness | Inside the image, on both sides |
| `podman save` / `sha256sum` / `gpg` | Package and seal the transfer bundle | Low side, `package-low.sh` |
| `bin/ansible-rt` | Run tools from the image on the jump host | High side |

### 7.4 End-to-end procedure

The low-side commands below are run from the repository root on the OL9 build host.

**Phase 0: Discovery (one-off, on the current high-side jump host).** Establish what the existing automation actually uses:

```bash
tools/discover-usage.sh          # writes ./discovery/
```

The results feed Phase 1. Review `discovery/collections-used.txt` and `discovery/pip-freeze.txt`. The discovery output is a short text report and can be transcribed or carried across under normal transfer rules.

**Phase 1: Declare.** Edit only the hand-maintained inputs: `pkgs/requirements.yaml` (collections), `pkgs/requirements.in` (direct Python needs), `pkgs/bindep.in` (OS packages), and `execution-environment.yaml` (base image, Python, build hooks) when needed.

**Phase 2: Resolve and lock.**

```bash
tools/resolve-deps.sh
```

This writes `pkgs/requirements.lock.yaml`, `pkgs/requirements.combined.txt`, `pkgs/requirements.txt` and `pkgs/bindep.txt`.

**Phase 3: Generate the context.**

```bash
tools/generate-context.sh        # rm -rf context; ansible-builder create
```

**Phase 4: Review and commit.** Review the full diff before committing:

```bash
git diff -- pkgs/requirements.lock.yaml pkgs/requirements.txt pkgs/bindep.txt context/
```

| Check | Look for |
|---|---|
| `pkgs/requirements.lock.yaml` | Expected collections only, sensible version movements |
| `pkgs/requirements.combined.txt` | New Python packages and the collection that introduced each one |
| `pkgs/requirements.txt` | Major-version jumps, unexpected new packages |
| `pkgs/bindep.txt` | New OS packages |
| `context/Containerfile` | Changes not explained by the inputs, which would indicate generator drift |
| `context/BUILDER_VERSION` | Any change of ansible-builder version |

Then commit:

```bash
git add -A && git commit -m "ansible-rt 2.21-2: <reason>"
```

**Phase 5: Build and self-test.**

```bash
tools/build-image.sh 2.21-2      # refuses a dirty tree or an existing tag; runs rt-selftest
```

**Phase 5a: Vulnerability scan.** An independent check after the build. It is a separate script, `build-image.sh` does not call it, and it never changes or deletes the image:

```bash
tools/scan-image.sh 2.21-2       # exit 0 pass, 1 findings, 2 the scan could not run
```

| Aspect | Decision |
|---|---|
| Policy | Fails on HIGH and CRITICAL findings **that have a fix available**. Findings with no fix are ignored, because they cannot be acted on. `SEVERITY` and `IGNORE_UNFIXED` override this |
| Accepted risks | A CVE that cannot be fixed and has been judged acceptable goes in `.trivyignore` at the repository root with a reason and a review date. It is committed, so the exception is reviewed like any other change |
| A scan error | Exit 2, never a pass. The pass or fail decision is made from the JSON report, not from Trivy's exit code |
| Reports | Written outside the repository (`~/.local/state/ansible-rt/scans/`), so they never make the Git tree dirty and block the next `build-image.sh` |
| Failure response | Do not package. Update the inputs or refresh the base image digest and rebuild with a new tag (tags are immutable), or record an accepted risk |
| Relation to the bundle | `package-low.sh` still runs its own optional Trivy scan (`trivy.json`, §9.1) for the reviewers. That scan is informational and does not stop packaging, and it uses Trivy's defaults, so its counts differ from Phase 5a |
| Result over time | A scan reflects the vulnerability database on the day it runs. A new CVE can fail an unchanged image, so re-scan before each release |


**Phase 6: Functional test (recommended).** Using a copy of the playbooks and roles (no inventory secrets) on the low side:

```bash
export ANSIBLE_RT_REGISTRY=localhost ANSIBLE_RT_TAG=2.21-2     # the local build, see §10.2
ansible-rt ansible-playbook --syntax-check site.yaml
ansible-rt ansible-lint
```

If an OL8 VM is available on the low side, pull and self-test the image there too. That reproduces the high-side host combination (§11).

**Phase 7: Package.**

```bash
transfer/package-low.sh localhost/ansible-rt:2.21-2 /media/transfer
```

**Phase 8: Handover.** Hand the media to the transfer team together with the target reference, for example `nexus.example.internal:8443/ansible/ansible-rt:2.21-2`. Their verification and push are covered in §9.3. `transfer/publish-high.sh` is the reference script for that verify-and-push step.

**Phase 9: Adopt on the jump host.** Pull the image and confirm its identity, then switch to it:

```bash
podman pull nexus.example.internal:8443/ansible/ansible-rt:2.21-2
podman image inspect --format '{{.Id}}' nexus.example.internal:8443/ansible/ansible-rt:2.21-2
#   must equal IMAGE_ID from the bundle
podman run --rm --pull=never nexus.example.internal:8443/ansible/ansible-rt:2.21-2 rt-selftest
# switch: change tag in ansible-rt.cfg (shared: /opt/ansible-rt/bin/ansible-rt.cfg)
```

**Phase 10: Rollback.** Set `tag` in `ansible-rt.cfg` back to the previous tag, which remains in Nexus and in local storage. Nothing else changes.

### 7.5 Change scenarios

| Change | Edit | Then run | Tag |
|---|---|---|---|
| Add or upgrade a collection | `pkgs/requirements.yaml` | Phases 2 to 9 | `-N+1` |
| Add a Python library | `pkgs/requirements.in` | Phases 2 to 9 | `-N+1` |
| Add an OS package | `pkgs/bindep.in` | Phases 2 to 9 | `-N+1` |
| Add or modify a helper tool | `scripts/<tool>` | Phases 3 to 9 (scripts are copied into `context/_build`) | `-N+1` |
| Custom build step | `additional_build_steps` in `execution-environment.yaml` | Phases 3 to 9 | `-N+1` |
| Security refresh, no input change | Update the base image digest in `execution-environment.yaml` | Phases 2 to 9 (re-resolve picks up newer releases within the allowed ranges) | `-N+1` |
| ansible-core minor upgrade | `CORE` spec in `resolve-deps.sh` and `ansible_core` in `execution-environment.yaml`, after reading the porting guide | Phases 2 to 9 | `<new>-1` |
| ansible-builder upgrade | `BUILDER_SPEC` in `generate-context.sh` | Phases 3 to 9; review the `context/Containerfile` diff carefully | `-N+1` |

### 7.6 Rules

- **Never hand-edit `context/`.** `generate-context.sh` deletes and regenerates it, so manual edits are lost by design. Put customisations in `execution-environment.yaml`.
- Never ship a build from a dirty tree. `build-image.sh` enforces this unless `ALLOW_DIRTY=1` is set, which is for throwaway builds only.
- Never reuse a shipped tag.
- Commit generated files in the same commit as the input change that caused them.

### 7.7 Full re-create (clean slate)

Use this when the build state cannot be trusted or must be proven from nothing: a suspected corrupt lock or context, a move to a new build host, a long gap since the last build, or an ansible-builder upgrade that produced unexplained drift. It is the same pipeline as the first release (Phases 2 to 9), preceded by a cleanup.

| Rule | Reason |
|---|---|
| Delete only **generated** files and local build state. Never delete the hand-maintained inputs (`pkgs/requirements.yaml`, `pkgs/requirements.in`, `pkgs/bindep.in`, `execution-environment.yaml`, `scripts/`, `tools/`, `transfer/`, `bin/`, `docs/`). | Inputs are the only thing that cannot be regenerated (P1). |
| The rebuilt image gets a **new tag** (`-N+1`, or `<new>-1` for a core upgrade). | Re-resolving can move versions inside the allowed ranges, so the content differs. A shipped tag is immutable (§5.5). |
| Keep the previous shipped tag on the jump host until the new one is verified. | It is the rollback target (Phase 10). |
| Never delete anything in Nexus. | Nexus is operated by the transfer team (§9.3). |

What is cleaned:

| Category | Items |
|---|---|
| Generated files | `pkgs/requirements.lock.yaml`, `pkgs/requirements.combined.txt`, `pkgs/requirements.txt`, `pkgs/bindep.txt`, `context/` (regenerated by `generate-context.sh`) |
| Data | `discovery/` output, bundles that were never handed over (including any partial bundle, which `package-low.sh` refuses to overwrite), the ansible-builder venv, pip, uv and Trivy caches, old scan reports (`~/.local/state/ansible-rt/scans`) |
| Images | Local `localhost/ansible-rt` tags that were never shipped, dangling images and build cache, optionally the base image to force a fresh pull |
| High side (after verification only) | Old tags in per-user storage and in the shared store (§10.7), old wrapper installs and `ansible-rt.cfg` or `ANSIBLE_RT_*` settings |

The exact commands are in `README.md`, Scenario 3.

---

## 8. Dependency management

### 8.1 The three lists

The image is defined by three dependency lists: **collections**, **controller-side Python packages** and **OS packages**. For each one, the team maintains only the *direct* needs (`pkgs/requirements.yaml`, `pkgs/requirements.in`, `pkgs/bindep.in`). Transitive dependencies are resolved by tooling and committed as lock files (§7.2).

### 8.2 Mapping the estate to collections

| Area | Collection(s) | Executes on | Controller Python deps |
|---|---|---|---|
| OL 8/9/10 | `ansible.posix`, `community.general`, `ansible.utils` | Target (mostly) | `netaddr` (ipaddr filters), `jmespath` (`json_query`) |
| Windows 10/11 | `ansible.windows`, `community.windows` | Target (PowerShell) | None over SSH |
| Microsoft AD | `microsoft.ad` | A Windows host (DC or domain member) | None for modules. `sansldap`, `pyspnego`, `dnspython`, `dpapi-ng` only for the LDAP inventory/lookups, which are not currently used |
| HashiCorp Vault | `community.hashi_vault` | **Controller** | `hvac` |
| Infoblox NIOS | `infoblox.nios_modules` | **Controller** | `infoblox-client` |
| Podman on hosts | `containers.podman` | Target | None |
| VMware vSphere | `vmware.vmware` (+ `community.vmware` for modules not yet migrated) | **Controller** | Declared by the collections; resolved by introspection |

### 8.3 Why "executes on" matters

Target-side collections need nothing in the image beyond the collection itself. Controller-side collections run **inside the container**. They therefore need their Python libraries in the image, plus network reachability and TLS trust from the container (§10.4).

### 8.4 Locking

**Collections** are pinned to exact versions in `pkgs/requirements.lock.yaml`, including transitive collection dependencies.

**Python packages** are pinned by `uv pip compile` for CPython 3.12 on x86_64 glibc (`x86_64-manylinux_2_28`, compatible with OL9's glibc). This produces `pkgs/requirements.txt` (pins only, consumed by ansible-builder).

**OS packages** are not version-pinned: the base image digest and OL9 repositories at build time determine them. They are recorded per build in the SBOM and in `CONTENTS.txt` in the bundle.

### 8.5 Limits of introspection

Introspection only knows what collections *declare*. For each module, lookup or inventory plugin in regular use, check the requirements section of `ansible-doc -t <type> <fqcn>` and add anything undeclared to `pkgs/requirements.in`.

The VMware collections are in transition. Modules are moving from `community.vmware` to `vmware.vmware`, and recent `community.vmware` releases replaced the pyvmomi/vSphere SDK dependencies with `vcf-sdk`. That is exactly why VMware's Python dependencies are left to introspection rather than hard-coded.

### 8.6 Discovery

`tools/discover-usage.sh` reports what the existing automation references by fully qualified name, filtered against installed collections. Its known blind spot is legacy short module names (for example `win_copy:`), which are caught later by `--syntax-check` and `ansible-lint` against the new image (Phase 6).

---

## 9. Air-gap transfer

### 9.1 Bundle contents

| File | Purpose |
|---|---|
| `ansible-rt-<tag>.oci.tar` | The image: one self-contained OCI archive with all layers |
| `IMAGE_ID` | The image's config digest, used as the identity check (§9.2) |
| `image-inspect.json` | Full image metadata, including labels |
| `CONTENTS.txt` | ansible version, collection list and pip list, readable without loading the image |
| `source.tar.gz`, `SOURCE_REVISION` | The exact Git tree and commit that produced the image, including the wrapper `bin/ansible-rt` |
| `sbom.spdx.json` | SBOM (if `syft` is installed on the build host) |
| `trivy.json` | Vulnerability scan (if `trivy` is installed) |
| `SHA256SUMS`, `SHA256SUMS.asc` | Checksums of every file, and an optional GPG detached signature |

### 9.2 Image identity

An image ID is the SHA-256 of the image's configuration blob. It stays the same through `podman save`, a registry push and a pull. A manifest digest, by contrast, can change if layers are recompressed in transit. The image ID is therefore the identity that is checked at each hand-off:
- the low-side build
- after the push to Nexus (the `config.digest` in the manifest)
- after the pull on the jump host

### 9.3 Interface with the transfer team

The transfer and Nexus publication processes belong to another team. This design defines only what is handed over and what is needed in return.

**We provide:** the bundle directory on external media, the target reference (Nexus host, repository path, name and tag), the expected `IMAGE_ID`, and the public key used for `SHA256SUMS.asc` if signing is in use.

**We need:**
- Verification of `SHA256SUMS`, and of the signature if signing is in use.
- The OCI archive pushed unmodified to the agreed reference. For example: `skopeo copy oci-archive:<file> docker://<nexus>/<path>/ansible-rt:<tag>`.
- Confirmation that the pushed image's config digest equals `IMAGE_ID`.
- Tags treated as immutable.
- Pull access for the account that populates the jump host's image store (the administrator in the shared model, §10.7, or each user in the per-user fallback).

**Nexus prerequisites to confirm with that team:**
- A Docker *hosted* repository with an HTTPS connector.
- The Docker Bearer Token Realm enabled; without it, `podman login` fails.
- The Nexus CA certificate distributed to jump hosts at `/etc/containers/certs.d/<host:port>/ca.crt`.

### 9.4 Media hygiene

- Build with Podman's default gzip layer compression. Do not use `zstd:chunked`, which an older Podman on the OL8 jump host may not handle.
- Produce one bundle per tag. `package-low.sh` refuses to overwrite an existing bundle.
- Bundles are plain files, so they can be inspected by the transfer team's own tooling before import.

---

## 10. Runtime design on the jump host

### 10.1 Execution model

| Model | Description | Assessment |
|---|---|---|
| Long-running container + `podman exec` | `podman run -d … sleep infinity`, then `podman exec -it <name> ansible …` | **Rejected.** Bind mounts are fixed at creation, so the per-session ssh-agent socket path breaks after re-login. An image upgrade requires recreating the container, and state drifts. |
| **Ephemeral `podman run --rm` per command** | A fresh container for every invocation | **Selected.** Fresh mounts every time, never a half-upgraded state, and startup overhead well under a second. |

### 10.2 The wrapper (`bin/ansible-rt`)

The wrapper has two usage modes:
- **Prefix mode:** `ansible-rt ansible all --list-hosts`, `ansible-rt ansible-lint site.yaml`, `ansible-rt list-my-inventory -i inventories/prod`, `ansible-rt bash`.
- **Transparent mode:** symlink a tool name to the wrapper in the user's `~/bin` (`ln -s ansible-rt ~/bin/ansible`). This affects only that user's PATH. Do not use it on an account that also runs other projects needing the system Ansible.

**Image selection is configuration, not code.** The wrapper builds the image reference `<registry>/<image_name>:<tag>` from settings, using the same precedence as Ansible: environment variables (`ANSIBLE_RT_REGISTRY`, `ANSIBLE_RT_IMAGE_NAME`, `ANSIBLE_RT_TAG`, or a full `ANSIBLE_RT_IMAGE`), then the first config file found, then built-in defaults. The config file `ansible-rt.cfg` is searched at `$ANSIBLE_RT_CONFIG`, `./ansible-rt.cfg`, `~/.ansible-rt.cfg` and next to the real wrapper script (symlinks are resolved); the first one found is used and files are not merged. The file is parsed for three known keys and never executed. Consequences:
- A release changes one `tag` line, and a rollback reverts it. No script is edited.
- The same wrapper tests a local build on the low side (`registry = localhost`) and runs the Nexus image on the high side (§7.4 Phase 6).
- `ansible-rt --show-config` reports the file and image in use.

| Flag / mount | Purpose |
|---|---|
| `--rm`, `--init` | Ephemeral container; an init process reaps SSH ControlPersist children and forwards signals (Ctrl-C) |
| `--userns=keep-id` | Run as the invoking UID, so key files are readable with correct ownership and files written to the repo stay owned by the user |
| `--network=host` | Share the jump host's network namespace (§10.3) |
| `--security-opt label=disable` | SELinux would otherwise block the ssh-agent socket (trade-off, §13) |
| `--pull=never` | Only run images explicitly pulled from Nexus |
| Git repo root → `/work` | Playbooks, roles and inventory; the working directory is preserved relative to the repo root |
| `$SSH_AUTH_SOCK` → `/run/ssh-agent.sock` | Agent authentication; the private key never enters the container |
| `~/.ssh` (ro) and `~/.ssh/known_hosts` (rw) | Keys and SSH config read-only; host keys can still be recorded |
| `/etc/pki/ca-trust/extracted` (ro) | The host's TLS trust store (§10.4) |
| `ANSIBLE_VAULT_PASSWORD_FILE` → `/run/secrets/vault-pass` (ro) | Ansible Vault password |
| `~/.vault-token` (ro), `ANSIBLE_*`, `VAULT_*` env | Settings and HashiCorp Vault authentication passed through |

### 10.3 Connectivity to managed VMs

**Network.** With `--network=host` the container has no network of its own: no bridge and no NAT. Connections originate from the jump host's IP address and use the same DNS, `/etc/hosts`, routes and firewall path as today. Any rule that permits the jump host already permits the container.

**Linux VMs.** The image contains its own OpenSSH client, and Ansible's `ssh` connection plugin uses it exactly as on the host. Key-pair authentication works through the agent socket or the read-only `~/.ssh` mount. Because of `keep-id`, key files keep their owner and `0600` permissions, so ssh's permission checks pass.

**Windows VMs.** These use the same `ssh` connection plugin. Inventory keeps `ansible_connection: ssh` and `ansible_shell_type: powershell` (or `cmd`, matching the host's OpenSSH `DefaultShell`). `ansible.windows` modules are PowerShell sent over the session, and no extra Python is needed anywhere.

**Connection reuse.** SSH ControlPersist works within a run (control sockets live under `ANSIBLE_HOME`) and is lost between runs. The cost is one extra handshake per host per run.

### 10.4 Controller-side integrations

Vault lookups, Infoblox, vCenter and any LDAP queries execute **inside the container**, because `localhost` and `delegate_to: localhost` refer to the container. Reachability is covered by host networking.

TLS trust is handled in two parts. First, the image sets `REQUESTS_CA_BUNDLE` to the system bundle, because `requests` otherwise ignores the OS trust store. Second, the wrapper mounts the jump host's extracted trust store read-only. The container therefore trusts exactly what the jump host trusts, and a new internal CA never requires an image rebuild.

### 10.5 Behaviour differences from a host-installed Ansible

| Area | Difference | Action |
|---|---|---|
| `localhost` / `connection: local` | Targets the **container**, not the jump host | Any play that configures the jump host itself must address it by hostname over SSH |
| Filesystem visibility | Only the Git repo (plus the explicit mounts) is visible | Keep everything Ansible reads inside the repo, or add mounts via `ANSIBLE_RT_EXTRA` |
| Paths in `ANSIBLE_*` variables | Evaluated inside the container | Use repo-relative paths |
| Vault password *scripts* | Execute inside the container | Ensure their interpreter exists in the image, or use a plain password file |
| `known_hosts` | Must already exist on the host to be writable | `touch ~/.ssh/known_hosts` once |
| ControlPersist | Not shared between runs | None needed |

### 10.6 Coexistence with the system Ansible

The system Ansible and Python packages on the jump host are not modified, invoked or shadowed for other users. Other projects keep their versions.

### 10.7 Availability to all users

The runtime is provided once for the whole jump host. It supplies only the *execution environment*. Playbooks, roles, inventory, vault files and SSH keys belong to each user and are supplied at run time (§10.2).

**Selected model: shared wrapper plus a shared read-only image store.**

| Component | Location | Owner | Purpose |
|---|---|---|---|
| Wrapper | `/opt/ansible-rt/bin/ansible-rt` | root, `0755` | The same script for everyone; its directory is on every user's `PATH` through `/etc/profile.d/ansible-rt.sh` |
| Image | `/opt/ansible-rt/storage` (a Podman graph root) | root, world-readable | One copy of the image, listed in `additionalimagestores` in `/etc/containers/storage.conf` so every rootless Podman sees it read-only |
| Default image reference | `/opt/ansible-rt/bin/ansible-rt.cfg` (`registry`, `tag`) | root | Selects the tag for all users; a user may override it with an environment variable or a personal `~/.ansible-rt.cfg` for testing (§10.2) |
| Playbooks, roles, inventory | Each user's own Git checkout | The user | Mounted at `/work` for the run |
| SSH keys, agent, vault password, Vault token | Each user's own account | The user | Mounted read-only for the run (§10.2) |

Each user's containers still run in that user's own rootless storage and user namespace (`--userns=keep-id`). Runs of different users therefore do not interact. The shared store holds only the read-only image layers.

**Why not install the runtime in `/opt/ansible`.** The Python 3.12 environment is built on OL9 against OL9's glibc and OS libraries. Copying it onto the OL8 jump host depends on host packages again, needs a rebuild after the OL9 upgrade, and removes the isolation from the system Ansible that G1 and G6 require. Only the *wrapper* (a small script) belongs under `/opt`; the runtime stays in the image.

**Alternative: per-user pull.** Each user runs `podman login` and `podman pull` into their own storage. This needs no administrator setup, but every user stores a full copy, and every tag switch needs every user to act. It remains the fallback if the shared store cannot be validated (open item OI-2 in `open-items.md`).

**What a user supplies on the command line.** The playbook, inventory and variables come from the command, for example `ansible-rt ansible-playbook -i inventories/prod site.yaml`. The wrapper mounts the Git root of the current directory as `/work` and starts in the same relative directory. Consequences:

- Anything Ansible reads must be inside that repository, or be added with `ANSIBLE_RT_EXTRA="-v /srv/shared:/srv/shared:ro"`. A path such as `-i /srv/shared/inventory` that is not mounted is not found.
- Outside a Git repository the wrapper mounts only the current directory.
- Files written under `/work` persist and stay owned by the user. Anything written elsewhere in the container, including facts and caches under `/tmp`, is discarded when the run ends.
- Nothing about a user's repository, keys or secrets is stored in the shared installation.

**Release and rollback in the shared model.** The administrator pulls the new tag into the shared store (additive; the old tag stays), changes `tag` in `/opt/ansible-rt/bin/ansible-rt.cfg`, and users pick it up with their next command. Rollback is changing that value back. Old tags are removed from the shared store only after the new one is verified.

---

## 11. Platform compatibility

### 11.1 OL9 image on the OL8 jump host

Red Hat's container compatibility matrix lists RHEL/UBI 9 images on RHEL 8 hosts as **supported**, in the "workload specific" category (host and image major versions differ). Oracle Linux tracks this in practice. The conditions are that the container is unprivileged and does not interact with kernel-version-specific interfaces (ioctl, `/proc`, `/sys`, netfilter, eBPF, kernel modules). This runtime qualifies: it is rootless and unprivileged, and runs only Python, an SSH client and HTTPS calls. The general caveat that newer userspace may eventually need newer kernel features does not apply to this workload and disappears with the OL9 upgrade.

### 11.2 OL8 jump host prerequisites

| Item | Requirement |
|---|---|
| Podman | Latest `container-tools` stream available from the high-side mirror |
| `--init` support | `podman-catatonit` (OL8) or `catatonit` (OL9) installed |
| Rootless | Entries for the user in `/etc/subuid` and `/etc/subgid` |
| Storage | If `podman info` reports `vfs`, install `fuse-overlayfs` |
| Registry trust | Nexus CA at `/etc/containers/certs.d/<host:port>/ca.crt`; `podman login` done by whoever pulls the image |

`tools/bastion-check.sh` is a read-only script that prints the OS and package versions behind this table. Run it on the lab VM and on the jump host and compare the output before the first adoption.

OL8 defaults (runc, CNI networking, cgroups v1) differ from OL9 (crun, Netavark, cgroups v2). None of them affect this runtime, because it uses host networking and sets no resource limits.

### 11.3 Jump host upgrade to OL9

The image, wrapper and process are unchanged, and the configuration becomes "fully compatible". If Podman behaves oddly after an in-place upgrade, run `podman system reset` and re-pull from Nexus. No state of value lives in local container storage.

### 11.4 Build-side compatibility

Building on OL9 with an OL9 base is fully compatible. Optionally, keep an OL8 VM on the low side to reproduce the high-side combination before packaging (Phase 6).

---

## 12. Managed node considerations

| Platform | Requirement |
|---|---|
| OL8 | The system Python is 3.6, which ansible-core ≥ 2.17 cannot use. Install `python3.9`, `3.11` or `3.12` from AppStream and set `ansible_python_interpreter` in OL8 group_vars, or interpreter discovery picks the 3.6 platform Python. With ansible-core 2.21, `ansible.builtin.dnf` works again on EL8 (it uses a system-Python shim for the package bindings). |
| OL9 | The default Python 3.9 meets the target minimum. |
| OL10 | The default Python 3.12 meets the target minimum. |
| Windows 10/11 | PowerShell 5.1 is built in. Ansible support follows Microsoft's lifecycle; it is tested on Server editions but compatible with desktop editions. Windows 10 22H2 left general servicing in October 2025, so confirm that Windows 10 machines are LTSC or ESU. |
| Windows over SSH | Since ansible-core 2.18, `raw` commands are no longer guaranteed to run through PowerShell with UTF-8 output; use `win_shell`/`win_powershell`. Key-based logons cannot delegate credentials (the double-hop problem), so tasks reaching network shares or AD *from* the target need `become` or explicit credentials. |

---

## 13. Security considerations

| Concern | Control |
|---|---|
| Supply-chain integrity | Collections pinned exactly; Python pinned; base image pinned by digest |
| Reviewability | Inputs, lock files and the generated Containerfile are all reviewed and committed |
| Provenance | `revision` label, `SOURCE_REVISION` and `source.tar.gz` tie the image to one commit |
| Vulnerability visibility | A Trivy scan gates every release (Phase 5a: HIGH and CRITICAL findings with a fix fail the check; accepted risks sit in a committed `.trivyignore`). The bundle also carries an informational scan report and an SBOM when the tools are installed |
| Transfer integrity | `SHA256SUMS`, optional GPG signature, and the `IMAGE_ID` check at every hop |
| Secrets | Never baked into the image; supplied at runtime read-only (agent socket, vault password file, Vault token) |
| Least privilege | Rootless, unprivileged, `keep-id`; no `--privileged`, no added capabilities |
| SELinux trade-off | `label=disable` is needed for the ssh-agent socket. The alternative (`:z` relabelling plus key files without an agent) must be agreed with security if this is not acceptable. Never use `:Z` on home-directory paths. |
| Image drift | `--pull=never` and immutable tags: only deliberately pulled, verified images run |

---

## 14. Operations summary

| Activity | Owner | Where |
|---|---|---|
| Declare, resolve, generate, review, build, scan, package (Phases 1 to 7) | ansible-rt team | Low side |
| Media transport, verification, Nexus push (Phase 8) | Transfer team | Both sides |
| Pull, verify, switch, rollback (Phases 9 and 10), maintain the shared installation (§10.7) | ansible-rt team | High-side jump host |
| Full re-create when needed (§7.7) | ansible-rt team | Low side, then high side |

Typical cadence is a `-N+1` refresh whenever a collection or library change is needed, plus a periodic security refresh of the base image digest. A core minor upgrade follows each ansible-core release, after reviewing its porting guide and the managed-node Python matrix.

---

## 15. References

- Red Hat Enterprise Linux Container Compatibility Matrix: https://access.redhat.com/support/policy/rhel-container-compatibility
- Ansible releases and maintenance (version and Python support matrix): https://docs.ansible.com/projects/ansible/latest/reference_appendices/release_and_maintenance.html
- ansible-core 2.20 Python requirements on RHEL: https://access.redhat.com/kb/7137844
- EL8 dnf support restored in ansible-core 2.21 (discussion and PR #86432): https://forum.ansible.com/t/cfgmgmtcamp-2026-discussion-1-12-supported-python-versions-or-supporting-older-operating-systems/45288
- Windows SSH connection guide: https://docs.ansible.com/projects/ansible-core/devel/os_guide/windows_ssh.html
- ansible-core 2.18 porting guide (Windows SSH `raw` change): https://docs.ansible.com/projects/ansible/13/porting_guides/porting_guide_core_2.18.html
- microsoft.ad LDAP connection guide: https://docs.ansible.com/projects/ansible/latest/collections/microsoft/ad/docsite/guide_ldap_connection.html
- infoblox.nios_modules inventory plugin requirements: https://docs.ansible.com/projects/ansible/latest/collections/infoblox/nios_modules/nios_inventory_inventory.html
- community.vmware releases (migration to vmware.vmware, vcf-sdk): https://github.com/ansible-collections/community.vmware/releases
- ansible-builder documentation: https://ansible.readthedocs.io/projects/builder/en/latest/
