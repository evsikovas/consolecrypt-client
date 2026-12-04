// Run from client/flutter: flutter test tool/render_brand.dart
// Generates app icons directly from the original vector painter, never from
// resized raster artwork. No fonts or external design dependencies are needed.
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:consolecrypt/app/brand.dart';
import 'package:consolecrypt/app/theme/glass_palette.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

Future<Uint8List> iconPng(int size, {required bool mac, bool terminal = false}) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  canvas.scale(size / 1024);
  final bounds = mac ? const Rect.fromLTWH(100, 100, 824, 824) : const Rect.fromLTWH(24, 24, 976, 976);
  final shape = RRect.fromRectAndRadius(bounds, Radius.circular(bounds.width * .224));
  canvas.drawRRect(
    shape.shift(const Offset(0, 14)),
    Paint()
      ..color = const Color(0x33000000)
      ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 18),
  );
  canvas.drawRRect(
    shape,
    Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0xff30343b), Color(0xff17191e), Color(0xff0b0c0f)],
      ).createShader(bounds),
  );
  canvas.drawRRect(
    shape.deflate(1.5),
    Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..shader = const LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [Color(0x667b808b), Color(0x00262a32), Color(0x444b5059)],
      ).createShader(bounds),
  );
  final glyphSize = bounds.width * .68;
  canvas.translate((1024 - glyphSize) / 2, (1024 - glyphSize) / 2);
  BrandSymbolPainter(color: GlassPalette.brandBlue, terminal: terminal).paint(canvas, Size.square(glyphSize));
  final picture = recorder.endRecording();
  final image = await picture.toImage(size, size);
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return data;
}

/// The launch-screen mark: the brand symbol alone on a transparent canvas
/// (the screen behind it is dark), [points] wide at [scale]x.
Future<Uint8List> launchPng(int points, int scale) async {
  final size = points * scale;
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  const BrandSymbolPainter(color: GlassPalette.brandBlue).paint(canvas, Size.square(size.toDouble()));
  final picture = recorder.endRecording();
  final image = await picture.toImage(size, size);
  final data = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return data;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('render launch-screen marks from the shared vector', () async {
    for (final scale in [1, 2, 3]) {
      final suffix = scale == 1 ? '' : '@${scale}x';
      await File('ios/Runner/Assets.xcassets/LaunchImage.imageset/LaunchImage$suffix.png')
          .writeAsBytes(await launchPng(120, scale));
    }
    // Android before 12 (12+ shows the launcher icon itself).
    for (final entry in {'mdpi': 1.0, 'hdpi': 1.5, 'xhdpi': 2.0, 'xxhdpi': 3.0, 'xxxhdpi': 4.0}.entries) {
      final dir = Directory('android/app/src/main/res/drawable-${entry.key}')..createSync();
      final size = (96 * entry.value).round();
      final recorder = ui.PictureRecorder();
      const BrandSymbolPainter(color: GlassPalette.brandBlue).paint(Canvas(recorder), Size.square(size.toDouble()));
      final picture = recorder.endRecording();
      final image = await picture.toImage(size, size);
      final bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      await File('${dir.path}/launch_mark.png').writeAsBytes(bytes);
    }
  });

  test('render app-icon assets from the shared vector', () async {
    for (final size in [16, 32, 64, 128, 256, 512, 1024]) {
      await File('macos/Runner/Assets.xcassets/AppIcon.appiconset/app_icon_$size.png')
          .writeAsBytes(await iconPng(size, mac: true));
    }
    for (final entry in {'mdpi': 48, 'hdpi': 72, 'xhdpi': 96, 'xxhdpi': 144, 'xxxhdpi': 192}.entries) {
      await File('android/app/src/main/res/mipmap-${entry.key}/ic_launcher.png')
          .writeAsBytes(await iconPng(entry.value, mac: false));
    }
    await renderWindowsIcon('app_icon', terminal: false);
  });

  test('render standalone terminal icons from the shared vector', () async {
    // ICNS chunks store the pixel size and Retina scale in their four-byte type.
    final chunks = BytesBuilder();
    for (final (size, types) in [
      (16, ['icp4']),
      (32, ['icp5', 'ic11']),
      (64, ['ic12']),
      (128, ['ic07']),
      (256, ['ic08', 'ic13']),
      (512, ['ic09', 'ic14']),
      (1024, ['ic10']),
    ]) {
      final png = await iconPng(size, mac: true, terminal: true);
      for (final type in types) {
        chunks.add(type.codeUnits);
        chunks.add((ByteData(4)..setUint32(0, 8 + png.length)).buffer.asUint8List());
        chunks.add(png);
      }
    }
    final icns = BytesBuilder()
      ..add('icns'.codeUnits)
      ..add((ByteData(4)..setUint32(0, 8 + chunks.length)).buffer.asUint8List())
      ..add(chunks.takeBytes());
    await File('macos/Runner/TerminalIcon.icns').writeAsBytes(icns.takeBytes());
    await renderWindowsIcon('terminal_icon', terminal: true);
  });
}

Future<void> renderWindowsIcon(String name, {required bool terminal}) async {
  const sizes = [16, 24, 32, 48, 64, 128, 256];
  final images = <Uint8List>[];
  for (final size in sizes) {
    images.add(await iconPng(size, mac: false, terminal: terminal));
  }
  final header = ByteData(6 + 16 * sizes.length)
    ..setUint16(2, 1, Endian.little)
    ..setUint16(4, sizes.length, Endian.little);
  var offset = header.lengthInBytes;
  for (var i = 0; i < sizes.length; i++) {
    final at = 6 + 16 * i;
    header
      ..setUint8(at, sizes[i] % 256)
      ..setUint8(at + 1, sizes[i] % 256)
      ..setUint16(at + 4, 1, Endian.little)
      ..setUint16(at + 6, 32, Endian.little)
      ..setUint32(at + 8, images[i].length, Endian.little)
      ..setUint32(at + 12, offset, Endian.little);
    offset += images[i].length;
  }
  final ico = BytesBuilder()..add(header.buffer.asUint8List());
  for (final image in images) {
    ico.add(image);
  }
  await File('windows/runner/resources/$name.ico').writeAsBytes(ico.takeBytes());
}
