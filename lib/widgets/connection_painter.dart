import 'package:flutter/material.dart';
import '../models/mind_map_node.dart';

class ConnectionPainter extends CustomPainter {
  final Map<String, MindMapNode> nodes;
  final List<NodeConnection> connections;

  /// 選択中の接続（強調表示用）
  final NodeConnection? selectedConnection;

  ConnectionPainter({
    required this.nodes,
    required this.connections,
    this.selectedConnection,
  });

  // ─── ヒットテスト用：接続をクリックしたか判定 ───────────────────────────────

  /// [point] がいずれかの接続線の近傍にあるか判定し、
  /// 最も近い接続を返す。なければ null。
  NodeConnection? findConnection(Offset point) {
    NodeConnection? result;
    double best = 14.0;

    for (final conn in connections) {
      final from = nodes[conn.fromId];
      final to = nodes[conn.toId];
      if (from == null || to == null) continue;

      final p1 = from.anchorPoint(conn.fromAnchor);
      final p2 = to.anchorPoint(conn.toAnchor);
      final dist0 = (p1 - p2).distance;
      final strength = (dist0 * 0.4).clamp(30.0, 150.0);
      final cp1 = p1 + _controlOffset(conn.fromAnchor, strength);
      final cp2 = p2 + _controlOffset(conn.toAnchor, strength);

      final dist = _distToCubic(point, p1, cp1, cp2, p2);
      if (dist < best) {
        best = dist;
        result = conn;
      }
    }
    return result;
  }

  /// アンカー方向に応じたコントロールポイントのオフセット
  static Offset _controlOffset(AnchorDirection dir, double s) {
    switch (dir) {
      case AnchorDirection.north:     return Offset(0, -s);
      case AnchorDirection.south:     return Offset(0, s);
      case AnchorDirection.east:      return Offset(s, 0);
      case AnchorDirection.west:      return Offset(-s, 0);
      case AnchorDirection.northEast: return Offset(s * 0.7, -s * 0.7);
      case AnchorDirection.northWest: return Offset(-s * 0.7, -s * 0.7);
      case AnchorDirection.southEast: return Offset(s * 0.7, s * 0.7);
      case AnchorDirection.southWest: return Offset(-s * 0.7, s * 0.7);
    }
  }

  /// 三次ベジェ曲線上の最近傍距離を近似計算（20分割）
  double _distToCubic(
      Offset p, Offset p0, Offset c1, Offset c2, Offset p1) {
    double minDist = double.infinity;
    const steps = 20;
    Offset prev = p0;
    for (int i = 1; i <= steps; i++) {
      final t = i / steps;
      final mt = 1 - t;
      final next = Offset(
        mt * mt * mt * p0.dx +
            3 * mt * mt * t * c1.dx +
            3 * mt * t * t * c2.dx +
            t * t * t * p1.dx,
        mt * mt * mt * p0.dy +
            3 * mt * mt * t * c1.dy +
            3 * mt * t * t * c2.dy +
            t * t * t * p1.dy,
      );
      final d = _distToSegment(p, prev, next);
      if (d < minDist) minDist = d;
      prev = next;
    }
    return minDist;
  }

  double _distToSegment(Offset p, Offset a, Offset b) {
    final ab = b - a;
    final ap = p - a;
    final len2 = ab.dx * ab.dx + ab.dy * ab.dy;
    if (len2 == 0) return (p - a).distance;
    final t = ((ap.dx * ab.dx + ap.dy * ab.dy) / len2).clamp(0.0, 1.0);
    final proj = a + ab * t;
    return (p - proj).distance;
  }

  @override
  void paint(Canvas canvas, Size size) {
    for (final conn in connections) {
      final from = nodes[conn.fromId];
      final to = nodes[conn.toId];
      if (from == null || to == null) continue;

      final isSelected = selectedConnection != null &&
          selectedConnection!.fromId == conn.fromId &&
          selectedConnection!.toId == conn.toId;

      final p1 = from.anchorPoint(conn.fromAnchor);
      final p2 = to.anchorPoint(conn.toAnchor);

      final dist = (p1 - p2).distance;
      final strength = (dist * 0.4).clamp(30.0, 150.0);
      final cp1 = p1 + _controlOffset(conn.fromAnchor, strength);
      final cp2 = p2 + _controlOffset(conn.toAnchor, strength);

      final paint = Paint()
        ..color = isSelected
            ? Colors.redAccent.withValues(alpha: 0.95)
            : to.color.withValues(alpha: 0.6)
        ..strokeWidth = isSelected ? 3.0 : 2.0
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round;

      if (isSelected) {
        final glowPaint = Paint()
          ..color = Colors.redAccent.withValues(alpha: 0.25)
          ..strokeWidth = 10.0
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 4);
        final glowPath = Path()
          ..moveTo(p1.dx, p1.dy)
          ..cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, p2.dx, p2.dy);
        canvas.drawPath(glowPath, glowPaint);
      }

      final path = Path()
        ..moveTo(p1.dx, p1.dy)
        ..cubicTo(cp1.dx, cp1.dy, cp2.dx, cp2.dy, p2.dx, p2.dy);

      canvas.drawPath(path, paint);
      _drawArrow(canvas, cp2, p2, paint);
    }
  }

  void _drawArrow(Canvas canvas, Offset from, Offset to, Paint paint) {
    const arrowSize = 8.0;
    final dist = (from - to).distance;
    if (dist < 0.001) return;
    final p1 = Offset(
      to.dx -
          arrowSize *
              (0.866 * (from - to).dx / dist +
                  0.5 * (from - to).dy / dist),
      to.dy -
          arrowSize *
              (0.866 * (from - to).dy / dist -
                  0.5 * (from - to).dx / dist),
    );
    final p2 = Offset(
      to.dx -
          arrowSize *
              (0.866 * (from - to).dx / dist -
                  0.5 * (from - to).dy / dist),
      to.dy -
          arrowSize *
              (0.866 * (from - to).dy / dist +
                  0.5 * (from - to).dx / dist),
    );
    canvas.drawLine(to, p1, paint);
    canvas.drawLine(to, p2, paint);
  }

  @override
  bool shouldRepaint(ConnectionPainter oldDelegate) =>
      oldDelegate.nodes != nodes ||
      oldDelegate.connections != connections ||
      oldDelegate.selectedConnection != selectedConnection;
}
