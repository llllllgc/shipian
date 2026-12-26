import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import '../app_controller.dart';
import '../culling_controller.dart';
import '../core/culling.dart';
import '../core/converter.dart';
import '../core/photo_preview.dart';
import 'conversion_dialog.dart';
import 'culling_dialogs.dart';
import 'culling_grid.dart';
import 'palette.dart';
import 'photo_viewer.dart';
import 'workbench.dart';
import 'workspace.dart';
import 'photo_stage.dart';
import 'photo_analysis.dart';
import 'group_eye_review.dart';
import '../core/models.dart';
import 'user_settings.dart';

class CullingHome extends StatefulWidget {
  const CullingHome({
    super.key,
    this.controller,
    this.legacyController,
    this.onOpenFolder,
  });
  final CullingController? controller;
  final PickerController? legacyController;
  final Future<void> Function(String path)? onOpenFolder;
  @override
  State<CullingHome> createState() => _CullingHomeState();
}

class _CullingHomeState extends State<CullingHome> {
  late final model = widget.controller ?? CullingController();
  final previews = PhotoPreviewService();
  final analysis = PhotoAnalysis();
  late final archive = widget.legacyController ?? PickerController();
  bool archiveMode = false, archiveLoaded = false;
  bool rawView = false, picking = false;
  bool grid = false, immersive = false, expandedChecks = true;
  double gridExtent = 150;
  int gridColumns = 1;
  void toggleGrid() {
    if (model.busy || picking || model.session == null) return;
    setState(() {
      referenceIndex = null;
      grid = !grid;
    });
  }

  void toggleImmersive() {
    if (model.session != null && !picking && !model.busy) {
      setState(() => immersive = !immersive);
    }
  }

  int? referenceIndex;
  PreviewEntry? get reference {
    final state = model.session;
    final index = referenceIndex;
    if (state == null || index == null || index >= state.plan.items.length) {
      return null;
    }
    final item = state.plan.items[index];
    final raw = state.rawFor(item);
    return PreviewEntry(state.pathFor(rawView && raw != null ? raw : item.jpg));
  }

  String? get currentPath {
    final item = model.current, session = model.session;
    if (item == null || session == null) return null;
    final raw = session.rawFor(item);
    return session.pathFor(rawView && raw != null ? raw : item.jpg);
  }

  @override
  void initState() {
    super.initState();
    model.addListener(changed);
    model.closePreviews = previews.cancelPending;
  }

  CullingSession? _shownSession;
  void changed() {
    if (!mounted) return;
    if (_shownSession != model.session) {
      if (_shownSession != null) {
        // FileImage uses the path as a cache key, even after a replacement.
        imageCache.clear();
        imageCache.clearLiveImages();
      }
      _shownSession = model.session;
    }
    if (model.busy) immersive = false;
    if (model.busy || reference == null) referenceIndex = null;
    setState(() {});
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final preferences = UserSettingsScope.valuesOf(context);
    model.autoAdvance = preferences.autoAdvance;
    model.applyScreening(preferences.screening);
  }

  void compare() {
    if (model.busy || picking) return;
    if (referenceIndex != null) {
      setState(() => referenceIndex = null);
    } else if (model.current != null && model.visible.length > 1) {
      setState(() {
        grid = false;
        referenceIndex = model.session!.index;
      });
      browse(1);
    }
  }

  void browse(int delta) {
    if (reference == null) {
      model.next(delta);
      return;
    }
    final indices = model.visible;
    final current = model.session!.index;
    var position = model.positionOf(current) + delta;
    if (current == referenceIndex) position = 0;
    if (position >= 0 &&
        position < indices.length &&
        indices[position] == referenceIndex) {
      position += delta;
    }
    if (position >= 0 && position < indices.length) {
      model.select(indices[position]);
    }
  }

  @override
  void dispose() {
    model.removeListener(changed);
    model.smart.stop();
    model.closePreviews = null;
    analysis.dispose();
    previews.close();
    if (widget.legacyController == null) archive.dispose();
    if (widget.controller == null) model.dispose();
    super.dispose();
  }

