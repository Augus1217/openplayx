import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Marks where the lower player controls begin, whose height depends on the
/// layout, the text size and the buttons shown. Reports the global position
/// of its top left after it was painted at a new place, and null once it is
/// gone.
class ControlsTopMarker extends SingleChildRenderObjectWidget {
  const ControlsTopMarker({super.key, required this.onChanged, super.child});

  final ValueChanged<Offset?> onChanged;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderControlsTopMarker(onChanged);

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) =>
      (renderObject as _RenderControlsTopMarker).onChanged = onChanged;
}

class _RenderControlsTopMarker extends RenderProxyBox {
  _RenderControlsTopMarker(this.onChanged);

  ValueChanged<Offset?> onChanged;

  @override
  void paint(PaintingContext context, Offset offset) {
    super.paint(context, offset);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (attached && hasSize) onChanged(localToGlobal(Offset.zero));
    });
  }

  @override
  void detach() {
    super.detach();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!attached) onChanged(null);
    });
  }
}
