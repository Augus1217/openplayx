import 'package:openplayx/data/analytics/analytics_service.dart';

/// Collects the events the App reports from now on, instead of sending them.
List<(String, Map<String, Object>)> recordAnalytics() {
  final events = <(String, Map<String, Object>)>[];
  AnalyticsService.instance.forwardTo((event, properties) async {
    events.add((event, properties));
  });
  return events;
}

extension RecordedAnalytics on List<(String, Map<String, Object>)> {
  /// Properties of every [event], in order.
  List<Map<String, Object>> of(String event) => [
    for (final (name, properties) in this)
      if (name == event) properties,
  ];
}
