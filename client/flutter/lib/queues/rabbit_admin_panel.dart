import 'dart:convert';
import 'dart:typed_data';

import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:consolecrypt/queues/queues_screen.dart' show QueueBridge;
import 'package:consolecrypt/queues/rabbit_management_api.dart';
import 'package:consolecrypt/src/rust/api/error.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

part 'rabbit_admin_form.dart';

typedef _Row = Map<String, dynamic>;

enum _Resource {
  users('user', Icons.person_outline),
  permissions('permission', Icons.vpn_key_outlined),
  policies('policy', Icons.rule_outlined),
  vhosts('vhost', Icons.dns_outlined);

  const _Resource(this.singular, this.icon);
  final String singular;
  final IconData icon;
  String label(AppLocalizations l) => switch (this) {
    users => l.rabbitAdminUsers,
    permissions => l.rabbitAdminPermissions,
    policies => l.rabbitAdminPolicies,
    vhosts => l.rabbitAdminVhosts,
  };
  String action(AppLocalizations l, {required bool edit}) => switch (this) {
    users => edit ? l.rabbitAdminEditUser : l.rabbitAdminNewUser,
    permissions => edit ? l.rabbitAdminEditPermission : l.rabbitAdminNewPermission,
    policies => edit ? l.rabbitAdminEditPolicy : l.rabbitAdminNewPolicy,
    vhosts => edit ? l.rabbitAdminEditVhost : l.rabbitAdminNewVhost,
  };
  String deleteHint(AppLocalizations l) => switch (this) {
    users => l.rabbitAdminRemoveUser,
    permissions => l.rabbitAdminRemovePermission,
    policies => l.rabbitAdminRemovePolicy,
    vhosts => l.rabbitAdminRemoveVhost,
  };
  List<String> get idFields => switch (this) {
    permissions => const ['user', 'vhost'],
    policies => const ['name', 'vhost'],
    _ => const ['name'],
  };
  _Row identity(_Row row) => {for (final key in idFields) key: row[key]};
  String title(_Row row) => (this == permissions ? row['user'] : row['name']).toString();
  String subtitle(AppLocalizations l, _Row row) => switch (this) {
    users => _tagText(row['tags']),
    permissions => row['vhost'].toString(),
    policies => [
      row['vhost'],
      row['pattern'],
      _targetLabel(l, row['apply-to']?.toString() ?? ''),
    ].whereType<String>().join('  ·  '),
    vhosts => [
      _vhostField(row, 'description'),
      _tagText(_vhostField(row, 'tags')),
    ].whereType<String>().where((s) => s.isNotEmpty).join('  ·  '),
  };
}

Object? _vhostField(_Row row, String key) {
  final metadata = row['metadata'];
  return row[key] ?? (metadata is Map ? metadata[key] : null);
}

String _targetLabel(AppLocalizations l, String value) => switch (value) {
  'all' => l.rabbitAdminAllTargets,
  'queues' => l.queuesTitle,
  'exchanges' => l.rabbitOverviewExchanges,
  'classic_queues' => l.rabbitAdminClassicQueues,
  'quorum_queues' => l.rabbitAdminQuorumQueues,
  'streams' => l.rabbitAdminStreams,
  _ => value,
};

String _tagText(Object? value) => value is List ? value.join(', ') : value?.toString() ?? '';

String _adminError(AppLocalizations l, Object error) {
  final rule = error is BridgeError ? error.details['rule'] : null;
  return switch (rule) {
    'authentication' || 'forbidden' => l.queuesDenied,
    'network' => l.queuesNetwork,
    'timeout' => l.queuesTimeout,
    'limit' => l.queuesLimit,
    'invalid' => l.rabbitAdminInvalid,
    'exists' => l.rabbitAdminExists,
    'not_found' => l.rabbitAdminNotFound,
    'precondition' => l.rabbitAdminPrecondition,
    _ => l.queuesProtocol,
  };
}

class RabbitAdminPanel extends StatelessWidget {
  const RabbitAdminPanel({super.key, required this.sessionId, required this.api});
  final String sessionId;
  final QueueBridge api;

