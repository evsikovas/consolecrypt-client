# Linux delegated service

In ConsoleCrypt, open **Automation в†’ Automation runners**, choose the
ConsoleCrypt agent on Linux and select a saved SSH host. The installer selects
the package for that host. On a connected SSH tab the same installer is
available from **ConsoleCrypt agent в†’ Agent settings в†’ Automation settings**.
The agent can manage SSH sessions and run Ansible playbooks.

The service needs Linux with systemd, a compatible GNU libc, a working
bubblewrap sandbox and local storage for its identity. The package catalog
records the architecture and minimum ABI and systemd versions of each build.
The standard portable builds require glibc 2.39 and systemd 255 or later.
For systemd 249 or later, compatibility packages support glibc 2.34 on
x86-64 and glibc 2.30 on ARM64, including Ubuntu 22.04. The x86-64
package for systemd 239 or later includes a self-contained glibc 2.17
runtime with Ansible and both terminal programs. On CentOS 8.4 with the stock
kernel, systemd 239 and enforcing SELinux, the installer uses this package
without upgrading the system Python. The installer checks the architecture,
kernel isolation and local storage before accepting jobs. CentOS 7.9 (systemd
219) and Astra Linux 1.6 (systemd 232) fall below the packaged service minimum.

On a Raspberry Pi running 64-bit Debian 13 or Raspberry Pi OS Trixie,
ConsoleCrypt selects the ARM64 package. The packages for systemd 249 and
later download hash-checked Python wheels from PyPI on first installation.
Missing system packages come from the host's configured repositories.
A root SSH login can install the service directly. systemd allocates its
identity at runtime, so the operator does not have to create a login account.

The x86-64 glibc 2.17 package combines independently built components.
Its catalog revision and `bundle.json.sourceRevision` identify the native
`cc-service-node` source. The Python helper is pinned by
`runtime.helperDigest`, and the interpreter and wheels by the
[offline runtime lock](gnu-x86_64-py313-glibc217-runtime.json).
For this build the Node source is `524ed76605aebe469bc4ae705304376395c4e095`.
Use the Ubuntu x86-64 source bundle from `fd2640882cbb2b21e86698a045b028938dd99362`
with manifest SHA-256 `873dba126f760199decc0e3ab1d761b4113839c581f77275286161abfa501196`
as the input to `build_portable.py`. Supply the native revision with
`--compat-source-revision`, the verified ELF files with `--compat-node` and
`--compat-bwrap`, the locked wheels with `--compat-wheels`, and the pinned
preinstalled archive with `--offline-runtime`. The output manifest lists the
digest of every installed file.

For **Linux over SSH** the helper runs for the duration of a manual job. Its
locked Python wheels require x86-64 with glibc 2.34 and CPython 3.12вЂ“3.14,
or ARM64 with glibc 2.17 and CPython 3.12вЂ“3.13 (newer glibc is supported).
It also needs venv/ensurepip, Git, an SSH client, executable private storage
and working filesystem, PID and network isolation through bubblewrap. Root
logins use a transient systemd unit with a dynamic identity. A regular SSH
login runs in that user's own account.

On Rocky Linux 9 x86-64, the root installer installs AppStream packages
`python3.12` and `python3.12-pip` when a supported Python is missing.
The system Python 3.9 remains available for system tools. When the distribution bubblewrap
lacks bounded tmpfs, root setup supplies an ELF built for glibc 2.34 and
mounts it inside the Runner unit. See the [build and checksums](../vendor/README.md).

Build only as part of the final reviewed Linux release:

    python3 runner/deployment/build_service.py --output /new/final-service-output

The existing dependency/license audit and public-source exporter must pass.
The output has separate `install/` and `corresponding-source/` trees. Distribute
the matching source tree and LICENSE/notices alongside the binary, not inside
the Ansible project. Rebuild the CLI from corresponding-source with
`cargo build --locked --release --manifest-path client/rust/Cargo.toml -p cc-automation-core --bin cc-service-node`.
The build produces no upload, release, ZIP or host install.
`bundle.json` is bounded versioned artifact data, never an execution approval.

For manual deployment of a separately built package, use its `install/`
directory as an automation project. Choose the saved SSH target and review the
privileged Ansible job. The table lists its parameters.

