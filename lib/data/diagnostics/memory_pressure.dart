import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:flutter/widgets.dart' hide Size;

import 'diagnostics_bootstrap.dart';

/// Notes how much memory the process uses each time the system warns about it.
///
/// A process the system ends for its memory leaves no stack, so these
/// breadcrumbs are all that its report can tell: a small `available_mb` means
/// this app used its allowance, a large one that the device ran short.
class MemoryPressureRecorder with WidgetsBindingObserver {
  MemoryPressureRecorder({
    this.record = recordDiagnosticBreadcrumb,
    this.available = availableProcessMemory,
  });

  final Future<void> Function(
    String category,
    String message, {
    Map<String, Object> data,
  })
  record;

  /// Bytes the system still grants this process, null where it is not told.
  final int? Function() available;

  static MemoryPressureRecorder? _installed;

  /// Memory belongs to the process, so only one engine records it.
  static void install() {
    if (_installed != null) return;
    WidgetsBinding.instance.addObserver(_installed = MemoryPressureRecorder());
  }

  @override
  void didHaveMemoryPressure() {
    const mib = 1024 * 1024;
    final left = available();
    unawaited(
      record(
        'memory',
        'pressure',
        data: {
          'resident_mb': ProcessInfo.currentRss ~/ mib,
          'resident_peak_mb': ProcessInfo.maxRss ~/ mib,
          if (left != null) 'available_mb': left ~/ mib,
        },
      ),
    );
  }
}

/// What the process may still allocate before iOS or tvOS ends it.
int? availableProcessMemory() {
  if (!Platform.isIOS && Platform.operatingSystem != 'tvos') return null;
  try {
    return DynamicLibrary.process()
        .lookupFunction<Size Function(), int Function()>(
          'os_proc_available_memory',
        )();
  } on ArgumentError {
    return null;
  }
}
