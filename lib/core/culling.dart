import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:unorm_dart/unorm_dart.dart' as unicode;
import 'atomic_commit.dart';
import 'integrity.dart';
import 'matcher.dart';
import 'models.dart';
import 'task_snapshot.dart';
import 'task_store.dart';
import 'task_recovery.dart' show journalRows;

enum PickDecision { keep, reject }

const pickedRawFolder = '已选 RAW';
const rejectedRawFolder = '未选 RAW';
const allJpgFolder = 'JPG';
const _metadataFolder = '.拾片选片';

String _pathKey(String value) => unicode.nfc(value).toLowerCase();
String _mediaRelative(String value) {
  final parts = p.split(value);
  if (parts.length > 1 &&
      {
        pickedRawFolder,
        rejectedRawFolder,
        allJpgFolder,
      }.contains(parts.first)) {
    return p.joinAll(parts.skip(1));
  }
  return value;
}

class CullMove {
  const CullMove(this.source, this.destination, {this.sha256});
  final PhotoFile source;
  final String destination;
  final String? sha256;
  Map<String, Object?> toJson() => {
    'source': source.toJson(),
    'destination': destination,
    'sha256': sha256,
  };
  factory CullMove.fromJson(Object? value) {
    final j = jsonMap(value);
    return CullMove(
      decodePhoto(j['source']),
      j['destination'] as String,
      sha256: j['sha256'] as String?,
    );
  }
}

class CullingSession {
  CullingSession({
    required this.plan,
    required this.raws,
    Map<String, PickDecision>? decisions,
    Set<String>? skippedRaw,
    this.index = 0,
    this.started = false,
    this.finished = false,
    this.rawOnly = false,
    this.undoing = false,
    this.batchId,
    this.organizationScope,
  }) : decisions = decisions ?? {},
       skippedRaw = skippedRaw ?? {};
  MatchPlan plan;
  final List<PhotoFile> raws;
  // RAW-only sessions use the plan's primary file field for each RAW itself.
  final bool rawOnly;
  String? batchId;
  // A null scope in a started session is a legacy whole-folder sort.
  Set<String>? organizationScope;
  final Map<String, PickDecision> decisions;
  final Set<String> skippedRaw;
  final Map<String, CullMove> moved = {};
  int index;
  bool started, finished, undoing;
  List<String> get folders => [
    pickedRawFolder,
    rejectedRawFolder,
    if (!rawOnly) allJpgFolder,
  ];
  String get root => plan.jpgRoot;
  int get processed => decisions.length;
  bool get continuingOrganization => started && !finished && !undoing;
  int get organizedCount =>
      finished ? organizationScope?.length ?? plan.items.length : 0;
  int get waitingCount => started
      ? plan.items.length - (organizationScope?.length ?? plan.items.length)
      : plan.items.length;
  String get undoLabel => organizationScope == null ? '撤回本次整理' : '撤回全部整理';
  int count(PickDecision decision) =>
      decisions.values.where((d) => d == decision).length;
  bool isRawEntry(MatchItem item) =>
      rawExtensions.contains(p.extension(item.jpg.path).toLowerCase());
  PhotoFile? rawFor(MatchItem item) =>
      skippedRaw.contains(item.jpg.path) ? null : item.raw;
  bool hasConflict(MatchItem item) =>
      item.status == MatchStatus.conflict &&
      !skippedRaw.contains(item.jpg.path);
  bool isLocked(MatchItem item) =>
      started && (organizationScope?.contains(item.jpg.path) ?? true);
  int get conflicts => plan.items.where(hasConflict).length;
  int get missing => plan.items
      .where((i) => i.candidates.isEmpty || skippedRaw.contains(i.jpg.path))
      .length;
  Set<String> get usedRaw => {
    for (final item in plan.items)
      if (rawFor(item) != null) rawFor(item)!.path,
  };
  List<PhotoFile> get unmatchedRaw {
    final used = usedRaw;
    return raws.where((r) => !used.contains(r.path)).toList();
  }

  // Add RAWs with no JPG candidate as independent photos. Existing candidate
  // RAWs stay attached to their JPGs, even when a match is still unresolved.
  void includeIndependentRaws() {
    final referenced = {
      for (final item in plan.items)
        for (final raw in item.candidates) raw.path,
    };
    final independent = [
      for (final raw in raws)
        if (!referenced.contains(raw.path))
          MatchItem(jpg: raw, candidates: [raw]),
    ];
    if (independent.isEmpty) return;
    if (started) {
      organizationScope ??= {for (final item in plan.items) item.jpg.path};
    }
    plan = MatchPlan(
      jpgRoot: root,
      rawRoot: plan.rawRoot,
      items: [...plan.items, ...independent],
      rawCount: plan.rawCount,
    );
  }

