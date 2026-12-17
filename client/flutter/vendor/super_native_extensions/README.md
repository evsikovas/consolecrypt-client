# super_native_extensions

This plugin contains native functionality for [`super_clipboard`](https://pub.dev/packages/super_clipboard) and [`super_drag_and_drop`](https://pub.dev/packages/super_drag_and_drop).

The native plugin has its own Rust lockfile. Its Linux build uses GTK3 and
GLib bindings from crates.io. Run `client/scripts/security-linux.sh` from the
repository root to test the GLib iterator in release mode and exercise the
clipboard, drag targets and menu activation under Xvfb. The message-channel
derive macro is maintained separately in `../security`.
