/// Keeps the yt-dlp engine fresh: a daily background update, and a weekly
/// check that yt-dlp and youtubedl-android are still being released (if
/// not, the app needs new downloader code, so the user is told).
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../../../core/constants.dart';
import '../../../core/services/prefs_service.dart';
import '../domain/media_downloader.dart';

const _updateEvery = Duration(hours: 24);
const _staleCheckEvery = Duration(days: 7);
const ytDlpStaleAfter = Duration(days: 120);
const wrapperStaleAfter = Duration(days: 365);

/// Updates yt-dlp at most once a day. Errors are ignored (offline, etc.).
Future<void> autoUpdateEngine(MediaDownloader dl, PrefsService prefs) async {
  if (!dl.isSupported) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  if (now - prefs.getInt(PrefsService.kYtLastAutoUpdate) <
      _updateEvery.inMilliseconds) {
    return;
  }
  try {
    await dl.updateEngine();
    await prefs.setInt(PrefsService.kYtLastAutoUpdate, now);
  } catch (_) {}
}

/// At most once a week: a warning when either downloader project looks
/// abandoned, else null. Network errors give null (and retry next start).
Future<String?> checkEngineMaintained(
  PrefsService prefs, {
  http.Client? client,
}) async {
  final now = DateTime.now();
  if (now.millisecondsSinceEpoch -
          prefs.getInt(PrefsService.kYtLastStaleCheck) <
      _staleCheckEvery.inMilliseconds) {
    return null;
  }
  final c = client ?? http.Client();
  try {
    final yt = await c
        .get(
          Uri.parse(
            'https://api.github.com/repos/yt-dlp/yt-dlp/releases/latest',
          ),
        )
        .timeout(AppConstants.requestTimeout);
    // youtubedl-android publishes no GitHub releases; Maven Central (where
    // build.gradle.kts gets it from) has the real last-release time.
    final mvn = await c
        .get(
          Uri.parse(
            'https://repo1.maven.org/maven2/io/github/junkfood02/'
            'youtubedl-android/library/maven-metadata.xml',
          ),
        )
        .timeout(AppConstants.requestTimeout);
    if (yt.statusCode != 200 || mvn.statusCode != 200) return null;
    final ytDate = DateTime.tryParse(
      '${(jsonDecode(yt.body) as Map)['published_at']}',
    );
    final wrapperDate = parseMavenLastUpdated(mvn.body);
    await prefs.setInt(
      PrefsService.kYtLastStaleCheck,
      now.millisecondsSinceEpoch,
    );
    return staleWarning(now, ytDate, wrapperDate);
  } catch (_) {
    return null;
  } finally {
    if (client == null) c.close();
  }
}

/// `<lastUpdated>20251116193837</lastUpdated>` → that day (UTC).
DateTime? parseMavenLastUpdated(String xml) {
  final m = RegExp(r'<lastUpdated>(\d{4})(\d{2})(\d{2})').firstMatch(xml);
  if (m == null) return null;
  return DateTime.utc(
    int.parse(m.group(1)!),
    int.parse(m.group(2)!),
    int.parse(m.group(3)!),
  );
}

/// The dialog text when a project is past its staleness limit, else null.
String? staleWarning(DateTime now, DateTime? ytDlp, DateTime? wrapper) {
  String day(DateTime d) => d.toIso8601String().substring(0, 10);
  final lines = [
    if (ytDlp != null && now.difference(ytDlp) > ytDlpStaleAfter)
      'yt-dlp: last release ${day(ytDlp)}',
    if (wrapper != null && now.difference(wrapper) > wrapperStaleAfter)
      'youtubedl-android: last release ${day(wrapper)}',
  ];
  if (lines.isEmpty) return null;
  return 'The downloader may no longer be maintained:\n\n'
      '${lines.join('\n')}\n\n'
      'Downloads may start failing; new downloader code may be needed.';
}
