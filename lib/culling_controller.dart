import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'core/culling.dart';
import 'core/photo_preview.dart';
import 'smart_scan.dart';
import 'core/smart_culling.dart';
import 'core/matcher.dart';
import 'core/models.dart';
import 'core/task_snapshot.dart';
import 'platform/folder_access.dart';

class CullingController extends ChangeNotifier {
  CullingController({
    this.preferences,
    this.folderAccess,
    this.autoAdvance = true,
  });
  bool autoAdvance;
  final File? preferences;
  final FolderAccess? folderAccess;
  CullingSession? session;
  CullingStore? _store;
  bool get backupFailed => _store?.backupFailed ?? false;
  bool get restoredLocal => _store?.restoredLocal ?? false;
  CancellationToken? _token;
  Future<void>? _operation;
  Future<void> Function()? closePreviews;
  final _undo = <Map<int, PickDecision?>>[];
  bool busy = false, sorting = false, reverting = false, _disposed = false;
  String? error, bookmark;
  late final smart = SmartScan(directory: preferences?.parent);
  // Called while the view is rebuilding after a preferences change.
  void applyScreening(ScreeningOptions options) {
    final active = smart.filters.containsKey(filter);
    if (!smart.configure(options) || !active || session == null) return;
    _visible = null;
    if (smart.filters[filter]?.isNotEmpty != true) filter = '全部';
    if (positionOf(session!.index) < 0) {
      session!.index = visible.first;
      _scheduleSave();
    }
  }

  Future<void> analyzePhotos(PhotoPreviewService previews) async {
    if (busy || session == null || smart.running) return;
    if (smart.filters.containsKey(filter)) setFilter('全部');
    await smart.run(session!, previews, _emit);
  }

  void pauseAnalysis() {
    smart.stop();
    _emit();
  }

  void showGroup(List<int> group) {
    smart.filters['当前组'] = group.toSet();
    _visible = null;
    setFilter('当前组');
  }

  String filter = '全部';
  int completed = 0, total = 0;
  String currentFile = '';
  Timer? _saveTimer;
  final _pendingMarks = <int, PickDecision?>{};
  bool _needsSnapshot = false;
  List<int>? _visible;
  String? _visibleFilter;
  int _kept = 0;
  int get kept => _kept;
  int _issueCount = 0;
  int get issueCount => _issueCount;
  Set<String> _lockedRaws = const {};
  Set<String> get lockedRaws => _lockedRaws;
  final _ready = <String>{};
  final _shared = <String>{};

  void _refreshStats() {
    _visible = null;
    final state = session;
    if (state == null) return;
    _kept = state.count(PickDecision.keep);
    _issueCount = state.conflicts + state.missing + state.unmatchedRaw.length;
    _lockedRaws = state.lockedRawPaths;
    _ready
      ..clear()
      ..addAll(state.readyPaths);
    _shared.clear();
    final seen = <String>{};
    for (final item in state.plan.items) {
      for (final raw in item.candidates) {
        if (!seen.add(raw.path)) _shared.add(raw.path);
      }
    }
  }

  void _mark(int index, PickDecision? value) {
    final state = session!;
    final item = state.plan.items[index];
    final path = item.jpg.path;
    if (state.decisions[path] == PickDecision.keep) _kept--;
    if (value == null) {
      state.decisions.remove(path);
    } else {
      state.decisions[path] = value;
      if (value == PickDecision.keep) _kept++;
    }
    if (_shared.contains(state.rawFor(item)?.path)) {
      _ready
        ..clear()
        ..addAll(state.readyPaths);
    } else if (value != null && !state.hasConflict(item)) {
      _ready.add(path);
    } else {
      _ready.remove(path);
    }
    if (_visibleFilter != '全部' && _visibleFilter != '待整理') _visible = null;
    if (state.review.remove(path)) _needsSnapshot = true;
    _pendingMarks[index] = value;
  }

  static Future<CullingController> open() async => CullingController(
    preferences: File(
      p.join(
        (await getApplicationSupportDirectory()).path,
        'culling-v1',
        'current.json',
      ),
    ),
    folderAccess: FolderAccess(),
  );

