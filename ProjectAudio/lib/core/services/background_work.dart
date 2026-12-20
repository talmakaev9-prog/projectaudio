/// Keeps the app alive in the background while long work runs (YouTube /
/// SoundCloud downloads, radio recordings): drives the Android foreground
/// service in `BackgroundWork.kt` and exposes the battery-optimization
/// whitelist. Several tasks can run at once; the notification shows the
/// most recent one and the service stops when the last task ends.
library;

import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

class _Task {
  _Task(this.title, this.text, this.progress);
  final String title;
  final String text;
  final int progress;
}

class BackgroundWork {
  BackgroundWork({MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('projectaudio/background');

  final MethodChannel _channel;
  final Map<String, _Task> _tasks = {};
  String? _lastSent;
  DateTime _lastSentAt = DateTime.fromMillisecondsSinceEpoch(0);

  bool get _supported => Platform.isAndroid;

  /// Starts / updates task [key]. [progress] 0..100, null = indeterminate.
  /// Updates are throttled to about one per second.
  Future<void> set(
    String key, {
    required String title,
    String text = '',
    double? progress,
  }) async {
    final pct = progress == null ? -1 : progress.clamp(0, 100).round();
    final isNew = !_tasks.containsKey(key);
    _tasks.remove(key);
    _tasks[key] = _Task(title, text, pct); // most recent last
    final now = DateTime.now();
    if (!isNew && now.difference(_lastSentAt).inMilliseconds < 1000) return;
    await _sync();
  }

  Future<void> clear(String key) async {
    if (_tasks.remove(key) == null) return;
    await _sync(force: true);
  }

  Future<void> _sync({bool force = false}) async {
    if (!_supported) return;
    try {
      if (_tasks.isEmpty) {
        _lastSent = null;
        await _channel.invokeMethod<void>('stop');
        return;
      }
      final t = _tasks.values.last;
      final others = _tasks.length - 1;
      final text = others > 0
          ? '${t.text}${t.text.isEmpty ? '' : '\n'}+$others more running'
          : t.text;
      final signature = '${t.title}|$text|${t.progress}';
      if (!force && signature == _lastSent) return;
      _lastSent = signature;
      _lastSentAt = DateTime.now();
      await _channel.invokeMethod<void>('update', {
        'title': t.title,
        'text': text,
        'progress': t.progress,
      });
    } catch (_) {
      // Background keep-alive is best-effort; the work itself continues.
    }
  }

  /// True when Android won't put the app to sleep ("Unrestricted" battery).
  Future<bool> isIgnoringBatteryOptimizations() async {
    if (!_supported) return true;
    try {
      return await _channel.invokeMethod<bool>(
            'isIgnoringBatteryOptimizations',
          ) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Shows Android's "Let app always run in background?" dialog.
  Future<void> requestIgnoreBatteryOptimizations() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>('requestIgnoreBatteryOptimizations');
    } catch (_) {}
  }

  /// The system battery-optimization list (for phones whose dialog is
  /// missing or that need extra steps).
  Future<void> openBatterySettings() async {
    if (!_supported) return;
    try {
      await _channel.invokeMethod<void>('openBatterySettings');
    } catch (_) {}
  }
}

final backgroundWorkProvider = Provider<BackgroundWork>(
  (ref) => BackgroundWork(),
);
