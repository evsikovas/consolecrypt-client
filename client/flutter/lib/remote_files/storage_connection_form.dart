part of 'remote_files_screen.dart';

const _kinds = {
  's3': 'Amazon S3',
  'rustfs': 'RustFS',
  'minio': 'MinIO',
  'ceph': 'Ceph (RGW)',
  'nfs': 'NFSv3',
  'smb': 'SMB',
};

class _ConnectionForm extends StatefulWidget {
  const _ConnectionForm({required this.original, required this.saved, required this.seal});
  final _Json? original;
  final List<_Json> saved;
  final Future<String> Function(_Json row, Uint8List secret) seal;
  @override
  State<_ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<_ConnectionForm> {
  final accessSecret = TextEditingController();
  final fields = {
    for (final key in [
      'name',
      'endpoint',
      'region',
      'bucket',
      'access_key',
      'share',
      'username',
      'domain',
      'host',
      'export',
      'uid',
      'gid',
      'port',
      'mount_port',
    ])
      key: TextEditingController(),
  };
  String kind = 's3';

  bool invalid = false;
  bool sealing = false, newKeyRequired = false;
  String? sealError;
  String? duplicate;
  String value(String k) => fields[k]!.text.trim();
  @override
  void initState() {
    super.initState();
    _fill(widget.original, widget.original?['kind'] as String? ?? 's3');
  }

  void _fill(_Json? row, String type) {
    kind = type;
    accessSecret.clear();
    newKeyRequired = false;
    sealError = null;

    final defaults = {'region': 'us-east-1', 'export': '/', 'uid': '1000', 'gid': '1000'};
    for (final e in fields.entries) {
      e.value.text = (row?[e.key] ?? defaults[e.key] ?? '').toString();
    }
    duplicate = null;
    invalid = false;
  }

  @override
  void dispose() {
    accessSecret.dispose();
    for (final f in fields.values) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> _save() async {
    if (sealing) return;
    final nfs = kind == 'nfs';
    final endpoint = value('endpoint').isEmpty && kind == 's3'
        ? 'https://s3.${value('region')}.amazonaws.com'
        : value('endpoint');
    final uri = Uri.tryParse(endpoint);
    final uid = int.tryParse(value('uid')), gid = int.tryParse(value('gid'));
    bool validPort(String field) {
      final s = value(field), port = int.tryParse(s);
      return s.isEmpty || (port != null && port >= 1 && port <= 65535);
    }

    final smb = kind == 'smb';
    final ok = smb
        ? (value('host').isNotEmpty &&
              value('username').isNotEmpty &&
              value('share').isNotEmpty &&
              !value('share').contains(RegExp(r'[/\\]')) &&
              validPort('port'))
        : nfs
        ? (value('host').isNotEmpty &&
              value('export').startsWith('/') &&
              uid != null &&
              uid >= 0 &&
              uid <= 0xffffffff &&
              gid != null &&
              gid >= 0 &&
              gid <= 0xffffffff &&
              validPort('port') &&
              validPort('mount_port'))
        : (uri != null &&
              const {'https', 'http'}.contains(uri.scheme) &&
              uri.host.isNotEmpty &&
              uri.userInfo.isEmpty &&
              !uri.hasQuery &&
              !uri.hasFragment &&
              value('bucket').isNotEmpty &&
              value('region').isNotEmpty &&
              value('access_key').isNotEmpty);
    setState(() {
      invalid = !ok;
      duplicate = null;
      newKeyRequired = false;
      sealError = null;
    });
    if (!ok) return;
    final label = value('name');
    final _Json row = smb
        ? {
            'host': value('host'),
            'share': value('share'),
            'username': value('username'),
            'domain': value('domain'),
            if (value('port').isNotEmpty) 'port': int.parse(value('port')),
          }
        : nfs
        ? {
            'host': value('host'),
            'export': value('export'),
            'uid': uid,
            'gid': gid,
            if (value('port').isNotEmpty) 'port': int.parse(value('port')),
            if (value('mount_port').isNotEmpty) 'mount_port': int.parse(value('mount_port')),
          }
        : {
            'endpoint': endpoint,
            'bucket': value('bucket'),
            'region': value('region'),
            'access_key': value('access_key'),
          };
    row['kind'] = kind;
    row['name'] = label.isNotEmpty
        ? label
        : smb
        ? "${value('host')}/${value('share')}"
        : nfs
        ? '${value('host')}:${value('export')}'
        : '${uri!.authority}/${value('bucket')}';
    if (row['name'] != widget.original?['name'] && widget.saved.any((r) => r['name'] == row['name'])) {
      setState(() => duplicate = row['name'] as String);
      return;
    }
    if (!smb && !nfs) {
      final old = widget.original;
      final existing = old?['sealed_access_key'];
      if (accessSecret.text.isNotEmpty) {
        final bytes = Uint8List.fromList(utf8.encode(accessSecret.text));
        setState(() => sealing = true);
        try {
          row['sealed_access_key'] = await widget.seal(row, bytes);
        } catch (e) {
          if (mounted) setState(() => sealError = _error(context.l10n, e));
          return;
        } finally {
          bytes.fillRange(0, bytes.length, 0);
          if (mounted) setState(() => sealing = false);
        }
      } else if (existing is String) {
        if (!const ['kind', 'endpoint', 'bucket', 'region', 'access_key'].every((key) => old?[key] == row[key])) {
          setState(() => newKeyRequired = true);
          return;
        }
        row['sealed_access_key'] = existing;
      }
    }
    if (mounted && ModalRoute.of(context)?.isCurrent == true) closeDialog(context, row);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget field(String key, String label, {String? hint, bool numeric = false}) => TextField(
      controller: fields[key],

      autocorrect: false,
      enableSuggestions: false,
      keyboardType: numeric ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(labelText: label, hintText: hint),
      onSubmitted: (_) => _save(),
    );
    return GlassDialog(
      title: widget.original == null ? l.shellNewConnection : l.commonEdit,
      content: SingleChildScrollView(
        child: AbsorbPointer(
          absorbing: sealing,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 10,
            children: [
              DropdownButtonFormField<String>(
                key: ValueKey(kind),
                initialValue: kind,
                decoration: InputDecoration(labelText: l.remoteFilesService),
                items: [for (final e in _kinds.entries) DropdownMenuItem(value: e.key, child: Text(e.value))],
                onChanged: (v) {
                  if (v != null && v != kind) setState(() => _fill(null, v));
                },
              ),
              field('name', l.queuesName),
              if (kind == 'smb') ...[
                field('host', l.queuesHost, hint: 'nas.example.net'),
                field('share', l.remoteFilesShare),
                field('username', l.dbUsername),
                field('domain', l.rdpDomain),
                field('port', l.dbPort, hint: '445', numeric: true),
              ] else if (kind == 'nfs') ...[
                Text(l.remoteFilesNfsAuth, style: GlassTokens.of(context).typography.callout),
                field('host', l.queuesHost, hint: 'nas.example.net'),
                field('export', l.remoteFilesExport, hint: '/exports/shared'),
                Row(
                  spacing: 8,
                  children: [
                    Expanded(child: field('uid', 'UID', numeric: true)),
                    Expanded(child: field('gid', 'GID', numeric: true)),
                  ],
                ),
                field('port', l.remoteFilesNfsPort, numeric: true),
                field('mount_port', l.remoteFilesMountPort, numeric: true),
              ] else ...[
                field(
                  'endpoint',
                  l.remoteFilesEndpoint,
                  hint: kind == 's3'
                      ? 'https://s3.${value('region')}.amazonaws.com'
                      : kind == 'ceph'
                      ? 'https://rgw.example.net'
                      : 'https://storage.example.net:9000',
                ),
                field('bucket', l.remoteFilesBucket),
                field('region', l.remoteFilesRegion),
                field('access_key', l.remoteFilesAccess),
                TextField(
                  key: const ValueKey('storage-access-secret'),
                  controller: accessSecret,
                  obscureText: true,
                  autocorrect: false,
                  enableSuggestions: false,
                  decoration: InputDecoration(
                    labelText: l.remoteFilesSecret,
                    helperText: widget.original?['sealed_access_key'] is String
                        ? l.remoteFilesKeepAccessKey
                        : l.remoteFilesEnterKeyAtConnect,
                    helperMaxLines: 2,
                    errorText: newKeyRequired ? l.remoteFilesNewAccessKey : sealError,
                    errorMaxLines: 2,
                  ),
                  onSubmitted: (_) => _save(),
                ),
              ],
              if (invalid || duplicate != null)
                Text(
                  duplicate != null ? l.errorReasonAlreadyExists(duplicate!) : l.queuesInvalid,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ],
          ),
        ),
      ),
      onSubmit: _save,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<_Json>(context))],
      primaryAction: GlassButton.prominent(
        key: const ValueKey('storage-save'),
        label: l.commonSave,
        onPressed: sealing ? null : _save,
      ),
    );
  }
}
