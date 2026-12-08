# PyYAML for native macOS Runner on Python 3.15

PyYAML 6.0.3 is distributed under MIT. Its PyPI release contains wheels through CPython 3.14. The macOS ARM64 Python 3.15 lock uses an embedded wheel containing the upstream pure Python modules and license.

- [Official PyYAML 6.0.3 source release](https://pypi.org/project/PyYAML/6.0.3/#files) · SHA-256 `d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f`
- Wheel SHA-256 `b377f6c8f576b6dd8e2ae2452845f82bd860c301bef2cc83200f622ea91038e6`

Reproduce the wheel with `python runner/vendor/package_pyyaml.py pyyaml-6.0.3.tar.gz`. The script verifies the source archive, copies the Python modules and original license, and writes deterministic wheel metadata.

## Debian SSH Runner sandbox

The SSH Runner on 64-bit Debian 13 mounts its private build of bubblewrap in the temporary systemd unit. This build retains the upstream file-descriptor fallback for systems where the unit filters `openat2`.

`bubblewrap-debian13-x86_64.gz` contains the exact `install/bundle/tools/bwrap` executable from the reviewed Debian service package. Its uncompressed SHA-256 is `2d280a3c7d37e535a449ac2212f378582e8596248b43c403b02c1d1955dbc087`. The source package hashes and build flags are in [debian_bwrap.py](../deployment/debian_bwrap.py), and the upstream and Debian notices are in [bubblewrap-licenses](bubblewrap-licenses).

`bubblewrap-debian13-aarch64.gz` contains the ARM64 executable built from the same Debian sources on Debian 13 using GCC 14.2 and Meson with `SOURCE_DATE_EPOCH=1704067200`. Its uncompressed SHA-256 is `37705d55d93654a0f3d9ea08d56a5e3f306bb10a54dadb8ef984a4881db21970`. The transient SSH Runner uses this build.

## Portable GNU service sandbox

The GNU service packages ship upstream bubblewrap 0.12.0 with its file-descriptor fallback for systems that filter `openat2` inside the unit. The executable uses the host's libcap and glibc. It statically links the SELinux label routines so that it starts on Arch and can validate requested labels on SELinux systems.

| Vendor archive | Highest required glibc symbol | Uncompressed SHA-256 |
| --- | --- | --- |
| `bubblewrap-gnu-x86_64.gz` | 2.16 | `3cd630b82ad545ccd9cf0a01d8f2e4c259ea916304bdcc892add84e2fec5cf55` |
| `bubblewrap-gnu-aarch64.gz` | 2.17 | `e11182844f4a6a77ef9fd14284ff4b46de517c8a44dc6428895f7879d78790d3` |

The build used the unmodified bubblewrap tarball with SHA-256 `9760d007363e3abba7c747489910f9f82d9fca53ba3bd3282e396fa3c97a3314` and the signed CentOS 7.9 source RPM `libselinux-2.5-15.el7.src.rpm` with SHA-256 `978ed00b9c7ca78a51e0aff48070c69ebe4fbfca0e64f618627ebdbe8786a089`. The RPM contains the libselinux tarball, its distribution patch and the spec. Both licenses are included in each bundle's `notices/` directory. [Bubblewrap source](https://deb.debian.org/debian/pool/main/b/bubblewrap/bubblewrap_0.12.0.orig.tar.xz) · [CentOS libselinux source](https://vault.centos.org/7.9.2009/os/Source/SPackages/libselinux-2.5-15.el7.src.rpm) · [Bubblewrap notices](bubblewrap-licenses) · [Libselinux public-domain notice](bubblewrap-licenses/libselinux-2.5-LICENSE)

Build against the CentOS 7.9 target headers and libraries. The x86-64 build uses GCC 10 with `-march=x86-64 -mtune=generic`. The ARM64 build uses the GNU aarch64 cross compiler (GCC 15). Apply the RPM's `libselinux-rhel.patch` with `patch -p1` in libselinux-2.5, then build `src/libselinux.a` with `-std=gnu11 -O2 -fPIC -fstack-protector-strong -D_FORTIFY_SOURCE=2`. Point the Meson target's `libselinux.pc` at this archive, setting `Libs` to its absolute path followed by `-ldl -pthread`, and clearing `Requires.private`. Libcap remains a shared dependency.

Set `SOURCE_DATE_EPOCH=1704067200`. Configure Meson 0.63.3 in the bubblewrap source with `--buildtype=release -Db_pie=true -Dassume_kernel= -Dselinux=enabled -Dman=disabled -Dtests=false -Dbash_completion=disabled -Dzsh_completion=disabled`. Pass `-fstack-protector-strong -D_FORTIFY_SOURCE=2` to the compiler, and `-Wl,-z,relro,-z,now` to the linker. Build the `bwrap` target. Verify its ELF interpreter, PIE, NEEDED entries and symbol versions with `readelf -hlWdV`. Store the executable with gzip level 9, an empty filename and timestamp zero.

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
