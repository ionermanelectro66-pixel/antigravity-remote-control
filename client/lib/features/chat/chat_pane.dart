import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../domain/models.dart';
import '../../shared/apple_motion.dart';
import '../../shared/apple_theme.dart';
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
    final isDark = Theme.of(context).brightness == Brightness.dark;

    final canvasColor = isDark
        ? AppleDarkColors.systemBackground
        : AppleLightColors.systemBackground;
    final inputFillColor = isDark
        ? AppleDarkColors.tertiarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final accentColor =
        isDark ? AppleDarkColors.accent : AppleLightColors.accent;
    final onAccentColor =
        isDark ? AppleDarkColors.onAccent : AppleLightColors.onAccent;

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

    return ColoredBox(
      color: canvasColor,
      child: Stack(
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
                              color: secondaryLabelColor,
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
                            resolvingPermissions:
                                chatState.resolvingPermissions,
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
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 10,
                  ),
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
                          style: AppleTypography.body(
                            context,
                            color: labelColor,
                          ),
                          onSubmitted: (_) =>
                              _submitPrompt(selectedSession.sessionId),
                          decoration: InputDecoration(
                            hintText: 'Message ${selectedSession.title}…',
                            hintStyle: AppleTypography.body(
                              context,
                              color: secondaryLabelColor,
                            ),
                            isDense: true,
                            filled: true,
                            fillColor: inputFillColor,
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
                            style: IconButton.styleFrom(
                              foregroundColor: accentColor,
                              side: BorderSide(
                                color: separatorColor,
                                width: 0.5,
                              ),
                            ),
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
                          style: FilledButton.styleFrom(
                            backgroundColor: accentColor,
                            foregroundColor: onAccentColor,
                          ),
                          onPressed: chatState.isSending
                              ? null
                              : () => _submitPrompt(selectedSession.sessionId),
                          icon:
                              const Icon(Icons.arrow_upward_rounded, size: 18),
                          label: const Text('Send'),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;

    final statusColor = switch (connectionPhase) {
      ConnectionPhase.connected =>
        isDark ? AppleDarkColors.systemGreen : AppleLightColors.systemGreen,
      ConnectionPhase.connecting ||
      ConnectionPhase.authenticating ||
      ConnectionPhase.reconnecting =>
        isDark ? AppleDarkColors.systemOrange : AppleLightColors.systemOrange,
      ConnectionPhase.error =>
        isDark ? AppleDarkColors.systemRed : AppleLightColors.systemRed,
      ConnectionPhase.disconnected =>
        isDark ? AppleDarkColors.chevron : AppleLightColors.separator,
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
                style: AppleTypography.titleMedium(context, color: labelColor),
                overflow: TextOverflow.ellipsis,
              ),
              if (session != null)
                Text(
                  '${session!.source.wireName.toUpperCase()} • ${session!.state.wireName.replaceAll('_', ' ')}',
                  style: AppleTypography.caption(
                    context,
                    color: secondaryLabelColor,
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
                style: TextButton.styleFrom(
                  foregroundColor: colors.onErrorContainer,
                ),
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final accentColor =
        isDark ? AppleDarkColors.accent : AppleLightColors.accent;

    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.forum_outlined,
              size: 40,
              color: secondaryLabelColor,
            ),
            const SizedBox(height: 12),
            Text(
              'Select or start a session',
              style: AppleTypography.titleLarge(context, color: labelColor),
            ),
            const SizedBox(height: 6),
            Text(
              'Choose an ACP or Desktop session from the sidebar, or create a new ACP session.',
              textAlign: TextAlign.center,
              style: AppleTypography.body(
                context,
                color: secondaryLabelColor,
              ),
            ),
            if (!hasError) ...[
              const SizedBox(height: 16),
              ApplePressScale(
                child: OutlinedButton.icon(
                  style: OutlinedButton.styleFrom(
                    foregroundColor: accentColor,
                    side: BorderSide(color: separatorColor, width: 0.5),
                  ),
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
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final labelColor =
        isDark ? AppleDarkColors.label : AppleLightColors.label;
    final secondaryLabelColor = isDark
        ? AppleDarkColors.secondaryLabel
        : AppleLightColors.secondaryLabel;
    final cardColor = isDark
        ? AppleDarkColors.secondarySystemBackground
        : AppleLightColors.secondarySystemBackground;
    final userBubbleColor = isDark
        ? AppleDarkColors.tertiarySystemBackground
        : AppleLightColors.accent;
    final userBubbleTextColor =
        isDark ? AppleDarkColors.label : AppleLightColors.onAccent;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;
    final accentColor =
        isDark ? AppleDarkColors.accent : AppleLightColors.accent;
    final redColor =
        isDark ? AppleDarkColors.systemRed : AppleLightColors.systemRed;
    final pillFill = isDark
        ? AppleDarkColors.systemFill
        : AppleLightColors.tertiarySystemBackground;
    final pillTextColor =
        isDark ? const Color(0xFFEBEBF5) : AppleLightColors.label;

    return switch (entry) {
      UserMessageEntry(:final text) => Align(
          alignment: Alignment.centerRight,
          child: Container(
            margin: const EdgeInsets.symmetric(vertical: 6),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            constraints: const BoxConstraints(maxWidth: 560),
            decoration: BoxDecoration(
              color: userBubbleColor,
              borderRadius: const BorderRadius.only(
                topLeft: Radius.circular(18),
                topRight: Radius.circular(18),
                bottomLeft: Radius.circular(18),
                bottomRight: Radius.circular(6),
              ),
            ),
            child: SelectableText(
              text,
              style: AppleTypography.body(context, color: userBubbleTextColor),
            ),
          ),
        ),
      AssistantMessageEntry(:final text, :final isStreaming) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              MarkdownBody(
                data: text,
                selectable: true,
                styleSheet: MarkdownStyleSheet.fromTheme(theme).copyWith(
                  a: TextStyle(
                    color: accentColor,
                    decoration: TextDecoration.underline,
                  ),
                  p: AppleTypography.body(context, color: labelColor),
                  h1: AppleTypography.display(context, color: labelColor),
                  h2: AppleTypography.titleLarge(context, color: labelColor),
                  h3: AppleTypography.titleMedium(context, color: labelColor),
                  code: AppleTypography.caption(
                    context,
                    color: labelColor,
                  ).copyWith(
                    fontFamily: 'monospace',
                    fontSize: 13,
                    backgroundColor: cardColor,
                  ),
                  codeblockPadding: const EdgeInsets.all(12),
                  codeblockDecoration: BoxDecoration(
                    color: cardColor,
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(color: separatorColor, width: 1.0),
                  ),
                  blockquoteDecoration: BoxDecoration(
                    color: cardColor,
                    borderRadius: BorderRadius.circular(8),
                    border: Border(
                      left: BorderSide(color: accentColor, width: 3),
                    ),
                  ),
                  horizontalRuleDecoration: BoxDecoration(
                    border: Border(
                      top: BorderSide(color: separatorColor, width: 0.5),
                    ),
                  ),
                ),
              ),
              if (isStreaming) ...[
                const SizedBox(height: 6),
                Text(
                  'Streaming…',
                  style: AppleTypography.caption(
                    context,
                    color: secondaryLabelColor,
                  ),
                ),
              ],
            ],
          ),
        ),
      ThoughtEntry(:final text) => Container(
          margin: const EdgeInsets.symmetric(vertical: 4),
          decoration: BoxDecoration(
            color: cardColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: separatorColor, width: 0.5),
          ),
          child: ExpansionTile(
            shape: const Border(),
            collapsedShape: const Border(),
            iconColor: secondaryLabelColor,
            collapsedIconColor: secondaryLabelColor,
            leading: Icon(
              Icons.psychology_outlined,
              size: 18,
              color: secondaryLabelColor,
            ),
            title: Text(
              'Thought process',
              style: AppleTypography.caption(
                context,
                color: secondaryLabelColor,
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
                    color: secondaryLabelColor,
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
            color: cardColor,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: separatorColor, width: 0.5),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.build_outlined, size: 16, color: accentColor),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      toolName,
                      style: AppleTypography.titleMedium(
                        context,
                        color: labelColor,
                      ),
                    ),
                  ),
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
                      status,
                      style: AppleTypography.badge(
                        context,
                        color: pillTextColor,
                      ),
                    ),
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
                    color: secondaryLabelColor,
                  ).copyWith(fontFamily: 'monospace'),
                ),
              ],
              if (outputPreview != null && outputPreview.isNotEmpty) ...[
                const SizedBox(height: 6),
                Text(
                  outputPreview,
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: AppleTypography.caption(
                    context,
                    color: labelColor,
                  ),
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
                color: isError ? redColor : secondaryLabelColor,
              ),
            ),
          ),
        ),
    };
  }
}
