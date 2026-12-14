import 'dart:io';
import 'dart:convert';
import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:raw_jpg_picker/main.dart';
import 'package:raw_jpg_picker/core/smart_culling.dart';
import 'package:raw_jpg_picker/culling_controller.dart';
import 'package:raw_jpg_picker/core/culling.dart';
import 'package:raw_jpg_picker/core/models.dart';
import 'package:raw_jpg_picker/core/photo_preview.dart';
import 'package:raw_jpg_picker/ui/photo_prefetch.dart';
import 'package:raw_jpg_picker/ui/photo_stage.dart';
import 'package:raw_jpg_picker/ui/user_settings.dart';
import 'package:raw_jpg_picker/user_settings.dart';

class RecordingPreviewService extends PhotoPreviewService {
  final calls = <(String, bool, CancellationToken)>[];
  @override
  Future<File> load(
    PreviewEntry entry,
    CancellationToken token, {
    bool thumbnail = false,
    bool fullResolution = false,
  }) async {
    calls.add((entry.path, thumbnail, token));
    return File('test/fixtures/preview.jpg');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File settingsFile;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('shipian_settings_');
    settingsFile = File(p.join(root.path, 'preferences.json'));
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'preferences persist setup completion and recover the previous valid save',
    () async {
      final settings = UserSettingsController(file: settingsFile);
      await settings.load();
      expect(settings.completedSetup, isFalse);
      expect(settings.value.autoAdvance, isTrue);
      await settings.save(
        const UserPreferences(
          screening: ScreeningOptions(
            enabled: {ScreeningIssue.shadows},
            level: Sensitivity.standard,
          ),
          themeMode: ThemeMode.dark,
          autoAdvance: false,
          syncComparison: false,
          openSelectedFolder: true,
        ),
      );
      final reopened = UserSettingsController(file: settingsFile);
      await reopened.load();
      expect(reopened.completedSetup, isTrue);
      expect(reopened.value.toJson(), settings.value.toJson());
      await reopened.save(const UserPreferences());
      await settingsFile.writeAsString('{interrupted');
      final recovered = UserSettingsController(file: settingsFile);
      await recovered.load();
      expect(recovered.completedSetup, isTrue);
      expect(recovered.value.themeMode, ThemeMode.dark);
      expect(recovered.value.autoAdvance, isFalse);
      expect(recovered.value.syncComparison, isFalse);
      expect(recovered.value.openSelectedFolder, isTrue);
      expect(recovered.loadError, isNotNull);
    },
  );

  test(
    'missing settings fields receive defaults and failed saves do not apply a draft',
    () async {
      await settingsFile.writeAsString(
        jsonEncode({
          'version': 1,
          'completedSetup': true,
          'preferences': {'autoAdvance': false},
        }),
      );
      final settings = UserSettingsController(file: settingsFile);
      await settings.load();
      expect(settings.completedSetup, isTrue);
      expect(settings.value.autoAdvance, isFalse);
      expect(settings.value.themeMode, ThemeMode.system);
      expect(settings.value.preloadAdjacent, isTrue);
      expect(settings.value.openSelectedFolder, isFalse);
      final blocked = await Directory(p.join(root.path, 'occupied')).create();
      final unwritable = UserSettingsController(file: File(blocked.path));
      await expectLater(
        unwritable.save(const UserPreferences(autoAdvance: false)),
        throwsA(isA<FileSystemException>()),
      );
      expect(unwritable.completedSetup, isFalse);
      expect(unwritable.value.autoAdvance, isTrue);
    },
  );

  test(
    'queued preference saves finish in order before shutdown flush completes',
    () async {
      final settings = UserSettingsController(file: settingsFile);
      final first = settings.save(const UserPreferences(autoAdvance: false));
      final last = settings.save(
        const UserPreferences(showHints: false, preloadAdjacent: false),
      );
      await settings.flush();
      await Future.wait([first, last]);
      final reopened = UserSettingsController(file: settingsFile);
      await reopened.load();
      expect(reopened.value.autoAdvance, isTrue);
      expect(reopened.value.showHints, isFalse);
      expect(reopened.value.preloadAdjacent, isFalse);
      expect(reopened.value.toJson(), settings.value.toJson());
    },
  );

