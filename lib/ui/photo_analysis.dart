import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/material.dart';
import '../core/photo_analysis.dart';
import '../core/photo_preview.dart';
import 'palette.dart';

class PhotoAnalysis extends ChangeNotifier {
  ShootingInfo? info;
  ExposureSample? sample;
  ui.Image? mask;
  bool showMask = false;
  bool failed = false;
  Timer? _timer;
  Future<File>? _active;
  String? source;
  String dimensions = '';

  void attach(PreviewEntry entry, Future<File> preview) {
    _clear();
    _active = preview;
    source = entry.path;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_active == preview) notifyListeners();
    });
    preview.then(
      (file) {
        if (_active != preview) return;
        // Let rapid key repeats settle before doing any additional work.
        _timer = Timer(const Duration(milliseconds: 160), () {
          unawaited(_metadata(entry, preview));
          unawaited(_measure(file, preview, entry.isRaw));
        });
      },
      onError: (Object error) {
        if (_active != preview) return;
        failed = true;
        notifyListeners();
        unawaited(_metadata(entry, preview));
      },
    );
  }

  Future<void> _metadata(PreviewEntry entry, Future<File> preview) async {
    final result = await ShootingInfo.read(entry);
    if (_active != preview) return;
    info = result;
    if (entry.isRaw) dimensions = result.dimensions;
    notifyListeners();
  }

  Future<void> _measure(File file, Future<File> preview, bool raw) async {
    try {
      final result = await ExposureSample.read(file);
      if (_active != preview) return;
      if (!raw) dimensions = '${result.width} × ${result.height}';
      final pixels = result.sample;
      sample = pixels;
      ui.decodeImageFromPixels(
        pixels.mask,
        pixels.width,
        pixels.height,
        ui.PixelFormat.rgba8888,
        (image) {
          if (_active != preview) {
            image.dispose();
            return;
          }
          mask = image;
          notifyListeners();
        },
      );
    } catch (_) {
      if (_active != preview) return;
      failed = true;
    }
    notifyListeners();
  }

  void toggleMask() {
    showMask = !showMask;
    notifyListeners();
  }

  void detach(Future<File> preview) {
    if (_active == preview) _clear();
  }

  void _clear() {
    _timer?.cancel();
    _active = null;
    source = null;
    failed = false;
    dimensions = '';
    info = null;
    sample = null;
    mask?.dispose();
    mask = null;
  }

  @override
  void dispose() {
    _clear();
    super.dispose();
  }
}

class ExposureOverlay extends StatelessWidget {
  const ExposureOverlay({
    super.key,
    required this.source,
    required this.analysis,
    required this.child,
  });
  final String source;
  final PhotoAnalysis analysis;
  final Widget child;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: analysis,
    child: child,
    builder: (context, photo) => Stack(
      fit: StackFit.expand,
      children: [
        photo!,
        if (analysis.showMask &&
            analysis.mask != null &&
            source == analysis.source)
          IgnorePointer(
            child: RawImage(
              image: analysis.mask,
              fit: BoxFit.contain,
              filterQuality: FilterQuality.none,
            ),
          ),
      ],
    ),
  );
}

class PhotoAnalysisPanel extends StatefulWidget {
  const PhotoAnalysisPanel({
    super.key,
    required this.analysis,
    required this.raw,
  });
  final PhotoAnalysis analysis;
  final bool raw;

  @override
  State<PhotoAnalysisPanel> createState() => _PhotoAnalysisPanelState();
}