  Set<String> get lockedRawPaths => {
    for (final item in plan.items)
      if (isLocked(item))
        if (rawFor(item) case final raw?) raw.path,
  };

  Set<String> get readyPaths {
    final blockedRaws = <String>{};
    for (final item in plan.items) {
      if (isLocked(item)) continue;
      if (hasConflict(item)) {
        blockedRaws.addAll(item.candidates.map((raw) => raw.path));
      } else if (!decisions.containsKey(item.jpg.path)) {
        final raw = rawFor(item);
        if (raw != null) blockedRaws.add(raw.path);
      }
    }
    return {
      for (final item in plan.items)
        if (!isLocked(item) &&
            decisions.containsKey(item.jpg.path) &&
            !hasConflict(item) &&
            !blockedRaws.contains(rawFor(item)?.path))
          item.jpg.path,
    };
  }

  String pathFor(PhotoFile file) => moved[file.path] == null
      ? file.path
      : p.join(root, moved[file.path]!.destination);

  List<CullMove> get moves => movesFor(organizationScope);

  List<CullMove> get pendingMoves => [
    for (final move in moves)
      if (!moved.containsKey(move.source.path) &&
          !p.equals(move.source.path, p.join(root, move.destination)))
        move,
  ];

  List<CullMove> movesFor(Set<String>? scope) {
    final items = scope == null
        ? plan.items
        : plan.items.where((item) => scope.contains(item.jpg.path));
    final chosen = <String, bool>{};
    for (final item in items) {
      final raw = rawFor(item);
      if (raw != null) {
        chosen[raw.path] =
            (chosen[raw.path] ?? false) ||
            decisions[item.jpg.path] == PickDecision.keep;
      }
    }
    return [
      for (final raw in raws)
        if (chosen.containsKey(raw.path))
          CullMove(
            raw,
            p.join(
              chosen[raw.path]! ? pickedRawFolder : rejectedRawFolder,
              _mediaRelative(raw.relativePath),
            ),
          ),
      for (final item in items)
        if (!isRawEntry(item))
          CullMove(
            item.jpg,
            p.join(allJpgFolder, _mediaRelative(item.jpg.relativePath)),
          ),
    ];
  }

