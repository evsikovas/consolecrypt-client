#!/usr/bin/env python3
"""Compile the actual WAL readers and exercise mismatched page sizes.

Only the file read is stubbed: the production C function must initialize every
requested byte. A reverse-patched negative control proves the test catches the
original disclosure rather than merely checking source text or a version.
"""
import hashlib
import io
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import tarfile
import tomllib
import unittest
import urllib.request

ROOT = Path(__file__).resolve().parents[2]
COMPILER = os.environ.get('CC') or next((c for c in ['cc', 'gcc', 'clang', 'cl'] if shutil.which(c)), None)
PREFIX = r'''
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#define SQLITE_PRIVATE
#define testcase(x) ((void)0)
#define WAL_FRAME_HDRSIZE 24
typedef unsigned char u8;
typedef uint32_t u32;
typedef int64_t i64;
typedef struct { struct { int szPage; } hdr; void *pWalFd; } Wal;
static i64 walFrameOffset(u32 frame, int sz) { return 32 + (frame-1)*(sz+24); }
static int sqlite3OsRead(void *file, void *out, int count, i64 offset) {
  (void)file; (void)offset;
  memset(out, 0x42, count);
  return 0;
}
'''
SUFFIX = r'''
int main(void) {
  const int sizes[] = {512, 1024, 4096, 32768, 65536};
  u8 page[65538];
  unsigned int i, j;
  int n;
  for (i=0; i<sizeof(sizes)/sizeof(sizes[0]); i++) {
    for (j=0; j<sizeof(sizes)/sizeof(sizes[0]); j++) {
      const int walSize = sizes[i], requested = sizes[j];
      Wal wal = {{walSize == 65536 ? 1 : walSize}, 0};
      memset(page, 0xa5, sizeof(page));
      if (sqlite3WalReadFrame(&wal, 2, requested, page+1) != 0) return 1;
      if (page[0] != 0xa5 || page[requested+1] != 0xa5) return 2;
      for (n=0; n<requested; n++) {
        if (page[n+1] != (n<walSize ? 0x42 : 0)) {
          fprintf(stderr, "uninitialized WAL tail: wal=%d requested=%d byte=%d\n", walSize, requested, n);
          return 3;
        }
      }
    }
  }
  return 0;
}
'''


def locked_sources():
    """Resolve the SQLCipher bundled by libsqlite3-sys, not the WASM copy."""
    packages = tomllib.loads((ROOT / 'client/rust/Cargo.lock').read_text(encoding='utf-8'))['package']
    sqlite, = (p for p in packages if p['name'] == 'libsqlite3-sys')
    cipher, = (p for p in packages if p['name'] == 'sqlcipher-src' and any(
        dep in (p['name'], f"{p['name']} {p['version']}") for dep in sqlite['dependencies']))
    return [(sqlite, 'sqlite3/sqlite3.c'), (cipher, 'sqlcipher/sqlcipher.c')]


def registry_source(package, member):
    """Read a single C file from a checksum-verified Cargo archive without extracting it."""
    if package['source'] != 'registry+https://github.com/rust-lang/crates.io-index':
        raise ValueError('expected a crates.io package')
    name = package['name']
    directory = f"{name}-{package['version']}"
    filename = f'{directory}.crate'
    cache = Path(os.environ.get('CARGO_HOME', Path.home() / '.cargo')) / 'registry/cache'
    archive = next(cache.glob(f'*/{filename}'), None)
    if archive:
        data = archive.read_bytes()
    else:
        # The audit job can run before Cargo has fetched the client graph.
        with urllib.request.urlopen(f'https://static.crates.io/crates/{name}/{filename}', timeout=90) as r:
            data = r.read()
    if hashlib.sha256(data).hexdigest() != package['checksum']:
        raise ValueError(f'checksum mismatch for {filename}')
    with tarfile.open(fileobj=io.BytesIO(data), mode='r:gz') as crate:
        return crate.extractfile(f'{directory}/{member}').read().decode('utf-8')


@unittest.skipUnless(COMPILER, 'C compiler required for WAL regression')
class SQLiteWalBackportTests(unittest.TestCase):
    def compile_and_run(self, function):
        with tempfile.TemporaryDirectory(prefix='cc-sqlite-wal-') as temp:
            root = Path(temp)
            source = root / 'wal.c'
            source.write_text(PREFIX + function + SUFFIX)
            output = root / ('wal.exe' if os.name == 'nt' else 'wal')
            if Path(COMPILER).stem.lower() == 'cl':
                command = [COMPILER, '/nologo', '/O2', str(source), '/Fe:' + str(output)]
            else:
                command = [COMPILER, '-O2', '-std=c99', str(source), '-o', str(output)]
            build = subprocess.run(command, cwd=root, capture_output=True, text=True, timeout=120)
            self.assertEqual(build.returncode, 0, build.stdout + build.stderr)
            return subprocess.run([str(output)], cwd=root, capture_output=True, text=True, timeout=15)

    def test_both_bundled_readers_zero_tail_and_negative_control_detects_original_bug(self):
        for package, member in locked_sources():
            with self.subTest(engine=package['name']):
                source = registry_source(package, member)
                function = re.search(r'SQLITE_PRIVATE int sqlite3WalReadFrame\(\n.*?\n}\n', source, re.S).group()
                fixed = self.compile_and_run(function)
                self.assertEqual(fixed.returncode, 0, fixed.stderr)
                original = function.replace('  if( nOut>sz ){\n    memset(pOut+sz, 0, nOut-sz);\n    nOut = sz;\n  }\n', '')
                original = original.replace('pOut, nOut, iOffset);', 'pOut, (nOut>sz ? sz : nOut), iOffset);')
                self.assertNotEqual(original, function)
                negative = self.compile_and_run(original)
                self.assertEqual(negative.returncode, 3, negative.stderr)
                self.assertIn('uninitialized WAL tail', negative.stderr)


if __name__ == '__main__':
    unittest.main()
