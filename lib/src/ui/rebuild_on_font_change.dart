import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// Builds [child] anew when a font finishes loading.
///
/// Needed below an [IntrinsicHeight], as in timeline rows: `RenderParagraph`
/// keeps its intrinsic size from before the font arrived, so the row stays too
/// low for the text and overflows. New render objects measure again.
class RebuildOnFontChange extends StatefulWidget {
  final Widget child;

  const RebuildOnFontChange({super.key, required this.child});

  @override
  State<RebuildOnFontChange> createState() => _RebuildOnFontChangeState();
}

class _RebuildOnFontChangeState extends State<RebuildOnFontChange> {
  int _generation = 0;
  bool _isScheduled = false;

  @override
  void initState() {
    super.initState();
    PaintingBinding.instance.systemFonts.addListener(_scheduleRebuild);
  }

  @override
  void dispose() {
    PaintingBinding.instance.systemFonts.removeListener(_scheduleRebuild);
    super.dispose();
  }

  /// The notification can arrive while a frame is being built.
  void _scheduleRebuild() {
    if (_isScheduled) return;
    _isScheduled = true;
    SchedulerBinding.instance.scheduleFrameCallback((_) {
      _isScheduled = false;
      if (mounted) setState(() => _generation++);
    });
  }

  @override
  Widget build(BuildContext context) =>
      KeyedSubtree(key: ValueKey(_generation), child: widget.child);
}
