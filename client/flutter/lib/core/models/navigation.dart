import 'package:consolecrypt/core/models/glass_settings.dart';

/// Stable wire keys for the built-in folder icons.
const navigationGroupIcons = [
  'folder',
  'server',
  'terminal',
  'code',
  'network',
  'database',
  'shield',
  'tools',
  'star',
  'cloud',
  'containers',
  'docker',
  'kubernetes',
  'queues',
  'automation',
  'monitoring',
  'storage',
  'key',
  'tunnels',
  'backups',
  'logs',
  'tasks',
  'scheduler',
  'devices',
  'team',
  'notes',
  'notifications',
  'rdp',
  'tcpdump',
  'sync',
];

String navigationNerdIconKey(int code) => 'nf:${code.toRadixString(16)}';

int? navigationNerdCodePoint(String key) {
  if (key.length != 8 || !key.startsWith('nf:')) return null;
  final code = int.tryParse(key.substring(3), radix: 16);
  // The bundled Nerd Fonts Material Design catalog occupies this contiguous range.
  if (code == null || code < 0xf0001 || code > 0xf1af0 || navigationNerdIconKey(code) != key) return null;
  return code;
}

bool _validGroupIcon(String key) => navigationGroupIcons.contains(key) || navigationNerdCodePoint(key) != null;

/// A user-named folder in the sidebar. Its ID stays fixed across renames.
final class NavigationGroup {
  const NavigationGroup({required this.id, required this.name, this.icon = 'folder', this.collapsed = false});

  static const maxNameLength = 80;
  final String id;
  final String name;
  final String icon;
  final bool collapsed;

  static bool validName(String name) =>
      name.trim().isNotEmpty && name.trim().length <= maxNameLength && !RegExp(r'[\x00-\x1f\x7f]').hasMatch(name);

  NavigationGroup copyWith({String? name, String? icon, bool? collapsed}) =>
      NavigationGroup(id: id, name: name ?? this.name, icon: icon ?? this.icon, collapsed: collapsed ?? this.collapsed);

  Map<String, Object?> toJson() => {'id': id, 'name': name, 'icon': icon, if (collapsed) 'collapsed': true};

  static NavigationGroup? fromJson(Object? value) {
    if (value is! Map) return null;
    final id = value['id'];
    final name = value['name'];
    final icon = value['icon'];
    if (id is! String || id.isEmpty || id.length > 80 || name is! String || !validName(name)) return null;
    return NavigationGroup(
      id: id,
      name: name.trim(),
      icon: icon is String && _validGroupIcon(icon) ? icon : 'folder',
      collapsed: value['collapsed'] == true,
    );
  }
}

/// Layout of the personal vault's sidebar. Stable section IDs survive a change
/// of language or platform. Unknown IDs are preserved without creating routes.
final class NavigationPreferences {
  NavigationPreferences({
    int? schemaVersion,
    this.appearance,
    this.infrastructure,
    required Map<String, bool> visibility,
    List<String> order = const [],
    List<NavigationGroup> groups = const [],
    Map<String, String> membership = const {},
  }) : schemaVersion = schemaVersion ?? (groups.isEmpty ? 1 : 2),
       visibility = Map.unmodifiable(visibility),
       order = List.unmodifiable(order.toSet()),
       groups = List.unmodifiable(groups),
       membership = Map.unmodifiable(membership),
       _futureRecord = null;

  NavigationPreferences._future(this.schemaVersion, Map<String, Object?> record)
    : _futureRecord = Map.unmodifiable(record),
      appearance = null,
      infrastructure = null,
      visibility = const {},
      order = const [],
      groups = const [],
      membership = const {};

  static const maxGroups = 64;
  final int schemaVersion;
  final ProfileAppearance? appearance;
  final NavigationPreferences? infrastructure;
  final Map<String, bool> visibility;
  final List<String> order;
  final List<NavigationGroup> groups;
  final Map<String, String> membership;
  final Map<String, Object?>? _futureRecord;
  bool get supported => schemaVersion == 1 || schemaVersion == 2;

  bool visible(String id, {bool defaultVisible = true}) => supported ? visibility[id] ?? false : defaultVisible;
  NavigationGroup? groupFor(String sectionId) {
    final id = membership[sectionId];
    return id == null ? null : groups.where((group) => group.id == id).firstOrNull;
  }

  NavigationPreferences _copy({
    NavigationPreferences? infrastructure,
    ProfileAppearance? appearance,
    Map<String, bool>? visibility,
    List<String>? order,
    List<NavigationGroup>? groups,
    Map<String, String>? membership,
  }) {
    if (!supported) throw StateError('Unsupported navigation preferences version');
    final folders = groups ?? this.groups;
    return NavigationPreferences(
      infrastructure: infrastructure ?? this.infrastructure,
      appearance: appearance ?? this.appearance,
      visibility: visibility ?? this.visibility,
      order: order ?? this.order,
      groups: folders,
      membership: membership ?? this.membership,
    );
  }

  NavigationPreferences withVisibility(String id, bool value) => _copy(visibility: {...visibility, id: value});

  NavigationPreferences withAppearance(ProfileAppearance value) => _copy(appearance: value);
  NavigationPreferences withInfrastructure(NavigationPreferences value) => _copy(infrastructure: value);

  NavigationPreferences restoreMenu(Map<String, bool> defaults) =>
      _copy(visibility: {...visibility, ...defaults}, order: const [], groups: const [], membership: const {});

  NavigationPreferences addGroup(NavigationGroup group) {
    if (groups.length >= maxGroups ||
        groups.any((g) => g.id == group.id) ||
        !NavigationGroup.validName(group.name) ||
        !_validGroupIcon(group.icon)) {
      return this;
    }
    return _copy(
      groups: [
        ...groups,
        group.copyWith(name: group.name.trim()),
      ],
    );
  }

