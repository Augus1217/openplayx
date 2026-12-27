import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// How the active player video is currently presented on screen.
enum PlayerPictureKind {
  /// No video surface is mounted yet, or the control is outside a player.
  none,

  /// Drawn as a Flutter texture, which fragment shaders can sample.
  texture,

  /// Drawn by a native platform view (iOS/iPadOS video, macOS HDR, libVLC),
  /// which only the OS compositor can sample.
  native,
}

/// Tells the controls how the picture below them is drawn. Shaders see a
/// video drawn as a texture, while a native view needs system-composited glass.
class PlayerPictureScope
    extends InheritedNotifier<ValueNotifier<PlayerPictureKind>> {
  const PlayerPictureScope({
    super.key,
    required ValueNotifier<PlayerPictureKind> kind,
    required super.child,
  }) : super(notifier: kind);

  static PlayerPictureKind kindOf(BuildContext context) =>
      context
          .dependOnInheritedWidgetOfExactType<PlayerPictureScope>()
          ?.notifier
          ?.value ??
      PlayerPictureKind.none;

  static bool readableOf(BuildContext context) =>
      kindOf(context) == PlayerPictureKind.texture;
}

/// Finds out how the video in [child] is drawn. The engine can change with
/// every media, and one engine can change its output, so this looks at what is
/// on screen each time [listenable] reports something.
class PlayerPictureProbe extends StatefulWidget {
  const PlayerPictureProbe({
    super.key,
    required this.listenable,
    required this.kind,
    required this.child,
  });
  final Listenable listenable;
  final ValueNotifier<PlayerPictureKind> kind;
  final Widget child;

  @override
  State<PlayerPictureProbe> createState() => _PlayerPictureProbeState();
}

class _PlayerPictureProbeState extends State<PlayerPictureProbe> {
  bool _scheduled = false;

  @override
  void initState() {
    super.initState();
    widget.listenable.addListener(_schedule);
    _schedule();
  }

  @override
  void didUpdateWidget(PlayerPictureProbe oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.listenable != widget.listenable) {
      oldWidget.listenable.removeListener(_schedule);
      widget.listenable.addListener(_schedule);
    }
    _schedule();
  }

  @override
  void dispose() {
    widget.listenable.removeListener(_schedule);
    super.dispose();
  }

  void _schedule() {
    if (_scheduled) return;
    _scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _scheduled = false;
      if (mounted) widget.kind.value = _detectKind();
    });
  }

  PlayerPictureKind _detectKind() {
    var texture = false, native = false;
    void visit(RenderObject object) {
      if (native) return;
      if (object is TextureBox) texture = true;
      if (object is RenderDarwinPlatformView ||
          object is PlatformViewRenderBox) {
        native = true;
      }
      object.visitChildren(visit);
    }

    if (context.findRenderObject() case final root?) visit(root);
    if (native) return PlayerPictureKind.native;
    if (texture) return PlayerPictureKind.texture;
    return PlayerPictureKind.none;
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
