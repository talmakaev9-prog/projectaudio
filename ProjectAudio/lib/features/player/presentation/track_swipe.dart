/// Swipe left for the next track, right for the previous one.
///
/// Used on the mini player and on the Now Playing artwork. Only those
/// surfaces get the gesture, so the seek bar and the lists around them are
/// never in its way. Flutter's gesture arena settles the rest: this widget
/// only claims a drag once it has moved further sideways than up or down
/// (the platform touch slop), so vertical scrolling and the Now Playing
/// drag-to-close keep working.
library;

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/ui/motion.dart';

class TrackSwipe extends StatefulWidget {
  const TrackSwipe({
    super.key,
    required this.child,
    required this.onNext,
    required this.onPrevious,
    this.canNext = true,
    this.canPrevious = true,
  });

  final Widget child;
  final Future<void> Function() onNext;
  final Future<void> Function() onPrevious;
  final bool canNext;
  final bool canPrevious;

  /// A swipe counts once it passes this share of the width…
  static const commitFraction = 0.28;

  /// …but never less than this many pixels (small mini player).
  static const minCommitDistance = 64.0;

  /// A quick flick counts from here, if it travelled at least
  /// [minFlingDistance] in the same direction.
  static const flingVelocity = 650.0;
  static const minFlingDistance = 24.0;

  /// Pull past the end of the queue moves at this fraction of the finger.
  static const edgeResistance = 0.3;

  @override
  State<TrackSwipe> createState() => _TrackSwipeState();
}

class _TrackSwipeState extends State<TrackSwipe>
    with SingleTickerProviderStateMixin {
  /// Horizontal offset in logical pixels (unbounded controller).
  late final AnimationController _dx = AnimationController.unbounded(
    vsync: this,
  );
  double _width = 1;
  bool _pastThreshold = false;
  bool _busy = false;

  double get _threshold => math.max(
    TrackSwipe.minCommitDistance,
    _width * TrackSwipe.commitFraction,
  );

  @override
  void dispose() {
    _dx.dispose();
    super.dispose();
  }

  bool _allowed(double dx) => dx < 0 ? widget.canNext : widget.canPrevious;

  void _onUpdate(DragUpdateDetails d) {
    if (_busy) return;
    _dx.stop();
    var delta = d.primaryDelta ?? d.delta.dx;
    final next = _dx.value + delta;
    // Rubber band where there is nothing to go to.
    if (!_allowed(next)) delta *= TrackSwipe.edgeResistance;
    _dx.value += delta;
    final past = _allowed(_dx.value) && _dx.value.abs() >= _threshold;
    if (past != _pastThreshold) {
      _pastThreshold = past;
      // A tick when the swipe would now change track, and when it wouldn't.
      HapticFeedback.selectionClick();
    }
  }

  Future<void> _onEnd(DragEndDetails d) async {
    if (_busy) return;
    final v = d.primaryVelocity ?? 0;
    final x = _dx.value;
    final flung =
        v.abs() >= TrackSwipe.flingVelocity &&
        x.abs() >= TrackSwipe.minFlingDistance &&
        v.sign == x.sign;
    final commit = _allowed(x) && (x.abs() >= _threshold || flung);
    _pastThreshold = false;
    if (!commit) {
      await _settleBack();
      return;
    }
    _busy = true;
    HapticFeedback.lightImpact();
    final motion = MotionScope.read(context);
    final forward = x < 0;
    // Out the side it was swiped to…
    await _animate(forward ? -_width : _width, motion.fast, motion.exit);
    // Don't wait for a slow stream to load: the handler publishes the new
    // title and artwork at once and reports load errors itself.
    unawaited(
      (forward ? widget.onNext() : widget.onPrevious()).catchError((_) {}),
    );
    if (!mounted) return;
    // …and the new track comes in from the other side.
    _dx.value = (forward ? 1 : -1) * _width * 0.35;
    await _animate(0, motion.medium, motion.enter);
    _busy = false;
  }

  Future<void> _settleBack() {
    final motion = MotionScope.read(context);
    return _animate(0, motion.medium, motion.settle);
  }

  Future<void> _animate(double to, Duration duration, Curve curve) {
    if (!mounted) return Future.value();
    if (duration == Duration.zero) {
      _dx.value = to;
      return Future.value();
    }
    return _dx.animateTo(to, duration: duration, curve: curve).orCancel.catchError(
      (Object _) {}, // interrupted by a new drag
    );
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, box) {
        _width = box.maxWidth.isFinite ? box.maxWidth : 320;
        return GestureDetector(
          behavior: HitTestBehavior.translucent,
          onHorizontalDragUpdate: _onUpdate,
          onHorizontalDragEnd: _onEnd,
          onHorizontalDragCancel: _settleBack,
          child: AnimatedBuilder(
            animation: _dx,
            builder: (context, child) {
              final x = _dx.value;
              final t = (x.abs() / _threshold).clamp(0.0, 1.0);
              return Stack(
                alignment: Alignment.center,
                children: [
                  // Hint revealed behind the content: which way it goes.
                  if (x != 0)
                    Positioned.fill(
                      child: Align(
                        alignment: x < 0
                            ? Alignment.centerRight
                            : Alignment.centerLeft,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 16),
                          child: Opacity(
                            opacity: _allowed(x) ? t : t * 0.3,
                            child: Icon(
                              x < 0 ? Icons.skip_next : Icons.skip_previous,
                              size: 28,
                              color: scheme.primary,
                            ),
                          ),
                        ),
                      ),
                    ),
                  // Transforms only: no relayout and no offscreen opacity
                  // pass while dragging; the content keeps its own layer.
                  Transform.translate(
                    offset: Offset(x, 0),
                    child: Transform.scale(scale: 1 - 0.04 * t, child: child),
                  ),
                ],
              );
            },
            child: RepaintBoundary(child: widget.child),
          ),
        );
      },
    );
  }
}
