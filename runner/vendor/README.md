# PyYAML for native macOS Runner on Python 3.15

PyYAML 6.0.3 is distributed under MIT. Its PyPI release contains wheels through CPython 3.14. The macOS ARM64 Python 3.15 lock uses an embedded wheel containing the upstream pure Python modules and license.

- [Official PyYAML 6.0.3 source release](https://pypi.org/project/PyYAML/6.0.3/#files) · SHA-256 `d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f`
- Wheel SHA-256 `b377f6c8f576b6dd8e2ae2452845f82bd860c301bef2cc83200f622ea91038e6`

Reproduce the wheel with `python runner/vendor/package_pyyaml.py pyyaml-6.0.3.tar.gz`. The script verifies the source archive, copies the Python modules and original license, and writes deterministic wheel metadata.

## Debian SSH Runner sandbox

The x86-64 SSH Runner on Debian 13 mounts its private build of bubblewrap in the temporary systemd unit. This build retains the upstream file-descriptor fallback for systems where the unit filters `openat2`. The distribution's binary stays installed at its original path on the host.

`bubblewrap-debian13-x86_64.gz` contains the exact `install/bundle/tools/bwrap` executable from the reviewed Debian service package. Its uncompressed SHA-256 is `2d280a3c7d37e535a449ac2212f378582e8596248b43c403b02c1d1955dbc087`. The source package hashes and build flags are in [debian_bwrap.py](../deployment/debian_bwrap.py), and the upstream and Debian notices are in [bubblewrap-licenses](bubblewrap-licenses).

## Enterprise Linux 9 SSH Runner sandbox

Enterprise Linux 9 ships bubblewrap 0.6.3, which lacks the `--size` option needed to bound the worker's temporary filesystems. When a root SSH installation detects this combination on x86-64, it mounts the private 0.12.0 executable only in its transient unit. The system RPM remains responsible for the system executable. If the system version supports bounded tmpfs, the worker can use it directly.

The private binary comes from the unmodified upstream 0.12.0 source. The upstream archive SHA-256 is `9760d007363e3abba7c747489910f9f82d9fca53ba3bd3282e396fa3c97a3314`. The notices are in [bubblewrap-licenses](bubblewrap-licenses). [Source archive](https://deb.debian.org/debian/pool/main/b/bubblewrap/bubblewrap_0.12.0.orig.tar.xz)

To reproduce the binary, extract the verified archive and run the following in its source directory on Rocky 9.9 x86-64 with GCC 11.5.0-17.el9_9, meson 0.63.3-1.el9, libcap-devel 2.48 and libselinux-devel 3.6.

```sh
export SOURCE_DATE_EPOCH=1704067200
meson setup build --buildtype=release -Dassume_kernel= -Dselinux=enabled -Dman=disabled -Dtests=false -Dbash_completion=disabled -Dzsh_completion=disabled
meson compile -C build bwrap
sha256sum build/bwrap
```

The executable is 95,328 bytes, SHA-256 `5e04422f2099f9ef98679996d60a16552afac738c3db2a1c6afd056c680be1dd`. The distribution archive `bubblewrap-el9-x86_64.gz` uses gzip level 9, an empty filename, and mtime zero.