  NavigationPreferences updateGroup(String id, {String? name, String? icon, bool? collapsed}) {
    if (!groups.any((g) => g.id == id) ||
        (name != null && !NavigationGroup.validName(name)) ||
        (icon != null && !_validGroupIcon(icon))) {
      return this;
    }
    return _copy(
      groups: [
        for (final group in groups)
          group.id == id ? group.copyWith(name: name?.trim(), icon: icon, collapsed: collapsed) : group,
      ],
    );
  }

  NavigationPreferences removeGroup(String id) {
    if (!groups.any((g) => g.id == id)) return this;
    return _copy(
      groups: groups.where((g) => g.id != id).toList(),
      membership: {
        for (final entry in membership.entries)
          if (entry.value != id) entry.key: entry.value,
      },
    );
  }

  NavigationPreferences reorderGroups(List<String> ids) {
    final byId = {for (final group in groups) group.id: group};
    if (ids.length != groups.length || ids.toSet().length != ids.length || !ids.every(byId.containsKey)) return this;
    return _copy(groups: [for (final id in ids) byId[id]!]);
  }

  // Include sections unavailable in this profile and IDs from a newer client. A
  // reorder of one folder only replaces the slots occupied by its members.
  List<String> _fullOrder(Iterable<String> sectionIds) => {...order, ...sectionIds}.toList();

  NavigationPreferences reorder(List<String> arranged, Iterable<String> sectionIds) {
    final all = _fullOrder(sectionIds);
    final moving = arranged.toSet();
    if (arranged.length != moving.length || !moving.every(all.toSet().contains)) return this;
    var index = 0;
    return _copy(order: [for (final key in all) moving.contains(key) ? arranged[index++] : key]);
  }

  NavigationPreferences moveToGroup(
    String sectionId,
    String? groupId,
    Iterable<String> sectionIds, {
    String? beforeId,
  }) {
    if (groupId != null && !groups.any((g) => g.id == groupId)) return this;
    final all = _fullOrder(sectionIds);
    if (!all.contains(sectionId) || beforeId == sectionId) return this;
    if (beforeId != null && (!all.contains(beforeId) || membership[beforeId] != groupId)) return this;
    final next = {...membership};
    if (groupId == null) {
      next.remove(sectionId);
    } else {
      next[sectionId] = groupId;
    }
    all.remove(sectionId);
    final lastSibling = all.lastIndexWhere((id) => membership[id] == groupId);
    final index = beforeId != null
        ? all.indexOf(beforeId)
        : lastSibling < 0
        ? all.length
        : lastSibling + 1;
    all.insert(index, sectionId);
    return _copy(order: all, membership: next);
  }

  List<T> ordered<T>(Iterable<T> items, String Function(T) id) {
    final remaining = {for (final item in items) id(item): item};
    return [
      if (supported)
        for (final key in order) ?remaining.remove(key),
      ...remaining.values,
    ];
  }

  Map<String, Object?> toJson() =>
      _futureRecord ??
      {
        'version': schemaVersion,
        'visibility': visibility,
        if (appearance case final a?)
          'appearance': {'mode': a.mode.name, 'accent': a.accent, 'background': a.background},
        if (infrastructure != null) 'infrastructure': infrastructure!.toJson(),
        if (order.isNotEmpty) 'order': order,
        if (groups.isNotEmpty) 'groups': [for (final group in groups) group.toJson()],
        if (membership.isNotEmpty) 'membership': membership,
      };

  static NavigationPreferences? fromJson(Object? value) => _decode(value, root: true);

  static NavigationPreferences? _decode(Object? value, {required bool root}) {
    if (value is! Map || value['version'] is! int) return null;
    final version = value['version'] as int;
    if (version < 1) return null;
    if (version > 2) {
      // Saving an unrelated setting must preserve records written by a later client.
      return NavigationPreferences._future(version, {
        for (final e in value.entries)
          if (e.key is String) e.key as String: e.value,
      });
    }
    final entries = value['visibility'];
    if (entries is! Map || entries.length > 256) return null;
    final order = value['order'];
    final rawGroups = value['groups'];
    final groups = <String, NavigationGroup>{};
    if (version == 2 && rawGroups is List) {
      for (final raw in rawGroups.take(maxGroups)) {
        final group = NavigationGroup.fromJson(raw);
        if (group != null) groups.putIfAbsent(group.id, () => group);
      }
    }
    final membership = value['membership'];
    return NavigationPreferences(
      schemaVersion: version,
      appearance: root ? profileAppearanceFromJson(value['appearance']) : null,
      infrastructure: root ? _decode(value['infrastructure'], root: false) : null,
      order: order is List && order.length <= 256
          ? [
              for (final id in order)
                if (id is String && id.length <= 80) id,
            ]
          : const [],
      visibility: {
        for (final entry in entries.entries)
          if (entry.key is String && (entry.key as String).length <= 80 && entry.value is bool)
            entry.key as String: entry.value as bool,
      },
      groups: groups.values.toList(),
      membership: {
        if (version == 2 && membership is Map && membership.length <= 256)
          for (final e in membership.entries)
            if (e.key is String && (e.key as String).length <= 80 && groups.containsKey(e.value))
              e.key as String: e.value as String,
      },
    );
  }

  static Map<String, NavigationPreferences> profilesFromJson(Object? value) => {
    if (value is Map)
      for (final entry in value.entries)
        if (entry.key is String && (entry.key as String).length <= 128)
          if (fromJson(entry.value) case final NavigationPreferences preferences) entry.key as String: preferences,
  };
}