  bool get canDecide => current != null && canDecideAt(session!.index);
  bool canDecideAt(int index) =>
      !busy &&
      session != null &&
      !session!.undoing &&
      !session!.continuingOrganization &&
      !session!.affected(session!.plan.items[index]) &&
      !session!.isLocked(session!.plan.items[index]);
  bool get canUndo =>
      !busy &&
      session != null &&
      !session!.undoing &&
      !session!.continuingOrganization &&
      _undo.isNotEmpty;
  bool get canSort =>
      !busy &&
      session != null &&
      !session!.undoing &&
      !session!.blocked &&
      (session!.continuingOrganization || _ready.isNotEmpty);
  bool get canRevert =>
      !busy &&
      session != null &&
      session!.problems.isEmpty &&
      (session!.finished || session!.undoing);
  MatchItem? get current =>
      session == null ? null : session!.plan.items[session!.index];
  List<int> get visible {
    if (_visibleFilter != filter) {
      _visible = null;
      _visibleFilter = filter;
    }
    return _visible ??= session == null
        ? []
        : [
            for (var i = 0; i < session!.plan.items.length; i++)
              if (smart.filters[filter]?.contains(i) == true ||
                  filter == '全部' ||
                  (filter == '待整理' &&
                      !session!.isLocked(session!.plan.items[i])) ||
                  (filter == '未决定' &&
                      session!.decisions[session!.plan.items[i].jpg.path] ==
                          null) ||
                  (filter == '保留' &&
                      session!.decisions[session!.plan.items[i].jpg.path] ==
                          PickDecision.keep) ||
                  (filter == '不要' &&
                      session!.decisions[session!.plan.items[i].jpg.path] ==
                          PickDecision.reject))
                i,
          ];
  }

  int positionOf(int index, {List<int>? inList}) {
    final indices = inList ?? visible;
    var low = 0, high = indices.length;
    while (low < high) {
      final middle = (low + high) ~/ 2;
      if (indices[middle] < index) {
        low = middle + 1;
      } else {
        high = middle;
      }
    }
    return low < indices.length && indices[low] == index ? low : -1;
  }

  void _emit() {
    if (!_disposed) notifyListeners();
  }

  Future<void> initialize() async {
    if (preferences == null || !await preferences!.exists()) return;
    try {
      final saved = jsonMap(jsonDecode(await preferences!.readAsString()));
      final path = saved['root'] as String;
      final grant = saved['bookmark'] as String?;
      if (grant != null) await folderAccess?.restore(path, grant);
      await openSource(path);
    } catch (exception) {
      error = '目录未载入，请重新选择源文件夹：${_describe(exception)}';
      _emit();
    }
  }

  Future<void> openSource(String path) async {
    if (busy) return;
    await _run(false, (token) async {
      final root = await canonicalDirectory(path);
      if (_store != null && session?.root == root) {
        bookmark = await folderAccess?.remember(root);
        await _remember();
        return;
      }
      await saveNow();
      final grant = await folderAccess?.remember(root);
      final nextStore = await CullingStore.open(
        root,
        backupRoot: preferences?.parent,
      );
      try {
        final saved = await nextStore.load();
        final next =
            saved ??
            await scanCullingFolder(root, token, onScan: _scanProgress);
        await CullingOrganizer().recover(next, nextStore, token);
        next.includeIndependentRaws();
        if (saved != null) {
          await CullingOrganizer().inspectPending(next, token);
        }
        await nextStore.save(next);
        await _store?.close();
        _store = nextStore;
        session = next;
        bookmark = grant;
        filter = '全部';
        _undo.clear();
        await _remember();
      } catch (_) {
        if (_store != nextStore) await nextStore.close();
        rethrow;
      }
    });
  }

  void _scanProgress(int count) {
    completed = count;
    if (count == 1 || count % 10 == 0) _emit();
  }

  String? refreshSummary;
  Future<void> rescan() async {
    if (busy || session == null) return;
    refreshSummary = null;
    await _run(false, (token) async {
      final old = session!;
      await saveNow();
      final organizer = CullingOrganizer();
      final snapshot = (await _store!.load())!;
      await organizer.recover(snapshot, _store!, token);
      if (snapshot.problems.containsValue('原路径被占用')) {
        session = snapshot;
        throw const FormatException('已整理照片的原路径被占用，请将新增照片放入其他子文件夹后再刷新');
      }
      final next = snapshot.continuingOrganization || snapshot.undoing
          ? snapshot
          : await scanCullingFolder(
              snapshot.root,
              token,
              appendTo: snapshot,
              onScan: _scanProgress,
            );
      final paths = {for (final item in old.plan.items) item.jpg.path};
      final added = next.plan.items
          .where((i) => !paths.contains(i.jpg.path))
          .length;
      final reset = old.decisions.keys
          .where((k) => !next.decisions.containsKey(k))
          .length;
      await _store!.save(next);
      session = next;
      refreshSummary =
          '新增 $added 张，$reset 张需重新标记，${next.problems.length} 个文件异常';
      _undo.clear();
      _visible = null;
      filter = next.started && next.waitingCount > 0 ? '待整理' : '全部';
    });
  }

  Future<void> locate(String path, File source) async {
    if (busy || session == null) return;
    await _run(false, (token) async {
      await CullingOrganizer().locate(session!, path, source, token);
    });
    if (error == null) await rescan();
  }

