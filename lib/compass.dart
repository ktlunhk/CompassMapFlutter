import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Compass dial. The dial rotates so true north points the right way;
/// the red pointer at the top is fixed (direction the phone faces).
/// [guideBearing] puts an orange marker on the rim, like the Java app.
class CompassDial extends StatelessWidget {
  const CompassDial({
    super.key,
    required this.headingDeg,
    required this.guideBearingDeg,
    required this.size,
  });

  final double? headingDeg; // true north, null = no sensor yet
  final double? guideBearingDeg; // true bearing to guided spot
  final double size;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      width: size,
      height: size,
      child: CustomPaint(painter: _CompassPainter(headingDeg, guideBearingDeg)),
    );
  }
}

class _CompassPainter extends CustomPainter {
  _CompassPainter(this.heading, this.guideBearing);
  final double? heading;
  final double? guideBearing;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final r = size.width / 2;
    // Shadow + face + ring.
    canvas.drawCircle(
      c + const Offset(0, 2),
      r - 1,
      Paint()..color = Colors.black.withValues(alpha: 0.22),
    );
    canvas.drawCircle(c, r - 1, Paint()..color = Colors.white);
    canvas.drawCircle(
      c,
      r - 1,
      Paint()
        ..color = const Color(0xFFCBD5E1)
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5,
    );

    final h = heading ?? 0;
    canvas.save();
    canvas.translate(c.dx, c.dy);
    canvas.rotate(-h * math.pi / 180);

    // Ticks every 15 degrees, longer at cardinals.
    for (var d = 0; d < 360; d += 15) {
      final major = d % 90 == 0;
      final a = d * math.pi / 180;
      final outer = r - 5;
      final inner = r - (major ? 14 : 10);
      canvas.drawLine(
        Offset(math.sin(a) * inner, -math.cos(a) * inner),
        Offset(math.sin(a) * outer, -math.cos(a) * outer),
        Paint()
          ..color = major ? const Color(0xFF334155) : const Color(0xFF94A3B8)
          ..strokeWidth = major ? 2 : 1.2,
      );
    }

    // North needle (red) and south tail (grey).
    final needleLen = r - 18;
    final needle = Path()
      ..moveTo(0, -needleLen)
      ..lineTo(6, 0)
      ..lineTo(-6, 0)
      ..close();
    canvas.drawPath(needle, Paint()..color = const Color(0xFFDC2626));
    final tail = Path()
      ..moveTo(0, needleLen * 0.72)
      ..lineTo(5, 0)
      ..lineTo(-5, 0)
      ..close();
    canvas.drawPath(tail, Paint()..color = const Color(0xFF94A3B8));

    // Cardinal letters.
    const letters = <(String, double, Color)>[
      ('N', 0, Color(0xFFDC2626)),
      ('E', 90, Color(0xFF334155)),
      ('S', 180, Color(0xFF334155)),
      ('W', 270, Color(0xFF334155)),
    ];
    for (final (letter, deg, color) in letters) {
      final a = deg * math.pi / 180;
      final pos = Offset(math.sin(a) * (r - 24), -math.cos(a) * (r - 24));
      final tp = TextPainter(
        text: TextSpan(
          text: letter,
          style: TextStyle(
            fontSize: math.max(11, r * 0.24),
            fontWeight: FontWeight.w800,
            color: color,
          ),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      // Counter-rotate the letter so it stays upright.
      canvas.save();
      canvas.translate(pos.dx, pos.dy);
      canvas.rotate(h * math.pi / 180);
      tp.paint(canvas, Offset(-tp.width / 2, -tp.height / 2));
      canvas.restore();
    }

    // Guide marker on the rim.
    final gb = guideBearing;
    if (gb != null) {
      final a = gb * math.pi / 180;
      final pos = Offset(math.sin(a) * (r - 7), -math.cos(a) * (r - 7));
      canvas.drawCircle(pos, 5, Paint()..color = Colors.white);
      canvas.drawCircle(pos, 3.8, Paint()..color = const Color(0xFFF97316));
    }
    canvas.restore();

    // Fixed top pointer (phone facing direction).
    // Drawn just inside the rim so the whole dial stays in bounds.
    final pointerIn = Path()
      ..moveTo(c.dx, c.dy - r + 9)
      ..lineTo(c.dx - 5, c.dy - r + 1)
      ..lineTo(c.dx + 5, c.dy - r + 1)
      ..close();
    canvas.drawPath(pointerIn, Paint()..color = const Color(0xFF1E293B));

    // Centre hub.
    canvas.drawCircle(c, 5, Paint()..color = const Color(0xFF1E293B));
    canvas.drawCircle(c, 2.2, Paint()..color = Colors.white);

    if (heading == null) {
      final tp = TextPainter(
        text: const TextSpan(
          text: '—',
          style: TextStyle(fontSize: 14, color: Color(0xFF64748B)),
        ),
        textDirection: TextDirection.ltr,
      )..layout();
      tp.paint(canvas, Offset(c.dx - tp.width / 2, c.dy + r * 0.34));
    }
  }

  @override
  bool shouldRepaint(_CompassPainter old) =>
      old.heading != heading || old.guideBearing != guideBearing;
}
