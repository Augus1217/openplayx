import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

class DesktopWindowChrome extends StatefulWidget {
  const DesktopWindowChrome._({required this.dark, required this.child});

  /// On Windows, [dark] sets the theme of the native window outline.
  static Widget wrap(Widget child, {required bool dark}) =>
      !kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux)
      ? DesktopWindowChrome._(dark: dark, child: child)
      : child;

  final bool dark;
  final Widget child;

  @override
  State<DesktopWindowChrome> createState() => _DesktopWindowChromeState();
}

class _DesktopWindowChromeState extends State<DesktopWindowChrome> {
  static const _channel = MethodChannel('openplayx/window_chrome');
  bool _maximized = false;
  bool _fullscreen = false;

  /// The window is the small one of the player, which has its own controls.
  bool _pictureInPicture = false;

  @override
  void initState() {
    super.initState();
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'maximizedChanged') {
        _updateMaximized(call.arguments == true);
      } else if (call.method == 'fullScreenChanged' && mounted) {
        setState(() => _fullscreen = call.arguments == true);
      } else if (call.method == 'pictureInPictureChanged' && mounted) {
        setState(() => _pictureInPicture = call.arguments == true);
      }
    });
    unawaited(_loadMaximized());
    unawaited(_syncFrame());
  }

  @override
  void didUpdateWidget(DesktopWindowChrome oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.dark != widget.dark) unawaited(_syncFrame());
  }

  Future<void> _syncFrame() async {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
    try {
      await _channel.invokeMethod<void>('setDarkFrame', widget.dark);
    } on MissingPluginException {
      // The app can be hosted without a native runner in widget tests.
    }
  }

  Future<void> _loadMaximized() async {
    try {
      _updateMaximized(
        await _channel.invokeMethod<bool>('isMaximized') == true,
      );
    } on MissingPluginException {
      // The app can be hosted without a native runner in widget tests.
    }
  }

  void _updateMaximized(bool value) {
    if (mounted && _maximized != value) {
      setState(() => _maximized = value);
    }
  }

  @override
  void dispose() {
    _channel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final locale = Localizations.localeOf(context);
    final (minimize, maximize, restore, close) = switch (locale.languageCode) {
      'ar' => ('تصغير', 'تكبير', 'استعادة', 'إغلاق'),
      'de' => ('Minimieren', 'Maximieren', 'Wiederherstellen', 'Schließen'),
      'es' => ('Minimizar', 'Maximizar', 'Restaurar', 'Cerrar'),
      'fr' => ('Réduire', 'Agrandir', 'Restaurer', 'Fermer'),
      'hi' => ('छोटा करें', 'बड़ा करें', 'पुनर्स्थापित करें', 'बंद करें'),
      'ja' => ('最小化', '最大化', '元に戻す', '閉じる'),
      'pt' => ('Minimizar', 'Maximizar', 'Restaurar', 'Fechar'),
      'zh' when locale.scriptCode == 'Hant' => ('最小化', '最大化', '還原', '關閉'),
      'zh' => ('最小化', '最大化', '还原', '关闭'),
      _ => ('Minimize', 'Maximize', 'Restore', 'Close'),
    };
    return Column(
      children: [
        if (!_fullscreen && !_pictureInPicture)
          Material(
            type: MaterialType.transparency,
            child: SizedBox(
              height: 32,
              child: Row(
                textDirection: TextDirection.ltr,
                children: [
                  Expanded(
                    child: GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onPanStart: (_) =>
                          _channel.invokeMethod<void>('startDrag'),
                      onDoubleTap: () =>
                          _channel.invokeMethod<void>('toggleMaximize'),
                      child: const SizedBox.expand(),
                    ),
                  ),
                  _button(Icons.remove, minimize, 'minimize'),
                  _button(
                    _maximized ? Icons.filter_none : Icons.crop_square,
                    _maximized ? restore : maximize,
                    'toggleMaximize',
                  ),
                  _button(Icons.close, close, 'close'),
                ],
              ),
            ),
          ),
        Expanded(
          key: const ValueKey('desktop-window-content'),
          child: RawGestureDetector(
            behavior: HitTestBehavior.translucent,
            excludeFromSemantics: true,
            gestures: {
              // Without a title bar, the picture itself moves the window.
              if (_pictureInPicture)
                _WindowDragRecognizer:
                    GestureRecognizerFactoryWithHandlers<_WindowDragRecognizer>(
                      _WindowDragRecognizer.new,
                      (recognizer) =>
                          recognizer.onStart = (_) =>
                              _channel.invokeMethod<void>('startDrag'),
                    ),
            },
            child: widget.child,
          ),
        ),
      ],
    );
  }

  Widget _button(IconData icon, String label, String method) => SizedBox(
    width: 46,
    height: 32,
    child: Semantics(
      label: label,
      child: IconButton(
        icon: Icon(icon),
        iconSize: 16,
        padding: EdgeInsets.zero,
        onPressed: () => _channel.invokeMethod<void>(method),
      ),
    ),
  );
}

/// Leaves clicks with a shaky mouse to the buttons and the picture: the usual
/// distance for a mouse is only two pixels.
class _WindowDragRecognizer extends PanGestureRecognizer {
  @override
  bool hasSufficientGlobalDistanceToAccept(
    PointerDeviceKind pointerDeviceKind,
    double? deviceTouchSlop,
  ) => globalDistanceMoved.abs() > 8;
}
