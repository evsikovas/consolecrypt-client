# PyYAML for native macOS Runner on Python 3.15

PyYAML 6.0.3 is distributed under MIT. Its PyPI release contains wheels through CPython 3.14. The macOS ARM64 Python 3.15 lock uses an embedded wheel containing the upstream pure Python modules and license.

- [Official PyYAML 6.0.3 source release](https://pypi.org/project/PyYAML/6.0.3/#files) · SHA-256 `d76623373421df22fb4cf8817020cbb7ef15c725b9d5e45f17e189bfc384190f`
- Wheel SHA-256 `b377f6c8f576b6dd8e2ae2452845f82bd860c301bef2cc83200f622ea91038e6`

Reproduce the wheel with `python runner/vendor/package_pyyaml.py pyyaml-6.0.3.tar.gz`. The script verifies the source archive, copies the Python modules and original license, and writes deterministic wheel metadata.

## Debian SSH Runner sandbox

The x86-64 SSH Runner on Debian 13 mounts its private build of bubblewrap in the temporary systemd unit. This build retains the upstream file-descriptor fallback for systems where the unit filters `openat2`. The distribution's binary stays installed at its original path on the host.

`bubblewrap-debian13-x86_64.gz` contains the exact `install/bundle/tools/bwrap` executable from the reviewed Debian service package. Its uncompressed SHA-256 is `2d280a3c7d37e535a449ac2212f378582e8596248b43c403b02c1d1955dbc087`. The source package hashes and build flags are in [debian_bwrap.py](../deployment/debian_bwrap.py), and the upstream and Debian notices are in [bubblewrap-licenses](bubblewrap-licenses).
