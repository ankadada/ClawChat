import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Unified fresh brand mark for ClawChat — mirrors the Android adaptive
/// launcher icon (clear sky-to-cobalt gradient badge + clean white chat
/// silhouette with three gentle claw-spark strokes).
class ClawBrandMark extends StatelessWidget {
  const ClawBrandMark({
    super.key,
    this.size = 44,
    this.borderRadius,
    this.showShadow = true,
  });

  final double size;
  final double? borderRadius;
  final bool showShadow;

  @override
  Widget build(BuildContext context) {
    final radius = borderRadius ?? (size * 0.27);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        gradient: const LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            Color(0xFF38BDF8),
            Color(0xFF268AF6),
            Color(0xFF2563EB),
          ],
          stops: [0.0, 0.52, 1.0],
        ),
        boxShadow: showShadow
            ? [
                BoxShadow(
                  color: const Color(0xFF2563EB).withValues(alpha: 0.22),
                  blurRadius: size * 0.28,
                  offset: Offset(0, size * 0.1),
                ),
              ]
            : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(radius),
        child: CustomPaint(
          painter: _ClawMarkPainter(),
        ),
      ),
    );
  }
}

class _ClawMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final s = math.min(size.width, size.height);
    final cx = size.width * 0.5;
    final cy = size.height * 0.48;

    // Subtle airy top-left glow matching the launcher icon
    final glowPaint = Paint()
      ..shader = RadialGradient(
        center: const Alignment(-0.52, -0.64),
        radius: 0.85,
        colors: [
          Colors.white.withValues(alpha: 0.22),
          Colors.white.withValues(alpha: 0.0),
        ],
      ).createShader(Offset.zero & size);
    canvas.drawRect(Offset.zero & size, glowPaint);

    // Clean rounded chat bubble silhouette + soft integrated tail
    final bw = s * 0.62;
    final bh = s * 0.52;
    final br = bh * 0.44;
    final rect = Rect.fromCenter(center: Offset(cx, cy), width: bw, height: bh);

    final bubblePath = Path()
      ..addRRect(RRect.fromRectAndRadius(rect, Radius.circular(br)));

    // Smooth bottom-left chat tail
    final tipX = rect.left + bw * 0.05;
    final tipY = rect.bottom + bh * 0.14;
    final tailPath = Path()
      ..moveTo(rect.left + bw * 0.07, rect.bottom - bh * 0.20)
      ..quadraticBezierTo(
        rect.left + bw * 0.04,
        rect.bottom + bh * 0.06,
        tipX,
        tipY,
      )
      ..quadraticBezierTo(
        rect.left + bw * 0.22,
        rect.bottom + bh * 0.05,
        rect.left + bw * 0.34,
        rect.bottom - bh * 0.01,
      )
      ..close();

    final merged = Path.combine(PathOperation.union, bubblePath, tailPath);
    canvas.drawPath(
      merged,
      Paint()
        ..color = Colors.white
        ..isAntiAlias = true,
    );

    // Three fanned rounded claw-spark strokes inside the bubble
    final strokeW = s * 0.072;
    final spacing = s * 0.136;
    final strokePaint = Paint()
      ..shader = const LinearGradient(
        begin: Alignment.topCenter,
        end: Alignment.bottomCenter,
        colors: [Color(0xFF0EA5E9), Color(0xFF2563EB)],
      ).createShader(rect)
      ..strokeCap = StrokeCap.round
      ..strokeWidth = strokeW
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;

    _drawTiltedBar(
      canvas,
      Offset(cx - spacing, cy + s * 0.015),
      s * 0.15,
      -13 * math.pi / 180,
      strokePaint,
    );
    _drawTiltedBar(
      canvas,
      Offset(cx, cy - s * 0.012),
      s * 0.215,
      0,
      strokePaint,
    );
    _drawTiltedBar(
      canvas,
      Offset(cx + spacing, cy + s * 0.015),
      s * 0.15,
      13 * math.pi / 180,
      strokePaint,
    );
  }

  void _drawTiltedBar(
    Canvas canvas,
    Offset center,
    double halfSpan,
    double angleRad,
    Paint paint,
  ) {
    final dx = math.sin(angleRad) * (halfSpan / 2);
    final dy = -math.cos(angleRad) * (halfSpan / 2);
    canvas.drawLine(
      Offset(center.dx - dx, center.dy - dy),
      Offset(center.dx + dx, center.dy + dy),
      paint,
    );
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
