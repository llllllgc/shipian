import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:raw_jpg_picker/core/atomic_commit.dart';
import 'package:raw_jpg_picker/core/culling.dart';
import 'package:raw_jpg_picker/core/integrity.dart';
import 'package:raw_jpg_picker/core/models.dart';
import 'package:raw_jpg_picker/culling_controller.dart';
import 'package:raw_jpg_picker/ui/culling_home.dart';
import 'package:raw_jpg_picker/ui/palette.dart';
import 'package:raw_jpg_picker/ui/photo_stage.dart';
import 'package:raw_jpg_picker/user_settings.dart';
import 'package:raw_jpg_picker/ui/user_settings.dart';

void main() {
  late Directory directory;
  late String root;
  setUp(() async {
    directory = Directory(
      await (await Directory.systemTemp.createTemp(
        'shipian_culling_',
      )).resolveSymbolicLinks(),
    );
    root = directory.path;
  });
  tearDown(() async {
    for (var attempt = 0; ; attempt++) {
      try {
        await directory.delete(recursive: true);
        return;
      } on FileSystemException catch (error) {
        // The Windows image decoder can briefly retain a handle during teardown.
        if (!Platform.isWindows ||
            error.osError?.errorCode != 32 ||
            attempt == 7) {
          rethrow;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
  });
  Future<File> file(String relative, [String text = 'photo']) async {
    final result = File(p.join(root, relative));
    await result.parent.create(recursive: true);
    return result.writeAsString(text);
  }

  Future<void> pair(String name, {bool realJpg = false}) async {
    final jpg = await file('$name.jpg');
    if (realJpg) await File('test/fixtures/preview.jpg').copy(jpg.path);
    await file('$name.NEF', 'RAW:$name');
  }

  Future<CullingSession> ready() async {
    await pair('A');
    await pair('B');
    final state = await scanCullingFolder(root, CancellationToken());
    state.decisions[state.plan.items[0].jpg.path] = PickDecision.keep;
    state.decisions[state.plan.items[1].jpg.path] = PickDecision.reject;
    return state;
  }

  Future<CullingStore> store() async {
    final value = await CullingStore.open(root);
    addTearDown(value.close);
    return value;
  }

  test(
    'one mixed folder matches by parent first and by unique name second',
    () async {
      await pair('第一天/DSC_0001');
      await pair('第二天/DSC_0001');
      await file('照片/DSC_0002.JPG');
      await file('原片/dsc_0002.nef');
      await file('.hidden/hidden.jpg');
      await file('.hidden/hidden.NEF');
      await file('RAW转图片/JPG_90/converted.jpg');
      final state = await scanCullingFolder(root, CancellationToken());
      expect(state.plan.items.length, 3);
      expect(state.plan.items.every((i) => i.raw != null), isTrue);
      expect(
        state.plan.items
            .where((i) => i.jpg.name == 'DSC_0001.jpg')
            .every((i) => p.dirname(i.raw!.path) == p.dirname(i.jpg.path)),
        isTrue,
      );
      expect(state.processed, 0);
    },
  );

  test(
    'unresolved duplicate RAW blocks sorting; explicit JPG-only leaves candidates in place',
    () async {
      await file('A.jpg');
      await file('first/A.NEF');
      await file('second/A.NEF');
      final state = await scanCullingFolder(root, CancellationToken());
      state.decisions[state.plan.items.single.jpg.path] = PickDecision.keep;
      final value = await store();
      await expectLater(
        CullingOrganizer().organize(state, value, CancellationToken()),
        throwsFormatException,
      );
      state.skippedRaw.add(state.plan.items.single.jpg.path);
      await CullingOrganizer().organize(state, value, CancellationToken());
      expect(await File(p.join(root, 'JPG/A.jpg')).exists(), isTrue);
      expect(await File(p.join(root, 'first/A.NEF')).exists(), isTrue);
      expect(await File(p.join(root, 'second/A.NEF')).exists(), isTrue);
    },
  );

  test(
    'organizing moves originals into exactly three media folders without copies or content changes',
    () async {
      final state = await ready();
      final before = <String, (String, DateTime)>{};
      for (final move in state.moves) {
        before[move.source.path] = (
          await hashFile(File(move.source.path), CancellationToken()),
          (await File(move.source.path).stat()).modified,
        );
      }
      final value = await store();
      await CullingOrganizer().organize(state, value, CancellationToken());
      expect(state.finished, isTrue);
      expect(
        await File(p.join(root, '$pickedRawFolder/A.NEF')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(root, '$rejectedRawFolder/B.NEF')).exists(),
        isTrue,
      );
      expect(await File(p.join(root, 'JPG/A.jpg')).exists(), isTrue);
      expect(await File(p.join(root, 'JPG/B.jpg')).exists(), isTrue);
      for (final move in state.moves) {
        final target = File(p.join(root, move.destination));
        expect(
          await hashFile(target, CancellationToken()),
          before[move.source.path]!.$1,
        );
        expect((await target.stat()).modified, before[move.source.path]!.$2);
        expect(await File(move.source.path).exists(), isFalse);
      }
      expect(
        (await directory.list().toList())
            .whereType<Directory>()
            .map((d) => p.basename(d.path))
            .where((d) => !d.startsWith('.'))
            .toSet(),
        {pickedRawFolder, rejectedRawFolder, 'JPG'},
      );
    },
  );

  test(
    'organizing ready photos leaves exceptions and undecided photos for a later pass',
    () async {
      await pair('A');
      await file('B.jpg');
      await file(p.join('one', 'B.NEF'));
      await file(p.join('two', 'B.NEF'));
      await pair('C');
      final first = CullingController();
      addTearDown(first.dispose);
      await first.openSource(root);
      first.decide(PickDecision.keep);
      first.decide(PickDecision.keep);
      await first.organize();
      expect(first.error, isNull);
      expect(first.session!.organizedCount, 1);
      expect(first.filter, '待整理');
      expect(first.current!.jpg.name, 'B.jpg');
      expect(first.canDecide, isTrue);
      expect(
        await File(p.join(root, pickedRawFolder, 'A.NEF')).exists(),
        isTrue,
      );
      expect(await File(p.join(root, 'B.jpg')).exists(), isTrue);
      expect(await File(p.join(root, 'C.NEF')).exists(), isTrue);
      expect(await first.prepareToClose(), isTrue);

      final reopened = CullingController();
      addTearDown(reopened.dispose);
      await reopened.openSource(root);
      expect(reopened.error, isNull);
      expect(reopened.session!.organizedCount, 1);
      reopened.select(0);
      expect(reopened.canDecide, isFalse);
      reopened.select(1);
      reopened.chooseRaw(p.join(root, 'one', 'B.NEF'));
      reopened.select(2);
      reopened.decide(PickDecision.reject);
      await reopened.organize();
      expect(reopened.error, isNull);
      expect(reopened.session!.organizedCount, 3);
      expect(
        await File(p.join(root, rejectedRawFolder, 'C.NEF')).exists(),
        isTrue,
      );
      expect(await File(p.join(root, 'two', 'B.NEF')).exists(), isTrue);
      await reopened.revertOrganization();
      expect(reopened.error, isNull);
      expect(reopened.session!.organizedCount, 0);
      expect(reopened.session!.decisions.length, 3);
      for (final name in ['A.jpg', 'A.NEF', 'B.jpg', 'C.jpg', 'C.NEF']) {
        expect(await File(p.join(root, name)).exists(), isTrue);
      }
      expect(await File(p.join(root, 'one', 'B.NEF')).exists(), isTrue);
      expect(await reopened.prepareToClose(), isTrue);
    },
  );

  test(
    'a shared RAW waits for the whole group and a later keep takes precedence',
    () async {
      await file(p.join('first', 'A.jpg'));
      await file(p.join('second', 'A.jpg'));
      await file('A.NEF');
      await pair('B');
      final state = await scanCullingFolder(root, CancellationToken());
      final value = await store();
      final organizer = CullingOrganizer();
      final group = state.plan.items
          .where((item) => item.jpg.name == 'A.jpg')
          .toList();
      final other = state.plan.items.singleWhere(
        (item) => item.jpg.name == 'B.jpg',
      );
      state.decisions[group.first.jpg.path] = PickDecision.reject;
      state.decisions[other.jpg.path] = PickDecision.keep;
      expect(state.readyPaths, {other.jpg.path});
      await organizer.organize(state, value, CancellationToken());
      expect(await File(p.join(root, 'A.NEF')).exists(), isTrue);
      expect(await File(group.first.jpg.path).exists(), isTrue);
      state.decisions[group.last.jpg.path] = PickDecision.keep;
      await organizer.organize(state, value, CancellationToken());
      expect(state.organizedCount, 3);
      expect(
        await File(p.join(root, pickedRawFolder, 'A.NEF')).exists(),
        isTrue,
      );
      expect(
        await File(p.join(root, rejectedRawFolder, 'A.NEF')).exists(),
        isFalse,
      );
    },
  );

  test(
    'partial scope is recovered from backup after an interrupted move',
    () async {
      final state = await ready();
      final organizer = CullingOrganizer();
      final value = await store();
      final photo = state.plan.items.last.jpg;
      state.decisions.remove(photo.path);
      final token = CancellationToken();
      await expectLater(
        organizer.organize(
          state,
          value,
          token,
          onProgress: (done, total, file) {
            if (done == 1) token.cancelled = true;
          },
        ),
        throwsA(isA<TaskCancelled>()),
      );
      await value.stateFile.writeAsString('{broken');
      final reopened = (await value.load())!;
      await organizer.recover(reopened, value, CancellationToken());
      expect(reopened.continuingOrganization, isTrue);
      expect(reopened.moved.length, 1);
      await organizer.organize(reopened, value, CancellationToken());
      expect(reopened.organizedCount, 1);
      expect(await File(photo.path).exists(), isTrue);
    },
  );

  test(
    'a RAW shared by conflicting JPG votes is kept when any JPG is kept',
    () async {
      await file('first/A.jpg');
      await file('second/A.jpg');
      await file('A.NEF');
      final state = await scanCullingFolder(root, CancellationToken());
      state.decisions[state.plan.items.first.jpg.path] = PickDecision.keep;
      state.decisions[state.plan.items.last.jpg.path] = PickDecision.reject;
      expect(
        state.moves.where((m) => m.source.path.endsWith('.NEF')).length,
        1,
      );
      await CullingOrganizer().organize(
        state,
        await store(),
        CancellationToken(),
      );
      expect(
        await File(p.join(root, '$pickedRawFolder/A.NEF')).exists(),
        isTrue,
      );
      expect(await File(p.join(root, 'JPG/first/A.jpg')).exists(), isTrue);
      expect(await File(p.join(root, 'JPG/second/A.jpg')).exists(), isTrue);
    },
  );

  test(
    'a mixed folder lets an independent RAW be decided in a later batch',
    () async {
      await pair('A');
      await file('missing.jpg');
      await file('orphan.NEF');
      await file('notes.txt', 'leave alone');
      final state = await scanCullingFolder(root, CancellationToken());
      final orphan = state.plan.items.singleWhere(state.isRawEntry);
      for (final item in state.plan.items.where((i) => i != orphan)) {
        state.decisions[item.jpg.path] = PickDecision.reject;
      }
      expect(state.missing, 1);
      expect(orphan.jpg.name, 'orphan.NEF');
      expect(state.unmatchedRaw, isEmpty);
      final organizer = CullingOrganizer(), value = await store();
      await organizer.organize(state, value, CancellationToken());
      expect(await File(p.join(root, 'orphan.NEF')).exists(), isTrue);
      expect(await File(p.join(root, 'JPG/missing.jpg')).exists(), isTrue);
      state.decisions[orphan.jpg.path] = PickDecision.keep;
      await organizer.organize(state, value, CancellationToken());
      expect(await File(p.join(root, 'orphan.NEF')).exists(), isFalse);
      expect(
        await File(p.join(root, '$pickedRawFolder/orphan.NEF')).exists(),
        isTrue,
      );
      expect(await File(p.join(root, 'JPG/orphan.NEF')).exists(), isFalse);
      expect(
        await File(p.join(root, 'notes.txt')).readAsString(),
        'leave alone',
      );
    },
  );

  test(
    'an occupied target prevents all new moves and is never overwritten',
    () async {
      final state = await ready();
      await file('$rejectedRawFolder/B.NEF', 'existing file');
      await expectLater(
        CullingOrganizer().organize(state, await store(), CancellationToken()),
        throwsA(isA<FileSystemException>()),
      );
      expect(state.started, isFalse);
      for (final move in state.moves) {
        expect(await File(move.source.path).exists(), isTrue);
      }
      expect(
        await File(p.join(root, '$rejectedRawFolder/B.NEF')).readAsString(),
        'existing file',
      );
    },
  );

  test(
    'reopening a legacy sort adds independent RAWs to the waiting photos',
    () async {
      await pair('A');
      final independent = await file('B.NEF');
      final legacy = await scanCullingFolder(root, CancellationToken());
      legacy.plan = MatchPlan(
        jpgRoot: legacy.root,
        rawRoot: legacy.root,
        items: legacy.plan.items
            .where((item) => !legacy.isRawEntry(item))
            .toList(),
        rawCount: legacy.raws.length,
      );
      final jpgPath = legacy.plan.items.single.jpg.path;
      legacy.decisions[jpgPath] = PickDecision.keep;
      final value = await CullingStore.open(root);
      await CullingOrganizer().organize(legacy, value, CancellationToken());
      legacy.organizationScope = null;
      await value.save(legacy);
      await value.close();
      final controller = CullingController();
      try {
        await controller.openSource(root);
        final reopened = controller.session!;
        expect(reopened.organizedCount, 1);
        expect(reopened.waitingCount, 1);
        expect(reopened.organizationScope, {jpgPath});
        expect(
          reopened.pathFor(reopened.plan.items.first.jpg),
          p.join(root, allJpgFolder, 'A.jpg'),
        );
        expect(reopened.plan.items.last.jpg.path, independent.path);
        expect(reopened.isLocked(reopened.plan.items.last), isFalse);
      } finally {
        await controller.prepareToClose();
        controller.dispose();
      }
    },
  );

  test('source changes before sorting prevent all media moves', () async {
    final state = await ready();
    await File(p.join(root, 'B.jpg')).writeAsString('changed JPG content');
    await expectLater(
      CullingOrganizer().organize(state, await store(), CancellationToken()),
      throwsA(isA<FileSystemException>()),
    );
    expect(state.moved, isEmpty);
    expect(await File(p.join(root, 'A.NEF')).exists(), isTrue);
  });

  test('target symlink cannot move photos outside the source', () async {
    if (Platform.isWindows) return;
    final state = await ready();
    final outside = await Directory(p.join(root, 'outside')).create();
    await Link(p.join(root, pickedRawFolder)).create(outside.path);
    await expectLater(
      CullingOrganizer().organize(state, await store(), CancellationToken()),
      throwsA(isA<FileSystemException>()),
    );
    expect(await outside.list().isEmpty, isTrue);
    expect(await File(p.join(root, 'A.NEF')).exists(), isTrue);
  });

  test(
    'cancelled sorting resumes from the same records and preserves preview paths',
    () async {
      final state = await ready(),
          value = await CullingStore.open(root),
          token = CancellationToken();
      await expectLater(
        CullingOrganizer().organize(
          state,
          value,
          token,
          onProgress: (done, _, _) {
            if (done == 1) token.cancelled = true;
          },
        ),
        throwsA(isA<TaskCancelled>()),
      );
      expect(state.moved.length, 1);
      await value.close();
      final resumedStore = await store(),
          resumed = (await resumedStore.load())!;
      await CullingOrganizer().recover(
        resumed,
        resumedStore,
        CancellationToken(),
      );
      expect(resumed.moved.length, 1);
      expect(await File(resumed.pathFor(resumed.raws.first)).exists(), isTrue);
      await CullingOrganizer().organize(
        resumed,
        resumedStore,
        CancellationToken(),
      );
      expect(resumed.finished, isTrue);
      expect(resumed.moved.length, 4);
      expect(await Directory(p.join(root, 'JPG/JPG')).exists(), isFalse);
    },
  );

  test(
    'a crash between rename and moved event is recovered using the prepared checksum',
    () async {
      final state = await ready(), value = await store();
      state.started = true;
      await value.save(state);
      final move = state.moves.first;
      final receipt = CullMove(
        move.source,
        move.destination,
        sha256: await hashFile(File(move.source.path), CancellationToken()),
      );
      await value.append('prepared', receipt);
      final target = File(p.join(root, move.destination));
      await target.parent.create(recursive: true);
      commitWithoutReplacing(move.source.path, target.path);
      final recovered = (await value.load())!;
      await CullingOrganizer().recover(recovered, value, CancellationToken());
      expect(recovered.moved.keys, [move.source.path]);
      await CullingOrganizer().organize(recovered, value, CancellationToken());
      expect(recovered.finished, isTrue);
    },
  );

  test(
    'invalid journal destinations and changed moved files block recovery',
    () async {
      final state = await ready(), value = await store();
      state.started = true;
      await value.save(state);
      await value.append(
        'prepared',
        CullMove(state.moves.first.source, '../escape.NEF', sha256: 'a' * 64),
      );
      await expectLater(
        CullingOrganizer().recover(state, value, CancellationToken()),
        throwsFormatException,
      );
      expect(await File(p.join(root, 'A.NEF')).exists(), isTrue);
    },
  );

  test(
    'finished sessions reopen with moved JPG and RAW paths and no nested output folders',
    () async {
      final state = await ready(), value = await store();
      await CullingOrganizer().organize(state, value, CancellationToken());
      final reopened = (await value.load())!;
      await CullingOrganizer().recover(reopened, value, CancellationToken());
      expect(reopened.finished, isTrue);
      expect(
        await File(reopened.pathFor(reopened.plan.items.first.jpg)).exists(),
        isTrue,
      );
      expect(
        await File(reopened.pathFor(reopened.raws.first)).exists(),
        isTrue,
      );
      await CullingOrganizer().organize(reopened, value, CancellationToken());
      expect(await Directory(p.join(root, 'JPG/JPG')).exists(), isFalse);
    },
  );

  test(
    'per-folder lock prevents two instances from changing the same session',
    () async {
      await store();
      await expectLater(
        CullingStore.open(root),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test(
    'missing volume reports unsaved edits and reconnect saves marks',
    () async {
      await pair('A');
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      final offline = await directory.rename('$root-offline');
      try {
        c.decide(PickDecision.keep);
        for (var i = 0; i < 100 && c.error == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(c.error, contains('未保存'));
        expect(c.kept, 1);
        expect(await directory.exists(), isFalse);
      } finally {
        await offline.rename(root);
      }
      expect(await c.prepareToClose(), isTrue);
      final reopened = CullingController();
      addTearDown(reopened.dispose);
      await reopened.openSource(root);
      expect(reopened.kept, 1);
    },
  );

  test(
    'decisions auto-advance, undo, and survive closing and reopening',
    () async {
      await pair('A');
      await pair('B');
      final controller = CullingController();
      await controller.openSource(root);
      expect(controller.canSort, isFalse);
      controller.decide(PickDecision.keep);
      expect(controller.session!.index, 1);
      controller.decide(PickDecision.reject);
      expect(controller.canSort, isTrue);
      controller.undo();
      expect(controller.canSort, isTrue);
      expect(controller.session!.processed, 1);
      expect(await controller.prepareToClose(), isTrue);
      controller.dispose();
      final reopened = CullingController();
      addTearDown(reopened.dispose);
      await reopened.openSource(root);
      expect(reopened.session!.count(PickDecision.keep), 1);
      expect(reopened.session!.processed, 1);
      reopened.decide(PickDecision.reject);
      await reopened.organize();
      expect(reopened.error, isNull);
      expect(reopened.session!.finished, isTrue);
      expect(reopened.canDecide, isFalse);
      await reopened.prepareToClose();
    },
  );

  test(
    'incremental saves replay marks, resets and position after interruption',
    () async {
      final state = await ready();
      state.decisions.clear();
      final value = await store();
      await value.save(state);
      final base = await value.stateFile.readAsString();
      await value.saveEdits(0, {0: PickDecision.reject, 1: PickDecision.keep});
      await value.saveEdits(1, {0: null});
      expect(await value.stateFile.readAsString(), base);
      final edits = File(p.join(value.directory.path, '选片变更.jsonl'));
      await edits.writeAsString('{"interrupted":', mode: FileMode.append);
      final loaded = (await value.load())!;
      expect(loaded.index, 1);
      expect(loaded.decisions, {
        state.plan.items[1].jpg.path: PickDecision.keep,
      });
      await value.save(loaded);
      expect(await edits.exists(), isFalse);
      expect((await value.load())!.decisions, loaded.decisions);
      await value.stateFile.writeAsString('{damaged');
      expect((await value.load())!.decisions, loaded.decisions);
    },
  );

  for (final change in ['late RAW', 'different RAW', 'different JPG']) {
    test('refresh requires a new decision for $change', () async {
      final jpg = await file('A.jpg', 'AAAA');
      final date = DateTime(2023);
      await jpg.setLastModified(date);
      if (change != 'late RAW') {
        await (await file('A.NEF', 'AAAA')).setLastModified(date);
      }
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.reject);
      await (await file(
        change == 'different JPG' ? 'A.jpg' : 'A.NEF',
        'BBBB',
      )).setLastModified(date);
      await c.rescan();
      expect(c.error, isNull);
      expect(c.session!.processed, 0);
      expect(c.canSort, isFalse);
      expect(await jpg.exists(), isTrue);
    });
  }

  test(
    'same-size same-date replacement blocks the entire move before commit',
    () async {
      await pair('A');
      final jpg = await file('B.jpg', 'aaaa');
      await jpg.setLastModified(DateTime(2023));
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.keep);
      c.decide(PickDecision.reject);
      await jpg.writeAsString('bbbb');
      await jpg.setLastModified(DateTime(2023));
      await c.organize();
      expect(c.error, isNotNull);
      expect(await File(p.join(root, 'A.NEF')).exists(), isTrue);
      expect(c.session!.moved, isEmpty);
    },
  );

  test(
    'refresh pending photo after first batch preserves completed moves',
    () async {
      await pair('A');
      await pair('B');
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.keep);
      await c.organize();
      c.decide(PickDecision.reject);
      await file('B.jpg', 'new content');
      await c.rescan();
      expect(c.error, isNull);
      expect(c.session!.processed, 1);
      expect(c.current!.jpg.name, 'B.jpg');
      c.decide(PickDecision.keep);
      await c.organize();
      expect(c.error, isNull);
      expect(c.session!.organizedCount, 2);
      await c.revertOrganization();
      expect(c.error, isNull);
      expect(await File(p.join(root, 'B.jpg')).readAsString(), 'new content');
    },
  );

  for (final missing in [false, true]) {
    test(
      'reopen isolates a ${missing ? "missing" : "modified"} moved file',
      () async {
        await pair('A');
        await pair('B');
        final first = CullingController();
        await first.openSource(root);
        first.decide(PickDecision.keep);
        await first.organize();
        await first.prepareToClose();
        first.dispose();
        final target = File(p.join(root, allJpgFolder, 'A.jpg'));
        if (missing) {
          await target.rename(p.join(root, '.relocated'));
        } else {
          await target.writeAsString('edited');
        }
        final c = CullingController();
        addTearDown(c.dispose);
        await c.openSource(root);
        expect(c.session, isNotNull, reason: c.error);
        expect(c.canRevert, isFalse);
        c.select(1);
        expect(c.canDecide, isTrue);
      },
    );
  }
  test(
    'missing original can only be restored from an identical copy',
    () async {
      await pair('A');
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.keep);
      await c.organize();
      final path = p.join(root, 'A.NEF');
      final target = File(p.join(root, pickedRawFolder, 'A.NEF'));
      final original = await target.rename(p.join(root, '.original'));
      await c.rescan();
      expect(c.session!.problems[path], '文件缺失');
      await c.locate(path, await file('.wrong', 'incorrect'));
      expect(c.error, contains('不一致'));
      expect(await target.exists(), isFalse);
      await c.locate(path, original);
      expect(c.error, isNull);
      expect(await original.exists(), isTrue);
      expect(await target.readAsString(), 'RAW:A');
      expect(c.session!.problems, isEmpty);
      expect(c.canRevert, isTrue);
      await c.revertOrganization();
      expect(c.error, isNull);
      expect(await File(path).readAsString(), 'RAW:A');
    },
  );

  test(
    'confirmed external edits allow pending batch and still prevent undo',
    () async {
      await pair('A');
      await pair('B');
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.keep);
      await c.organize();
      final target = await file('JPG/A.jpg', 'modified outside');
      await c.rescan();
      c.decide(PickDecision.keep);
      expect(c.canSort, isFalse);
      await c.acceptChange(p.join(root, 'A.jpg'));
      expect(c.canSort, isTrue);
      await c.organize();
      expect(c.error, isNull);
      expect(c.session!.organizedCount, 2);
      expect(c.canRevert, isFalse);
      expect(await target.readAsString(), 'modified outside');
      await target.writeAsString('edited again');
      await c.rescan();
      expect(c.session!.acceptedEdits, isEmpty);
    },
  );

  test(
    'local backup recovers missing source metadata and requires review',
    () async {
      await pair('A');
      await pair('B');
      final preferences = File(p.join(root, '.local', 'last.json'));
      final first = CullingController(preferences: preferences);
      await first.openSource(root);
      first.decide(PickDecision.keep);
      await first.organize();
      first.decide(PickDecision.reject);
      expect(await first.prepareToClose(), isTrue);
      first.dispose();
      await Directory(p.join(root, '.拾片选片')).rename(p.join(root, '.lost'));
      final c = CullingController(preferences: preferences);
      addTearDown(c.dispose);
      await c.initialize();
      expect(c.error, isNull);
      expect(c.restoredLocal, isTrue);
      expect(c.session!.organizedCount, 1);
      expect(c.session!.processed, 2);
      expect(c.canSort, isFalse);
      c.decide(PickDecision.reject);
      expect(c.canSort, isTrue);
      await c.organize();
      expect(c.error, isNull);
      expect(c.session!.organizedCount, 2);
      await c.prepareToClose();
    },
  );
  test(
    'reopen avoids reading verified moved contents and detects subsequent changes',
    () async {
      if (!Platform.isMacOS) return;
      for (var i = 0; i < 50; i++) {
        await pair('sample$i');
      }
      final state = await scanCullingFolder(root, CancellationToken());
      for (final item in state.plan.items) {
        state.decisions[item.jpg.path] = PickDecision.keep;
      }
      final value = await store();
      final organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      final reopened = (await value.load())!;
      await organizer.recover(reopened, value, CancellationToken());
      expect(reopened.verifiedByMetadata, 100);
      final jpg = File(p.join(root, allJpgFolder, 'sample1.jpg'));
      final original = await jpg.lastModified();
      await Future<void>.delayed(const Duration(milliseconds: 15));
      await jpg.writeAsString('other');
      await jpg.setLastModified(original);
      await organizer.recover(reopened, value, CancellationToken());
      expect(reopened.problems.keys, [p.join(root, 'sample1.jpg')]);
      expect(reopened.verifiedByMetadata, 99);
    },
  );

  testWidgets(
    'project health exposes older marks and clear shortcut at minimum size',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = CullingController();
      await tester.runAsync(() async {
        await pair('A', realJpg: true);
        final state = await scanCullingFolder(root, CancellationToken());
        state.decisions[state.plan.items.single.jpg.path] = PickDecision.keep;
        state.digests.clear();
        state.verifiedChanges.clear();
        final old = await CullingStore.open(root);
        await old.save(state);
        await old.close();
        await c.openSource(root);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: Palette.theme,
          home: CullingHome(controller: c),
        ),
      );
      await tester.pumpAndSettle();
      expect(c.kept, 1);
      expect(c.canSort, isFalse);
      await tester.tap(find.text('项目检查'));
      await tester.pumpAndSettle();
      expect(find.textContaining('旧版或备份标记'), findsOneWidget);
      await tester.tap(find.textContaining('旧版或备份标记'));
      await tester.pump();
      // Finish the real file write before advancing the widget's fake clock.
      await tester.runAsync(c.saveNow);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.keyU);
        await c.saveNow();
      });
      await tester.pumpAndSettle();
      expect(c.kept, 0);
      expect(c.session!.review, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(c.prepareToClose);
      c.dispose();
    },
  );
  test('backup write failure keeps source mark usable', () async {
    await pair('A');
    final prefs = File(p.join(root, '.app', 'last.json'));
    await file('.app/.selection-backups', 'occupied');
    final c = CullingController(preferences: prefs);
    await c.openSource(root);
    expect(c.backupFailed, isTrue);
    c.decide(PickDecision.keep);
    expect(await c.prepareToClose(), isTrue);
    c.dispose();
    final reopened = CullingController();
    addTearDown(reopened.dispose);
    await reopened.openSource(root);
    expect(reopened.kept, 1);
  });
  test(
    'scan after sorting appends new pairs once and retains undo history',
    () async {
      await pair('A');
      final c = CullingController();
      addTearDown(c.dispose);
      await c.openSource(root);
      c.decide(PickDecision.keep);
      await c.organize();
      expect(c.error, isNull);
      final reused = await file('A.jpg', 'new image');
      await c.rescan();
      expect(c.error, contains('原路径被占用'));
      expect(c.session!.organizedCount, 1);
      await reused.rename(p.join(root, 'B.jpg'));
      await file('B.NEF');
      await file('C.NEF');
      await c.rescan();
      expect(c.error, isNull);
      expect(c.filter, '待整理');
      expect(c.visible, [1, 2]);
      expect(c.current!.jpg.name, 'B.jpg');
      expect(c.kept, 1);
      c.decide(PickDecision.reject);
      await c.rescan();
      expect(c.session!.plan.items.length, 3);
      expect(c.current!.jpg.name, 'C.NEF');
      c.decide(PickDecision.keep);
      await c.organize();
      expect(c.error, isNull);
      expect(c.session!.organizedCount, 3);
      expect(await c.prepareToClose(), isTrue);
      final reopened = CullingController();
      addTearDown(reopened.dispose);
      await reopened.openSource(root);
      expect(reopened.kept, 2);
      await reopened.revertOrganization();
      expect(reopened.error, isNull);
      for (final name in ['A.jpg', 'A.NEF', 'B.jpg', 'B.NEF', 'C.NEF']) {
        expect(await File(p.join(root, name)).exists(), isTrue);
      }
      expect(await reopened.prepareToClose(), isTrue);
    },
  );

  test(
    'rescan preserves unchanged decisions and makes new or changed JPGs undecided',
    () async {
      await pair('A');
      final controller = CullingController();
      addTearDown(controller.dispose);
      await controller.openSource(root);
      controller.decide(PickDecision.keep);
      await pair('B');
      await controller.rescan();
      expect(controller.session!.processed, 1);
      expect(controller.canSort, isTrue);
      await File(p.join(root, 'A.jpg')).writeAsString('changed photo');
      await controller.rescan();
      expect(controller.session!.processed, 0);
      await controller.prepareToClose();
    },
  );

  testWidgets(
    'partial preview lists deferred photos and an issue reveals the right photo through a filter',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = CullingController(autoAdvance: false);
      await tester.runAsync(() async {
        await pair('A', realJpg: true);
        final jpg = await file('B.jpg');
        await File('test/fixtures/preview.jpg').copy(jpg.path);
        await file(p.join('one', 'B.NEF'));
        await file(p.join('two', 'B.NEF'));
        await controller.openSource(root);
        controller.decide(PickDecision.keep);
        controller.setFilter('保留');
        await controller.saveNow();
      });
      await tester.pumpWidget(
        MaterialApp(
          home: CullingHome(controller: controller),
          theme: Palette.theme,
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithText(FilledButton, '整理文件'));
      await tester.pumpAndSettle();
      expect(find.text('本次整理 1 张，另有 1 张留待处理。'), findsOneWidget);
      expect(
        find.textContaining('→ ${p.join(allJpgFolder, 'A.jpg')}'),
        findsOneWidget,
      );
      expect(
        find.textContaining('→ ${p.join(allJpgFolder, 'B.jpg')}'),
        findsNothing,
      );
      await tester.tap(find.widgetWithText(TextButton, '返回'));
      await tester.pumpAndSettle();

      await tester.runAsync(() => tester.tap(find.text('匹配异常')));
      await tester.pumpAndSettle();
      expect(find.text('有多个 RAW，前往确认'), findsOneWidget);
      await tester.runAsync(
        () => tester.tap(find.widgetWithText(ListTile, 'B.jpg')),
      );
      await tester.pump();
      await tester.runAsync(controller.saveNow);
      await tester.pumpAndSettle();
      expect(controller.filter, '全部');
      expect(controller.current!.jpg.name, 'B.jpg');
      expect(find.byType(DropdownButton<String>), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      PaintingBinding.instance.imageCache.clear();
      PaintingBinding.instance.imageCache.clearLiveImages();
      final closed = await tester.runAsync(controller.prepareToClose);
      expect(closed, isTrue, reason: controller.error);
      controller.dispose();
    },
  );

  test(
    'completed state uses a valid backup when its last JSON write is damaged',
    () async {
      final state = await ready(), value = await store();
      await value.save(state);
      state.index = 1;
      await value.save(state);
      await value.stateFile.writeAsString('{bad JSON');
      expect((await value.load())!.processed, 2);
    },
  );

  test(
    'interrupted sort can recover from a backup preceding its started checkpoint',
    () async {
      final state = await ready(), value = await store();
      await value.save(state);
      final token = CancellationToken();
      await expectLater(
        CullingOrganizer().organize(
          state,
          value,
          token,
          onProgress: (done, _, _) {
            if (done == 1) token.cancelled = true;
          },
        ),
        throwsA(isA<TaskCancelled>()),
      );
      await value.stateFile.writeAsString('{interrupted');
      final recovered = (await value.load())!;
      expect(recovered.started, isFalse);
      await CullingOrganizer().recover(recovered, value, CancellationToken());
      expect(recovered.moved.length, 1);
      await CullingOrganizer().organize(recovered, value, CancellationToken());
      expect(recovered.finished, isTrue);
    },
  );

  test(
    'last source and decisions restore automatically on application initialization',
    () async {
      await pair('A');
      final preference = File(p.join(root, 'app-preferences.json'));
      final first = CullingController(preferences: preference);
      await first.openSource(root);
      first.decide(PickDecision.keep);
      expect(await first.prepareToClose(), isTrue);
      first.dispose();
      final second = CullingController(preferences: preference);
      addTearDown(second.dispose);
      await second.initialize();
      expect(second.error, isNull);
      expect(second.session!.root, root);
      expect(second.session!.count(PickDecision.keep), 1);
      await second.prepareToClose();
    },
  );

  test(
    'older selection snapshots load with the original paired-photo behavior',
    () async {
      final state = await ready();
      final json = state.toJson()
        ..remove('rawOnly')
        ..remove('undoing')
        ..remove('batchId');
      final restored = CullingSession.fromJson(json, root);
      expect(restored.rawOnly, isFalse);
      expect(restored.undoing, isFalse);
      await CullingOrganizer().organize(
        restored,
        await store(),
        CancellationToken(),
      );
      expect(restored.finished, isTrue);
    },
  );

  testWidgets(
    'organize previews destinations and undo restores files through the home screen',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = CullingController();
      final settings = UserSettingsController();
      final opened = <String>[];
      await tester.runAsync(() async {
        await pair('A', realJpg: true);
        await controller.openSource(root);
        controller.decide(PickDecision.keep);
      });
      Future<void> click(Finder button, {bool operation = false}) async {
        // The controller can finish its file operation before its final save
        // enables the page's buttons again.
        for (
          var i = 0;
          tester.widget<ButtonStyleButton>(button).onPressed == null &&
              i < 1000;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 5)),
          );
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(tester.widget<ButtonStyleButton>(button).onPressed, isNotNull);
        var started = false, completed = false;
        void changed() {
          if (controller.busy) started = true;
          if (started && !controller.busy) completed = true;
        }

        if (operation) controller.addListener(changed);
        try {
          await tester.runAsync(() => tester.tap(button));
          for (var i = 0; operation && !completed && i < 1000; i++) {
            await tester.runAsync(
              () => Future<void>.delayed(const Duration(milliseconds: 5)),
            );
            await tester.pump(const Duration(milliseconds: 10));
          }
          if (operation) {
            expect(completed, isTrue, reason: '整理操作未结束：${controller.error}');
          }
        } finally {
          if (operation) controller.removeListener(changed);
        }
        await tester.pumpAndSettle();
      }

      await tester.pumpWidget(
        UserSettingsScope(
          controller: settings,
          child: MaterialApp(
            theme: Palette.theme,
            home: CullingHome(
              controller: controller,
              onOpenFolder: (path) async {
                opened.add(path);
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await click(find.widgetWithText(FilledButton, '整理文件'));
      expect(find.textContaining('已选 RAW · 1 个文件'), findsOneWidget);
      expect(find.textContaining('JPG · 1 个文件'), findsOneWidget);
      expect(
        find.textContaining('→ ${p.join(pickedRawFolder, 'A.NEF')}'),
        findsOneWidget,
      );
      expect(
        await tester.runAsync(() => File(p.join(root, 'A.NEF')).exists()),
        isTrue,
      );
      await click(find.widgetWithText(FilledButton, '开始整理'), operation: true);
      expect(controller.error, isNull);
      expect(controller.session!.finished, isTrue);
      expect(opened, isEmpty);
      await click(find.widgetWithText(TextButton, '撤回本次整理'), operation: true);
      expect(find.text('将 2 个文件移回以下原位置。'), findsOneWidget);
      await click(find.widgetWithText(FilledButton, '确认撤回'), operation: true);
      expect(controller.error, isNull);
      expect(controller.canDecide, isTrue);
      expect(
        await tester.runAsync(() => File(p.join(root, 'A.NEF')).exists()),
        isTrue,
      );
      expect(
        await tester.runAsync(() => File(p.join(root, 'A.jpg')).exists()),
        isTrue,
      );
      await settings.save(const UserPreferences(openSelectedFolder: true));
      await tester.pump();
      await click(find.widgetWithText(FilledButton, '整理文件'));
      await click(find.widgetWithText(FilledButton, '开始整理'), operation: true);
      for (var i = 0; opened.isEmpty && i < 150; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(opened, [p.join(root, pickedRawFolder)]);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.prepareToClose);
      controller.dispose();
      settings.dispose();
    },
  );

  test(
    'RAW-only selection organizes every RAW once and can undo without changing it',
    () async {
      await file('A.NEF', 'first RAW');
      await file('A.ARW', 'another format');
      await file(p.join('day2', 'A.DNG'), 'nested RAW');
      final state = await scanCullingFolder(root, CancellationToken());
      expect(state.rawOnly, isTrue);
      expect(state.plan.items.length, 3);
      expect(state.unmatchedRaw, isEmpty);
      expect(state.missing, 0);
      expect(state.conflicts, 0);
      for (var i = 0; i < state.plan.items.length; i++) {
        state.decisions[state.plan.items[i].jpg.path] = i == 0
            ? PickDecision.keep
            : PickDecision.reject;
      }
      final original = {
        for (final raw in state.raws)
          raw.path: await hashFile(File(raw.path), CancellationToken()),
      };
      final value = await store();
      final organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      expect(state.moves.length, 3);
      expect(await Directory(p.join(root, allJpgFolder)).exists(), isFalse);
      final reopened = (await value.load())!;
      expect(reopened.rawOnly, isTrue);
      await organizer.recover(reopened, value, CancellationToken());
      await organizer.undo(reopened, value, CancellationToken());
      expect(reopened.started, isFalse);
      for (final raw in reopened.raws) {
        expect(
          await hashFile(File(raw.path), CancellationToken()),
          original[raw.path],
        );
      }
    },
  );

  test(
    'RAW-only decisions restore on restart and rescan keeps their batch history',
    () async {
      await file('A.DNG');
      final controller = CullingController();
      await controller.openSource(root);
      controller.decide(PickDecision.keep);
      await controller.organize();
      await controller.revertOrganization();
      expect(controller.error, isNull);
      expect(controller.canDecide, isTrue);
      await controller.rescan();
      await controller.organize();
      expect(controller.error, isNull);
      await controller.prepareToClose();
      controller.dispose();
      final reopened = CullingController();
      addTearDown(reopened.dispose);
      await reopened.openSource(root);
      expect(reopened.error, isNull);
      expect(reopened.session!.rawOnly, isTrue);
      expect(reopened.session!.count(PickDecision.keep), 1);
      expect(reopened.canRevert, isTrue);
      await reopened.prepareToClose();
    },
  );

  test(
    'repeated organize and undo rounds ignore earlier journal records',
    () async {
      final state = await ready(),
          value = await store(),
          organizer = CullingOrganizer();
      final before = {
        for (final move in state.moves)
          move.source.path: (
            await hashFile(File(move.source.path), CancellationToken()),
            (await File(move.source.path).stat()).modified,
          ),
      };
      for (var round = 0; round < 2; round++) {
        await organizer.organize(state, value, CancellationToken());
        await organizer.undo(state, value, CancellationToken());
        expect(state.started, isFalse);
        expect(state.finished, isFalse);
        for (final path in before.keys) {
          expect(
            await hashFile(File(path), CancellationToken()),
            before[path]!.$1,
          );
          expect((await File(path).stat()).modified, before[path]!.$2);
        }
        state.decisions.updateAll(
          (_, decision) => decision == PickDecision.keep
              ? PickDecision.reject
              : PickDecision.keep,
        );
      }
      final restored = (await value.load())!;
      await organizer.recover(restored, value, CancellationToken());
      expect(restored.started, isFalse);
      expect(restored.moved, isEmpty);
    },
  );

  test(
    'undo reports all occupied or modified files before moving any file',
    () async {
      final state = await ready(),
          value = await store(),
          organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      final moves = state.moved.values.toList();
      await File(moves[0].source.path).writeAsString('new user file');
      final altered = File(p.join(root, moves[1].destination));
      await altered.writeAsBytes(List.filled(moves[1].source.size, 120));
      await altered.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(moves[1].source.modifiedMicros),
      );
      final issues = await organizer.undoIssues(state, CancellationToken());
      expect(issues.keys.toSet(), {
        moves[0].source.relativePath,
        moves[1].source.relativePath,
      });
      await expectLater(
        organizer.undo(state, value, CancellationToken()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await File(moves[0].source.path).readAsString(), 'new user file');
      for (final move in moves) {
        expect(await File(p.join(root, move.destination)).exists(), isTrue);
      }
    },
  );

  test(
    'interrupted undo resumes after reopening and blocks forward sorting',
    () async {
      final state = await ready(),
          value = await store(),
          organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      final token = CancellationToken();
      await expectLater(
        organizer.undo(
          state,
          value,
          token,
          onProgress: (done, _, _) {
            if (done == 1) token.cancelled = true;
          },
        ),
        throwsA(isA<TaskCancelled>()),
      );
      final resumed = (await value.load())!;
      await organizer.recover(resumed, value, CancellationToken());
      expect(resumed.undoing, isTrue);
      expect(resumed.moved.length, 3);
      await expectLater(
        organizer.organize(resumed, value, CancellationToken()),
        throwsFormatException,
      );
      await organizer.undo(resumed, value, CancellationToken());
      expect(resumed.started, isFalse);
      for (final move in resumed.moves) {
        expect(await File(move.source.path).exists(), isTrue);
      }
    },
  );

  test(
    'undo rename before its completion event is recovered from the prepared hash',
    () async {
      final state = await ready(),
          value = await store(),
          organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      final move = state.moved.values.first;
      await value.append('undoPrepared', move, batchId: state.batchId);
      commitWithoutReplacing(p.join(root, move.destination), move.source.path);
      final resumed = (await value.load())!;
      await organizer.recover(resumed, value, CancellationToken());
      expect(resumed.undoing, isTrue);
      expect(resumed.moved.containsKey(move.source.path), isFalse);
      await organizer.undo(resumed, value, CancellationToken());
      expect(resumed.started, isFalse);
    },
  );

  test(
    'completed undo recovers when the final state save was interrupted',
    () async {
      final state = await ready(),
          value = await store(),
          organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      for (final move in state.moved.values) {
        await value.append('undoPrepared', move, batchId: state.batchId);
        commitWithoutReplacing(
          p.join(root, move.destination),
          move.source.path,
        );
        await value.append('restored', move, batchId: state.batchId);
      }
      final resumed = (await value.load())!;
      await organizer.recover(resumed, value, CancellationToken());
      expect(resumed.started, isFalse);
      expect(resumed.undoing, isFalse);
      await organizer.organize(resumed, value, CancellationToken());
      expect(resumed.finished, isTrue);
    },
  );

  test(
    'undo rejects a linked original parent before restoring any photos',
    () async {
      if (Platform.isWindows) return;
      await pair('day1/A');
      final state = await scanCullingFolder(root, CancellationToken());
      state.decisions[state.plan.items.single.jpg.path] = PickDecision.keep;
      final value = await store(), organizer = CullingOrganizer();
      await organizer.organize(state, value, CancellationToken());
      await Directory(p.join(root, 'day1')).delete();
      final outside = await Directory(p.join(root, 'outside')).create();
      await Link(p.join(root, 'day1')).create(outside.path);
      final issues = await organizer.undoIssues(state, CancellationToken());
      expect(issues.length, 2);
      await expectLater(
        organizer.undo(state, value, CancellationToken()),
        throwsA(isA<FileSystemException>()),
      );
      expect(await outside.list().isEmpty, isTrue);
    },
  );

  for (final (size, dark) in [
    (const Size(980, 760), false),
    (const Size(980, 760), true),
    (const Size(1400, 900), false),
    (const Size(1400, 900), true),
  ]) {
    testWidgets(
      'comparison pins the reference, keeps zoom while browsing and exits at $size (dark $dark)',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final controller = CullingController();
        await tester.runAsync(() async {
          for (final name in ['A', 'B', 'C']) {
            await pair(name, realJpg: true);
          }
          await controller.openSource(root);
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? Palette.darkTheme : Palette.theme,
            home: CullingHome(controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        await tester.runAsync(
          () => tester.sendKeyEvent(LogicalKeyboardKey.keyC),
        );
        await tester.pumpAndSettle();
        var stage = tester.widget<PhotoStage>(find.byType(PhotoStage));
        expect(stage.reference!.name, 'A.jpg');
        expect(stage.entry.name, 'B.jpg');
        expect(find.byType(InteractiveViewer), findsNWidgets(2));
        await tester.tap(find.byTooltip('放大'));
        await tester.pump();
        final transforms = tester
            .widgetList<InteractiveViewer>(find.byType(InteractiveViewer))
            .map((viewer) => viewer.transformationController!)
            .toList();
        expect(transforms.first.value.getMaxScaleOnAxis(), closeTo(1.5, .01));
        await tester.drag(
          find.byType(InteractiveViewer).last,
          const Offset(20, 15),
        );
        await tester.pumpAndSettle();
        expect(transforms.first.value, transforms.last.value);
        await tester.runAsync(
          () => tester.sendKeyEvent(LogicalKeyboardKey.arrowRight),
        );
        await tester.pumpAndSettle();
        stage = tester.widget<PhotoStage>(find.byType(PhotoStage));
        expect(stage.reference!.name, 'A.jpg');
        expect(stage.entry.name, 'C.jpg');
        expect(transforms.first.value.getMaxScaleOnAxis(), closeTo(1.5, .01));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();
        expect(
          tester.widget<PhotoStage>(find.byType(PhotoStage)).reference,
          isNull,
        );
        expect(find.byType(InteractiveViewer), findsOneWidget);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.prepareToClose);
        controller.dispose();
      },
    );
    testWidgets(
      'home enables sorting as soon as a photo is ready at $size (dark $dark)',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final controller = CullingController();
        await tester.runAsync(() async {
          await pair('A', realJpg: true);
          await pair('B', realJpg: true);
          await controller.openSource(root);
        });
        await tester.pumpWidget(
          MaterialApp(
            theme: dark ? Palette.darkTheme : Palette.theme,
            home: CullingHome(controller: controller),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '整理文件'))
              .onPressed,
          isNull,
        );
        await tester.runAsync(
          () => tester.tap(find.widgetWithText(FilledButton, '保留')),
        );
        await tester.pumpAndSettle();
        expect(controller.session!.index, 1);
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '整理文件'))
              .onPressed,
          isNotNull,
        );
        await tester.runAsync(
          () => tester.tap(find.widgetWithText(OutlinedButton, '不要')),
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(find.widgetWithText(FilledButton, '整理文件'))
              .onPressed,
          isNotNull,
        );
        await tester.runAsync(
          () => tester.tap(find.widgetWithText(TextButton, '撤销')),
        );
        await tester.pumpAndSettle();
        expect(controller.session!.processed, 1);
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
        await tester.runAsync(controller.prepareToClose);
        controller.dispose();
      },
    );
  }

  testWidgets(
    'large view marks and clears picks and returns to its last photo',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final controller = CullingController();
      await tester.runAsync(() async {
        await pair('A', realJpg: true);
        await pair('B', realJpg: true);
        await controller.openSource(root);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: Palette.theme,
          home: CullingHome(controller: controller),
        ),
      );
      await tester.pumpAndSettle();
      final stage = find.byType(PhotoStage);
      final strip = find.byType(Filmstrip);
      expect(tester.widget<Filmstrip>(strip).prefetchAt!(1).name, 'B.jpg');
      tester.widget<PhotoStage>(stage).onFormat!(true);
      await tester.pump();
      expect(tester.widget<Filmstrip>(strip).prefetchAt!(1).name, 'B.NEF');
      tester.widget<PhotoStage>(stage).onFormat!(false);
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.byTooltip('大图预览')));
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.keyP));
      await tester.pumpAndSettle();
      expect(controller.session!.index, 1);
      expect(controller.kept, 1);
      expect(find.text('JPG · 切换 RAW'), findsOneWidget);
      controller.autoAdvance = false;
      await tester.runAsync(
        () => tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.keyP));
      await tester.pumpAndSettle();
      expect(controller.session!.index, 0);
      await tester.runAsync(
        () => tester.sendKeyEvent(LogicalKeyboardKey.arrowRight),
      );
      await tester.pumpAndSettle();
      await tester.runAsync(() => tester.tap(find.text('不要（X）')));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(Dialog), matching: find.text('已标记不要')),
        findsOneWidget,
      );
      await tester.runAsync(() => tester.sendKeyEvent(LogicalKeyboardKey.keyU));
      await tester.pumpAndSettle();
      expect(
        find.descendant(of: find.byType(Dialog), matching: find.text('未决定')),
        findsOneWidget,
      );
      await tester.runAsync(
        () => tester.sendKeyEvent(LogicalKeyboardKey.escape),
      );
      await tester.pumpAndSettle();
      expect(
        tester.widget<PhotoStage>(find.byType(PhotoStage)).entry.name,
        'B.jpg',
      );
      expect(controller.session!.decisions, {
        p.join(root, 'A.jpg'): PickDecision.keep,
      });
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(controller.prepareToClose);
      controller.dispose();
    },
    timeout: Timeout(const Duration(seconds: 20)),
  );
}
