import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../app.dart';

/// Circular 2.5px context-window progress ring wrapping the composer `+`
/// button. Enforces a minimum 2% visible arc whenever usage > 0 and transitions
/// smoothly into amber (>= 70%) and red (>= 88%).
class ComposerContextRing extends StatelessWidget {
  const ComposerContextRing({
    super.key,
    required this.usageRatio,
    required this.child,
    this.size = 38.0,
    this.strokeWidth = 2.5,
  });

  static const double minVisibleSweep = 0.02;
  static const double amberThreshold = 0.70;
  static const double redThreshold = 0.88;

  final double usageRatio;
  final Widget child;
  final double size;
  final double strokeWidth;

  /// Returns 0.0 when empty, or clamps any positive ratio into `[0.02, 1.0]`
  /// so active sessions always display a visible progress arc.
  static double effectiveSweepFraction(double ratio) {
    if (ratio.isNaN || ratio <= 0.0) return 0.0;
    return ratio.clamp(minVisibleSweep, 1.0);
  }

  /// Resolves ring accent color with threshold transitions at 70% (amber) and
  /// 88% (red).
  static Color colorForUsage(double ratio, ColorScheme cs) {
    final safe = ratio.isNaN ? 0.0 : ratio.clamp(0.0, 1.0);
    if (safe >= redThreshold) return AppColors.statusRed;
    if (safe >= amberThreshold) return AppColors.statusAmber;
    return cs.primary;
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final targetSweep = effectiveSweepFraction(usageRatio);
    final targetColor = colorForUsage(usageRatio, cs);
    final trackColor = cs.outlineVariant.withValues(alpha: 0.35);

    return SizedBox(
      width: size,
      height: size,
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(end: targetSweep),
        duration: const Duration(milliseconds: 260),
        curve: Curves.easeOutCubic,
        builder: (context, animatedSweep, innerChild) {
          return CustomPaint(
            foregroundPainter: ComposerContextRingPainter(
              sweepFraction: animatedSweep,
              strokeWidth: strokeWidth,
              progressColor: targetColor,
              trackColor: trackColor,
            ),
            child: Center(child: innerChild),
          );
        },
        child: child,
      ),
    );
  }
}

class ComposerContextRingPainter extends CustomPainter {
  const ComposerContextRingPainter({
    required this.sweepFraction,
    required this.strokeWidth,
    required this.progressColor,
    required this.trackColor,
  });

  final double sweepFraction;
  final double strokeWidth;
  final Color progressColor;
  final Color trackColor;

  @override
  void paint(Canvas canvas, Size size) {
    final radius = (math.min(size.width, size.height) - strokeWidth) / 2;
    if (radius <= 0) return;
    final center = Offset(size.width / 2, size.height / 2);
    final rect = Rect.fromCircle(center: center, radius: radius);

    final trackPaint = Paint()
      ..color = trackColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth;
    canvas.drawCircle(center, radius, trackPaint);

    if (sweepFraction <= 0) return;

    final sweepAngle = 2 * math.pi * sweepFraction.clamp(0.0, 1.0);
    final progressPaint = Paint()
      ..color = progressColor
      ..style = PaintingStyle.stroke
      ..strokeWidth = strokeWidth
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(
      rect,
      -math.pi / 2,
      sweepAngle,
      false,
      progressPaint,
    );
  }

  @override
  bool shouldRepaint(covariant ComposerContextRingPainter oldDelegate) {
    return oldDelegate.sweepFraction != sweepFraction ||
        oldDelegate.strokeWidth != strokeWidth ||
        oldDelegate.progressColor != progressColor ||
        oldDelegate.trackColor != trackColor;
  }
}
