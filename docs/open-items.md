# ansible-rt: Open Items, Future Work and Risks

| | |
|---|---|
| **Companion to** | `design.md` (decisions) and `README.md` (operator guide) |
| **Purpose** | Work that is deliberately out of the current phase, known risks, and decisions that are still open |

Sections in `design.md` refer to this file for anything not yet decided. When an item is closed, record the outcome in `design.md` and remove it here.

---

## 1. Future: GitOps integration

Out of scope for this phase and to be designed separately. The manual phases map one-to-one to future pipeline stages: resolve, generate, review (merge request), build and self-test, package. The scripts are deliberately non-interactive and fail fast with clear errors, so they can later run unattended without rework.


## 2. Risks and open items

| Risk | Impact | Mitigation |
|---|---|---|
| A collection omits a Python dependency | Runtime import error on the high side | `ansible-doc` requirements check (`design.md` §8.5); Phase 6 functional test; `rt-selftest` imports |
| ansible-builder output changes between versions | Unexpected image changes | Pinned `BUILDER_SPEC`; `context/` diff reviewed (`design.md` Phase 4) |
| Short module names not detected by discovery | Missing collection found late | `--syntax-check` and `ansible-lint` against the new image in Phase 6 |
| OL8 VMs lack Python ≥ 3.9 | Module failures on OL8 | Install from AppStream; set `ansible_python_interpreter` |
| OL8 jump host Podman too old for some flags | Wrapper fails | Prerequisite check (`design.md` §11.2) before the first adoption |
| SELinux trade-off not accepted | Agent auth unavailable | Fall back to key-file auth with `:z` mounts |
| Transfer-team process changes | Delay or identity loss | Interface contract (`design.md` §9.3); `IMAGE_ID` check on pull |
| Shared image store (§10.7 of `design.md`) behaves differently on the OL8 jump host's Podman or storage driver | Users cannot see the image | Open item OI-2 (§2.2); fall back to a per-user `podman pull` |
| Controller-side tasks assume they run on the jump host | Files written to the container are lost; `become`/CLI calls fail on `localhost` | Open item OI-1 (§2.1): classify tasks; interim default is Option A |

**Open items:**
- Agree the Nexus repository path and naming with the transfer team.
- Decide whether bundles are GPG-signed and with which key.
- Agree a cadence for base-image digest refreshes.
- Confirm the Python version on OL8 VMs and the lifecycle status of the Windows 10 machines.
- **OI-1:** Decide where controller-side tasks run, in the container or on the jump host. See §2.1.
- **OI-2:** Validate the shared read-only image store on the OL8 jump host. See §2.2.

### 2.1 OI-1: Placement of controller-side tasks

**Status:** Open. Task information is not yet available; to be revisited.

**Background.** With the runtime containerised, `localhost` and `delegate_to: localhost` refer to the **container**, not the jump host. The container already shares the jump host's network identity (`--network=host`): source IP, DNS, routes, firewall path and TLS trust are identical. It does not share the jump host's filesystem, installed CLIs, sudo, local services or hostname.

There are two kinds of controller-side code:

| Kind | Examples | Where it runs | Can it be routed to the jump host? |
|---|---|---|---|
| Lookups, filters, inventory and vars plugins | `community.hashi_vault.hashi_vault` lookup, `infoblox.nios_modules.nios_lookup`, `nios_next_ip` | Always in the `ansible-playbook` process, i.e. the container | **No** |
| Modules delegated to localhost | `community.hashi_vault.vault_kv2_get`, `infoblox.nios_modules.nios_*`, `vmware.vmware.*`, `uri` | The delegated host | **Yes**, by addressing the jump host over SSH |

**Options:**

