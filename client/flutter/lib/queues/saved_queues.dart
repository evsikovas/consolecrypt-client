part of 'queues_screen.dart';

class _SavedQueues extends StatelessWidget {
  const _SavedQueues({
    required this.saved,
    required this.filter,
    required this.opening,
    required this.connected,
    required this.onNew,
    required this.onEdit,
    required this.onOpen,
    required this.onForget,
    required this.onFilter,
  });
  final List<_Row> saved;
  final String filter;
  final String? opening;
  final bool Function(_Row row) connected;
  final VoidCallback onNew;
  final ValueChanged<_Row> onEdit, onOpen, onForget;
  final ValueChanged<String> onFilter;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final rows = saved
        .where(
          (row) => [
            row['name'],
            _brokers[row['kind']],
            row['host'],
            row['port'],
          ].any((v) => '$v'.toLowerCase().contains(filter.trim())),
        )
        .toList();
    return ConnectionPicker(
      section: 'queues',
      title: l.queuesTitle,
      onNew: opening == null ? onNew : null,
      onSearch: onFilter,
      count: rows.length,
      empty: saved.isEmpty ? l.externalVaultNoConnections : l.wslcNoMatches,
      itemBuilder: (context, i, compact) {
        final row = rows[i], name = row['name'] as String;
        return SavedConnectionRow(
          key: ValueKey('queue-row-$name'),
          name: name,
          detail: "${_brokers[row['kind']]} · ${row['host']}:${row['port']}",
          icon: _brokerIcon(row['kind'] as String),
          compact: compact,
          open: connected(row),
          busy: opening == name,
          onOpen: opening == null ? () => onOpen(row) : null,
          menu: PopupMenuButton<String>(
            enabled: opening == null,
            icon: const Icon(Icons.more_horiz),
            onSelected: (action) => action == 'edit' ? onEdit(row) : onForget(row),
            itemBuilder: (_) => [
              PopupMenuItem(value: 'edit', child: Text(l.commonEdit)),
              PopupMenuItem(value: 'forget', child: Text(l.queuesForget)),
            ],
          ),
        );
      },
    );
  }
}

class _QueuePassword extends StatefulWidget {
  const _QueuePassword({required this.row});
  final _Row row;
  @override
  State<_QueuePassword> createState() => _QueuePasswordState();
}

class _QueuePasswordState extends State<_QueuePassword> {
  final password = TextEditingController();
  void submit() => closeDialog(context, Uint8List.fromList(utf8.encode(password.text)));
  @override
  void dispose() {
    password.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n, row = widget.row;
    return GlassDialog(
      title: row['name'] as String,
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: 12,
          children: [
            Text("${_brokers[row['kind']]}  ·  ${row['host']}:${row['port']}"),
            GlassField(
              controller: password,
              secret: true,
              autofocus: true,
              placeholder: l.dbPassword,
              semanticLabel: l.dbPassword,
            ),
          ],
        ),
      ),
      onSubmit: submit,
      secondaryActions: [GlassButton(label: l.commonCancel, onPressed: () => closeDialog<Uint8List>(context))],
      primaryAction: GlassButton.prominent(label: l.commonConnect, icon: Icons.link, onPressed: submit),
    );
  }
}
