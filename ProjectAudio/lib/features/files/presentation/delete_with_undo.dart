/// Confirm → move aside → "Deleted · Undo" → delete for good. Used by the
/// file manager and the Songs list.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/common.dart';
import '../application/file_deletion.dart';

/// Plain-language reason for a refused file change.
String fileErrorMessage(FileSystemException e) {
  final denied =
      (e.osError?.errorCode == 13) ||
      (e.osError?.message.toLowerCase().contains('permission') ?? false);
  return denied
      ? 'Android blocked this change. To edit files on an SD card or '
            'outside Music/Download, allow "All files access" in '
            'Settings → Storage.'
      : 'Failed: ${e.message}';
}

/// [what] names the items in the messages ("3 songs", "\"Intro.mp3\"").
/// [onChanged] runs after the files moved and again after an Undo, so the
/// caller can reload its listing. Returns false when the user cancelled
/// or the OS refused.
Future<bool> deleteWithUndo(
  BuildContext context,
  WidgetRef ref,
  List<String> paths, {
  required String what,
  VoidCallback? onChanged,
}) async {
  if (paths.isEmpty) return false;
  final ok = await confirmDialog(
    context,
    title: 'Delete $what?',
    message:
        'This removes ${paths.length == 1 ? 'it' : 'them'} from the '
        'device. You can undo right after.',
    confirmLabel: 'Delete',
    destructive: true,
  );
  if (!ok || !context.mounted) return false;

  final PendingDelete pending;
  try {
    pending = await ref.read(fileDeletionProvider).stage(paths);
  } on FileSystemException catch (e) {
    if (context.mounted) showSnack(context, fileErrorMessage(e));
    return false;
  }
  onChanged?.call();
  if (!context.mounted) {
    await pending.commit();
    return true;
  }

  // The app-level messenger outlives this screen, so the undo window keeps
  // working after navigating away.
  final messenger = ScaffoldMessenger.of(context)..hideCurrentSnackBar();
  final reason = await messenger
      .showSnackBar(
        SnackBar(
          content: Text('Deleted $what'),
          duration: const Duration(seconds: 6),
          action: SnackBarAction(label: 'Undo', onPressed: () {}),
        ),
      )
      .closed;
  if (reason == SnackBarClosedReason.action) {
    await pending.undo();
    onChanged?.call();
    return false;
  }
  await pending.commit();
  return true;
}
