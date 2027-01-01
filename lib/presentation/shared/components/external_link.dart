import 'package:flutter/material.dart';
import 'package:qr_flutter/qr_flutter.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../l10n/generated/app_localizations.dart';
import '../adaptations/tv/tv_action.dart';
import '../adaptive/app_experience.dart';
import 'feedback/app_feedback.dart';

/// Opens [uri] in the browser. Televisions rarely have one, so they show a
/// code titled [title] for a phone instead.
///
/// Reports a failure as [failedMessage], or through [onFailed] on pages with
/// their own place for errors. Resolves to false when nothing was opened.
Future<bool> openExternalLink(
  BuildContext context,
  Uri uri, {
  required String title,
  String? failedMessage,
  VoidCallback? onFailed,
}) async {
  if (AppExperience.isTelevision(context)) {
    await showExternalLinkCode(context, uri, title: title);
    return true;
  }
  try {
    if (await launchUrl(uri, mode: LaunchMode.externalApplication)) return true;
  } catch (_) {
    // A missing browser and a rejected launch use the same feedback.
  }
  if (!context.mounted) return false;
  if (onFailed != null) {
    onFailed();
  } else {
    showAppToast(
      context,
      failedMessage ?? AppLocalizations.of(context).actionFailedRetry,
      kind: FeedbackKind.error,
    );
  }
  return false;
}

/// The address as a code and as text, closed with the remote's OK or Back.
Future<void> showExternalLinkCode(
  BuildContext context,
  Uri uri, {
  required String title,
}) => showTvNotice(
  context,
  key: const ValueKey('external-link-code'),
  title: title,
  child: ExternalLinkCode(uri: uri),
);

/// A television dialog that only informs: Close is focused from the start.
Future<void> showTvNotice(
  BuildContext context, {
  Key? key,
  required String title,
  required Widget child,
}) => showShadDialog<void>(
  context: context,
  builder: (context) => ShadDialog(
    key: key,
    title: Text(title),
    closeIcon: const SizedBox.shrink(),
    actions: [
      // The dialog has no text style for its actions, and TvAction sets none.
      Material(
        type: MaterialType.transparency,
        child: TvAction(
          key: const ValueKey('tv-notice-close'),
          autofocus: true,
          onPressed: () => Navigator.of(context).pop(),
          child: Text(AppLocalizations.of(context).close),
        ),
      ),
    ],
    child: Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: child,
    ),
  ),
);

/// The code with the readable address below it, also usable inside a page.
class ExternalLinkCode extends StatelessWidget {
  const ExternalLinkCode({super.key, required this.uri, this.size = 240});

  final Uri uri;
  final double size;

  @override
  Widget build(BuildContext context) {
    final address = uri.toString();
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        // QrImageView throws on longer input, which no phone could scan.
        if (address.length <= 1000) ...[
          DecoratedBox(
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(20),
            ),
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: QrImageView(
                data: address,
                semanticsLabel: address,
                size: size,
              ),
            ),
          ),
          const SizedBox(height: 16),
        ],
        Text(
          address,
          textAlign: TextAlign.center,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: address.length > 60 ? 16 : 20),
        ),
      ],
    );
  }
}
