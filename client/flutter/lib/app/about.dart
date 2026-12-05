import 'package:consolecrypt/app/app_info.dart';
import 'package:consolecrypt/app/brand.dart';
import 'package:consolecrypt/core/glass/glass.dart';
import 'package:consolecrypt/core/l10n/l10n.dart';
import 'package:consolecrypt/core/providers.dart';
import 'package:consolecrypt/core/widgets/dialogs.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

/// "About ConsoleCrypt" (Settings → About and the macOS app menu): brand,
/// version, author and licences (ADR-0005). A synced profile also shows
/// where its sync server offers its source code (AGPL, `GET /v1/meta`).
Future<void> showAboutConsoleCrypt(BuildContext context) =>
    showAppDialog<void>(context, builder: (context) => const AboutConsoleCryptDialog());

class AboutConsoleCryptDialog extends StatelessWidget {
  const AboutConsoleCryptDialog({super.key});

  @override
  Widget build(BuildContext context) {
    final l10n = context.l10n;
    return GlassDialog(
      key: const ValueKey('about-dialog'),
      title: l10n.aboutTitle(kAppName),
      width: 480,
      content: const AboutConsoleCryptContent(),
      primaryAction: GlassButton.prominent(
        key: const ValueKey('about-close'),
        label: l10n.commonClose,
        autofocus: true,
        onPressed: () => closeDialog<void>(context),
      ),
      onSubmit: () => closeDialog<void>(context),
    );
  }
}

/// Body of the About dialog (also embedded in Settings → About).
/// The source-code link of the active profile's sync server; null for local
/// profiles, unreachable servers or servers that do not offer one.
final syncServerSourceProvider = FutureProvider.autoDispose<String?>((ref) async {
  final server = ref.watch(activeProfileProvider.select((p) => p?.serverUrl));
  if (server == null) return null;
  try {
    return (await ref.read(authServiceProvider).probeServer(server)).sourceCodeUrl;
  } on Object {
    return null;
  }
});

class AboutConsoleCryptContent extends ConsumerWidget {
  const AboutConsoleCryptContent({super.key, this.compact = false});

  /// Settings card: a smaller logo next to the facts.
  final bool compact;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final tokens = GlassTokens.of(context);
    final t = tokens.typography;
    final l10n = context.l10n;
    final serverSource = ref.watch(syncServerSourceProvider).value;
    Widget link(String label, Uri uri, String key) => Semantics(
      link: true,
      child: InkWell(
        key: ValueKey(key),
        onTap: () async {
          try {
            if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return;
          } on Exception {
            // The OS may have no handler for this scheme.
          }
          if (context.mounted) {
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(l10n.aboutOpenLinkError)));
          }
        },
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s4),
          child: Text(
            label,
            style: t.callout.copyWith(
              color: Theme.of(context).colorScheme.primary,
              decoration: TextDecoration.underline,
            ),
          ),
        ),
      ),
    );
    Widget row(String label, Widget value) => Padding(
      padding: const EdgeInsets.symmetric(vertical: GlassSpacing.s4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 150,
            child: Text(label, style: t.body.copyWith(color: tokens.secondaryLabel)),
          ),
          Expanded(
            child: DefaultTextStyle.merge(
              style: t.body.copyWith(color: tokens.palette.label),
              child: value,
            ),
          ),
        ],
      ),
    );
    final facts = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!compact) ...[const BrandMark.wordmark(height: 40), const SizedBox(height: GlassSpacing.s8)],
        Text(l10n.aboutTagline, style: t.bodyEmph.copyWith(color: tokens.palette.label)),
        const SizedBox(height: GlassSpacing.s4),
        Text(l10n.aboutWorkspaceTools, style: t.body),
        const SizedBox(height: GlassSpacing.s4),
        Text(
          l10n.aboutVersion(kAppFullVersion),
          key: const ValueKey('about-version'),
          style: t.callout.copyWith(color: tokens.secondaryLabel),
        ),
        const SizedBox(height: GlassSpacing.s16),
        row(
          l10n.aboutAuthor,
          Wrap(
            key: const ValueKey('about-author'),
            spacing: GlassSpacing.s8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              const SelectableText(kAppAuthor),
              link(kAppAuthorEmail, Uri(scheme: 'mailto', path: kAppAuthorEmail), 'about-email'),
            ],
          ),
        ),
        const SizedBox(height: GlassSpacing.s8),
        Text(l10n.aboutLicenses, style: t.bodyEmph.copyWith(color: tokens.palette.label)),
        row(l10n.aboutLicenseClient, Text(kAppLicenseDisplayName, style: t.mono.copyWith(color: tokens.palette.label))),
        row(
          l10n.aboutLicenseServer,
          Text(kServerLicenseDisplayName, style: t.mono.copyWith(color: tokens.palette.label)),
        ),
        const SizedBox(height: GlassSpacing.s12),
        Text(l10n.aboutOpenSource, style: t.bodyEmph),
        const SizedBox(height: GlassSpacing.s8),
        link(kAppWebsite, Uri.parse(kAppWebsite), 'about-website'),
        link(kAppSourceUrl, Uri.parse(kAppSourceUrl), 'about-source'),
        link(kAppTelegramUrl, Uri.parse(kAppTelegramUrl), 'about-telegram'),
        if (serverSource != null) ...[
          const SizedBox(height: GlassSpacing.s8),
          Text(l10n.aboutServerSource, style: t.callout.copyWith(color: tokens.secondaryLabel)),
          link(serverSource, Uri.parse(serverSource), 'about-server-source'),
        ],
        const SizedBox(height: GlassSpacing.s4),
        Text(kAppCopyright, style: t.caption.copyWith(color: tokens.palette.tertiary)),
      ],
    );
    return LayoutBuilder(
      builder: (context, bounds) {
        if (bounds.maxWidth < 480) return facts;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            BrandMark.shield(height: compact ? 88 : 120),
            const SizedBox(width: GlassSpacing.s20),
            Expanded(child: facts),
          ],
        );
      },
    );
  }
}
