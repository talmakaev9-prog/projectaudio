/// Multi-select for lists (Songs, Files): long-press or Ctrl/⌘-click starts
/// it, tap toggles while it is on, Escape clears it, Ctrl/⌘+A selects all.
library;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class SelectionController<K> extends ChangeNotifier {
  final Set<K> _selected = {};

  Set<K> get selected => Set.unmodifiable(_selected);
  bool get active => _selected.isNotEmpty;
  int get count => _selected.length;
  bool contains(K key) => _selected.contains(key);

  void toggle(K key) {
    if (!_selected.remove(key)) _selected.add(key);
    notifyListeners();
  }

  void selectAll(Iterable<K> keys) {
    final before = _selected.length;
    _selected.addAll(keys);
    if (_selected.length != before) notifyListeners();
  }

  /// True when every key in [keys] is selected (and there is at least one).
  bool containsAll(Iterable<K> keys) {
    var any = false;
    for (final k in keys) {
      if (!_selected.contains(k)) return false;
      any = true;
    }
    return any;
  }

  void clear() {
    if (_selected.isEmpty) return;
    _selected.clear();
    notifyListeners();
  }

  /// Drops selected keys that are no longer listed (after a reload, a
  /// delete or a new search).
  void retain(Iterable<K> visible) {
    final keep = visible.toSet();
    final before = _selected.length;
    _selected.removeWhere((k) => !keep.contains(k));
    if (_selected.length != before) notifyListeners();
  }
}

/// Ctrl (or ⌘ on macOS) held: a click adds to the selection instead of
/// opening / playing.
bool get selectModifierPressed =>
    HardwareKeyboard.instance.isControlPressed ||
    HardwareKeyboard.instance.isMetaPressed;

class _SelectAllIntent extends Intent {
  const _SelectAllIntent();
}

class _ClearSelectionIntent extends Intent {
  const _ClearSelectionIntent();
}

/// A shortcut that steps aside while the user types in a text field (so
/// Ctrl+A still selects the text there).
class _ListAction<T extends Intent> extends CallbackAction<T> {
  _ListAction({required super.onInvoke, this.enabled});
  final bool Function()? enabled;

  @override
  bool isEnabled(T intent) {
    final focused = FocusManager.instance.primaryFocus?.context;
    final typing =
        focused != null &&
        focused.findAncestorWidgetOfExactType<EditableText>() != null;
    return !typing && (enabled?.call() ?? true);
  }
}

/// Keyboard handling for a selectable list. Takes focus when selection
/// starts so Escape / Ctrl+A work right after a long-press or click.
class SelectionShortcuts<K> extends StatefulWidget {
  const SelectionShortcuts({
    super.key,
    required this.controller,
    required this.allKeys,
    required this.child,
  });

  final SelectionController<K> controller;

  /// Everything currently listed (what Ctrl+A selects).
  final Iterable<K> Function() allKeys;
  final Widget child;

  @override
  State<SelectionShortcuts<K>> createState() => _SelectionShortcutsState<K>();
}

class _SelectionShortcutsState<K> extends State<SelectionShortcuts<K>> {
  final _focus = FocusNode(debugLabel: 'selectable list');
  bool _wasActive = false;

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onSelection);
  }

  @override
  void didUpdateWidget(covariant SelectionShortcuts<K> old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onSelection);
      widget.controller.addListener(_onSelection);
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onSelection);
    _focus.dispose();
    super.dispose();
  }

  void _onSelection() {
    final active = widget.controller.active;
    if (active && !_wasActive && !_focus.hasFocus) _focus.requestFocus();
    _wasActive = active;
  }

  @override
  Widget build(BuildContext context) {
    return Shortcuts(
      shortcuts: const {
        SingleActivator(LogicalKeyboardKey.escape): _ClearSelectionIntent(),
        SingleActivator(LogicalKeyboardKey.keyA, control: true):
            _SelectAllIntent(),
        SingleActivator(LogicalKeyboardKey.keyA, meta: true):
            _SelectAllIntent(),
      },
      child: Actions(
        actions: {
          _SelectAllIntent: _ListAction<_SelectAllIntent>(
            onInvoke: (_) {
              widget.controller.selectAll(widget.allKeys());
              return null;
            },
          ),
          _ClearSelectionIntent: _ListAction<_ClearSelectionIntent>(
            enabled: () => widget.controller.active,
            onInvoke: (_) {
              widget.controller.clear();
              return null;
            },
          ),
        },
        child: Focus(focusNode: _focus, child: widget.child),
      ),
    );
  }
}

/// AppBar shown while items are selected: count, select-all toggle and the
/// actions for the selection.
AppBar selectionAppBar({
  required BuildContext context,
  required int count,
  required bool allSelected,
  required VoidCallback onClear,
  required VoidCallback onToggleAll,
  List<Widget> actions = const [],
  PreferredSizeWidget? bottom,
}) {
  final scheme = Theme.of(context).colorScheme;
  return AppBar(
    backgroundColor: scheme.secondaryContainer,
    foregroundColor: scheme.onSecondaryContainer,
    leading: IconButton(
      tooltip: 'Clear selection (Esc)',
      icon: const Icon(Icons.close),
      onPressed: onClear,
    ),
    title: Semantics(liveRegion: true, child: Text('$count selected')),
    actions: [
      IconButton(
        tooltip: allSelected ? 'Deselect all' : 'Select all (Ctrl+A)',
        icon: Icon(allSelected ? Icons.deselect : Icons.select_all),
        onPressed: onToggleAll,
      ),
      ...actions,
    ],
    bottom: bottom,
  );
}
