import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:projectaudio/data/scanner/music_scanner.dart';
import 'package:projectaudio/features/files/application/file_deletion.dart';

void main() {
  late Directory tmp;
  const trash = Trash();

  setUp(() async => tmp = await Directory.systemTemp.createTemp('pa_trash'));
  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<String> write(String name) async {
    final f = File(p.join(tmp.path, name));
    await f.create(recursive: true);
    await f.writeAsString('audio');
    return f.path;
  }

  test('stash hides files; restore puts them back and cleans up', () async {
    final a = await write('a.mp3');
    final b = await write('sub/b.mp3');
    final batch = await trash.stash([a, b]);
    expect(File(a).existsSync(), isFalse);
    expect(File(b).existsSync(), isFalse);
    expect(batch.items, hasLength(2));

    await trash.restore(batch);
    expect(File(a).existsSync(), isTrue);
    expect(File(b).existsSync(), isTrue);
    expect(Directory(p.join(tmp.path, Trash.dirName)).existsSync(), isFalse);
  });

  test('purge deletes for good', () async {
    final a = await write('a.mp3');
    final batch = await trash.stash([a]);
    await trash.purge(batch);
    expect(File(a).existsSync(), isFalse);
    expect(Directory(p.join(tmp.path, Trash.dirName)).existsSync(), isFalse);
  });

  test('restore never overwrites a file that took the name', () async {
    final a = await write('a.mp3');
    final batch = await trash.stash([a]);
    await File(a).writeAsString('new');
    await trash.restore(batch);
    expect(await File(a).readAsString(), 'new');
  });

  test('purgeStale removes only old leftovers', () async {
    final oldBin = Directory(p.join(tmp.path, Trash.dirName, '1000'));
    await oldBin.create(recursive: true);
    final fresh = Directory(
      p.join(
        tmp.path,
        Trash.dirName,
        '${DateTime.now().millisecondsSinceEpoch}',
      ),
    );
    await fresh.create(recursive: true);
    await trash.purgeStale(tmp.path);
    expect(oldBin.existsSync(), isFalse);
    expect(fresh.existsSync(), isTrue);
  });

  test('the scanner skips hidden folders such as the trash', () {
    expect(isHiddenUnder('/m/.pa-trash/1/a.mp3', '/m'), isTrue);
    expect(isHiddenUnder('/m/.trashed-123-a.mp3', '/m'), isTrue);
    expect(isHiddenUnder('/m/Album/a.mp3', '/m'), isFalse);
  });
}
