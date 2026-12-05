import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:xterm/xterm.dart';

const _maxBytes = 16 * 1024 * 1024;
const _maxPixels = 16 * 1024 * 1024;

/// Direct-data graphics for a single local PTY. No escape sequence opens a
/// file, resolves a URL or accesses shared memory on the user's machine.
final class TerminalImages {
  TerminalImages(this.terminal);
  final Terminal terminal;
  ui.Size cell = const ui.Size(8, 16);
  final _images = <_Picture>[];
  _Transfer? _transfer;
  _Transfer? _multipart;
  bool _disposed = false;

  /// A completed image pauses the output subscription until its dimensions
  /// are known. The following prompt must land *after* the picture.
  Future<void>? accept(String token, {bool replay = false}) {
    if (_disposed) return null;
    const multipart = '\x1b]1337;MultipartFile=', part = '\x1b]1337;FilePart=';
    if (token.startsWith(multipart) || token.startsWith(part) || token.startsWith('\x1b]1337;FileEnd')) {
      final end = token.length - (token.endsWith('\x07') ? 1 : 2);
      if (token.startsWith(multipart)) {
        _multipart = null;
        if (end > 4096) return null;
        final options = _options(token.substring(multipart.length, end), ';');
        if (options['inline'] == '1') _multipart = _Transfer(options);
      } else if (token.startsWith(part)) {
        final transfer = _multipart;
        if (transfer == null) return null;
        try {
          transfer.append(token.substring(part.length, end), chunkLimit: 2 * 1024 * 1024);
        } on FormatException {
          _multipart = null;
        }
      } else {
        final transfer = _multipart;
        _multipart = null;
        if (transfer != null) return _finish(transfer.data.takeBytes(), transfer.options, kitty: false);
      }
      return null;
    }
    if (token.startsWith('\x1b]1337;File=')) {
      final end = token.length - (token.endsWith('\x07') ? 1 : 2);
      final colon = token.indexOf(':', 12);
      if (colon < 0 || colon > 4096 || colon >= end) return null;
      final options = _options(token.substring(12, colon), ';');
      if (options['inline'] != '1') return null;
      return _displayEncoded(token.substring(colon + 1, end), options);
    }
    if (!token.startsWith('\x1b_G') || !token.endsWith('\x1b\\')) return null;
    final end = token.length - 2;
    final split = token.indexOf(';', 3);
    final head = split < 0 ? end : split;
    if (head > 512 || head < 3) return null;
    final options = _options(token.substring(3, head), ',');
    // Rebuild the picture when restoring scrollback. A past probe must not
    // write a response into the currently running shell.
    if (replay) options['q'] = '2';
    final action = options['a'] ?? 't';
    if (action == 'q') {
      _reply(options, (options['t'] ?? 'd') == 'd' ? 'OK' : 'ENOTSUP:direct transfer only'); // l10n-ignore: Kitty protocol reply.
      return null;
    }
    if (action == 'd') {
      final mode = options['d'] ?? 'a';
      if (mode.toLowerCase() == 'a' || mode.toLowerCase() == 'i') {
        final id = _number(options, 'i');
        for (final entry in _images.toList()) {
          if (mode.toLowerCase() == 'a' || entry.id == id) _remove(entry);
        }
        terminal.notifyListeners();
      }
      return null;
    }
    if (action == 'p') {
      final id = _number(options, 'i');
      final entry = _images.where((e) => id > 0 && e.id == id).lastOrNull;
      if (entry != null) _place(entry, options, kitty: true);
      _reply(options, entry == null ? 'ENOENT:unknown image' : 'OK'); // l10n-ignore: Kitty protocol reply.
      return null;
    }
    if (action != 'T' && action != 't') return null;
    final transfer = _transfer ??= _Transfer(options);
    if ((transfer.options['t'] ?? 'd') != 'd') transfer.invalid = true;
    if (!transfer.invalid && split >= 0) {
      try {
        transfer.append(token.substring(split + 1, end), allowUnpadded: options['m'] != '1');
      } on FormatException {
        transfer.invalid = true;
        transfer.data.clear();
      }
    }
    if (options['m'] == '1') return null;
    _transfer = null;
    if (transfer.invalid) {
      _reply(transfer.options, 'EINVAL:unsupported image transfer'); // l10n-ignore: Kitty protocol reply.
      return null;
    }
    return _finish(transfer.data.takeBytes(), transfer.options, kitty: true);
  }

  static Map<String, String> _options(String header, String separator) => {
    for (final part in header.split(separator))
      if (part.indexOf('=') > 0) part.substring(0, part.indexOf('=')): part.substring(part.indexOf('=') + 1),
  };

  static int _number(Map<String, String> options, String key) => int.tryParse(options[key] ?? '') ?? 0;

