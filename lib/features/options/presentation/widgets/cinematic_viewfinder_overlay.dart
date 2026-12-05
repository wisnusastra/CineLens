// lib/features/options/presentation/widgets/cinematic_viewfinder_overlay.dart

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/entities/camera_options_state.dart';
import '../providers/camera_options_provider.dart';

/// Clean hairline composition grid overlay (Rule of Thirds / Golden Ratio /
/// Crosshair) plus optional Open Gate 4:3 Dual Safe-Frame Guides (`16:9` + `9:16`).
class CinematicViewfinderOverlay extends ConsumerWidget {
  final String activeToneName;
  final bool showGrid;
  final bool showOpenGateDualGuide;
  final bool isLandscape;

  const CinematicViewfinderOverlay({
    super.key,
    this.activeToneName = 'Standard',
    this.showGrid = true,
    this.showOpenGateDualGuide = false,
    this.isLandscape = false,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final gridType = ref.watch(
      cameraOptionsProvider.select((s) => s.gridType),
    );
    final drawGrid = showGrid && gridType != GridOverlayType.none;
    if (!drawGrid && !showOpenGateDualGuide) {
      return const SizedBox.shrink();
    }

    return IgnorePointer(
      child: CustomPaint(
        painter: _GridOverlayPainter(
          gridType: drawGrid ? gridType : GridOverlayType.none,
          showOpenGateDualGuide: showOpenGateDualGuide,
          isLandscape: isLandscape,
        ),
      ),
    );
  }
}

class _GridOverlayPainter extends CustomPainter {
  final GridOverlayType gridType;
  final bool showOpenGateDualGuide;
  final bool isLandscape;

  const _GridOverlayPainter({
    required this.gridType,
    required this.showOpenGateDualGuide,
    required this.isLandscape,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (gridType != GridOverlayType.none) {
      final paint = Paint()
        ..color = Colors.white.withValues(alpha: 0.28)
        ..strokeWidth = 0.8;

      if (gridType == GridOverlayType.ruleOfThirds) {
        for (var i = 1; i <= 2; i++) {
          final dx = size.width * (i / 3);
          final dy = size.height * (i / 3);
          canvas.drawLine(Offset(dx, 0), Offset(dx, size.height), paint);
          canvas.drawLine(Offset(0, dy), Offset(size.width, dy), paint);
        }
      } else if (gridType == GridOverlayType.goldenRatio) {
        const phi = 0.382;
        const invPhi = 1 - phi;
        canvas.drawLine(
          Offset(size.width * phi, 0),
          Offset(size.width * phi, size.height),
          paint,
        );
        canvas.drawLine(
          Offset(size.width * invPhi, 0),
          Offset(size.width * invPhi, size.height),
          paint,
        );
        canvas.drawLine(
          Offset(0, size.height * phi),
          Offset(size.width, size.height * phi),
          paint,
        );
        canvas.drawLine(
          Offset(0, size.height * invPhi),
          Offset(size.width, size.height * invPhi),
          paint,
        );
      } else if (gridType == GridOverlayType.crosshair) {
        final cx = size.width / 2;
        final cy = size.height / 2;
        canvas.drawLine(Offset(cx - 22, cy), Offset(cx + 22, cy), paint);
        canvas.drawLine(Offset(cx, cy - 22), Offset(cx, cy + 22), paint);
      }
    }

    if (showOpenGateDualGuide && size.width > 40 && size.height > 40) {
      _paintOpenGateDualGuides(canvas, size);
    }
  }

  void _paintOpenGateDualGuides(Canvas canvas, Size size) {
    final cx = size.width / 2;
    final cy = size.height / 2;

    Rect fittedRect(double aspect) {
      final cur = size.width / size.height;
      final double w;
      final double h;
      if (cur > aspect) {
        h = size.height;
        w = h * aspect;
      } else {
        w = size.width;
        h = w / aspect;
      }
      return Rect.fromCenter(center: Offset(cx, cy), width: w, height: h);
    }

    // 16:9 Horizontal YouTube safe frame (amber hairline)
    final rect16x9 = fittedRect(16.0 / 9.0);
    final paint16x9 = Paint()
      ..color = AppTheme.cinemaAmber.withValues(alpha: 0.72)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    canvas.drawRect(rect16x9.deflate(0.6), paint16x9);
    _drawTag(canvas, '16:9', Offset(rect16x9.left + 6, rect16x9.top + 4),
        AppTheme.cinemaAmber);

    // 9:16 Vertical Reels/TikTok safe frame (cyan hairline)
    final rect9x16 = fittedRect(9.0 / 16.0);
    final paint9x16 = Paint()
      ..color = const Color(0xFF4CD9E8).withValues(alpha: 0.78)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.1;
    canvas.drawRect(rect9x16.deflate(0.6), paint9x16);
    // Keep 9:16 label clear of top HUD chips/recording pill in portrait 3:4 Open Gate.
    final tagY = rect16x9.top > 72
        ? rect16x9.top - 15
        : math.max(rect9x16.top + 56, 56.0);
    _drawTag(
      canvas,
      '9:16',
      Offset(
        math.max(rect9x16.left + 6, 6),
        tagY,
      ),
      const Color(0xFF4CD9E8),
    );
  }

  void _drawTag(Canvas canvas, String text, Offset pos, Color color) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(
          color: color,
          fontSize: 8.5,
          fontWeight: FontWeight.w800,
          letterSpacing: 0.5,
          shadows: const [
            Shadow(color: Colors.black, blurRadius: 3),
          ],
        ),
      ),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, pos);
  }

  @override
  bool shouldRepaint(covariant _GridOverlayPainter oldDelegate) =>
      oldDelegate.gridType != gridType ||
      oldDelegate.showOpenGateDualGuide != showOpenGateDualGuide ||
      oldDelegate.isLandscape != isLandscape;
}
