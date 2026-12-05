import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../state/providers.dart';

/// Master sidebar displaying badged ACP & Desktop sessions, Desktop sync,
/// New ACP Session sheet, and Unpair action.
class SessionsPanel extends ConsumerWidget {
  const SessionsPanel({super.key});

  Future<void> _openNewSessionSheet(
    BuildContext context,
    WidgetRef ref,
  ) async {
    unawaited(ref.read(workspacesProvider.notifier).refresh());
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (sheetContext) => const _NewAcpSessionSheet(),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final sessionsState = ref.watch(sessionsProvider);
    final colors = Theme.of(context).colorScheme;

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
                  style: AppleTypography.titleLarge(context),
                ),
              ),
              ApplePressScale(
                enabled: !sessionsState.isSyncingDesktop,
                child: IconButton(
                  tooltip: 'Sync Desktop Sessions',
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
              onPressed: () => _openNewSessionSheet(context, ref),
              icon: const Icon(Icons.add_rounded),
              label: const Text('New ACP Session'),
            ),
          ),
        ),
        const SizedBox(height: 12),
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
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          )
        else
          Expanded(
            child: RefreshIndicator(
              onRefresh: () =>
                  ref.read(sessionsProvider.notifier).loadSessions(),
              child: ListView.separated(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 16),
                itemCount: sessionsState.items.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (context, index) {
                  final session = sessionsState.items[index];
                  final isSelected =
                      session.sessionId == sessionsState.selectedSessionId;
                  return _SessionCard(
                    session: session,
                    selected: isSelected,
                    onTap: () {
                      ref
                          .read(sessionsProvider.notifier)
                          .selectSession(session.sessionId);
                      final scaffold = Scaffold.maybeOf(context);
                      if (scaffold != null && scaffold.isDrawerOpen) {
                        scaffold.closeDrawer();
                      }
                    },
                  );
                },
              ),
            ),
          ),
      ],
    );
  }
}

class _SessionCard extends StatelessWidget {
  const _SessionCard({
    required this.session,
    required this.selected,
    required this.onTap,
  });

  final SessionItem session;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final isAcp = session.source == SessionSource.acp;
    final badgeColor = isAcp ? colors.primary : const Color(0xFF5E5CE6);
    final pendingCount = session.pendingPermissions
        .where((p) => p.status == PermissionStatus.pending)
        .length;

    final stateColor = switch (session.state) {
      SessionState.ready || SessionState.idle => const Color(0xFF34C759),
      SessionState.running || SessionState.connecting => colors.primary,
      SessionState.awaitingPermission => const Color(0xFFFF9F0A),
      SessionState.error => colors.error,
      SessionState.closed => colors.outline,
    };

    return ApplePressScale(
      child: Material(
        color: selected
            ? colors.primaryContainer.withValues(alpha: 0.65)
            : colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(12),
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
                        color: badgeColor.withValues(alpha: 0.14),
                        borderRadius: BorderRadius.circular(999),
                      ),
                      child: Text(
                        isAcp ? 'ACP' : 'Desktop',
                        style: AppleTypography.badge(
                          context,
                          color: badgeColor,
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
                          color: colors.onSurfaceVariant,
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
                          color: const Color(0xFFFF9F0A),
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
                  style: AppleTypography.titleMedium(context),
                ),
                if (session.cwd != null && session.cwd!.isNotEmpty) ...[
                  const SizedBox(height: 2),
                  Text(
                    session.cwd!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: AppleTypography.caption(
                      context,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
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
