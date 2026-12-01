part of 'remote_files_screen.dart';

const _kinds = {'s3': 'Amazon S3', 'rustfs': 'RustFS', 'minio': 'MinIO', 'ceph': 'Ceph (RGW)', 'nfs': 'NFSv3'};

class _ConnectionForm extends StatefulWidget {
  const _ConnectionForm({required this.saved, required this.onOpen, required this.onForget});
  final List<_Json> saved;
  final Future<void> Function(_Json, Uint8List) onOpen;
  final Future<void> Function(_Json) onForget;
  @override
  State<_ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<_ConnectionForm> {
  final fields = {
    for (final key in [
      'name',
      'endpoint',
      'region',
      'bucket',
      'access_key',
      'secret',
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
  String? selected;
  bool busy = false, invalid = false;
  Object? failure;
  String value(String k) => fields[k]!.text.trim();
  @override
  void initState() {
    super.initState();
    _fill(null, 's3');
  }

  void _fill(_Json? row, String type) {
    kind = type;
    selected = row?['name'] as String?;
    final defaults = {'region': 'us-east-1', 'export': '/', 'uid': '1000', 'gid': '1000'};
    for (final e in fields.entries) {
      e.value.text = (row?[e.key] ?? defaults[e.key] ?? '').toString();
    }
    failure = null;
    invalid = false;
  }

  @override
  void dispose() {
    for (final f in fields.values) {
      f.dispose();
    }
    super.dispose();
  }

  Future<void> _connect() async {
    if (busy) return;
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

    final ok = nfs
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
              value('bucket').isNotEmpty &&
              value('region').isNotEmpty &&
              value('access_key').isNotEmpty &&
              fields['secret']!.text.isNotEmpty);
    setState(() {
      invalid = !ok;
      failure = null;
      busy = ok;
    });
    if (!ok) return;
    final label = value('name');
    final _Json row = nfs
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
        : nfs
        ? '${value('host')}:${value('export')}'
        : '${uri!.authority}/${value('bucket')}';
    final secret = Uint8List.fromList(utf8.encode(nfs ? '' : fields['secret']!.text));
    try {
      await widget.onOpen(row, secret);
    } catch (e) {
      if (mounted) setState(() => failure = e);
    } finally {
      secret.fillRange(0, secret.length, 0);
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget field(String key, String label, {String? hint, bool numeric = false}) => TextField(
      controller: fields[key],
      obscureText: key == 'secret',
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: numeric ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(labelText: label, hintText: hint),
      onSubmitted: (_) => _connect(),
    );
    return SingleChildScrollView(
      padding: const EdgeInsets.all(20),
      child: Align(
        alignment: Alignment.topLeft,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 580),
          child: AbsorbPointer(
            absorbing: busy,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: 12,
              children: [
                Text(l.remoteFilesTitle, style: Theme.of(context).textTheme.headlineSmall),
                if (widget.saved.isNotEmpty)
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: widget.saved.any((r) => r['name'] == selected) ? selected : null,
                          hint: Text(l.queuesSaved),
                          items: [
                            for (final r in widget.saved)
                              DropdownMenuItem(
                                value: r['name'] as String,
                                child: Text(r['name'] as String, overflow: TextOverflow.ellipsis),
                              ),
                          ],
                          onChanged: (v) {
                            final row = widget.saved.firstWhere((r) => r['name'] == v);
                            setState(() => _fill(row, row['kind'] as String));
                          },
                        ),
                      ),
                      if (selected != null)
                        IconButton(
                          icon: const Icon(Icons.delete_outline),
                          tooltip: l.queuesForget,
                          onPressed: () async {
                            try {
                              await widget.onForget({'name': selected});
                              if (mounted) setState(() => selected = null);
                            } catch (e) {
                              if (mounted) setState(() => failure = e);
                            }
                          },
                        ),
                    ],
                  ),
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
                if (kind == 'nfs') ...[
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
                  field('secret', l.remoteFilesSecret),
                ],
                if (invalid || failure != null)
                  Text(
                    invalid ? l.queuesInvalid : _error(l, failure!),
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    onPressed: busy ? null : _connect,
                    icon: const Icon(Icons.link),
                    label: Text(busy ? l.queuesOpening : l.commonConnect),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
