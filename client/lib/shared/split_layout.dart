import 'package:flutter/material.dart';

import 'apple_motion.dart';

/// Responsive iPadOS Master-Detail Split Layout.
///
/// At widths `>= 700dp` (iPad portrait and landscape), renders [master] and
/// [detail] side-by-side separated by a subtle frosted divider. At narrower
/// widths (`< 700dp`), collapses to a single-pane detail view with a slide-out
/// [Drawer] containing [master].
class SplitLayout extends StatelessWidget {
  const SplitLayout({
    super.key,
    required this.master,
    required this.detail,
    this.title = 'Antigravity',
    this.trailing,
    this.breakpoint = 700.0,
  });

  final Widget master;
  final Widget detail;
  final String title;
  final Widget? trailing;
  final double breakpoint;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= breakpoint;
        if (isWide) {
          final masterWidth = constraints.maxWidth >= 960 ? 336.0 : 284.0;
          final separatorColor = isDark
              ? Colors.white.withValues(alpha: 0.10)
              : Colors.black.withValues(alpha: 0.08);
          final sidebarTint = isDark
              ? const Color(0xFF161618)
              : const Color(0xFFF2F2F7);

          return Scaffold(
            body: Row(
              children: [
                SizedBox(
                  width: masterWidth,
                  child: ColoredBox(
                    color: sidebarTint,
                    child: SafeArea(
                      right: false,
                      child: master,
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  color: separatorColor,
                ),
                Expanded(
                  child: SafeArea(
                    left: false,
                    child: detail,
                  ),
                ),
              ],
            ),
          );
        }

        return Scaffold(
          drawer: Drawer(
            width: (constraints.maxWidth * 0.84).clamp(260.0, 340.0),
            child: SafeArea(
              child: master,
            ),
          ),
          body: Column(
            children: [
              AppleGlassBar(
                catchlightBottom: true,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                child: SafeArea(
                  bottom: false,
                  child: Row(
                    children: [
                      Builder(
                        builder: (drawerContext) => ApplePressScale(
                          child: IconButton(
                            icon: const Icon(Icons.menu),
                            tooltip: 'Sessions',
                            onPressed: () =>
                                Scaffold.of(drawerContext).openDrawer(),
                          ),
                        ),
                      ),
                      const SizedBox(width: 4),
                      Expanded(
                        child: Text(
                          title,
                          style: AppleTypography.titleMedium(context),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      ?trailing,
                    ],
                  ),
                ),
              ),
              Expanded(child: detail),
            ],
          ),
        );
      },
    );
  }
}
