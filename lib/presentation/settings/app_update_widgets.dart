import 'dart:async';

import 'package:flutter/material.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../data/updates/app_update_policy.dart';
import '../../data/updates/app_update_service.dart';
import '../../l10n/generated/app_localizations.dart';
import '../shared/adaptive/app_experience.dart';
import '../shared/components/external_link.dart';
import '../shared/components/feedback/app_feedback.dart';
import '../shared/components/settings/settings_section.dart';

Future<void> _openRelease(BuildContext context, AppRelease release) async {
  final l = AppLocalizations.of(context);
  // Apple TV cannot open its App Store from a link.
  if (AppExperience.isTelevision(context) &&
      release.url.host == 'apps.apple.com') {
    return showTvNotice(
      context,
      title: l.updateAvailable(release.tag),
      child: Text(l.updateAppleTvInstructions),
    );
  }
  if (await _openPlayStore(release) || !context.mounted) return;
  await openExternalLink(
    context,
    release.url,
    title: l.updateAvailable(release.tag),
    failedMessage: l.updateOpenFailed,
  );
}

Future<bool> _openPlayStore(AppRelease release) async {
  if (release.url.host != 'play.google.com') return false;
  // Other stores claim market: links too, so a phone with one of them asks
  // which to open. Only Google Play opens its own web address.
  for (final (link, mode) in [
    (release.url, LaunchMode.externalNonBrowserApplication),
    (
      Uri(scheme: 'market', host: 'details', query: release.url.query),
      LaunchMode.externalApplication,
    ),
  ]) {
    try {
      if (await launchUrl(link, mode: mode)) return true;
    } catch (_) {
      // The Play web listing still works when the store is unavailable.
    }
  }
  return false;
}

class AppUpdateReminder extends StatefulWidget {
  const AppUpdateReminder({
    super.key,
    required this.service,
    this.visible = true,
  });
  final AppUpdateService service;
  final bool visible;

  @override
  State<AppUpdateReminder> createState() => _AppUpdateReminderState();
}

class _AppUpdateReminderState extends State<AppUpdateReminder> {
  AppUpdateService get service => widget.service;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([service, service.policy]),
    builder: (context, _) {
      final syncRequired = service.policy?.requiredScope == AppUpdateScope.sync;
      final policy = service.policy?.current;
      final release = syncRequired && policy != null
          ? AppRelease('v${policy.latestVersion}', policy.updateUrl)
          : service.reminder;
      if (release == null || !widget.visible) return const SizedBox.shrink();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.visible && !syncRequired) {
          unawaited(service.markReminded(release.key));
        }
      });
      final l = AppLocalizations.of(context);
      return SafeArea(
        bottom: false,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: AppAlert(
            title: syncRequired
                ? l.updateRequiredSync
                : l.updateAvailable(release.tag),
            action: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                ShadButton(
                  onPressed: () => _openRelease(context, release),
                  child: Text(l.updateViewRelease),
                ),
                if (!syncRequired)
                  ShadButton.ghost(
                    onPressed: service.dismiss,
                    child: Text(l.updateLater),
                  ),
                if (!syncRequired)
                  ShadButton.ghost(
                    onPressed: service.ignore,
                    child: Text(l.updateIgnore),
                  ),
              ],
            ),
          ),
        ),
      );
    },
  );
}

class AppUpdateSettings extends StatefulWidget {
  const AppUpdateSettings({super.key, required this.service});
  final AppUpdateService service;

  @override
  State<AppUpdateSettings> createState() => _AppUpdateSettingsState();
}

class _AppUpdateSettingsState extends State<AppUpdateSettings> {
  UpdateCheckResult? _result;

