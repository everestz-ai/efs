// Copyright 2026 the Efs authors
// SPDX-License-Identifier: Apache-2.0

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:efs/efs.dart';
import 'package:sqlite3/sqlite3.dart' hide VirtualFileSystem;
import 'package:test/test.dart';

Uint8List bytesOf(String s) => Uint8List.fromList(utf8.encode(s));
String textOf(Uint8List b) => utf8.decode(b);
Uint8List patternBytes(int length, int seed) =>
    Uint8List.fromList(List.generate(length, (i) => (i * 31 + seed) % 256));

Matcher efsCode(EfsErrorCode code) => throwsA(
  isA<EfsException>().having((e) => e.code, 'code', code),
);

void main() {
  late Efs efs;
  late Workspace ws;
  late VirtualFileSystem fs;

  setUp(() async {
    efs = await Efs.open(':memory:', const OpenOptions(create: true));
    ws = efs.workspace(
      WorkspaceGrant(
        workspaceId: efs.info.workspaceId,
        capabilities: {Capability.read, Capability.mutate},
      ),
    );
    fs = ws.fs;
  });

  tearDown(() async => efs.close());

  group('basics', () {
    test('mkdir, write, read, stat, list round trip', () async {
      await fs.mkdir('/a');
      await fs.mkdir('/a/b');
      await fs.writeFile('/a/b/f.txt', bytesOf('hello'));

      final stat = await fs.stat('/a/b/f.txt');
      expect(stat.type, FileType.regular);
      expect(stat.size, 5);
      expect(stat.mode & 0xF000, 0x8000);
      expect(stat.linkCount, 1);
      expect(stat.revision, greaterThan(0));
      expect(stat.generation, ws.epoch);

      expect(textOf(await fs.readFile('/a/b/f.txt')), 'hello');
      expect(await fs.exists('/a/b/f.txt'), isTrue);
      expect(await fs.exists('/a/b/nope'), isFalse);

      final page = await fs.list('/a/b');
      expect(page.entries.map((e) => e.name), ['f.txt']);
      expect(page.entries.single.type, FileType.regular);
      expect(page.hasMore, isFalse);

      final rootStat = await fs.lstat('/');
      expect(rootStat.type, FileType.directory);
      expect(rootStat.ino, 1);
    });

    test('error surfaces', () async {
      await fs.mkdir('/a');
      await fs.writeFile('/a/f', bytesOf('x'));

      await expectLater(fs.stat('/missing'), efsCode(EfsErrorCode.notFound));
      await expectLater(
        fs.readFile('/a'),
        efsCode(EfsErrorCode.isDirectory),
      );
      await expectLater(
        fs.writeFile('/nope/f', bytesOf('x')),
        efsCode(EfsErrorCode.notFound),
      );
      await expectLater(fs.mkdir('/a'), efsCode(EfsErrorCode.alreadyExists));
      await expectLater(
        fs.stat('/a/f/'),
        efsCode(EfsErrorCode.notDirectory),
      );
      await expectLater(
        fs.list('/a/f'),
        efsCode(EfsErrorCode.notDirectory),
      );
      await expectLater(
        fs.readFile('/a/f', maxBytes: 0),
        efsCode(EfsErrorCode.quotaExceeded),
      );
    });

    test('mkdir parents and writeFile createParents', () async {
      await fs.mkdir('/x/y/z', parents: true);
      expect((await fs.stat('/x/y/z')).type, FileType.directory);
      // mkdir -p on an existing directory is a no-op.
      await fs.mkdir('/x/y/z', parents: true);
      await fs.mkdir('/', parents: true);
      await expectLater(fs.mkdir('/'), efsCode(EfsErrorCode.alreadyExists));

      await fs.writeFile(
        '/p/q/r.txt',
        bytesOf('deep'),
        options: const WriteFileOptions(createParents: true),
      );
      expect(textOf(await fs.readFile('/p/q/r.txt')), 'deep');

      await expectLater(
        fs.mkdir('/x/y/z/nope', parents: false),
        completes,
      );
      await expectLater(
        fs.mkdir('/missing/also', parents: false),
        efsCode(EfsErrorCode.notFound),
      );
    });

    test('directory pagination with opaque cursors', () async {
      await fs.mkdir('/many');
      for (var i = 0; i < 10; i++) {
        await fs.writeFile(
          '/many/f${i.toString().padLeft(2, '0')}',
          bytesOf('$i'),
        );
      }
      final seen = <String>[];
      String? cursor;
      var pages = 0;
      do {
        final page = await fs.list('/many', cursor: cursor, limit: 4);
        seen.addAll(page.entries.map((e) => e.name));
        cursor = page.nextCursor;
        pages++;
        expect(pages, lessThan(10));
      } while (cursor != null);
      expect(seen, [
        for (var i = 0; i < 10; i++) 'f${i.toString().padLeft(2, '0')}',
      ]);
      expect(pages, 3);

      // A cursor dies when the directory changes.
      final first = await fs.list('/many', limit: 4);
      await fs.writeFile('/many/zz-new', bytesOf('n'));
      await expectLater(
        fs.list('/many', cursor: first.nextCursor, limit: 4),
        efsCode(EfsErrorCode.staleRead),
      );
      await expectLater(
        fs.list('/many', cursor: 'garbage', limit: 4),
        efsCode(EfsErrorCode.invalidPath),
      );
      expect(
        () => fs.list('/many', limit: 0),
        throwsArgumentError,
      );
    });

    test('chunk boundaries and dense storage', () async {
      await fs.mkdir('/d');
      final data = patternBytes(10000, 7);
      await fs.writeFile('/d/big', data);
      expect(await fs.readFile('/d/big'), data);
      expect((await fs.stat('/d/big')).size, 10000);

      await fs.writeFile('/d/empty', Uint8List(0));
      expect((await fs.stat('/d/empty')).size, 0);
      expect(await fs.readFile('/d/empty'), isEmpty);

      // Overwrite in the middle across a chunk boundary.
      final handle = await fs.openFile('/d/big');
      await handle.writeAt(4090, bytesOf('0123456789'));
      await handle.close();
      final after = await fs.readFile('/d/big');
      expect(after.sublist(4090, 4100), bytesOf('0123456789'));
      expect(after[0], data[0]);
      expect(after[9999], data[9999]);
    });
  });

  group('links and symlinks', () {
    test('hard links share identity; writeFile preserves it', () async {
      await fs.writeFile('/f', bytesOf('one'));
      await fs.link('/f', '/g');
      expect((await fs.stat('/f')).ino, (await fs.stat('/g')).ino);
      expect((await fs.stat('/f')).linkCount, 2);

      await fs.writeFile('/f', bytesOf('two-two'));
      expect(textOf(await fs.readFile('/g')), 'two-two');

      await fs.remove('/g');
      expect((await fs.stat('/f')).linkCount, 1);
      expect(textOf(await fs.readFile('/f')), 'two-two');

      await fs.mkdir('/dir');
      await expectLater(
        fs.link('/dir', '/dl'),
        efsCode(EfsErrorCode.isDirectory),
      );
      await expectLater(
        fs.link('/f', '/f'),
        efsCode(EfsErrorCode.alreadyExists),
      );
    });

    test(
      'symlink resolution: relative, absolute, intermediate, dotdot',
      () async {
        await fs.mkdir('/a');
        await fs.mkdir('/a/b');
        await fs.writeFile('/a/x', bytesOf('in-a'));
        await fs.writeFile('/a/b/file', bytesOf('deep'));
        await fs.symlink('/a/b', '/linkdir');
        await fs.symlink('a/x', '/rel');
        await fs.symlink('../x', '/a/b/uplink');

        expect(textOf(await fs.readFile('/rel')), 'in-a');
        expect(textOf(await fs.readFile('/a/b/uplink')), 'in-a');
        expect(textOf(await fs.readFile('/linkdir/file')), 'deep');
        // linkdir/../x resolves component-by-component: /a/b/../x == /a/x.
        expect(
          (await fs.stat('/linkdir/../x')).ino,
          (await fs.stat('/a/x')).ino,
        );
        expect(await fs.readLink('/linkdir'), '/a/b');
        expect((await fs.lstat('/linkdir')).type, FileType.symlink);
        expect((await fs.stat('/linkdir')).type, FileType.directory);

        await expectLater(
          fs.readLink('/a/x'),
          efsCode(EfsErrorCode.invalidPath),
        );
        await expectLater(
          fs.stat('/../x'),
          efsCode(EfsErrorCode.invalidPath),
        );
      },
    );

    test('dangling links and loops', () async {
      await fs.symlink('/nope', '/dangle');
      expect((await fs.lstat('/dangle')).type, FileType.symlink);
      expect(await fs.exists('/dangle'), isFalse);
      await expectLater(fs.stat('/dangle'), efsCode(EfsErrorCode.notFound));

      await fs.symlink('/q', '/p');
      await fs.symlink('/p', '/q');
      await expectLater(fs.stat('/p'), efsCode(EfsErrorCode.symlinkLoop));
      await expectLater(fs.exists('/p'), efsCode(EfsErrorCode.symlinkLoop));
    });

    test('writing through a dangling symlink creates its target', () async {
      await fs.mkdir('/t');
      await fs.symlink('/t/created', '/dangling');
      await fs.writeFile('/dangling', bytesOf('made it'));
      expect(textOf(await fs.readFile('/t/created')), 'made it');
      expect(textOf(await fs.readFile('/dangling')), 'made it');
    });

    test(
      'writeFile follows symlinks; replaceFileStream swaps the entry',
      () async {
        await fs.writeFile('/target', bytesOf('orig'));
        await fs.link('/target', '/alias');
        await fs.symlink('/target', '/slink');

        await fs.writeFile('/slink', bytesOf('vianew'));
        expect(textOf(await fs.readFile('/target')), 'vianew');
        expect(textOf(await fs.readFile('/alias')), 'vianew');

        await fs.replaceFileStream(
          '/slink',
          Stream<Uint8List>.fromIterable([bytesOf('swapped')]),
        );
        expect((await fs.lstat('/slink')).type, FileType.regular);
        expect(textOf(await fs.readFile('/slink')), 'swapped');
        // The old inode survives behind its other name.
        expect(textOf(await fs.readFile('/target')), 'vianew');
        expect(textOf(await fs.readFile('/alias')), 'vianew');
        expect(
          (await fs.stat('/slink')).ino,
          isNot((await fs.stat('/target')).ino),
        );
      },
    );
  });

  group('rename, remove, copy', () {
    test('rename moves, replaces, and rejects cycles', () async {
      await fs.mkdir('/a');
      await fs.mkdir('/a/b');
      await fs.writeFile('/a/f', bytesOf('data'));
      final ino = (await fs.stat('/a/f')).ino;

      await fs.rename('/a/f', '/a/b/g');
      expect(await fs.exists('/a/f'), isFalse);
      expect((await fs.stat('/a/b/g')).ino, ino);

      await fs.writeFile('/a/b/h', bytesOf('other'));
      await fs.rename('/a/b/g', '/a/b/h');
      expect(textOf(await fs.readFile('/a/b/h')), 'data');

      await expectLater(
        fs.rename('/a', '/a/b/self'),
        efsCode(EfsErrorCode.invalidPath),
      );
      await expectLater(
        fs.rename('/', '/x'),
        efsCode(EfsErrorCode.invalidPath),
      );
      await expectLater(
        fs.rename('/missing', '/x'),
        efsCode(EfsErrorCode.notFound),
      );
      await expectLater(
        fs.rename('/a/b/h', '/a'),
        efsCode(EfsErrorCode.isDirectory),
      );

      await fs.mkdir('/full');
      await fs.writeFile('/full/child', bytesOf('c'));
      await expectLater(
        fs.rename('/a', '/full'),
        efsCode(EfsErrorCode.notEmpty),
      );
    });

    test('remove: empty enforcement and recursive trees', () async {
      await fs.mkdir('/t', parents: false);
      await fs.mkdir('/t/sub');
      await fs.writeFile('/t/sub/f', bytesOf('x'));
      await fs.symlink('/t/sub/f', '/t/link');

      await expectLater(fs.remove('/t'), efsCode(EfsErrorCode.notEmpty));
      await fs.remove('/t/sub/f');
      await expectLater(fs.remove('/t/sub/f'), efsCode(EfsErrorCode.notFound));

      await fs.remove('/t', recursive: true);
      expect(await fs.exists('/t'), isFalse);
      expect(await fs.exists('/t/sub'), isFalse);
      expect(await fs.exists('/t/link'), isFalse);

      await expectLater(fs.remove('/'), efsCode(EfsErrorCode.invalidPath));
      await expectLater(
        fs.remove('/t/.'),
        efsCode(EfsErrorCode.invalidPath),
      );
    });

    test('copy file, overwrite, into directory, and recursive trees', () async {
      await fs.mkdir('/src');
      await fs.writeFile('/src/f', patternBytes(9000, 3));
      await fs.symlink('/src/f', '/src/sym');
      await fs.link('/src/f', '/src/hard');

      await fs.copy('/src/f', '/copy1');
      expect(await fs.readFile('/copy1'), patternBytes(9000, 3));
      expect(
        (await fs.stat('/copy1')).ino,
        isNot((await fs.stat('/src/f')).ino),
      );

      await fs.writeFile('/copy2', bytesOf('old'));
      await fs.copy('/src/f', '/copy2');
      expect((await fs.readFile('/copy2')).length, 9000);

      await fs.mkdir('/destdir');
      await fs.copy('/src/f', '/destdir');
      expect(await fs.exists('/destdir/f'), isTrue);

      await expectLater(
        fs.copy('/src', '/treecopy'),
        efsCode(EfsErrorCode.isDirectory),
      );

      await fs.copy('/src', '/treecopy', recursive: true);
      expect(await fs.readFile('/treecopy/f'), patternBytes(9000, 3));
      expect((await fs.lstat('/treecopy/sym')).type, FileType.symlink);
      expect(await fs.readLink('/treecopy/sym'), '/src/f');
      // Hard-link group preserved inside the copy.
      expect(
        (await fs.stat('/treecopy/f')).ino,
        (await fs.stat('/treecopy/hard')).ino,
      );
      expect((await fs.stat('/treecopy/f')).linkCount, 2);

      await expectLater(
        fs.copy('/src', '/treecopy', recursive: true),
        efsCode(EfsErrorCode.alreadyExists),
      );
    });
  });

  group('metadata and temps', () {
    test('setMetadata updates mode/uid/times atomically', () async {
      await fs.writeFile('/f', bytesOf('x'));
      final before = await fs.stat('/f');
      final when = DateTime.utc(2020, 1, 2, 3, 4, 5);
      await fs.setMetadata(
        '/f',
        MetadataUpdate(mode: 384, uid: 42, modified: when), // 0o600
      );
      final after = await fs.stat('/f');
      expect(after.mode & 0xFFF, 384); // 0o600
      expect(after.uid, 42);
      expect(after.modified, when);
      expect(after.revision, greaterThan(before.revision));
      expect(after.changed.isAfter(before.changed), isTrue);
      await expectLater(
        fs.setMetadata('/missing', const MetadataUpdate(uid: 1)),
        efsCode(EfsErrorCode.notFound),
      );
    });

    test('temp files and directories', () async {
      await fs.mkdir('/tmp');
      final filePath = await fs.createTempFile(directory: '/tmp');
      expect(filePath, startsWith('/tmp/.tmp-'));
      expect((await fs.stat(filePath)).type, FileType.regular);
      await fs.writeFile(filePath, bytesOf('t'));
      expect(textOf(await fs.readFile(filePath)), 't');

      final dirPath = await fs.createTempDirectory(prefix: 'work-');
      expect(dirPath, startsWith('/work-'));
      expect((await fs.stat(dirPath)).type, FileType.directory);

      final unique = <String>{};
      for (var i = 0; i < 20; i++) {
        unique.add(await fs.createTempFile(directory: '/tmp'));
      }
      expect(unique.length, 20);
    });
  });

  group('handles', () {
    test('cursor semantics: read/write/readAt/writeAt', () async {
      final handle = await fs.openFile(
        '/f',
        const OpenFileOptions(create: true),
      );
      await handle.write(bytesOf('hello world'));
      expect(handle.position, 11);
      expect(textOf(await handle.readAt(0, 5)), 'hello');
      expect(handle.position, 11, reason: 'readAt must not move the cursor');
      expect(await handle.read(), isEmpty, reason: 'at EOF');

      await handle.writeAt(5, bytesOf('_____'));
      expect(handle.position, 11, reason: 'writeAt must not move the cursor');
      expect(textOf(await fs.readFile('/f')), 'hello_____d');

      await handle.truncate(5);
      expect(textOf(await fs.readFile('/f')), 'hello');
      await handle.truncate(8);
      expect(await fs.readFile('/f'), [...bytesOf('hello'), 0, 0, 0]);

      await handle.flush();
      expect(handle.isOpen, isTrue);
      await handle.close();
      await handle.close();
      expect(handle.isOpen, isFalse);
      await expectLater(handle.read(), efsCode(EfsErrorCode.staleHandle));
      await expectLater(
        handle.write(bytesOf('x')),
        efsCode(EfsErrorCode.staleHandle),
      );
    });

    test('append picks EOF inside the transaction', () async {
      await fs.writeFile('/log', bytesOf('start-'));
      final h1 = await fs.openFile('/log', const OpenFileOptions(append: true));
      final h2 = await fs.openFile('/log');
      final at1 = await h1.append(bytesOf('A'));
      final at2 = await h2.append(bytesOf('B'));
      expect(at1, 6);
      expect(at2, 7);
      expect(h1.position, 7);
      expect(textOf(await fs.readFile('/log')), 'start-AB');

      // Append-mode write() also lands at EOF even after other writes.
      await fs.writeFile('/log', bytesOf('reset-'));
      await h1.write(bytesOf('C'));
      expect(textOf(await fs.readFile('/log')), 'reset-C');
      await h1.close();
      await h2.close();

      await expectLater(
        fs.openFile(
          '/log',
          const OpenFileOptions(create: true, exclusive: true),
        ),
        efsCode(EfsErrorCode.alreadyExists),
      );
      await expectLater(
        fs.openFile('/missing'),
        efsCode(EfsErrorCode.notFound),
      );
      await fs.mkdir('/dirh');
      await expectLater(
        fs.openFile('/dirh'),
        efsCode(EfsErrorCode.isDirectory),
      );
    });

    test('open options: truncate at open, noFollow symlink handle', () async {
      await fs.writeFile('/f', bytesOf('long content'));
      final h = await fs.openFile('/f', const OpenFileOptions(truncate: true));
      expect((await h.stat()).size, 0);
      await h.close();

      await fs.symlink('/f', '/sl');
      final noFollow = await fs.openFile(
        '/sl',
        const OpenFileOptions(noFollow: true),
      );
      expect((await noFollow.stat()).type, FileType.symlink);
      await expectLater(
        noFollow.read(),
        efsCode(EfsErrorCode.invalidPath),
      );
      await noFollow.close();

      final followed = await fs.openFile('/sl');
      await followed.write(bytesOf('via-link'));
      await followed.close();
      expect(textOf(await fs.readFile('/f')), 'via-link');
    });

    test('unlink while open: inode pinned, reaped at last close', () async {
      await fs.writeFile('/pinned', bytesOf('still here'));
      final handle = await fs.openFile('/pinned');
      final ino = (await handle.stat()).ino;

      await fs.remove('/pinned');
      expect(await fs.exists('/pinned'), isFalse);
      expect(textOf(await handle.read()), 'still here');
      await handle.append(bytesOf('!'));
      expect((await handle.stat()).linkCount, 0);
      expect((await handle.stat()).size, 11);

      await handle.close();
      // A new file at the same path is a fresh inode (numbers never reused).
      await fs.writeFile('/pinned', bytesOf('new'));
      expect((await fs.stat('/pinned')).ino, isNot(ino));
    });

    test('rename and replace do not retarget open handles', () async {
      await fs.writeFile('/f', bytesOf('v1-content'));
      final handle = await fs.openFile('/f');

      await fs.rename('/f', '/g');
      expect(textOf(await handle.readAt(0, 10)), 'v1-content');
      await handle.writeAt(0, bytesOf('v1'));
      expect(textOf(await fs.readFile('/g')), 'v1-content');

      await fs.replaceFileStream(
        '/g',
        Stream<Uint8List>.fromIterable([bytesOf('v2')]),
      );
      expect(textOf(await handle.readAt(0, 10)), 'v1-content');
      expect(textOf(await fs.readFile('/g')), 'v2');
      await handle.close();
    });

    test('serialized concurrent writes keep call order', () async {
      final handle = await fs.openFile(
        '/seq',
        const OpenFileOptions(create: true),
      );
      final pending = <Future<void>>[];
      for (var i = 0; i < 20; i++) {
        pending.add(handle.write(bytesOf('${i.toString().padLeft(2, '0')};')));
      }
      await Future.wait(pending);
      expect(handle.position, 60);
      expect(
        textOf(await fs.readFile('/seq')),
        [
          for (var i = 0; i < 20; i++) '${i.toString().padLeft(2, '0')};',
        ].join(),
      );
      await handle.close();
    });

    test('window bounds are enforced', () async {
      final handle = await fs.openFile(
        '/f',
        const OpenFileOptions(create: true),
      );
      await expectLater(handle.read(1024 * 1024 + 1), throwsArgumentError);
      await expectLater(handle.readAt(-1, 1), throwsArgumentError);
      await expectLater(handle.readAt(0, -1), throwsArgumentError);
      await expectLater(
        handle.write(Uint8List(1024 * 1024 + 1)),
        throwsArgumentError,
      );
      await expectLater(handle.truncate(-1), throwsArgumentError);
      await handle.close();
    });

    test('streamed reads through a handle stay bounded', () async {
      final data = patternBytes(3 * 1024 * 1024, 5);
      await fs.writeFile('/big', data);
      final handle = await fs.openFile('/big');
      final builder = BytesBuilder(copy: false);
      var windows = 0;
      while (true) {
        final window = await handle.read();
        if (window.isEmpty) break;
        expect(window.length, lessThanOrEqualTo(1024 * 1024));
        builder.add(window);
        windows++;
      }
      expect(builder.toBytes(), data);
      expect(windows, 3);
      await handle.close();
    });
  });

  group('streaming', () {
    test('openRead windows, ranges, and errors', () async {
      final data = patternBytes(2500000, 11);
      await fs.writeFile('/big', data);

      final whole = <Uint8List>[];
      await for (final window in fs.openRead('/big')) {
        expect(window.length, lessThanOrEqualTo(1024 * 1024));
        whole.add(window);
      }
      expect(whole.length, 3);
      expect(
        Uint8List.fromList(whole.expand((w) => w).toList()),
        data,
      );

      final slice = await fs
          .openRead('/big', range: ByteRange(start: 100, end: 250))
          .toList();
      expect(
        Uint8List.fromList(slice.expand((w) => w).toList()),
        data.sublist(100, 250),
      );

      final tail = await fs
          .openRead('/big', range: ByteRange(start: 2499990))
          .toList();
      expect(tail.single.length, 10);

      expect(
        await fs.openRead('/big', range: ByteRange(start: 99999999)).toList(),
        isEmpty,
      );
      await expectLater(
        fs.openRead('/missing').toList(),
        efsCode(EfsErrorCode.notFound),
      );
      await fs.mkdir('/d');
      await expectLater(
        fs.openRead('/d').toList(),
        efsCode(EfsErrorCode.isDirectory),
      );
    });

    test(
      'openRead latest fails staleRead when the file changes mid-stream',
      () async {
        await fs.writeFile('/big', patternBytes(3 * 1024 * 1024, 1));
        final windows = <Uint8List>[];
        final gotFirst = Completer<void>();
        late StreamSubscription<Uint8List> sub;
        sub = fs.openRead('/big', consistency: ReadConsistency.latest).listen((
          w,
        ) {
          windows.add(w);
          sub.pause();
          if (!gotFirst.isCompleted) gotFirst.complete();
        });
        addTearDown(sub.cancel);
        await gotFirst.future;
        await fs.writeFile('/big', bytesOf('changed'));
        sub.resume();
        await expectLater(
          sub.asFuture<void>(),
          efsCode(EfsErrorCode.staleRead),
        );
        expect(sub.isPaused, isFalse);
      },
    );

    test('replaceFileStream stages then publishes atomically', () async {
      await fs.mkdir('/in');
      Stream<Uint8List> chunked(int total) async* {
        var pos = 0;
        while (pos < total) {
          final end = min(total, pos + 7); // deliberately unaligned
          yield Uint8List.fromList(
            List.generate(end - pos, (i) => (pos + i) % 251),
          );
          pos = end;
        }
      }

      await fs.replaceFileStream('/in/new', chunked(100000));
      expect(
        await fs.readFile('/in/new'),
        Uint8List.fromList(List.generate(100000, (i) => i % 251)),
      );
      expect(
        (await fs.list('/in')).entries.map((e) => e.name),
        ['new'],
        reason: 'stage must never be listed',
      );

      await fs.replaceFileStream(
        '/in/deep/er/newer',
        Stream<Uint8List>.fromIterable([bytesOf('nested')]),
        options: const WriteFileOptions(createParents: true),
      );
      expect(textOf(await fs.readFile('/in/deep/er/newer')), 'nested');

      // A failing source stream leaves no file and no stage behind.
      Stream<Uint8List> broken() async* {
        yield bytesOf('partial');
        throw StateError('producer died');
      }

      await expectLater(
        fs.replaceFileStream('/in/broken', broken()),
        efsCode(EfsErrorCode.ioError),
      );
      expect(await fs.exists('/in/broken'), isFalse);
      expect(
        (await fs.list('/in')).entries.map((e) => e.name),
        ['deep', 'new'],
        reason: 'no broken file or stage may be listed',
      );
    });
  });

  group('transactions, events, accounting', () {
    test('revision bumps once per mutation; failures bump nothing', () async {
      final rev0 = ws.revision;
      await fs.mkdir('/a');
      expect(ws.revision, rev0 + 1);
      await fs.writeFile('/a/f', bytesOf('x'));
      expect(ws.revision, rev0 + 2);
      await expectLater(
        fs.writeFile('/missing/f', bytesOf('x')),
        efsCode(EfsErrorCode.notFound),
      );
      expect(ws.revision, rev0 + 2);
      expect(await fs.exists('/missing'), isFalse);
    });

    test('fs events land in the durable watch feed', () async {
      await fs.mkdir('/w');
      await fs.writeFile('/w/f', bytesOf('x'));
      final events = await ws
          .watch(EventCursor(epoch: ws.epoch, seq: 0))
          .take(2)
          .toList();
      expect(events.map((e) => e.kind), ['fs.mkdir', 'fs.write']);
      expect(events.every((e) => e.domain == ChangeDomain.fs), isTrue);
      expect(events.last.subject, '/w/f');
    });

    test('capability grants scope fs operations', () async {
      await fs.writeFile('/f', bytesOf('x'));
      final reader = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.read},
        ),
      );
      expect(textOf(await reader.fs.readFile('/f')), 'x');
      await expectLater(
        reader.fs.writeFile('/f', bytesOf('y')),
        efsCode(EfsErrorCode.permissionDenied),
      );
      await expectLater(
        reader.fs.openFile('/f'),
        completes,
      );

      final mutator = efs.workspace(
        WorkspaceGrant(
          workspaceId: efs.info.workspaceId,
          capabilities: {Capability.mutate},
        ),
      );
      await expectLater(
        mutator.fs.stat('/f'),
        efsCode(EfsErrorCode.permissionDenied),
      );
      await expectLater(
        mutator.fs.writeFile('/f', bytesOf('y')),
        completes,
      );
    });
  });

  group('file-backed durability details', () {
    late Directory dir;
    late String dbPath;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('efs_fs_test_');
      dbPath = '${dir.path}/work.db';
    });

    tearDown(() {
      if (dir.existsSync()) dir.deleteSync(recursive: true);
    });

    test('pinned snapshot stream survives concurrent writes', () async {
      final fileEfs = await Efs.open(dbPath, const OpenOptions(create: true));
      addTearDown(fileEfs.close);
      final fileWs = fileEfs.workspace(
        WorkspaceGrant(
          workspaceId: fileEfs.info.workspaceId,
          capabilities: {Capability.read, Capability.mutate},
        ),
      );
      final original = patternBytes(3 * 1024 * 1024, 9);
      await fileWs.fs.writeFile('/snap', original);

      final windows = <Uint8List>[];
      final gotFirst = Completer<void>();
      late StreamSubscription<Uint8List> sub;
      sub = fileWs.fs
          .openRead('/snap', consistency: ReadConsistency.snapshot)
          .listen((w) {
            windows.add(w);
            if (!gotFirst.isCompleted) {
              sub.pause();
              gotFirst.complete();
            }
          });
      addTearDown(sub.cancel);
      await gotFirst.future;
      await fileWs.fs.writeFile('/snap', bytesOf('overwritten'));
      sub.resume();
      await sub.asFuture<void>();
      expect(
        Uint8List.fromList(windows.expand((w) => w).toList()),
        original,
        reason: 'snapshot stream must read the pinned revision',
      );
    });

    test(
      'logical bytes, chunk density, and late reaping are on disk',
      () async {
        final fileEfs = await Efs.open(dbPath, const OpenOptions(create: true));
        final fileWs = fileEfs.workspace(
          WorkspaceGrant(
            workspaceId: fileEfs.info.workspaceId,
            capabilities: {Capability.read, Capability.mutate},
          ),
        );
        final f = fileWs.fs;
        await f.writeFile('/a', patternBytes(10000, 1));
        await f.link('/a', '/b');
        await f.writeFile('/c', bytesOf('12345'));
        await f.symlink('/a', '/s');

        final handle = await f.openFile('/c');
        final pinnedIno = (await handle.stat()).ino;
        await f.remove('/c');

        var raw = sqlite3.open(dbPath);
        var space = raw.select('SELECT logical_bytes FROM efs_space');
        expect(
          space.first['logical_bytes'],
          10000,
          reason: 'reachable files counted once per inode; symlink excluded',
        );
        var data = raw.select(
          'SELECT chunk_index, length(data) AS n FROM fs_data WHERE ino = ? '
          'ORDER BY chunk_index',
          [(await f.stat('/a')).ino],
        );
        expect(data.map((r) => r['n']), [4096, 4096, 1808]);
        raw.close();

        await handle.close();
        await fileEfs.close();

        raw = sqlite3.open(dbPath);
        addTearDown(raw.close);
        final inodes = raw.select('SELECT ino FROM fs_inode WHERE ino = ?', [
          pinnedIno,
        ]);
        expect(inodes, isEmpty, reason: 'last handle close reaps the inode');
        final chunks = raw.select('SELECT * FROM fs_data WHERE ino = ?', [
          pinnedIno,
        ]);
        expect(chunks, isEmpty);
      },
    );

    test('read-only open rejects mutations but serves reads', () async {
      final writer = await Efs.open(dbPath, const OpenOptions(create: true));
      final wws = writer.workspace(
        WorkspaceGrant(
          workspaceId: writer.info.workspaceId,
          capabilities: {Capability.read, Capability.mutate},
        ),
      );
      await wws.fs.writeFile('/f', bytesOf('ro-test'));
      await writer.close();

      final reader = await Efs.open(dbPath, const OpenOptions(readOnly: true));
      addTearDown(reader.close);
      final rws = reader.workspace(
        WorkspaceGrant(
          workspaceId: reader.info.workspaceId,
          capabilities: {Capability.read, Capability.mutate},
        ),
      );
      expect(textOf(await rws.fs.readFile('/f')), 'ro-test');
      await expectLater(
        rws.fs.writeFile('/f', bytesOf('no')),
        efsCode(EfsErrorCode.readOnly),
      );
      await expectLater(
        rws.fs.mkdir('/no'),
        efsCode(EfsErrorCode.readOnly),
      );
    });
  });

  group('seeded model', () {
    test('random op sequences match an in-memory model', () async {
      await fs.mkdir('/d1');
      await fs.mkdir('/d2');
      final model = <String, List<int>>{};
      // Hard-linked paths alias one inode: track groups so a write via
      // one name updates the model for every name in the group.
      final groups = <String, int>{};
      var nextGroup = 0;
      List<String> aliasesOf(String path) {
        final g = groups[path];
        if (g == null) return [path];
        return [
          for (final e in groups.entries)
            if (e.value == g) e.key,
        ];
      }

      void applyToAliases(String path, List<int> content) {
        for (final alias in aliasesOf(path)) {
          if (model.containsKey(alias)) model[alias] = content;
        }
      }

      const pool = ['/d1/a', '/d1/b', '/d2/a', '/d2/b', '/d2/c'];
      final random = Random(20261214);

      Future<void> verify() async {
        for (final entry in model.entries) {
          expect(
            await fs.readFile(entry.key),
            entry.value,
            reason: 'content mismatch at ${entry.key}',
          );
          expect((await fs.stat(entry.key)).size, entry.value.length);
        }
        for (final path in pool) {
          if (!model.containsKey(path)) {
            expect(await fs.exists(path), isFalse, reason: path);
          }
        }
      }

      for (var step = 0; step < 150; step++) {
        final op = random.nextInt(6);
        final target = pool[random.nextInt(pool.length)];
        switch (op) {
          case 0: // write
            final data = patternBytes(random.nextInt(9000), step);
            await fs.writeFile(target, data);
            groups.putIfAbsent(target, () => nextGroup++);
            applyToAliases(target, data);
            model[target] = data;
          case 1: // append via handle
            if (model.containsKey(target)) {
              final extra = patternBytes(random.nextInt(300), step);
              final handle = await fs.openFile(target);
              final at = await handle.append(extra);
              expect(at, model[target]!.length);
              await handle.close();
              applyToAliases(target, [...model[target]!, ...extra]);
            }
          case 2: // truncate via handle
            if (model.containsKey(target)) {
              final length = random.nextInt(9000);
              final handle = await fs.openFile(target);
              await handle.truncate(length);
              await handle.close();
              final old = model[target]!;
              applyToAliases(
                target,
                length <= old.length
                    ? old.sublist(0, length)
                    : [...old, ...List.filled(length - old.length, 0)],
              );
            }
          case 3: // rename to a free pool path
            final free = pool.where((p) => !model.containsKey(p)).toList();
            if (model.containsKey(target) && free.isNotEmpty) {
              final dest = free[random.nextInt(free.length)];
              await fs.rename(target, dest);
              model[dest] = model.remove(target)!;
              final g = groups.remove(target);
              if (g != null) groups[dest] = g;
            }
          case 4: // hard link
            final free = pool.where((p) => !model.containsKey(p)).toList();
            if (model.containsKey(target) && free.isNotEmpty) {
              final dest = free[random.nextInt(free.length)];
              await fs.link(target, dest);
              model[dest] = List.of(model[target]!);
              groups[dest] = groups[target]!;
            }
          case 5: // remove
            if (model.containsKey(target)) {
              await fs.remove(target);
              model.remove(target);
              groups.remove(target);
              // A hard-linked twin keeps the inode (and its model
              // content) alive through its remaining name.
            }
        }
        if (step % 25 == 24) await verify();
      }
      await verify();
    });
  });
}
