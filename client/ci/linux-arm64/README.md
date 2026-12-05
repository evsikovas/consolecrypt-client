# Experimental Linux ARM64 on osaka

This branch is based on `main` commit `207e0ae6663faaa960c5b8a975f9d57805cf561e`.
It does not modify the stable release workflow, publish releases, reserve release
numbers, upload to the update server, or activate an update feed.

The separate `Experimental Linux ARM64 (osaka)` workflow runs on a push affecting
its build files on `experiment/linux-arm64-osaka`, or a manual dispatch on that
branch. It accepts only the repository owner's runs, has read-only repository
permissions, and has no PR trigger. A push starts an experimental build because
GitHub does not expose a new dispatch-only workflow before it reaches the default
branch. The main branch does not need this workflow.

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

Packages are GitHub Actions artifacts retained for seven days, with checksums,
source commit, native runner identity and an experimental build receipt.
The application version stays at its source version; these are not stable builds.
Installing the DEB/RPM replaces another installed `consolecrypt` package; it is
not a separate user profile or side-by-side installation.

The runner is Ubuntu 24.04 ARM64 (glibc 2.39); the first target is Ubuntu 24.04 /
Debian 13 with a graphical desktop. The Debian package declares this glibc baseline.
Compatibility with older distributions requires a different builder and separate
runtime validation. The existing app updater recognizes only Linux x64 and does
not enable direct package updates on ARM64. No update feed is changed here.

Checks include packaging regressions, real ARM64 DEB/RPM metadata and extraction,
architecture checks for every bundled ELF, native CLI startup, dynamic dependencies,
and a real application window under private Xvfb/D-Bus. They do not replace full
feature acceptance testing or a desktop GPU test on the target machine.

After a packaging-only failure, `repackage_from` can name the full source SHA of
the saved native bundle. Recovery verifies a cache manifest, every bundled file
hash, and unchanged product source trees before skipping compilation. The artifact
receipt records both the binary source and packaging source; this is not a new
native build. A normal run writes the cache manifest before packaging. The initial
fsGroup recovery manifest was recorded from the completed binaries of run
`47516143620`, source `a69de5fa6d0bfd1be16521058e416b6ee37f9484`.

To stop accepting jobs without deleting the cache, set both `minRunners` and
`maxRunners` to zero in the Helm values. To remove the experimental scale set,
uninstall only the `cc-linux-arm64-osaka` Helm release. Keep its PVC until its
retained data is no longer needed. Do not remove the existing `consolecrypt-client`
release or the shared ARC controller.
