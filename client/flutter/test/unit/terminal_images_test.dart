import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/terminal/terminal_images.dart';
import 'package:consolecrypt/terminal/terminal_output.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:xterm/xterm.dart';

const _png =
    'iVBORw0KGgoAAAANSUhEUgAAABAAAAAYCAIAAAB8wupbAAAALUlEQVR4nGP8z4AdMOKQYGIgETCNaiACMBGjCBmMaiAGMBGlCgmMaiAG0D6UAIPJAi/CzUhrAAAAAElFTkSuQmCC';
const _st = '\x1b\\';

Future<void> _feed(TerminalImages images, String input) async {
  final frames = utf8.encode(input).map((b) => TerminalOutputFrame(Uint8List.fromList([b])));
  await for (final frame in yieldingTerminalFrames(Stream.fromIterable(frames), inlineImages: true)) {
    if (frame.graphic) {
      await images.accept(frame.text);
    } else {
      images.terminal.write(frame.text);
    }
  }
}

Future<List<int>> _pixel(TerminalImages images, int x, int y, {ui.Offset origin = ui.Offset.zero}) async {
  final recorder = ui.PictureRecorder();
  images.paint(ui.Canvas(recorder), origin, images.cell, const ui.Rect.fromLTWH(0, 0, 80, 80));
  final picture = recorder.endRecording();
  final bitmap = await picture.toImage(80, 80);
  final data = await bitmap.toByteData(format: ui.ImageByteFormat.rawRgba);
  final i = 4 * (y * 80 + x);
  final pixel = data!.buffer.asUint8List(i, 4).toList();
  bitmap.dispose();
  picture.dispose();
  return pixel;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Terminal terminal;
  late TerminalImages images;
  late List<String> replies;
  setUp(() {
    replies = [];
    terminal = Terminal(onOutput: replies.add)..resize(10, 10);
    images = TerminalImages(terminal)..cell = const ui.Size(8, 8);
  });
  tearDown(() => images.dispose());

  for (final multipart in [false, true]) {
    test('imgcat draws decoded pixels above the next prompt (multipart=$multipart)', () async {
      final first = _png.substring(0, 64), last = _png.substring(64);
      final transfer = multipart
          ? '\x1b]1337;MultipartFile=inline=1\x07\x1b]1337;FilePart=$first$_st'
                '\x1b]1337;FilePart=$last\x07\x1b]1337;FileEnd\x07'
          : '\x1b]1337;File=inline=1:$_png$_st';
      await _feed(images, '\x1b[6nheader\r\n$transfer\x1b[6n\r\nnext');
      expect(replies, ['\x1b[1;1R', '\x1b[4;3R']);
      expect(terminal.buffer.cursorY, 4);
      expect(terminal.buffer.lines[4].getText().trim(), 'next');
      expect(await _pixel(images, 3, 10), [255, 0, 0, 255]);
      expect(await _pixel(images, 13, 26), [0, 255, 0, 255]);
      terminal.write('\x1b[?1049h');
      expect(await _pixel(images, 3, 10), [0, 0, 0, 0]);
      terminal.write('\x1b[?1049l');
      expect(await _pixel(images, 3, 10), [255, 0, 0, 255]);
      terminal.write('\x1b[2J');
      expect(await _pixel(images, 3, 10), [0, 0, 0, 0]);
    });
  }

  test('legacy imgcat accepts line-wrapped base64 from a PTY', () async {
    final wrapped = '${_png.substring(0, 76)}\r\n${_png.substring(76)}';
    await _feed(images, '\x1b]1337;File=inline=1:$wrapped\x07');
    expect(await _pixel(images, 3, 5), [255, 0, 0, 255]);
  });

  test('fragmented imgcat output shares parser turns and yields during transfer', () async {
    const begin = '\x1b]1337;MultipartFile=inline=1\x07';
    const part = '\x1b]1337;FilePart=YWFh\x07';
    const end = '\x1b]1337;FileEnd\x07';
    final input = 'before$begin${part * 80}${end}after';
    var turns = 0;
    final frames = await runZoned(
      () => yieldingTerminalFrames(
        Stream.fromIterable(utf8.encode(input).map((b) => TerminalOutputFrame(Uint8List.fromList([b])))),
        inlineImages: true,
        maxCodeUnitsPerTurn: 64,
      ).toList(),
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == Duration.zero) turns++;
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );
    expect(frames.map((f) => f.text).join(), input);
    expect(frames.where((f) => f.graphic).length, 82);
    expect(turns, inInclusiveRange(20, 180));
  });

  test('icat negotiates direct transfers and parses compressed multipart RGB', () async {
    await _feed(images, '\x1b_Ga=q,i=12,s=1,v=1;AAAA$_st\x1b_Ga=q,t=f,i=13;L3RtcA==$_st');
    expect(replies, ['\x1b_Gi=12;OK$_st', '\x1b_Gi=13;ENOTSUP:direct transfer only$_st']);
    final rgb = List.generate(4 * 3 * 3, (i) => i % 3 == 2 ? 255 : 0);
    final compressed = base64.encode(zlib.encode(rgb));
    final first = compressed.substring(0, 4), last = compressed.substring(4);
    await _feed(
      images,
      '\x1b_Ga=t,f=24,s=4,v=3,o=z,i=7,m=1;$first$_st'
      '\x1b_Gm=0;$last$_st\x1b_Ga=p,i=7,c=4,r=3,C=1$_st',
    );
    expect(replies.last, '\x1b_Gi=7;OK$_st');
    expect(terminal.buffer.cursorX, 0);
    expect(await _pixel(images, 16, 12), [0, 0, 255, 255]);
    await _feed(images, '\x1b_Ga=d,d=I,i=7$_st');
    expect(await _pixel(images, 16, 12), [0, 0, 0, 0]);
  });

  test('icat displays a 128 KiB part followed by an unpadded final part', () async {
    final rgba = Uint8List(256 * 97 * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      rgba[i] = rgba[i + 3] = 255;
    }
    final data = base64.encode(rgba).replaceAll('=', '');
    const split = 128 * 1024;
    await images.accept('\x1b_Ga=T,f=32,s=256,v=97,m=1;${data.substring(0, split)}$_st');
    await images.accept('\x1b_Ga=T;${data.substring(split)}$_st');
    expect(await _pixel(images, 3, 5), [255, 0, 0, 255]);
  });

  test('scrollback keeps image placements anchored to their text row', () async {
    terminal.resize(10, 4);
    await _feed(images, 'header\r\n\x1b]1337;File=inline=1:$_png\x07\r\nnext\r\nlast');
    expect(terminal.buffer.scrollBack, greaterThan(0));
    expect(await _pixel(images, 3, 10), [255, 0, 0, 255]);
    final origin = ui.Offset(0, -terminal.buffer.scrollBack * images.cell.height);
    expect(await _pixel(images, 3, 2, origin: origin), [255, 0, 0, 255]);
  });

  test('rewriting the middle of a preview reveals the new text', () async {
    await _feed(images, '\x1b]1337;File=inline=1:$_png\x07\r\nnext');
    expect(await _pixel(images, 12, 12), [0, 255, 0, 255]);
    terminal.write('\x1b[2;4H!'); // Outside the two image columns.
    expect(await _pixel(images, 12, 12), [0, 255, 0, 255]);
    terminal.write('\x1b[2;2HX');
    expect(terminal.buffer.lines[1].getText(), contains('X'));
    expect(await _pixel(images, 12, 12), [0, 0, 0, 0]);
  });

  test('clear removes the visible tail when the image starts in scrollback', () async {
    terminal.resize(10, 4);
    await _feed(images, '\x1b]1337;File=inline=1:$_png\x07\r\nnext\r\nlast');
    final origin = ui.Offset(0, -terminal.buffer.scrollBack * images.cell.height);
    expect(await _pixel(images, 3, 2, origin: origin), [255, 0, 0, 255]);
    terminal.write('\x1b[H\x1b[2Jnew prompt');
    expect(await _pixel(images, 3, 2, origin: origin), [0, 0, 0, 0]);
  });

  test('dismissing a preview affects only visible imgcat output in the active buffer', () async {
    terminal.resize(10, 4);
    await _feed(images, '\x1b]1337;File=inline=1:$_png\x07\r\n\r\n\r\n\r\n\r\n');
    await _feed(images, '\x1b]1337;File=inline=1:$_png\x07');
    final origin = ui.Offset(0, -terminal.buffer.scrollBack * images.cell.height);
    terminal.write('\x1b[?1049h');
    images.dismissVisiblePreviews();
    terminal.write('\x1b[?1049l');
    expect(await _pixel(images, 3, 12, origin: origin), [255, 0, 0, 255]);
    images.dismissVisiblePreviews();
    expect(await _pixel(images, 3, 12, origin: origin), [0, 0, 0, 0]);
    expect(await _pixel(images, 3, 2), [255, 0, 0, 255]);
  });

  test('restoring an image from scrollback does not send stale replies into the shell', () async {
    await images.accept('\x1b_Ga=q,i=42;AAAA$_st', replay: true);
    await images.accept('\x1b_Ga=T,f=100,i=43;$_png$_st', replay: true);
    expect(replies, isEmpty);
    expect(await _pixel(images, 3, 5), [255, 0, 0, 255]);
  });

  test('ignores downloads, file references and malformed messages; resumes ordinary output', () async {
    await _feed(
      images,
      '\x1b]1337;File=inline=0:$_png\x07\x1b_Ga=T,t=f,i=9;L3RtcA==$_st'
      '\x1b_Ga=T,i=8,f=32,s=99999,v=99999;AAAA$_st\x1b]1337;File=inline=1:!!!\x07OK',
    );
    expect(terminal.buffer.lines[0].getText().trim(), 'OK');
    expect(replies.where((s) => s.contains('EINVAL')), hasLength(2));
    expect(await _pixel(images, 1, 1), [0, 0, 0, 0]);
  });
}
