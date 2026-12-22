# ansible-rt: Resolutions, Implementation Actions, Open Decisions and Risks

| | |
|---|---|
| **Companion to** | `design.md` (decisions) and `README.md` (operator guide) |
| **Rule** | When an item closes, the outcome is recorded in `design.md` and the item moves to §1 here with its resolution |

---

## 1. Resolved items

| ID | Item | Resolution | Recorded in |
|---|---|---|---|
| OI-1 | Where controller-side tasks run (container or jump host) | **Container is the standard.** Lookups can only run in the container, so API modules run there too. Persistent output is written under the repository. Only tasks that must change the jump host itself (`become`, its packages, files or services) run on the jump host, over SSH as a managed node (`delegate_to: jumphost`). Redirecting `localhost` is not used. Each repository is checked once before moving to ansible-rt | design §9.6; README "Onboarding a repository" |
| OI-2 | Shared read-only image store on the OL8 jump host | **Design corrected and adopted, subject to the acceptance test (IA-8).** The store is populated with `force_mask = "shared"` and `fuse-overlayfs`, and read by users through a dedicated storage configuration that the wrapper passes with `CONTAINERS_STORAGE_CONF`. The earlier method (`podman --root … pull` plus `chmod -R a+rX`, with `additionalimagestores` in the global `/etc/containers/storage.conf`) is withdrawn: the chmod destroys the image's real file modes, and the global edit affects other projects and is ignored by users with their own `storage.conf`. Fallback if IA-8 fails: §3, "Shared store fallback" | design §9.2, §9.3; README "Shared installation" |
| — | Bundle signing | **Signed.** The release manager signs `SHA256SUMS` with a key held by people, not by the build runner; the signature is the release approval | design §8.2 |
| — | Base image refresh cadence | **Monthly** in the scheduled refresh MR, plus on demand when the weekly re-scan finds a fixable issue | design §7.3 |
| — | Single-user installation | **Removed.** One shared installation per jump host; no per-user wrapper, per-user config files or per-user pulls in the operating model | design §9.1 |
| — | Python on OL8 VMs; Windows 10 lifecycle | **Moved to estate prerequisites** owned by the estate owners. These are dependencies of ansible-rt, not open design items | design §11 |
| — | Script review against the documentation | **Done** (all twelve scripts). Descriptions in README corrected where the code differs; defects and gaps recorded as IA-13 to IA-19 | README, Script reference |
| — | GitOps scope | **Low side:** package update control, resolution, context generation, build, self-test, scan and packaging run in pipelines. **High side:** adoption stays a manual administrator task | design §7 |

---

## 2. Implementation actions

The design is decided; these are the changes to existing scripts, configuration and infrastructure needed to implement it. Each is owned by the team unless noted.

| ID | Action | Detail | Status |
|---|---|---|---|
| IA-1 | Storage configurations and wrapper | Add `etc/storage-admin.conf` and `etc/storage-user.conf` (design §9.2) to the repository. In the wrapper, export `CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf` for the `podman run` call (only if not already set), and show it in `--show-config` | To do |
| IA-2 | Wrapper: single source of configuration | Read the active image from environment variables, then `/opt/ansible-rt/bin/ansible-rt.cfg`. Drop the `./ansible-rt.cfg` and `~/.ansible-rt.cfg` lookups, so users cannot silently drift from the activated tag; environment variables remain for pilots. Update the comments to match: the transparent-mode (symlink) text in the wrapper header, and the search order and `registry = localhost` lines in `ansible-rt.cfg` | To do (recommended) |
| IA-3 | Wrapper: proxy passthrough | Only if the jump host reaches any API through a proxy: pass `HTTPS_PROXY`, `HTTP_PROXY`, `NO_PROXY` | Check need |
| IA-4 | `resolve-deps.sh`: refresh mode | Minimal change is **confirmed** in the code: the script compiles into the existing `pkgs/requirements.txt` without deleting it, and `uv` prefers those pins. Still needed: a refresh mode for the monthly job (for example `UPGRADE=1` adds `--upgrade` to `uv pip compile`) | To do |
| IA-5 | Base image digest refresh | Pipeline step for the monthly job: look up the current digest of `oraclelinux:9-slim` (for example `skopeo inspect`) and update `execution-environment.yaml` | To do |
| IA-6 | Pipelines | MR, release, refresh, re-scan and housekeeping pipelines as in design §7.3, including the release guard (tag format, core version match, commit on `main`) and the verify rule (generated files only in bot commits). Depends on OD-1 | To do |
| IA-7 | Runner and repository setup | Dedicated runner account with rootless Podman, shell executor, one job at a time; bot identity allowed to push to MR branches only; protected `main` and protected tags; CODEOWNERS for `pkgs/`, `execution-environment.yaml`, `scripts/`, `.trivyignore`; staging directory readable by release managers | To do |
| IA-8 | Shared store acceptance test | Run the test in README "Shared installation, acceptance test" on the low-side OL8 test VM, then on the jump host. Pass closes OI-2 for good; fail triggers the fallback (§3) | To do |
| IA-9 | Per-user storage location | If home directories are on NFS, set `graphroot` in `storage-user.conf` to a local path (for example under `/var/tmp`). Rootless storage on NFS is unreliable | Check need |
| IA-10 | Domain user onboarding | If users come from AD via sssd: a procedure (and optionally a script) for the administrator to add non-overlapping `/etc/subuid` and `/etc/subgid` ranges | To do |
| IA-11 | Administrator helper (optional) | A small root-only helper wrapping the store operations in design §9.3 (add, list, activate, remove with the retention rule) to avoid typing the `CONTAINERS_STORAGE_CONF` invocations | Optional |
| IA-12 | Documentation gaps | Script reference entries for `tools/bastion-check.sh` and `transfer/publish-high.sh` | **Done** |
| IA-13 | `discover-usage.sh`: file patterns | Line 23 includes `*.yaml` twice and never `*.yml`, so playbooks named `*.yml` are not scanned and collections used only there are missed. Line 33 looks for `requirements.yaml` but not the usual `requirements.yml`. Fix both, and print a warning when the installed-collection list is empty (the filter then silently removes every result) | To do (before any discovery run) |
| IA-14 | `resolve-deps.sh`: deterministic output | `core.in` is written to a random temporary directory, and `uv` records input paths in its header and `# via` lines, so `pkgs/requirements.txt` is expected to differ on every run even with no input change. That would make the monthly refresh open an MR every time. Check by running the script twice and diffing. If confirmed, add `--no-header` (or `--custom-compile-command tools/resolve-deps.sh`) and either a fixed path for `core.in` or `--no-annotate` (provenance stays in `requirements.combined.txt`) | To do (before the refresh job) |
| IA-15 | ansible-builder version consistency | `generate-context.sh` installs `BUILDER_SPEC` only when it creates the venv, so a later change of `BUILDER_SPEC` is silently ignored. `resolve-deps.sh` installs ansible-builder unpinned for `introspect`. Use the same `BUILDER_SPEC` in both, and install or verify it on every run | To do |
| IA-16 | `package-low.sh`: atomic bundle | A failure after the bundle directory is created (for example a Trivy database download) leaves a partial bundle that blocks re-running the same tag. Write to `<bundle>.partial` and rename at the end, or remove the directory on failure with a trap | To do |
| IA-17 | Wrapper: no silent default image | If no config file is readable, the wrapper falls back to a built-in tag (`2.21-1`). In the shared model, a missing or unreadable `/opt/ansible-rt/bin/ansible-rt.cfg` should be an error, not a silent switch to an old tag | To do |
| IA-18 | `bastion-check.sh`: OL8 and shared-store checks | The header and package list target OL9. Add `runc`, `fuse-overlayfs`, `podman-catatonit`/`catatonit`, `podman info` (driver, OCI runtime, cgroups), free space for `/opt/ansible-rt`, and the ansible-rt storage configuration (`CONTAINERS_STORAGE_CONF=/opt/ansible-rt/etc/storage-user.conf podman info`) | To do |
| IA-19 | `publish-high.sh` (reference for the transfer team) | Signature verification is skipped when `SHA256SUMS.asc` is missing, and any key in the keyring is accepted. Require the signature and check the signer's fingerprint (for example from `gpg --status-fd 1` `VALIDSIG`). Update the `2.20-1` example. Share the result with the transfer team | To do |

