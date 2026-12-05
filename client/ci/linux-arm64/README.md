# Linux ARM64 on osaka (experimental target)

The client tag release workflow calls `linux-arm64-osaka.yml` after its hosted
tag/ancestry and dependency checks. It builds the same tagged commit as the other
platforms on the native ARM64 runner. The publisher waits for ARM64 and requires
both `linux-arm64.deb` and `linux-arm64.rpm`, with the shared release version and
an independently reserved build number. Missing or failed ARM64 packages block
publication. The target remains experimental and requires glibc 2.39 or newer.

The separate `Linux ARM64 (osaka)` workflow also runs on a push affecting
its build files on `experiment/linux-arm64-osaka`, or a manual dispatch on that
branch, or a manual dispatch from `main`. Standalone experiments accept only
the repository owner's runs. The reusable release job accepts only validated
tag pushes or the main-only unpublished release candidate. It has read-only
repository permissions and no PR trigger. The parent release workflow performs
publication; a standalone ARM64 run only uploads an Actions artifact.

## Runner

ARC 0.15.1 already runs in this homelab. The separate scale set
`cc-linux-arm64-osaka` uses its existing GitHub App secret reference, without
embedding credentials in Git, Helm arguments or the runner filesystem. It runs
only on `osaka`, tolerates its ARM64 taint, and allows one ephemeral runner at a
time. It has no host mounts, Docker socket or Kubernetes API token. Memory is
limited to 7 GiB and each Cargo process to two build jobs. Its separate local-path
PVC retains toolchains, dependency downloads and Cargo outputs between attempts.
The CLI reuses Cargokit's native ARM64 target directory and toolchain so shared
dependencies can be reused instead of compiled into a second target tree.
local-path's requested size is not a filesystem quota; monitor node free space.

```sh
kubectl --context homelab apply -f client/ci/linux-arm64/cache-pvc.yaml
helm --kube-context homelab upgrade --install cc-linux-arm64-osaka \
  oci://ghcr.io/actions/actions-runner-controller-charts/gha-runner-scale-set \
  --version 0.15.1 --namespace arc-runners \
  --values client/ci/linux-arm64/runner-values.yaml
```

The listener is on the control-plane node; actual compilation is on `osaka`.
The scale set idles at zero runners. The workflow timeout is six hours, including
at most 45 minutes for first-time SDK preparation. No service is exposed publicly.

## Packages and limits

Packages are GitHub Actions artifacts retained for 30 days, with checksums,
source commit, native runner identity and an experimental build receipt.
Standalone experiments keep the source version. Release candidates reserve a
`linux-arm64` build number, synchronize Dart/native version metadata, and always
compile their own checkout. They never reuse `repackage_from`. A tag release
publishes both installers and their hashes alongside the other platforms.
Installing the DEB/RPM replaces another installed `consolecrypt` package; it is
not a separate user profile or side-by-side installation.

The runner is Ubuntu 24.04 ARM64 (glibc 2.39); the first target is Ubuntu 24.04 /
Debian 13 with a graphical desktop. The Debian package declares this glibc baseline.
Compatibility with older distributions requires a different builder and separate
runtime validation. The existing app updater recognizes only Linux x64 and does
not enable direct package updates on ARM64. Install ARM64 updates from the GitHub
release or download page; signed update feeds are unchanged.

Checks include packaging regressions, real ARM64 DEB/RPM metadata and extraction,
architecture checks for every bundled ELF, native CLI startup, dynamic dependencies,
and a real application window under private Xvfb/D-Bus. They do not replace full
feature acceptance testing or a desktop GPU test on the target machine.

After a packaging-only failure, `repackage_from` can name the full source SHA of
the saved native bundle. Recovery verifies a cache manifest, every bundled file
hash, and unchanged product source trees before skipping compilation. The cache
also has to match the current full application version, including its build number;
this prevents an experiment from relabeling binaries from a numbered release.
Older cache manifests without a version require a normal native build.
The artifact receipt records both the binary source and packaging source; this is not a new
native build. A normal run writes the cache manifest before packaging. The initial
fsGroup recovery manifest was recorded from the completed binaries of run
`47516143620`, source `a69de5fa6d0bfd1be16521058e416b6ee37f9484`.

To stop accepting jobs without deleting the cache, set both `minRunners` and
`maxRunners` to zero in the Helm values. To remove the experimental scale set,
uninstall only the `cc-linux-arm64-osaka` Helm release. Keep its PVC until its
retained data is no longer needed. Do not remove the existing `consolecrypt-client`
release or the shared ARC controller.
