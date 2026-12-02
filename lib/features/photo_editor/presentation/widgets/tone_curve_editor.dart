// lib/features/photo_editor/presentation/widgets/tone_curve_editor.dart

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/theme/app_theme.dart';
import '../../domain/entities/photo_edit.dart';

/// Lightroom-style dynamic Tone Curve powered by a Fritsch-Carlson Monotone
/// Cubic Hermite Spline (1:1 with native Swift `PhotoEditor.sample`).
///
/// - Starts with 2 clean endpoints `(0, 0)` and `(1, 1)` so pulling anywhere
///   bows the entire tonal range organically with zero polygonal kinks.
/// - Generous 28px Euclidean hit radius grabs existing points cleanly.
/// - Dragging anywhere on empty space inserts a handle on the curve and pulls
///   it fluidly in one gesture (no sudden jump!).
/// - Double-tapping an interior handle deletes it; black/white endpoints are
///   always protected.
class ToneCurveEditor extends StatefulWidget {
  final List<CurvePoint> points;
  final EditCurveChannel channel;
  final ValueChanged<List<CurvePoint>> onChanged;
  final VoidCallback? onChangeStart;
  final VoidCallback? onChangeEnd;
  final List<double>? histogram;
  final Map<EditCurveChannel, List<CurvePoint>>? ghostCurves;

  const ToneCurveEditor({
    super.key,
    required this.points,
    required this.onChanged,
    this.onChangeStart,
    this.onChangeEnd,
    this.channel = EditCurveChannel.rgb,
    this.histogram,
    this.ghostCurves,
  });

  @override
  State<ToneCurveEditor> createState() => _ToneCurveEditorState();
}

class _ToneCurveEditorState extends State<ToneCurveEditor> {
  static const double _hitRadiusPx = 28.0;
  static const int _maxPoints = 12;

  int? _dragging;
  List<CurvePoint>? _dragPoints;
  DateTime? _lastTapTime;
  int? _lastTapIndex;

  List<CurvePoint> get _points {
    if (_dragPoints != null) return _dragPoints!;
    if (widget.points.length >= 2) return widget.points;
    return const <CurvePoint>[
      CurvePoint(0, 0),
      CurvePoint(1, 1),
    ];
  }

  static Color _colorFor(EditCurveChannel ch) => switch (ch) {
        EditCurveChannel.rgb => AppTheme.cinemaAmber,
        EditCurveChannel.red => const Color(0xFFFF6B6B),
        EditCurveChannel.green => const Color(0xFF7BE495),
        EditCurveChannel.blue => const Color(0xFF6BA8FF),
      };

  Color get _tint => _colorFor(widget.channel);

  void _commit(List<CurvePoint> points) {
    final sorted = List<CurvePoint>.of(points)
      ..sort((a, b) => a.x.compareTo(b.x));
    widget.onChanged(sorted);
  }

  int _findNearestPoint(Offset local, Size size, List<CurvePoint> pts) {
    var best = -1;
    var bestDist = _hitRadiusPx;
    for (var i = 0; i < pts.length; i++) {
      final p = pts[i];
      final px = p.x * size.width;
      final py = (1.0 - p.y) * size.height;
      final dx = local.dx - px;
      final dy = local.dy - py;
      final dist = math.sqrt(dx * dx + dy * dy);
      if (dist < bestDist) {
        bestDist = dist;
        best = i;
      }
    }
    return best;
  }

  void _handlePanDown(Offset local, Size size) {
    final current = List<CurvePoint>.of(_points);
    final hit = _findNearestPoint(local, size, current);
    final now = DateTime.now();

    // Double-tap on an interior point deletes it cleanly (Lightroom behavior).
    if (hit > 0 &&
        hit < current.length - 1 &&
        _lastTapIndex == hit &&
        _lastTapTime != null &&
        now.difference(_lastTapTime!).inMilliseconds < 320) {
      _lastTapIndex = null;
      _lastTapTime = null;
      current.removeAt(hit);
      HapticFeedback.lightImpact();
      setState(() {
        _dragging = null;
        _dragPoints = null;
      });
      _commit(current);
      widget.onChangeEnd?.call();
      return;
    }

    _lastTapIndex = hit >= 0 ? hit : null;
    _lastTapTime = now;

    if (hit >= 0) {
      HapticFeedback.selectionClick();
      widget.onChangeStart?.call();
      setState(() {
        _dragPoints = current;
        _dragging = hit;
      });
      return;
    }

    // Empty tap/drag: insert a new handle smoothly ON the existing spline
    // (never snapping violently to raw finger Y until the user drags!).
    if (current.length >= _maxPoints) return;
    final target = _normalize(local, size);
    final clampedX = target.dx.clamp(0.02, 0.98);
    // Avoid spawning right on top of another point's X.
    for (final p in current) {
      if ((p.x - clampedX).abs() < 0.025) return;
    }
    final onCurveY = sampleCurve(current, clampedX);
    final newPoint = CurvePoint(clampedX, onCurveY);
    current
      ..add(newPoint)
      ..sort((a, b) => a.x.compareTo(b.x));
    final inserted = current.indexWhere((p) => (p.x - clampedX).abs() < 0.0001);
    HapticFeedback.selectionClick();
    widget.onChangeStart?.call();
    setState(() {
      _dragPoints = current;
      _dragging = inserted < 0 ? null : inserted;
    });
    _commit(current);
  }

