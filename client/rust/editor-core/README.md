# ConsoleCrypt editor core

This crate works on caller-provided text snapshots. It does not open files, SSH
sessions or the clipboard. The caller must pass the currently visible buffer,
including any masking applied by the workspace.

## Bridge contract

- `editor_diff` returns JSON rows `[oldStart, oldEnd, newStart, newEnd]` with
  zero-based, half-open line intervals. The final empty line after a newline is
  significant. A null result requests the simplified comparison. The UI disables
  per-hunk reverts in that mode.
- `editor_regex` uses Rust regex syntax with multiline anchors. Each JSON row
  contains a start offset, end offset and expanded replacement. The offsets count
  UTF-16 code units for Dart. A false result indicates an invalid expression.
  A null result means the operation exceeded a limit. Never apply partial results.
- Callers must discard results after any revision change or controller swap.
  Compare and replace operate on source text before fold markers are inserted.

## Maintenance

The standalone RSCode dependency is pinned by source revision in
[vendor/rscode/README.md](vendor/rscode/README.md). When refreshing the sources,
preserve the local changes and update the bundled Flutter notice at
`client/flutter/assets/licenses/RSCODE.txt`.

Run `cargo test --locked -p cc-editor-core` from the client Rust workspace.
Changes to the public bridge API require regenerating the Flutter bindings
using the version pinned in `client/flutter/flutter_rust_bridge.yaml`.
