import 'dart:isolate';
import 'package:flutter/foundation.dart' show setEquals;
import 'package:flutter/services.dart';
import 'core/culling.dart';
import 'core/models.dart';
import 'core/photo_analysis.dart';
import 'core/photo_preview.dart';
import 'core/smart_culling.dart';

class SmartScan {
  static Future<Map<int, SmartResult>> _group(List<PhotoMetrics> photos) =>
      Isolate.run(() => groupPhotos(photos));

  static const channel = MethodChannel('shipian/smart');
  CancellationToken? _token;
  final _cache = <int, PhotoMetrics>{};
  Map<int, SmartResult> results = const {};
  Map<String, Set<int>> filters = const {};
  String? error;
  int processed = 0, failed = 0;
  bool get running => _token != null;
  bool get paused =>
      !running && processed > 0 && results.isEmpty && error == null;

  ScreeningOptions options = const ScreeningOptions();

  bool configure(ScreeningOptions next) {
    if (next.level == options.level &&
        setEquals(next.enabled, options.enabled)) {
      return false;
    }
    options = next;
    if (results.isNotEmpty) _apply();
    return true;
  }

  void _apply() {
    final review = <int>{},
        clear = <int>{},
        incomplete = <int>{},
        similar = <int>{};
    final categories = {
      for (final issue in options.enabled) issue.label: <int>{},
    };
    for (final r in results.values) {
      r.assess(options);
      final i = r.photo.index;
      if (r.group.length > 1) similar.add(i);
      if (r.unknownFaces > 0) incomplete.add(i);
      if (r.warnings.isNotEmpty) {
        review.add(i);
      } else if (r.unknownFaces == 0) {
        clear.add(i);
      }
      for (final issue in r.warnings.keys) {
        categories[issue.label]!.add(i);
      }
    }
    filters = {
      if (options.enabled.isNotEmpty) ...{
        '待复核': review,
        ...categories,
        if (incomplete.isNotEmpty) '眼部未判定': incomplete,
        '未发现异常': clear,
      },
      '相似照片': similar,
      '分析失败': ?filters['分析失败'],
      '当前组': ?filters['当前组'],
    };
  }

  void stop() {
    _token?.cancelled = true;
    _token = null;
  }

  void reset() {
    stop();
    _cache.clear();
    results = const {};
    filters = const {};
    processed = failed = 0;
    error = null;
  }

  Future<void> run(
    CullingSession state,
    PhotoPreviewService previews,
    void Function() changed,
  ) async {
    if (running) return;
    final token = _token = CancellationToken();
    final items = state.plan.items;
    error = null;
    filters = const {};
    results = const {};
    processed = failed = 0;
    changed();
    final clock = Stopwatch()..start();
    try {
      for (var i = 0; i < items.length; i++) {
        token.check();
        if (!_cache.containsKey(i)) {
          final primary = items[i].jpg;
          final entry = PreviewEntry(state.pathFor(primary));
          try {
            final preview = await previews.load(entry, token, thumbnail: true);
            token.check();
            final data = await channel.invokeMapMethod<String, dynamic>(
              'measure',
              preview.path,
            );
            token.check();
            if (data == null) throw const FormatException();
            final values = Map<String, dynamic>.of(data);
            if (entry.isRaw && values['date'] == '') {
              values['date'] = (await ShootingInfo.read(entry)).text('date');
            }
            token.check();
            _cache[i] = PhotoMetrics(i, primary.path, values);
          } on MissingPluginException {
            error = '本机未加载智能分析模块';
            return;
          } on TaskCancelled {
            rethrow;
          } catch (_) {
            token.check();
            failed++;
          }
        }
        processed++;
        if (clock.elapsedMilliseconds >= 150) {
          changed();
          clock.reset();
        }
      }
      final photos = _cache.values.toList();
      final grouped = await _group(photos);
      token.check();
      results = grouped;
      if (grouped.isEmpty) error = '无法分析预览，请检查文件后重试';
      filters = {
        if (failed > 0)
          '分析失败': {
            for (var i = 0; i < items.length; i++)
              if (!grouped.containsKey(i)) i,
          },
      };
      _apply();
    } on TaskCancelled {
      // Retain completed measurements for resuming this session.
    } catch (_) {
      if (!token.cancelled) error = '分析中断，请重试';
    } finally {
      if (identical(_token, token)) {
        _token = null;
        changed();
      }
    }
  }
}
