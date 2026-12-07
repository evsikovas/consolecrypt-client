"""Build the Debian sandbox with its upstream safe path-resolution fallback."""
import hashlib
import shutil
import subprocess
import tempfile
import urllib.request
from pathlib import Path

# SHA256 from Debian trixie's signed Sources index.
SOURCES = {
    'bubblewrap_0.12.0-1~deb13u1.dsc': '1abef77e6c35ce6c48c8969d31bffcc7a589bfd8e8fea9284fd8d77750f01d39',
    'bubblewrap_0.12.0.orig.tar.xz': '9760d007363e3abba7c747489910f9f82d9fca53ba3bd3282e396fa3c97a3314',
    'bubblewrap_0.12.0-1~deb13u1.debian.tar.xz': '7b54f121aebf5d4b38360ea728274c26fa471582bc3e6658379b679ecd8b5a2f',
}


def build(source, bundle):
    archives = source / 'debian-bubblewrap'
    archives.mkdir()
    for name, digest in SOURCES.items():
        with urllib.request.urlopen('https://deb.debian.org/debian/pool/main/b/bubblewrap/' + name,
                                    timeout=60) as response:
            data = response.read(1024 * 1024 + 1)
        if len(data) > 1024 * 1024 or hashlib.sha256(data).hexdigest() != digest:
            raise ValueError('Debian bubblewrap source checksum mismatch')
        (archives / name).write_bytes(data)
    with tempfile.TemporaryDirectory() as work:
        tree = Path(work) / 'src'
        subprocess.run(['dpkg-source', '-x', archives / 'bubblewrap_0.12.0-1~deb13u1.dsc', tree], check=True)
        # DynamicUser filters openat2. Keep the upstream descriptor-based
        # fallback compiled in and retain the standard sandbox restrictions.
        subprocess.run(['meson', 'setup', 'build', '--buildtype=release', '-Dassume_kernel=',
                        '-Dselinux=enabled', '-Dman=disabled', '-Dtests=false',
                        '-Dbash_completion=disabled', '-Dzsh_completion=disabled'], cwd=tree, check=True)
        subprocess.run(['meson', 'compile', '-C', 'build', 'bwrap'], cwd=tree, check=True)
        (bundle / 'tools').mkdir()
        binary = bundle / 'tools/bwrap'
        shutil.copyfile(tree / 'build/bwrap', binary)
        binary.chmod(0o555)
        notices = bundle / 'notices/bubblewrap-0.12.0'
        notices.mkdir(parents=True)
        for name in ('COPYING', 'COPYING.LIB', 'LICENSE'):
            shutil.copyfile(tree / name, notices / name)
        shutil.copyfile(tree / 'debian/copyright', notices / 'copyright')
