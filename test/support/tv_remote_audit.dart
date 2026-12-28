import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_action.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_focus_guard.dart';
import 'package:openplayx/presentation/shared/adaptations/tv/tv_traversal_policy.dart';
import 'package:openplayx/presentation/shell/navigation/app_navigation.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

const _arrows = [
  LogicalKeyboardKey.arrowDown,
  LogicalKeyboardKey.arrowUp,
  LogicalKeyboardKey.arrowRight,
  LogicalKeyboardKey.arrowLeft,
];

/// Walks the page on screen the way a television viewer does, with nothing but
/// the remote's arrows, and reports what the remote cannot use.
class TvRemoteAudit {
  TvRemoteAudit(this.tester);
  final WidgetTester tester;

  Future<void> settle() async {
    // Pages may show an endless spinner, so this never waits for idle.
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> press(LogicalKeyboardKey key) async {
    await tester.sendKeyEvent(key);
    await settle();
  }

  static bool _current(BuildContext context) {
    BuildContext? at = context;
    while (at != null) {
      final route = ModalRoute.of(at);
      if (route == null) return true;
      if (!route.isCurrent) return false;
      at = route.navigator?.context;
    }
    return true;
  }

  static bool inNavigation(FocusNode node) =>
      node.context?.findAncestorWidgetOfExactType<TvNavigation>() != null;

  /// Everything on the current page that takes remote focus.
  List<FocusNode> targets() => [
    for (final node in FocusManager.instance.rootScope.descendants)
      if (node is! FocusScopeNode &&
          node.canRequestFocus &&
          !node.skipTraversal &&
          (node.context?.mounted ?? false) &&
          node.context!.findRenderObject() is RenderBox &&
          !inNavigation(node) &&
          _current(node.context!))
        node,
  ];

  /// The route on top, across nested navigators and dialogs.
  Route<dynamic>? get route {
    Route<dynamic>? found;
    for (final node in targets()) {
      found = ModalRoute.of(node.context!) ?? found;
    }
    return found;
  }

  Future<void> menu() async {
    await tester.binding.handlePopRoute();
    await settle();
  }

  FocusNode? get focused {
    final node = FocusManager.instance.primaryFocus;
    return node == null || node is FocusScopeNode || node.context == null
        ? null
        : node;
  }

  static String describe(FocusNode? node) {
    if (node == null) return '<nothing>';
    final context = node.context;
    if (context == null || !context.mounted) return '<detached>';
    final action = context.findAncestorWidgetOfExactType<TvAction>();
    final texts = <String>[];
    void visit(Element element) {
      final widget = element.widget;
      if (widget is Text && widget.data != null) texts.add(widget.data!);
      if (widget is Icon) texts.add('icon:${widget.icon?.codePoint}');
      element.visitChildren(visit);
    }

    context.visitChildElements(visit);
    final tooltip = context.findAncestorWidgetOfExactType<Tooltip>()?.message;
    return [
      ?action?.key?.toString(),
      ?tooltip,
      if (context.findAncestorStateOfType<EditableTextState>() != null) 'field',
      texts.take(3).join('/'),
    ].join(' ');
  }

  void _checkVisible(FocusNode node, List<String> problems) {
    final box = node.context?.findRenderObject();
    if (!node.hasPrimaryFocus || box is! RenderBox || !box.attached) return;
    final at = box.localToGlobal(box.size.center(Offset.zero));
    final size = tester.view.physicalSize / tester.view.devicePixelRatio;
    if (!(Offset.zero & size).contains(at)) {
      problems.add('focused off screen: ${describe(node)} at $at');
    }
  }

  static bool _header(FocusNode node) =>
      node.context!.findAncestorWidgetOfExactType<TvPageChrome>() != null;

  /// Whether a control belongs to an open menu or choice, which are no routes.
  static bool inPopup(FocusNode node) =>
      _hasAncestor(node, (widget) => widget is MenuItemButton) ||
      _hasAncestor(node, (widget) => widget is ShadOption);

  static bool _hasAncestor(FocusNode node, bool Function(Widget) test) {
    var found = false;
    node.context!.visitAncestorElements((element) {
      found = test(element.widget);
      return !found;
    });
    return found;
  }

  static Rect? _window(ScrollableState? list) {
    final box = list?.context.findRenderObject();
    return box is RenderBox && box.hasSize
        ? MatrixUtils.transformRect(
            box.getTransformTo(null),
            Offset.zero & box.size,
          )
        : null;
  }

  /// Focuses [from] and presses [arrow]. The focus must go to the next line
  /// (up, down) or the next control of the line (left, right) and pass nothing
  /// on its way. How the viewer got to [from] does not matter here.
  Future<FocusNode?> move(
    FocusNode from,
    LogicalKeyboardKey arrow,
    List<String> problems,
  ) async {
    from.requestFocus();
    await settle();
    // Arrows never leave the focus on a control scrolled out of sight.
    if (from.hasPrimaryFocus) {
      for (final policy in [
        ScrollPositionAlignmentPolicy.keepVisibleAtStart,
        ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
      ]) {
        await Scrollable.ensureVisible(from.context!, alignmentPolicy: policy);
      }
      await settle();
    }
    if (!from.hasPrimaryFocus) {
      await press(arrow);
      return focused;
    }
    TvTraversalPolicy.instance.invalidateScopeData(from.nearestScope!);
    final popup = inPopup(from), header = _header(from);
    final name = describe(from);
    final list = Scrollable.maybeOf(from.context!, axis: Axis.vertical);
    final window = _window(list);
    final others = [
      for (final node in targets())
        if (!identical(node, from) &&
            inPopup(node) == popup &&
            !node.rect.isEmpty)
          (
            node: node,
            name: describe(node),
            at: node.rect,
            header: _header(node),
            list: Scrollable.maybeOf(node.context!, axis: Axis.vertical),
          ),
    ];
    final a = from.rect;
    await press(arrow);
    final to = focused;
    if (to == null) return null;
    final stayed = identical(to, from), left = inNavigation(to);
    final target = others.where((other) => identical(other.node, to));
    // A row built by scrolling to it has no place to compare with.
    if (!stayed && !left && target.isEmpty) return to;
    final b = stayed || left ? null : target.first.at;
    final sideways =
        arrow == LogicalKeyboardKey.arrowLeft ||
        arrow == LogicalKeyboardKey.arrowRight;
    if (sideways && b != null && (b.top >= a.bottom || b.bottom <= a.top)) {
      problems.add(
        '${arrow.keyLabel} on $name leaves its line for ${describe(to)}',
      );
    }
    // A list scrolls under what stands around it.
    final scrolled =
        b != null &&
        list != null &&
        target.first.list == list &&
        !window!.contains(b.center);
    for (final other in others) {
      if (identical(other.node, to) ||
          other.header != header ||
          scrolled && other.list != list) {
        continue;
      }
      final at = other.at;
      if (sideways && (at.top >= a.bottom || at.bottom <= a.top)) continue;
      final between = switch (arrow) {
        LogicalKeyboardKey.arrowDown =>
          at.top >= a.bottom - 1 && (b == null || at.bottom <= b.top + 1),
        LogicalKeyboardKey.arrowUp =>
          at.bottom <= a.top + 1 && (b == null || at.top >= b.bottom - 1),
        LogicalKeyboardKey.arrowRight =>
          at.left >= a.right - 1 && (b == null || at.right <= b.left + 1),
        _ => at.right <= a.left + 1 && (b == null || at.left >= b.right - 1),
      };
      if (between) {
        problems.add(
          '${arrow.keyLabel} on $name passes ${other.name}'
          '${b == null ? '' : ' to ${describe(to)}'}',
        );
      }
    }
    return to;
  }

  /// Problems moving around an open menu or panel.
  Future<List<String>> popup(List<FocusNode> controls) async {
    final problems = <String>[];
    if (!controls.contains(focused)) {
      problems.add('initial focus is ${describe(focused)}');
    }
    for (final node in controls) {
      for (final arrow in _arrows) {
        if (node.context?.mounted ?? false) await move(node, arrow, problems);
      }
    }
    return problems;
  }

  /// Problems on the page on screen; empty when the remote can use all of it.
  Future<List<String>> page() async {
    final problems = <String>[];
    final all = targets();
    if (all.isEmpty) return ['no remote target at all'];
    final start = focused;
    if (start == null || !all.contains(start)) {
      problems.add('initial focus is ${describe(start)}');
    } else if (_header(start) &&
        start.context!.findAncestorWidgetOfExactType<TvDefaultFocus>() ==
            null &&
        all.any((node) => !_header(node))) {
      problems.add('initial focus is in the header: ${describe(start)}');
    } else if (all.length > 1 &&
        start.context!.findAncestorWidgetOfExactType<ShadDialog>() != null &&
        start.context!.findAncestorWidgetOfExactType<ShadIconButton>() !=
            null) {
      problems.add('initial focus is the X of a dialog');
    }
    // Like a viewer whose page shows no focus: the first press must find it.
    for (final arrow in _arrows) {
      if (focused == null) await press(arrow);
    }
    final first = focused;
    if (first == null) return [...problems, 'arrows never find a control'];
    final seen = <FocusNode>{first};
    final labels = {describe(first)};
    final queue = [first];
    // Rows that load during the walk may lie beyond controls already tried.
    var known = all.length, again = 2;
    while (seen.length < 300) {
      if (queue.isEmpty) {
        final now = targets();
        if (now.length <= known || again-- == 0) break;
        known = now.length;
        queue.addAll(now.where(seen.contains));
        continue;
      }
      final from = queue.removeLast();
      var moved = false;
      for (final arrow in _arrows) {
        if (from.context == null || !from.context!.mounted) {
          moved = true;
          break;
        }
        final to = await move(from, arrow, problems);
        if (to != null && !identical(to, from)) _checkVisible(to, problems);
        if (to == null) {
          problems.add('${arrow.keyLabel} on ${describe(from)} loses focus');
          continue;
        }
        if (!identical(to, from)) moved = true;
        if (inNavigation(to)) continue;
        labels.add(describe(to));
        if (seen.add(to)) queue.add(to);
      }
      if (!moved && (from.context?.mounted ?? false) && targets().length > 1) {
        problems.add('${describe(from)} traps the remote');
      }
    }
    // Lists rebuild rows that scroll away and return, with new focus nodes.
    for (final node in targets()) {
      if (!seen.contains(node) && !labels.contains(describe(node))) {
        problems.add('unreachable: ${describe(node)}');
      }
    }
    // Controls a finger can press and a remote cannot focus.
    for (final element in find.byType(GestureDetector).evaluate()) {
      final widget = element.widget as GestureDetector;
      if (widget.onTap == null || !_current(element)) continue;
      final box = element.renderObject;
      if (box is! RenderBox || !box.hasSize || box.size.isEmpty) continue;
      final owner = Focus.maybeOf(element, scopeOk: true);
      var inside = false;
      void visit(Element child) {
        if (child.widget is Focus) inside = true;
        if (!inside) child.visitChildren(visit);
      }

      element.visitChildren(visit);
      if (owner is FocusScopeNode && !inside) {
        final texts = <String>[];
        void text(Element child) {
          if (child.widget case Text(:final data?)) texts.add(data);
          child.visitChildren(text);
        }

        element.visitChildren(text);
        problems.add(
          'tap only: ${widget.key ?? ''} ${texts.take(2).join('/')}',
        );
      }
    }
    if (start != null && start.context != null && start.context!.mounted) {
      start.requestFocus();
      await settle();
    }
    return problems;
  }
}
