/// Filename sanitizing / collision-safe path helpers used by the file
/// manager, recorder and downloader.
library;

import 'dart:io';

/// Characters illegal on Android/iOS (and reserved on Windows for SAF trees).
final _illegalChars = RegExp(r'[\\/:*?"<>|\x00-\x1f]');

/// Sanitize a name: trim, replace illegal chars with `_`, collapse spaces.
String sanitizeFileName(String name) {
  var out = name.replaceAll(_illegalChars, '_').trim();
  out = out.replaceAll(RegExp(r'\s+'), ' ');
  if (out.isEmpty || out == '.' || out == '..') out = 'untitled';
  // Avoid leading dots (hidden files) and trailing dots/spaces.
  while (out.startsWith('.')) {
    out = out.substring(1);
  }
  while (out.endsWith('.') || out.endsWith(' ')) {
    out = out.substring(0, out.length - 1);
  }
  return out.isEmpty ? 'untitled' : out;
}

/// Split `name.ext` into (base, ext) with ext including the dot.
(String, String) splitNameExt(String name) {
  final dot = name.lastIndexOf('.');
  if (dot <= 0) return (name, '');
  return (name.substring(0, dot), name.substring(dot));
}

/// Return a path that does not collide: `file.mp3` -> `file (1).mp3`, ...
String collisionFreePath(String dirPath, String fileName) {
  final (base, ext) = splitNameExt(fileName);
  var candidate = '$dirPath/$fileName';
  var i = 1;
  while (File(candidate).existsSync()) {
    candidate = '$dirPath/$base ($i)$ext';
    i++;
  }
  return candidate;
}

/// Timestamp used for recording names: `2026-11-19_14-03-22`.
String recordingTimestamp(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.year}-${two(t.month)}-${two(t.day)}'
      '_${two(t.hour)}-${two(t.minute)}-${two(t.second)}';
}
