import 'dart:async';

import 'package:flutter/cupertino.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../shared/apple_theme.dart';
import '../../state/providers.dart';

/// Master sidebar displaying iOS 16 inset-grouped ACP & Desktop sessions,
/// Desktop sync, New ACP Session sheet, and Unpair action.
class SessionsPanel extends ConsumerWidget {
  const SessionsPanel({super.key});

  Future<void> _openNewSessionSheet(
    BuildContext context,
    WidgetRef ref,
  ) async {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    unawaited(ref.read(workspacesProvider.notifier).refresh());
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: isDark
          ? AppleDarkColors.secondarySystemBackground
          : AppleLightColors.systemBackground,
      builder: (sheetContext) => const _NewAcpSessionSheet(),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessionsState = ref.watch(sessionsProvider);
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final cardColor = isDark
        ? AppleDarkColors.secondarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final accentColor =
        isDark ? AppleDarkColors.accent : AppleLightColors.accent;
    final onAccentColor =
        isDark ? AppleDarkColors.onAccent : AppleLightColors.onAccent;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 12, 10),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Sessions',
                  style: AppleTypography.titleLarge(context, color: labelColor),
                ),
              ),
              ApplePressScale(
                enabled: !sessionsState.isSyncingDesktop,
                child: IconButton(
                  tooltip: 'Sync Desktop Sessions',
                  color: accentColor,
                  onPressed: sessionsState.isSyncingDesktop
                      ? null
                      : () => ref
                          .read(sessionsProvider.notifier)
                          .syncDesktopSessions(),
                  icon: sessionsState.isSyncingDesktop
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.sync_rounded),
                ),
              ),
              ApplePressScale(
                child: IconButton(
                  tooltip: 'Unpair Bridge',
                  color: secondaryLabelColor,
                  onPressed: () =>
                      ref.read(pairingConfigProvider.notifier).unpair(),
                  icon: const Icon(Icons.link_off_rounded),
                ),
              ),
            ],
          ),
        ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: ApplePressScale(
            child: FilledButton.icon(
              style: FilledButton.styleFrom(
                backgroundColor: accentColor,
                foregroundColor: onAccentColor,
              ),
              onPressed: () => _openNewSessionSheet(context, ref),
              icon: const Icon(Icons.add_rounded),
              label: const Text('New ACP Session'),
            ),
          ),
        ),
        const SizedBox(height: 14),
        if (sessionsState.isLoading && sessionsState.items.isEmpty)
          const Expanded(
            child: Center(child: CircularProgressIndicator()),
          )
        else if (sessionsState.items.isEmpty)
          Expanded(
            child: Center(
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Text(
                  'No active sessions.\nTap "New ACP Session" or sync Desktop.',
                  textAlign: TextAlign.center,
                  style: AppleTypography.caption(
                    context,
                    color: secondaryLabelColor,
                  ),
                ),
              ),
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 0, 16, 8),
            child: Text(
              'SESSIONS',
              style: TextStyle(
                fontSize: 13,
                fontWeight: FontWeight.w500,
                letterSpacing: 0.5,
                color: secondaryLabelColor,
              ),
            ),
          ),
          Expanded(
            child: RefreshIndicator(
              onRefresh: () =>
                  ref.read(sessionsProvider.notifier).loadSessions(),
              child: ListView(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 16),
                physics: const AlwaysScrollableScrollPhysics(),
                children: [
                  Container(
                    decoration: BoxDecoration(
                      color: cardColor,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(10),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          for (var i = 0;
                              i < sessionsState.items.length;
                              i++) ...[
                            if (i > 0)
                              Container(
                                height: 0.5,
                                color: separatorColor,
                              ),
                            _SessionCard(
                              session: sessionsState.items[i],
                              selected: sessionsState.items[i].sessionId ==
                                  sessionsState.selectedSessionId,
                              isFirst: i == 0,
                              isLast: i == sessionsState.items.length - 1,
                              onTap: () {
                                ref
                                    .read(sessionsProvider.notifier)
                                    .selectSession(
                                      sessionsState.items[i].sessionId,
                                    );
                                final scaffold = Scaffold.maybeOf(context);
                                if (scaffold != null && scaffold.isDrawerOpen) {
                                  scaffold.closeDrawer();
                                }
                              },
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.session,
    required this.selected,
    required this.isFirst,
    required this.isLast,
    required this.onTap,
  });

  final SessionItem session;
  final bool selected;
  final bool isFirst;
  final bool isLast;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final cardColor = isDark
        ? AppleDarkColors.secondarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final selectedColor = isDark
        ? AppleDarkColors.tertiarySystemBackground
        : AppleLightColors.tertiarySystemBackground;
    final selectedBorderColor =
        isDark ? AppleDarkColors.chevron : AppleLightColors.separator;
    final chevronColor =
        isDark ? AppleDarkColors.chevron : AppleLightColors.separator;
    final pillFill =
        isDark ? AppleDarkColors.systemFill : const Color(0x1F787880);
    final pillTextColor =
        isDark ? const Color(0xFFEBEBF5) : AppleLightColors.label;

    final isAcp = session.source == SessionSource.acp;
    final pendingCount = session.pendingPermissions
        .where((p) => p.status == PermissionStatus.pending)
        .length;

    final stateColor = switch (session.state) {
      SessionState.ready || SessionState.idle =>
        isDark ? AppleDarkColors.systemGreen : AppleLightColors.systemGreen,
      SessionState.running || SessionState.connecting =>
        isDark ? AppleDarkColors.accent : AppleLightColors.accent,
      SessionState.awaitingPermission =>
        isDark ? AppleDarkColors.systemOrange : AppleLightColors.systemOrange,
      SessionState.error =>
        isDark ? AppleDarkColors.systemRed : AppleLightColors.systemRed,
      SessionState.closed =>
        isDark ? AppleDarkColors.chevron : AppleLightColors.tertiaryLabel,
    };

    final rowRadius = BorderRadius.vertical(
      top: isFirst ? const Radius.circular(10) : Radius.zero,
      bottom: isLast ? const Radius.circular(10) : Radius.zero,
    );

    return ApplePressScale(
      child: Material(
        color: selected ? selectedColor : cardColor,
        shape: RoundedRectangleBorder(
          borderRadius: rowRadius,
          side: selected
              ? BorderSide(color: selectedBorderColor, width: 0.5)
              : BorderSide.none,
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          borderRadius: rowRadius,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: pillFill,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              isAcp ? 'ACP' : 'Desktop',
                              style: AppleTypography.badge(
                                context,
                                color: pillTextColor,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: stateColor,
                              shape: BoxShape.circle,
                            ),
                          ),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Text(
                              session.state.wireName.replaceAll('_', ' '),
                              style: AppleTypography.caption(
                                context,
                                color: secondaryLabelColor,
                              ),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                          if (pendingCount > 0)
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 7,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: isDark
                                    ? AppleDarkColors.systemOrange
                                    : AppleLightColors.systemOrange,
                                borderRadius: BorderRadius.circular(999),
                              ),
                              child: Text(
                                '$pendingCount',
                                style: AppleTypography.badge(
                                  context,
                                  color: Colors.black,
                                ),
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Text(
                        session.title.isNotEmpty
                            ? session.title
                            : session.sessionId,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppleTypography.titleMedium(
                          context,
                          color: labelColor,
                        ),
                      ),
                      if (session.cwd != null && session.cwd!.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(
                          session.cwd!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppleTypography.caption(
                            context,
                            color: secondaryLabelColor,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                Icon(
                  CupertinoIcons.chevron_right,
                  size: 16,
                  color: chevronColor,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _NewAcpSessionSheet extends ConsumerStatefulWidget {
  const _NewAcpSessionSheet();

  @override
  ConsumerState<_NewAcpSessionSheet> createState() =>
      _NewAcpSessionSheetState();
}

class _NewAcpSessionSheetState extends ConsumerState<_NewAcpSessionSheet> {
  final TextEditingController _promptController = TextEditingController();
  String? _selectedWorkspace;
  bool _submitting = false;
  String? _error;

  @override
  void dispose() {
    _promptController.dispose();
    super.dispose();
  }

  Future<void> _create() async {
    final cwd = _selectedWorkspace;
    if (cwd == null || cwd.isEmpty || _submitting) {
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });

    try {
      await ref.read(sessionsProvider.notifier).createAcpSession(
            cwd: cwd,
            prompt: _promptController.text,
          );
      if (mounted) {
        Navigator.of(context).pop();
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _error = e.toString();
          _submitting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final workspacesAsync = ref.watch(workspacesProvider);
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;

    return Padding(
      padding: EdgeInsets.fromLTRB(20, 20, 20, 20 + bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            'New ACP Session',
            style: AppleTypography.titleLarge(context),
          ),
          const SizedBox(height: 14),
          workspacesAsync.when(
            loading: () => const Padding(
              padding: EdgeInsets.symmetric(vertical: 16),
              child: Center(child: CircularProgressIndicator()),
            ),
            error: (err, _) => Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  'Failed to load workspaces: $err',
                  style: AppleTypography.caption(
                    context,
                    color: Theme.of(context).colorScheme.error,
                  ),
                ),
                TextButton(
                  onPressed: () =>
                      ref.read(workspacesProvider.notifier).refresh(),
                  child: const Text('Retry'),
                ),
              ],
            ),
            data: (roots) {
              if (roots.isEmpty) {
                return Text(
                  'No allowed workspaces configured on the bridge.',
                  style: AppleTypography.body(context),
                );
              }
              final effective = _selectedWorkspace != null &&
                      roots.contains(_selectedWorkspace)
                  ? _selectedWorkspace!
                  : roots.first;
              if (_selectedWorkspace != effective) {
                WidgetsBinding.instance.addPostFrameCallback((_) {
                  if (mounted) {
                    setState(() => _selectedWorkspace = effective);
                  }
                });
              }

              return DropdownButtonFormField<String>(
                initialValue: effective,
                isExpanded: true,
                decoration: const InputDecoration(
                  labelText: 'Workspace',
                  border: OutlineInputBorder(),
                ),
                items: roots
                    .map(
                      (root) => DropdownMenuItem<String>(
                        value: root,
                        child: Text(root, overflow: TextOverflow.ellipsis),
                      ),
                    )
                    .toList(growable: false),
                onChanged: _submitting
                    ? null
                    : (value) => setState(() => _selectedWorkspace = value),
              );
            },
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _promptController,
            enabled: !_submitting,
            minLines: 2,
            maxLines: 4,
            decoration: const InputDecoration(
              labelText: 'Initial Prompt (optional)',
              hintText: 'Summarize recent changes or run tests…',
              border: OutlineInputBorder(),
            ),
          ),
          if (_error != null) ...[
            const SizedBox(height: 10),
            Text(
              _error!,
              style: AppleTypography.caption(
                context,
                color: Theme.of(context).colorScheme.error,
              ),
            ),
          ],
          const SizedBox(height: 16),
          Row(
            mainAxisAlignment: MainAxisAlignment.end,
            children: [
              TextButton(
                onPressed:
                    _submitting ? null : () => Navigator.of(context).pop(),
                child: const Text('Cancel'),
              ),
              const SizedBox(width: 8),
              ApplePressScale(
                enabled: !_submitting && _selectedWorkspace != null,
                child: FilledButton(
                  onPressed: (_submitting || _selectedWorkspace == null)
                      ? null
                      : _create,
                  child: Text(_submitting ? 'Starting…' : 'Start Session'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
