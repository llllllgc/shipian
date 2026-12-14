import 'dart:async';
import 'dart:io';
import 'package:raw_jpg_picker/core/photo_preview.dart';
import 'dart:typed_data';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:raw_jpg_picker/core/photo_analysis.dart';
import 'package:raw_jpg_picker/ui/photo_analysis.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('exposure warnings use inclusive preview luma boundaries', () {
    final pixels = Uint8List.fromList([
      for (final level in [0, 3, 4, 127, 251, 252, 255]) ...[
        level,
        level,
        level,
        255,
      ],
      255,
      0,
      0,
      255,
    ]);
    final sample = ExposureSample.measure(pixels, 8, 1);
    expect(sample.shadows, 2);
    expect(sample.highlights, 2);
    expect(sample.channels[1][255], 2);
    expect(sample.channels[0][54], 1);
    expect(sample.mask[2], greaterThan(0));
    expect(sample.mask[11], 0);
    expect(sample.mask[20], greaterThan(0));
    for (final channel in sample.channels) {
      expect(channel.reduce((a, b) => a + b), 8);
    }
  });

  test('JPEG camera and exposure are read from the original EXIF', () async {
    final bytes = await File('test/fixtures/preview.jpg').readAsBytes();
    final data = img.ExifData();
    data.imageIfd.make = 'Canon';
    data.imageIfd.model = 'Canon EOS R6';
    data.exifIfd[0x829a] = img.IfdValueRational(1, 500);
    data.exifIfd[0x829d] = img.IfdValueRational(28, 10);
    data.exifIfd[0x8827] = img.IfdValueShort(200);
    data.exifIfd[0x920a] = img.IfdValueRational(85, 1);
    data.exifIfd[0xa434] = img.IfdValueAscii('RF 85mm');
    data.exifIfd[0x9003] = img.IfdValueAscii('2026:12:10 13:48:12');
    final result = ShootingInfo.fromJpeg(img.injectJpgExif(bytes, data)!);
    expect(result.camera, 'Canon EOS R6');
    expect(result.text('lens'), 'RF 85mm');
    expect(result.text('date'), '2026-12-10 13:48:12');
    expect(result.exposure, ['ƒ/2.8', '1/500 s', 'ISO 200', '85 mm']);
  });

  test('decoded preview histogram counts every sampled pixel', () async {
    final result = await ExposureSample.read(
      File('test/fixtures/preview.jpg').absolute,
    );
    final sample = result.sample;
    expect(sample.total, greaterThan(0));
    expect(sample.width, lessThanOrEqualTo(768));
    expect(sample.height, lessThanOrEqualTo(768));
    expect(sample.channels.first.reduce((a, b) => a + b), sample.total);
  });

  test(
    'a late preview cannot replace the current histogram or its overlay',
    () async {
      final analysis = PhotoAnalysis();
      addTearDown(analysis.dispose);
      final first = Completer<File>();
      final current = File('test/fixtures/preview.jpg').absolute;
      final finished = Completer<void>();
      analysis.addListener(() {
        if (analysis.mask != null &&
            analysis.info != null &&
            !finished.isCompleted) {
          finished.complete();
        }
      });
      analysis.attach(const PreviewEntry('old.jpg'), first.future);
      analysis.attach(PreviewEntry(current.path), Future.value(current));
      await finished.future.timeout(const Duration(seconds: 5));
      final mask = analysis.mask;
      first.completeError(const FormatException('old file'));
      await Future<void>.delayed(Duration.zero);
      expect(analysis.failed, isFalse);
      expect(analysis.mask, same(mask));
      expect(analysis.dimensions, isNotEmpty);
    },
  );

  testWidgets(
    'inspector switches channels, clipping and details at minimum width',
    (tester) async {
      final analysis = PhotoAnalysis()
        ..sample = ExposureSample.measure(
          Uint8List.fromList([0, 0, 0, 255, 255, 255, 255, 255]),
          2,
          1,
        )
        ..info = const ShootingInfo({'model': 'Camera', 'iso': 100});
      addTearDown(analysis.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 164,
              child: PhotoAnalysisPanel(analysis: analysis, raw: true),
            ),
          ),
        ),
      );
      expect(find.text('暗部 50.0%'), findsOneWidget);
      expect(find.text('高光 50.0%'), findsOneWidget);
      await tester.tap(find.text('亮度'));
      await tester.pump();
      expect(find.text('RGB'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.visibility_outlined));
      await tester.pump();
      expect(analysis.showMask, isTrue);
      await tester.tap(find.text('拍摄信息'));
      await tester.pump();
      expect(find.text('Camera'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
