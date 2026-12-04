import 'dart:async';
import 'dart:typed_data';

import 'package:consolecrypt/core/models/terminal.dart';
import 'package:consolecrypt/terminal/terminal_encoding.dart';

/// Decodes terminal bytes incrementally, yielding to the event queue between
/// bounded slices of work. Surrogate pairs stay together.
/// ANSI tokens are emitted atomically: xterm reparses incomplete CSI/OSC from
/// their start, so splitting a long token would introduce quadratic work.
/// A single escape token may exceed the ordinary-text quantum; this does not
/// promise a CPU time limit for xterm handling an unusually costly command.
///
/// Holds one decoded input event plus at most 2MiB UTF-16 units of an incomplete
/// escape token (16MiB for legacy inline images in local graphics mode). An over-limit control token is discarded through its normal
/// terminator, preserving the ordinary text after it. Its partial prefix never
/// reaches xterm, including at EOF. Upstream transport/FRB buffers are separate.
/// Cancelling releases the strings/timer and cancels the source explicitly.
Stream<String> yieldingTerminalOutput(Stream<List<int>> source, {int maxCodeUnitsPerTurn = 4096}) {
  return yieldingTerminalFrames(
    source.map((bytes) => TerminalOutputFrame(Uint8List.fromList(bytes))),
    maxCodeUnitsPerTurn: maxCodeUnitsPerTurn,
  ).where((frame) => !frame.reset).map((frame) => frame.text);
}

final class TerminalRenderFrame {
  const TerminalRenderFrame(this.text, {this.reset = false, this.graphic = false, this.replay = false});
  final String text;
  final bool reset;
  final bool graphic;
  final bool replay;
}

Stream<TerminalRenderFrame> yieldingTerminalFrames(
  Stream<TerminalOutputFrame> source, {
  int maxCodeUnitsPerTurn = 4096,
  TerminalEncoding Function()? encoding,
  bool inlineImages = false,
}) {
  if (maxCodeUnitsPerTurn < 2) throw RangeError.range(maxCodeUnitsPerTurn, 2, null, 'maxCodeUnitsPerTurn');
  return _TerminalOutputPump(source, maxCodeUnitsPerTurn, encoding, inlineImages).stream;
}

const inlineImageTokenLimit = 16 * 1024 * 1024;
const terminalEscapeTokenLimit = 2 * 1024 * 1024;

final class _TerminalOutputPump {
  _TerminalOutputPump(this._source, this._limit, this._encoding, this._inlineImages) {
    _controller = StreamController<TerminalRenderFrame>(
      sync: true,
      onListen: _listen,
      onPause: _pause,
      onResume: _resume,
      onCancel: _cancel,
    );
  }

  final Stream<TerminalOutputFrame> _source;
  final int _limit;
  final bool _inlineImages;
  // ignore: close_sinks
  late final StreamController<TerminalRenderFrame> _controller;
  // ignore: cancel_subscriptions
  StreamSubscription<TerminalOutputFrame>? _input;
  final TerminalEncoding Function()? _encoding;
  TerminalByteDecoder? _decoder;
  Timer? _timer;
  String? _pending;
  StringBuffer? _token;
  int _tokenUnits = 0;
  bool _imageToken = false;
  bool _multipartImage = false;
  int _remainingInTurn = 0;
  bool _replay = false;
  bool _discardToken = false;
  _EscapeMode _mode = _EscapeMode.text;
  int _offset = 0;
  bool _cancelled = false;
  bool _paused = false;
  bool _inputPaused = false;
  bool _inputDone = false;

  Stream<TerminalRenderFrame> get stream => _controller.stream;

