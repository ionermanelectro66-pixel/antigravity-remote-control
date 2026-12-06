import 'dart:convert';

import 'package:flutter/material.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../shared/apple_theme.dart';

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
    final isDark = theme.brightness == Brightness.dark;
    final isPending = permission.status == PermissionStatus.pending;
    final highContrast = MediaQuery.highContrastOf(context);

    final cardColor = isDark
        ? AppleDarkColors.secondarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final denyBgColor = isDark
        ? AppleDarkColors.tertiarySystemBackground
        : AppleLightColors.tertiarySystemBackground;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final greenColor =
        isDark ? AppleDarkColors.systemGreen : AppleLightColors.systemGreen;
    final orangeColor =
        isDark ? AppleDarkColors.systemOrange : AppleLightColors.systemOrange;
    final redColor =
        isDark ? AppleDarkColors.systemRed : AppleLightColors.systemRed;
    final mutedColor =
        isDark ? AppleDarkColors.chevron : AppleLightColors.separator;

    final Color accentColor = switch (permission.status) {
      PermissionStatus.pending => orangeColor,
      PermissionStatus.resolved =>
        permission.decision == PermissionDecision.approve
            ? greenColor
            : redColor,
      PermissionStatus.expired => mutedColor,
    };

    final String statusLabel = switch (permission.status) {
      PermissionStatus.pending => 'Action Required',
      PermissionStatus.resolved =>
        permission.decision == PermissionDecision.approve
            ? 'Approved'
            : 'Denied',
      PermissionStatus.expired => 'Expired',
    };

    final Color borderColor = highContrast
        ? accentColor
        : (isPending
            ? accentColor.withValues(alpha: 0.45)
            : separatorColor);
    final double borderWidth = highContrast ? 1.5 : (isPending ? 1.0 : 0.5);

    return Container(
      margin: const EdgeInsets.symmetric(vertical: 6),
      padding: EdgeInsets.all(AppleTypography.scaledSpacing(context, 14)),
      decoration: BoxDecoration(
        color: cardColor,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: borderColor,
          width: borderWidth,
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
                  style: AppleTypography.titleMedium(
                    context,
                    color: labelColor,
                  ),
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
                color: secondaryLabelColor,
              ),
            ),
          ],
          if (permission.args.isNotEmpty) ...[
            const SizedBox(height: 8),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: isDark
                    ? AppleDarkColors.systemBackground
                    : AppleLightColors.systemBackground,
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: separatorColor, width: 0.5),
              ),
              child: SelectableText(
                const JsonEncoder.withIndent('  ').convert(permission.args),
                style: AppleTypography.caption(
                  context,
                  color: labelColor,
                ).copyWith(fontFamily: 'monospace'),
              ),
            ),
          ],
          if (errorMessage != null && errorMessage!.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              errorMessage!,
              style: AppleTypography.caption(context, color: redColor),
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
                      style: OutlinedButton.styleFrom(
                        backgroundColor: denyBgColor,
                        foregroundColor: redColor,
                        disabledBackgroundColor:
                            denyBgColor.withValues(alpha: 0.5),
                        disabledForegroundColor:
                            redColor.withValues(alpha: 0.5),
                        side: BorderSide(color: separatorColor, width: 0.5),
                      ),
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
                      style: FilledButton.styleFrom(
                        backgroundColor: greenColor,
                        foregroundColor: AppleDarkColors.onAccent,
                        disabledBackgroundColor:
                            greenColor.withValues(alpha: 0.5),
                        disabledForegroundColor:
                            AppleDarkColors.onAccent.withValues(alpha: 0.7),
                      ),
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