  Future<void> _check() async {
    final result = await widget.service.check(manual: true);
    if (mounted) setState(() => _result = result);
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: widget.service,
    builder: (context, _) {
      final l = AppLocalizations.of(context);
      final service = widget.service;
      final release = service.available;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SettingsRow(
            title: l.updateAppTitle,
            description: service.checking
                ? l.updateChecking
                : switch (_result) {
                    UpdateCheckResult.failed => l.updateCheckFailed,
                    UpdateCheckResult.current => l.updateCurrent,
                    _ =>
                      release == null
                          ? l.updateNotChecked
                          : l.updateAvailable(release.tag),
                  },
            control: ShadButton.outline(
              key: const ValueKey('check-app-update'),
              onPressed: service.checking ? null : _check,
              child: Text(service.checking ? l.updateChecking : l.updateCheck),
            ),
          ),
          if (release != null)
            SettingsRow(
              title: l.updateAvailable(release.tag),
              control: ShadButton(
                onPressed: () => _openRelease(context, release),
                child: Text(l.updateViewRelease),
              ),
            ),
        ],
      );
    },
  );
}

/// Keeps policy checks active even while the update screen replaces navigation.
class AppUpdateGate extends StatefulWidget {
  const AppUpdateGate({
    super.key,
    required this.service,
    required this.child,
    this.checkRelease = true,
  });

  final AppUpdateService service;
  final Widget child;
  final bool checkRelease;

  @override
  State<AppUpdateGate> createState() => _AppUpdateGateState();
}

class _AppUpdateGateState extends State<AppUpdateGate>
    with WidgetsBindingObserver {
  Timer? _poll;
  bool _retryFailed = false;
  AppUpdatePolicyService get _policy => widget.service.policy!;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (WidgetsBinding.instance.lifecycleState == null ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _startPolling();
    }
  }

  void _refresh() {
    if (widget.checkRelease) {
      unawaited(widget.service.check());
    } else {
      unawaited(_policy.refresh());
    }
  }

  void _startPolling() {
    _refresh();
    _poll ??= Timer.periodic(AppUpdatePolicyService.pollInterval, (_) {
      _refresh();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _startPolling();
    } else {
      _poll?.cancel();
      _poll = null;
    }
  }

  Future<void> _retry() async {
    setState(() => _retryFailed = false);
    final ok = await _policy.refresh(manual: true);
    if (mounted) setState(() => _retryFailed = !ok);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _poll?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([_policy, widget.service]),
    child: widget.child,
    builder: (context, child) {
      final policy = _policy.current;
      if (policy == null || _policy.requiredScope != AppUpdateScope.app) {
        return child!;
      }
      final l = AppLocalizations.of(context);
      final release = AppRelease('v${policy.latestVersion}', policy.updateUrl);
      final channel = _policy.installed!.channel;
      final manualTv =
          channel == 'tvos' ||
          channel == 'tizen' ||
          channel == 'vega' ||
          channel == 'webos' ||
          channel == 'android-tv';
      // This screen covers the navigator, so a code cannot be a dialog here.
      final showCode = channel != 'tvos' && AppExperience.isTelevision(context);
      final playStore = policy.updateUrl.host == 'play.google.com';
      return Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(24),
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 480),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l.updateRequiredTitle,
                      style: Theme.of(context).textTheme.headlineSmall,
                    ),
                    const SizedBox(height: 12),
                    Text(l.updateAvailable(release.tag)),
                    if (showCode) ...[
                      const SizedBox(height: 12),
                      ExternalLinkCode(uri: policy.updateUrl, size: 180),
                    ] else if (manualTv) ...[
                      const SizedBox(height: 12),
                      Text(
                        channel == 'tvos'
                            ? l.updateAppleTvInstructions
                            : policy.updateUrl.toString(),
                      ),
                    ],
                    const SizedBox(height: 20),
                    Wrap(
                      spacing: 12,
                      runSpacing: 8,
                      children: [
                        if (channel != 'tvos' && (!showCode || playStore))
                          ShadButton(
                            autofocus: true,
                            onPressed: () => showCode
                                ? _openPlayStore(release)
                                : _openRelease(context, release),
                            child: Text(l.updateViewRelease),
                          ),
                        ShadButton.outline(
                          autofocus:
                              channel == 'tvos' || showCode && !playStore,
                          onPressed: _policy.checking ? null : _retry,
                          child: Text(
                            _policy.checking ? l.updateChecking : l.updateCheck,
                          ),
                        ),
                      ],
                    ),
                    if (_retryFailed) ...[
                      const SizedBox(height: 12),
                      Text(l.updateCheckFailed),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}