  void _handlePanUpdate(Offset local, Size size) {
    final index = _dragging;
    final working = _dragPoints ?? List<CurvePoint>.of(_points);
    if (index == null || index >= working.length) return;

    final target = _normalize(local, size);
    final isFirst = index == 0;
    final isLast = index == working.length - 1;
    final double x;
    if (isFirst) {
      final upper = working.length > 1
          ? math.min(0.45, working[1].x - 0.015)
          : 0.45;
      x = target.dx.clamp(0.0, math.max(0.0, upper));
    } else if (isLast) {
      final lower = working.length > 1
          ? math.max(0.55, working[working.length - 2].x + 0.015)
          : 0.55;
      x = target.dx.clamp(math.min(1.0, lower), 1.0);
    } else {
      final lower = working[index - 1].x + 0.012;
      final upper = working[index + 1].x - 0.012;
      x = upper <= lower
          ? target.dx.clamp(0.01, 0.99)
          : target.dx.clamp(lower, upper);
    }

    working[index] = CurvePoint(x, target.dy.clamp(0.0, 1.0));
    setState(() => _dragPoints = List<CurvePoint>.of(working));
    _commit(working);
  }

  void _handlePanEnd() {
    if (_dragging != null) {
      widget.onChangeEnd?.call();
    }
    setState(() {
      _dragging = null;
      _dragPoints = null;
    });
  }

  Offset _normalize(Offset local, Size size) {
    return Offset(
      (local.dx / size.width).clamp(0.0, 1.0),
      1.0 - (local.dy / size.height).clamp(0.0, 1.0),
    );
  }

