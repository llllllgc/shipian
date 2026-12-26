import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'core/task_snapshot.dart';
import 'dart:isolate';
import 'package:flutter/foundation.dart' show setEquals, listEquals;
import 'package:flutter/services.dart';
import 'core/culling.dart';
import 'core/integrity.dart';
import 'core/models.dart';
import 'core/photo_analysis.dart';
import 'core/photo_preview.dart';
import 'core/smart_culling.dart';

class SmartScan {
  SmartScan({this.directory});
  final Directory? directory;
  static const codec = StandardMessageCodec();
  bool restoring = false;
  int reused = 0;

  // Keep one versioned record per source, independent of session ordering.
  File? _record(String path) {
    if (directory == null) return null;
    final id = sha256.convert(utf8.encode(path)).toString();
    return File(
      p.join(directory!.path, 'screening-v1', id.substring(0, 2), id),
    );
  }

  static const limit = 256 * 1024 * 1024;
  static const lifetime = Duration(days: 90);

  // Walk only our sharded records. Never follow links or remove unknown files.
  static Future<int> _maintain(String root, int? budget) => Isolate.run(() {
    final folder = Directory(p.join(root, 'screening-v1'));
    if (FileSystemEntity.typeSync(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return 0;
    }
    final cutoff = DateTime.now().subtract(lifetime);
    final records = <(File, FileStat)>[];
    final shard = RegExp(r'^[0-9a-f]{2}$'), name = RegExp(r'^[0-9a-f]{64}$');
    var total = 0;
    for (final sub in folder.listSync(followLinks: false)) {
      final prefix = p.basename(sub.path);
      if (sub is! Directory || !shard.hasMatch(prefix)) continue;
      for (final file in sub.listSync(followLinks: false)) {
        final id = p.basename(file.path);
        if (file is! File || !id.startsWith(prefix) || !name.hasMatch(id)) {
          continue;
        }
        final stat = file.statSync();
        if (stat.type != FileSystemEntityType.file) continue;
        if (budget != null && (budget == 0 || stat.modified.isBefore(cutoff))) {
          file.deleteSync();
          continue;
        }
        total += stat.size;
        if (budget != null) records.add((file, stat));
      }
    }
    if (budget != null && total > budget) {
      records.sort((a, b) => a.$2.modified.compareTo(b.$2.modified));
      for (final record in records) {
        if (total <= budget) break;
        record.$1.deleteSync();
        total -= record.$2.size;
      }
    }
    return total;
  });

  Future<int> cacheBytes() async =>
      directory == null ? 0 : _maintain(directory!.path, null);
  Future<int> trimCache({int budget = limit}) async =>
      directory == null ? 0 : _maintain(directory!.path, budget);
  Future<void> clearAll() async {
    if (running) return;
    reset();
    await trimCache(budget: 0);
  }

  Future<Map<String, dynamic>?> _read(
    File record,
    FileStat stat,
    String fingerprint,
  ) async {
    try {
      if (stat.type != FileSystemEntityType.file ||
          !(await record.lastModified()).isAfter(
            DateTime.now().subtract(lifetime),
          )) {
        return null;
      }
      final bytes = await record.readAsBytes();
      if (bytes.length < 32) return null;
      final payload = Uint8List.sublistView(bytes, 32);
      if (!listEquals(bytes.sublist(0, 32), sha256.convert(payload).bytes)) {
        return null;
      }
      final row = codec.decodeMessage(ByteData.sublistView(payload)) as List;
      if (row.length != 4 ||
          row[3] != fingerprint ||
          row[0] != stat.size ||
          row[1] != stat.modified.microsecondsSinceEpoch) {
        return null;
      }
      final data = Map<String, dynamic>.from(row[2] as Map);
      return (data['faces'] as int) < 0 ? null : data;
    } catch (_) {
      return null;
    }
  }

  Future<void> _write(
    File record,
    FileStat stat,
    String fingerprint,
    Map<String, dynamic> data,
  ) async {
    final temp = File('${record.path}.${taskId()}.tmp');
    try {
      final bytes = codec.encodeMessage([
        stat.size,
        stat.modified.microsecondsSinceEpoch,
        data,
        fingerprint,
      ])!;
      final payload = Uint8List.sublistView(bytes);
      await record.parent.create(recursive: true);
      await temp.writeAsBytes([...sha256.convert(payload).bytes, ...payload]);
      await temp.rename(record.path);
    } catch (_) {
      // A read-only or full cache must never stop screening.
      try {
        if (await temp.exists()) await temp.delete();
      } on FileSystemException catch (_) {}
    }
  }

  Future<void> restore(CullingSession state, void Function() changed) async {
    if (directory == null ||
        running ||
        !Directory(p.join(directory!.path, 'screening-v1')).existsSync()) {
      return;
    }
    await run(state, null, changed);
  }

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
      !running &&
      processed > 0 &&
      (results.isEmpty || filters.containsKey('待分析')) &&
      error == null;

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
      '待分析': ?filters['待分析'],
      '分析失败': ?filters['分析失败'],
      '当前组': ?filters['当前组'],
    };
  }

  void stop() {
    _token?.cancelled = true;
    _token = null;
    restoring = false;
  }

  Future<void> clearProject(CullingSession state) async {
    if (running) return;
    reset();
    for (final item in state.plan.items) {
      final file = _record(item.jpg.path);
      if (file != null && await file.exists()) await file.delete();
    }
  }

  void reset() {
    stop();
    _cache.clear();
    results = const {};
    filters = const {};
    processed = failed = reused = 0;
    error = null;
  }

  Future<void> run(
    CullingSession state,
    PhotoPreviewService? previews,
    void Function() changed,
  ) async {
    if (running) return;
    final token = _token = CancellationToken();
    if (directory != null) _cache.clear();
    restoring = previews == null;
    reused = 0;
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
        if (directory != null || !_cache.containsKey(i)) {
          final primary = items[i].jpg;
          final entry = PreviewEntry(state.pathFor(primary));
          try {
            final record = _record(primary.path);
            final source = File(entry.path);
            final exists = record != null && await record.exists();
            final stat = (exists || (record != null && previews != null))
                ? await source.stat()
                : null;
            final verified =
                stat != null &&
                Platform.isMacOS &&
                state.verifiedChanges[primary.path] ==
                    stat.changed.microsecondsSinceEpoch &&
                stat.size == primary.size &&
                stat.modified.microsecondsSinceEpoch ==
                    primary.modifiedMicros &&
                !state.problems.containsKey(primary.path);
            final fingerprint = stat == null
                ? ''
                : (verified ? state.digests[primary.path] : null) ??
                      await photoHash(source, token);
            final saved = exists
                ? await _read(record, stat!, fingerprint)
                : null;
            token.check();
            if (saved != null) {
              _cache[i] = PhotoMetrics(i, primary.path, saved);
              reused++;
            } else {
              _cache.remove(i);
              if (previews == null) {
                processed++;
                if (clock.elapsedMilliseconds >= 150) {
                  changed();
                  clock.reset();
                }
                continue;
              }
              final preview = await previews.load(
                entry,
                token,
                thumbnail: true,
              );
              token.check();
              final data = await channel.invokeMapMethod<String, dynamic>(
                'measure',
                preview.path,
              );
              token.check();
              if (data == null || (data['faces'] as int) < 0) {
                throw const FormatException();
              }
              final values = Map<String, dynamic>.of(data);
              if (entry.isRaw && values['date'] == '') {
                values['date'] = (await ShootingInfo.read(entry)).text('date');
              }
              token.check();
              if (record != null) {
                final after = await File(entry.path).stat();
                token.check();
                if (after.size != stat!.size ||
                    after.changed != stat.changed ||
                    after.modified != stat.modified) {
                  throw const FormatException();
                }
                await _write(record, stat, fingerprint, values);
                token.check();
              }
              _cache[i] = PhotoMetrics(i, primary.path, values);
            }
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
      if (previews == null) {
        processed = reused;
        failed = 0;
        if (reused == 0) return;
      } else if (directory != null) {
        try {
          await trimCache();
        } on FileSystemException catch (_) {
          // Cleanup is best-effort.
        }
        token.check();
      }
      final photos = _cache.values.toList();
      final grouped = await _group(photos);
      token.check();
      results = grouped;
      if (grouped.isEmpty) error = '无法分析预览，请检查文件后重试';
      filters = {
        if (failed > 0 || grouped.length < items.length)
          (previews == null ? '待分析' : '分析失败'): {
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
        restoring = false;
        changed();
      }
    }
  }
}
