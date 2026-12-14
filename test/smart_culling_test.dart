import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:raw_jpg_picker/core/culling.dart';
import 'package:raw_jpg_picker/core/models.dart';
import 'package:raw_jpg_picker/core/photo_preview.dart';
import 'package:raw_jpg_picker/core/smart_culling.dart';
import 'package:raw_jpg_picker/culling_controller.dart';
import 'package:raw_jpg_picker/smart_scan.dart';
import 'package:raw_jpg_picker/user_settings.dart';
import 'package:raw_jpg_picker/ui/culling_home.dart';
import 'package:raw_jpg_picker/ui/palette.dart';

Map<String, dynamic> sample({
  int value = 100,
  double sharp = 20,
  double? opening = .3,
  double high = 0,
  double low = 0,
  String time = '2026:12:14 09:00:00',
  int faces = 1,
}) => {
  'date': time,
  'sub': '200',
  'grid': Uint8List.fromList(List.generate(768, (i) => value + i % 31)),
  'ratio': 1.5,
  'sharp': sharp,
  'faces': faces,
  'cx': .5,
  'cy': .6,
  'width': .3,
  'opening': opening,
  'low': low,
  'high': high,
};

PhotoMetrics metric(int i, Map<String, dynamic> data) =>
    PhotoMetrics(i, '/shoot/$i.jpg', data);

class FakePreviews extends PhotoPreviewService {
  @override
  Future<File> load(
    PreviewEntry entry,
    CancellationToken token, {
    bool thumbnail = false,
    bool fullResolution = false,
  }) async => File(entry.path);
}

CullingController controller() {
  final items = List.generate(
    3,
    (i) => MatchItem(
      jpg: PhotoFile(
        path: '/shoot/$i.jpg',
        relativePath: '$i.jpg',
        size: 1,
        modifiedMicros: 1,
      ),
      candidates: [],
    ),
  );
  return CullingController()
    ..session = CullingSession(
      plan: MatchPlan(
        jpgRoot: '/shoot',
        rawRoot: '/shoot',
        items: items,
        rawCount: 0,
      ),
      raws: [],
    );
}

