import 'dart:convert';

import 'package:consolecrypt/core/bridge/mapping.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/models/navigation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('the bundled symbol map round-trips through saved folders', () async {
    final catalog = jsonDecode(await rootBundle.loadString('assets/nerd-fonts/symbols.json')) as Map<String, dynamic>;
    expect(catalog.length, greaterThan(6000));
    for (final code in catalog.values.cast<int>()) {
      final key = navigationNerdIconKey(code);
      expect(navigationNerdCodePoint(key), code);
      final folder = NavigationGroup(id: 'test', name: 'Group', icon: key);
      expect(NavigationGroup.fromJson(folder.toJson())!.icon, key);
    }
    for (final key in ['nf:01234', 'nf:f1af1', 'nf:fffff', 'nf:f010z']) {
      expect(NavigationGroup.fromJson({'id': 'test', 'name': 'Group', 'icon': key})!.icon, 'folder');
    }
  });

  test('profile choices round-trip independently through the actual device settings codec', () {
    final original = LocalSettings(
      navigationByProfile: {
        'profile-a': NavigationPreferences(visibility: {'hosts': true, 'docker': false, 'future-section': false}),
        'profile-b': NavigationPreferences(visibility: {'docker': true}),
      },
    );
    final restored = localSettingsFromJson(decodeObject(encodeJson(localSettingsToJson(original))));
    expect(restored.navigationByProfile['profile-a']!.visible('docker'), isFalse);
    expect(restored.navigationByProfile['profile-b']!.visible('docker'), isTrue);
    expect(restored.navigationByProfile['profile-a']!.visibility, contains('future-section'));
    expect(restored.copyWith(terminalFontSize: 16).navigationByProfile, same(restored.navigationByProfile));
    expect(localSettingsToJson(restored), localSettingsToJson(original));
    expect(localSettingsFromJson(<String, Object?>{}).navigationByProfile, isEmpty);
  });

  test('new sections are not pinned in existing explicit choices; unknown IDs cannot alter defaults', () {
    final preferences = NavigationPreferences(visibility: {'hosts': true, '/arbitrary/code': true});
    expect(preferences.visible('automation'), isFalse);
    final changed = preferences.withVisibility('hosts', false);
    expect(preferences.visible('hosts'), isTrue);
    expect(changed.visible('hosts'), isFalse);
    expect(() => changed.visibility['hosts'] = true, throwsUnsupportedError);
  });

  test('a legacy layout gains folders without changing visibility or another profile', () {
    final local = localSettingsFromJson({
      'navigation_by_profile': {
        'p': {
          'version': 1,
          'visibility': {'hosts': true, 'docker': false, 'future-tool': true},
          'order': ['docker', 'future-tool', 'hosts'],
        },
        'other': {
          'version': 1,
          'visibility': {'docker': true},
        },
      },
    });
    final old = local.navigationByProfile['p']!;
    final grouped = old
        .addGroup(const NavigationGroup(id: 'g', name: ' Operations ', icon: 'tools'))
        .moveToGroup('docker', 'g', ['docker', 'hosts'])
        .moveToGroup('hosts', 'g', ['docker', 'hosts'])
        .updateGroup('g', name: 'Production', icon: 'server', collapsed: true)
        .withVisibility('hosts', false);
    final modified = local.copyWith(navigationByProfile: {...local.navigationByProfile, 'p': grouped});
    final restored = localSettingsFromJson(decodeObject(encodeJson(localSettingsToJson(modified))));
    final result = restored.navigationByProfile['p']!;
    expect(result.toJson(), grouped.toJson());
    expect(restored.navigationByProfile['other']!.toJson(), local.navigationByProfile['other']!.toJson());
    expect(result.groups.single.name, 'Production');
    expect(result.groupFor('hosts')?.icon, 'server');
    expect(result.groupFor('docker')?.collapsed, isTrue);
    expect(result.visible('docker'), isFalse);
    expect(result.visible('future-tool'), isTrue);
    final removed = result.removeGroup('g');
    expect(removed.order, result.order);
    expect(removed.visibility, result.visibility);
    expect(removed.toJson()['version'], 1);
    expect(removed.groups, isEmpty);
    expect(removed.membership, isEmpty);
  });

  test('moving before a sibling is atomic and reordering children preserves other sections', () {
    final ids = ['a', 'b', 'c', 'd', 'unavailable'];
    final preferences = NavigationPreferences(
      visibility: {for (final id in ids) id: true},
      order: ids,
      groups: const [
        NavigationGroup(id: 'g', name: 'One'),
        NavigationGroup(id: 'h', name: 'Two'),
      ],
      membership: const {'a': 'g', 'c': 'g', 'd': 'h'},
    );
    final reordered = preferences.reorder(['c', 'a'], ids);
    expect(reordered.order, ['c', 'b', 'a', 'd', 'unavailable']);
    final moved = reordered.moveToGroup('d', 'g', ids, beforeId: 'a');
    expect(moved.order, ['c', 'b', 'd', 'a', 'unavailable']);
    expect(moved.groupFor('d')?.id, 'g');
    expect(moved.moveToGroup('c', 'missing', ids), same(moved));
    expect(moved.moveToGroup('b', 'h', ids, beforeId: 'a'), same(moved));
    expect(moved.moveToGroup('c', null, ids).groupFor('c'), isNull);
    expect(moved.reorderGroups(['h', 'g']).groups.map((g) => g.id), ['h', 'g']);
    expect(moved.reorderGroups(['g', 'g']), same(moved));
  });

  test('a malformed folder cannot drop valid folders or sections', () {
    final parsed = NavigationPreferences.fromJson({
      'version': 2,
      'visibility': {'hosts': true, 'other': true},
      'groups': [
        {'id': 'g', 'name': 'OK', 'icon': 'unknown'},
        {'id': '', 'name': 'broken'},
        {'id': 'g', 'name': 'duplicate'},
      ],
      'membership': {'hosts': 'g', 'other': 'missing'},
    })!;
    expect(parsed.groups.single.name, 'OK');
    expect(parsed.groups.single.icon, 'folder');
    expect(parsed.groupFor('other'), isNull);
    expect(parsed.visible('other'), isTrue);
    final legacy = NavigationPreferences.fromJson({...parsed.toJson(), 'version': 1})!;
    expect(legacy.membership, isEmpty);
    expect(legacy.groups, isEmpty);
  });

  test('malformed records fall back independently; future schema is retained without editing', () {
    final restored = NavigationPreferences.profilesFromJson({
      'valid': {
        'version': 1,
        'visibility': {'hosts': true, 'docker': 'no'},
      },
      'bad': {'version': 'one', 'visibility': <String, bool>{}},
      'future': {
        'version': 3,
        'visibility': {'unknown-v3': false},
        'future-feature': ['kept'],
      },
    });
    expect(restored.keys, unorderedEquals(['valid', 'future']));
    expect(restored['valid']!.visibility, {'hosts': true});
    expect(restored['future']!.supported, isFalse);
    expect(restored['future']!.visible('hosts'), isTrue);
    expect(restored['future']!.toJson()['version'], 3);
    expect(restored['future']!.toJson()['future-feature'], ['kept']);
    expect(() => restored['future']!.withVisibility('hosts', false), throwsStateError);
  });
}