---

## 3. Open decisions

| ID | Decision | Needed for | Proposed default |
|---|---|---|---|
| OD-1 | Low-side Git server and CI platform for the runner | IA-6, IA-7 | Whatever Git server the low side already runs, with a shell runner on the build host |
| OD-2 | Nexus repository path and naming (with the transfer team) | Release handover | `<nexus>/ansible/ansible-rt:<tag>` |
| OD-3 | Named code owners, release managers and security approver for `.trivyignore` | IA-7 | — |
| OD-4 | `forks` guideline and whether per-user resource limits are needed on the jump host | Multi-user operation | `forks = 10`; no limits until contention is observed |

**Shared store fallback** (only if IA-8 fails and cannot be fixed by configuration). Each user's Podman pulls the active tag into the user's own ansible-rt storage on first use. This needs Nexus read access for every user, and a copy of the image per user. The shared wrapper, shared configuration and tag activation stay the same. It would be documented only if invoked.

---

## 4. Risks

| Risk | Impact | Mitigation |
|---|---|---|
| `force_mask` is marked experimental in containers/storage | Behaviour may change between Podman versions | Acceptance test (IA-8) on each Podman upgrade and after the OL9 upgrade; fallback defined (§3) |
| OL8 Podman or `fuse-overlayfs` too old for the shared store | Users cannot run the image | IA-8 on a lab VM matching `tools/bastion-check.sh` output before go-live |
| A tag is removed while a user's run is using it | That run fails | Retention rule: never remove the active or previous tag; removals only in announced windows |
| Domain users without `/etc/subuid` and `/etc/subgid` | Those users cannot run anything | Onboarding procedure (IA-10) |
| A fixable CVE in the base image blocks every MR scan | Unrelated changes are blocked | Intended: it forces a refresh MR. `.trivyignore` with security approval for genuine exceptions |
| Bot credentials misused | Unreviewed generated files on a branch | Bot pushes only to MR branches; `main` needs approval; the verify stage rejects generated-file changes outside bot commits |
| Single build host and runner | No builds while it is down | Everything needed to rebuild is in Git; a replacement host is a full re-create (README Scenario "Full re-create") |
| A collection omits a Python dependency | Import error on the high side | `rt-selftest` imports; check `ansible-doc` requirements when adding modules |
| ansible-builder output changes between versions | Unexplained Containerfile changes | `BUILDER_SPEC` pinned; the context diff is reviewed in the MR |
| Transitive collections move during a resolve | Unexpected collection version changes | Lock-file diff in the MR; pin the transitive collection directly if needed |

---

## 5. Future work

| Item | Note |
|---|---|
| High-side automation | Adoption (pull into the shared store, acceptance run, tag activation) is manual by design. It could later be scripted (IA-11) or driven from a high-side Git repository |
| Automated transfer | Out of our control (transfer team) |
