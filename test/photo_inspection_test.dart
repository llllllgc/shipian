import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:raw_jpg_picker/core/converter.dart';
import 'package:raw_jpg_picker/core/integrity.dart';
import 'package:raw_jpg_picker/core/models.dart';
import 'package:raw_jpg_picker/core/photo_preview.dart';
import 'package:raw_jpg_picker/ui/palette.dart';
import 'package:raw_jpg_picker/ui/photo_stage.dart';
import 'package:raw_jpg_picker/ui/photo_viewer.dart';
import 'package:raw_jpg_picker/user_settings.dart';
import 'package:raw_jpg_picker/ui/user_settings.dart';

class FixtureDecoder implements RawDecoder {
  FixtureDecoder(this.bytes, {this.before});
  final Uint8List bytes;
  final Future<void> Function(CancellationToken)? before;
  final formats = <ImageFormat>[];

  @override
  Future<void> decode({
    required String input,
    required String output,
    required ImageFormat format,
    required int quality,
    required CancellationToken token,
  }) async {
    formats.add(format);
    await before?.call(token);
    token.check();
    await File(output).writeAsBytes(bytes);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, cache;
  late File raw, picture;
  late Uint8List png, jpg;
  final detail = find.byKey(const ValueKey('original-photo-detail'));

  setUp(() async {
    root = await Directory.systemTemp.createTemp('shipian_detail_');
    cache = Directory(p.join(root.path, 'cache'));
    raw = await File(
      'test/fixtures/rotated.dng',
    ).copy(p.join(root.path, '原图.dng'));
    jpg = await File('test/fixtures/preview.jpg').readAsBytes();
    final recorder = ui.PictureRecorder();
    final canvas = Canvas(recorder);
    canvas.drawColor(Colors.white, BlendMode.src);
    canvas.drawRect(const Rect.fromLTWH(400, 360, 10, 10), Paint());
    final drawing = recorder.endRecording();
    final image = await drawing.toImage(1600, 1200);
    png = (await image.toByteData(
      format: ui.ImageByteFormat.png,
    ))!.buffer.asUint8List();
    image.dispose();
    drawing.dispose();
    picture = await File(p.join(root.path, '细节.png')).writeAsBytes(png);
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> waitForText(WidgetTester tester, String text) async {
    for (var i = 0; i < 150; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 5)),
      );
      await tester.pump(const Duration(milliseconds: 10));
      if (find.text(text).evaluate().isNotEmpty) return;
    }
    expect(find.text(text), findsOneWidget);
  }

  Widget stage(PhotoPreviewService service, String path, {Widget? field}) =>
      MaterialApp(
        theme: Palette.theme,
        home: Scaffold(
          body: Column(
            children: [
              ?field,
              Center(
                child: SizedBox(
                  width: 400,
                  height: 344,
                  child: PhotoStage(
                    entry: PreviewEntry(path),
                    service: service,
                    showingRaw: path.endsWith('.dng'),
                    onFormat: null,
                    onExpand: null,
                  ),
                ),
              ),
            ],
          ),
        ),
      );

  test(
    'full RAW images have a separate lossless cache and participate in cache cleanup',
    () async {
      final quick = FixtureDecoder(jpg), original = FixtureDecoder(png);
      final service = PhotoPreviewService(
        cacheDirectory: cache,
        decoder: quick,
        detailDecoder: original,
      );
      addTearDown(service.close);
      final before = await hashFile(raw, CancellationToken());
      final preview = await service.load(
        PreviewEntry(raw.path),
        CancellationToken(),
      );
      final full = await service.load(
        PreviewEntry(raw.path),
        CancellationToken(),
        fullResolution: true,
      );
      expect(p.extension(full.path), '.png');
      expect(full.path, isNot(preview.path));
      expect(original.formats, [ImageFormat.png]);
      expect(quick.formats, [ImageFormat.jpg]);
      expect(
        (await service.load(
          PreviewEntry(raw.path),
          CancellationToken(),
          fullResolution: true,
        )).path,
        full.path,
      );
      expect(original.formats.length, 1);
      expect(await hashFile(raw, CancellationToken()), before);
      await raw.writeAsString('new RAW content');
      final updated = await service.load(
        PreviewEntry(raw.path),
        CancellationToken(),
        fullResolution: true,
      );
      expect(updated.path, isNot(full.path));
      final unrelated = await File(
        p.join(cache.path, 'keep.png'),
      ).writeAsString('user file');
      await service.clearCache();
      expect(await full.exists(), isFalse);
      expect(await preview.exists(), isFalse);
      expect(await updated.exists(), isFalse);
      expect(await unrelated.readAsString(), 'user file');
    },
  );

  test(
    'cancelling full resolution removes partial work and leaves the quick preview usable',
    () async {
      final started = Completer<void>();
      final original = FixtureDecoder(
        png,
        before: (token) async {
          started.complete();
          while (!token.cancelled) {
            await Future<void>.delayed(const Duration(milliseconds: 5));
          }
        },
      );
      final service = PhotoPreviewService(
        cacheDirectory: cache,
        decoder: FixtureDecoder(jpg),
        detailDecoder: original,
      );
      addTearDown(service.close);
      final request = CancellationToken();
      final cancelled = expectLater(
        service.load(PreviewEntry(raw.path), request, fullResolution: true),
        throwsA(isA<TaskCancelled>()),
      );
      await started.future;
      request.cancelled = true;
      final quick = await service.load(
        PreviewEntry(raw.path),
        CancellationToken(),
      );
      await cancelled;
      expect(await quick.exists(), isTrue);
      expect((await cache.list().toList()).length, 1);
    },
  );

