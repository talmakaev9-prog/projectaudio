import 'package:flutter_test/flutter_test.dart';
import 'package:projectaudio/data/db/app_database.dart';
import 'package:projectaudio/features/music/application/duplicates.dart';

Track t(
  int id,
  String path, {
  String? title,
  String? artist,
  int? ms,
  int? size,
  int plays = 0,
}) => Track(
  id: id,
  path: path,
  title: title,
  artist: artist,
  durationMs: ms,
  sizeBytes: size,
  playCount: plays,
  addedMs: id,
);

void main() {
  test('title cleaning', () {
    expect(
      normalizeTitle('004 - Song Name (Official Video) [dQw4w9WgXcQ]'),
      'song name',
    );
    expect(normalizeTitle('Song   Name (Lyrics)'), 'song name');
    expect(normalizeTitle('Song (Live at X)'), 'song live at x');
  });

  test('same YouTube video downloaded twice', () async {
    final groups = await findDuplicates(
      [
        t(1, '/YT/List/001 - A [dQw4w9WgXcQ].m4a', size: 10),
        t(2, '/YT/A [dQw4w9WgXcQ] (1).m4a', size: 10),
        t(3, '/YT/B [aaaaaaaaaaa].m4a', size: 10),
      ],
      {DuplicateMode.youtubeId},
    );
    expect(groups, hasLength(1));
    expect(groups.single.tracks.map((x) => x.id), containsAll([1, 2]));
    expect(groups.single.keep.id, 1, reason: '" (1)" copies are not kept');
  });

  test('metadata: same song within 3 s, different version apart', () async {
    final groups = await findDuplicates(
      [
        t(1, '/m/a.mp3', title: 'Song', artist: 'X', ms: 200000, size: 5),
        t(
          2,
          '/m/b.flac',
          title: 'Song (Official Audio)',
          artist: 'x',
          ms: 201500,
          size: 30,
        ),
        t(
          3,
          '/m/c.mp3',
          title: 'Song',
          artist: 'X',
          ms: 320000,
          size: 8,
        ), // live
        t(4, '/m/d.mp3', title: 'Other', artist: 'X', ms: 200000, size: 5),
      ],
      {DuplicateMode.metadata},
    );
    expect(groups, hasLength(1));
    expect(groups.single.tracks.map((x) => x.id).toSet(), {1, 2});
    expect(groups.single.keep.id, 2, reason: 'larger file kept');
  });

  test(
    'exact files: only same size is hashed; groups merge across modes',
    () async {
      final hashed = <String>[];
      final groups = await findDuplicates(
        [
          t(1, '/a.mp3', size: 100),
          t(2, '/b.mp3', size: 100),
          t(3, '/c.mp3', size: 100),
          t(4, '/d.mp3', size: 7),
        ],
        {DuplicateMode.exactFile},
        hash: (path) async {
          hashed.add(path);
          return path == '/c.mp3' ? 'other' : 'same';
        },
      );
      expect(hashed, isNot(contains('/d.mp3')));
      expect(groups.single.tracks.map((x) => x.id).toSet(), {1, 2});
      expect(groups.single.reasons, {DuplicateMode.exactFile});
    },
  );
}
