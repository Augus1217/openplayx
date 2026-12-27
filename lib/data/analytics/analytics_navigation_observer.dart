import 'dart:async';

import 'package:flutter/widgets.dart';

import 'analytics_service.dart';

class AnalyticsNavigationObserver extends NavigatorObserver {
  AnalyticsNavigationObserver({
    this.active,
    this.fallback,
    this.onScreen,
    this.within,
  });
  final String Function()? fallback;
  final void Function(String)? onScreen;
  final bool Function()? active;
  String current = 'home';

  /// For a navigator inside a page: the observer of the navigator around it,
  /// which reports for both.
  final AnalyticsNavigationObserver? Function()? within;

  /// The observer of the navigator that shows [context].
  static AnalyticsNavigationObserver? of(BuildContext context) =>
      Navigator.maybeOf(context)?.widget.observers
          .whereType<AnalyticsNavigationObserver>()
          .firstOrNull;
  void _show(Route<dynamic>? route) {
    if (route == null) return;
    final name = route.settings.name == '/'
        ? fallback?.call()
        : route.settings.name;
    if (name != null) show(name);
  }

  /// Reports [name], for a page that shows several without routes.
  void show(String name) {
    if (name == '/' || !RegExp(r'^[a-zA-Z0-9_.:-]{1,100}$').hasMatch(name))
      return;
    current = name;
    if (within != null) {
      within!()?.show(name);
      return;
    }
    if (active?.call() ?? true) {
      onScreen?.call(name);
      unawaited(AnalyticsService.instance.screen(name));
    }
  }

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    // An inner navigator is built with its page, even on a tab not yet shown.
    if (within == null || previousRoute != null) _show(route);
  }

  @override
  void didPop(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      _show(previousRoute);
  @override
  void didReplace({Route<dynamic>? newRoute, Route<dynamic>? oldRoute}) =>
      _show(newRoute);
}
