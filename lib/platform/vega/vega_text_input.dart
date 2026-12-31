import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';

import '../../core/app_platform.dart';

/// Connects text fields to the system keyboard of Vega OS. Needs the binding.
void installVegaTextInput() {
  if (AppPlatform.operatingSystem == 'vega') VegaTextInput().install();
}

/// What the keyboard sees of a field. It counts in UTF-8 bytes; the runner only
/// passes that on. The keyboard gets a hidden password as one `*` per
/// character: that is enough to delete and to move the cursor.
class _KeyboardText {
  _KeyboardText(this.text, {required this.hidden});

  final String text;
  final bool hidden;

  String get shown => hidden ? '*' * text.runes.length : text;

  int toBytes(int offset) {
    final before = text.substring(0, offset.clamp(0, text.length));
    return hidden ? before.runes.length : utf8.encode(before).length;
  }

  /// The end of the character that [bytes] reaches into, at most the text's.
  int toOffset(int bytes) {
    var at = 0, offset = 0;
    for (final rune in text.runes) {
      if (at >= bytes) break;
      final character = String.fromCharCode(rune);
      at += hidden ? 1 : utf8.encode(character).length;
      offset += character.length;
    }
    return offset;
  }
}

/// Opens the system keyboard for the focused field and applies its edits. The
/// native side is `vega/runner/keyboard.cc`.
///
/// Flutter asks for the keyboard whenever a field gets the focus. With a remote
/// that would cover the page on the way past every field, so it opens on OK, or
/// if it is open already and its Next key moved on to another field.
class VegaTextInput with TextInputControl {
  static const channel = MethodChannel('openplayx/vega_keyboard');

  static final _okKeys = {
    LogicalKeyboardKey.select,
    LogicalKeyboardKey.enter,
    LogicalKeyboardKey.numpadEnter,
    LogicalKeyboardKey.gameButtonA,
  };

  TextInputClient? _client;
  var _config = const TextInputConfiguration();
  var _value = TextEditingValue.empty;
  bool _open = false;

  /// Tells the edits for this field from late ones for the field before.
  int _session = 0;
  int _opened = 0;
  bool _attaching = false;
  bool _okPressed = false;
  bool _applying = false;
  bool _changedByField = false;

  void install() {
    channel.setMethodCallHandler(_onCall);
    HardwareKeyboard.instance.addHandler(_onKey);
    TextInput.setInputControl(this);
  }

  void uninstall() {
    TextInput.restorePlatformInputControl();
    HardwareKeyboard.instance.removeHandler(_onKey);
    channel.setMethodCallHandler(null);
  }

  /// Sees each key before the page does. The page acts on it at once, so
  /// anything after this event did not come from the key.
  bool _onKey(KeyEvent event) {
    if (event is KeyDownEvent && _okKeys.contains(event.logicalKey)) {
      _okPressed = true;
      scheduleMicrotask(() => _okPressed = false);
    }
    return false;
  }

  @override
  void attach(TextInputClient client, TextInputConfiguration configuration) {
    _client = client;
    _config = configuration;
    _value = client.currentTextEditingValue ?? TextEditingValue.empty;
    _session++;
    _attaching = true;
    scheduleMicrotask(() => _attaching = false);
  }

  @override
  void detach(TextInputClient client) {
    _client = null;
    _session++;
  }

  @override
  void updateConfig(TextInputConfiguration configuration) =>
      _config = configuration;

  @override
  void setEditingState(TextEditingValue value) {
    _value = value;
    if (_applying) {
      _changedByField = true;
    } else {
      _sendState(changedByField: true);
    }
  }

  @override
  void show() {
    if (_attaching && !_okPressed && !_open) return;
    _open = true;
    _invoke('open', {
      'session': _opened = ++_session,
      ..._state(),
      'type': _type,
      'flags': _flags.join(','),
      'action': _action,
      'capitals': switch (_config.textCapitalization) {
        TextCapitalization.none => 'NONE',
        TextCapitalization.sentences => 'SENTENCES',
        TextCapitalization.words => 'WORDS',
        TextCapitalization.characters => 'LETTERS',
      },
    });
  }

  @override
  void hide() {
    if (!_open) return;
    _open = false;
    _session++;
    _invoke('close');
  }

  bool get _multiline => _config.inputType == TextInputType.multiline;

  String get _type {
    final type = _config.inputType;
    final number = type.index == TextInputType.number.index;
    if (_config.obscureText) return number ? 'PIN' : 'PASSWORD';
    if (number) {
      return type.signed == true || type.decimal == true ? 'NUMBER' : 'DIGITS';
    }
    return switch (type) {
      TextInputType.phone => 'PHONE',
      TextInputType.datetime => 'DATETIME',
      TextInputType.emailAddress => 'EMAIL',
      TextInputType.url => 'URL',
      TextInputType.name => 'NAME',
      _ => 'NORMAL',
    };
  }

  List<String> get _flags {
    final secret =
        _config.obscureText ||
        _config.inputType == TextInputType.visiblePassword;
    return [
      if (_multiline) 'MULTILINE',
      if (_config.obscureText) 'HIDDEN_TEXT',
      if (secret || !_config.enableIMEPersonalizedLearning) 'SENSITIVE_DATA',
      if (secret || !_config.enableSuggestions) 'NO_SUGGESTIONS',
      if (secret || !_config.autocorrect) 'NO_AUTO_CORRECTION',
      if (secret) ...['NO_DICTATION', 'NO_EMOJI'],
    ];
  }

