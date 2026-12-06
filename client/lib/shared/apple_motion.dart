import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/physics.dart';

import 'apple_theme.dart';

/// Designer-friendly spring parameters matching Apple's *Designing Fluid
/// Interfaces* (`dampingRatio` + `response` in seconds).
abstract final class AppleSprings {
  /// Default critically damped ratio (no overshoot) for standard UI transitions.
  static const double standardDampingRatio = 1.0;

  /// Standard UI transition response time (~0.35s).
  static const double standardResponse = 0.35;

  /// Slightly under-damped ratio for sheet, drawer, and momentum-driven UI.
  static const double sheetDampingRatio = 0.82;

  /// Snappy sheet/drawer response time (~0.32s).
  static const double sheetResponse = 0.32;

  /// Converts `(dampingRatio, response)` into a Flutter [SpringDescription].
  static SpringDescription description({
    double dampingRatio = standardDampingRatio,
    double response = standardResponse,
  }) {
    final safeResponse = math.max(response, 0.05);
    final omega = (2 * math.pi) / safeResponse;
    final stiffness = omega * omega;
    return SpringDescription.withDampingRatio(
      mass: 1.0,
      stiffness: stiffness,
      ratio: dampingRatio,
    );
  }

  /// Creates a critically damped spring simulation for standard UI transitions.
  static SpringSimulation standardSimulation({
    double start = 0.0,
    double end = 1.0,
    double velocity = 0.0,
    double response = standardResponse,
  }) {
    return SpringSimulation(
      description(dampingRatio: standardDampingRatio, response: response),
      start,
      end,
      velocity,
    );
  }

  /// Creates a slightly under-damped spring simulation for sheets and drawers.
  static SpringSimulation sheetSimulation({
    double start = 0.0,
    double end = 1.0,
    double velocity = 0.0,
    double response = sheetResponse,
  }) {
    return SpringSimulation(
      description(dampingRatio: sheetDampingRatio, response: response),
      start,
      end,
      velocity,
    );
  }
}

/// Instant pointer-down press feedback (`0.97` scale in ~100ms, interruptible
/// spring release). Respects [MediaQuery.disableAnimationsOf].
class ApplePressScale extends StatefulWidget {
  const ApplePressScale({
    super.key,
    required this.child,
    this.enabled = true,
    this.pressedScale = 0.97,
  });

  final Widget child;
  final bool enabled;
  final double pressedScale;

  @override
  State<ApplePressScale> createState() => _ApplePressScaleState();
}

class _ApplePressScaleState extends State<ApplePressScale>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController.unbounded(
      vsync: this,
      value: 1.0,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _pressDown() {
    if (!widget.enabled || MediaQuery.disableAnimationsOf(context)) {
      return;
    }
    _controller.animateTo(
      widget.pressedScale,
      duration: const Duration(milliseconds: 100),
      curve: Curves.easeOut,
    );
  }

  void _release() {
    if (!widget.enabled || MediaQuery.disableAnimationsOf(context)) {
      if (_controller.value != 1.0) {
        _controller.value = 1.0;
      }
      return;
    }
    final simulation = AppleSprings.standardSimulation(
      start: _controller.value,
      end: 1.0,
      velocity: _controller.velocity,
      response: 0.28,
    );
    _controller.animateWith(simulation);
  }

  @override
  Widget build(BuildContext context) {
    return Listener(
      behavior: HitTestBehavior.translucent,
      onPointerDown: (_) => _pressDown(),
      onPointerUp: (_) => _release(),
      onPointerCancel: (_) => _release(),
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, child) {
          return Transform.scale(
            scale: _controller.value,
            child: child,
          );
        },
        child: widget.child,
      ),
    );
  }
}

/// Translucent frosted glass chrome with `BackdropFilter`, semi-transparent tint,
/// and a `1px` bright edge catchlight.
///
/// Automatically degrades to a solid, bordered surface when
/// [MediaQuery.highContrastOf] is active. Never stack two light translucent
/// surfaces on top of each other.
class AppleGlassBar extends StatelessWidget {
  const AppleGlassBar({
    super.key,
    required this.child,
    this.padding,
    this.borderRadius,
    this.catchlightTop = false,
    this.catchlightBottom = true,
    this.blurSigma = 20.0,
  });

