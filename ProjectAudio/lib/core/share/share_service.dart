/// Sharing through the system share sheet, with a clipboard fallback where
/// the platform has no share sheet (or it fails).
library;

import 'dart:io';
import 'dart:ui' show Rect;

import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import 'share_content.dart';

enum ShareOutcome {
  /// Handed to the share sheet (or the user picked a target).
  shared,

  /// The user closed the share sheet.
  dismissed,

  /// No share sheet: the text / link was copied to the clipboard instead.
  copied,

  /// Only local files were to be shared and none of them exist any more.
  missingFiles,

  /// Nothing could be shared or copied.
  failed,
}

class ShareService {
  const ShareService();

  /// Shares [content]. Files that no longer exist are dropped; if nothing
  /// shareable is left the outcome says why instead of opening an empty
  /// sheet. [origin] anchors the sheet on tablets (iPad popover).
  Future<ShareOutcome> share(ShareContent content, {Rect? origin}) async {
    final files = [
      for (final f in content.files)
        if (File(f).existsSync()) f,
    ];
    final text = content.plainText;
    if (files.isEmpty && text.isEmpty) {
      return content.files.isNotEmpty
          ? ShareOutcome.missingFiles
          : ShareOutcome.failed;
    }
    try {
      final result = await SharePlus.instance.share(
        ShareParams(
          title: content.title,
          subject: content.title,
          text: text.isEmpty ? null : text,
          files: files.isEmpty ? null : [for (final f in files) XFile(f)],
          sharePositionOrigin: origin,
        ),
      );
      return result.status == ShareResultStatus.dismissed
          ? ShareOutcome.dismissed
          : ShareOutcome.shared;
    } on MissingPluginException {
      return _copy(text);
    } on PlatformException {
      return _copy(text);
    }
  }

  Future<ShareOutcome> _copy(String text) async {
    if (text.isEmpty) return ShareOutcome.failed;
    try {
      await Clipboard.setData(ClipboardData(text: text));
      return ShareOutcome.copied;
    } catch (_) {
      return ShareOutcome.failed;
    }
  }
}