  Map<String, Object?> toJson() => {
    'version': 1,
    'plan': encodePlan(plan),
    'raws': raws.map((r) => r.toJson()).toList(),
    'decisions': decisions.map((key, value) => MapEntry(key, value.name)),
    'skippedRaw': skippedRaw.toList(),
    'index': index,
    'started': started,
    'finished': finished,
    'rawOnly': rawOnly,
    'undoing': undoing,
    'batchId': batchId,
    if (organizationScope != null)
      'organizationScope': organizationScope!.toList(),
  };
  factory CullingSession.fromJson(Object? value, String root) {
    final j = jsonMap(value);
    if (j['version'] != 1) throw const FormatException('选片记录版本不支持');
    final session = CullingSession(
      plan: decodePlan(j['plan']),
      raws: (j['raws'] as List).map(decodePhoto).toList(),
      decisions: jsonMap(j['decisions']).map(
        (key, value) =>
            MapEntry(key, PickDecision.values.byName(value as String)),
      ),
      skippedRaw: Set<String>.from(j['skippedRaw'] as List),
      index: j['index'] as int,
      started: j['started'] as bool,
      finished: j['finished'] as bool,
      rawOnly: j['rawOnly'] as bool? ?? false,
      undoing: j['undoing'] as bool? ?? false,
      batchId: j['batchId'] as String?,
      organizationScope: j['organizationScope'] == null
          ? null
          : Set<String>.from(j['organizationScope'] as List),
    );
    session.validate(root);
    return session;
  }
  void validate(String expectedRoot) {
    if (!p.equals(root, expectedRoot) ||
        !p.equals(plan.rawRoot, expectedRoot)) {
      throw const FormatException('选片记录属于另一目录');
    }
    validateSnapshot(
      TaskSnapshot(
        id: 'culling',
        updatedAt: DateTime.now(),
        jpgRoot: root,
        rawRoot: root,
        plan: plan,
      ),
    );
    final photoPaths = <String>{}, rawPaths = <String, PhotoFile>{};
    final independentRaws = <String>{}, pairedRaws = <String>{};
    for (final raw in raws) {
      validatePhoto(raw, root);
      if (!rawExtensions.contains(p.extension(raw.path).toLowerCase()) ||
          rawPaths.containsKey(raw.path)) {
        throw const FormatException('RAW 记录无效');
      }
      rawPaths[raw.path] = raw;
    }
    for (final item in plan.items) {
      final independent = isRawEntry(item);
      if ((!independent &&
              (rawOnly ||
                  !{
                    '.jpg',
                    '.jpeg',
                  }.contains(p.extension(item.jpg.path).toLowerCase()))) ||
          !photoPaths.add(item.jpg.path)) {
        throw const FormatException('照片记录无效');
      }
      for (final raw in item.candidates) {
        if (rawPaths[raw.path]?.size != raw.size ||
            rawPaths[raw.path]?.modifiedMicros != raw.modifiedMicros) {
          throw const FormatException('RAW 候选记录无效');
        }
        if (!independent) pairedRaws.add(raw.path);
      }
      if (independent &&
          (item.candidates.length != 1 ||
              item.raw?.path != item.jpg.path ||
              skippedRaw.contains(item.jpg.path) ||
              rawPaths[item.jpg.path]?.size != item.jpg.size ||
              rawPaths[item.jpg.path]?.modifiedMicros !=
                  item.jpg.modifiedMicros)) {
        throw const FormatException('RAW 选片记录无效');
      }
      if (independent) independentRaws.add(item.jpg.path);
    }
    final scope = organizationScope;
    if ((scope != null &&
            (!started || scope.isEmpty || !photoPaths.containsAll(scope))) ||
        independentRaws.any(pairedRaws.contains) ||
        (rawOnly &&
            (skippedRaw.isNotEmpty || photoPaths.length != raws.length)) ||
        (undoing && !started) ||
        (batchId != null &&
            !RegExp(r'^[a-z0-9_-]{1,100}$').hasMatch(batchId!)) ||
        decisions.keys.any((key) => !photoPaths.contains(key)) ||
        skippedRaw.any((key) => !photoPaths.contains(key)) ||
        index < 0 ||
        index >= plan.items.length ||
        plan.rawCount != raws.length ||
        ((started || finished) &&
            plan.items.any(
              (item) =>
                  (scope == null || scope.contains(item.jpg.path)) &&
                  (!decisions.containsKey(item.jpg.path) || hasConflict(item)),
            ))) {
      throw const FormatException('选片状态无效');
    }
  }
}

