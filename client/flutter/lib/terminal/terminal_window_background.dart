import 'dart:async';

import 'package:consolecrypt/app/platform.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Enable native per-pixel composition when the terminal background needs it.
class TerminalWindowBackground extends ConsumerStatefulWidget {
  const TerminalWindowBackground({required this.child, super.key});
  final Widget child;

  @override
  ConsumerState<TerminalWindowBackground> createState() => _TerminalWindowBackgroundState();
}

class _TerminalWindowBackgroundState extends ConsumerState<TerminalWindowBackground> {
  @override
  void initState() {
    super.initState();
    if (!AppPlatform.isMobile) {
      ref.listenManual(
        localSettingsProvider.select(
          (s) =>
              s.value?.terminalWindowTransparency ??
              ref.read(settingsServiceProvider).currentLocal.terminalWindowTransparency,
        ),
        (previous, next) {
          if ((next > 0) != ((previous ?? 0) > 0)) {
            unawaited(_applyTransparency(next));
          }
        },
        fireImmediately: true,
      );
    }
  }

  Future<void> _applyTransparency(int percent) async {
    try {
      await const MethodChannel('consolecrypt/window').invokeMethod<void>('setTerminalWindowTransparency', percent);
    } on MissingPluginException {
      // Widget tests and embedders without a transparent framebuffer.
    } on PlatformException {
      if (mounted) showSnack(context, context.l10n.terminalWindowTransparencyError, error: true);
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
