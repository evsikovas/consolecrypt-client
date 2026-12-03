part of 'queues_screen.dart';

class _QueueDraft {
  const _QueueDraft(this.row, this.password);
  final _Row row;
  final SecretText? password;
}

class _ConnectionForm extends StatefulWidget {
  const _ConnectionForm({required this.original, required this.saved});
  final _Row? original;
  final List<_Row> saved;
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
  bool tls = true;
  String? duplicate;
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

  @override
  void initState() {
    super.initState();
    final r = widget.original;
    name.text = r?['name'] as String? ?? '';
    kind = r?['kind'] as String? ?? 'kafka';
    tls = r?['tls'] as bool? ?? true;
    host.text = r?['host'] as String? ?? '';
    port.text = (r?['port'] ?? _port(kind, tls)).toString();
    user.text = r?['username'] as String? ?? '';
    prefix.text = r?['prefix'] as String? ?? 'bull';
    db.text = (r?['database'] ?? 0).toString();
    sasl = r?['sasl'] as String? ?? 'none';
  }

  void _submit() {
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
      duplicate = null;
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
    if (widget.saved.any((r) => r['name'] == config['name'] && r['id'] != widget.original?['id'])) {
      setState(() => duplicate = config['name'] as String);
      return;
    }
    final secret = (!kafka || sasl != 'none') && password.text.isNotEmpty ? SecretText(password.text) : null;
    closeDialog(context, _QueueDraft(config, secret));
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget field(String title, TextEditingController controller, {bool numeric = false}) => TextField(
      controller: controller,
      autocorrect: false,
      enableSuggestions: false,
      keyboardType: numeric ? TextInputType.number : TextInputType.text,
      decoration: InputDecoration(labelText: title, isDense: true),
    );
    return GlassDialog(
      title: widget.original == null ? l.shellNewConnection : l.commonEdit,
      width: 480,
      content: SingleChildScrollView(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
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
              title: Text(l.queuesTls),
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
                decoration: InputDecoration(labelText: l.queuesSasl),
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
              TextField(
                controller: password,
                obscureText: true,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: l.dbPassword,
                  isDense: true,
                  hintText: widget.original?['hasPassword'] == true ? '••••••••' : null,
                ),
              ),
            ],
            if (kind == 'bullmq') ...[field(l.queuesPrefix, prefix), field(l.queuesDatabase, db, numeric: true)],
            if (invalid || duplicate != null)
              Text(
                duplicate != null ? l.errorReasonAlreadyExists(duplicate!) : l.queuesInvalid,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
          ],
        ),
      ),
      onSubmit: _submit,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<_QueueDraft>(context))],
      primaryAction: GlassButton.prominent(key: const ValueKey('queue-save'), label: l.commonSave, onPressed: _submit),
    );
  }
}