  @override
  Widget build(BuildContext context) => _Session(key: ValueKey(sessionId), api: api, sessionId: sessionId);
}

class _Session extends ConsumerStatefulWidget {
  const _Session({super.key, required this.api, required this.sessionId});
  final String sessionId;
  final QueueBridge api;
  @override
  ConsumerState<_Session> createState() => _SessionState();
}

enum _View { list, edit, remove }

class _SessionState extends ConsumerState<_Session> {
  _Resource resource = _Resource.users;
  _View view = _View.list;
  _Row? selected;
  int page = 1;
  bool removing = false;
  bool openingUserDialog = false;
  ModalRoute<bool>? userDialog;
  Object? removeError;
  late Future<_Row> result = _read();

  Future<_Row> _read() async {
    final rows = await widget.api.inspect(widget.sessionId, {
      'op': 'rabbit_list',
      'resource': resource.name,
      'page': page,
      'page_size': 50,
    });
    final data = rows.single;
    if (data['items'] is! List) throw const FormatException('Invalid RabbitMQ list');
    return data;
  }

  void _reload([int? next]) => setState(() {
    page = next ?? page;
    view = _View.list;
    selected = null;
    result = _read();
  });

  Future<void> _open(_View target, [_Row? row]) async {
    if (target == _View.edit && resource == _Resource.users) {
      if (openingUserDialog) return;
      openingUserDialog = true;
      try {
        final saved = await showAppDialog<bool>(
          context,
          secure: true,
          builder: (context) {
            final route = ModalRoute.of<bool>(context)!;
            if (!mounted) {
              _removeDialog(route);
              return const SizedBox.shrink();
            }
            userDialog = route;
            void finish(bool saved) {
              if (route.isCurrent) {
                closeDialog(context, saved);
              } else if (route.isActive) {
                route.navigator?.removeRoute(route, saved);
              }
            }

            return _AdminForm(
              resource: _Resource.users,
              existing: row,
              onCancel: () => finish(false),
              onSave: _mutate,
              onSaved: () => finish(true),
            );
          },
        );
        if (mounted && saved == true) _reload();
      } finally {
        openingUserDialog = false;
        userDialog = null;
      }
      return;
    }
    setState(() {
      view = target;
      selected = row;
      removeError = null;
    });
  }

