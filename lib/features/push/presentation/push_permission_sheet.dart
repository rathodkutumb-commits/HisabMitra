import 'package:flutter/material.dart';

import '../../../core/l10n/l10n_x.dart';

/// Explains group & family updates before Android's own permission dialog.
/// Returns true for "Continue", false or null for "Not now".
Future<bool?> showPushPermissionSheet(BuildContext context) =>
    showModalBottomSheet<bool>(
      context: context,
      useRootNavigator: true,
      showDragHandle: true,
      builder: (_) => const PushPermissionSheet(),
    );

class PushPermissionSheet extends StatelessWidget {
  const PushPermissionSheet({super.key});

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final theme = Theme.of(context);
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(24, 0, 24, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Icon(
              Icons.notifications_active_rounded,
              size: 40,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(height: 12),
            Text(
              l.pushPromptTitle,
              style: theme.textTheme.titleLarge,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              l.pushPromptBody,
              style: theme.textTheme.bodyMedium,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            Row(
              children: [
                Expanded(
                  child: OutlinedButton(
                    key: const Key('push-prompt-not-now'),
                    onPressed: () => Navigator.of(context).pop(false),
                    child: Text(l.pushPromptNotNow),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: FilledButton(
                    key: const Key('push-prompt-continue'),
                    onPressed: () => Navigator.of(context).pop(true),
                    child: Text(l.pushPromptContinue),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