class _PhotoAnalysisPanelState extends State<PhotoAnalysisPanel> {
  bool rgb = false;
  bool details = false;
  TextStyle get secondary =>
      TextStyle(fontSize: 11, color: context.palette.muted);
  String percent(int count, int total) {
    final value = count * 100 / total;
    return value > 0 && value < 0.1 ? '<0.1%' : '${value.toStringAsFixed(1)}%';
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.analysis,
    builder: (context, _) {
      final analysis = widget.analysis;
      final sample = analysis.sample;
      final info = analysis.info;
      final lines = [
        if (info != null) ...[
          info.camera,
          info.text('lens'),
          info.text('date'),
        ],
        analysis.dimensions,
      ].where((value) => value.isNotEmpty);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const Expanded(
                child: Text(
                  '直方图',
                  style: TextStyle(fontWeight: FontWeight.w600, fontSize: 12),
                ),
              ),
              TextButton(
                style: TextButton.styleFrom(
                  minimumSize: const Size(38, 28),
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                ),
                onPressed: () => setState(() => rgb = !rgb),
                child: Text(
                  rgb ? 'RGB' : '亮度',
                  style: const TextStyle(fontSize: 11),
                ),
              ),
              IconButton(
                tooltip: analysis.showMask ? '隐藏曝光警示' : '显示曝光警示（蓝色暗部，红色高光）',
                isSelected: analysis.showMask,
                selectedIcon: const Icon(Icons.visibility),
                icon: const Icon(Icons.visibility_outlined),
                style: IconButton.styleFrom(
                  backgroundColor: analysis.showMask
                      ? context.palette.selection
                      : null,
                ),
                onPressed: analysis.toggleMask,
              ),
            ],
          ),
          Container(
            height: 70,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: context.palette.background,
              borderRadius: BorderRadius.circular(6),
            ),
            child: sample == null
                ? Center(
                    child: Text(
                      analysis.failed ? '无法分析预览' : '正在分析…',
                      style: secondary,
                    ),
                  )
                : CustomPaint(
                    painter: _Histogram(sample, rgb, context.palette),
                  ),
          ),
          const SizedBox(height: 5),
          Tooltip(
            message: '按预览图采样亮度估算，暗部 ≤ 3，高光 ≥ 252（0–255）',
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              spacing: 4,
              runSpacing: 3,
              children: [
                Text(
                  '暗部 ${sample == null ? '—' : percent(sample.shadows, sample.total)}',
                  style: secondary,
                ),
                Text(
                  '高光 ${sample == null ? '—' : percent(sample.highlights, sample.total)}',
                  style: secondary,
                ),
              ],
            ),
          ),
          if (widget.raw) Text('基于 RAW 预览图', style: secondary),
          const SizedBox(height: 8),
          InkWell(
            onTap: () => setState(() => details = !details),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text(
                      '拍摄信息',
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 12,
                      ),
                    ),
                  ),
                  Icon(
                    details ? Icons.expand_less : Icons.expand_more,
                    size: 16,
                    color: context.palette.muted,
                  ),
                ],
              ),
            ),
          ),
          if (info != null && info.exposure.isNotEmpty)
            Wrap(
              spacing: 10,
              runSpacing: 4,
              children: [
                for (final value in info.exposure)
                  Text(value, style: const TextStyle(fontSize: 12)),
              ],
            ),
          if (details) ...[
            if (info == null)
              Text('读取中…', style: secondary)
            else if (info.camera.isEmpty &&
                info.exposure.isEmpty &&
                info.text('lens').isEmpty &&
                info.text('date').isEmpty)
              Text('无可用拍摄参数', style: secondary),
            for (final value in lines)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: SelectableText(value, style: secondary),
              ),
          ],
        ],
      );
    },
  );
}

class _Histogram extends CustomPainter {
  const _Histogram(this.sample, this.rgb, this.palette);
  final Palette palette;
  final ExposureSample sample;
  final bool rgb;
  @override
  void paint(Canvas canvas, Size size) {
    final grid = Paint()
      ..color = palette.line
      ..strokeWidth = 0.6;
    for (var i = 1; i < 4; i++) {
      final x = size.width * i / 4;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
    }
    final channels = rgb ? sample.channels.skip(1) : sample.channels.take(1);
    final peak = channels.expand((bins) => bins).fold<int>(1, math.max);
    final colors = palette.isDark
        ? const [Color(0xffff7774), Color(0xff63db9c), Color(0xff72adff)]
        : const [Color(0xffcb4444), Color(0xff359768), Color(0xff3675ce)];
    var index = 0;
    for (final bins in channels) {
      final color = rgb ? colors[index++] : palette.control;
      final path = Path()..moveTo(0, size.height);
      for (var i = 0; i < 256; i++) {
        final x = i * size.width / 256;
        final y = size.height - (size.height - 3) * math.sqrt(bins[i] / peak);
        path.lineTo(x, y);
        path.lineTo((i + 1) * size.width / 256, y);
      }
      path.lineTo(size.width, size.height);
      path.close();
      canvas.drawPath(
        path,
        Paint()..color = color.withValues(alpha: rgb ? 0.48 : 0.8),
      );
    }
  }

  @override
  bool shouldRepaint(_Histogram oldDelegate) =>
      oldDelegate.sample != sample ||
      oldDelegate.rgb != rgb ||
      oldDelegate.palette != palette;
}
