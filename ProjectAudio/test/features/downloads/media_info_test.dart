import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/features/downloads/domain/media_downloader.dart';

void main() {
  test('single video: audio-only formats, sorted by bitrate', () {
    final info = MediaInfo.fromYtDlpJson({
      'id': 'abc',
      'title': 'Song',
      'uploader': 'Artist',
      'duration': 215.5,
      'webpage_url': 'https://www.youtube.com/watch?v=abc',
      'thumbnail': 'https://i.ytimg.com/vi/abc/hq.jpg',
      'extractor_key': 'Youtube',
      'formats': [
        {
          'format_id': '140',
          'ext': 'm4a',
          'acodec': 'mp4a.40.2',
          'vcodec': 'none',
          'abr': 129.5,
          'filesize': 3500000,
        },
        {
          'format_id': '251',
          'ext': 'webm',
          'acodec': 'opus',
          'vcodec': 'none',
          'abr': 160.1,
        },
        {
          'format_id': '18',
          'ext': 'mp4',
          'acodec': 'mp4a.40.2',
          'vcodec': 'avc1',
        },
        {
          'format_id': 'sb0',
          'ext': 'mhtml',
          'acodec': 'none',
          'vcodec': 'none',
        },
      ],
    });
    expect(info.title, 'Song');
    expect(info.uploader, 'Artist');
    expect(info.duration, const Duration(milliseconds: 215500));
    expect(info.isPlaylist, isFalse);
    expect(info.audioFormats.map((f) => f.formatId), ['251', '140']);
    expect(info.audioFormats.last.sizeBytes, 3500000);
    expect(info.audioFormats.first.label, contains('opus'));
  });

  test('flat playlist: entry count, thumbnail fallback', () {
    final info = MediaInfo.fromYtDlpJson({
      '_type': 'playlist',
      'id': 'PL1',
      'title': 'Mix',
      'channel': 'Someone',
      'thumbnails': [
        {'url': 'https://a/small.jpg'},
        {'url': 'https://a/big.jpg'},
      ],
      'entries': [
        {'id': '1'},
        {'id': '2'},
        {'id': '3'},
      ],
    });
    expect(info.isPlaylist, isTrue);
    expect(info.entryCount, 3);
    expect(info.uploader, 'Someone');
    expect(info.thumbnailUrl, 'https://a/big.jpg');
    expect(info.audioFormats, isEmpty);
  });

  test('SoundCloud Go+ track without subscription is preview-only', () {
    final goPlus = MediaInfo.fromYtDlpJson({
      'id': '1',
      'title': 'Go+ song',
      'formats': [
        {
          'format_id': 'hls_aac_160k_preview',
          'ext': 'm4a',
          'acodec': 'mp4a.40.2',
          'vcodec': 'none',
        },
        {
          'format_id': 'http_mp3_128k_preview',
          'ext': 'mp3',
          'acodec': 'mp3',
          'vcodec': 'none',
        },
      ],
    });
    expect(goPlus.previewOnly, isTrue);

    final free = MediaInfo.fromYtDlpJson({
      'id': '2',
      'title': 'Free song',
      'formats': [
        {
          'format_id': 'hls_aac_160k',
          'ext': 'm4a',
          'acodec': 'mp4a.40.2',
          'vcodec': 'none',
        },
        {
          'format_id': 'http_mp3_128k_preview',
          'ext': 'mp3',
          'acodec': 'mp3',
          'vcodec': 'none',
        },
      ],
    });
    expect(free.previewOnly, isFalse);
    expect(MediaInfo.fromYtDlpJson({'id': '3'}).previewOnly, isFalse);
  });

  test('tolerates missing / odd fields', () {
    final info = MediaInfo.fromYtDlpJson({'id': 42, 'duration': 'x'});
    expect(info.id, '42');
    expect(info.title, '42');
    expect(info.duration, isNull);
  });
}