  void _listen() {
    _input = _source.listen(
      (frame) {
        _replay = frame.reset;
        final encoding = _encoding?.call() ?? TerminalEncoding.utf8;
        if (frame.reset || encoding != _decoder?.encoding) {
          _decoder?.dispose();
          _decoder = TerminalByteDecoder(encoding, _receive);
          _token = null;
          _tokenUnits = 0;
          _imageToken = false;
          _multipartImage = false;
          _remainingInTurn = 0;
          _discardToken = false;
          _mode = _EscapeMode.text;
          if (frame.reset) _controller.add(const TerminalRenderFrame('', reset: true));
        }
        if (!_cancelled && frame.data.isNotEmpty) _decoder!.add(frame.data);
      },
      onError: _controller.addError,
      onDone: () {
        _decoder?.finish();
        _inputDone = true;
        _schedule();
      },
    );
  }

  void _receive(String chunk) {
    if (_cancelled || chunk.isEmpty) return;
    // imgcat can write the header, payload and terminator separately for
    // thousands of tiny FileParts. Share one parser budget across PTY reads.
    final readingImage = _multipartImage || _imageToken || _mode == _EscapeMode.apc;
    if (readingImage && !_paused && _pending == null && chunk.length <= _remainingInTurn) {
      _remainingInTurn -= chunk.length;
      final text = _scan(chunk, 0, chunk.length);
      if (text.isNotEmpty) _controller.add(TerminalRenderFrame(text, replay: _replay));
      return;
    }
    _pending = (_pending == null ? '' : _pending!.substring(_offset)) + chunk;
    _offset = 0;
    _pauseInput();
    _schedule();
  }

  void _pauseInput() {
    if (!_inputPaused) {
      _inputPaused = true;
      _input?.pause();
    }
  }

  void _resumeInput() {
    if (_inputPaused && !_cancelled && !_paused) {
      _inputPaused = false;
      _input?.resume();
    }
  }

  void _schedule() {
    if (_timer == null && !_cancelled && !_paused) _timer = Timer(Duration.zero, _drain);
  }

  void _drain() {
    _timer = null;
    final chunk = _pending;
    if (_cancelled || _paused) return;
    if (chunk == null) {
      if (_inputDone) {
        // Preserve an incomplete final token once, exactly as direct xterm
        // input would. Never rescan it while waiting for more source frames.
        final tail = _token?.toString();
        _token = null;
        if (tail != null && tail.isNotEmpty && !(_inlineImages && (tail.startsWith('\x1b_') || _imageToken))) {
          _controller.add(TerminalRenderFrame(tail));
        }
        if (!_cancelled) unawaited(_controller.close());
      }
      return;
    }
    var end = (_offset + _limit).clamp(0, chunk.length);
    // UTF-8 is decoded before slicing. Never turn a supplementary codepoint
    // into two replacement characters by splitting its UTF-16 surrogate pair.
    if (end < chunk.length && _isHighSurrogate(chunk.codeUnitAt(end - 1)) && _isLowSurrogate(chunk.codeUnitAt(end))) {
      end--;
    }
    _remainingInTurn = _limit - (end - _offset);
    final part = _scan(chunk, _offset, end);
    _offset = end;
    if (end == chunk.length) {
      _pending = null;
      _offset = 0;
    }
    if (part.isNotEmpty) _controller.add(TerminalRenderFrame(part, replay: _replay));
    // A synchronous consumer can cancel/pause while parsing this slice.
    if (_cancelled || _paused) return;
    if (_pending != null || _inputDone) {
      _schedule();
    } else {
      _resumeInput();
    }
  }

