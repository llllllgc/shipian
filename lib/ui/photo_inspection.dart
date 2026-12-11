import 'dart:ui' as ui;
import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../core/models.dart';
import '../core/photo_preview.dart';
import 'palette.dart';
import 'user_settings.dart';
import '../user_settings.dart';

/// A temporary, one-source-pixel-per-display-pixel view of the hovered photo.
/// The fitted preview remains mounted while the original is loading.
class PhotoInspection extends StatefulWidget {
  const PhotoInspection({
    super.key,
    required this.entry,
    required this.service,
    required this.transform,
    required this.child,
  });
  final PreviewEntry entry;
  final PhotoPreviewService service;
  final TransformationController transform;
  final Widget child;

  @override
  State<PhotoInspection> createState() => _PhotoInspectionState();
}

class _PhotoInspectionState extends State<PhotoInspection>
    with WidgetsBindingObserver {
  bool hovered = false, held = false;
  Offset pointer = Offset.zero;
  CancellationToken? token;
  ui.Image? detail;
  bool detailReady = false;
  Timer? cacheExpiry;
  (String, int, int)? cachedSource;
  UserPreferences preferences = const UserPreferences();
  String? error;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addEarlyKeyEventHandler(handleKey);
  }

  @override
  void didUpdateWidget(PhotoInspection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.entry.path != widget.entry.path ||
        oldWidget.service != widget.service) {
      clear();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    preferences = UserSettingsScope.valuesOf(context);
    if (!preferences.keepDetailCache && !held) dropDetail();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) stop();
  }

  @override
  void didChangeViewFocus(ui.ViewFocusEvent event) {
    if (event.state == ui.ViewFocusState.unfocused) stop();
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(handleKey);
    WidgetsBinding.instance.removeObserver(this);
    clear();
    super.dispose();
  }

  void clear() {
    token?.cancelled = true;
    token = null;
    dropDetail();
    held = false;
    error = null;
  }

  void dropDetail() {
    cacheExpiry?.cancel();
    cacheExpiry = null;
    detail?.dispose();
    detail = null;
    detailReady = false;
    cachedSource = null;
  }

  void stop() {
    if (!held) return;
    setState(() {
      token?.cancelled = true;
      token = null;
      held = false;
      error = null;
      if (preferences.keepDetailCache &&
          detailReady &&
          detail != null &&
          detail!.width * detail!.height * 4 <= 128 * 1024 * 1024) {
        cacheExpiry?.cancel();
        cacheExpiry = Timer(const Duration(seconds: 10), () {
          if (mounted && !held) setState(dropDetail);
        });
      } else {
        dropDetail();
      }
    });
    widget.transform.value = Matrix4.identity();
  }

  KeyEventResult handleKey(KeyEvent event) {
    if (event.logicalKey != LogicalKeyboardKey.space) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent && held) {
      stop();
      return KeyEventResult.handled;
    }
    if (held) return KeyEventResult.handled;
    final keyboard = HardwareKeyboard.instance;
    final editing = FocusManager.instance.primaryFocus?.context
        ?.findAncestorWidgetOfExactType<EditableText>();
    if (event is! KeyDownEvent ||
        !hovered ||
        ModalRoute.of(context)?.isCurrent == false ||
        editing != null ||
        keyboard.isControlPressed ||
        keyboard.isMetaPressed ||
        keyboard.isAltPressed) {
      return KeyEventResult.ignored;
    }
    cacheExpiry?.cancel();
    setState(() {
      held = true;
      detailReady = false;
    });
    loadDetail();
    return KeyEventResult.handled;
  }

  Future<void> loadDetail() async {
    final request = CancellationToken();
    token = request;
    ui.Image? image;
    try {
      final source = File(widget.entry.path);
      if (await FileSystemEntity.type(source.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('图片不存在或无法读取');
      }
      final real = await source.resolveSymbolicLinks();
      final stat = await source.stat();
      request.check();
      final signature = (real, stat.size, stat.modified.microsecondsSinceEpoch);
      if (detail != null && cachedSource == signature) {
        if (mounted && token == request) setState(() => detailReady = true);
        return;
      }
      dropDetail();
      final file = await widget.service.load(
        widget.entry,
        request,
        fullResolution: true,
      );
      final bytes = await file.readAsBytes();
      request.check();
      final codec = await ui.instantiateImageCodec(bytes);
      try {
        image = (await codec.getNextFrame()).image;
      } finally {
        codec.dispose();
      }
      request.check();
      final after = await source.stat();
      if ((
            await source.resolveSymbolicLinks(),
            after.size,
            after.modified.microsecondsSinceEpoch,
          ) !=
          signature) {
        throw const FormatException('图片已变化，请重新打开');
      }
      if (!mounted || token != request) return;
      setState(() {
        detail = image;
        detailReady = true;
        cachedSource = signature;
      });
      image = null; // The widget now owns the decoded image.
    } on TaskCancelled {
      // Releasing Space, switching photos or closing ends this request.
    } catch (exception) {
      if (mounted && token == request) {
        setState(() => error = '$exception');
      }
    } finally {
      image?.dispose();
    }
  }

  Rect detailRect(Size viewport, double pixelRatio) {
    final image = detail!;
    final source = Size(image.width.toDouble(), image.height.toDouble());
    final fitted = Alignment.center.inscribe(
      applyBoxFit(BoxFit.contain, source, viewport).destination,
      Offset.zero & viewport,
    );
    final scene = widget.transform.toScene(pointer);
    final x = ((scene.dx - fitted.left) / fitted.width).clamp(0.0, 1.0);
    final y = ((scene.dy - fitted.top) / fitted.height).clamp(0.0, 1.0);
    final width = source.width / pixelRatio;
    final height = source.height / pixelRatio;
    // Keep the inspected point under the pointer, stopping at the image edges.
    final left = width <= viewport.width
        ? (viewport.width - width) / 2
        : (pointer.dx - x * width).clamp(viewport.width - width, 0.0);
    final top = height <= viewport.height
        ? (viewport.height - height) / 2
        : (pointer.dy - y * height).clamp(viewport.height - height, 0.0);
    return Rect.fromLTWH(left, top, width, height);
  }

  @override
  Widget build(BuildContext context) => MouseRegion(
    cursor: held ? SystemMouseCursors.precise : MouseCursor.defer,
    onEnter: (event) => setState(() {
      hovered = true;
      pointer = event.localPosition;
    }),
    onHover: (event) {
      pointer = event.localPosition;
      if (held) setState(() {});
    },
    onExit: (_) {
      stop();
      setState(() => hovered = false);
    },
    child: LayoutBuilder(
      builder: (context, constraints) {
        final viewport = constraints.biggest;
        final ratio = MediaQuery.devicePixelRatioOf(context);
        return Stack(
          fit: StackFit.expand,
          clipBehavior: Clip.hardEdge,
          children: [
            IgnorePointer(ignoring: held, child: widget.child),
            if (held && detailReady && detail != null) ...[
              const ColoredBox(color: Palette.canvas),
              Positioned.fromRect(
                rect: detailRect(viewport, ratio),
                child: RawImage(
                  key: const ValueKey('original-photo-detail'),
                  image: detail,
                  scale: ratio,
                  fit: BoxFit.fill,
                  filterQuality: FilterQuality.none,
                ),
              ),
            ],
            if ((hovered && preferences.showHints) || held)
              Positioned(
                left: 12,
                bottom: 12,
                child: IgnorePointer(
                  child: Tooltip(
                    message: error ?? '',
                    child: Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 6,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.black.withValues(alpha: .72),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        !held
                            ? '按住空格查看原图细节'
                            : error != null
                            ? '无法载入原图细节，松开空格继续浏览'
                            : !detailReady
                            ? '正在载入原图细节…'
                            : '原图 100%',
                        style: const TextStyle(
                          color: Colors.white70,
                          fontSize: 12,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  );
}
