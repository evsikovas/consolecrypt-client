import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:material_ui/material_ui.dart';

class StorageMigrationApp extends StatelessWidget {
  const StorageMigrationApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    debugShowCheckedModeBanner: false,
    localizationsDelegates: const [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates],
    supportedLocales: AppLocalizations.supportedLocales,
    home: Builder(
      builder: (context) {
        final l10n = context.l10n;
        return Scaffold(
          body: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 560),
              child: Padding(
                padding: const EdgeInsets.all(32),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.drive_file_move_outline, size: 40),
                    const SizedBox(height: 16),
                    Text(l10n.storageMigrationTitle, style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
                    const SizedBox(height: 12),
                    Text(l10n.storageMigrationBody),
                    const SizedBox(height: 12),
                    const SelectableText(
                      // l10n-ignore: fixed filesystem path
                      '~/.consolecrypt',
                      style: TextStyle(fontFamily: 'monospace'),
                    ),
                    const SizedBox(height: 20),
                    const LinearProgressIndicator(),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}