  final Widget child;
  final EdgeInsetsGeometry? padding;
  final BorderRadius? borderRadius;
  final bool catchlightTop;
  final bool catchlightBottom;
  final double blurSigma;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);

    final Color backgroundColor;
    final Color catchlightColor;
    final Color? contrastBorderColor;

    final double borderWidth = highContrast ? 1.0 : 0.5;
    if (highContrast) {
      backgroundColor =
          isDark ? const Color(0xFF141416) : const Color(0xFFFFFFFF);
      catchlightColor =
          isDark ? const Color(0xFF636366) : const Color(0xFF1C1C1E);
      contrastBorderColor = catchlightColor;
    } else {
      backgroundColor = isDark
          ? AppleDarkColors.secondarySystemBackground.withValues(alpha: 0.82)
          : const Color(0xFFF9F9FB).withValues(alpha: 0.76);
      catchlightColor = isDark
          ? AppleDarkColors.separator
          : Colors.white.withValues(alpha: 0.65);
      contrastBorderColor = isDark
          ? AppleDarkColors.separator
          : Colors.black.withValues(alpha: 0.06);
    }

    final border = Border(
      top: catchlightTop
          ? BorderSide(color: catchlightColor, width: borderWidth)
          : BorderSide.none,
      bottom: catchlightBottom
          ? BorderSide(
              color: contrastBorderColor,
              width: borderWidth,
            )
          : BorderSide.none,
    );

    final content = DecoratedBox(
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: borderRadius,
        border: border,
      ),
      child: padding != null ? Padding(padding: padding!, child: child) : child,
    );

    if (highContrast) {
      return content;
    }

    final clipped = borderRadius != null
        ? ClipRRect(
            borderRadius: borderRadius!,
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: content,
            ),
          )
        : ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blurSigma, sigmaY: blurSigma),
              child: content,
            ),
          );

    return clipped;
  }
}

/// Switches between states using a critically damped slide+fade transition, or
/// swaps to a gentle 200ms opacity cross-fade when
/// [MediaQuery.disableAnimationsOf] is active.
class AppleAdaptiveSwitcher extends StatelessWidget {
  const AppleAdaptiveSwitcher({
    super.key,
    required this.child,
    this.slideOffset = const Offset(0.0, 0.04),
  });

  final Widget child;
  final Offset slideOffset;

  @override
  Widget build(BuildContext context) {
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return AnimatedSwitcher(
      duration: reduceMotion
          ? const Duration(milliseconds: 200)
          : const Duration(milliseconds: 350),
      switchInCurve: reduceMotion ? Curves.easeOut : Curves.easeOutCubic,
      switchOutCurve: Curves.easeIn,
      transitionBuilder: (widget, animation) {
        if (reduceMotion) {
          return FadeTransition(opacity: animation, child: widget);
        }
        return FadeTransition(
          opacity: animation,
          child: SlideTransition(
            position: Tween<Offset>(
              begin: slideOffset,
              end: Offset.zero,
            ).animate(animation),
            child: widget,
          ),
        );
      },
      child: child,
    );
  }
}

/// Optical typography helpers applying size-specific tracking and leading.
/// Respects [MediaQuery.textScalerOf] automatically via Flutter's text layout.
abstract final class AppleTypography {
  static TextStyle display(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.headlineMedium;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 28,
      fontWeight: FontWeight.w700,
      letterSpacing: -0.56,
      height: 1.12,
      color: color,
    );
  }

  static TextStyle titleLarge(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.titleLarge;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 20,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.35,
      height: 1.2,
      color: color,
    );
  }

  static TextStyle titleMedium(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.titleMedium;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 16,
      fontWeight: FontWeight.w600,
      letterSpacing: -0.2,
      height: 1.25,
      color: color,
    );
  }

  static TextStyle body(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.bodyMedium;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 15,
      fontWeight: FontWeight.w400,
      letterSpacing: 0.0,
      height: 1.48,
      color: color,
    );
  }

  static TextStyle caption(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.bodySmall;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 12,
      fontWeight: FontWeight.w500,
      letterSpacing: 0.16,
      height: 1.35,
      color: color,
    );
  }

  static TextStyle badge(BuildContext context, {Color? color}) {
    final base = Theme.of(context).textTheme.labelSmall;
    return (base ?? const TextStyle()).copyWith(
      fontSize: 11,
      fontWeight: FontWeight.w600,
      letterSpacing: 0.26,
      height: 1.2,
      color: color,
    );
  }

  /// Scales spacing subtly with Dynamic Type so large text does not crowd UI.
  static double scaledSpacing(BuildContext context, double base) {
    final scaler = MediaQuery.textScalerOf(context);
    return scaler.scale(base).clamp(base, base * 1.35);
  }
}
