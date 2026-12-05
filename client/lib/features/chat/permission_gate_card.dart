import 'dart:convert';

import 'package:flutter/material.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';

/// Interactive tool-execution gate requesting explicit Approve / Deny action.
class PermissionGateCard extends StatelessWidget {
  const PermissionGateCard({
    super.key,
    required this.permission,
    required this.isSubmitting,
    required this.onDecision,
    this.errorMessage,
  });

  final PendingPermission permission;
  final bool isSubmitting;
  final ValueChanged<PermissionDecision> onDecision;
  final String? errorMessage;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final isPending = permission.status == PermissionStatus.pending;
    final highContrast = MediaQuery.highContrastOf(context);

    final Color accentColor = switch (permission.status) {
      PermissionStatus.pending => const Color(0xFFFF9F0A),
      PermissionStatus.resolved =>
        permission.decision == PermissionDecision.approve
            ? const Color(0xFF34C759)
            : colors.error,
      PermissionStatus.expired => colors.outline,
    };

    final String statusLabel = switch (permission.status) {
      PermissionStatus.pending => 'Action Required',
      PermissionStatus.resolved =>
        permission.decision == PermissionDecision.approve
            ? 'Approved'
            : 'Denied',
      PermissionStatus.expired => 'Expired',
    };

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: EdgeInsets.all(AppleTypography.scaledSpacing(context, 14)),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: highContrast
              ? accentColor
              : accentColor.withValues(alpha: 0.45),
          width: highContrast ? 1.5 : 1.0,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                isPending
                    ? Icons.shield_outlined
                    : (permission.decision == PermissionDecision.approve
                        ? Icons.verified_outlined
                        : Icons.block_outlined),
                size: 18,
                color: accentColor,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  permission.toolName,
                  style: AppleTypography.titleMedium(context),
                ),
              ),
              Container(
                padding:
                    const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  statusLabel,
                  style: AppleTypography.badge(context, color: accentColor),
                ),
              ),
            ],
          ),
          if (permission.description.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              permission.description,
              style: AppleTypography.body(
                context,
                color: colors.onSurfaceVariant,
              ),
            ),
          ],
          if (permission.args.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: colors.surfaceContainerHighest.withValues(alpha: 0.6),
                borderRadius: BorderRadius.circular(10),
              ),
              child: SelectableText(
                const JsonEncoder.withIndent('  ').convert(permission.args),
                style: AppleTypography.caption(
                  context,
                  color: colors.onSurface,
                ).copyWith(fontFamily: 'monospace'),
              ),
            ),
          ],
          if (errorMessage != null && errorMessage!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              errorMessage!,
              style: AppleTypography.caption(context, color: colors.error),
            ),
          ],
          if (isPending) ...[
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: ApplePressScale(
                    enabled: !isSubmitting,
                    child: OutlinedButton(
                      onPressed: isSubmitting
                          ? null
                          : () => onDecision(PermissionDecision.deny),
                      child: const Text('Deny'),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: ApplePressScale(
                    enabled: !isSubmitting,
                    child: FilledButton(
                      onPressed: isSubmitting
                          ? null
                          : () => onDecision(PermissionDecision.approve),
                      child: Text(isSubmitting ? 'Approving…' : 'Approve'),
                    ),
                  ),
                ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