Map<String, double> person(double x, double? eyes, {double? right}) => {
  'x': x,
  'y': .4,
  'w': .12,
  'h': .18,
  if (eyes != null) ...{'left': eyes, 'right': right ?? eyes},
};
Map<String, dynamic> portrait(List<Map<String, double>> people) =>
    sample(faces: people.length)..['people'] = people;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(SmartScan.channel, null));
  test(
    'group blinks follow location even if the largest face changes, with multiple suspects',
    () {
      final a = portrait([person(.2, .07), person(.5, .3), person(.8, .09)]);
      final b = portrait([person(.8, .30), person(.2, .28), person(.5, .08)]);
      final results = groupPhotos([metric(0, a), metric(1, b)]);
      final r = results[0]!;
      r.assess(const ScreeningOptions());
      expect(r.blinks.map((b) => b.reference!.x), [.2, .8]);
      expect(r.unknownFaces, 0);
      expect(r.warnings.keys, [ScreeningIssue.groupEyes]);
      results[1]!.assess(const ScreeningOptions());
      expect(results[1]!.blinks.single.face.x, .5);
      r.assess(const ScreeningOptions(enabled: {ScreeningIssue.eyes}));
      expect(r.blinks, isEmpty);
      expect(r.warnings, isEmpty);
      r.assess(const ScreeningOptions(enabled: {ScreeningIssue.groupEyes}));
      expect(r.blinks.length, 2);
    },
  );
  test(
    'a wink, an unmeasured face and persistent closed poses do not trigger burst alerts',
    () {
      final r = groupPhotos([
        metric(
          0,
          portrait([
            person(.2, .04, right: .28),
            person(.5, null),
            person(.8, .05),
          ]),
        ),
        metric(
          1,
          portrait([person(.2, .28), person(.5, .28), person(.8, .06)]),
        ),
      ])[0]!..assess(const ScreeningOptions());
      expect(r.blinks, isEmpty);
      expect(r.unknownFaces, 2);
    },
  );
  test(
    'a standalone group uses a stricter threshold and distinguishes unknown faces',
    () {
      final r = groupPhotos([
        metric(
          0,
          portrait([person(.2, .06), person(.5, .10), person(.8, null)]),
        ),
      ])[0]!..assess(const ScreeningOptions());
      expect(r.blinks.single.reference, isNull);
      expect(r.unknownFaces, 2);
      r.assess(const ScreeningOptions(level: Sensitivity.strict));
      expect(r.blinks.length, 2);
      expect(r.unknownFaces, 1);
    },
  );
  test('ambiguous neighbors are not treated as a match', () {
    final f = GroupFace(person(.5, .05));
    expect(
      f.match([GroupFace(person(.49, .3)), GroupFace(person(.52, .32))]),
      isNull,
    );
  });
  test(
    'legacy disabled eye preference remains off unless explicitly re-enabled for groups',
    () {
      expect(
        ScreeningOptions.fromJson({'check_eyes': false}).enabled,
        isNot(contains(ScreeningIssue.groupEyes)),
      );
      final options = ScreeningOptions.fromJson({
        'check_eyes': false,
        'check_groupEyes': true,
      });
      expect(options.enabled, contains(ScreeningIssue.groupEyes));
      expect(options.enabled, isNot(contains(ScreeningIssue.eyes)));
    },
  );
  testWidgets(
    'locate two blink suspects and compare their matching reference',
    (tester) async {
      tester.view.physicalSize = const Size(980, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final c = controller();
      var calls = 0;
      messenger.setMockMethodCallHandler(
        SmartScan.channel,
        (call) async => calls++ == 0
            ? portrait([person(.22, .06), person(.7, .08), person(.9, null)])
            : portrait([person(.7, .31), person(.22, .28), person(.9, .28)]),
      );
      await tester.runAsync(() => c.analyzePhotos(FakePreviews()));
      expect(c.smart.filters['合照闭眼'], {0});
      expect(c.smart.filters['眼部未判定'], {0});
      expect(c.smart.filters['待复核'], {0});
      await tester.pumpWidget(
        MaterialApp(
          theme: Palette.darkTheme,
          home: CullingHome(controller: c),
        ),
      );
      await tester.pumpAndSettle();
      final locate = find.text('定位疑似闭眼人物');
      await tester.ensureVisible(locate);
      await tester.pumpAndSettle();
      await tester.tap(locate);
      await tester.pumpAndSettle();
      final frame = find.byKey(const ValueKey('blink-frame'));
      expect(find.textContaining('同组参考 ·'), findsOneWidget);
      final x = tester.getCenter(frame).dx;
      await tester.tap(find.byTooltip('下一位'));
      await tester.pumpAndSettle();
      expect(tester.getCenter(frame).dx, greaterThan(x));
      expect(find.text('2 / 2'), findsOneWidget);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      expect(c.session!.decisions, isEmpty);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
      c.dispose();
    },
  );

  test('capture order, anchor drift, folder boundaries, EXIF fallback', () {
    final results = groupPhotos([
      metric(2, sample(value: 130)),
      metric(0, sample()),
      metric(1, sample(value: 115)),
      metric(3, sample(value: 130, time: '2026:12:14 09:00:11')),
      PhotoMetrics(4, '/another/4.jpg', sample(time: '')),
      PhotoMetrics(5, '/another/5.jpg', sample(time: '')),
    ]);
    expect(results[0]!.group, [0, 1]);
    expect(results[2]!.group, [2]);
    expect(results[3]!.group, [3]);
    expect(results[4]!.group, [4, 5]);
    expect(results[0]!.photo.taken!.millisecond, 200);
  });
  test('separates changed compositions and face counts', () {
    expect(metric(0, sample()).matches(metric(1, sample(faces: 2))), false);
    expect(
      metric(0, sample()).matches(metric(1, sample()..['cx'] = .85)),
      false,
    );
    expect(
      metric(0, sample()).matches(metric(1, sample()..['ratio'] = .75)),
      false,
    );
  });
  test(
    'conservative checks require evidence, and respect each switch independently',
    () {
      final results = groupPhotos([
        metric(0, sample(high: .12, low: .30)),
        metric(1, sample(sharp: 4, opening: .08)),
        metric(2, sample(high: .8)),
        metric(3, sample(low: .9)),
        metric(4, sample(opening: null)),
        metric(5, sample(high: .9)..addAll({'faceHigh': .01, 'faceLow': .01})),
      ]);
      for (final r in results.values) {
        r.assess(const ScreeningOptions());
      }
      expect(results[0]!.warnings, isEmpty);
      expect(results[1]!.warnings.keys, [
        ScreeningIssue.blur,
        ScreeningIssue.eyes,
      ]);
      expect(results[2]!.warnings.keys, [ScreeningIssue.highlights]);
      expect(results[3]!.warnings.keys, [ScreeningIssue.shadows]);
      expect(results[4]!.warnings, isEmpty);
      expect(results[5]!.warnings, isEmpty);
      for (final issue in ScreeningIssue.values) {
        for (final r in results.values) {
          r.assess(ScreeningOptions(enabled: {issue}));
          expect(r.warnings.keys.every((key) => key == issue), isTrue);
        }
        expect(
          results.values.where((r) => r.warnings.isNotEmpty).length,
          issue == ScreeningIssue.groupEyes ? 0 : 1,
        );
      }
    },
  );
  test(
    'isolated frames and intentionally closed eyes are not blink or blur warnings',
    () {
      for (final r in groupPhotos([
        metric(0, sample(opening: .05)),
        metric(1, sample(opening: .06)),
        metric(2, sample(value: 180, sharp: .1, opening: .04)),
      ]).values) {
        r.assess(const ScreeningOptions(level: Sensitivity.strict));
        expect(r.warnings, isEmpty);
      }
    },
  );
  test(
    'settings update cached results, active filter and counts without reloading or marking',
    () async {
      final c = controller();
      addTearDown(c.dispose);
      var calls = 0;
      messenger.setMockMethodCallHandler(
        SmartScan.channel,
        (call) async =>
            ++calls == 2 ? sample(sharp: 4, opening: .08) : sample(),
      );
      await c.analyzePhotos(FakePreviews());
      expect(c.smart.filters['待复核'], {1});
      c.setFilter('单人闭眼');
      expect(c.visible, [1]);
      c.applyScreening(const ScreeningOptions(enabled: {ScreeningIssue.blur}));
      expect(c.filter, '全部');
      expect(c.smart.filters.containsKey('单人闭眼'), isFalse);
      expect(c.smart.filters['待复核'], {1});
      c.applyScreening(const ScreeningOptions(enabled: {}));
      expect(c.smart.filters.keys, ['相似照片']);
      expect(c.smart.results[1]!.warnings, isEmpty);
      c.applyScreening(UserPreferences.fromJson({}).screening);
      expect(c.smart.filters['单人闭眼'], {1});
      expect(c.session!.decisions, isEmpty);
      expect(calls, 3);
    },
  );
  test(
    'batch review only marks undecided items and undoes them together',
    () async {
      final c = controller();
      addTearDown(c.dispose);
      c.decide(PickDecision.keep, advance: false);
      messenger.setMockMethodCallHandler(
        SmartScan.channel,
        (call) async => sample(high: .99),
      );
      await c.analyzePhotos(FakePreviews());
      c.setFilter('待复核');
      expect(c.undecidedReview, [1, 2]);
      c.rejectReviewed([0, 1, 2]);
      expect(c.session!.processed, 1);
      c.rejectReviewed(c.undecidedReview);
      expect(c.session!.processed, 3);
      expect(c.kept, 1);
      c.undo();
      expect(c.session!.decisions, {'/shoot/0.jpg': PickDecision.keep});
      c.undo();
      expect(c.session!.decisions, isEmpty);
    },
  );
  test('sensitivity affects thresholds', () {
    final r = groupPhotos([metric(0, sample(high: .42))])[0]!;
    r.assess(const ScreeningOptions());
    expect(r.warnings, isEmpty);
    r.assess(const ScreeningOptions(level: Sensitivity.strict));
    expect(r.warnings.keys, [ScreeningIssue.highlights]);
  });
  test(
    'pause ignores stale response, resume skips completed and retries failed only',
    () async {
      final c = controller(), previews = FakePreviews();
      addTearDown(c.dispose);
      final blocked = Completer<void>(), release = Completer<void>();
      var requests = 0;
      messenger.setMockMethodCallHandler(SmartScan.channel, (call) async {
        requests++;
        if (requests == 2) {
          blocked.complete();
          await release.future;
        }
        if (requests == 4) throw PlatformException(code: 'image');
        return sample();
      });
      final first = c.analyzePhotos(previews);
      await blocked.future;
      c.pauseAnalysis();
      expect(c.smart.paused, true);
      release.complete();
      await first;
      await c.analyzePhotos(previews);
      expect(requests, 4);
      expect(c.smart.filters['分析失败'], {2});
      await c.analyzePhotos(previews);
      expect(requests, 5);
      expect(c.smart.results.length, 3);
      expect(c.smart.failed, 0);
    },
  );
  test(
    'group filter and automatic advance respect existing manual marks',
    () async {
      final c = controller();
      addTearDown(c.dispose);
      c.decide(PickDecision.reject, advance: false);
      messenger.setMockMethodCallHandler(
        SmartScan.channel,
        (call) async => sample(),
      );
      await c.analyzePhotos(FakePreviews());
      expect(c.session!.decisions, {'/shoot/0.jpg': PickDecision.reject});
      c.setFilter('未发现异常');
      expect(c.visible, [0, 1, 2]);
      c.showGroup(c.smart.results[0]!.group);
      expect(c.visible, [0, 1, 2]);
      c.select(1);
      c.decide(PickDecision.keep);
      expect(c.session!.index, 2);
    },
  );
  testWidgets('review a burst in compact dark workspace', (tester) async {
    tester.view.physicalSize = const Size(980, 760);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final c = controller();
    messenger.setMockMethodCallHandler(
      SmartScan.channel,
      (call) async => sample(),
    );
    await tester.runAsync(() => c.analyzePhotos(FakePreviews()));
    await tester.pumpWidget(
      MaterialApp(
        theme: Palette.darkTheme,
        home: CullingHome(controller: c),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('查看同组 3 张'), findsOneWidget);
    await tester.ensureVisible(find.text('查看同组 3 张'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('查看同组 3 张'));
    await tester.pumpAndSettle();
    expect(c.filter, '当前组');
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });
}