  /// Vega's InputAction codes.
  int get _action => switch (_config.inputAction) {
    TextInputAction.search => 1,
    TextInputAction.send => 2,
    TextInputAction.go => 3,
    TextInputAction.next => 5,
    TextInputAction.previous => 6,
    TextInputAction.newline when _multiline => 0,
    _ => 4,
  };

  _KeyboardText get _text =>
      _KeyboardText(_value.text, hidden: _config.obscureText);

  TextSelection get _selection => _value.selection.isValid
      ? _value.selection
      : TextSelection.collapsed(offset: _value.text.length);

  Map<String, Object?> _state() {
    final text = _text;
    return {
      'text': text.shown,
      'start': text.toBytes(_selection.start),
      'end': text.toBytes(_selection.end),
    };
  }

  void _sendState({required bool changedByField, int? edit}) {
    if (!_open && edit == null) return;
    _invoke('state', {
      ..._state(),
      'changedByField': changedByField,
      'edit': ?edit,
    });
  }

  void _invoke(String method, [Object? arguments]) {
    // Without the runner, as in tests, there is nobody to answer.
    unawaited(
      channel
          .invokeMethod<void>(method, arguments)
          .catchError((_) {}, test: (e) => e is MissingPluginException),
    );
  }

  Future<void> _onCall(MethodCall call) async {
    final arguments = call.arguments as Map;
    final current = _open && arguments['session'] == _session;
    if (call.method == 'closed') {
      if (arguments['session'] == _opened) _open = false;
      if (!current) return;
      _apply(_value.copyWith(composing: TextRange.empty));
      return;
    }
    if (call.method == 'action') {
      if (current) _perform(arguments['action'] as int);
      return;
    }
    if (current) _apply(_edited(call.method, arguments));
    // The runner waits for this before it tells the keyboard the text.
    _sendState(
      changedByField: current && _changedByField,
      edit: arguments['edit'] as int,
    );
  }

  void _apply(TextEditingValue value) {
    _changedByField = false;
    if (_client == null || value == _value) return;
    _value = value;
    _applying = true;
    try {
      // A field that changes the text, e.g. to its length limit, answers with
      // setEditingState.
      TextInput.updateEditingValue(value);
    } finally {
      _applying = false;
    }
  }

  void _perform(int action) {
    final client = _client;
    if (client == null || action == 7) return;
    if (action == 0 && _action == 0) {
      _apply(_replaced(TextRange.empty, '\n', composing: false));
      _sendState(changedByField: false);
      return;
    }
    // Showing the password is the field's own button.
    if (action > 8) return;
    if (action == 8) return hide();
    final moves = _action == 5 || _action == 6;
    // Submitting takes the focus away and the page gives it back, which must
    // not open the keyboard again.
    if (!moves) hide();
    client.performAction(switch (_config.inputAction) {
      TextInputAction.unspecified ||
      TextInputAction.none ||
      TextInputAction.newline => TextInputAction.done,
      final action => action,
    });
    if (moves) {
      Timer.run(() {
        if (identical(_client, client)) hide();
      });
    }
  }

  TextEditingValue _edited(String method, Map<Object?, Object?> arguments) {
    final value = _value;
    final selection = _selection;
    final text = _text;
    int number(String key) => arguments[key] as int;
    switch (method) {
      case 'commit' || 'compose':
        return _replaced(
          value.composing,
          arguments['text'] as String,
          composing: method == 'compose',
        );
      case 'finishComposing':
        return value.copyWith(composing: TextRange.empty);
      case 'composeRegion':
        final at = text.toBytes(selection.extentOffset);
        final range = TextRange(
          start: text.toOffset(at - number('before')),
          end: text.toOffset(at + number('after')),
        );
        return value.copyWith(
          composing: range.isCollapsed ? TextRange.empty : range,
        );
      case 'delete':
        final start = text.toOffset(
          text.toBytes(selection.start) - number('before'),
        );
        final end = text.toOffset(
          text.toBytes(selection.end) + number('after'),
        );
        // The end first, so that the selection's start keeps its place.
        return value
            .copyWith(selection: selection)
            .replaced(TextRange(start: selection.end, end: end), '')
            .replaced(TextRange(start: start, end: selection.start), '')
            .copyWith(composing: TextRange.empty);
      case 'select':
        return value.copyWith(
          selection: TextSelection(
            baseOffset: text.toOffset(number('start')),
            extentOffset: text.toOffset(number('end')),
          ),
        );
    }
    return value;
  }

  /// [text] in place of what is being composed, or of the selection.
  TextEditingValue _replaced(
    TextRange composed,
    String text, {
    required bool composing,
  }) {
    final range = composed.isValid && !composed.isCollapsed
        ? composed
        : TextRange(start: _selection.start, end: _selection.end);
    final end = range.start + text.length;
    return TextEditingValue(
      text: _value.text.replaceRange(range.start, range.end, text),
      selection: TextSelection.collapsed(offset: end),
      composing: composing && text.isNotEmpty
          ? TextRange(start: range.start, end: end)
          : TextRange.empty,
    );
  }
}