  void _reply(Map<String, String> options, String status) {
    final id = _number(options, 'i');
    final quiet = _number(options, 'q');
    if (_disposed || id <= 0 || id > 0xffffffff || quiet >= 2 || (quiet == 1 && status == 'OK')) return;
    terminal.onOutput?.call('\x1b_Gi=$id;$status\x1b\\');
  }

  Future<void> _displayEncoded(String text, Map<String, String> options) async {
    try {
      // Some base64 utilities wrap at 76 columns. A PTY can turn LF into CRLF.
      if (text.contains('\n')) text = text.replaceAll('\n', '').replaceAll('\r', '');
      await _finish(base64.decode(text), options, kitty: false);
    } on FormatException {
      // Ignore malformed inline data and continue with the following text.
    }
  }

  Future<void> _finish(Uint8List bytes, Map<String, String> options, {required bool kitty}) async {
    ui.ImmutableBuffer? memory;
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      if (bytes.isEmpty || bytes.length > _maxBytes) throw const FormatException();
      final format = kitty ? int.tryParse(options['f'] ?? '32') : 100;
      if (kitty && options.containsKey('o')) {
        if (options['o'] != 'z') throw const FormatException();
        bytes = _inflate(bytes);
      }
      if (format == 100) {
        memory = await ui.ImmutableBuffer.fromUint8List(bytes);
        descriptor = await ui.ImageDescriptor.encoded(memory);
      } else {
        final w = _number(options, 's'), h = _number(options, 'v');
        final stride = format == 24 ? 3 : 4;
        if ((format != 24 && format != 32) || !_fits(w, h) || bytes.length != w * h * stride) {
          throw const FormatException();
        }
        final rgba = Uint8List(w * h * 4);
        for (int i = 0, j = 0; i < bytes.length; i += stride, j += 4) {
          final a = stride == 3 ? 255 : bytes[i + 3];
          rgba[j] = (bytes[i] * a + 127) ~/ 255;
          rgba[j + 1] = (bytes[i + 1] * a + 127) ~/ 255;
          rgba[j + 2] = (bytes[i + 2] * a + 127) ~/ 255;
          rgba[j + 3] = a;
        }
        memory = await ui.ImmutableBuffer.fromUint8List(rgba);
        descriptor = ui.ImageDescriptor.raw(memory, width: w, height: h, pixelFormat: ui.PixelFormat.rgba8888);
      }
      if (_disposed) return;
      if (!_fits(descriptor.width, descriptor.height)) throw const FormatException();
      codec = await descriptor.instantiateCodec();
      final frame = await codec.getNextFrame();
      if (_disposed) {
        frame.image.dispose();
        return;
      }
      final entry = _Picture(frame.image, kitty ? _number(options, 'i') : 0, kitty: kitty);
      if (entry.id > 0) {
        for (final old in _images.where((e) => e.id == entry.id).toList()) {
          _remove(old);
        }
      }
      _images.add(entry);
      var pixels = _images.fold(0, (n, e) => n + e.image.width * e.image.height);
      while (_images.length > 32 || pixels > _maxPixels) {
        final first = _images.first;
        pixels -= first.image.width * first.image.height;
        _remove(first);
      }
      if (!kitty || options['a'] == 'T') _place(entry, options, kitty: kitty);
      if (kitty) _reply(options, 'OK');
    } on Exception {
      if (kitty) _reply(options, 'EINVAL:invalid image'); // l10n-ignore: Kitty protocol reply.
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      memory?.dispose();
    }
  }

  static bool _fits(int w, int h) => w > 0 && h > 0 && w <= 16384 && h <= 16384 && w * h <= _maxPixels;

  static Uint8List _inflate(Uint8List input) {
    final sink = _CappedBytes();
    final inflater = zlib.decoder.startChunkedConversion(sink);
    for (var i = 0; i < input.length; i += 1024) {
      inflater.add(Uint8List.sublistView(input, i, math.min(i + 1024, input.length)));
    }
    inflater.close();
    return sink.bytes.takeBytes();
  }

  void _place(_Picture entry, Map<String, String> opts, {required bool kitty}) {
    final buf = terminal.buffer;
    final columns = terminal.viewWidth - buf.cursorX;
    final maxW = columns * cell.width, maxH = terminal.viewHeight * cell.height;
    double? dimension(String? value, double unit, double available) {
      if (value == null || value == 'auto') return null;
      final match = RegExp(r'^(\d{1,8})(px|%)?$').firstMatch(value);
      if (match == null) return null;
      final n = double.parse(match[1]!);
      return n == 0
          ? null
          : n *
                (match[2] == '%'
                    ? available / 100
                    : match[2] == 'px'
                    ? 1
                    : unit);
    }

    final w = dimension(opts[kitty ? 'c' : 'width'], cell.width, maxW);
    final h = dimension(opts[kitty ? 'r' : 'height'], cell.height, maxH);
    final iw = entry.image.width.toDouble(), ih = entry.image.height.toDouble();
    var scale = w != null
        ? w / iw
        : h != null
        ? h / ih
        : 1.0;
    if (w != null && h != null) scale = math.min(scale, h / ih);
    scale = math.min(scale, math.min(maxW / iw, maxH / ih));
    final stretch = !kitty && opts['preserveAspectRatio'] == '0';
    final width = stretch && w != null ? math.min(w, maxW) : iw * scale;
    final height = stretch && h != null ? math.min(h, maxH) : ih * scale;
    final dx = kitty ? _number(opts, 'X').clamp(0, cell.width.ceil() - 1) / cell.width : 0.0;
    final dy = kitty ? _number(opts, 'Y').clamp(0, cell.height.ceil() - 1) / cell.height : 0.0;
    final cells = ui.Rect.fromLTWH(dx, dy, width / cell.width, height / cell.height);
    final first = buf.currentLine.createAnchor(buf.cursorX, invalidateOnErase: true, columns: cells.right.ceil());
    if (!kitty || opts['C'] != '1') {
      for (int i = 1; i < cells.bottom.ceil(); i++) {
        buf.index();
      }
      buf.setCursorX(buf.cursorX + (dx + width / cell.width).ceil());
    }
    if (first.attached) {
      final rows = [
        first,
        for (var row = 1; row < cells.bottom.ceil() && first.y + row < buf.height; row++)
          buf.lines[first.y + row].createAnchor(first.x, invalidateOnErase: true, columns: cells.right.ceil()),
      ];
      if (entry.placements.length >= 32) entry.placements.removeAt(0).dispose();
      entry.placements.add(_Placement(buf, rows, cells));
    }
    terminal.notifyListeners();
  }

  void dismissVisiblePreviews() {
    final buffer = terminal.buffer;
    final top = buffer.scrollBack;
    var changed = false;
    for (final entry in _images.toList()) {
      if (entry.kitty) continue;
      if (entry.placements.any((p) => p.buffer == buffer && p.rows.any((row) => row.attached && row.y >= top))) {
        _remove(entry);
        changed = true;
      }
    }
    if (changed) terminal.notifyListeners();
  }

  void paint(ui.Canvas canvas, ui.Offset origin, ui.Size cellSize, ui.Rect viewport) {
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
    for (final entry in _images) {
      for (final p in entry.placements) {
        if (p.buffer != terminal.buffer || !p.intact) continue;
        final anchor = p.rows.first;
        final r = p.cells;
        final dest = ui.Rect.fromLTWH(
          origin.dx + (anchor.x + r.left) * cellSize.width,
          origin.dy + (anchor.y + r.top) * cellSize.height,
          r.width * cellSize.width,
          r.height * cellSize.height,
        );
        if (dest.overlaps(viewport)) {
          canvas.drawImageRect(
            entry.image,
            ui.Rect.fromLTWH(0, 0, entry.image.width.toDouble(), entry.image.height.toDouble()),
            dest,
            paint,
          );
        }
      }
    }
  }

  void _remove(_Picture picture) {
    for (final p in picture.placements) {
      p.dispose();
    }
    picture.image.dispose();
    _images.remove(picture);
  }

  void dispose() {
    _disposed = true;
    _transfer = null;
    _multipart = null;
    while (_images.isNotEmpty) {
      _remove(_images.last);
    }
  }
}

