import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show listEquals;
import '../core/models.dart';
import '../core/photo_preview.dart';
import 'user_settings.dart';

/// Warms only adjacent full-size display previews, after the visible photo has
/// queued its request. These jobs use the existing background decode priority.
class AdjacentPhotoPreloader extends StatefulWidget {
  const AdjacentPhotoPreloader({
    super.key,
    required this.entries,
    required this.service,
    required this.child,
  });
  final List<PreviewEntry> entries;
  final PhotoPreviewService service;
  final Widget child;
  @override
  State<AdjacentPhotoPreloader> createState() => _AdjacentPhotoPreloaderState();
}

class _AdjacentPhotoPreloaderState extends State<AdjacentPhotoPreloader> {
  CancellationToken? token;
  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    schedule();
  }

  @override
  void didUpdateWidget(AdjacentPhotoPreloader oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.service != oldWidget.service ||
        !listEquals(
          widget.entries.map((entry) => entry.path).toList(),
          oldWidget.entries.map((entry) => entry.path).toList(),
        )) {
      schedule();
    }
  }

  void schedule() {
    token?.cancelled = true;
    if (!UserSettingsScope.valuesOf(context).preloadAdjacent) return;
    final request = token = CancellationToken();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || request.cancelled) return;
      for (final entry in widget.entries) {
        unawaited(warm(entry, request));
      }
    });
  }

  Future<void> warm(PreviewEntry entry, CancellationToken request) async {
    try {
      final file = await widget.service.load(entry, request, thumbnail: true);
      if (!mounted || request.cancelled) return;
      await precacheImage(
        ResizeImage(FileImage(file), width: 2560),
        context,
        onError: (_, _) {},
      );
    } catch (_) {
      // A speculative preview never interrupts the foreground photo or scan.
    }
  }

  @override
  void dispose() {
    token?.cancelled = true;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
