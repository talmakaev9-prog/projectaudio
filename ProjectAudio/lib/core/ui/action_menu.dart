/// One action list per item, shown the same way from a ⋮ button, a
/// right-click (at the pointer) or a keyboard context-menu key.
library;

import 'package:flutter/material.dart';

class ItemAction {
  const ItemAction(
    this.icon,
    this.label,
    this.onSelected, {
    this.destructive = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback onSelected;

  /// Shown in the error colour (delete).
  final bool destructive;
}

/// Shows [actions] as a popup menu anchored at [at] (a pointer position)
/// or, without it, on the widget that owns [context].
Future<void> showActionMenu(
  BuildContext context,
  List<ItemAction> actions, {
  Offset? at,
}) async {
  if (actions.isEmpty) return;
  final overlay = Overlay.of(context).context.findRenderObject()! as RenderBox;
  final Rect anchor;
  if (at != null) {
    final local = overlay.globalToLocal(at);
    anchor = local & const Size(1, 1);
  } else {
    final box = context.findRenderObject()! as RenderBox;
    anchor = box.localToGlobal(Offset.zero, ancestor: overlay) & box.size;
  }
  final error = Theme.of(context).colorScheme.error;
  final picked = await showMenu<int>(
    context: context,
    position: RelativeRect.fromRect(anchor, Offset.zero & overlay.size),
    items: [
      for (var i = 0; i < actions.length; i++)
        PopupMenuItem<int>(
          value: i,
          child: Row(
            children: [
              Icon(
                actions[i].icon,
                size: 20,
                color: actions[i].destructive ? error : null,
              ),
              const SizedBox(width: 12),
              Text(
                actions[i].label,
                style: actions[i].destructive ? TextStyle(color: error) : null,
              ),
            ],
          ),
        ),
    ],
  );
  if (picked != null) actions[picked].onSelected();
}

/// Adds right-click (secondary tap) to a list row. Long-press stays with
/// the row itself (it starts multi-select).
class ContextMenuRegion extends StatelessWidget {
  const ContextMenuRegion({
    super.key,
    required this.onContextMenu,
    required this.child,
  });

  final void Function(Offset globalPosition) onContextMenu;
  final Widget child;

  @override
  Widget build(BuildContext context) => GestureDetector(
    behavior: HitTestBehavior.opaque,
    onSecondaryTapUp: (d) => onContextMenu(d.globalPosition),
    child: child,
  );
}
