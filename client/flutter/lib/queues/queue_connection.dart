part of 'queues_screen.dart';

class _ConnectionForm extends StatefulWidget {
  const _ConnectionForm({required this.saved, required this.onOpen, required this.onForget});
  final List<_Row> saved;
  final Future<void> Function(_Row, Uint8List) onOpen;
  final Future<void> Function(_Row) onForget;
  @override
  State<_ConnectionForm> createState() => _ConnectionFormState();
}

class _ConnectionFormState extends State<_ConnectionForm> {
  final name = TextEditingController(),
      host = TextEditingController(),
      port = TextEditingController(text: '9093'),
      user = TextEditingController(),
      password = TextEditingController(),
      prefix = TextEditingController(text: 'bull'),
      db = TextEditingController(text: '0');
  String kind = 'kafka', sasl = 'none';
  bool tls = true, busy = false;
  String? remembered;
  Object? failure;
  bool invalid = false;
  bool get kafka => kind == 'kafka' || kind == 'redpanda';
  int _port(String k, bool encrypted) => switch (k) {
    'rabbitmq' => encrypted ? 15671 : 15672,
    'bullmq' => 6379,
    _ => encrypted ? 9093 : 9092,
  };
  @override
  void dispose() {
    for (final c in [name, host, port, user, password, prefix, db]) {
      c.dispose();
    }
    super.dispose();
  }

  void _load(_Row? r) {
    setState(() {
      remembered = r?['name'] as String?;
      name.text = remembered ?? '';
      kind = r?['kind'] as String? ?? 'kafka';
      tls = r?['tls'] as bool? ?? true;
      host.text = r?['host'] as String? ?? '';
      port.text = (r?['port'] ?? _port(kind, tls)).toString();
      user.text = r?['username'] as String? ?? '';
      prefix.text = r?['prefix'] as String? ?? 'bull';
      db.text = (r?['database'] ?? 0).toString();
      sasl = r?['sasl'] as String? ?? 'none';
      password.clear();
      failure = null;
      invalid = false;
    });
  }

  Future<void> _open() async {
    final p = int.tryParse(port.text), index = int.tryParse(db.text);
    final invalidInput =
        host.text.trim().isEmpty ||
        p == null ||
        p < 1 ||
        p > 65535 ||
        (kind == 'bullmq' && (index == null || index < 0 || index > 255 || prefix.text.trim().isEmpty)) ||
        (kafka && sasl != 'none' && user.text.trim().isEmpty);
    setState(() {
      invalid = invalidInput;
      failure = null;
      busy = !invalidInput;
    });
    if (invalidInput) return;
    final label = name.text.trim();
    final config = {
      'name': label.isEmpty ? '${_brokers[kind]} · ${host.text.trim()}:$p' : label,
      'kind': kind,
      'host': host.text.trim(),
      'port': p,
      'tls': tls,
      'username': kafka && sasl == 'none' ? '' : user.text.trim(),
      if (kafka) 'sasl': sasl,
      if (kind == 'bullmq') ...{'database': index, 'prefix': prefix.text.trim()},
    };
    final secret = Uint8List.fromList(utf8.encode(kafka && sasl == 'none' ? '' : password.text));
    try {
      await widget.onOpen(config, secret);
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
    Widget field(String title, TextEditingController controller, {bool secret = false, bool numeric = false}) =>
        TextField(
          controller: controller,
          obscureText: secret,
          autocorrect: false,
          enableSuggestions: false,
          keyboardType: numeric ? TextInputType.number : TextInputType.text,
          decoration: InputDecoration(labelText: title),
          onSubmitted: (_) {
            if (!busy) _open();
          },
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
                Text(l.queuesTitle, style: Theme.of(context).textTheme.headlineSmall),
                if (widget.saved.isNotEmpty)
                  Row(
                    children: [
                      Expanded(
                        child: DropdownButton<String>(
                          isExpanded: true,
                          value: widget.saved.any((r) => r['name'] == remembered) ? remembered : null,
                          hint: Text(l.queuesSaved),
                          items: widget.saved
                              .map(
                                (r) => DropdownMenuItem(
                                  value: r['name'] as String,
                                  child: Text(r['name'] as String, overflow: TextOverflow.ellipsis),
                                ),
                              )
                              .toList(),
                          onChanged: (v) => _load(widget.saved.firstWhere((r) => r['name'] == v)),
                        ),
                      ),
                      IconButton(onPressed: () => _load(null), tooltip: l.queuesAdd, icon: const Icon(Icons.add)),
                      if (remembered != null)
                        IconButton(
                          onPressed: () async {
                            await widget.onForget({'name': remembered});
                            if (mounted) _load(null);
                          },
                          tooltip: l.queuesForget,
                          icon: const Icon(Icons.delete_outline),
                        ),
                    ],
                  ),
                DropdownButtonFormField<String>(
                  key: ValueKey(('broker', kind)),
                  initialValue: kind,
                  decoration: InputDecoration(labelText: l.queuesBroker),
                  items: _brokers.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value))).toList(),
                  onChanged: (v) {
                    if (v != null) {
                      setState(() {
                        kind = v;
                        port.text = _port(kind, tls).toString();
                        password.clear();
                        remembered = null;
                      });
                    }
                  },
                ),
                field(l.queuesName, name),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 3, child: field(l.queuesHost, host)),
                    const SizedBox(width: 12),
                    Expanded(child: field(l.queuesPort, port, numeric: true)),
                  ],
                ),
                if (kind == 'rabbitmq') Text(l.queuesMgmt),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('TLS'),
                  value: tls,
                  onChanged: (v) => setState(() {
                    if (port.text == _port(kind, tls).toString()) port.text = _port(kind, v).toString();
                    tls = v;
                  }),
                ),
                if (kafka)
                  DropdownButtonFormField<String>(
                    key: ValueKey(('sasl', sasl)),
                    initialValue: sasl,
                    decoration: const InputDecoration(labelText: 'SASL'),
                    items: {
                      'none': l.queuesNoAuth,
                      'plain': 'PLAIN',
                      'scram256': 'SCRAM-SHA-256',
                      'scram512': 'SCRAM-SHA-512',
                    }.entries.map((e) => DropdownMenuItem(value: e.key, child: Text(e.value))).toList(),
                    onChanged: (v) => setState(() => sasl = v ?? 'none'),
                  ),
                if (!kafka || sasl != 'none') ...[
                  field(l.dbUsername, user),
                  field(l.dbPassword, password, secret: true),
                ],
                if (kind == 'bullmq') ...[field(l.queuesPrefix, prefix), field(l.queuesDatabase, db, numeric: true)],
                if (invalid || failure != null)
                  Text(
                    invalid ? l.queuesInvalid : _error(l, failure),
                    style: TextStyle(color: Theme.of(context).colorScheme.error),
                  ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: FilledButton.icon(
                    onPressed: busy ? null : _open,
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