  Future<void> acceptChange(String path) async {
    final state = session;
    if (state == null || busy) return;
    final actual = state.changedDigests[path];
    if (actual == null) return;
    await _run(false, (token) async {
      state.acceptedEdits[path] = actual;
      await saveNow();
    });
  }

  void select(int index, {bool reveal = false}) {
    if (busy ||
        session == null ||
        index < 0 ||
        index >= session!.plan.items.length) {
      return;
    }
    if (reveal && positionOf(index) < 0) filter = '全部';
    session!.index = index;
    _emit();
    _scheduleSave();
  }

  void next(int delta) {
    final indices = visible;
    if (indices.isEmpty) return;
    final position = positionOf(session!.index);
    select(indices[(position + delta).clamp(0, indices.length - 1)]);
  }

  void setFilter(String value) {
    filter = value;
    final indices = visible;
    if (indices.isNotEmpty && !indices.contains(session?.index)) {
      session!.index = indices.first;
      _scheduleSave();
    }
    _emit();
  }

  void decide(PickDecision? value, {bool? advance}) {
    if (!canDecide) return;
    final state = session!, path = current!.jpg.path;
    final previous = state.decisions[path];
    if (value == null && previous == null) return;
    if (previous != value) _undo.add({state.index: previous});
    _mark(state.index, value);
    if (filter == '未决定' && state.processed == state.plan.items.length) {
      filter = '全部';
    }
    if (value != null &&
        (advance ?? autoAdvance) &&
        smart.filters.containsKey(filter)) {
      final indices = visible;
      final start = positionOf(state.index);
      for (var offset = 1; offset < indices.length; offset++) {
        final index = indices[(start + offset) % indices.length];
        if (!state.decisions.containsKey(state.plan.items[index].jpg.path)) {
          state.index = index;
          break;
        }
      }
    }
    if (value != null &&
        state.processed < state.plan.items.length &&
        (advance ?? autoAdvance) &&
        (filter == '全部' || filter == '未决定' || filter == '待整理')) {
      for (var offset = 1; offset < state.plan.items.length; offset++) {
        final index = (state.index + offset) % state.plan.items.length;
        if (!state.decisions.containsKey(state.plan.items[index].jpg.path)) {
          state.index = index;
          break;
        }
      }
    }
    if (filter != '全部' && filter != '待整理') {
      final indices = visible;
      if (indices.isNotEmpty && !indices.contains(state.index)) {
        state.index =
            indices.where((i) => i > state.index).firstOrNull ?? indices.last;
      }
    }
    _emit();
    _scheduleSave();
  }

  bool get reviewing =>
      filter == '待复核' ||
      smart.options.enabled.any((issue) => issue.label == filter);
  List<int> get undecidedReview => !reviewing || session == null
      ? const []
      : [
          for (final i in visible)
            if (canDecideAt(i) &&
                !session!.decisions.containsKey(
                  session!.plan.items[i].jpg.path,
                ) &&
                smart.results[i]?.warnings.isNotEmpty == true)
              i,
        ];

  void rejectReviewed(List<int> confirmed) {
    if (confirmed.isEmpty || !listEquals(confirmed, undecidedReview)) return;
    _undo.add({for (final i in confirmed) i: null});
    _applyBatch({for (final i in confirmed) i: PickDecision.reject});
    _scheduleSave();
    _emit();
  }

  void _applyBatch(Map<int, PickDecision?> changes) {
    final state = session!;
    for (final entry in changes.entries) {
      final path = state.plan.items[entry.key].jpg.path;
      if (entry.value == null) {
        state.decisions.remove(path);
      } else {
        state.decisions[path] = entry.value!;
      }
    }
    _pendingMarks.addAll(changes);
    _refreshStats();
  }

  void undo() {
    if (!canUndo) return;
    final previous = _undo.removeLast();
    if (previous.length == 1) {
      _mark(previous.keys.first, previous.values.first);
    } else {
      _applyBatch(previous);
    }
    session!.index = previous.keys.first;
    filter = '全部';
    _emit();
    _scheduleSave();
  }

  void chooseRaw(String? path) {
    if (!canDecide || current == null) return;
    final state = session!, item = current!;
    if (state.isRawEntry(item)) return;
    if (path == null) {
      state.skippedRaw.add(item.jpg.path);
      state.plan = state.plan.choose(state.index, null);
    } else {
      if (state.lockedRawPaths.contains(path)) return;
      state.skippedRaw.remove(item.jpg.path);
      state.plan = state.plan.choose(state.index, path);
    }
    _refreshStats();
    _needsSnapshot = true;
    _emit();
    _scheduleSave();
  }

