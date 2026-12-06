# Pinned experimental VT sources

This directory is used only by the additive terminal-agent experiment.
It contains runtime sources from the published crates `alacritty_terminal`
0.26.0 and `vte` 0.15.0, with their original licenses and package metadata.
Original package/file checksums are recorded in `upstream-files.json`.
`consolecrypt-ascii.patch` describes every change to those copied files.

ConsoleCrypt modifications:

- VTE `src/lib.rs`: group printable ASCII (0x20–0x7e) in ground dispatch,
  with a default per-character `Perform::print_ascii` implementation.
- VTE `src/ansi.rs`: forward ASCII runs through a default-compatible Handler
  method and preserve the final original character for REP (`CSI b`).
- Alacritty `src/term/mod.rs`: write safe spans of a row using the same cell
  template, cursor, extra metadata and occupied-row tracking. Original scalar
  input handles insert mode, non-ASCII charsets, wrapping and wide-cell cleanup.
- Cargo metadata: resolve these two local pinned crates; omit the upstream
  Alacritty external reference-test target, whose 46 MiB fixture tree is not
  copied. Runtime source and unit-test modules are retained.

No manual SIMD or unsafe memory operations were added by this patch. It does
not skip Unicode parsing, cell state, history, queries or journaling. New upstream
releases require explicit patch review and fresh differential/native tests.

Correctness checks compare 27 fragmented/adversarial workloads with an unchanged
baseline library, including 307 complete grid/cell/cursor/mode/history reports.
The patched upstream unit suites passed 54 VTE and 132 Alacritty tests using the
same dependency versions as the pilot, in an isolated test copy. The external
Alacritty reference-fixture suite was not run and is not included here.