  String _scan(String chunk, int start, int end) {
    final output = StringBuffer();
    var runStart = start;
    for (var i = start; i < end; i++) {
      final char = chunk.codeUnitAt(i);
      var complete = false;
      switch (_mode) {
        case _EscapeMode.text:
          if (char == 0x1b) {
            _imageToken = false;
            output.write(chunk.substring(runStart, i));
            _token = StringBuffer();
            _tokenUnits = 0;
            _discardToken = false;
            _mode = _EscapeMode.escape;
            runStart = i;
          }
        case _EscapeMode.escape:
          _mode = switch (char) {
            0x5b => _EscapeMode.csi,
            0x5d => _EscapeMode.osc,
            0x5f when _inlineImages => _EscapeMode.apc,
            0x28 || 0x29 => _EscapeMode.charset,
            _ => _EscapeMode.text,
          };
          complete = _mode == _EscapeMode.text;
        case _EscapeMode.csi:
          complete = char >= 0x40 && char <= 0x7e;
        case _EscapeMode.osc:
          complete = char == 0x07;
          if (char == 0x1b) _mode = _EscapeMode.oscEscape;
        case _EscapeMode.oscEscape:
          // Match xterm4: OSC ends after ESC plus any next scalar, not just ST.
          complete = true;
        case _EscapeMode.apc:
          if (char == 0x1b) _mode = _EscapeMode.apcEscape;
        case _EscapeMode.apcEscape:
          complete = char == 0x5c;
          if (!complete) _mode = _EscapeMode.apc;
        case _EscapeMode.charset:
          complete = true;
      }
      if (complete) {
        _appendToken(chunk, runStart, i + 1);
        if (!_discardToken) {
          final token = _token.toString();
          if (_inlineImages &&
              (token.startsWith('\x1b_') ||
                  (token.startsWith('\x1b]1337;File=') ||
                      token.startsWith('\x1b]1337;MultipartFile=') ||
                      token.startsWith('\x1b]1337;FilePart=') ||
                      token.startsWith('\x1b]1337;FileEnd')))) {
            if (!token.startsWith('\x1b]1337;FilePart=')) {
              _multipartImage = token.startsWith('\x1b]1337;MultipartFile=');
            }
            if (output.isNotEmpty) {
              _controller.add(TerminalRenderFrame(output.toString(), replay: _replay));
              output.clear();
            }
            _controller.add(TerminalRenderFrame(token, graphic: true, replay: _replay));
          } else {
            _multipartImage = false;
            output.write(token);
          }
        }
        _token = null;
        _tokenUnits = 0;
        _imageToken = false;
        _discardToken = false;
        _mode = _EscapeMode.text;
        runStart = i + 1;
      }
    }
    if (_mode == _EscapeMode.text) {
      output.write(chunk.substring(runStart, end));
    } else {
      _appendToken(chunk, runStart, end);
    }
    if (output.isNotEmpty) _multipartImage = false;
    return output.toString();
  }

  void _appendToken(String chunk, int start, int end) {
    if (_discardToken) return;
    final length = end - start;
    if (_inlineImages && !_imageToken && _tokenUnits < 16) {
      final head = _token.toString() + chunk.substring(start, (start + 16).clamp(start, end));
      _imageToken = head.startsWith('\x1b]1337;File=');
    }
    if (_tokenUnits + length > (_imageToken ? inlineImageTokenLimit : terminalEscapeTokenLimit)) {
      _token = null;
      _tokenUnits = 0;
      _discardToken = true;
      return;
    }
    _tokenUnits += length;
    _token!.write(chunk.substring(start, end));
  }

  void _pause() {
    _paused = true;
    _timer?.cancel();
    _timer = null;
    _pauseInput();
  }

  void _resume() {
    _paused = false;
    if (_pending != null || _inputDone) {
      _schedule();
    } else {
      _resumeInput();
    }
  }

  Future<void> _cancel() async {
    _cancelled = true;
    _decoder?.dispose();
    _timer?.cancel();
    _timer = null;
    _pending = null;
    _token = null;
    _tokenUnits = 0;
    await _input?.cancel();
  }
}

enum _EscapeMode { text, escape, csi, osc, oscEscape, apc, apcEscape, charset }

bool _isHighSurrogate(int codeUnit) => codeUnit >= 0xd800 && codeUnit <= 0xdbff;
bool _isLowSurrogate(int codeUnit) => codeUnit >= 0xdc00 && codeUnit <= 0xdfff;
