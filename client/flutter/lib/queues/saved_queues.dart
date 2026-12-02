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
    final t = GlassTokens.of(context), l = context.l10n;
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
    return Align(
      alignment: AlignmentDirectional.topStart,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 960),
        child: CustomScrollView(
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
              sliver: SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Wrap(
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        Text(l.queuesTitle, style: t.typography.title1),
                        GlassButton.prominent(
                          key: const ValueKey('queues-new'),
                          label: l.shellNewConnection,
                          icon: Icons.add,
                          onPressed: opening == null ? onNew : null,
                        ),
                      ],
                    ),
                    const SizedBox(height: 16),
                    if (saved.isNotEmpty) ...[
                      GlassField(
                        leadingIcon: Icons.search,
                        search: true,
                        placeholder: l.commonSearch,
                        onChanged: onFilter,
                      ),
                      const SizedBox(height: 16),
                    ],
                    Text(l.queuesSaved, style: t.typography.bodyEmph),
                    const SizedBox(height: 8),
                  ],
                ),
              ),
            ),
            if (rows.isEmpty)
              SliverFillRemaining(
                hasScrollBody: false,
                child: Center(
                  child: Text(
                    saved.isEmpty ? l.externalVaultNoConnections : l.wslcNoMatches,
                    style: t.typography.body.copyWith(color: t.secondaryLabel),
                  ),
                ),
              )
            else
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                sliver: SliverList.separated(
                  itemCount: rows.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (context, i) {
                    final row = rows[i], name = row['name'] as String;
                    return ListTile(
                      key: ValueKey('queue-row-$name'),
                      contentPadding: const EdgeInsetsDirectional.only(start: 8),
                      leading: Icon(_brokerIcon(row['kind'] as String)),
                      title: Row(
                        children: [
                          Flexible(child: Text(name, maxLines: 1, overflow: TextOverflow.ellipsis)),
                          if (connected(row)) ...[
                            const SizedBox(width: 8),
                            Icon(Icons.link, size: 15, color: t.palette.success, semanticLabel: l.queuesConnected),
                          ],
                        ],
                      ),
                      subtitle: Text(
                        "${_brokers[row['kind']]}  ·  ${row['host']}:${row['port']}",
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      onTap: opening == null ? () => onOpen(row) : null,
                      trailing: opening == name
                          ? SizedBox.square(
                              dimension: 20,
                              child: CircularProgressIndicator(strokeWidth: 2, semanticsLabel: l.queuesOpening),
                            )
                          : PopupMenuButton<String>(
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
                ),
              ),
          ],
        ),
      ),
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
