import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:image/image.dart' as img;
import 'converter.dart';
import 'photo_preview.dart';

class ShootingInfo {
  const ShootingInfo(this.fields);
  final Map<String, dynamic> fields;

  String text(String key) => fields[key]?.toString().trim() ?? '';
  String get camera {
    final make = text('make'), model = text('model');
    if (model.toLowerCase().startsWith(make.toLowerCase())) return model;
    return '$make $model'.trim();
  }

  String get dimensions {
    final w = fields['width'], h = fields['height'];
    return w == null || h == null ? '' : '$w × $h';
  }

  List<String> get exposure {
    String format(num value) =>
        value.toStringAsFixed(1).replaceFirst(RegExp(r'\.0$'), '');
    num number(String key) {
      final value = fields[key];
      return value is num && value.isFinite && value > 0 ? value : 0;
    }

    final seconds = number('shutter'), aperture = number('aperture');
    final iso = number('iso'), focal = number('focal');
    return [
      if (aperture > 0) 'ƒ/${format(aperture)}',
      if (seconds > 0)
        seconds <= 0.5
            ? '1/${(1 / seconds).round()} s'
            : '${format(seconds)} s',
      if (iso > 0) 'ISO ${iso.round()}',
      if (focal > 0) '${format(focal)} mm',
    ];
  }

  static ShootingInfo fromJpeg(Uint8List bytes) {
    final data = img.decodeJpgExif(bytes);
    if (data == null) return const ShootingInfo({});
    final tags = data.exifIfd;
    final date = tags[0x9003]?.toString() ?? '';
    return ShootingInfo({
      'make': data.imageIfd.make,
      'model': data.imageIfd.model,
      'lens': tags[0xa434]?.toString(),
      'date': date.length >= 10
          ? date.substring(0, 10).replaceAll(':', '-') + date.substring(10)
          : date,
      'iso': tags[0x8827]?.toInt(),
      'shutter': tags[0x829a]?.toDouble(),
      'aperture': tags[0x829d]?.toDouble(),
      'focal': tags[0x920a]?.toDouble(),
    });
  }

  static Future<ShootingInfo> read(PreviewEntry entry) async {
    try {
      if (entry.isRaw) {
        final process = await Process.start(NativeRawDecoder().executable, [
          entry.path,
          '--info',
        ]);
        final output = process.stdout
            .transform(const Utf8Decoder(allowMalformed: true))
            .join();
        final errors = process.stderr.drain<void>();
        final code = await process.exitCode.timeout(
          const Duration(seconds: 8),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
        await errors;
        final data = await output;
        if (code == 0) {
          return ShootingInfo(jsonDecode(data) as Map<String, dynamic>);
        }
      } else {
        final file = await File(entry.path).open();
        final Uint8List header;
        try {
          header = await file.read(256 * 1024);
        } finally {
          await file.close();
        }
        return await Isolate.run(() => fromJpeg(header));
      }
    } catch (_) {
      // A missing or malformed EXIF block must not prevent exposure checks.
    }
    return const ShootingInfo({});
  }
}

class ExposureSample {
  ExposureSample._(this.channels, this.mask, this.width, this.height);
  final List<Uint32List> channels;
  final Uint8List mask;
  final int width, height;
  int shadows = 0, highlights = 0;
  int get total => width * height;

  static ExposureSample measure(Uint8List rgba, int width, int height) {
    final channels = List.generate(4, (_) => Uint32List(256));
    final mask = Uint8List(rgba.length);
    final sample = ExposureSample._(channels, mask, width, height);
    for (var i = 0; i < rgba.length; i += 4) {
      final r = rgba[i], g = rgba[i + 1], b = rgba[i + 2];
      final luma = (54 * r + 183 * g + 19 * b + 128) >> 8;
      channels[0][luma]++;
      channels[1][r]++;
      channels[2][g]++;
      channels[3][b]++;
      if (luma <= 3) {
        sample.shadows++;
        mask[i + 1] = 103;
        mask[i + 2] = 210;
        mask[i + 3] = 210;
      } else if (luma >= 252) {
        sample.highlights++;
        mask[i] = 210;
        mask[i + 1] = 45;
        mask[i + 2] = 39;
        mask[i + 3] = 210;
      }
    }
    return sample;
  }

  static Future<({ExposureSample sample, int width, int height})> read(
    File preview,
  ) async {
    final buffer = await ui.ImmutableBuffer.fromFilePath(preview.path);
    try {
      final descriptor = await ui.ImageDescriptor.encoded(buffer);
      try {
        final w = descriptor.width, h = descriptor.height;
        final scale = math.min(1.0, 768 / math.max(w, h));
        final codec = await descriptor.instantiateCodec(
          targetWidth: math.max(1, (w * scale).round()),
          targetHeight: math.max(1, (h * scale).round()),
        );
        try {
          final image = (await codec.getNextFrame()).image;
          try {
            final bytes = (await image.toByteData(
              format: ui.ImageByteFormat.rawRgba,
            ))!;
            final width = image.width, height = image.height;
            final sample = await Isolate.run(
              () => measure(bytes.buffer.asUint8List(), width, height),
            );
            return (sample: sample, width: w, height: h);
          } finally {
            image.dispose();
          }
        } finally {
          codec.dispose();
        }
      } finally {
        descriptor.dispose();
      }
    } finally {
      buffer.dispose();
    }
  }
}