final class _Picture {
  _Picture(this.image, this.id, {required this.kitty});
  final ui.Image image;
  final int id;
  final bool kitty;
  final placements = <_Placement>[];
}

final class _Placement {
  _Placement(this.buffer, this.rows, this.cells);
  final Buffer buffer;
  final List<CellAnchor> rows;
  final ui.Rect cells;

  bool get intact {
    final first = rows.first;
    for (var i = 0; i < rows.length; i++) {
      if (!rows[i].attached || rows[i].x != first.x || rows[i].y != first.y + i) return false;
    }
    return true;
  }

  void dispose() {
    for (final row in rows) {
      row.dispose();
    }
  }
}

final class _Transfer {
  _Transfer(this.options);
  final Map<String, String> options;
  final data = BytesBuilder();
  bool invalid = false;
  // Current kitten icat can send 128 KiB of base64 in one direct-transfer APC.
  void append(String encoded, {int chunkLimit = 128 * 1024, bool allowUnpadded = false}) {
    if (encoded.length > chunkLimit) throw const FormatException();
    if (allowUnpadded && encoded.length % 4 != 0) {
      encoded = encoded.padRight(((encoded.length + 3) ~/ 4) * 4, '=');
    }
    final chunk = base64.decode(encoded);
    if (data.length + chunk.length > _maxBytes) throw const FormatException();
    if (chunk.isNotEmpty) data.add(chunk);
  }
}

final class _CappedBytes implements Sink<List<int>> {
  final bytes = BytesBuilder(copy: false);
  @override
  void add(List<int> data) {
    if (bytes.length + data.length > _maxBytes) throw const FormatException();
    bytes.add(data);
  }

  @override
  void close() {}
}
