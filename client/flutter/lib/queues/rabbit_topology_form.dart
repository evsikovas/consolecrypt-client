part of 'queues_screen.dart';

class _RabbitTopologyForm extends StatefulWidget {
  const _RabbitTopologyForm({required this.op, required this.resource, this.row});
  final String op, resource;
  final _Row? row;
  @override
  State<_RabbitTopologyForm> createState() => _RabbitTopologyFormState();
}

class _RabbitTopologyFormState extends State<_RabbitTopologyForm> {
  late final host = TextEditingController(text: widget.row?['vhost'] as String? ?? '/');
  final name = TextEditingController(), source = TextEditingController(), destination = TextEditingController();
  late final key = TextEditingController(
    text: publishing && widget.resource == 'queues' ? (widget.row?['name'] as String?) : null,
  );
  final payload = TextEditingController(), options = TextEditingController(text: '{}');
  String exchangeType = 'direct', destinationType = 'queue', encoding = 'string', queueType = 'classic';
  bool durable = true, autoDelete = false, internal = false, invalid = false;
  bool get publishing => widget.op == 'publish';

  @override
  void dispose() {
    for (final c in [host, name, source, destination, key, payload, options]) {
      c.dispose();
    }
    super.dispose();
  }

  void _submit() {
    final _Row fields;
    try {
      final args = jsonDecode(options.text.trim().isEmpty ? '{}' : options.text) as Map<String, dynamic>;
      if (host.text.isEmpty) throw const FormatException();
      fields = {'op': widget.op, 'vhost': host.text};
      switch (widget.op) {
        case 'publish':
          if (encoding == 'base64') base64Decode(payload.text);
          fields.addAll({
            'exchange': widget.resource == 'queues' ? '' : widget.row!['name'],
            'routing_key': key.text,
            'payload': payload.text,
            'payload_encoding': encoding,
            'properties': args,
          });
        case 'put_binding':
          if (source.text.isEmpty || destination.text.isEmpty) throw const FormatException();
          fields.addAll({
            'source': source.text,
            'destination': destination.text,
            'destination_type': destinationType,
            'routing_key': key.text,
            'arguments': args,
          });
        case 'put_queue':
        case 'put_exchange':
          if (name.text.isEmpty) throw const FormatException();
          final queue = widget.op == 'put_queue';
          fields.addAll({
            'name': name.text,
            'durable': durable,
            'auto_delete': autoDelete,
            'create_only': true,
            'arguments': queue ? {...args, 'x-queue-type': queueType} : args,
            if (!queue) ...{'exchange_type': exchangeType, 'internal': internal},
          });
        default:
          throw StateError(widget.op);
      }
    } on Object {
      setState(() => invalid = true);
      return;
    }
    closeDialog(context, fields);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget field(String label, TextEditingController c, {int lines = 1, bool readOnly = false}) => TextField(
      controller: c,
      minLines: lines,
      maxLines: lines == 1 ? 1 : 7,
      readOnly: readOnly,
      autocorrect: false,
      enableSuggestions: false,
      decoration: InputDecoration(labelText: label, isDense: true),
    );
    Widget choice(String label, String selected, List<String> values, ValueChanged<String> change) =>
        DropdownButtonFormField<String>(
          initialValue: selected,
          isExpanded: true,
          decoration: InputDecoration(labelText: label, isDense: true),
          items: [for (final value in values) DropdownMenuItem(value: value, child: Text(value))],
          onChanged: (v) {
            if (v != null) setState(() => change(v));
          },
        );
    Widget toggle(String label, bool value, ValueChanged<bool> change) => SwitchListTile(
      dense: true,
      contentPadding: EdgeInsets.zero,
      title: Text(label),
      value: value,
      onChanged: (v) => setState(() => change(v)),
    );
    final queue = widget.op == 'put_queue', exchange = widget.op == 'put_exchange';
    return GlassDialog(
      title: publishing
          ? l.rabbitTopoPublish
          : (queue
                ? l.rabbitTopoNewQueue
                : exchange
                ? l.rabbitTopoNewExchange
                : l.rabbitTopoNewBinding),
      width: 470,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 10,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            field(l.rabbitTopoVhost, host, readOnly: publishing),
            if (queue || exchange) ...[
              field(l.commonName, name),
              if (queue)
                choice(l.rabbitTopoType, queueType, ['classic', 'quorum', 'stream'], (v) {
                  queueType = v;
                  if (v != 'classic') {
                    durable = true;
                    autoDelete = false;
                  }
                })
              else
                choice(l.rabbitTopoType, exchangeType, [
                  'direct',
                  'topic',
                  'fanout',
                  'headers',
                ], (v) => exchangeType = v),
              if (!queue || queueType == 'classic') ...[
                toggle(l.rabbitTopoDurable, durable, (v) => durable = v),
                toggle(l.rabbitTopoAutoDelete, autoDelete, (v) => autoDelete = v),
              ],
              if (exchange) toggle(l.rabbitTopoInternal, internal, (v) => internal = v),
            ] else if (publishing) ...[
              Text(
                widget.resource == 'exchanges' && widget.row!['name'] != ''
                    ? widget.row!['name'] as String
                    : l.rabbitTopoDefault,
              ),
              field(l.queuesRoutingKey, key),
              field(l.queuesPayload, payload, lines: 3),
              choice(l.dbCsvEncoding, encoding, ['string', 'base64'], (v) => encoding = v),
            ] else ...[
              field(l.rabbitTopoSource, source),
              choice(l.rabbitTopoType, destinationType, ['queue', 'exchange'], (v) => destinationType = v),
              field(l.rabbitTopoDestination, destination),
              field(l.queuesRoutingKey, key),
            ],
            field(publishing ? l.rabbitTopoProperties : l.rabbitTopoArguments, options, lines: 2),
            if (invalid) Text(l.rabbitTopoInvalid, style: TextStyle(color: Theme.of(context).colorScheme.error)),
          ],
        ),
      ),
      onSubmit: _submit,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<_Row>(context))],
      primaryAction: GlassButton.prominent(
        label: publishing ? l.rabbitTopoPublish : l.commonCreate,
        onPressed: _submit,
      ),
    );
  }
}
