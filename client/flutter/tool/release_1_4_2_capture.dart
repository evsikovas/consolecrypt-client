// Flutter release screenshots use only an isolated demo vault and fixture hosts.
import 'dart:io';

import 'package:consolecrypt/core/models/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../test/widget/automation_jobs_test.dart' show captureRelease142;

void main() {
  final locale = AppLocale.values.byName(Platform.environment['CC_GUIDE_LANGUAGE'] ?? 'en');
  testWidgets('capture localized automation and editor settings', (tester) async {
    await captureRelease142(tester, locale);
  }, variant: const TargetPlatformVariant({TargetPlatform.windows}));
}
