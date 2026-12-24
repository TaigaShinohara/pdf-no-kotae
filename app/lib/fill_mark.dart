import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';

import 'core.dart';

/// 書き込んだ文字とチェックの、大きさと描き方。
/// 画面にも、送るPDFにも同じ描き方を使い、見たままの形で相手に届ける

const _ink = Color(0xFF212121);

TextPainter _painter(String text, double fontSize, Color color) => TextPainter(
      text: TextSpan(
          text: text,
          style: TextStyle(fontSize: fontSize, height: 1.3, color: color)),
      textDirection: TextDirection.ltr,
    )..layout();

/// ページからはみ出さない矩形にする（割合）
List<double> _fit(double x, double y, double w, double h) {
  final s = math.min(1.0, math.min(1 / w, 1 / h));
  return [
    x.clamp(0.0, 1 - w * s),
    y.clamp(0.0, 1 - h * s),
    w * s,
    h * s,
  ];
}

/// 触った所 [pos] に置く時の範囲。文字は左端、チェックは真ん中を合わせる。
/// [scale] 1 は、A4の書類でおよそ12ポイント
List<double> fillRect(
    AnnKind kind, String text, Offset pos, Size page, double scale) {
  final font = page.shortestSide * 0.021 * scale;
  final size = kind == AnnKind.check
      ? Size.square(font * 1.3)
      : _painter(text, font, _ink).size;
  return _fit(
      (pos.dx - (kind == AnnKind.check ? size.width / 2 : 0)) / page.width,
      (pos.dy - size.height / 2) / page.height,
      size.width / page.width,
      size.height / page.height);
}

/// 大きさだけを変えた範囲
List<double> fillRectScaled(Annotation a, double by) {
  final [x, y, w, h] = a.rect;
  return _fit(a.kind == AnnKind.check ? x + w * (1 - by) / 2 : x,
      y + h * (1 - by) / 2, w * by, h * by);
}

/// 文字を書き直した時の範囲。字の大きさは変えない
List<double> fillRectForText(Annotation a, String text) {
  final before = _painter(a.text ?? '', 40, _ink).size;
  final after = _painter(text, 40, _ink).size;
  if (before.width <= 0) return a.rect;
  var fw = after.width / before.width;
  var fh = after.height / before.height;
  if (a.turns.isOdd) (fw, fh) = (fh, fw);
  return _fit(a.rect[0], a.rect[1], a.rect[2] * fw, a.rect[3] * fh);
}

/// 動かした後の範囲
List<double> fillRectMoved(Annotation a, Offset by, Size page) => _fit(
    a.rect[0] + by.dx / page.width,
    a.rect[1] + by.dy / page.height,
    a.rect[2],
    a.rect[3]);

/// [pos] にある文字かチェック（重なっていれば新しいもの）
Annotation? fillAt(List<Annotation> marks, Offset pos, Size page) {
  for (final a in marks.reversed) {
    if (!a.isFill) continue;
    final r = Rect.fromLTWH(a.rect[0] * page.width, a.rect[1] * page.height,
        a.rect[2] * page.width, a.rect[3] * page.height);
    if (r.inflate(12).contains(pos)) return a;
  }
  return null;
}

void paintFill(Canvas canvas, Rect rect, Annotation a, {Color color = _ink}) {
  if (rect.width <= 0 || rect.height <= 0) return;
  // ページを回した後も、紙と一緒に回って見えるようにする
  final w = a.turns.isOdd ? rect.height : rect.width;
  final h = a.turns.isOdd ? rect.width : rect.height;
  canvas.save();
  canvas.translate(rect.center.dx, rect.center.dy);
  canvas.rotate(a.turns * math.pi / 2);
  canvas.translate(-w / 2, -h / 2);
  if (a.kind == AnnKind.check) {
    canvas.drawPath(
        Path()
          ..moveTo(w * 0.14, h * 0.54)
          ..lineTo(w * 0.40, h * 0.80)
          ..lineTo(w * 0.86, h * 0.22),
        Paint()
          ..color = color
          ..style = PaintingStyle.stroke
          ..strokeWidth = w * 0.12
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round);
  } else {
    final tp = _painter(a.text ?? '', 40, color);
    if (tp.width > 0) {
      canvas.scale(w / tp.width, h / tp.height);
      tp.paint(canvas, Offset.zero);
    }
  }
  canvas.restore();
}

/// PDFに貼る絵。[size] は紙の上での大きさ（ポイント）
Future<Uint8List> renderFill(Annotation a, Size size) async {
  const scale = 5.0; // 印刷しても字がぼやけない細かさ
  final w = math.max(1, (size.width * scale).ceil());
  final h = math.max(1, (size.height * scale).ceil());
  final recorder = ui.PictureRecorder();
  paintFill(ui.Canvas(recorder),
      Rect.fromLTWH(0, 0, w.toDouble(), h.toDouble()), a);
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  picture.dispose();
  return data!.buffer.asUint8List();
}
