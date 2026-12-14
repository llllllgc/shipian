import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import '../core/culling.dart';
import '../core/models.dart';
import 'palette.dart';

Future<bool?> showCullingPreview(
  BuildContext context,
  CullingSession session, {
  bool undo = false,
  Map<String, String> issues = const {},
}) {
  final resuming = session.continuingOrganization;
  final ready = undo || resuming ? const <String>{} : session.readyPaths;
  final moves = undo
      ? session.moved.values.toList()
      : resuming
      ? session.pendingMoves
      : session.movesFor(ready);
  final deferred =
      session.plan.items.length - session.organizedCount - ready.length;
  final groups = {
    for (final folder in session.folders)
      folder: moves
          .where((move) => p.split(move.destination).first == folder)
          .toList(),
  };
  return showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(undo ? session.undoLabel : '整理文件'),
      content: SizedBox(
        width: 560,
        height: 400,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SelectableText(
              session.root,
              style: TextStyle(fontSize: 12, color: context.palette.muted),
            ),
            const SizedBox(height: 12),
            if (!undo) ...[
              for (final group in groups.entries)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    '${group.key} · ${group.value.length} 个文件 · ${formatBytes(group.value.fold<int>(0, (sum, move) => sum + move.source.size))}',
                  ),
                ),
              if (!resuming && deferred > 0)
                Text(
                  '本次整理 ${ready.length} 张，另有 $deferred 张留待处理。',
                  style: TextStyle(fontSize: 12, color: context.palette.muted),
                ),
              if (session.unmatchedRaw.isNotEmpty)
                Text(
                  '${session.unmatchedRaw.length} 个未配对 RAW 留在原处。',
                  style: TextStyle(fontSize: 12, color: context.palette.muted),
                ),
            ] else
              Text(
                issues.isEmpty
                    ? '将 ${moves.length} 个文件移回以下原位置。'
                    : '${issues.length} 个项目需要处理，核对通过后可撤回。',
              ),
            const SizedBox(height: 12),
            const Divider(),
            Expanded(
              child: ListView.builder(
                itemCount: moves.length,
                itemBuilder: (context, index) {
                  final move = moves[index];
                  final from = undo
                      ? move.destination
                      : move.source.relativePath;
                  final to = undo ? move.source.relativePath : move.destination;
                  return Padding(
                    padding: const EdgeInsets.symmetric(vertical: 9),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(from, style: const TextStyle(fontSize: 12)),
                        Text(
                          '→ $to · ${formatBytes(move.source.size)}',
                          style: TextStyle(
                            fontSize: 12,
                            color: context.palette.muted,
                          ),
                        ),
                        if (issues[move.source.relativePath] != null)
                          SelectableText(
                            issues[move.source.relativePath]!,
                            style: TextStyle(
                              fontSize: 12,
                              color: context.palette.red,
                            ),
                          ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('返回'),
        ),
        FilledButton(
          onPressed: issues.isEmpty ? () => Navigator.pop(context, true) : null,
          child: Text(undo ? (session.undoing ? '继续撤回' : '确认撤回') : '开始整理'),
        ),
      ],
    ),
  );
}