| Option | Description | Requirements |
|---|---|---|
| **A: Keep in the container** (interim default) | All API work stays in the container alongside the lookups, which must run there anyway | Python libraries (done); host networking (done); CA trust (done); Vault token/env passthrough (done). Possible additions: proxy variable passthrough, a read-only mount for Vault AppRole/secret files, a persistent data mount (e.g. `~/ansible-rt-data` → `/data`) for files localhost tasks write, required CLIs in the image, optional `--uts=host` and `/etc/localtime` mount. |
| **B1: Redirect `localhost`** | Define `localhost` explicitly in inventory (`ansible_host: 127.0.0.1`, `ansible_connection: ssh`) so delegated modules go over SSH to the jump host with no playbook changes | Explicit `localhost` joins the `all` group (guard `hosts: all` plays); test `connection: local` plays; jump host prerequisites below |
| **B2: Dedicated `jumphost` target** | A separate inventory host; tasks use `delegate_to: "{{ api_runner }}"` | Playbook changes; jump host prerequisites below |

**Jump host prerequisites for B1/B2:**
- Own public key in `~/.ssh/authorized_keys`.
- Python ≥ 3.9 (`python3.12` from AppStream, installed alongside the system Python).
- A team-owned venv with the API libraries, fed by a `manylinux_2_28` wheelhouse shipped in the bundle. The image's venv cannot be copied out: it was built on OL9 against a newer glibc.
- A venv rebuild after the OL9 upgrade.

Tasks that only change the jump host (files, `become`, services) need only a supported Python and no API libraries.

**Data-gathering step.** Run this from the root of each Ansible code repository to list every candidate task:

```bash
grep -rnE --include='*.yaml' --include='*.yaml' \
  'delegate_to:\s*(localhost|127\.0\.0\.1)|connection:\s*local|hosts:\s*localhost|local_action' .
```

The pattern matches tasks delegated to `localhost`/`127.0.0.1`, plays or tasks using `connection: local`, plays targeting `localhost`, and legacy `local_action`. Lookups (`lookup(`/`query(`) are not listed because they always run in the container.

Classify each hit:

| The task… | Placement |
|---|---|
| Only calls an API (Vault, Infoblox, vCenter, AD, REST) | **A**: container |
| Writes files that must persist on the jump host | A with a persistent data mount, **or** B2 |
| Uses `become`/sudo, or manages jump host services or packages | **B2**: jump host over SSH |
| Calls a CLI via `command`/`shell` | A if the CLI is added to the image; otherwise B2 |

**Decision criteria.** Prefer A wherever possible: one environment, one lock file, one self-test. Use B2 only for tasks that must change the jump host itself.

**Outcome.** Record the classification and any wrapper or image changes in `design.md` §10.4–§10.5 and close OI-1.

### 2.2 OI-2: Shared image store on the OL8 jump host

**Status:** Open. Needs a test on the real jump host (or an identical OL8 VM) before the shared installation in `design.md` §10.7 is adopted.

**Background.** The shared installation relies on a read-only additional image store that every rootless user's Podman reads. It has not been exercised on the jump host's Podman version.

**Checks:**

| Check | Pass condition |
|---|---|
| Storage driver | `podman info --format '{{.Store.GraphDriverName}}'` is `overlay` for the admin store and for a normal user. If users are on `vfs` or `fuse-overlayfs`, test that they can still read the store. |
| Visibility | A user who has never pulled the image sees it in `podman images`, marked read-only |
| Run | `podman run --rm --pull=never <image> rt-selftest` passes as a normal user, with no subuid or lock-file errors |
| SELinux | No AVC denials for the store path (`ausearch -m avc -ts recent`) after the file context is applied |
| Tag switch | After a second tag is added to the store and `tag` in `/opt/ansible-rt/bin/ansible-rt.cfg` is changed, the next command uses the new tag; the old tag still runs |
| Concurrency | Two different users, each in their own repository, run `ansible-rt rt-selftest` and `ansible-rt ansible-playbook --syntax-check` at the same time, repeatedly, with no lock, storage or namespace errors. Check that each container saw only its own user's repository |
| Per-user setup | A user without `/etc/subuid` and `/etc/subgid` entries fails with a clear error, and other users are unaffected |

**Outcome.** If the checks pass, close OI-2. If not, document the per-user `podman pull` model as the standard and remove the shared store from `design.md` §10.7.