Future<CullingSession> scanCullingFolder(
  String directory,
  CancellationToken token, {
  CullingSession? appendTo,
}) async {
  final root = await canonicalDirectory(directory);
  final known = {
    if (appendTo != null) ...[
      for (final item in appendTo.plan.items) item.jpg.path,
      for (final raw in appendTo.raws) raw.path,
      for (final move in appendTo.moved.values) p.join(root, move.destination),
    ],
  };
  final jpgs = <PhotoFile>[], raws = <PhotoFile>[];
  final pending = [Directory(root)];
  while (pending.isNotEmpty) {
    token.check();
    await for (final entity in pending.removeLast().list(followLinks: false)) {
      token.check();
      final name = p.basename(entity.path);
      if (name.startsWith('.') || name == 'RAW转图片') continue;
      if (entity is Directory) {
        pending.add(entity);
        continue;
      }
      if (entity is! File) continue;
      if (appendTo?.moved.containsKey(entity.path) ?? false) {
        throw FileSystemException(
          '已整理照片的原路径被占用，请将新增照片放入其他子文件夹后再扫描',
          entity.path,
        );
      }
      if (known.contains(entity.path)) continue;
      final extension = p.extension(name).toLowerCase();
      final jpg = {'.jpg', '.jpeg'}.contains(extension);
      if (!jpg && !rawExtensions.contains(extension)) continue;
      final stat = await entity.stat();
      final file = PhotoFile(
        path: entity.path,
        relativePath: p.relative(entity.path, from: root),
        size: stat.size,
        modifiedMicros: stat.modified.microsecondsSinceEpoch,
      );
      (jpg ? jpgs : raws).add(file);
    }
  }
  if (jpgs.isEmpty && raws.isEmpty) {
    if (appendTo != null) return appendTo;
    throw const FormatException('源文件夹中没有 JPG / JPEG 或 RAW');
  }
  jpgs.sort((a, b) => a.relativePath.compareTo(b.relativePath));
  raws.sort((a, b) => a.relativePath.compareTo(b.relativePath));
  final byName = <String, List<PhotoFile>>{};
  for (final raw in raws) {
    byName.putIfAbsent(nameKey(raw.path), () => []).add(raw);
  }
  final items = <MatchItem>[];
  for (final jpg in jpgs) {
    final candidates = byName[nameKey(jpg.path)] ?? [];
    final parent = _pathKey(p.dirname(_mediaRelative(jpg.relativePath)));
    final local = candidates
        .where(
          (raw) =>
              _pathKey(p.dirname(_mediaRelative(raw.relativePath))) == parent,
        )
        .toList();
    items.add(
      MatchItem(jpg: jpg, candidates: local.isEmpty ? candidates : local),
    );
  }
  final scanned = CullingSession(
    plan: MatchPlan(
      jpgRoot: root,
      rawRoot: root,
      items: items,
      rawCount: raws.length,
    ),
    raws: raws,
    rawOnly: jpgs.isEmpty,
  )..includeIndependentRaws();
  if (appendTo == null) return scanned;
  // Keep original indices and RAW associations used by the move journal.
  final previous = appendTo.plan.items;
  final combinedRaws = [...appendTo.raws, ...raws];
  return CullingSession(
    plan: MatchPlan(
      jpgRoot: root,
      rawRoot: root,
      items: [...previous, ...scanned.plan.items],
      rawCount: combinedRaws.length,
    ),
    raws: combinedRaws,
    rawOnly: appendTo.rawOnly && scanned.rawOnly,
    index: previous.length,
    decisions: Map.of(appendTo.decisions),
    skippedRaw: Set.of(appendTo.skippedRaw),
    started: true,
    finished: true,
    batchId: appendTo.batchId,
    organizationScope:
        appendTo.organizationScope ??
        {for (final item in previous) item.jpg.path},
  )..moved.addAll(appendTo.moved);
}

