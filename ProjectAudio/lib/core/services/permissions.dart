/// Runtime permission helpers (asked only when a feature needs them).
library;

import 'dart:io';

import 'package:permission_handler/permission_handler.dart';

/// Read access to audio in shared storage: READ_MEDIA_AUDIO on Android 13+,
/// storage (read + write) on Android 12 and lower.
Future<bool> requestAudioPermission() async {
  if (!Platform.isAndroid) return true;
  final statuses = await [Permission.audio, Permission.storage].request();
  return statuses.values.any((s) => s.isGranted || s.isLimited);
}

/// "All files access" (MANAGE_EXTERNAL_STORAGE, Android 11+): lets the app
/// save to any folder, including SD cards. (Android 10 and lower use the
/// regular storage permission instead; callers re-check by writing.)
Future<bool> hasAllFilesAccess() async {
  if (!Platform.isAndroid) return true;
  return Permission.manageExternalStorage.isGranted;
}

/// Opens the system "All files access" screen for this app. Returns
/// whether access is granted afterwards.
Future<bool> requestAllFilesAccess() async {
  if (!Platform.isAndroid) return true;
  final status = await Permission.manageExternalStorage.request();
  return status.isGranted;
}