  @override
  Widget build(BuildContext context) {
    final activeIdx = _dragging;
    final pts = _points;
    final activePoint = (activeIdx != null && activeIdx < pts.length)
        ? pts[activeIdx]
        : null;

    return LayoutBuilder(
      builder: (context, constraints) {
        final side = math.min(constraints.maxWidth, constraints.maxHeight);
        final size = Size(side, side);

        return Center(
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: Stack(
              children: [
                Positioned.fill(
                  child: GestureDetector(
                    behavior: HitTestBehavior.opaque,
                    onPanDown: (details) =>
                        _handlePanDown(details.localPosition, size),
                    onPanUpdate: (details) =>
                        _handlePanUpdate(details.localPosition, size),
                    onPanEnd: (_) => _handlePanEnd(),
                    onPanCancel: _handlePanEnd,
                    child: CustomPaint(
                      painter: _CurvePainter(
                        points: pts,
                        tint: _tint,
                        dragging: activeIdx,
                        histogram: widget.histogram,
                        ghostCurves: widget.ghostCurves,
                        activeChannel: widget.channel,
                      ),
                    ),
                  ),
                ),
                if (activePoint != null)
                  Positioned(
                    top: 8,
                    left: 8,
                    child: IgnorePointer(
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 7,
                          vertical: 3,
                        ),
                        decoration: BoxDecoration(
                          color: Colors.black.withValues(alpha: 0.72),
                          borderRadius: BorderRadius.circular(6),
                          border: Border.all(
                            color: _tint.withValues(alpha: 0.45),
                          ),
                        ),
                        child: Text(
                          'IN ${(activePoint.x * 255).round()}  OUT ${(activePoint.y * 255).round()}',
                          style: TextStyle(
                            color: _tint,
                            fontSize: 9.5,
                            fontWeight: FontWeight.w700,
                            fontFeatures: const [FontFeature.tabularFigures()],
                          ),
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _CurvePainter extends CustomPainter {
  final List<CurvePoint> points;
  final Color tint;
  final int? dragging;
  final List<double>? histogram;
  final Map<EditCurveChannel, List<CurvePoint>>? ghostCurves;
  final EditCurveChannel activeChannel;

  const _CurvePainter({
    required this.points,
    required this.tint,
    required this.dragging,
    required this.histogram,
    required this.ghostCurves,
    required this.activeChannel,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final rrect = RRect.fromRectAndRadius(rect, const Radius.circular(12));
    canvas.save();
    canvas.clipRRect(rrect);

    canvas.drawRect(rect, Paint()..color = const Color(0xFF101014));

    // 1. Live background histogram (Lightroom-style tonal reference)
    final hist = histogram;
    if (hist != null && hist.length >= 8) {
      final histPath = Path()..moveTo(0, size.height);
      final maxBin = hist.fold<double>(0.05, math.max);
      for (var i = 0; i < hist.length; i++) {
        final x = (i / (hist.length - 1)) * size.width;
        final hNorm = (hist[i] / maxBin).clamp(0.0, 1.0);
        final y = size.height * (1.0 - hNorm * 0.72);
        histPath.lineTo(x, y);
      }
      histPath
        ..lineTo(size.width, size.height)
        ..close();
      canvas.drawPath(
        histPath,
        Paint()..color = Colors.white.withValues(alpha: 0.085),
      );
    }

    // 2. Subtle 4×4 Lightroom grid + diagonal reference
    final grid = Paint()
      ..color = Colors.white.withValues(alpha: 0.075)
      ..strokeWidth = 1;
    for (var step = 1; step < 4; step++) {
      final x = size.width * step / 4;
      final y = size.height * step / 4;
      canvas.drawLine(Offset(x, 0), Offset(x, size.height), grid);
      canvas.drawLine(Offset(0, y), Offset(size.width, y), grid);
    }
    canvas.drawLine(
      Offset(0, size.height),
      Offset(size.width, 0),
      Paint()
        ..color = Colors.white.withValues(alpha: 0.14)
        ..strokeWidth = 1,
    );

    // 3. Inactive channel ghost curves (R/G/B/RGB context)
    final ghosts = ghostCurves;
    if (ghosts != null) {
      for (final entry in ghosts.entries) {
        if (entry.key == activeChannel || entry.value.length < 2) continue;
        final ghostColor = _ToneCurveEditorState._colorFor(entry.key)
            .withValues(alpha: 0.24);
        final gPath = _buildSplinePath(entry.value, size, 64);
        canvas.drawPath(
          gPath,
          Paint()
            ..color = ghostColor
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.2,
        );
      }
    }

    // 4. Active monotone cubic spline curve + soft glow
    final path = _buildSplinePath(points, size, 128);
    canvas.drawPath(
      path,
      Paint()
        ..color = tint.withValues(alpha: 0.26)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 5.5
        ..strokeCap = StrokeCap.round,
    );
    canvas.drawPath(
      path,
      Paint()
        ..color = tint
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.0
        ..strokeCap = StrokeCap.round,
    );

    // 5. Crosshair guides for actively dragged handle
    if (dragging != null && dragging! < points.length) {
      final p = points[dragging!];
      final cx = p.x * size.width;
      final cy = (1.0 - p.y) * size.height;
      final crossPaint = Paint()
        ..color = tint.withValues(alpha: 0.35)
        ..strokeWidth = 1;
      canvas.drawLine(Offset(cx, 0), Offset(cx, size.height), crossPaint);
      canvas.drawLine(Offset(0, cy), Offset(size.width, cy), crossPaint);
    }

    // 6. Control point handles
    for (var i = 0; i < points.length; i++) {
      final point = points[i];
      final center = Offset(point.x * size.width, (1.0 - point.y) * size.height);
      final isActive = i == dragging;
      if (isActive) {
        canvas.drawCircle(
          center,
          12,
          Paint()..color = tint.withValues(alpha: 0.22),
        );
      }
      canvas.drawCircle(
        center,
        isActive ? 7.5 : 5.5,
        Paint()..color = const Color(0xFF101014),
      );
      canvas.drawCircle(
        center,
        isActive ? 5.8 : 4.0,
        Paint()
          ..color = isActive ? Colors.white : tint
          ..style = PaintingStyle.fill,
      );
      if (isActive) {
        canvas.drawCircle(
          center,
          7.5,
          Paint()
            ..color = tint
            ..style = PaintingStyle.stroke
            ..strokeWidth = 1.8,
        );
      }
    }

    canvas.restore();
    // Subtle outer border
    canvas.drawRRect(
      rrect,
      Paint()
        ..color = Colors.white.withValues(alpha: 0.12)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1,
    );
  }

  static Path _buildSplinePath(List<CurvePoint> pts, Size size, int steps) {
    final path = Path();
    for (var step = 0; step <= steps; step++) {
      final x = step / steps;
      final y = sampleCurve(pts, x);
      final offset = Offset(x * size.width, (1.0 - y) * size.height);
      if (step == 0) {
        path.moveTo(offset.dx, offset.dy);
      } else {
        path.lineTo(offset.dx, offset.dy);
      }
    }
    return path;
  }

  @override
  bool shouldRepaint(covariant _CurvePainter oldDelegate) {
    if (oldDelegate.tint != tint ||
        oldDelegate.dragging != dragging ||
        oldDelegate.activeChannel != activeChannel ||
        oldDelegate.histogram != histogram ||
        oldDelegate.ghostCurves != ghostCurves) {
      return true;
    }
    if (oldDelegate.points.length != points.length) return true;
    for (var i = 0; i < points.length; i++) {
      if (oldDelegate.points[i] != points[i]) return true;
    }
    return false;
  }
}
