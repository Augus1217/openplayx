import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// On X11 with NVIDIA's driver, the picture sat 52 pixels too low in full screen
/// (OPENP-464). Only that driver shows it, so this checks that the runner still
/// makes it allocate new buffers, in the order that works.
void main() {
  final runner = File('linux/runner/my_application.cc')
      .readAsStringSync()
      .replaceAll(RegExp(r'^\s*//.*$', multiLine: true), '');

  String body(String function) {
    final start = runner.indexOf(
      RegExp('^static .*\\b$function\\([^;]*?\\{', multiLine: true),
    );
    expect(start, isNonNegative, reason: 'no $function()');
    return runner.substring(start, runner.indexOf('\n}', start));
  }

  void inOrder(String source, List<String> parts) {
    var from = 0;
    for (final part in parts) {
      final at = source.indexOf(part, from);
      expect(at, isNonNegative, reason: 'no "$part" after offset $from');
      from = at + part.length;
    }
  }

  test('the main window and player windows are both covered', () {
    const call = 'configure_window_buffers(';
    expect(body('my_application_activate'), contains(call));
    expect(body('configure_player_window'), contains(call));
  });

  test('buffers are renewed once the window has its final size', () {
    final state = body('window_buffer_state_cb');
    for (final name in ['FULLSCREEN', 'MAXIMIZED', 'TILED']) {
      expect(state, contains('GDK_WINDOW_STATE_$name'));
    }
    expect(state, contains('window_buffer_wait('));
    // Each further change of size starts the wait again.
    expect(body('window_buffer_configure_cb'), contains('window_buffer_wait('));
    expect(body('window_settled_cb'), contains('renew_window_buffers('));
  });

  test('the window ends up with the size it had', () {
    inOrder(body('renew_window_buffers'), [
      'gdk_x11_display_grab(',
      'XGetGeometry(',
      'override_redirect = True',
      'XResizeWindow(xdisplay, xwindow, width, height + 1);',
      'XResizeWindow(xdisplay, xwindow, width, height);',
      'override_redirect = False',
      'gdk_x11_display_ungrab(',
      'gtk_widget_queue_draw(',
    ]);
  });

  test('GTK does not lay out the size in between', () {
    expect(
      body('renew_window_buffers'),
      contains('gdk_window_add_filter(native, window_buffer_filter, bridge)'),
    );
    expect(body('window_buffer_filter'), contains('GDK_FILTER_REMOVE'));
    expect(body('window_buffer_release'), contains('gdk_window_remove_filter'));
  });
}
