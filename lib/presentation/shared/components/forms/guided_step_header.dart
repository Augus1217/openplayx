import 'package:flutter/widgets.dart';
import 'package:shadcn_ui/shadcn_ui.dart';

import '../../../../l10n/l10n.dart';
import '../../foundations/tokens/app_spacing.dart';

/// The progress and prompt shared by source, account and space forms.
class GuidedStepHeader extends StatelessWidget {
  const GuidedStepHeader({
    super.key,
    required this.step,
    required this.total,
    required this.title,
    this.hint,
  });

  final int step, total;
  final String title;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    final theme = ShadTheme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.xl, top: AppSpacing.sm),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (total > 1) ...[
            Semantics(
              liveRegion: true,
              child: Text(
                AppLocalizations.of(context).flowStep(step, total),
                style: theme.textTheme.muted,
              ),
            ),
            const SizedBox(height: AppSpacing.sm),
            Row(
              spacing: AppSpacing.xs,
              children: [
                for (var i = 1; i <= total; i++)
                  Expanded(
                    child: AnimatedContainer(
                      duration: const Duration(milliseconds: 150),
                      height: 4,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(4),
                        color: i <= step
                            ? theme.colorScheme.primary
                            : theme.colorScheme.muted,
                      ),
                    ),
                  ),
              ],
            ),
            const SizedBox(height: AppSpacing.lg),
          ],
          Semantics(
            header: true,
            child: Text(title, style: theme.textTheme.h3),
          ),
          if (hint case final text?) ...[
            const SizedBox(height: AppSpacing.sm),
            Text(text, style: theme.textTheme.muted),
          ],
        ],
      ),
    );
  }
}
