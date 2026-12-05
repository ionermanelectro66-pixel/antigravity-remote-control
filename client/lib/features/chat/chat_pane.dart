import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../state/providers.dart';
import 'permission_gate_card.dart';

/// Translucent chat workspace displaying streaming Markdown, collapsible
/// thought blocks, tool-call status cards, inline permission gates, and a
/// floating prompt composer.
class ChatPane extends ConsumerStatefulWidget {
  const ChatPane({super.key});

  @override
  ConsumerState<ChatPane> createState() => _ChatPaneState();
}

class _ChatPaneState extends ConsumerState<ChatPane> {
  final TextEditingController _promptController = TextEditingController();
  final ScrollController _scrollController = ScrollController();

  @override
  void dispose() {
    _promptController.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  Future<void> _submitPrompt(String sessionId) async {
    final text = _promptController.text.trim();
    if (text.isEmpty) {
      return;
    }
    _promptController.clear();
    await ref
        .read(chatProvider.notifier)
        .sendPrompt(sessionId: sessionId, text: text);
    if (_scrollController.hasClients) {
      unawaited(
        _scrollController.animateTo(
          _scrollController.position.maxScrollExtent + 120,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOutCubic,
        ),
      );
    }
  }

  void _retryConnection() {
    unawaited(ref.read(connectionProvider.notifier).reconnect());
    unawaited(ref.read(sessionsProvider.notifier).loadSessions());
  }

  @override
  Widget build(BuildContext context) {
    final sessionsState = ref.watch(sessionsProvider);
    final connectionState = ref.watch(connectionProvider);
    final chatState = ref.watch(chatProvider);

    final selectedSession = sessionsState.selectedSession;
    final entries = chatState.entriesFor(selectedSession?.sessionId);

    final String? bannerError = sessionsState.errorMessage ??
        chatState.errorMessage ??
        connectionState.errorMessage;
    final bool isLocalNetError = sessionsState.isLocalNetworkError ||
        chatState.isLocalNetworkError ||
        connectionState.isLocalNetworkError;

    const double headerHeight = 64.0;
    const double composerHeight = 76.0;

    return Stack(
      children: [
        Positioned.fill(
          child: selectedSession == null
              ? _EmptyChatView(
                  hasError: bannerError != null,
                  onRefresh: _retryConnection,
                )
              : entries.isEmpty
                  ? Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 24),
                        child: Text(
                          selectedSession.source == SessionSource.desktop
                              ? 'Synced from Antigravity Desktop. Send a prompt or wait for live activity.'
                              : 'Session ready. Send a prompt to begin.',
                          textAlign: TextAlign.center,
                          style: AppleTypography.body(
                            context,
                            color: Theme.of(context)
                                .colorScheme
                                .onSurfaceVariant,
                          ),
                        ),
                      ),
                    )
                  : ListView.builder(
                      controller: _scrollController,
                      padding: EdgeInsets.fromLTRB(
                        16,
                        headerHeight + (bannerError != null ? 88 : 16),
                        16,
                        composerHeight + 24,
                      ),
                      itemCount: entries.length,
                      itemBuilder: (context, index) {
                        final entry = entries[index];
                        return _ChatEntryTile(
                          entry: entry,
                          sessionId: selectedSession.sessionId,
                          resolvingPermissions: chatState.resolvingPermissions,
                          onPermissionDecision: (requestId, decision) {
                            unawaited(
                              ref
                                  .read(chatProvider.notifier)
                                  .respondPermission(
                                    sessionId: selectedSession.sessionId,
                                    requestId: requestId,
                                    decision: decision,
                                  ),
                            );
                          },
                        );
                      },
                    ),
        ),
        Positioned(
          top: 0,
          left: 0,
          right: 0,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              AppleGlassBar(
                catchlightBottom: true,
                padding:
                    const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
                child: _ChatHeader(
                  session: selectedSession,
                  connectionPhase: connectionState.phase,
                ),
              ),
              if (bannerError != null)
                _ConnectionErrorBanner(
                  message: bannerError,
                  isLocalNetworkError: isLocalNetError,
                  onRetry: _retryConnection,
                ),
            ],
          ),
        ),
        if (selectedSession != null)
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: AppleGlassBar(
              catchlightTop: true,
              catchlightBottom: false,
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              child: SafeArea(
                top: false,
                child: Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _promptController,
                        minLines: 1,
                        maxLines: 4,
                        textInputAction: TextInputAction.send,
                        onSubmitted: (_) =>
                            _submitPrompt(selectedSession.sessionId),
                        decoration: InputDecoration(
                          hintText: 'Message ${selectedSession.title}…',
                          isDense: true,
                          filled: true,
                          fillColor: Theme.of(context)
                              .colorScheme
                              .surfaceContainerHighest
                              .withValues(alpha: 0.7),
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 10,
                          ),
                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(20),
                            borderSide: BorderSide.none,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (selectedSession.state == SessionState.running ||
                        selectedSession.state ==
                            SessionState.awaitingPermission)
                      ApplePressScale(
                        enabled: !chatState.isCancelling,
                        child: IconButton.outlined(
                          tooltip: 'Stop',
                          onPressed: chatState.isCancelling
                              ? null
                              : () => ref
                                  .read(chatProvider.notifier)
                                  .cancel(selectedSession.sessionId),
                          icon: const Icon(Icons.stop_rounded),
                        ),
                      ),
                    const SizedBox(width: 4),
                    ApplePressScale(
                      enabled: !chatState.isSending,
                      child: FilledButton.icon(
                        onPressed: chatState.isSending
                            ? null
                            : () => _submitPrompt(selectedSession.sessionId),
                        icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                        label: const Text('Send'),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ChatHeader extends StatelessWidget {
  const _ChatHeader({
    required this.session,
    required this.connectionPhase,
  });

  final SessionItem? session;
  final ConnectionPhase connectionPhase;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final statusColor = switch (connectionPhase) {
      ConnectionPhase.connected => const Color(0xFF34C759),
      ConnectionPhase.connecting ||
      ConnectionPhase.authenticating ||
      ConnectionPhase.reconnecting =>
        const Color(0xFFFF9F0A),
      ConnectionPhase.error => colors.error,
      ConnectionPhase.disconnected => colors.outline,
    };

    return Row(
      children: [
        Container(
          width: 9,
          height: 9,
          decoration: BoxDecoration(
            color: statusColor,
            shape: BoxShape.circle,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                session?.title.isNotEmpty == true
                    ? session!.title
                    : 'No Session Selected',
                style: AppleTypography.titleMedium(context),
                overflow: TextOverflow.ellipsis,
              ),
              if (session != null)
                Text(
                  '${session!.source.wireName.toUpperCase()} • ${session!.state.wireName.replaceAll('_', ' ')}',
                  style: AppleTypography.caption(
                    context,
                    color: colors.onSurfaceVariant,
                  ),
                ),
            ],
          ),
        ),
      ],
    );
  }
}

class _ConnectionErrorBanner extends StatelessWidget {
  const _ConnectionErrorBanner({
    required this.message,
    required this.isLocalNetworkError,
    required this.onRetry,
  });

  final String message;
  final bool isLocalNetworkError;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.errorContainer,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        child: Row(
          children: [
            Icon(
              isLocalNetworkError
                  ? Icons.wifi_tethering_error_rounded
                  : Icons.error_outline_rounded,
              color: colors.onErrorContainer,
              size: 20,
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(
                message,
                style: AppleTypography.caption(
                  context,
                  color: colors.onErrorContainer,
                ),
              ),
            ),
            const SizedBox(width: 8),
            ApplePressScale(
              child: TextButton(
                onPressed: onRetry,
                child: const Text('Retry'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EmptyChatView extends StatelessWidget {
  const _EmptyChatView({
    required this.hasError,
    required this.onRefresh,
  });

  final bool hasError;
  final VoidCallback onRefresh;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.forum_outlined,
              size: 40,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 12),
            Text(
              'Select or start a session',
              style: AppleTypography.titleLarge(context),
            ),
            const SizedBox(height: 6),
            Text(
              'Choose an ACP or Desktop session from the sidebar, or create a new ACP session.',
              textAlign: TextAlign.center,
              style: AppleTypography.body(
                context,
                color: colors.onSurfaceVariant,
              ),
            ),
            if (!hasError) ...[
              const SizedBox(height: 16),
              ApplePressScale(
                child: OutlinedButton.icon(
                  onPressed: onRefresh,
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('Refresh Sessions'),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ChatEntryTile extends StatelessWidget {
  const _ChatEntryTile({
    required this.entry,
    required this.sessionId,
    required this.resolvingPermissions,
    required this.onPermissionDecision,
  });

  final ChatEntry entry;
  final String sessionId;
  final Set<String> resolvingPermissions;
  final void Function(String requestId, PermissionDecision decision)
      onPermissionDecision;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;

    return switch (entry) {
      UserMessageEntry(:final text) => Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            constraints: const BoxConstraints(maxWidth: 560),
            decoration: BoxDecoration(
              color: colors.primary,
              borderRadius: BorderRadius.circular(18),
            ),
            child: SelectableText(
              text,
              style: AppleTypography.body(context, color: colors.onPrimary),
            ),
          ),
        ),
      AssistantMessageEntry(:final text, :final isStreaming) => Container(
          margin: const EdgeInsets.symmetric(vertical: 6),
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MarkdownBody(
                data: text,
                selectable: true,
                styleSheet: MarkdownStyleSheet.fromTheme(Theme.of(context))
                    .copyWith(p: AppleTypography.body(context)),
              ),
              if (isStreaming) ...[
                const SizedBox(height: 6),
                Text(
                  'Streaming…',
                  style: AppleTypography.caption(
                    context,
                    color: colors.primary,
                  ),
                ),
              ],
            ],
          ),
        ),
      ThoughtEntry(:final text) => Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow.withValues(alpha: 0.7),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: ExpansionTile(
            shape: const Border(),
            collapsedShape: const Border(),
            leading: Icon(
              Icons.psychology_outlined,
              size: 18,
              color: colors.onSurfaceVariant,
            ),
            title: Text(
              'Thought process',
              style: AppleTypography.caption(
                context,
                color: colors.onSurfaceVariant,
              ),
            ),
            childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            children: [
              Align(
                alignment: Alignment.centerLeft,
                child: SelectableText(
                  text,
                  style: AppleTypography.caption(
                    context,
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
        ),
      ToolCallEntry(
        :final toolName,
        :final status,
        :final args,
        :final outputPreview,
      ) =>
        Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: colors.surfaceContainerLow,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.build_outlined, size: 16, color: colors.primary),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      toolName,
                      style: AppleTypography.titleMedium(context),
                    ),
                  ),
                  Chip(
                    label: Text(
                      status,
                      style: AppleTypography.badge(context),
                    ),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                ],
              ),
              if (args.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  jsonEncode(args),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: AppleTypography.caption(
                    context,
                    color: colors.onSurfaceVariant,
                  ).copyWith(fontFamily: 'monospace'),
                ),
              ],
              if (outputPreview != null && outputPreview.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  outputPreview,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: AppleTypography.caption(context),
                ),
              ],
            ],
          ),
        ),
      PermissionEntry(:final permission, :final errorMessage) =>
        PermissionGateCard(
          permission: permission,
          isSubmitting: resolvingPermissions.contains(permission.requestId),
          errorMessage: errorMessage,
          onDecision: (decision) =>
              onPermissionDecision(permission.requestId, decision),
        ),
      SystemNoticeEntry(:final message, :final isError) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Center(
            child: Text(
              message,
              style: AppleTypography.caption(
                context,
                color: isError ? colors.error : colors.onSurfaceVariant,
              ),
            ),
          ),
        ),
    };
  }
}
