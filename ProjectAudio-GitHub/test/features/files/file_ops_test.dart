import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:projectaudio/features/files/application/file_ops.dart';

void main() {
  late Directory tmp;
  const ops = FileOps();

  setUp(() async => tmp = await Directory.systemTemp.createTemp('pa_files'));
  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<String> write(String rel, [String content = 'audio']) async {
    // `rel` uses '/', so split it to get native separators on Windows.
    final f = File(p.joinAll([tmp.path, ...rel.split('/')]));
    await f.create(recursive: true);
    await f.writeAsString(content);
    return f.path;
  }

  test('list: folders first, audio only by default, sorted', () async {
    await write('b.mp3');
    await write('a.flac');
    await write('notes.txt');
    await Directory(p.join(tmp.path, 'zdir')).create();
    final names = (await ops.list(tmp.path)).map((e) => e.name).toList();
    expect(names, ['zdir', 'a.flac', 'b.mp3']);
    final all = await ops.list(tmp.path, audioOnly: false);
    expect(all.map((e) => e.name), contains('notes.txt'));
  });

  test('rename keeps the extension, sanitizes, never overwrites', () async {
    final a = await write('song.mp3');
    await write('taken.mp3');
    final changes = await ops.rename(a, 'My: Song?');
    final newPath = p.join(tmp.path, 'My_ Song_.mp3');
    expect(changes, {a: newPath});
    expect(File(newPath).existsSync(), isTrue);

    // Typing the extension again doesn't double it.
    final c2 = await ops.rename(newPath, 'clean.mp3');
    expect(c2.values.single, p.join(tmp.path, 'clean.mp3'));

    await expectLater(
      ops.rename(p.join(tmp.path, 'clean.mp3'), 'taken'),
      throwsA(isA<FileOpException>()),
    );
  });

  test('move into a folder picks a free name instead of overwriting', () async {
    final src = await write('x.mp3', 'new');
    final dest = Directory(p.join(tmp.path, 'dest'))..createSync();
    await write('dest/x.mp3', 'old');
    final changes = await ops.move([src], dest.path);
    final moved = p.join(dest.path, 'x (1).mp3');
    expect(changes, {src: moved});
    expect(File(moved).readAsStringSync(), 'new');
    expect(File(p.join(dest.path, 'x.mp3')).readAsStringSync(), 'old');
    expect(File(src).existsSync(), isFalse);
  });

  test('moving a folder reports every file inside it', () async {
    final inner = await write('album/t1.mp3');
    final dest = Directory(p.join(tmp.path, 'lib'))..createSync();
    final changes = await ops.move([p.join(tmp.path, 'album')], dest.path);
    expect(changes, {inner: p.join(dest.path, 'album', 't1.mp3')});
    await expectLater(
      ops.move([dest.path], p.join(dest.path, 'album')),
      throwsA(isA<FileOpException>()),
    );
  });

  test('copy keeps the source; delete reports removed files', () async {
    final src = await write('c.mp3');
    final dest = Directory(p.join(tmp.path, 'copy'))..createSync();
    final created = await ops.copy([src], dest.path);
    expect(File(src).existsSync(), isTrue);
    expect(File(created.single).existsSync(), isTrue);

    final removed = await ops.delete([dest.path]);
    expect(removed, {created.single: null});
    expect(dest.existsSync(), isFalse);
  });

  test('createFolder refuses duplicates', () async {
    await ops.createFolder(tmp.path, 'New');
    await expectLater(
      ops.createFolder(tmp.path, 'New'),
      throwsA(isA<FileOpException>()),
    );
  });

  test('deleting a file that is already gone is not an error', () async {
    final missing = p.join(tmp.path, 'gone.mp3');
    final changes = await ops.delete([missing]);
    expect(changes, {missing: null});
  });
}
