import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:projectaudio/core/services/secure_settings.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/features/downloads/application/download_queue.dart';
import 'package:projectaudio/features/downloads/data/ytdlp_channel_downloader.dart';
import 'package:projectaudio/features/player/application/player_providers.dart';
import 'package:projectaudio/main.dart';

void main() {
  testWidgets(
    'Shell has five tabs (no Downloads tab) and switches between them',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      await initPrefs();
      final db = AppDatabase.forTesting(NativeDatabase.memory());

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            databaseProvider.overrideWithValue(db),
            secureSettingsProvider.overrideWithValue(SecureSettings.inMemory()),
            mediaDownloaderProvider.overrideWithValue(
              const UnsupportedDownloader(),
            ),
            mediaItemProvider.overrideWith((ref) => Stream.value(null)),
            playbackErrorProvider.overrideWith((ref) => Stream.value(null)),
          ],
          child: const ProjectAudioApp(),
        ),
      );
      await tester.pump(const Duration(milliseconds: 100));
      await tester.pump(const Duration(milliseconds: 100));

      for (final label in ['Music', 'Radio', 'Podcasts', 'Files', 'Settings']) {
        expect(find.text(label), findsWidgets, reason: label);
      }
      expect(find.text('Downloads'), findsNothing);

      // Empty library offers a device scan.
      expect(find.text('No music yet'), findsOneWidget);
      expect(find.text('Scan device'), findsOneWidget);

      // Settings: Radiko proxy, downloader entry, theme picker.
      await tester.tap(find.byIcon(Icons.settings_outlined));
      await tester.pump(const Duration(milliseconds: 100));
      expect(find.text('Radiko proxy'), findsOneWidget);
      expect(find.text('Open downloader'), findsOneWidget);

      // Tear down before closing the DB so drift's stream timers finish.
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      await db.close();
    },
  );
}
