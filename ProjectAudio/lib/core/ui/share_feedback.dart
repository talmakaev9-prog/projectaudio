/// Shares from a widget and tells the user what happened when it isn't
/// obvious (clipboard fallback, missing file).
library;

import 'package:flutter/widgets.dart';

import '../share/share_content.dart';
import '../share/share_service.dart';
import 'common.dart';

Future<void> shareWithFeedback(
  BuildContext context,
  ShareContent content, {
  ShareService service = const ShareService(),
}) async {
  Rect? origin;
  final box = context.findRenderObject();
  if (box is RenderBox && box.hasSize) {
    origin = box.localToGlobal(Offset.zero) & box.size;
  }
  final outcome = await service.share(content, origin: origin);
  if (!context.mounted) return;
  switch (outcome) {
    case ShareOutcome.shared:
    case ShareOutcome.dismissed:
      break;
    case ShareOutcome.copied:
      showSnack(context, 'Copied to the clipboard');
    case ShareOutcome.missingFiles:
      showSnack(
        context,
        content.files.length == 1
            ? 'This file is no longer on the device'
            : 'These files are no longer on the device',
      );
    case ShareOutcome.failed:
      showSnack(context, 'Couldn\'t share this');
  }
}
