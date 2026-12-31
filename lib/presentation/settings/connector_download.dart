import 'package:flutter/material.dart';

import '../../l10n/l10n.dart';
import '../shared/components/external_link.dart';

/// Website routes are defined in web/src/locales.mjs.
Uri connectorDownloadUri(Locale locale) {
  var prefix = '';
  if (locale.languageCode == 'zh') {
    final traditional =
        locale.scriptCode == 'Hant' ||
        const {'TW', 'HK', 'MO'}.contains(locale.countryCode);
    prefix = traditional ? '/zh-Hant' : '/zh';
  }
  return Uri.https('openplayx.com', '$prefix/download/connector/');
}

Future<void> openConnectorDownload(BuildContext context) {
  final l = AppLocalizations.of(context);
  return openExternalLink(
    context,
    connectorDownloadUri(Localizations.localeOf(context)),
    title: l.spaceConnectorDownload,
    failedMessage: l.spaceConnectorDownloadFailed,
  );
}
