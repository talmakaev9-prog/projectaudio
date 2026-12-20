/// Asks once for what long downloads need to survive in the background:
/// notification permission (to show the progress notification) and, for
/// playlists, exemption from battery optimization.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../../core/services/background_work.dart';
import '../../../core/services/prefs_service.dart';
import '../../../main.dart' show prefsProvider;
import '../../../core/ui/motion.dart';

Future<void> prepareBackgroundDownloads(
  BuildContext context,
  WidgetRef ref, {
  required bool bigJob,
}) async {
  if (!Platform.isAndroid) return;
  final prefs = ref.read(prefsProvider);
  if (!prefs.getBool(PrefsService.kNotificationsAsked)) {
    await prefs.setBool(PrefsService.kNotificationsAsked, true);
    await Permission.notification.request();
  }
  if (!bigJob || prefs.getBool(PrefsService.kBatteryPromptDismissed)) return;
  final bg = ref.read(backgroundWorkProvider);
  if (await bg.isIgnoringBatteryOptimizations()) return;
  if (!context.mounted) return;

  final choice = await showDialog<String>(
    context: context,
    animationStyle: context.motion.dialog,
    builder: (ctx) => AlertDialog(
      icon: const Icon(Icons.battery_charging_full),
      title: const Text('Keep downloading in the background?'),
      content: const Text(
        'Big playlists can take a while. ProjectAudio keeps a "Downloading…" '
        'notification so Android doesn\'t stop it, but battery saving can '
        'still pause it when the screen is off.\n\n'
        'Allow ProjectAudio to run in the background (no battery '
        'optimization) so long downloads finish.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(ctx, 'never'),
          child: const Text('Don\'t ask again'),
        ),
        TextButton(
          onPressed: () => Navigator.pop(ctx),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(ctx, 'allow'),
          child: const Text('Allow'),
        ),
      ],
    ),
  );
  if (choice == 'allow') {
    await bg.requestIgnoreBatteryOptimizations();
  } else if (choice == 'never') {
    await prefs.setBool(PrefsService.kBatteryPromptDismissed, true);
  }
}