  Future<void> organize() async {
    if (!canSort) return;
    await _run(true, (token) async {
      await closePreviews?.call();
      await saveNow();
      final state = session!;
      try {
        await CullingOrganizer().organize(
          state,
          _store!,
          token,
          onProgress: (done, count, file) {
            completed = done;
            total = count;
            currentFile = file;
            _emit();
          },
        );
      } finally {
        for (final group in _undo) {
          group.removeWhere(
            (index, _) => state.isLocked(state.plan.items[index]),
          );
        }
        _undo.removeWhere((group) => group.isEmpty);
      }
      if (state.organizationScope != null &&
          state.readyPaths.isEmpty &&
          state.organizedCount < state.plan.items.length) {
        final remaining = state.plan.items.indexWhere(
          (item) => !state.isLocked(item),
        );
        if (remaining >= 0) {
          filter = '待整理';
          state.index = remaining;
          await saveNow();
        }
      } else if (state.waitingCount == 0 && filter == '待整理') {
        filter = '全部';
      }
    });
  }

  void cancel() {
    _token?.cancelled = true;
  }

  Future<Map<String, String>?> previewRevert() async {
    if (!canRevert) return null;
    Map<String, String>? issues;
    await _run(false, (token) async {
      issues = await CullingOrganizer().undoIssues(session!, token);
    });
    return issues;
  }

  Future<void> revertOrganization() async {
    if (!canRevert) return;
    await _run(true, (token) async {
      await closePreviews?.call();
      await saveNow();
      await CullingOrganizer().undo(
        session!,
        _store!,
        token,
        onProgress: (done, count, file) {
          completed = done;
          total = count;
          currentFile = file;
          _emit();
        },
      );
      _undo.clear();
    }, undoing: true);
  }

  void _scheduleSave() {
    if (_pendingMarks.isNotEmpty && _store != null) {
      _saveTimer?.cancel();
      unawaited(_flushEdits());
      return;
    }
    if (_saveTimer?.isActive ?? false) return;
    _saveTimer = Timer(const Duration(milliseconds: 100), _flushEdits);
  }

  Future<void> _flushEdits() async {
    final active = session;
    try {
      if (_needsSnapshot || _store == null) {
        await saveNow();
      } else {
        final write = _store!.saveEdits(session!.index, _pendingMarks);
        _pendingMarks.clear();
        await write;
      }
    } catch (e) {
      if (_disposed || active != session) return;
      _needsSnapshot = true;
      error = '选片未保存：${_describe(e)}';
      _emit();
    }
  }

  Future<void> saveNow() async {
    _saveTimer?.cancel();
    if (session != null) {
      _store ??= await CullingStore.open(
        session!.root,
        backupRoot: preferences?.parent,
      );
      _pendingMarks.clear();
      _needsSnapshot = false;
      try {
        await _store!.save(session!);
      } catch (_) {
        _needsSnapshot = true;
        rethrow;
      }
    }
  }

  Future<void> _remember() async {
    if (preferences == null || session == null) return;
    await preferences!.parent.create(recursive: true);
    final temporary = File('${preferences!.path}.${taskId()}.tmp');
    await temporary.writeAsString(
      jsonEncode({'root': session!.root, 'bookmark': bookmark}),
      flush: true,
    );
    await temporary.rename(preferences!.path);
  }

  Future<void> _run(
    bool moving,
    Future<void> Function(CancellationToken) action, {
    bool undoing = false,
  }) async {
    final done = Completer<void>();
    _operation = done.future;
    final token = _token = CancellationToken();
    if (smart.filters.containsKey(filter)) filter = '全部';
    smart.reset();
    busy = true;
    sorting = moving;
    reverting = undoing;
    error = null;
    completed = 0;
    total = 0;
    _emit();
    try {
      await action(token);
    } on TaskCancelled {
      /* completed moves remain in the durable journal */
    } catch (exception) {
      error = _describe(exception);
    } finally {
      _refreshStats();
      busy = false;
      sorting = false;
      reverting = false;
      _token = null;
      _operation = null;
      done.complete();
      _emit();
      if (!_disposed &&
          session != null &&
          Platform.isMacOS &&
          !token.cancelled) {
        unawaited(smart.restore(session!, _emit));
      }
    }
  }

  Future<bool> prepareToClose() async {
    smart.stop();
    _token?.cancelled = true;
    await _operation;
    try {
      await closePreviews?.call();
      await saveNow();
      await _store?.close();
      _store = null;
      return true;
    } catch (exception) {
      error = _describe(exception);
      _emit();
      return false;
    }
  }

  String _describe(Object error) => error is FormatException
      ? error.message
      : error is FileSystemException
      ? '${error.message}${error.path == null ? '' : '\n${error.path}'}'
      : '$error';
  @override
  void dispose() {
    smart.stop();
    _disposed = true;
    _saveTimer?.cancel();
    _token?.cancelled = true;
    unawaited(_store?.close());
    super.dispose();
  }
}
