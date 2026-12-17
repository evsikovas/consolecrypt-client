import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/editor/large_file_viewer.dart';
import 'package:consolecrypt/editor/project_files.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _GrowingLog extends LocalProjectFiles {
  _GrowingLog(super.root);
  bool first = true;
  @override
  Future<int> fileSize(String path) async {
    if (!first) return super.fileSize(path);
    first = false;
    return editorFileLimit;
  }
}

void main() {
  late Directory root;
  late LocalProjectFiles files;
  late File log;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('cc-log-');
    files = await ProjectFiles.open(root.path);
    log = File(p.join(files.root, 'test.log'));
  });
  tearDown(() => root.delete(recursive: true));

  test('a growing log switches to the viewer even if its first size was within the edit limit', () async {
    await log.writeAsString('x' * (editorFileLimit + 1));
    final opened = await _GrowingLog(files.root).readForOpen(log.path);
    expect(opened.text, isNull);
    expect(opened.size, editorFileLimit + 1);
  });

  test('small binary and malformed UTF-8 files have distinct errors', () async {
    await log.writeAsBytes([1, 0, 2]);
    await expectLater(files.readForOpen(log.path), throwsA(EditorIssue.binaryFile));
    await log.writeAsBytes([0xff, 0xf1]);
    await expectLater(files.readForOpen(log.path), throwsA(EditorIssue.invalidUtf8));
  });

  test('local 2 GiB log reads the tail by offset, whole-file editing stays limited', () async {
    const size = 2 * 1024 * 1024 * 1024;
    final tail = utf8.encode('запись\n' * 5000);
    final handle = await log.open(mode: FileMode.write);
    try {
      await handle.writeString('first\n' * 6000);
      await handle.setPosition(size - tail.length);
      await handle.writeFrom(tail);
    } finally {
      await handle.close();
    }
    expect(await files.fileSize(log.path), size);
    expect((await readLogPage(files, log.path, 0)).text, startsWith('first'));
    final end = await readLogPage(files, log.path, size - logPageSize);
    expect(end.text, endsWith('запись\n'));
    expect(end.size, size);
    await expectLater(files.read(log.path), throwsA(EditorIssue.editLimit));
    await expectLater(files.readWindow(log.path, 0, size), throwsA(EditorIssue.unsupported));
    await expectLater(files.readWindow(p.join(root.parent.path, 'out.log'), 0, 5), throwsA(EditorIssue.outside));
    expect(await log.length(), size);
  });

  test('adjacent windows preserve split UTF-8 and CRLF, reject binary data', () async {
    for (final join in ['😀', 'я', '\r\n']) {
      final value = '${'x' * (logPageSize - 1)}${join}end';
      await log.writeAsString(value);
      final head = await readLogPage(files, log.path, 0);
      final rest = await readLogPage(files, log.path, logPageSize);
      expect(head.text + rest.text, value);
    }
    final line = '${'x' * (logPageSize - 3)}данные\n';
    await log.writeAsString('${line}next');
    expect((await readLogPage(files, log.path, 0)).text, line);
    expect((await readLogPage(files, log.path, logPageSize)).text, 'next');
    await log.writeAsBytes([0, 1, 2]);
    await expectLater(readLogPage(files, log.path, 0), throwsFormatException);
  });
}