class CullingStore {
  CullingStore._(this.root, this.directory, this.lease);
  final String root;
  final Directory directory;
  final TaskLease lease;
  Future<void> _saves = Future.value();
  File get stateFile => File(p.join(directory.path, '选片状态.json'));
  String? _checkpoint;
  File get _edits => File(p.join(directory.path, '选片变更.jsonl'));
  File get journal => File(p.join(directory.path, '整理记录.jsonl'));
  static Future<CullingStore> open(String root) async {
    final path = p.join(root, _metadataFolder);
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await Directory(path).create();
      await File(
        p.join(path, 'owner.json'),
      ).writeAsString('{"app":"shipian-culling","version":1}', flush: true);
    } else if (type != FileSystemEntityType.directory ||
        jsonMap(
              jsonDecode(await File(p.join(path, 'owner.json')).readAsString()),
            )['app'] !=
            'shipian-culling') {
      throw const FormatException('选片记录目录被占用');
    }
    if (!p.equals(await Directory(path).resolveSymbolicLinks(), path)) {
      throw const FormatException('选片记录目录不能是链接');
    }
    final lease = await TaskStore(Directory(path)).acquire('selection');
    return CullingStore._(root, Directory(path), lease);
  }

  Future<CullingSession?> load() async {
    for (final path in [stateFile.path, '${stateFile.path}.bak']) {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FormatException('选片状态不能是链接');
      }
    }
    if (!await stateFile.exists() &&
        !await File('${stateFile.path}.bak').exists()) {
      return null;
    }
    Future<CullingSession> read(File file) async {
      final json = jsonMap(jsonDecode(await file.readAsString()));
      final session = CullingSession.fromJson(json, root);
      _checkpoint = json['checkpoint'] as String?;
      return session;
    }

    CullingSession session;
    try {
      session = await read(stateFile);
    } catch (_) {
      final backup = File('${stateFile.path}.bak');
      if (!await backup.exists()) rethrow;
      session = await read(backup);
    }
    await _checkEdits();
    await _replay(session, _checkpoint);
    return session;
  }

  Future<void> _replay(CullingSession session, String? checkpoint) async {
    if (checkpoint != null && await _edits.exists()) {
      await for (final row in journalRows(_edits)) {
        if (row['checkpoint'] != checkpoint) continue;
        session.index = row['index'] as int;
        for (final entry in jsonMap(row['marks']).entries) {
          final i = int.parse(entry.key);
          if (i < 0 ||
              i >= session.plan.items.length ||
              session.isLocked(session.plan.items[i])) {
            throw const FormatException('选片变更超出可编辑范围');
          }
          final path = session.plan.items[i].jpg.path;
          if (entry.value == null) {
            session.decisions.remove(path);
          } else {
            session.decisions[path] = PickDecision.values.byName(
              entry.value as String,
            );
          }
        }
      }
      session.validate(root);
    }
  }

  Future<void> _checkEdits() async {
    final type = await FileSystemEntity.type(_edits.path, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw const FormatException('选片变更记录不是普通文件');
    }
  }

  Future<void> saveEdits(int index, Map<int, PickDecision?> marks) {
    final values = {
      for (final entry in marks.entries)
        entry.key.toString(): entry.value?.name,
    };
    // Serialize with checkpoints. A failed delta requires a full save.
    return _saves = _saves.then((_) async {
      if (_checkpoint == null) throw StateError('缺少选片快照');
      await _checkEdits();
      final row = jsonEncode({
        'checkpoint': _checkpoint,
        'index': index,
        'marks': values,
      });
      await _edits.writeAsString('$row\n', mode: FileMode.append, flush: true);
    });
  }

  Future<void> save(CullingSession session) {
    session.validate(root);
    final checkpoint = taskId();
    final json = jsonEncode({...session.toJson(), 'checkpoint': checkpoint});
    _saves = _saves.catchError((Object _) {}).then((_) async {
      await _checkEdits();
      if (await stateFile.exists()) {
        try {
          var previous = await stateFile.readAsString();
          final data = jsonMap(jsonDecode(previous));
          final baseline = CullingSession.fromJson(data, root);
          if (await _edits.exists()) {
            await _replay(baseline, data['checkpoint'] as String?);
            previous = jsonEncode(baseline.toJson());
          }
          await _replace(File('${stateFile.path}.bak'), previous);
        } on FormatException {
          /* keep the valid backup */
        }
      }
      await _replace(stateFile, json);
      _checkpoint = checkpoint;
      if (await _edits.exists()) await _edits.delete();
    });
    return _saves;
  }

  Future<void> _replace(File target, String json) async {
    if (await FileSystemEntity.type(target.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException('选片记录不能是链接');
    }
    final temporary = File('${target.path}.${taskId()}.tmp');
    await temporary.create(exclusive: true);
    try {
      await temporary.writeAsString(json, flush: true);
      await temporary.rename(target.path);
    } finally {
      if (await temporary.exists()) await temporary.delete();
    }
  }

  Future<void> append(String event, CullMove move, {String? batchId}) async {
    if (await FileSystemEntity.type(journal.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException('整理记录不能是链接');
    }
    await journal.writeAsString(
      '${jsonEncode({'event': event, 'batchId': batchId, ...move.toJson()})}\n',
      mode: FileMode.append,
      flush: true,
    );
  }

  Future<List<(String, CullMove)>> readMoves(String? batchId) async {
    if (!await journal.exists()) return [];
    if (await FileSystemEntity.type(journal.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const FormatException('整理记录无效');
    }
    final bytes = await journal.readAsBytes();
    final end = bytes.lastIndexOf(10) + 1;
    if (end != bytes.length) {
      final file = await journal.open(mode: FileMode.append);
      try {
        await file.truncate(end);
        await file.flush();
      } finally {
        await file.close();
      }
    }
    final result = <String, (String, CullMove)>{};
    for (final line in const LineSplitter().convert(
      utf8.decode(bytes.sublist(0, end)),
    )) {
      if (line.trim().isEmpty) continue;
      final json = jsonMap(jsonDecode(line));
      if (!{
        'prepared',
        'moved',
        'undoPrepared',
        'restored',
      }.contains(json['event'])) {
        throw const FormatException('整理事件无效');
      }
      if (json['batchId'] != batchId) continue;
      final move = CullMove.fromJson(json);
      result[move.source.path] = (json['event'] as String, move);
    }
    return result.values.toList();
  }

  Future<void> close() async {
    try {
      await _saves;
    } finally {
      await lease.close();
    }
  }
}

class CullingOrganizer {
  Future<void> recover(
    CullingSession session,
    CullingStore store,
    CancellationToken token,
  ) async {
    final expected = {for (final move in session.moves) move.source.path: move};
    final recorded = await store.readMoves(session.batchId);
    final recovered = <String, CullMove>{};
    if (!session.started && recorded.isNotEmpty) {
      if (session.processed != session.plan.items.length ||
          session.conflicts > 0) {
        throw const FormatException('整理记录与选片状态不一致');
      }
      // A valid prior snapshot can precede the durable 'started' save. The
      // journal still has to match every planned path and checksum below.
      session.started = true;
    }
    for (final (event, move) in recorded) {
      token.check();
      final original = expected[move.source.path];
      if (original == null ||
          original.destination != move.destination ||
          original.source.size != move.source.size ||
          original.source.modifiedMicros != move.source.modifiedMicros ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(move.sha256 ?? '')) {
        throw const FormatException('整理记录与文件不一致');
      }
      validatePhoto(move.source, session.root);
      validateRelative(move.destination);
      if (event == 'undoPrepared' || event == 'restored') {
        session.undoing = true;
      }
      final target = p.join(session.root, move.destination);
      await _parent(session.root, p.dirname(move.destination), create: false);
      final sourceType = await FileSystemEntity.type(
        move.source.path,
        followLinks: false,
      );
      final targetType = await FileSystemEntity.type(
        target,
        followLinks: false,
      );
      if (sourceType == FileSystemEntityType.notFound &&
          targetType == FileSystemEntityType.file &&
          p.equals(await File(target).resolveSymbolicLinks(), target) &&
          await hashFile(File(target), token) == move.sha256) {
        recovered[move.source.path] = move;
      } else if (sourceType == FileSystemEntityType.file &&
          targetType == FileSystemEntityType.notFound) {
        await checkSnapshot(move.source, session.root);
        if (await hashFile(File(move.source.path), token) != move.sha256) {
          throw const FormatException('整理中断后源文件已变化');
        }
      } else {
        throw FileSystemException('整理记录无法核对，请检查源文件和目标文件', move.source.path);
      }
    }
    session.moved
      ..clear()
      ..addAll(recovered);
    if (session.undoing && session.moved.isEmpty) {
      _finishUndo(session);
    } else if (session.started) {
      session.finished =
          session.moves.every(
            (m) =>
                p.equals(m.source.path, p.join(session.root, m.destination)) ||
                session.moved.containsKey(m.source.path),
          ) &&
          !session.undoing;
    }
  }

  Future<void> organize(
    CullingSession session,
    CullingStore store,
    CancellationToken token, {
    void Function(int, int, String)? onProgress,
  }) async {
    session.validate(session.root);
    if (session.undoing) throw const FormatException('请先继续撤回本次整理');
    final resuming = session.continuingOrganization;
    await recover(session, store, token);
    if (session.undoing) throw const FormatException('请先继续撤回本次整理');
    if ((resuming && session.finished) ||
        session.organizedCount == session.plan.items.length) {
      await store.save(session);
      return;
    }
    final starting = !session.continuingOrganization;
    final ready = starting ? session.readyPaths : const <String>{};
    if (starting && ready.isEmpty) {
      throw const FormatException('请先标记照片并确认 RAW 匹配');
    }
    final scope = starting
        ? {...?session.organizationScope, ...ready}
        : session.organizationScope;
    final scopedMoves = session.movesFor(scope);
    final moves = starting ? session.movesFor(ready) : session.pendingMoves;
    final targets = <String>{};
    for (final move in scopedMoves) {
      token.check();
      validateRelative(move.destination);
      if (!targets.add(_pathKey(move.destination))) {
        throw const FormatException('整理后的文件名冲突');
      }
    }
    // Verify all new sources and destinations before moving any files.
    for (final move in moves) {
      token.check();
      await _parent(session.root, p.dirname(move.destination), create: false);
      await checkSnapshot(move.source, session.root);
      final target = p.join(session.root, move.destination);
      if (!p.equals(move.source.path, target) &&
          await FileSystemEntity.type(target, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw FileSystemException('目标已存在，未移动任何新文件', target);
      }
    }
    session.started = true;
    session.finished = false;
    if (starting &&
        (session.organizationScope != null ||
            ready.length < session.plan.items.length)) {
      session.organizationScope = scope;
    }
    await store.save(session);
    // A partial scope cannot be inferred from the whole-folder journal. Make
    // the scoped checkpoint durable in both copies before the first move.
    if (session.organizationScope != null) await store.save(session);
    for (final folder in session.folders) {
      await _parent(session.root, folder, create: true);
    }
    var done = 0;
    for (final move in moves) {
      token.check();
      onProgress?.call(done, moves.length, move.source.relativePath);
      final target = p.join(session.root, move.destination);
      if (!session.moved.containsKey(move.source.path) &&
          !p.equals(move.source.path, target)) {
        await checkSnapshot(move.source, session.root);
        final digest = await hashFile(File(move.source.path), token);
        await checkSnapshot(move.source, session.root);
        await _parent(session.root, p.dirname(move.destination), create: true);
        token.check();
        final receipt = CullMove(move.source, move.destination, sha256: digest);
        await store.append('prepared', receipt, batchId: session.batchId);
        commitWithoutReplacing(move.source.path, target);
        session.moved[move.source.path] = receipt;
        await store.append('moved', receipt, batchId: session.batchId);
      }
      onProgress?.call(++done, moves.length, move.source.relativePath);
    }
    session.finished = true;
    await store.save(session);
  }

  Future<Map<String, String>> undoIssues(
    CullingSession session,
    CancellationToken token,
  ) async {
    final issues = <String, String>{};
    for (final move in session.moved.values) {
      token.check();
      try {
        await _checkUndo(session.root, move, token);
      } on TaskCancelled {
        rethrow;
      } catch (error) {
        issues[move.source.relativePath] = '$error';
      }
    }
    return issues;
  }

  Future<void> _checkUndo(
    String root,
    CullMove move,
    CancellationToken token,
  ) async {
    await _parent(root, p.dirname(move.source.relativePath), create: false);
    await _parent(root, p.dirname(move.destination), create: false);
    if (await FileSystemEntity.type(move.source.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw FileSystemException('原位置已被占用', move.source.path);
    }
    final target = PhotoFile(
      path: p.join(root, move.destination),
      relativePath: move.destination,
      size: move.source.size,
      modifiedMicros: move.source.modifiedMicros,
    );
    await checkSnapshot(target, root);
    if (await hashFile(File(target.path), token) != move.sha256) {
      throw FileSystemException('整理后的文件内容已变化', target.path);
    }
    await checkSnapshot(target, root);
  }

  Future<void> undo(
    CullingSession session,
    CullingStore store,
    CancellationToken token, {
    void Function(int, int, String)? onProgress,
  }) async {
    session.validate(session.root);
    if (!session.finished && !session.undoing) {
      throw const FormatException('请先完成整理');
    }
    final issues = await undoIssues(session, token);
    if (issues.isNotEmpty) {
      throw FileSystemException('撤回前核对失败：${issues.values.first}');
    }
    await recover(session, store, token);
    if (!session.started) {
      await store.save(session);
      return;
    }
    session.undoing = true;
    session.finished = false;
    await store.save(session);
    final moves = session.moved.values.toList().reversed.toList();
    var done = 0;
    for (final move in moves) {
      token.check();
      onProgress?.call(done, moves.length, move.source.relativePath);
      await _checkUndo(session.root, move, token);
      await _parent(
        session.root,
        p.dirname(move.source.relativePath),
        create: true,
      );
      token.check();
      await store.append('undoPrepared', move, batchId: session.batchId);
      commitWithoutReplacing(
        p.join(session.root, move.destination),
        move.source.path,
      );
      session.moved.remove(move.source.path);
      await store.append('restored', move, batchId: session.batchId);
      onProgress?.call(++done, moves.length, move.source.relativePath);
    }
    _finishUndo(session);
    await store.save(session);
  }

  void _finishUndo(CullingSession session) {
    session.started = false;
    session.finished = false;
    session.undoing = false;
    session.organizationScope = null;
    session.moved.clear();
    session.batchId = taskId();
  }

  Future<void> _parent(
    String root,
    String relative, {
    required bool create,
  }) async {
    if (relative == '.') return;
    validateRelative(relative);
    var current = root;
    for (final part in p.split(relative)) {
      current = p.join(current, part);
      var type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.notFound) {
        if (!create) return;
        await Directory(current).create();
        type = FileSystemEntityType.directory;
      }
      if (type != FileSystemEntityType.directory ||
          !p.equals(await Directory(current).resolveSymbolicLinks(), current)) {
        throw FileSystemException('目标父目录被占用或包含链接', current);
      }
    }
  }
}
