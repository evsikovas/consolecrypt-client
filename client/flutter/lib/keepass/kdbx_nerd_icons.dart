import 'dart:ui' as ui;

import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/nerd_symbols.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _tint = Color(0xff5386dd);

Future<Uint8List?> chooseKdbxNerdIcon(BuildContext context) async {
  final code = await showDialog<int>(
    context: context,
    builder: (context) => Dialog(
      child: SizedBox(
        width: 512,
        height: MediaQuery.sizeOf(context).height.clamp(200, 540).toDouble() * .8,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(context.l10n.keepassNerdIconTitle, style: Theme.of(context).textTheme.titleMedium),
              const SizedBox(height: 8),
              Expanded(child: NerdSymbolGrid(onSelected: (code) => Navigator.pop(context, code))),
              Align(
                alignment: AlignmentDirectional.centerEnd,
                child: TextButton(onPressed: () => Navigator.pop(context), child: Text(context.l10n.commonCancel)),
              ),
            ],
          ),
        ),
      ),
    ),
  );
  if (code == null || !context.mounted) return null;
  final recorder = ui.PictureRecorder();
  final painter = TextPainter(
    text: TextSpan(
      text: String.fromCharCode(code),
      style: const TextStyle(fontFamily: nerdSymbolFontFamily, fontSize: 32, color: _tint),
    ),
    textDirection: TextDirection.ltr,
  )..layout();
  painter.paint(Canvas(recorder), Offset((48 - painter.width) / 2, (48 - painter.height) / 2));
  final picture = recorder.endRecording();
  painter.dispose();
  try {
    final image = await picture.toImage(48, 48);
    try {
      return (await image.toByteData(format: ui.ImageByteFormat.png))?.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}
