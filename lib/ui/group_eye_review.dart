import 'dart:math' as math;
import 'package:flutter/material.dart';
import '../core/photo_preview.dart';
import '../core/smart_culling.dart';
import 'palette.dart';
import 'photo_viewer.dart';

Future<void> showGroupEyeReview(
  BuildContext context,
  SmartResult result,
  PhotoPreviewService service,
  PreviewEntry Function(int) entryAt,
) {
  final suspects = result.blinks.toList();
  final current = entryAt(result.photo.index);
  var position = 0;
  return showDialog<void>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, update) {
        final blink = suspects[position];
        final reference = blink.index == null ? null : entryAt(blink.index!);
        Widget pane(String title, PreviewEntry entry, GroupFace face) =>
            Expanded(
              child: Column(
                children: [
                  Text(
                    '$title · ${entry.name}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 12),
                  ),
                  const SizedBox(height: 6),
                  Expanded(
                    child: _FacePreview(
                      entry,
                      service,
                      face,
                      entry == current ? result.photo.ratio : blink.ratio!,
                      zoom: true,
                    ),
                  ),
                ],
              ),
            );
        return Dialog(
          child: SizedBox(
            width: 680,
            height: 610,
            child: Padding(
              padding: const EdgeInsets.all(18),
              child: Column(
                children: [
                  Row(
                    children: [
                      const Expanded(
                        child: Text(
                          '合照闭眼复核',
                          style: TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 16,
                          ),
                        ),
                      ),
                      IconButton(
                        tooltip: '上一位',
                        onPressed: position == 0
                            ? null
                            : () => update(() => position--),
                        icon: const Icon(Icons.chevron_left),
                      ),
                      Text('${position + 1} / ${suspects.length}'),
                      IconButton(
                        tooltip: '下一位',
                        onPressed: position + 1 == suspects.length
                            ? null
                            : () => update(() => position++),
                        icon: const Icon(Icons.chevron_right),
                      ),
                      const SizedBox(width: 12),
                      IconButton(
                        tooltip: '关闭',
                        onPressed: () => Navigator.pop(context),
                        icon: const Icon(Icons.close),
                      ),
                    ],
                  ),
                  const SizedBox(height: 10),
                  Expanded(
                    flex: 5,
                    child: _FacePreview(
                      current,
                      service,
                      blink.face,
                      result.photo.ratio,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Expanded(
                    flex: 6,
                    child: Row(
                      children: [
                        pane('当前', current, blink.face),
                        if (reference != null) ...[
                          const SizedBox(width: 12),
                          pane('同组参考', reference, blink.reference!),
                        ],
                      ],
                    ),
                  ),
                  const SizedBox(height: 10),
                  Text(
                    reference == null
                        ? '没有同组参照，请确认是否为眯眼或有意闭眼。'
                        : '参考图按人脸位置和大小匹配，请确认是否为同一人。',
                    style: TextStyle(
                      fontSize: 12,
                      color: context.palette.muted,
                    ),
                  ),
                ],
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _FacePreview extends StatelessWidget {
  const _FacePreview(
    this.entry,
    this.service,
    this.face,
    this.photoRatio, {
    this.zoom = false,
  });
  final PreviewEntry entry;
  final PhotoPreviewService service;
  final GroupFace face;
  final bool zoom;
  final double photoRatio;

  @override
  Widget build(BuildContext context) => ColoredBox(
    color: Palette.canvas,
    child: LayoutBuilder(
      builder: (context, limits) {
        final size = limits.biggest;
        final ratio = photoRatio;
        final scale = zoom
            ? math.min(
                size.width / (ratio * face.width * 1.8),
                size.height / (face.height * 1.8),
              )
            : math.min(size.width / ratio, size.height);
        final width = scale * ratio;
        final left = size.width / 2 - width * (zoom ? face.x : .5);
        final top = size.height / 2 - scale * (zoom ? face.y : .5);
        return Stack(
          clipBehavior: Clip.hardEdge,
          children: [
            Positioned(
              left: left,
              top: top,
              width: width,
              height: scale,
              child: PhotoPreview(entry: entry, service: service),
            ),
            if (!zoom)
              Positioned(
                left: left + width * (face.x - face.width / 2) - 3,
                top: top + scale * (face.y - face.height / 2) - 3,
                width: width * face.width + 6,
                height: scale * face.height + 6,
                child: DecoratedBox(
                  key: const ValueKey('blink-frame'),
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.white, width: 2),
                    borderRadius: BorderRadius.circular(4),
                    boxShadow: const [
                      BoxShadow(
                        color: Colors.black87,
                        blurRadius: 2,
                        blurStyle: BlurStyle.outer,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}