  testWidgets(
    'Space shows original pixels under the pointer at high DPI and release fits the photo',
    (tester) async {
      tester.view.physicalSize = const Size(1600, 1200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final service = PhotoPreviewService();
      addTearDown(service.close);
      await tester.pumpWidget(stage(service, picture.path));
      final view = find.byType(InteractiveViewer);
      final bounds = tester.getRect(view);
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(bounds.topLeft + const Offset(100, 90));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      expect(tester.widget<RawImage>(detail).image!.width, 1600);
      expect(tester.getSize(detail), const Size(800, 600));
      expect(
        tester.getTopLeft(detail) - bounds.topLeft,
        const Offset(-100, -90),
      );
      await mouse.moveTo(bounds.topLeft + const Offset(300, 180));
      await tester.pump();
      expect(
        tester.getTopLeft(detail) - bounds.topLeft,
        const Offset(-300, -180),
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(detail, findsNothing);
      expect(
        tester
            .widget<InteractiveViewer>(view)
            .transformationController!
            .value
            .isIdentity(),
        isTrue,
      );
      expect(tester.takeException(), isNull);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'full-screen viewing supports inspection and still closes with Escape',
    (tester) async {
      final service = PhotoPreviewService();
      addTearDown(service.close);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () => showPhotoViewer(
                context,
                service: service,
                entries: [PreviewEntry(picture.path)],
              ),
              child: const Text('查看照片'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('查看照片'));
      await tester.pumpAndSettle();
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(InteractiveViewer)));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      expect(tester.widget<RawImage>(detail).image!.width, 1600);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(detail, findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(PhotoViewer), findsNothing);
      expect(tester.takeException(), isNull);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'detail memory cache reuses pixels, invalidates changed sources and honors the off switch',
    (tester) async {
      final settings = UserSettingsController();
      await settings.save(const UserPreferences(showHints: false));
      final service = PhotoPreviewService();
      await tester.pumpWidget(
        UserSettingsScope(
          controller: settings,
          child: stage(service, picture.path),
        ),
      );
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(InteractiveViewer)));
      await tester.pump();
      expect(find.text('按住空格查看原图细节'), findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      final first = tester.widget<RawImage>(detail).image;
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(detail, findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      expect(identical(tester.widget<RawImage>(detail).image, first), isTrue);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.runAsync(
        () => picture.setLastModified(
          DateTime.now().add(const Duration(seconds: 2)),
        ),
      );
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      final updated = tester.widget<RawImage>(detail).image;
      expect(identical(updated, first), isFalse);
      await settings.save(
        const UserPreferences(showHints: false, keepDetailCache: false),
      );
      await tester.pump();
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      expect(
        identical(tester.widget<RawImage>(detail).image, updated),
        isFalse,
      );
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
      await service.close();
      settings.dispose();
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'typing a space keeps text input focus even when the pointer is over the photo',
    (tester) async {
      final service = PhotoPreviewService();
      final text = TextEditingController();
      addTearDown(service.close);
      addTearDown(text.dispose);
      await tester.pumpWidget(
        stage(service, picture.path, field: TextField(controller: text)),
      );
      await tester.tap(find.byType(TextField));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(InteractiveViewer)));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(find.text('正在载入原图细节…'), findsNothing);
      expect(detail, findsNothing);
      expect(tester.testTextInput.isVisible, isTrue);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'switching photos cancels a held RAW request and a later request can succeed',
    (tester) async {
      CancellationToken? request;
      final release = Completer<void>();
      final original = FixtureDecoder(
        png,
        before: (token) async {
          request = token;
          await release.future;
        },
      );
      final service = PhotoPreviewService(
        cacheDirectory: cache,
        decoder: FixtureDecoder(jpg),
        detailDecoder: original,
      );
      await tester.pumpWidget(stage(service, raw.path));
      final mouse = await tester.createGesture(
        kind: ui.PointerDeviceKind.mouse,
      );
      await mouse.addPointer(location: Offset.zero);
      await mouse.moveTo(tester.getCenter(find.byType(InteractiveViewer)));
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      for (var i = 0; i < 150 && request == null; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump();
      }
      expect(request, isNotNull);
      await tester.pumpWidget(stage(service, picture.path));
      expect(request!.cancelled, isTrue);
      release.complete();
      await tester.pump(const Duration(milliseconds: 10));
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(detail, findsNothing);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
      await waitForText(tester, '原图 100%');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(detail, findsNothing);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
      var stopped = false;
      final pending = service.close().whenComplete(() => stopped = true);
      for (var i = 0; i < 150 && !stopped; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 5)),
        );
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(stopped, isTrue);
      await pending;
      expect(tester.takeException(), isNull);
    },
  );
}
