import 'dart:convert';
import 'dart:io';

import 'package:consolecrypt/core/models/models.dart';

enum MobaOption { gateway, command, x11, compression, credential, other }

enum MobaIssue { unsupported, malformed }

typedef MobaEndpoint = (HostProtocol, String, int, String, String);

MobaEndpoint mobaEndpoint(Host host) => (
  host.protocol,
  host.address.toLowerCase(),
  host.port ?? (host.isRdp ? defaultRdpPort : defaultSshPort),
  host.username ?? '',
  (host.rdpDomain ?? '').toLowerCase(),
);

class MobaSession {
  MobaSession(this.name, this.folders, {this.host, this.keyPath, this.issue, this.options = const {}});
  final String name;
  final List<String> folders;
  final Host? host;
  final String? keyPath;
  final MobaIssue? issue;
  final Set<MobaOption> options;
}

const mobaFileLimit = 16 * 1024 * 1024;

String decodeMobaFile(List<int> bytes) {
  if (bytes.length > mobaFileLimit) throw const FormatException();
  if (bytes.length >= 2) {
    final le = bytes[0] == 255 && bytes[1] == 254;
    if (le || bytes[0] == 254 && bytes[1] == 255) {
      if (bytes.length.isOdd) throw const FormatException();
      return String.fromCharCodes([
        for (var i = 2; i < bytes.length; i += 2) le ? bytes[i] | bytes[i + 1] << 8 : bytes[i] << 8 | bytes[i + 1],
      ]);
    }
  }
  try {
    return utf8.decode(bytes);
  } on FormatException {
    // Older Windows exports use the active Windows ANSI code page.
    return systemEncoding.decode(bytes);
  }
}

final _bookmarkSection = RegExp(r'^\[Bookmarks(?:_\d+)?\]$', caseSensitive: false);

List<MobaSession> parseMobaSessions(String text) {
  final sessions = <MobaSession>[];
  final records = <(String, String)>[];
  var inBookmarks = false;
  var folders = <String>[];
  void finishSection() {
    for (final (name, value) in records) {
      sessions.add(_parseBookmark(name, folders, value));
    }
    records.clear();
  }

  for (final raw in const LineSplitter().convert(text)) {
    final line = raw.trim();
    if (line.startsWith('[') && line.endsWith(']')) {
      finishSection();
      inBookmarks = _bookmarkSection.hasMatch(line);
      folders = [];
      continue;
    }
    if (!inBookmarks || line.isEmpty || line.startsWith(';')) continue;
    final equals = line.indexOf('=');
    if (equals <= 0) continue;
    final key = line.substring(0, equals).trim();
    final value = line.substring(equals + 1).trim();
    switch (key.toLowerCase()) {
      case 'subrep':
        folders = value.split(r'\').map((s) => s.trim()).where((s) => s.isNotEmpty).toList();
      case 'imgnum':
        continue;
      default:
        records.add((key, value));
    }
  }
  finishSection();
  return sessions;
}

MobaSession _parseBookmark(String name, List<String> folders, String value) {
  MobaSession invalid(MobaIssue issue) => MobaSession(name, folders, issue: issue);
  final match = RegExp(r'^(?:;\s*logout\s*)?#\d+#([^#]+)').firstMatch(value);
  if (match == null) return invalid(MobaIssue.malformed);
  final fields = match[1]!.split('%');
  String field(int i) => fields.length > i ? fields[i].trim() : '';
  final protocol = switch (field(0)) {
    '0' => HostProtocol.ssh,
    '4' => HostProtocol.rdp,
    _ => null,
  };
  if (protocol == null) return invalid(MobaIssue.unsupported);
  final ssh = protocol == HostProtocol.ssh;
  final address = field(1);
  final port = field(2).isEmpty ? (ssh ? defaultSshPort : defaultRdpPort) : int.tryParse(field(2));
  if (port == null || fields.length < 3 || address.startsWith('-')) return invalid(MobaIssue.malformed);
  final options = <MobaOption>{};
  var username = field(3);
  if (username.toLowerCase() == '<default>') username = '';
  if (username.startsWith('[') && username.endsWith(']') || username.startsWith('<') && username.endsWith('>')) {
    options.add(MobaOption.credential);
    username = '';
  }
  String? domain;
  final slash = username.indexOf(r'\');
  if (!ssh && slash > 0) {
    domain = username.substring(0, slash);
    username = username.substring(slash + 1);
  }
  if (field(ssh ? 8 : 13).isNotEmpty) options.add(MobaOption.gateway);
  if (ssh) {
    if (field(7).isNotEmpty) options.add(MobaOption.command);
    if (field(5) == '-1' || field(5) == '1') options.add(MobaOption.x11);
    if (field(6) == '-1' || field(6) == '1') options.add(MobaOption.compression);
  }
  // Only the connection fields above are mapped. Never retain a raw record,
  // embedded password, command, or material from a credentials section.
  if (fields.length > 4 || match.end < value.length) options.add(MobaOption.other);
  final now = DateTime.now().toUtc();
  final host = Host(
    id: ObjectId.generate(),
    name: name,
    address: address,
    protocol: protocol,
    port: port,
    username: username.isEmpty ? null : username,
    rdpDomain: domain,
    createdAt: now,
    updatedAt: now,
  );
  if (host.validate() != null) return invalid(MobaIssue.malformed);
  final keyPath = ssh ? field(14) : '';
  return MobaSession(name, folders, host: host, keyPath: keyPath.isEmpty ? null : keyPath, options: options);
}