  Future<void> chooseSource() async {
    if (picking || model.busy) return;
    setState(() => picking = true);
    try {
      final folder = await getDirectoryPath(confirmButtonText: '选择源文件夹');
      if (folder != null) await model.openSource(folder);
    } catch (error) {
      if (mounted) message('$error');
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  void message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  Future<void> showLarge() async {
    if (model.busy || picking || currentPath == null) return;
    setState(() => picking = true);
    try {
      final state = model.session!;
      final indices = model.visible;
      if (indices.isEmpty) return;
      var lastIndex = model.positionOf(state.index);
      if (lastIndex < 0) lastIndex = 0;
      var lastRawMode = rawView;
      PreviewEntry entryFor(PhotoFile file) =>
          PreviewEntry(state.pathFor(file), label: file.relativePath);
      await showPhotoViewer(
        context,
        service: previews,
        entries: [
          for (final index in indices) entryFor(state.plan.items[index].jpg),
        ],
        initialIndex: lastIndex,
        onSelect: (index) => lastIndex = index,
        decisionAt: (index) =>
            state.decisions[state.plan.items[indices[index]].jpg.path],
        canDecideAt: (index) => model.canDecideAt(indices[index]),
        onDecide: (index, decision) {
          model.select(indices[index]);
          model.decide(decision);
          if (!model.autoAdvance || decision == null) return null;
          final next = model.positionOf(state.index, inList: indices);
          return next < 0 ? null : next;
        },
        rawAt: (index) {
          final item = state.plan.items[indices[index]];
          final raw = state.rawFor(item);
          return raw == null || state.isRawEntry(item) ? null : entryFor(raw);
        },
        preferRaw: lastRawMode,
        onRawModeChanged: (value) => lastRawMode = value,
      );
      if (mounted && model.session == state) {
        setState(() {
          rawView = lastRawMode;
        });
        model.select(indices[lastIndex], reveal: true);
      }
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> projectHealth() async {
    final state = model.session;
    if (state == null || model.busy || picking) return;
    final rows = {
      ...state.problems,
      for (final key in state.review)
        if (!state.problems.containsKey(key)) key: '旧版或备份标记，请查看后重新标记',
    };
    final paths = rows.keys.toList();
    setState(() => picking = true);
    try {
      final result = await showDialog<(String, String)>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('项目检查'),
          content: SizedBox(
            width: 520,
            height: 330,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (model.backupFailed) const Text('本机备份写入失败，请检查可用空间。'),
                if (model.restoredLocal) const Text('已从本机备份恢复。'),
                if (state.problems.isNotEmpty)
                  const Text('异常文件已锁定，其他照片可继续选片。恢复原件后刷新项目才能撤回整理。'),
                if (state.review.isNotEmpty)
                  const Text('旧标记已保留。请逐张查看并按 P 或 X 确认，也可按 U 清除。'),
                Expanded(
                  child: ListView.builder(
                    itemCount: paths.length,
                    itemBuilder: (context, i) {
                      final key = paths[i];
                      final relative =
                          state.moved[key]?.destination ??
                          p.relative(key, from: state.root);
                      final accepted = state.acceptedEdits.containsKey(key);
                      return ListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(relative),
                        subtitle: Text(
                          accepted ? '已确认外部修改 · 不可撤回' : rows[key]!,
                        ),
                        onTap: () => Navigator.pop(dialog, ('view', key)),
                        trailing:
                            state.changedDigests.containsKey(key) && !accepted
                            ? TextButton(
                                onPressed: () =>
                                    Navigator.pop(dialog, ('accept', key)),
                                child: const Text('确认修改…'),
                              )
                            : rows[key] == '文件缺失' &&
                                  (state.digests.containsKey(key) ||
                                      state.moved.containsKey(key))
                            ? TextButton(
                                onPressed: () =>
                                    Navigator.pop(dialog, ('locate', key)),
                                child: const Text('找回…'),
                              )
                            : null,
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('关闭'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, ('refresh', '')),
              child: const Text('刷新项目'),
            ),
          ],
        ),
      );
      if (!mounted || result == null || state != model.session) return;
      final (action, key) = result;
      if (action == 'view') {
        final index = state.plan.items.indexWhere(
          (i) => i.jpg.path == key || i.candidates.any((r) => r.path == key),
        );
        if (index >= 0) {
          setState(() {
            grid = false;
            referenceIndex = null;
            rawView = state.plan.items[index].jpg.path != key;
          });
          model.select(index, reveal: true);
        }
      } else if (action == 'refresh') {
        await model.rescan();
      } else if (action == 'locate') {
        final file = await openFile(confirmButtonText: '校验并复制回原位');
        if (file != null && mounted && state == model.session) {
          await model.locate(key, File(file.path));
          if (mounted && model.error == null) message('内容一致，已复制回原位，所选文件仍保留。');
        }
      } else if (action == 'accept') {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('保留外部修改？'),
            content: Text(
              '${state.moved[key]?.destination} 已在拾片外修改。确认后可继续整理其他照片。为保护该文件，恢复原件前仍不能撤回全部整理。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('确认修改'),
              ),
            ],
          ),
        );
        if (confirmed == true && mounted && state == model.session) {
          await model.acceptChange(key);
        }
      }
    } catch (error) {
      if (mounted) message('项目检查未完成，$error');
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> tool(String action) async {
    if (picking || model.busy) return;
    if (action == 'refresh') {
      await model.rescan();
      if (mounted && model.error == null && model.refreshSummary != null) {
        message(model.refreshSummary!);
      }
      return;
    }
    if (action == 'issues') {
      await issues();
      return;
    }
    setState(() => picking = true);
    try {
      if (action == 'preview') {
        await showPhotoViewer(context, service: previews);
      } else if (action == 'convert') {
        final session = model.session;
        final settings = await showConversionDialog(
          context,
          selectedCount: 0,
          inputRoot: session?.root,
          outputRoot: session?.root,
        );
        if (settings == null || !mounted) return;
        final legacy = widget.legacyController ?? PickerController();
        try {
          final result = legacy.convertImages(
            ConversionRequest(
              inputRoot: settings.request.inputRoot,
              outputRoot: settings.request.outputRoot,
              format: settings.request.format,
              quality: settings.request.quality,
            ),
          );
          await showDialog<void>(
            context: context,
            barrierDismissible: false,
            builder: (context) => ListenableBuilder(
              listenable: legacy,
              builder: (context, _) => PopScope(
                canPop: !legacy.busy,
                child: AlertDialog(
                  title: Text(legacy.busy ? '转换中' : '转换完成'),
                  content: SizedBox(
                    width: 360,
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        if (legacy.busy)
                          LinearProgressIndicator(
                            value: legacy.progress?.fraction,
                          ),
                        const SizedBox(height: 12),
                        Text(
                          legacy.error ??
                              (legacy.busy
                                  ? '${legacy.progress?.completed ?? 0} / ${legacy.progress?.total ?? 0}'
                                  : '${legacy.conversion?.completed ?? 0} 张 · 失败 ${legacy.conversion?.failures.length ?? 0} 张'),
                        ),
                      ],
                    ),
                  ),
                  actions: [
                    TextButton(
                      onPressed: legacy.busy
                          ? legacy.cancel
                          : () => Navigator.pop(context),
                      child: Text(legacy.busy ? '取消' : '关闭'),
                    ),
                  ],
                ),
              ),
            ),
          );
          await result;
        } finally {
          if (widget.legacyController == null) legacy.dispose();
        }
      } else if (action == 'archive') {
        await model.saveNow();
        await previews.cancelPending();
        if (!archiveLoaded && archive.plan == null) await archive.initialize();
        archiveLoaded = true;
        if (mounted) setState(() => archiveMode = true);
      }
    } catch (error) {
      if (mounted) message('$error');
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> issues() async {
    final state = model.session;
    if (state == null || model.busy || picking) return;
    final items = state.plan.items;
    final rows = [
      for (var i = 0; i < items.length; i++)
        if (state.rawFor(items[i]) == null) i,
    ];
    final raws = state.unmatchedRaw;
    final result = await showDialog<(int?, PreviewEntry?)>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('匹配异常'),
        content: SizedBox(
          width: 520,
          height: 300,
          child: ListView.builder(
            itemCount: rows.length + raws.length,
            itemBuilder: (context, index) {
              if (index < rows.length) {
                final target = rows[index];
                final item = items[target];
                return ListTile(
                  title: Text(item.jpg.relativePath),
                  subtitle: Text(
                    state.hasConflict(item)
                        ? '有多个 RAW，前往确认'
                        : '无已确认的 RAW，仅整理 JPG',
                  ),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.pop(context, (target, null)),
                );
              }
              final raw = raws[index - rows.length];
              return ListTile(
                title: Text(raw.relativePath),
                subtitle: const Text('当前未配对，点击预览 RAW'),
                trailing: const Icon(Icons.visibility_outlined),
                onTap: () => Navigator.pop(context, (
                  null,
                  PreviewEntry(state.pathFor(raw), label: raw.relativePath),
                )),
              );
            },
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (!mounted || model.session != state || result == null) return;
    final (index, preview) = result;
    if (index != null) {
      setState(() {
        referenceIndex = null;
        rawView = false;
      });
      model.select(index, reveal: true);
    } else if (preview != null) {
      await showPhotoViewer(context, service: previews, entries: [preview]);
    }
  }

  Future<void> sort() async {
    if (!model.canSort) return;
    setState(() => picking = true);
    try {
      final yes = await showCullingPreview(context, model.session!);
      if (yes == true && mounted) await model.organize();
      if (yes == true &&
          mounted &&
          model.error == null &&
          model.session!.finished &&
          UserSettingsScope.valuesOf(context).openSelectedFolder) {
        await openFolder(pickedRawFolder);
      }
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> revert() async {
    if (!model.canRevert || picking) return;
    setState(() => picking = true);
    try {
      final issues = await model.previewRevert();
      if (issues == null || !mounted) return;
      final yes = await showCullingPreview(
        context,
        model.session!,
        undo: true,
        issues: issues,
      );
      if (yes == true && mounted) await model.revertOrganization();
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> openFolder(String name) async {
    final root = model.session?.root;
    if (root == null) return;
    final path = p.join(root, name);
    try {
      if (widget.onOpenFolder != null) {
        await widget.onOpenFolder!(path);
      } else {
        await Process.run(Platform.isMacOS ? '/usr/bin/open' : 'explorer.exe', [
          path,
        ]);
      }
    } catch (_) {
      await Clipboard.setData(ClipboardData(text: path));
      if (mounted) message('文件夹路径已复制');
    }
  }

  void decide(PickDecision decision) {
    if (!picking &&
        model.session != null &&
        model.positionOf(model.session!.index) >= 0) {
      model.decide(decision);
      if (model.session!.index == referenceIndex) browse(1);
    }
  }

  @override
  Widget build(BuildContext context) => archiveMode
      ? Workbench(
          controller: archive,
          onCulling: () => setState(() => archiveMode = false),
        )
      : Shortcuts(
          shortcuts: const {
            SingleActivator(LogicalKeyboardKey.digit1): _CullAction('keep'),
            SingleActivator(LogicalKeyboardKey.keyP): _CullAction('keep'),
            SingleActivator(LogicalKeyboardKey.digit2): _CullAction('reject'),
            SingleActivator(LogicalKeyboardKey.keyU): _CullAction('clear'),
            SingleActivator(LogicalKeyboardKey.keyX): _CullAction('reject'),
            SingleActivator(LogicalKeyboardKey.arrowLeft): _CullAction(
              'previous',
            ),
            SingleActivator(LogicalKeyboardKey.arrowRight): _CullAction('next'),
            SingleActivator(LogicalKeyboardKey.arrowUp): _CullAction('up'),
            SingleActivator(LogicalKeyboardKey.arrowDown): _CullAction('down'),
            SingleActivator(LogicalKeyboardKey.keyG): _CullAction('grid'),
            SingleActivator(LogicalKeyboardKey.keyF): _CullAction('immersive'),
            SingleActivator(LogicalKeyboardKey.enter): _CullAction('open'),
            SingleActivator(LogicalKeyboardKey.keyC): _CullAction('compare'),
            SingleActivator(LogicalKeyboardKey.escape): _CullAction(
              'stopCompare',
            ),
            SingleActivator(LogicalKeyboardKey.keyZ, meta: true): _CullAction(
              'undo',
            ),
            SingleActivator(LogicalKeyboardKey.keyZ, control: true):
                _CullAction('undo'),
          },
          child: Actions(
            actions: {
              _CullAction: CallbackAction<_CullAction>(
                onInvoke: (intent) {
                  if (picking) return null;
                  switch (intent.action) {
                    case 'keep':
                      decide(PickDecision.keep);
                    case 'reject':
                      decide(PickDecision.reject);
                    case 'clear':
                      if (model.session != null &&
                          model.positionOf(model.session!.index) >= 0) {
                        model.decide(null);
                      }
                    case 'previous':
                      browse(-1);
                    case 'next':
                      browse(1);
                    case 'compare':
                      compare();
                    case 'up':
                      if (grid) browse(-gridColumns);
                    case 'down':
                      if (grid) browse(gridColumns);
                    case 'grid':
                      toggleGrid();
                    case 'immersive':
                      toggleImmersive();
                    case 'open':
                      if (grid) toggleGrid();
                    case 'stopCompare':
                      if (referenceIndex != null) {
                        setState(() => referenceIndex = null);
                      } else if (immersive) {
                        toggleImmersive();
                      } else if (grid) {
                        toggleGrid();
                      }
                    case 'undo':
                      model.undo();
                  }
                  return null;
                },
              ),
            },
            child: Focus(autofocus: true, child: _workspace()),
          ),
        );

  Future<void> clearScreening() async {
    final state = model.session;
    if (state == null || model.smart.running || picking || model.busy) return;
    setState(() => picking = true);
    try {
      final bytes = await model.smart.cacheBytes();
      if (!mounted || state != model.session) return;
      final all = await showDialog<bool>(
        context: context,
        builder: (dialog) => AlertDialog(
          title: const Text('管理初筛缓存'),
          content: Text(
            '全部项目共 ${(bytes / 1048576).toStringAsFixed(2)} MB。最多保留 90 天，分析后清理至 256 MB 以内。清除后需重新分析，原片和选片标记不受影响。',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialog),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(dialog, true),
              child: const Text('清除全部项目…'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(dialog, false),
              child: const Text('清除当前项目'),
            ),
          ],
        ),
      );
      if (!mounted || all == null || state != model.session) return;
      if (all) {
        final confirmed = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('清除所有项目的初筛缓存？'),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('确认清除全部'),
              ),
            ],
          ),
        );
        if (!mounted || confirmed != true || state != model.session) return;
      }
      referenceIndex = null;
      if (model.smart.filters.containsKey(model.filter)) model.setFilter('全部');
      if (all) {
        await model.smart.clearAll();
      } else {
        await model.smart.clearProject(state);
      }
      if (mounted) message(all ? '已清除全部初筛缓存' : '已清除当前项目的初筛缓存');
    } on FileSystemException {
      if (mounted) message('部分初筛缓存未能清除，请检查目录权限');
    } finally {
      if (mounted) setState(() => picking = false);
    }
  }

  Future<void> confirmReview() async {
    final indices = model.undecidedReview;
    if (indices.isEmpty) {
      message('当前筛选中没有可批量标记的未决定照片。');
      return;
    }
    final session = model.session, filter = model.filter;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialog) => AlertDialog(
        title: const Text('批量标记为不要？'),
        content: Text(
          '将“$filter”中 ${indices.length} 张未决定照片标为不要。已标记的照片保持不变。此操作不会移动或删除文件，整理前可以一次撤销。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialog, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialog, true),
            child: const Text('标记为不要'),
          ),
        ],
      ),
    );
    if (mounted &&
        confirmed == true &&
        model.session == session &&
        model.filter == filter) {
      model.rejectReviewed(indices);
    }
  }

  Widget _workspace() {
    final state = model.session, item = model.current;
    final enabled = !model.busy && !picking;
    final visible = model.visible;
    final position = state == null ? -1 : model.positionOf(state.index);
    final keep = model.kept;
    final reject = (state?.processed ?? 0) - keep;
    final total = state?.plan.items.length ?? 0;
    final organized = state?.organizedCount ?? 0;
    final issueCount = model.issueCount;
    final raw = item == null ? null : state!.rawFor(item);
    final referenceEntry = reference;
    final smart = model.smart;
    final onlyGroups = smart.options.enabled.isEmpty;
    return WorkspaceFrame(
      hideSidebar: immersive,
      mode: WorkspaceMode.culling,
      onSwitch: enabled ? () => tool('archive') : null,
      title: state == null ? '选片整理' : p.basename(state.root),
      toolbar: [
        if (state != null) ...[
          if (grid)
            SizedBox(
              width: 96,
              child: Slider(
                value: gridExtent,
                min: 100,
                max: 230,
                divisions: 13,
                label: '缩略图大小',
                onChanged: (value) => setState(() => gridExtent = value),
              ),
            ),
          IconButton(
            tooltip: grid ? '单张预览（G）' : '网格浏览（G）',
            onPressed: enabled ? toggleGrid : null,
            icon: Icon(grid ? Icons.crop_original : Icons.grid_view_rounded),
          ),
          IconButton(
            tooltip: immersive ? '退出沉浸（F）' : '沉浸选片（F）',
            onPressed: enabled ? toggleImmersive : null,
            icon: Icon(immersive ? Icons.fullscreen_exit : Icons.fullscreen),
          ),
          const SizedBox(width: 8),
        ],
        if (Platform.isMacOS && state != null && referenceEntry == null) ...[
          Tooltip(
            message: smart.running
                ? '暂停分析，已完成的结果会保留'
                : '在本机分析相似度、清晰度、人脸和曝光，不改变手动标记',
            child: TextButton.icon(
              icon: Icon(
                smart.running
                    ? Icons.pause_circle_outline
                    : Icons.auto_awesome_outlined,
                size: 16,
              ),
              label: Text(
                smart.running
                    ? smart.restoring
                          ? '恢复初筛 ${smart.processed}/$total'
                          : '暂停 ${smart.processed}/$total'
                    : smart.paused
                    ? '继续分析'
                    : smart.error != null || smart.failed > 0
                    ? '重试分析'
                    : smart.results.isEmpty
                    ? '智能初筛'
                    : onlyGroups
                    ? '查看相似照片'
                    : '查看待复核',
              ),
              onPressed: !enabled
                  ? null
                  : smart.running
                  ? model.pauseAnalysis
                  : () {
                      if (smart.results.isNotEmpty &&
                          !smart.paused &&
                          smart.failed == 0 &&
                          smart.error == null) {
                        model.setFilter(onlyGroups ? '相似照片' : '待复核');
                      } else {
                        model.analyzePhotos(previews);
                      }
                    },
            ),
          ),
          if (model.reviewing)
            TextButton(
              onPressed: enabled ? confirmReview : null,
              child: const Text('批量标记…'),
            ),
          const SizedBox(width: 12),
        ],
        if ((referenceEntry != null || immersive) &&
            position >= 0 &&
            model.canDecide) ...[
          TextButton.icon(
            onPressed: enabled ? () => decide(PickDecision.keep) : null,
            icon: const Icon(Icons.check, size: 17),
            label: const Text('保留'),
          ),
          TextButton.icon(
            onPressed: enabled ? () => decide(PickDecision.reject) : null,
            icon: const Icon(Icons.close, size: 17),
            label: const Text('不要'),
          ),
        ],
        if (state != null)
          Text(
            '已标记 ${state.processed} / $total${organized > 0 ? ' · 已整理 $organized' : ''}',
            style: TextStyle(fontSize: 12, color: context.palette.muted),
          ),
      ],
      sidebar: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const SidebarHeading('来源'),
          SidebarRow(
            label: '源文件夹',
            icon: Icons.folder_outlined,
            detail: state == null ? '未选择' : p.basename(state.root),
            tooltip: state?.root ?? '打开源文件夹',
            onTap: enabled ? chooseSource : null,
          ),
          if (state != null) ...[
            const SizedBox(height: 16),
            if (state.problems.isNotEmpty ||
                state.review.isNotEmpty ||
                model.backupFailed ||
                model.restoredLocal)
              SidebarRow(
                label: '项目检查',
                icon: Icons.info_outline,
                detail: model.backupFailed
                    ? '本机备份未完成'
                    : state.problems.isNotEmpty
                    ? '${state.problems.length} 个异常文件'
                    : state.review.isNotEmpty
                    ? '${state.review.length} 张待核对'
                    : '已恢复本机备份',
                onTap: enabled ? projectHealth : null,
              ),
            const SidebarHeading('照片'),
            for (final (label, icon, count) in [
              ('全部', Icons.grid_view_outlined, total),
              ('未决定', Icons.radio_button_unchecked, total - keep - reject),
              ('保留', Icons.check, keep),
              ('不要', Icons.close, reject),
              if (state.organizationScope != null)
                ('待整理', Icons.pending_actions, state.waitingCount),
            ])
              SidebarRow(
                label: label,
                icon: icon,
                count: count,
                selected: model.filter == label,
                onTap: enabled
                    ? () {
                        referenceIndex = null;
                        model.setFilter(label);
                      }
                    : null,
              ),
            if (smart.directory != null ||
                smart.results.isNotEmpty ||
                smart.paused ||
                smart.error != null) ...[
              const SizedBox(height: 12),
              InkWell(
                onTap: () => setState(() => expandedChecks = !expandedChecks),
                child: Row(
                  children: [
                    const Expanded(child: SidebarHeading('智能初筛')),
                    IconButton(
                      tooltip: '管理初筛缓存',
                      onPressed: enabled && !smart.running
                          ? clearScreening
                          : null,
                      icon: const Icon(Icons.delete_sweep_outlined, size: 15),
                    ),
                    Icon(
                      expandedChecks ? Icons.expand_less : Icons.expand_more,
                      size: 16,
                      color: context.palette.muted,
                    ),
                  ],
                ),
              ),
              if (expandedChecks) ...[
                if (smart.filters.containsKey('待分析'))
                  const Text('分组为暂时结果，继续分析后更新。'),
                if (smart.reused > 0)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 0, 6),
                    child: Text(
                      '已复用 ${smart.reused} 张',
                      style: TextStyle(
                        fontSize: 11,
                        color: context.palette.muted,
                      ),
                    ),
                  ),
                if (smart.error != null)
                  Text(
                    smart.error!,
                    style: TextStyle(fontSize: 12, color: context.palette.red),
                  ),
                for (final entry in smart.filters.entries)
                  SidebarRow(
                    label: entry.key,
                    count: entry.value.length,
                    selected: model.filter == entry.key,
                    icon: switch (entry.key) {
                      '待复核' => Icons.fact_check_outlined,
                      '未发现异常' => Icons.check_circle_outline,
                      '单人闭眼' => Icons.visibility_off_outlined,
                      '合照闭眼' => Icons.groups_outlined,
                      '疑似虚焦' => Icons.blur_on,
                      '严重过曝' => Icons.wb_sunny_outlined,
                      '严重欠曝' => Icons.dark_mode_outlined,
                      '相似照片' => Icons.collections_outlined,
                      '当前组' => Icons.filter_frames_outlined,
                      _ => Icons.info_outline,
                    },
                    onTap: enabled
                        ? () {
                            referenceIndex = null;
                            model.setFilter(entry.key);
                          }
                        : null,
                  ),
              ],
            ],
            if (issueCount > 0)
              SidebarRow(
                label: '匹配异常',
                icon: Icons.rule_outlined,
                count: issueCount,
                onTap: enabled ? issues : null,
              ),
          ],
        ],
      ),
      tools: Column(
        children: [
          SidebarRow(
            label: '图片预览',
            icon: Icons.visibility_outlined,
            onTap: enabled ? () => tool('preview') : null,
          ),
          SidebarRow(
            label: 'RAW 转图片',
            icon: Icons.transform,
            onTap: enabled ? () => tool('convert') : null,
          ),
          if (state != null)
            SidebarRow(
              label: '刷新项目',
              icon: Icons.refresh,
              onTap: enabled ? () => tool('refresh') : null,
            ),
        ],
      ),
      notice: model.error == null
          ? null
          : Padding(
              padding: const EdgeInsets.all(12),
              child: SelectableText(
                model.error!,
                style: TextStyle(color: context.palette.red, fontSize: 12),
              ),
            ),
      content: state == null
          ? model.busy
                ? Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const CircularProgressIndicator(),
                        const SizedBox(height: 12),
                        Text(
                          model.completed > 0
                              ? '正在核对第 ${model.completed} 个文件'
                              : '正在读取项目…',
                        ),
                        TextButton(
                          onPressed: model.cancel,
                          child: const Text('取消'),
                        ),
                      ],
                    ),
                  )
                : WorkspaceEmpty(
                    title: '打开照片文件夹',
                    hint: '选择存放 JPG / RAW 的文件夹，开始逐张选片。',
                    action: FilledButton.icon(
                      onPressed: enabled ? chooseSource : null,
                      icon: const Icon(Icons.folder_open_outlined, size: 16),
                      label: const Text('选择源文件夹'),
                    ),
                  )
          : Row(
              key: ObjectKey(state),
              children: [
                Expanded(
                  child: position < 0
                      ? WorkspaceEmpty(
                          title: '没有${model.filter}的照片',
                          hint: model.filter == '待复核'
                              ? '已启用的检查未发现明显问题。可在设置中调整初筛偏好。'
                              : '可以在侧栏查看全部照片。',
                          action: TextButton(
                            onPressed: () => model.setFilter('全部'),
                            child: const Text('显示全部'),
                          ),
                        )
                      : grid
                      ? CullingGrid(
                          onColumns: (count) => gridColumns = count,
                          model: model,
                          service: previews,
                          position: position,
                          enabled: enabled,
                          open: toggleGrid,
                          extent: gridExtent,
                          raw: rawView,
                        )
                      : Column(
                          children: [
                            Expanded(
                              child: PhotoStage(
                                entry: PreviewEntry(currentPath!),
                                service: previews,
                                reference: referenceEntry,
                                analysis: referenceEntry == null
                                    ? analysis
                                    : null,
                                onCompare:
                                    enabled &&
                                        (referenceEntry != null ||
                                            visible.length > 1)
                                    ? compare
                                    : null,
                                showingRaw:
                                    state.isRawEntry(item!) ||
                                    (rawView && raw != null),
                                onFormat: raw == null || state.isRawEntry(item)
                                    ? null
                                    : (value) =>
                                          setState(() => rawView = value),
                                onExpand: enabled ? showLarge : null,
                              ),
                            ),
                            if (!immersive)
                              Filmstrip(
                                position: position,
                                count: visible.length,
                                prefetchAt: (i) {
                                  final photo = state.plan.items[visible[i]];
                                  final source = rawView
                                      ? state.rawFor(photo) ?? photo.jpg
                                      : photo.jpg;
                                  return PreviewEntry(state.pathFor(source));
                                },
                                service: previews,
                                entryAt: (i) {
                                  final jpg = state.plan.items[visible[i]].jpg;
                                  return PreviewEntry(
                                    state.pathFor(jpg),
                                    label: jpg.relativePath,
                                  );
                                },
                                onSelect: enabled
                                    ? (i) => model.select(visible[i])
                                    : null,
                                reviewAt: (i) =>
                                    smart
                                        .results[visible[i]]
                                        ?.warnings
                                        .isNotEmpty ??
                                    false,
                                markAt: (i) => switch (state.decisions[state
                                    .plan
                                    .items[visible[i]]
                                    .jpg
                                    .path]) {
                                  PickDecision.keep => Icons.check,
                                  PickDecision.reject => Icons.close,
                                  null => null,
                                },
                              ),
                          ],
                        ),
                ),
                if (!immersive && referenceEntry == null) ...[
                  const VerticalDivider(width: 1),
                  SizedBox(
                    width: MediaQuery.sizeOf(context).width < 1150 ? 204 : 244,
                    child: _decisions(showPhoto: position >= 0),
                  ),
                ],
              ],
            ),
    );
  }

  Widget _decisions({required bool showPhoto}) {
    final state = model.session!,
        item = model.current!,
        decision = state.decisions[item.jpg.path];
    final displayed = rawView ? state.rawFor(item) ?? item.jpg : item.jpg;
    final locked = state.isLocked(item);
    final lockedRaws = locked ? const <String>{} : model.lockedRaws;
    return ColoredBox(
      color: context.palette.panel,
      child: Padding(
        padding: EdgeInsets.all(
          MediaQuery.sizeOf(context).width < 1150 ? 14 : 18,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (showPhoto) ...[
                      Text(
                        '照片信息',
                        style: TextStyle(
                          color: context.palette.muted,
                          fontWeight: FontWeight.w600,
                          fontSize: 12,
                        ),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        displayed.name,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        formatBytes(displayed.size),
                        style: TextStyle(
                          fontSize: 12,
                          color: context.palette.muted,
                        ),
                      ),
                      const SizedBox(height: 16),
                      const Divider(),
                      const SizedBox(height: 16),
                      if (state.review.contains(item.jpg.path))
                        const Text('旧标记待核对 · P / X 确认，U 清除'),
                      Text(
                        locked
                            ? (state.finished ? '已整理' : '整理已锁定')
                            : decision == null
                            ? '未决定'
                            : decision == PickDecision.keep
                            ? '已标记保留'
                            : '已标记不要',
                        style: TextStyle(
                          fontSize: 12,
                          color: context.palette.muted,
                        ),
                      ),
                      const SizedBox(height: 10),
                      if (!locked && !state.undoing) ...[
                        Tooltip(
                          message: '保留（1 / P）',
                          child: FilledButton.icon(
                            onPressed: model.canDecide && !picking
                                ? () => decide(PickDecision.keep)
                                : null,
                            icon: const Icon(Icons.check, size: 20),
                            label: const Text('保留'),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Tooltip(
                          message: '不要（2 / X）',
                          child: OutlinedButton.icon(
                            onPressed: model.canDecide && !picking
                                ? () => decide(PickDecision.reject)
                                : null,
                            icon: const Icon(Icons.close, size: 20),
                            label: const Text('不要'),
                          ),
                        ),
                        TextButton.icon(
                          onPressed: model.canUndo && !picking
                              ? model.undo
                              : null,
                          icon: const Icon(Icons.undo, size: 17),
                          label: const Text('撤销'),
                        ),
                      ],
                      if (!state.isRawEntry(item)) ...[
                        const SizedBox(height: 18),
                        Text(
                          '对应 RAW',
                          style: TextStyle(
                            fontSize: 12,
                            color: context.palette.muted,
                          ),
                        ),
                        const SizedBox(height: 8),
                        if (item.candidates.length > 1)
                          DropdownButton<String>(
                            isExpanded: true,
                            value: state.skippedRaw.contains(item.jpg.path)
                                ? ''
                                : item.raw?.path,
                            hint: const Text(
                              '选择 RAW',
                              style: TextStyle(fontSize: 12),
                            ),
                            items: [
                              for (final raw in item.candidates)
                                DropdownMenuItem(
                                  value: raw.path,
                                  enabled: !lockedRaws.contains(raw.path),
                                  child: Text(
                                    '${raw.relativePath}${lockedRaws.contains(raw.path) ? '（已整理）' : ''}',
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(fontSize: 12),
                                  ),
                                ),
                              const DropdownMenuItem(
                                value: '',
                                child: Text(
                                  '仅整理 JPG',
                                  style: TextStyle(fontSize: 12),
                                ),
                              ),
                            ],
                            onChanged: model.canDecide
                                ? (value) => model.chooseRaw(
                                    value == '' ? null : value,
                                  )
                                : null,
                          )
                        else
                          Text(
                            item.raw?.relativePath ?? '未找到',
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              color: item.raw == null
                                  ? context.palette.amber
                                  : context.palette.ink,
                            ),
                          ),
                      ],
                    ],
                    if (showPhoto) ...[
                      const SizedBox(height: 12),
                      const Divider(),
                      const SizedBox(height: 6),
                      if (model.smart.filters['分析失败']?.contains(state.index) ==
                          true)
                        const Text('分析失败，请重试或手动检查'),
                      if (model.smart.results[state.index]
                          case final result?) ...[
                        if (result.warnings.isNotEmpty) ...[
                          const Text(
                            '待复核',
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                          const SizedBox(height: 5),
                          Text(
                            result.reason,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.5,
                              color: context.palette.amber,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            PreviewEntry(item.jpg.path).isRaw
                                ? '基于 RAW 预览，原片可能仍有细节'
                                : '基于 JPG 预览',
                            style: TextStyle(
                              fontSize: 11,
                              color: context.palette.muted,
                            ),
                          ),
                        ] else
                          Text(
                            model.smart.options.enabled.isEmpty
                                ? '仅相似分组'
                                : result.unknownFaces > 0
                                ? '眼部检查不完整'
                                : '已启用的检查未发现异常',
                            style: TextStyle(
                              fontSize: 12,
                              color: context.palette.muted,
                            ),
                          ),
                        if (result.groupEyesEnabled) ...[
                          const SizedBox(height: 5),
                          Text(
                            result.eyeSummary,
                            style: TextStyle(
                              fontSize: 12,
                              height: 1.5,
                              color: context.palette.muted,
                            ),
                          ),
                          if (result.blinks.isNotEmpty)
                            TextButton.icon(
                              onPressed: model.busy || picking
                                  ? null
                                  : () => showGroupEyeReview(
                                      context,
                                      result,
                                      previews,
                                      (index) => PreviewEntry(
                                        state.pathFor(
                                          state.plan.items[index].jpg,
                                        ),
                                      ),
                                    ),
                              icon: const Icon(
                                Icons.center_focus_strong,
                                size: 15,
                              ),
                              label: const Text(
                                '定位疑似闭眼人物',
                                style: TextStyle(fontSize: 12),
                              ),
                            ),
                        ],
                        if (result.group.length > 1)
                          TextButton(
                            onPressed: model.busy || picking
                                ? null
                                : () {
                                    if (model.filter == '当前组') {
                                      model.setFilter('全部');
                                    } else {
                                      model.showGroup(result.group);
                                    }
                                  },
                            child: Text(
                              model.filter == '当前组'
                                  ? '退出同组查看'
                                  : '查看同组 ${result.group.length} 张',
                              style: const TextStyle(fontSize: 12),
                            ),
                          ),
                        const SizedBox(height: 8),
                        const Divider(),
                      ],
                      if (!grid)
                        PhotoAnalysisPanel(
                          analysis: analysis,
                          raw: PreviewEntry(displayed.path).isRaw,
                        ),
                    ],
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
            if (model.busy) ...[
              LinearProgressIndicator(
                value: model.total == 0 ? null : model.completed / model.total,
              ),
              const SizedBox(height: 10),
              Text(
                model.reverting
                    ? '撤回 ${model.completed} / ${model.total}'
                    : model.sorting
                    ? '整理 ${model.completed} / ${model.total}'
                    : model.completed > 0
                    ? '正在核对第 ${model.completed} 个文件'
                    : '读取中…',
                style: const TextStyle(fontSize: 12),
              ),
              TextButton(onPressed: model.cancel, child: const Text('取消')),
            ] else if (state.undoing)
              FilledButton(
                onPressed: model.canRevert && !picking ? revert : null,
                child: const Text('继续撤回'),
              )
            else ...[
              if (state.finished &&
                  state.organizedCount < state.plan.items.length)
                PopupMenuButton<String>(
                  tooltip: '打开整理目录',
                  onSelected: openFolder,
                  itemBuilder: (_) => [
                    for (final folder in state.folders)
                      PopupMenuItem(value: folder, child: Text(folder)),
                  ],
                  child: const Padding(
                    padding: EdgeInsets.symmetric(vertical: 8),
                    child: Text('打开整理目录', textAlign: TextAlign.center),
                  ),
                ),
              if (state.finished &&
                  state.organizedCount == state.plan.items.length)
                for (final folder in state.folders)
                  TextButton.icon(
                    onPressed: () => openFolder(folder),
                    icon: const Icon(Icons.folder_open_outlined, size: 17),
                    label: Text(folder),
                  ),
              if (state.finished)
                TextButton.icon(
                  onPressed: model.canRevert && !picking ? revert : null,
                  icon: const Icon(Icons.undo, size: 17),
                  label: Text(state.undoLabel),
                ),
              if (state.organizedCount < state.plan.items.length) ...[
                if (!model.canSort && !picking)
                  Text(
                    '标记照片并确认 RAW 后即可整理。',
                    style: TextStyle(
                      fontSize: 12,
                      color: context.palette.muted,
                    ),
                  ),
                FilledButton.icon(
                  onPressed: model.canSort && !picking ? sort : null,
                  icon: const Icon(Icons.folder_copy_outlined, size: 18),
                  label: Text(state.continuingOrganization ? '继续整理' : '整理文件'),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _CullAction extends Intent {
  const _CullAction(this.action);
  final String action;
}
