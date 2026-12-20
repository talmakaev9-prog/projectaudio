/// Receives links shared to the app ("Share → ProjectAudio") on Android.
library;

import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../domain/media_downloader.dart';

/// Latest URL shared into the app; the shell switches to Downloads and the
/// Downloads tab consumes it (then resets it to null).
final sharedUrlProvider = StateProvider<String?>((ref) => null);

class ShareIntentBridge {
  ShareIntentBridge(this._onUrl, {MethodChannel? channel})
    : _channel = channel ?? const MethodChannel('projectaudio/share');

  final void Function(String url) _onUrl;
  final MethodChannel _channel;

  /// Pulls a cold-start share and listens for later ones. Android only.
  Future<void> start() async {
    if (!Platform.isAndroid) return;
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'sharedText') _deliver('${call.arguments}');
      return null;
    });
    try {
      final text = await _channel.invokeMethod<String>('takeSharedText');
      if (text != null) _deliver(text);
    } on MissingPluginException {
      // Engine started without MainActivity (e.g. background isolate).
    } on PlatformException {
      // Ignore: sharing is a convenience.
    }
  }

  void _deliver(String text) {
    final url = extractFirstUrl(text);
    if (url != null) _onUrl(url);
  }
}
