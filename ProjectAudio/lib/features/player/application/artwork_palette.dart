/// The main colour of the current artwork, for the soft glow behind the
/// Now Playing cover (amber when there is none). Uses Flutter's own
/// [ColorScheme.fromImageProvider] on a 48 px copy of the image: no extra
/// package, and cheap enough to run on every track change.
library;

import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/ui/app_theme.dart';

/// (artwork URI, brightness) → scheme. Kept while used; results for recent
/// covers stay cached by Riverpod until nothing listens to them.
final artworkSchemeProvider = FutureProvider.autoDispose
    .family<ColorScheme, (String?, Brightness)>((ref, key) async {
      final (uri, brightness) = key;
      final fallback = AppTheme.scheme(brightness);
      final provider = _imageFor(uri);
      if (provider == null) return fallback;
      // Colour extraction runs on the UI thread. Wait out the track-change
      // slide first, and sample a 48 px copy (a quarter of the pixels of
      // 96 px), so it never lands in the middle of an animation.
      await Future<void>.delayed(const Duration(milliseconds: 400));
      try {
        return await ColorScheme.fromImageProvider(
          provider: ResizeImage(provider, width: 48, height: 48),
          brightness: brightness,
          // Fidelity keeps the colour close to the cover itself; vibrant
          // pushed dull covers into neon.
          dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
        ).timeout(const Duration(seconds: 3));
      } catch (_) {
        return fallback; // broken image, slow network: keep the app colours
      }
    });

ImageProvider? _imageFor(String? src) {
  if (src == null || src.isEmpty) return null;
  if (src.startsWith('http://') || src.startsWith('https://')) {
    return NetworkImage(src);
  }
  final path = src.startsWith('file://') ? Uri.parse(src).toFilePath() : src;
  if (src.startsWith('content://')) return null;
  return FileImage(File(path));
}
