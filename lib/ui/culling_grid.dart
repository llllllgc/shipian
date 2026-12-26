import 'package:flutter/material.dart';
import '../core/culling.dart';
import '../core/photo_preview.dart';
import '../culling_controller.dart';
import 'photo_viewer.dart';
import 'palette.dart';

class CullingGrid extends StatefulWidget {
  const CullingGrid({
    super.key,
    required this.model,
    required this.service,
    required this.position,
    required this.open,
    required this.onColumns,
    required this.enabled,
    required this.extent,
    required this.raw,
  });
  final CullingController model;
  final PhotoPreviewService service;
  final int position;
  final VoidCallback open;
  final ValueChanged<int> onColumns;
  final bool enabled, raw;
  final double extent;
  @override
  State<CullingGrid> createState() => _CullingGridState();
}

class _CullingGridState extends State<CullingGrid> {
  final scroll = ScrollController();
  (int, int, double, String)? last;
  @override
  void dispose() {
    scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final model = widget.model, state = model.session!;
      final indices = model.visible;
      final columns = ((box.maxWidth - 14) / (widget.extent + 10))
          .floor()
          .clamp(1, 18);
      widget.onColumns(columns);
      final height = (box.maxWidth - 14) / columns * .72 + 28;
      final layout = (widget.position, columns, height, model.filter);
      if (last != layout) {
        last = layout;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || last != layout || !scroll.hasClients) return;
          final top = widget.position ~/ columns * (height + 10);
          final bottom = top + height + 24;
          final target = top < scroll.offset
              ? top
              : bottom > scroll.offset + box.maxHeight
              ? bottom - box.maxHeight
              : scroll.offset;
          scroll.jumpTo(target.clamp(0.0, scroll.position.maxScrollExtent));
        });
      }
      return Scrollbar(
        controller: scroll,
        child: GridView.builder(
          controller: scroll,
          padding: const EdgeInsets.all(12),
          gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
            crossAxisCount: columns,
            mainAxisExtent: height,
            mainAxisSpacing: 10,
            crossAxisSpacing: 10,
          ),
          itemCount: indices.length,
          itemBuilder: (context, i) {
            final index = indices[i], item = state.plan.items[index];
            final file = widget.raw ? state.rawFor(item) ?? item.jpg : item.jpg;
            final decision = state.decisions[item.jpg.path];
            final selected = i == widget.position;
            return Semantics(
              selected: selected,
              button: true,
              label: file.name,
              key: ValueKey(file.path),
              onTap: widget.enabled ? () => model.select(index) : null,
              child: Listener(
                onPointerDown: widget.enabled
                    ? (event) {
                        if (event.buttons == 1 && state.index != index) {
                          model.select(index);
                        }
                      }
                    : null,
                child: GestureDetector(
                  onDoubleTap: widget.enabled
                      ? () {
                          if (state.index == index) widget.open();
                        }
                      : null,
                  child: Container(
                    padding: const EdgeInsets.all(4),
                    decoration: BoxDecoration(
                      color: selected
                          ? context.palette.selection
                          : context.palette.surface,
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        width: 1.5,
                        color: selected
                            ? context.palette.ink
                            : Colors.transparent,
                      ),
                    ),
                    child: Column(
                      children: [
                        Expanded(
                          child: ClipRRect(
                            borderRadius: BorderRadius.circular(4),
                            child: PhotoPreview(
                              entry: PreviewEntry(state.pathFor(file)),
                              service: widget.service,
                              thumbnail: true,
                              thumbnailWidth:
                                  (((box.maxWidth - 14) / columns) *
                                          MediaQuery.devicePixelRatioOf(
                                            context,
                                          ))
                                      .ceil()
                                      .clamp(160, 1024),
                            ),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Row(
                          children: [
                            if (model
                                    .smart
                                    .results[index]
                                    ?.warnings
                                    .isNotEmpty ==
                                true)
                              const Tooltip(
                                message: '待复核',
                                child: Icon(Icons.info_outline, size: 14),
                              ),
                            Expanded(
                              child: Text(
                                file.name,
                                textAlign: TextAlign.center,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(fontSize: 11),
                              ),
                            ),
                            if (decision != null)
                              Icon(
                                decision == PickDecision.keep
                                    ? Icons.check
                                    : Icons.close,
                                size: 15,
                              ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            );
          },
        ),
      );
    },
  );
}
