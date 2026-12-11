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
  tearDown(() => directory.delete(recursive: true));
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
    'missing RAW and unpaired RAW are reported without being discarded',
    () async {
      await pair('A');
      await file('missing.jpg');
      await file('orphan.NEF');
      await file('notes.txt', 'leave alone');
      final state = await scanCullingFolder(root, CancellationToken());
      for (final item in state.plan.items) {
        state.decisions[item.jpg.path] = PickDecision.reject;
      }
      expect(state.missing, 1);
      expect(state.unmatchedRaw.single.name, 'orphan.NEF');
      await CullingOrganizer().organize(
        state,
        await store(),
        CancellationToken(),
      );
      expect(await File(p.join(root, 'orphan.NEF')).exists(), isTrue);
      expect(await File(p.join(root, 'JPG/missing.jpg')).exists(), isTrue);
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
      expect(controller.canSort, isFalse);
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
      expect(controller.canSort, isFalse);
      await File(p.join(root, 'A.jpg')).writeAsString('changed photo');
      await controller.rescan();
      expect(controller.session!.processed, 0);
      await controller.prepareToClose();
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

  for (final size in [const Size(980, 760), const Size(1400, 900)]) {
    testWidgets(
      'comparison pins the reference, keeps zoom while browsing and exits at $size',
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
            theme: Palette.theme,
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
      'home shows pictures and enables sorting only after all decisions at $size',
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
            theme: Palette.theme,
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
}
