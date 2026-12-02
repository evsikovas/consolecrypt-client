import 'dart:convert';

import 'package:consolecrypt/app/gate.dart';
import 'package:consolecrypt/app/router.dart';
import 'package:consolecrypt/core/models/models.dart';
import 'package:consolecrypt/core/security/secret_text.dart';
import 'package:consolecrypt/core/services/errors.dart';
import 'package:consolecrypt/hosts/host_auth_section.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../helpers/test_app.dart';

const _s3 = {
  'kind': 's3',
  'endpoint': 'https://one.example',
  'bucket': 'backups',
  'region': 'us-east-1',
  'access_key': 'public-id',
};
const _nfs = {'kind': 'nfs', 'host': 'nas', 'export': '/archive', 'uid': 1000, 'gid': 1000};
const _smb = {'kind': 'smb', 'host': 'nas', 'share': 'docs', 'username': 'reader', 'domain': 'OFFICE'};

void main() {
  testWidgets('Credentials imports legacy storage offline, isolates vaults and retries safely', (tester) async {
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.debugCreateUnlockedLocalProfile();
    final scope = '${backend.profiles.currentProfiles.activeId!.value}/${backend.vault.currentStatus.vaultId!.value}';
    final settings = backend.settings;
    final other = jsonEncode([
      {'name': 'Different vault', ..._nfs},
    ]);
    final broken = {'name': 'Recover later', ..._s3, 'sealed_access_key': 'invalid-legacy-envelope'};
    final records = [
      {'name': 'Snapshots', ..._s3},
      {'name': 'Snapshots', ..._s3, 'endpoint': 'https://two.example'},
      {'name': 'NAS archive', ..._nfs},
      broken,
    ];
    await settings.updateLocal(
      settings.currentLocal.copyWith(remoteFileConnections: {scope: jsonEncode(records), 'other/vault': other}),
    );
    await backend.vault.lock();
    await pumpApp(tester, backend);
    expect(jsonDecode(settings.currentLocal.remoteFileConnections[scope]!), records);
    backend.sync.setOffline(true);
    final passphrase = SecretText('violet-anchor-muffin-glacier-42');
    try {
      await backend.vault.unlockWithPassphrase(passphrase);
    } finally {
      passphrase.wipe();
    }
    await settle(tester);
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    container.read(routerProvider).go(AppRoutes.credentials);
    await settle(tester);
    expect(find.text('Snapshots'), findsNWidgets(2));
    expect(find.text('Amazon S3 · https://one.example/backups'), findsOneWidget);
    expect(find.text('Amazon S3 · https://two.example/backups'), findsOneWidget);
    expect(find.text('NFSv3 · nas:/archive'), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);
    final imported = backend.cloud.activeData!.credentials.map((c) => c.id).toSet();
    expect(imported, hasLength(3));
    expect(jsonDecode(settings.currentLocal.remoteFileConnections[scope]!), [broken]);
    expect(settings.currentLocal.remoteFileConnections['other/vault'], other);
    await tester.tap(find.text('Retry'));
    await settle(tester);
    expect(jsonDecode(settings.currentLocal.remoteFileConnections[scope]!), [broken]);

    // A settings snapshot can be replayed if the client stopped between a
    // successful vault write and removal of the row in local settings.
    await settings.updateLocal(
      settings.currentLocal.copyWith(
        remoteFileConnections: {
          ...settings.currentLocal.remoteFileConnections,
          scope: jsonEncode(records.take(3).toList()),
        },
      ),
    );
    await settle(tester);
    expect(backend.cloud.activeData!.credentials.map((c) => c.id).toSet(), imported);
    expect(settings.currentLocal.remoteFileConnections, {'other/vault': other});
    expect(find.text('Retry'), findsNothing);
    await tester.tap(find.text('NAS archive'));
    await settle(tester);
    expect(find.text('NFSv3'), findsOneWidget);
    expect(find.text('UID'), findsOneWidget);
    expect(find.text('GID'), findsOneWidget);
    expect(find.byKey(const ValueKey('reveal-password')), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('storage secrets stay with the destination and are excluded from SSH pickers', (tester) async {
    final backend = testBackend(seed: false);
    addTearDown(backend.dispose);
    await backend.debugCreateUnlockedLocalProfile();
    final scope = '${backend.profiles.currentProfiles.activeId!.value}/${backend.vault.currentStatus.vaultId!.value}';
    final pass = SecretText('fixture-passphrase');
    try {
      await backend.inventory.saveStorageCredential(scope: scope, name: 'Team files', storage: _smb, password: pass);
    } finally {
      pass.wipe();
    }
    final saved = backend.cloud.activeData!.credentials.single;
    expect(saved.username, 'reader');
    expect(saved.secretId, isNotNull);
    expect(saved.copyWith(name: 'Renamed').storage, _smb);
    await backend.inventory.saveStorageCredential(scope: scope, id: saved.id, name: 'Renamed', storage: _smb);
    await pumpApp(tester, backend);
    final container = ProviderScope.containerOf(tester.element(find.byType(Navigator).first));
    container.read(routerProvider).go(AppRoutes.credentials);
    await settle(tester);
    await tester.tap(find.text('Renamed'));
    await settle(tester);
    expect(find.text('SMB'), findsOneWidget);
    expect(find.text('reader'), findsOneWidget);
    expect(find.text('OFFICE'), findsOneWidget);
    expect(find.text('fixture-passphrase'), findsNothing);
    await tapKey(tester, 'reveal-password');
    expect(find.text('fixture-passphrase'), findsOneWidget);
    await tester.tap(find.text('Close').last);
    await settle(tester);
    final context = tester.element(find.byKey(ValueKey('credential-${saved.id.value}')));
    final picker = showDialog<Credential>(context: context, builder: (_) => const HostCredentialPickerDialog());
    await settle(tester);
    expect(find.byKey(const ValueKey('pick-credential-Renamed')), findsNothing);
    await tester.tap(find.text('Cancel').last);
    await settle(tester);
    expect(await picker, isNull);
    await backend.inventory.saveStorageCredential(
      scope: scope,
      id: saved.id,
      name: 'Renamed',
      storage: {..._smb, 'host': 'other-nas'},
    );
    expect(backend.cloud.activeData!.credentials.single.secretId, isNull);
    await expectLater(backend.inventory.revealCredentialSecret(saved.id), throwsA(isA<AppException>()));
    expect(tester.takeException(), isNull);
  });
}