  testWidgets(
    'screening switches save independently and cancel leaves existing preferences intact',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final settings = UserSettingsController()..completedSetup = true;
      final culling = CullingController();
      await tester.pumpWidget(
        RawPickerApp(cullingController: culling, settingsController: settings),
      );
      await tester.pumpAndSettle();
      for (final action in ['保存', '取消']) {
        for (final text in ['设置', '智能初筛', '严格']) {
          await tester.tap(find.text(text));
          await tester.pumpAndSettle();
        }
        for (final issue in [ScreeningIssue.blur, ScreeningIssue.eyes]) {
          await tester.tap(find.byKey(ValueKey(issue.key)));
          await tester.pumpAndSettle();
        }
        await tester.tap(find.text(action));
        await tester.pumpAndSettle();
        expect(settings.value.screening.level, Sensitivity.strict);
        expect(culling.smart.options.enabled, {
          ScreeningIssue.groupEyes,
          ScreeningIssue.highlights,
          ScreeningIssue.shadows,
        });
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(const SizedBox());
      culling.dispose();
      settings.dispose();
    },
    skip: !Platform.isMacOS,
  );
  testWidgets(
    'appearance follows system, respects saved override and discards cancelled changes',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearPlatformBrightnessTestValue);
      final settings = UserSettingsController()..completedSetup = true;
      final culling = CullingController();
      await tester.pumpWidget(
        RawPickerApp(cullingController: culling, settingsController: settings),
      );
      await tester.pumpAndSettle();
      Brightness brightness() =>
          Theme.of(tester.element(find.byType(Scaffold).first)).brightness;
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.dark;
      await tester.pumpAndSettle();
      expect(brightness(), Brightness.dark);
      tester.platformDispatcher.platformBrightnessTestValue = Brightness.light;
      await tester.pumpAndSettle();
      expect(brightness(), Brightness.light);
      for (final (label, action, expected) in [
        ('深色', '保存', Brightness.dark),
        ('浅色', '取消', Brightness.dark),
        ('跟随系统', '保存', Brightness.light),
      ]) {
        for (final text in ['设置', label, action]) {
          await tester.tap(find.text(text));
          await tester.pumpAndSettle();
        }
        expect(brightness(), expected);
      }
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(culling.prepareToClose);
      culling.dispose();
      settings.dispose();
    },
  );

  testWidgets(
    'first-run choices apply, survive restart, and remain accessible from settings and Command comma',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final settings = UserSettingsController(file: settingsFile);
      final culling = CullingController();
      await tester.pumpWidget(
        RawPickerApp(cullingController: culling, settingsController: settings),
      );
      await tester.pumpAndSettle();
      expect(find.text('按你的习惯使用拾片'), findsOneWidget);
      expect(find.byType(CupertinoSwitch), findsNWidgets(6));
      expect(
        tester
            .widgetList<CupertinoSwitch>(find.byType(CupertinoSwitch))
            .where((s) => s.value)
            .length,
        5,
      );
      await tester.tap(find.byType(CupertinoSwitch).first);
      await tester.pump();
      await tester.runAsync(
        () => tester.tap(find.widgetWithText(FilledButton, '开始使用')),
      );
      for (var i = 0; i < 150 && !settings.completedSetup; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(settings.completedSetup, isTrue);
      expect(find.text('按你的习惯使用拾片'), findsNothing);
      expect(culling.autoAdvance, isFalse);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(culling.prepareToClose);
      culling.dispose();
      settings.dispose();

      final reopened = UserSettingsController(file: settingsFile);
      await tester.runAsync(reopened.load);
      final nextCulling = CullingController();
      await tester.pumpWidget(
        RawPickerApp(
          cullingController: nextCulling,
          settingsController: reopened,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('按你的习惯使用拾片'), findsNothing);
      await tester.tap(find.text('设置'));
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoSwitch), findsNWidgets(6));
      expect(
        tester
            .widget<CupertinoSwitch>(find.byType(CupertinoSwitch).first)
            .value,
        isFalse,
      );
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pumpAndSettle();
      expect(find.byType(CupertinoSwitch), findsNWidgets(6));
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      await tester.runAsync(nextCulling.prepareToClose);
      nextCulling.dispose();
      reopened.dispose();
    },
  );

  test(
    'auto-advance can be disabled while filtered results always keep a visible selection',
    () async {
      final source = await Directory(p.join(root.path, 'photos')).create();
      for (final name in ['A', 'B', 'C']) {
        await File(p.join(source.path, '$name.jpg')).writeAsString('JPG');
      }
      final culling = CullingController(autoAdvance: false);
      await culling.openSource(source.path);
      culling.decide(PickDecision.keep);
      expect(culling.session!.index, 0);
      culling.autoAdvance = true;
      culling.decide(PickDecision.keep);
      expect(culling.session!.index, 1);
      culling.autoAdvance = false;
      culling.setFilter('未决定');
      culling.decide(PickDecision.reject);
      expect(culling.visible, contains(culling.session!.index));
      await culling.prepareToClose();
      culling.dispose();
    },
  );

  testWidgets(
    'adjacent preloading respects its toggle and cancels its background requests',
    (tester) async {
      final settings = UserSettingsController();
      await settings.save(const UserPreferences(preloadAdjacent: false));
      final service = RecordingPreviewService();
      await tester.pumpWidget(
        UserSettingsScope(
          controller: settings,
          child: MaterialApp(
            home: AdjacentPhotoPreloader(
              service: service,
              entries: const [
                PreviewEntry('/one.jpg'),
                PreviewEntry('/two.jpg'),
              ],
              child: const SizedBox(),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(service.calls, isEmpty);
      await settings.save(const UserPreferences(preloadAdjacent: true));
      await tester.pump();
      expect(service.calls.map((call) => call.$1).toSet(), {
        '/one.jpg',
        '/two.jpg',
      });
      expect(service.calls.every((call) => call.$2), isTrue);
      await settings.save(const UserPreferences(preloadAdjacent: false));
      await tester.pump();
      expect(service.calls.every((call) => call.$3.cancelled), isTrue);
      await tester.pumpWidget(const SizedBox());
      await service.close();
      settings.dispose();
    },
  );

  testWidgets('comparison can zoom each photo independently and relink live', (
    tester,
  ) async {
    final settings = UserSettingsController();
    await settings.save(const UserPreferences(syncComparison: false));
    final service = PhotoPreviewService();
    await tester.pumpWidget(
      UserSettingsScope(
        controller: settings,
        child: MaterialApp(
          home: SizedBox(
            width: 800,
            height: 600,
            child: PhotoStage(
              entry: const PreviewEntry('test/fixtures/preview.jpg'),
              reference: const PreviewEntry(
                'test/fixtures/preview.jpg',
                label: 'reference',
              ),
              service: service,
              showingRaw: false,
              onFormat: null,
              onExpand: null,
            ),
          ),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('放大'));
    await tester.pump();
    var viewers = tester
        .widgetList<InteractiveViewer>(find.byType(InteractiveViewer))
        .toList();
    expect(
      viewers.first.transformationController!.value.getMaxScaleOnAxis(),
      1,
    );
    expect(
      viewers.last.transformationController!.value.getMaxScaleOnAxis(),
      closeTo(1.5, .01),
    );
    await settings.save(const UserPreferences(syncComparison: true));
    await tester.pump();
    await tester.tap(find.byTooltip('放大'));
    await tester.pump();
    viewers = tester
        .widgetList<InteractiveViewer>(find.byType(InteractiveViewer))
        .toList();
    expect(
      viewers.first.transformationController!.value.getMaxScaleOnAxis(),
      closeTo(2.25, .01),
    );
    expect(
      viewers.last.transformationController!.value.getMaxScaleOnAxis(),
      closeTo(2.25, .01),
    );
    await tester.pumpWidget(const SizedBox());
    await service.close();
    settings.dispose();
    expect(tester.takeException(), isNull);
  });
}