| operation | parameters and behavior |
| --- | --- |
| install | canonical `service_identity_id` and reviewed `service_bundle_sha256`; requires absent instance/package; creates only this fresh identity |
| status | same identity; observes installed version/checksum and manager state only |
| update | new package hash plus `expected_instance_pointer_sha256` captured from status; verifies a new immutable software tree, stops/joins this instance, atomically selects its new version and leaves it stopped |
| start | reviewed package hash and expected instance-pointer hash; explicit existing-only start; can resume only the original still-valid consent |
| remove | expected instance-pointer hash; stops/joins and disables this Node; preserves software, keys, encrypted capsules, scheduler slots, JobStore and the inactive-only raw-retention timer; this is not full uninstall |

Run `service.yml` with those parameters through the existing normal review/job
flow. The installer
prepares the pinned Python environment and system dependencies. systemd assigns
the Runner a temporary UID and keeps its private state across service restarts.
On an Ubuntu host that restricts user namespaces through AppArmor, the installation
dialog can also enable Ubuntu's packaged bubblewrap profile. This is an explicit
host-wide choice and applies to other users of system bubblewrap. For a manual
playbook run, the same option is `allow_ubuntu_bwrap_profile: true`.
On Debian the bundle includes bubblewrap built from the Debian source package
with upstream support for kernels or systemd units that filter `openat2`.
Building that bundle requires `meson`, `ninja-build`, `pkgconf`, `dpkg-dev`,
`libcap-dev` and `libselinux1-dev`. The source archives accompany the binary.
The portable GNU kits include a private bubblewrap build that also runs on
hosts without a shared SELinux library. The service keeps its filesystem,
process and network namespace checks. [GNU sandbox sources and build options](../vendor/README.md#portable-gnu-service-sandbox)
The installed system service can run an enrolled schedule after ConsoleCrypt closes.
`status` needs no privilege change. Other operations use the operator's
authorized privilege escalation. Each package has a separate root-owned readonly tree at
`/opt/consolecrypt/service-bundles/<manifest SHA256>`. Updates never overwrite
an existing tree, including an incomplete one. The atomic root-owned
`/etc/consolecrypt-service/<identity UUID>.json` selects software for only that
instance. Another instance starting during an update keeps its own complete
version. This software reference grants no access and does not change identity,
policy, quotas or slots. Fixed daemon, relay, verifier and systemd bootstrap
assets are installed once: an ordinary update refuses changes to them. Their
future migration requires a separate reviewed maintenance procedure.

Pointer writers hold the same root-owned per-instance flock through nofollow
expected-hash checking and atomic replacement. A competing writer gets busy or
stale denial; locks are never unlinked. This protects the software selection,
not the whole manager stop/start workflow: coordinate one maintenance operator
per instance. Non-cooperating root modifications and automatic rollback are
not supported. For a distribution-specific Ubuntu build the preflight verifies
the release and architecture recorded in the package,
the minimum GLIBC version extracted from the actual built ELF, systemd255 or
newer, and the exact private Python/helper/dependency fingerprints. Public helper
source is copied only to this operation's private temporary preflight directory;
no runtime, host feature, account or existing permission is repaired.

A failed read-only observation exits with code78 and a closed diagnostic
`service_host_or_runtime_unsupported:NN`. It never prints exception text,
private paths, source envelopes or dependency contents. Stages01вЂ“04 check
identity, input, privilege flags and the temporary namespace;05вЂ“08 check the
host/runtime and source-file metadata;09вЂ“10 verify/load the source courier and
run the original probe. Stages11вЂ“14 identify helper, dependency-file, lock and
combined-environment fingerprint mismatches;15вЂ“16 identify dependency readiness
and nonroot status;17вЂ“19 identify filesystem/PID/network sandbox refusal. Stage20
is result serialization;00 is an unclassified stage. A refusal still blocks all
persistent writes; the stage number never grants permission to skip a check.

For a new installation, select the saved SSH host and choose **Install** in
the Runner setup dialog. ConsoleCrypt transfers the matching built-in package
over that SSH connection. Once the service is running, select it for the
project and review the schedule in ConsoleCrypt.
The installed systemd service owns the approved schedule when the client exits.

Existing Ubuntu deployments with a static service account use the classic kit.
Build that kit with `python3 runner/deployment/bundle.py build --output /new/classic-service-output`.
In this configuration the operator provisions the dedicated nonroot account and
primary group `consolecrypt-service`, without supplementary privileged groups,
and its mode0700 private `/var/lib/consolecrypt-service` home. The selected SSH
login must have this SAME effective UID; owning the socket pathname alone is
insufficient. Configure its SSH key/trust through the existing reviewed SSH
setup. Existing accounts, ownership, permissions and unknown states are never
silently repaired or adopted. `/opt/cc-runtime/bin/python` must already be the
private supported Python3.12 runtime with the exact locked dependencies and
working filesystem/PID/network task isolation. There is no ambient pip fallback.

After install, choose explicit start, then select the actual Service Runner in
ConsoleCrypt. The original-peer probe and namespace checks must pass before a
separate service review and explicit confirmation. Independent bounded-offline
access expires at its original deadline (at most24h); no restart renews it.
Signed owner revocation is separate from stopping/uninstalling the process.

Updates retain all original state. Changed/unsupported policy, helper, journal,
identity or package formats stop rather than re-enroll, reset quotas, retry an
unknown slot or reconstruct authority. A partial install/update is an uncertain
maintenance outcome: inspect status and private state deliberately. Do not
report it as rolled back, purge it, or automatically rerun installation. There
is no default private-state purge or shared-bundle deletion. Reinstalling the
same keys does not undo an owner revocation.

## Session and Ansible roles on one host

The generated `install/unified-agent.yml` deploys both roles. Use the same reviewed bundle digest,
instance UUID and maintenance parameters as `service.yml`. Connect with the terminal user's
SSH login. The session role uses that user's existing systemd user manager and linger setting.
The Ansible service retains its own private keys and runs under a separate service identity.
The combined installer checks the session prerequisites before changing the service. Existing
active terminal sessions survive a repeated install of the same session binary. For a changed
binary the existing session installer checks for live sessions before replacing anything.
Use `status` and `start` from the maintenance table to start the enrolled instance.
A partial install can be inspected with `status`; use `unified-agent.yml` with the reviewed
`start` parameters to finish the session role after a completed Runner installation.

In **Automation**, choose the agent, playbook, targets and check or apply mode.
Choose **Run playbook** and confirm the review to start immediately. The agent
runs the accepted job on the server if the SSH connection drops or ConsoleCrypt
closes. Choose **Schedules** when a job should start at a specified time.
The existing restrictions on production targets, vault inputs and credential lifetimes apply.

After reopening the original unlocked ConsoleCrypt profile, open **Automation в†’ Jobs**.
ConsoleCrypt reconnects to an immediate job on its saved SSH route and retrieves
its status. A refresh reads the existing job using the original owner binding and
the signed manifest. New services return the recorded state, up to 12 recent structural events
from the journal tail and aggregate Ansible counters when available. The read never exports
raw module stdout, module arguments, or variables. Older service bundles return completion
metadata. A completed job shows its execution time and can be removed from
history. An interrupted or uncertain result is displayed as such.

## Raw artifact lifetime

Every explicitly installed UUID has its own systemd retention timer and bounded
nonroot oneshot service. The hourly/Persistent trigger checks the original
30-day raw-retention threshold even if the Desktop never reopens the service.
It uses the same immutable package, signed original policy, identity/runtime
binding and original locks. It requires positively inactive/dead service and
absent canonical cgroup. It cannot attach, stop or start a Node, mint a job,
resolve a credential or renew a policy. Active, failed, ambiguous, not-yet-due
or unsupported state refuses; that refusal is not successful raw retirement.

On an available supported host, eligible raw is handled by the next hourly
check. Persistent timers catch up after boot; no deletion while powered off,
physical secure erasure, swap or external backup lifetime is promised. Raw
output/input/template/revision retirement preserves original structured unknown
results, nonces, replay/custody and admission audit. A pinned Native summary
does not extend raw lifetime.

The current remove operation disables the Node but preserves its private state,
software and this raw-retention timer. It is deliberately not full uninstall.
Removing the software/timer or opting out of future raw maintenance is a
separate explicit operation with a retained-data policy; history is not silently
deleted to produce a clean uninstall status. The manual fixed --retire-raw
operation remains an explicit operator action, with its existing ended-policy
and actual quiescence guards. The automatic --retire-raw-inactive path accepts
only the installed UUID, never supplied approval/PID/path/join JSON.