  void _removeDialog(ModalRoute<dynamic> route) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (route.isActive) route.navigator?.removeRoute(route);
    });
  }

  @override
  void dispose() {
    final dialog = userDialog;
    if (dialog != null) _removeDialog(dialog);
    super.dispose();
  }

  Future<void> _mutate(_Row request, {Uint8List? password}) async {
    await ref.read(rabbitManagementProvider).mutate(widget.sessionId, request, password: password);
  }

  Future<void> _delete() async {
    final row = selected;
    if (removing || row == null) return;
    setState(() {
      removing = true;
      removeError = null;
    });
    try {
      await _mutate({'op': 'delete_${resource.singular}', ...resource.identity(row)});
      if (!mounted) return;
      final data = await result;
      if (mounted) _reload(page > 1 && (data['items'] as List).length == 1 ? page - 1 : page);
    } catch (e) {
      if (mounted) setState(() => removeError = e);
    } finally {
      if (mounted) setState(() => removing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (view == _View.edit) {
      return _AdminForm(
        resource: resource,
        existing: selected,
        onCancel: () => _open(_View.list),
        onSave: _mutate,
        onSaved: () => _reload(),
      );
    }
    if (view == _View.remove) {
      final row = selected!;
      final name = resource.idFields.contains('vhost')
          ? '${resource.title(row)} · ${row['vhost']}'
          : resource.title(row);
      return SingleChildScrollView(
        padding: const EdgeInsets.all(16),
        child: Align(
          alignment: AlignmentDirectional.topStart,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 520),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: 12,
              children: [
                Text(l.rabbitAdminRemove(name), style: GlassTokens.of(context).typography.title2),
                Text(resource.deleteHint(l)),
                if (removeError != null)
                  Text(_adminError(l, removeError!), style: TextStyle(color: Theme.of(context).colorScheme.error)),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    GlassButton(
                      key: const ValueKey('rabbit-admin-cancel'),
                      label: l.commonCancel,
                      autofocus: true,
                      onPressed: removing ? null : () => _open(_View.list),
                    ),
                    GlassButton.destructive(
                      key: const ValueKey('rabbit-admin-confirm-delete'),
                      label: l.commonDelete,
                      onPressed: removing ? null : _delete,
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      );
    }
    final browser = Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              spacing: 6,
              children: [
                for (final item in _Resource.values)
                  ChoiceChip(
                    key: ValueKey('rabbit-admin-tab-${item.name}'),
                    label: Text(item.label(l)),
                    selected: item == resource,
                    onSelected: (_) {
                      if (resource != item) {
                        resource = item;
                        _reload(1);
                      }
                    },
                  ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 4),
            child: Row(
              children: [
                Expanded(
                  child: Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: GlassButton(
                      key: const ValueKey('rabbit-admin-new'),
                      label: resource.action(l, edit: false),
                      icon: Icons.add,
                      onPressed: () => _open(_View.edit),
                    ),
                  ),
                ),
                GlassIconButton(icon: Icons.refresh_rounded, tooltip: l.dbRefresh, onPressed: () => _reload()),
              ],
            ),
          ),
          const Divider(key: ValueKey('rabbit-admin-divider'), height: 1),
          Expanded(
            child: FutureBuilder<_Row>(
              future: result,
              builder: (context, snapshot) {
                if (snapshot.connectionState != ConnectionState.done) {
                  return const Center(child: CircularProgressIndicator());
                }
                if (snapshot.hasError) return Center(child: Text(_adminError(l, snapshot.error!)));
                final data = snapshot.requireData;
                final items = (data['items'] as List).whereType<_Row>().toList();
                final pages = (data['page_count'] as num?)?.toInt() ?? 1;
                return Column(
                  children: [
                    Expanded(
                      child: items.isEmpty
                          ? Center(child: Text(l.queuesEmpty))
                          : ListView.separated(
                              itemCount: items.length,
                              separatorBuilder: (_, _) => const Divider(height: 1),
                              itemBuilder: (context, index) {
                                final row = items[index], subtitle = resource.subtitle(l, row);
                                return ListTile(
                                  dense: true,
                                  contentPadding: const EdgeInsetsDirectional.only(start: 6, end: 2),
                                  leading: Icon(resource.icon, size: 18),
                                  title: Text(resource.title(row), maxLines: 1, overflow: TextOverflow.ellipsis),
                                  subtitle: subtitle.isEmpty
                                      ? null
                                      : Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis),
                                  onTap: () => _open(_View.edit, row),
                                  trailing: PopupMenuButton<_View>(
                                    key: ValueKey('rabbit-admin-actions-$index'),
                                    onSelected: (target) => _open(target, row),
                                    itemBuilder: (_) => [
                                      PopupMenuItem(value: _View.edit, child: Text(l.commonEdit)),
                                      PopupMenuItem(value: _View.remove, child: Text(l.commonDelete)),
                                    ],
                                  ),
                                );
                              },
                            ),
                    ),
                    if (page > 1 || pages > 1)
                      Row(
                        mainAxisAlignment: MainAxisAlignment.end,
                        children: [
                          GlassIconButton(
                            icon: Icons.chevron_left,
                            tooltip: MaterialLocalizations.of(context).previousPageTooltip,
                            onPressed: page > 1 ? () => _reload(page - 1) : null,
                          ),
                          Flexible(child: Text(l.rabbitAdminPage(page, pages < page ? page : pages))),
                          GlassIconButton(
                            icon: Icons.chevron_right,
                            tooltip: MaterialLocalizations.of(context).nextPageTooltip,
                            onPressed: page < pages ? () => _reload(page + 1) : null,
                          ),
                        ],
                      ),
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
    return LayoutBuilder(
      builder: (_, constraints) {
        // Keep the tabs, toolbar, list and pager reachable on a short viewport.
        final minimumHeight = MediaQuery.textScalerOf(context).scale(240);
        if (constraints.maxHeight >= minimumHeight) return browser;
        return SingleChildScrollView(
          child: SizedBox(height: minimumHeight, child: browser),
        );
      },
    );
  }
}
