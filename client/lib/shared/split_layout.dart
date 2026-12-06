import 'package:flutter/material.dart';

import 'apple_motion.dart';
import 'apple_theme.dart';

/// Responsive iPadOS Master-Detail Split Layout.
///
/// At widths `>= 700dp` (iPad portrait and landscape), renders [master] and
/// [detail] side-by-side separated by a `0.5dp` hairline divider. At narrower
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
    final isDark = Theme.of(context).brightness == Brightness.dark;
    final canvasColor = isDark
        ? AppleDarkColors.systemBackground
        : AppleLightColors.systemBackground;
    final separatorColor =
        isDark ? AppleDarkColors.separator : AppleLightColors.separator;

    return LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= breakpoint;
        if (isWide) {
          final masterWidth = constraints.maxWidth >= 960 ? 320.0 : 284.0;

          return Scaffold(
            backgroundColor: canvasColor,
            body: Row(
              children: [
                SizedBox(
                  width: masterWidth,
                  child: ColoredBox(
                    color: canvasColor,
                    child: SafeArea(
                      right: false,
                      child: master,
                    ),
                  ),
                ),
                Container(
                  width: 0.5,
                  color: separatorColor,
                ),
                Expanded(
                  child: ColoredBox(
                    color: canvasColor,
                    child: SafeArea(
                      left: false,
                      child: detail,
                    ),
                  ),
                ),
              ],
            ),
          );
        }

        return Scaffold(
          backgroundColor: canvasColor,
          drawer: Drawer(
            backgroundColor: canvasColor,
            surfaceTintColor: Colors.transparent,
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
              Expanded(
                child: ColoredBox(
                  color: canvasColor,
                  child: detail,
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}
