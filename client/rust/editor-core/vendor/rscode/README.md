Adapted from https://github.com/rokartur/rscode/tree/72cf322b42c84f2dd86bdcc3eaf324fd995d5351
Sources: native/crates/diff/src and native/crates/app/src/editor/find/replace_pattern.rs.
ConsoleCrypt supplies a standalone manifest and omits the upstream VS Code checkout
build script and tests requiring external fixtures or Oniguruma. See LICENSE.txt and NOTICE.txt.
The Flutter editor also adapts minimap layout and SCM groups from native/crates/app/src/editor/minimap.rs
and workbench/{minimap_view,scm_view,scm_actions,scm_graph_view}.rs. Git operations use
ConsoleCrypt's own local and SSH transports.
