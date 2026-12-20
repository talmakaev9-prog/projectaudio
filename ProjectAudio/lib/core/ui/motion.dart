/// One switch for every animation in the app.
///
/// The app root puts a [MotionScope] above the navigator with the effective
/// setting: the user's "Animations" toggle (Settings → Appearance) and the
/// phone's own "remove animations" accessibility setting. Code that animates
/// asks `context.motion` for durations and curves instead of hard-coding
/// them, so turning animations off makes every one of them zero:
///
/// ```dart
/// AnimatedSwitcher(duration: context.motion.medium, child: …)
/// showModalBottomSheet(context: context,
///     sheetAnimationStyle: context.motion.sheet, …)
/// ```
///
/// The root also swaps in instant page transitions, turns off ink ripples
/// and theme cross-fades, and sets [MediaQueryData.disableAnimations], so
/// Flutter's own widgets that honour that flag stop animating too.
library;

import 'package:flutter/material.dart';

/// Durations and curves for the app, or zeros when motion is off.
@immutable
class Motion {
  const Motion({required this.enabled});

  static const on = Motion(enabled: true);
  static const off = Motion(enabled: false);

  final bool enabled;

  /// Small state changes: icons, colours, chips (150 ms).
  Duration get fast => _d(150);

  /// Most transitions: content swaps, sheets settling (250 ms).
  Duration get medium => _d(250);

  /// Large movements: the player sliding up, page-sized slides (350 ms).
  Duration get slow => _d(350);

  /// Any custom duration, zeroed when motion is off.
  Duration of(Duration d) => enabled ? d : Duration.zero;

  Duration _d(int ms) =>
      enabled ? Duration(milliseconds: ms) : Duration.zero;

  /// Things entering or settling: fast start, gentle stop.
  Curve get enter => Curves.easeOutCubic;

  /// Things leaving.
  Curve get exit => Curves.easeInCubic;

  /// Spring-like settle for released drags (slight overshoot).
  Curve get settle => Curves.easeOutBack;

  /// For `showModalBottomSheet(sheetAnimationStyle:)`: null keeps
  /// Flutter's default slide.
  AnimationStyle? get sheet => enabled ? null : AnimationStyle.noAnimation;

  /// For `showDialog(animationStyle:)`.
  AnimationStyle? get dialog => enabled ? null : AnimationStyle.noAnimation;

  @override
  bool operator ==(Object other) => other is Motion && other.enabled == enabled;

  @override
  int get hashCode => enabled.hashCode;
}

class MotionScope extends InheritedWidget {
  const MotionScope({super.key, required this.motion, required super.child});

  final Motion motion;

  /// Without registering a dependency: usable in `initState` (e.g. for a
  /// controller's duration). Widgets that build with motion should use
  /// [of] / `context.motion` so they rebuild when the setting changes.
  static Motion read(BuildContext context) =>
      context.getInheritedWidgetOfExactType<MotionScope>()?.motion ??
      Motion.on;

  static Motion of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<MotionScope>()?.motion ??
      // Outside the app root (tests, previews): follow the OS setting.
      (MediaQuery.maybeDisableAnimationsOf(context) ?? false
          ? Motion.off
          : Motion.on);

  @override
  bool updateShouldNotify(MotionScope old) => old.motion != motion;
}

extension MotionContext on BuildContext {
  Motion get motion => MotionScope.of(this);
}

/// Page transitions with no animation, used for every platform while
/// motion is off. A zero [transitionDuration] also makes the route itself
/// complete instantly.
class InstantPageTransitionsBuilder extends PageTransitionsBuilder {
  const InstantPageTransitionsBuilder();

  @override
  Duration get transitionDuration => Duration.zero;

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) => child;
}

const instantPageTransitions = PageTransitionsTheme(
  builders: {
    TargetPlatform.android: InstantPageTransitionsBuilder(),
    TargetPlatform.iOS: InstantPageTransitionsBuilder(),
    TargetPlatform.macOS: InstantPageTransitionsBuilder(),
    TargetPlatform.windows: InstantPageTransitionsBuilder(),
    TargetPlatform.linux: InstantPageTransitionsBuilder(),
    TargetPlatform.fuchsia: InstantPageTransitionsBuilder(),
  },
);
