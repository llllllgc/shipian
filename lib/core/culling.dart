import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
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
  // Keys always refer to original paths, even after an atomic move.
  final digests = <String, String>{};
  final verifiedChanges = <String, int>{};
  final problems = <String, String>{};
  final acceptedEdits = <String, String>{};
  final review = <String>{};
  final changedDigests = <String, String>{};
  int verifiedByMetadata = 0;
  bool affected(MatchItem item) =>
      problems.containsKey(item.jpg.path) ||
      item.candidates.any((raw) => problems.containsKey(raw.path));
  bool get blocked =>
      problems.keys.any((path) => !acceptedEdits.containsKey(path)) ||
      review.isNotEmpty;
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
    'digests': digests,
    'verifiedChanges': verifiedChanges,
    'acceptedEdits': acceptedEdits,
    'review': review.toList(),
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
    session.digests.addAll(
      Map<String, String>.from(j['digests'] as Map? ?? {}),
    );
    session.verifiedChanges.addAll(
      Map<String, int>.from(j['verifiedChanges'] as Map? ?? {}),
    );
    session.acceptedEdits.addAll(
      Map<String, String>.from(j['acceptedEdits'] as Map? ?? {}),
    );
    session.review.addAll(List<String>.from(j['review'] as List? ?? []));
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
  void Function(int count)? onScan,
}) async {
  final root = await canonicalDirectory(directory);
  final locked = appendTo == null
      ? <MatchItem>[]
      : appendTo.plan.items.where(appendTo.isLocked).toList();
  final frozenRaws = {
    for (final item in locked)
      for (final raw in item.candidates) raw.path,
  };
  final known = {
    if (appendTo != null) ...[
      for (final item in locked) item.jpg.path,
      ...frozenRaws,
      for (final move in appendTo.moved.values) p.join(root, move.destination),
    ],
  };
  final jpgs = <PhotoFile>[], raws = <PhotoFile>[];
  final digests = <String, String>{}, stamps = <String, int>{};
  final missing = <String, String>{};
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
      onScan?.call(digests.length + 1);
      digests[file.path] = await photoHash(entity, token);
      final after = await entity.stat();
      if (stat.changed != after.changed ||
          stat.size != after.size ||
          stat.modified != after.modified) {
        throw FileSystemException('扫描时照片发生变化，请刷新项目', file.path);
      }
      stamps[file.path] = stat.changed.microsecondsSinceEpoch;
      (jpg ? jpgs : raws).add(file);
    }
  }
  if (appendTo != null) {
    // Retain a missing source and its decision until it is located.
    for (final photo in [
      ...appendTo.raws,
      for (final item in appendTo.plan.items)
        if (!appendTo.isRawEntry(item)) item.jpg,
    ]) {
      if (known.contains(photo.path) || digests.containsKey(photo.path)) {
        continue;
      }
      missing[photo.path] = '文件缺失';
      (rawExtensions.contains(p.extension(photo.path).toLowerCase())
              ? raws
              : jpgs)
          .add(photo);
      final previous = appendTo.digests[photo.path];
      if (previous != null) digests[photo.path] = previous;
    }
  }
  if (jpgs.isEmpty && raws.isEmpty && locked.isEmpty) {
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
  scanned.digests.addAll(digests);
  scanned.verifiedChanges.addAll(stamps);
  if (appendTo == null) return scanned;
  final old = appendTo;
  final byPath = {for (final item in old.plan.items) item.jpg.path: item};
  final selected = old.plan.items[old.index].jpg.path;
  final combinedRaws = [
    for (final raw in old.raws)
      if (frozenRaws.contains(raw.path)) raw,
    ...raws,
  ];
  final combined = [...locked];
  final decisions = {
    for (final item in locked) item.jpg.path: old.decisions[item.jpg.path]!,
  };
  final skipped = {
    for (final item in locked)
      if (old.skippedRaw.contains(item.jpg.path)) item.jpg.path,
  };
  final review = <String>{};
  bool same(PhotoFile a, PhotoFile b) =>
      a.path == b.path &&
      a.size == b.size &&
      a.modifiedMicros == b.modifiedMicros &&
      old.digests[a.path] != null &&
      old.digests[a.path] == digests[b.path];
  for (final item in scanned.plan.items) {
    final path = item.jpg.path, prior = byPath[path];
    final candidates = {
      if (prior != null)
        for (final raw in prior.candidates) raw.path: raw,
    };
    final unchanged =
        prior != null &&
        same(prior.jpg, item.jpg) &&
        candidates.length == item.candidates.length &&
        item.candidates.every(
          (raw) =>
              candidates[raw.path] != null && same(candidates[raw.path]!, raw),
        );
    if (unchanged) {
      if (old.decisions.containsKey(path)) {
        decisions[path] = old.decisions[path]!;
      }
      if (old.skippedRaw.contains(path)) skipped.add(path);
      if (old.review.contains(path)) review.add(path);
      combined.add(item.choose(prior.chosenPath));
    } else {
      combined.add(item);
    }
  }
  var position = combined.indexWhere((i) => i.jpg.path == selected);
  if (position < 0 ||
      (position < locked.length && combined.length > locked.length)) {
    position = combined.length > locked.length ? locked.length : 0;
  }
  final next = CullingSession(
    plan: MatchPlan(
      jpgRoot: root,
      rawRoot: root,
      items: combined,
      rawCount: combinedRaws.length,
    ),
    raws: combinedRaws,
    rawOnly: combined.every(old.isRawEntry),
    index: position,
    decisions: decisions,
    skippedRaw: skipped,
    started: old.started,
    finished: old.finished,
    batchId: old.batchId,
    organizationScope: old.started
        ? {for (final item in locked) item.jpg.path}
        : null,
  );
  next.moved.addAll(old.moved);
  next.review.addAll(review);
  next.problems.addAll(
    {...old.problems}..removeWhere((key, _) => !known.contains(key)),
  );
  next.problems.addAll(missing);
  next.changedDigests.addAll(old.changedDigests);
  next.acceptedEdits.addAll(old.acceptedEdits);
  for (final path in known) {
    if (old.digests[path] != null) next.digests[path] = old.digests[path]!;
    if (old.verifiedChanges[path] != null) {
      next.verifiedChanges[path] = old.verifiedChanges[path]!;
    }
  }
  next.digests.addAll(digests);
  next.verifiedChanges.addAll(stamps);
  return next;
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
  Directory? _mirror;
  bool restoredLocal = false, backupFailed = false;
  File get _localState => File(p.join(_mirror!.path, 'state.json'));
  File get _localEdits => File(p.join(_mirror!.path, 'marks.jsonl'));
  File get _localMoves => File(p.join(_mirror!.path, 'moves.jsonl'));
  Future<void> _backup(
    Future<void> Function() write, {
    bool full = false,
  }) async {
    if (_mirror == null) return;
    try {
      await _mirror!.create(recursive: true);
      if (await FileSystemEntity.type(_mirror!.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FormatException();
      }
      await write();
      if (full) backupFailed = false;
    } catch (_) {
      backupFailed = true;
    }
  }

  Future<void> _mirrorRow(File target, String row) async {
    if (await FileSystemEntity.type(target.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FormatException();
    }
    await target.writeAsString(row, mode: FileMode.append, flush: true);
  }

  static Future<CullingStore> open(String root, {Directory? backupRoot}) async {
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
    final store = CullingStore._(root, Directory(path), lease);
    if (backupRoot != null) {
      store._mirror = Directory(
        p.join(
          backupRoot.path,
          '.selection-backups',
          sha256.convert(utf8.encode(root)).toString(),
        ),
      );
    }
    return store;
  }

  Future<CullingSession?> load() async {
    for (final path in [stateFile.path, '${stateFile.path}.bak']) {
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FormatException('选片状态不能是链接');
      }
    }
    final hasLocal = _mirror != null && await _localState.exists();
    final backup = File('${stateFile.path}.bak');
    if (!await stateFile.exists() && !await backup.exists() && !hasLocal) {
      return null;
    }
    Future<CullingSession> read(File file) async {
      final json = jsonMap(jsonDecode(await file.readAsString()));
      final session = CullingSession.fromJson(json, root);
      _checkpoint = json['checkpoint'] as String?;
      return session;
    }

    await _checkEdits();
    Object? failure;
    for (final file in [stateFile, if (hasLocal) _localState, backup]) {
      if (!await file.exists()) continue;
      try {
        final session = await read(file);
        final local = hasLocal && file.path == _localState.path;
        await _replay(session, _checkpoint, local ? _localEdits : _edits);
        if (local) {
          restoredLocal = true;
          session.verifiedChanges.clear();
          // A backup may belong to an earlier use of this folder.
          // Never authorize a move based solely on recovered decisions.
          session.review.addAll(
            session.plan.items
                .where(
                  (i) =>
                      !session.isLocked(i) &&
                      session.decisions.containsKey(i.jpg.path),
                )
                .map((i) => i.jpg.path),
          );
        }
        return session;
      } catch (e) {
        failure ??= e;
      }
    }
    throw failure ?? const FormatException('无法恢复选片记录');
  }

  Future<void> _replay(
    CullingSession session,
    String? checkpoint, [
    File? source,
  ]) async {
    final edits = source ?? _edits;
    if (checkpoint != null && await edits.exists()) {
      await for (final row in journalRows(edits)) {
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
      await _backup(() => _mirrorRow(_localEdits, '$row\n'));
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
      await _backup(() async {
        if (await journal.exists()) {
          if (await FileSystemEntity.type(journal.path, followLinks: false) !=
              FileSystemEntityType.file) {
            throw const FormatException();
          }
          if (backupFailed ||
              !await _localMoves.exists() ||
              await _localMoves.length() != await journal.length()) {
            await _replace(_localMoves, await journal.readAsString());
          }
        } else if (!session.started && await _localMoves.exists()) {
          await _localMoves.delete();
        }
        await _replace(_localState, json);
        if (await _localEdits.exists()) await _localEdits.delete();
      }, full: true);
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
    final row =
        '${jsonEncode({'event': event, 'batchId': batchId, ...move.toJson()})}\n';
    await journal.writeAsString(row, mode: FileMode.append, flush: true);
    await _backup(() => _mirrorRow(_localMoves, row));
  }

  Future<List<(String, CullMove)>> readMoves(String? batchId) async {
    if (!await journal.exists()) {
      if (!restoredLocal || !await _localMoves.exists()) return [];
      if (await FileSystemEntity.type(_localMoves.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('备份记录无效');
      }
      final temporary = File('${journal.path}.${taskId()}.tmp');
      try {
        await temporary.create(exclusive: true);
        await temporary.writeAsBytes(
          await _localMoves.readAsBytes(),
          flush: true,
        );
        commitWithoutReplacing(temporary.path, journal.path);
      } finally {
        if (await temporary.exists()) await temporary.delete();
      }
    }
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
  Future<void> inspectPending(
    CullingSession state,
    CancellationToken token,
  ) async {
    final visited = <String>{}, legacy = <String>{};
    for (final item in state.plan.items) {
      if (state.isLocked(item)) continue;
      for (final file in [item.jpg, ...item.candidates]) {
        token.check();
        final key = file.path;
        if (visited.add(key)) {
          final previous = state.digests[key];
          if (previous == null) legacy.add(key);
          try {
            await checkSnapshot(file, state.root);
            final source = File(key);
            final stamp = (await source.stat()).changed.microsecondsSinceEpoch;
            if (previous == null ||
                !Platform.isMacOS ||
                state.verifiedChanges[key] != stamp) {
              final actual = await photoHash(source, token);
              if (previous != null && previous != actual) {
                state.problems[key] = '内容变化，请刷新项目';
              } else {
                state.digests[key] = actual;
                state.verifiedChanges[key] = stamp;
              }
            }
          } on FileSystemException {
            state.problems[key] = await File(key).exists()
                ? '文件变化，请刷新项目'
                : '文件缺失';
          }
        }
        if (legacy.contains(key) &&
            state.decisions.containsKey(item.jpg.path)) {
          state.review.add(item.jpg.path);
        }
      }
    }
  }

  Future<void> locate(
    CullingSession state,
    String path,
    File source,
    CancellationToken token,
  ) async {
    final digest = state.moved[path]?.sha256 ?? state.digests[path];
    if (state.problems[path] != '文件缺失' || digest == null) {
      throw const FormatException('缺少可核对的文件记录');
    }
    final relative =
        state.moved[path]?.destination ?? p.relative(path, from: state.root);
    validateRelative(relative);
    await _parent(state.root, p.dirname(relative), create: true);
    final target = File(p.join(state.root, relative));
    final temp = File('${target.path}.${taskId()}.tmp');
    await temp.create(exclusive: true);
    try {
      await source
          .openRead()
          .map((bytes) {
            token.check();
            return bytes;
          })
          .pipe(temp.openWrite());
      if (await photoHash(temp, token) != digest) {
        throw const FormatException('内容与原片不一致，未恢复');
      }
      final photo =
          state.moved[path]?.source ??
          [
            ...state.raws,
            ...state.plan.items.map((i) => i.jpg),
          ].firstWhere((f) => f.path == path);
      await temp.setLastModified(
        DateTime.fromMicrosecondsSinceEpoch(photo.modifiedMicros),
      );
      token.check();
      await _parent(state.root, p.dirname(relative), create: false);
      commitWithoutReplacing(temp.path, target.path);
    } finally {
      if (await temp.exists()) await temp.delete();
    }
  }

  Future<void> recover(
    CullingSession session,
    CullingStore store,
    CancellationToken token,
  ) async {
    final expected = {for (final move in session.moves) move.source.path: move};
    final recorded = await store.readMoves(session.batchId);
    final recovered = <String, CullMove>{};
    final problems = <String, String>{}, changes = <String, String>{};
    session.verifiedByMetadata = 0;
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
      final key = move.source.path;
      if (sourceType == FileSystemEntityType.notFound &&
          targetType == FileSystemEntityType.file &&
          p.equals(await File(target).resolveSymbolicLinks(), target)) {
        final file = File(target);
        final stat = await file.stat();
        final stamp = stat.changed.microsecondsSinceEpoch;
        final unchanged =
            stat.size == move.source.size &&
            stat.modified.microsecondsSinceEpoch == move.source.modifiedMicros;
        if (Platform.isMacOS &&
            event == 'moved' &&
            unchanged &&
            session.finished &&
            session.verifiedChanges[key] == stamp &&
            session.digests[key] == move.sha256) {
          session.verifiedByMetadata++;
        } else {
          final actual = await photoHash(file, token);
          if (actual != move.sha256 || !unchanged) {
            problems[key] = '已整理文件被修改';
            changes[key] = actual;
          } else {
            session.digests[key] = actual;
            session.verifiedChanges[key] = stamp;
          }
        }
        recovered[key] = move;
      } else if (sourceType == FileSystemEntityType.notFound &&
          targetType == FileSystemEntityType.notFound &&
          event == 'moved') {
        problems[key] = '文件缺失';
        recovered[key] = move;
      } else if (sourceType == FileSystemEntityType.file &&
          event == 'moved' &&
          session.finished) {
        problems[key] = '原路径被占用';
        recovered[key] = move;
      } else if (sourceType == FileSystemEntityType.file &&
          targetType == FileSystemEntityType.notFound) {
        await checkSnapshot(move.source, session.root);
        if (await photoHash(File(move.source.path), token) != move.sha256) {
          throw const FormatException('整理中断后源文件已变化');
        }
      } else {
        throw FileSystemException('整理记录无法核对，请检查源文件和目标文件', move.source.path);
      }
    }
    session.problems
      ..clear()
      ..addAll(problems);
    session.changedDigests
      ..clear()
      ..addAll(changes);
    session.acceptedEdits.removeWhere((key, digest) => changes[key] != digest);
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
    if (session.blocked) throw const FormatException('请先处理项目异常或核对旧标记');
    if (session.undoing) throw const FormatException('请先继续撤回本次整理');
    final resuming = session.continuingOrganization;
    await recover(session, store, token);
    if (session.blocked) throw const FormatException('请先处理项目异常或核对旧标记');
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
      final expected = session.digests[move.source.path];
      if (expected != null &&
          await photoHash(File(move.source.path), token) != expected) {
        throw FileSystemException('原片内容已变化，请刷新项目', move.source.path);
      }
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
        final digest = await photoHash(File(move.source.path), token);
        if (session.digests[move.source.path] != null &&
            session.digests[move.source.path] != digest) {
          throw FileSystemException('移动前原片发生变化，操作已暂停', move.source.path);
        }
        await checkSnapshot(move.source, session.root);
        await _parent(session.root, p.dirname(move.destination), create: true);
        token.check();
        final receipt = CullMove(move.source, move.destination, sha256: digest);
        await store.append('prepared', receipt, batchId: session.batchId);
        commitWithoutReplacing(move.source.path, target);
        session.moved[move.source.path] = receipt;
        await store.append('moved', receipt, batchId: session.batchId);
        session.digests[move.source.path] = digest;
        session.verifiedChanges[move.source.path] = (await File(
          target,
        ).stat()).changed.microsecondsSinceEpoch;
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
    if (await photoHash(File(target.path), token) != move.sha256) {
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
