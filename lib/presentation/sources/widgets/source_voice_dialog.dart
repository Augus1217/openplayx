import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../../assistant/voice/source_voice_service.dart';
import '../../../l10n/generated/app_localizations.dart';
import '../../assistant/widgets/voice_recording_bar.dart';
import '../../shared/components/feedback/app_feedback.dart';
import '../../shared/foundations/tokens/app_spacing.dart';
import '../controllers/source_voice_controller.dart';

/// Explains voice filling, records after the user confirms, and returns what
/// was heard. Null means the user goes on by hand. [current] holds values from
/// an earlier recording, which the user may correct.
Future<SourceVoiceDraft?> showSourceVoiceDialog(
  BuildContext context,
  SourceVoice voice, {
  SourceVoiceDraft? current,
}) => showShadDialog<SourceVoiceDraft>(
  context: context,
  barrierDismissible: false,
  builder: (_) => _SourceVoiceDialog(voice, current),
);

class _SourceVoiceDialog extends StatefulWidget {
  const _SourceVoiceDialog(this.voice, this.current);
  final SourceVoice voice;
  final SourceVoiceDraft? current;

  @override
  State<_SourceVoiceDialog> createState() => _SourceVoiceDialogState();
}

class _SourceVoiceDialogState extends State<_SourceVoiceDialog> {
  SourceVoiceController? _controller;
  SourceVoiceController get _c => _controller!;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _controller ??= SourceVoiceController(
      voice: widget.voice,
      language: Localizations.localeOf(context).languageCode,
      current: widget.current,
    )..addListener(_changed);
  }

  void _changed() {
    if (!mounted) return;
    if (_c.step == SourceVoiceStep.done) {
      // Closed meanwhile (Back): the page below must stay.
      if (ModalRoute.of(context)?.isCurrent ?? false) {
        Navigator.pop(context, _c.result);
      }
      return;
    }
    setState(() {});
  }

  @override
  void dispose() {
    _controller?.dispose();
    super.dispose();
  }

  String _failure(AppLocalizations l) => switch (_c.error) {
    'permission' => l.voicePermission,
    'unsupported' => l.voiceUnsupported,
    'recorderMissing' => l.voiceRecorderMissing,
    'recording' => l.voiceRecordingError,
    'tooLarge' => l.voiceTooLarge,
    'empty' => l.voiceEmpty,
    'nothingHeard' => l.sourceVoiceNothingHeard,
    'unavailable' => l.sourceVoiceUnavailable,
    'dailyQuotaExceeded' => l.sourceVoiceQuotaExceeded,
    _ => l.sourceVoiceFailed,
  };

  Widget _waiting(String label) {
    final theme = ShadTheme.of(context);
    return Row(
      children: [
        SizedBox.square(
          dimension: 16,
          child: CircularProgressIndicator(
            strokeWidth: 2,
            color: theme.colorScheme.mutedForeground,
          ),
        ),
        const SizedBox(width: AppSpacing.sm),
        Expanded(child: Text(label, style: theme.textTheme.muted)),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context);
    final theme = ShadTheme.of(context);
    // Recording again cannot succeed today, so closing is the only action.
    final exhausted =
        _c.step == SourceVoiceStep.failed && _c.error == 'dailyQuotaExceeded';
    final (Widget body, Widget? primary) = switch (_c.step) {
      SourceVoiceStep.notice => (
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(l.sourceVoiceExample, style: theme.textTheme.p),
            const SizedBox(height: AppSpacing.md),
            Text(l.sourceVoiceCloudNotice, style: theme.textTheme.muted),
          ],
        ),
        ShadButton(
          key: const ValueKey('source-voice-confirm'),
          autofocus: true,
          onPressed: () => unawaited(_c.start()),
          child: Text(l.sourceVoiceConfirm),
        ),
      ),
      SourceVoiceStep.starting => (_waiting(l.voicePreparing), null),
      SourceVoiceStep.recording => (
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                VoiceElapsed(
                  stopwatch: _c.elapsed,
                  style: theme.textTheme.muted,
                ),
                const SizedBox(width: AppSpacing.md),
                Expanded(
                  child: VoiceWaveform(
                    levels: _c.levels,
                    color: theme.colorScheme.primary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.md),
            Text(l.sourceVoiceSpellHint, style: theme.textTheme.muted),
          ],
        ),
        ShadButton(
          key: const ValueKey('source-voice-finish'),
          autofocus: true,
          onPressed: () => unawaited(_c.finish()),
          child: Text(l.sourceVoiceFinish),
        ),
      ),
      SourceVoiceStep.recognizing ||
      SourceVoiceStep.done => (_waiting(l.sourceVoiceRecognizing), null),
      SourceVoiceStep.failed when exhausted => (
        AppAlert.error(title: _failure(l)),
        ShadButton(
          key: const ValueKey('source-voice-close'),
          autofocus: true,
          onPressed: () => Navigator.pop(context),
          child: Text(l.close),
        ),
      ),
      SourceVoiceStep.failed => (
        AppAlert.error(title: _failure(l)),
        ShadButton(
          key: const ValueKey('source-voice-retry'),
          autofocus: true,
          onPressed: () => unawaited(_c.start()),
          child: Text(l.retry),
        ),
      ),
    };
    return ShadDialog(
      key: const ValueKey('source-voice-dialog'),
      constraints: const BoxConstraints(maxWidth: 480),
      title: Text(l.sourceVoiceFill),
      actions: [
        if (!exhausted)
          ShadButton.outline(
            key: const ValueKey('source-voice-cancel'),
            onPressed: () => Navigator.pop(context),
            child: Text(l.cancel),
          ),
        ?primary,
      ],
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.md),
        child: SizedBox(width: double.infinity, child: body),
      ),
    );
  }
}
