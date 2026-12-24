import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' as painting;
import 'package:image/image.dart' as img;
import 'package:syncfusion_flutter_pdf/pdf.dart';

import 'core.dart';
import 'fill_mark.dart';
import 'pdf_structure.dart';

/// isolate 用の入口（compute はトップレベル関数を要求する）
Map<int, String> _extractTextsEntry((List<int>, String?) args) =>
    PdfOps.extractTextsSync(args.$1, password: args.$2);

class PdfInfo {
  PdfInfo(this.pageCount, this.outline);
  final int pageCount;
  final List<OutlineItem> outline;
}

class OutlineItem {
  OutlineItem(this.title, this.page, this.level);
  final String title;
  final int page; // 0-based
  final int level;
}

class FormFieldInfo {
  FormFieldInfo(this.name, this.value, this.isText,
      {this.isCheck = false, this.options = const []});
  final String name;
  String value; // チェック欄は、付いていれば checkedValue
  final bool isText;
  final bool isCheck;
  final List<String> options; // 1つ選ぶ欄の選択肢

  static const checkedValue = 'on';

  bool get canFill => isText || isCheck || options.isNotEmpty;
}

/// Syncfusion を使った PDF 操作（純Dart・端末内で完結）
class PdfOps {
  static PdfDocument _open(List<int> bytes, {String? password}) {
    if (password != null && password.isNotEmpty) {
      return PdfDocument(inputBytes: bytes, password: password);
    }
    return PdfDocument(inputBytes: bytes);
  }

  // ---------- 回転したページへの描画 ----------
  // 読み込んだページへの描画は、ページの回転（/Rotate）を考慮しない。
  // 画面で見えている向きの座標で描けるよう、ここで変換をまとめる。

  /// 画面で見える向きのページの大きさ
  static ui.Size visualSizeOf(PdfPage page) => switch (page.rotation) {
        PdfPageRotateAngle.rotateAngle90 ||
        PdfPageRotateAngle.rotateAngle270 =>
          ui.Size(page.size.height, page.size.width),
        _ => page.size,
      };

  /// 見えている向きの座標で [draw] に描かせる
  static void _drawVisual(
      PdfPage page, void Function(PdfGraphics g, ui.Size size) draw) {
    final g = page.graphics;
    final s = page.size;
    g.save();
    switch (page.rotation) {
      case PdfPageRotateAngle.rotateAngle90:
        g.translateTransform(0, s.height);
        g.rotateTransform(-90);
      case PdfPageRotateAngle.rotateAngle180:
        g.translateTransform(s.width, s.height);
        g.rotateTransform(180);
      case PdfPageRotateAngle.rotateAngle270:
        g.translateTransform(s.width, 0);
        g.rotateTransform(90);
      case PdfPageRotateAngle.rotateAngle0:
        break;
    }
    draw(g, visualSizeOf(page));
    g.restore();
  }

  /// 見えている向きの矩形を、ページ本来の座標（注釈用）へ写す
  static ui.Rect _toPageRect(PdfPage page, ui.Rect v) {
    final s = page.size;
    return switch (page.rotation) {
      PdfPageRotateAngle.rotateAngle90 =>
        ui.Rect.fromLTWH(v.top, s.height - v.right, v.height, v.width),
      PdfPageRotateAngle.rotateAngle180 => ui.Rect.fromLTWH(
          s.width - v.right, s.height - v.bottom, v.width, v.height),
      PdfPageRotateAngle.rotateAngle270 =>
        ui.Rect.fromLTWH(s.width - v.bottom, v.left, v.height, v.width),
      _ => v,
    };
  }

  /// 全ページの見た目の大きさ（pt）
  static Future<List<ui.Size>> pageSizes(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      return [
        for (var i = 0; i < doc.pages.count; i++) visualSizeOf(doc.pages[i])
      ];
    } finally {
      doc.dispose();
    }
  }

  static Future<PdfInfo> info(List<int> bytes, {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final outline = <OutlineItem>[];
      void walk(PdfBookmarkBase base, int level) {
        for (var i = 0; i < base.count; i++) {
          final bm = base[i];
          {
            final page = bm.destination?.page;
            var pageIndex = 0;
            if (page != null) {
              for (var j = 0; j < doc.pages.count; j++) {
                if (identical(doc.pages[j], page)) {
                  pageIndex = j;
                  break;
                }
              }
            }
            outline.add(OutlineItem(bm.title, pageIndex, level));
            walk(bm, level + 1);
          }
        }
      }

      walk(doc.bookmarks, 0);
      final count = doc.pages.count;
      return PdfInfo(count, outline);
    } finally {
      doc.dispose();
    }
  }

  static Future<bool> needsPassword(List<int> bytes) async {
    try {
      final doc = PdfDocument(inputBytes: bytes);
      doc.dispose();
      return false;
    } on ArgumentError catch (e) {
      // パスワード違いだけを「必要」とする。壊れたファイルまで含めると、
      // 正解の無いパスワードを聞き続けてしまう
      return e.name == 'password' ||
          e.toString().toLowerCase().contains('password');
    } catch (_) {
      return false;
    }
  }

  static Future<bool> checkPassword(List<int> bytes, String password) async {
    try {
      final doc = PdfDocument(inputBytes: bytes, password: password);
      doc.dispose();
      return true;
    } catch (_) {
      return false;
    }
  }

  /// ページごとの埋め込みテキスト抽出（同期の実体）
  static Map<int, String> extractTextsSync(List<int> bytes,
      {String? password}) {
    final doc = _open(bytes, password: password);
    try {
      final extractor = PdfTextExtractor(doc);
      final result = <int, String>{};
      for (var i = 0; i < doc.pages.count; i++) {
        final text = extractor.extractText(startPageIndex: i, endPageIndex: i);
        result[i] = looksGarbled(text) ? '' : text;
      }
      return result;
    } finally {
      doc.dispose();
    }
  }

  /// ページごとの埋め込みテキスト抽出
  static Future<Map<int, String>> extractTexts(List<int> bytes,
          {String? password}) async =>
      extractTextsSync(bytes, password: password);

  /// テキスト抽出を別 isolate で行う（v1.5.0の最適化）。
  /// 大きなPDFの抽出はCPU処理が長く、メイン isolate で回すと
  /// 画面が固まるため。isolate 化に失敗したら同期版へ倒す。
  static Future<Map<int, String>> extractTextsIsolated(List<int> bytes,
      {String? password}) async {
    try {
      return await compute(
          _extractTextsEntry, (bytes, password));
    } catch (_) {
      return extractTextsSync(bytes, password: password);
    }
  }

  static Future<List<FormFieldInfo>> formFields(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    final fields = <FormFieldInfo>[];
    try {
      for (var i = 0; i < doc.form.fields.count; i++) {
        final f = doc.form.fields[i];
        if (f is PdfTextBoxField) {
          fields.add(FormFieldInfo(f.name ?? '', f.text, true));
        } else if (f is PdfCheckBoxField) {
          fields.add(FormFieldInfo(f.name ?? '',
              f.isChecked ? FormFieldInfo.checkedValue : '', false,
              isCheck: true));
        } else if (_choicesOf(f) case final options?) {
          final now = _choiceOf(f);
          fields.add(FormFieldInfo(f.name ?? '',
              now >= 0 && now < options.length ? options[now] : '', false,
              options: options));
        } else if (f is! PdfSignatureField && f is! PdfButtonField) {
          fields.add(FormFieldInfo(f.name ?? '', '', false));
        }
      }
    } catch (_) {
      // フォームが無い/読めない場合は空
    } finally {
      doc.dispose();
    }
    return fields;
  }

  /// 1つ選ぶ欄（丸いボタン・引き出し）の選択肢。ほかの欄は null
  static List<String>? _choicesOf(PdfField f) => switch (f) {
        PdfRadioButtonListField() => [
            for (var i = 0; i < f.items.count; i++) f.items[i].value
          ],
        PdfComboBoxField() => [
            for (var i = 0; i < f.items.count; i++) f.items[i].text
          ],
        _ => null,
      };

  static int _choiceOf(PdfField f) => switch (f) {
        PdfRadioButtonListField() => f.selectedIndex,
        PdfComboBoxField() => f.selectedIndex,
        _ => -1,
      };

  /// 欧文用の字体は日本語を持たず、値は残っても紙の上から消えてしまう
  static void _setFieldText(PdfTextBoxField f, String value) {
    if (value.runes.any((r) => r > 0xFF)) {
      final size = f.font.size;
      f.font = PdfCjkStandardFont(
          PdfCjkFontFamily.heiseiKakuGothicW5, size > 0 ? size : 10);
    }
    f.text = value;
  }

  /// フォーム入力を保存した新しいバイト列を返す。変えていない欄には触れない
  static Future<List<int>> fillForm(
      List<int> bytes, Map<String, String> values,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      for (var i = 0; i < doc.form.fields.count; i++) {
        final f = doc.form.fields[i];
        final value = values[f.name ?? ''];
        if (value == null) continue;
        if (f is PdfTextBoxField) {
          if (f.text != value) _setFieldText(f, value);
        } else if (f is PdfCheckBoxField) {
          final on = value.isNotEmpty;
          if (f.isChecked != on) f.isChecked = on;
        } else {
          final at = _choicesOf(f)?.indexOf(value) ?? -1;
          if (at < 0 || at == _choiceOf(f)) continue;
          if (f is PdfRadioButtonListField) f.selectedIndex = at;
          if (f is PdfComboBoxField) f.selectedIndex = at;
        }
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 画像（署名・手書き焼き込み用）をページの相対位置に貼る
  /// rect は 0..1 相対 [x, y, w, h]
  static Future<List<int>> stampImage(List<int> bytes, int pageIndex,
      List<int> imageBytes, List<double> rectRel,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final page = doc.pages[pageIndex];
      final bitmap = PdfBitmap(await normalizeImage(imageBytes));
      _drawVisual(page, (g, size) {
        g.drawImage(
            bitmap,
            ui.Rect.fromLTWH(rectRel[0] * size.width, rectRel[1] * size.height,
                rectRel[2] * size.width, rectRel[3] * size.height));
      });
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// メモ本文を画像として描く（A-3）。
  ///
  /// 標準フォント（Helvetica）は日本語を描けず、従来はメモ本文が
  /// 焼き込み結果から丸ごと消えていた。そのためメモ本文は、
  /// 端末のフォントで文字を画像化してから貼る方式に変えた。
  /// [fontFamily] は検証用にフォントを差し替えるための指定。
  static Future<({Uint8List png, double width, double height})>
      renderNoteTextImage(String text,
          {String? fontFamily,
          double fontSize = 30,
          double maxWidth = 620}) async {
    final painter = painting.TextPainter(
      text: painting.TextSpan(
        text: text,
        style: painting.TextStyle(
          fontSize: fontSize,
          height: 1.35,
          color: const ui.Color(0xFF212121),
          fontFamily: fontFamily,
        ),
      ),
      textDirection: ui.TextDirection.ltr,
      maxLines: 6,
    )..layout(maxWidth: maxWidth);
    const pad = 10.0;
    final w = painter.width + pad * 2;
    final h = painter.height + pad * 2;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    // 付箋らしく、薄い黄色の地に文字を置く
    canvas.drawRect(ui.Rect.fromLTWH(0, 0, w, h),
        ui.Paint()..color = const ui.Color(0xFFFFF59D));
    painter.paint(canvas, const ui.Offset(pad, pad));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w.ceil(), h.ceil());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return (png: data!.buffer.asUint8List(), width: w, height: h);
  }

  /// 注釈を PDF 標準注釈として実ファイルに保存したバイト列を返す（A-1）。
  ///
  /// ハイライト／下線はテキスト注釈（マークアップ注釈）、メモは
  /// 吹き出し注釈（本文は文字列として入るので日本語もそのまま残る）、
  /// 手書きは線として平らに描く。他のPDFアプリやPCでも見える形になる。
  /// 共有・「ファイルとして保存」で使う（印刷は bakeAnnotations 側）。
  static Future<List<int>> applyStandardAnnotations(
      List<int> bytes, List<Annotation> annotations,
      {String? password}) async {
    if (annotations.isEmpty) return bytes;
    final doc = _open(bytes, password: password);
    try {
      for (final a in annotations) {
        if (a.page < 0 || a.page >= doc.pages.count) continue;
        final page = doc.pages[a.page];
        final size = visualSizeOf(page);
        final rect = ui.Rect.fromLTWH(
            a.rect[0] * size.width,
            a.rect[1] * size.height,
            a.rect[2] * size.width,
            a.rect[3] * size.height);
        final rotated = page.rotation != PdfPageRotateAngle.rotateAngle0;
        switch (a.kind) {
          case AnnKind.underline when rotated:
          case AnnKind.strikethrough when rotated:
            // 注釈の線は用紙基準で引かれ、回転ページでは縦線になってしまう
            _drawVisual(page, (g, size) => _drawLineMark(g, size, a));
          case AnnKind.highlight:
          case AnnKind.underline:
          case AnnKind.strikethrough:
            page.annotations.add(PdfTextMarkupAnnotation(
              _toPageRect(page, rect),
              '',
              a.kind == AnnKind.highlight
                  ? PdfColor(255, 235, 59)
                  : PdfColor(244, 67, 54),
              opacity: a.kind == AnnKind.highlight ? 0.45 : 1.0,
              setAppearance: true,
              flags: [PdfAnnotationFlags.print],
              textMarkupAnnotationType: switch (a.kind) {
                AnnKind.highlight => PdfTextMarkupAnnotationType.highlight,
                AnnKind.strikethrough =>
                  PdfTextMarkupAnnotationType.strikethrough,
                _ => PdfTextMarkupAnnotationType.underline,
              },
            ));
          case AnnKind.note:
            page.annotations.add(PdfPopupAnnotation(
              _toPageRect(
                  page, ui.Rect.fromLTWH(rect.left, rect.top, 18, 18)),
              a.text ?? '',
              color: PdfColor(255, 152, 0),
              icon: PdfPopupIcon.note,
              setAppearance: true,
              flags: [PdfAnnotationFlags.print],
            ));
          case AnnKind.stroke:
            _drawVisual(page, (g, size) => _drawStroke(g, size, a));
          case AnnKind.text:
          case AnnKind.check:
            final png = await renderFill(a, rect.size);
            _drawVisual(page, (g, _) => g.drawImage(PdfBitmap(png), rect));
        }
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 下線・取り消し線
  static void _drawLineMark(PdfGraphics g, ui.Size size, Annotation a) {
    final y = (a.rect[1] +
            (a.kind == AnnKind.strikethrough ? a.rect[3] / 2 : a.rect[3])) *
        size.height;
    g.drawLine(
      PdfPen(PdfColor(244, 67, 54), width: 2),
      ui.Offset(a.rect[0] * size.width, y),
      ui.Offset((a.rect[0] + a.rect[2]) * size.width, y),
    );
  }

  /// 手書きの線
  static void _drawStroke(PdfGraphics g, ui.Size size, Annotation a) {
    final pts = a.points ?? const <double>[];
    final c = ui.Color(a.strokeColor);
    final pen = PdfPen(
        PdfColor((c.r * 255).round(), (c.g * 255).round(), (c.b * 255).round()),
        width: 1.8);
    for (var i = 0; i + 3 < pts.length; i += 2) {
      g.drawLine(
          pen,
          ui.Offset(pts[i] * size.width, pts[i + 1] * size.height),
          ui.Offset(pts[i + 2] * size.width, pts[i + 3] * size.height));
    }
  }

  /// 注釈を焼き込んだバイト列を返す（印刷用）
  static Future<List<int>> bakeAnnotations(
      List<int> bytes, List<Annotation> annotations,
      {String? password, String? noteFontFamily}) async {
    if (annotations.isEmpty) return bytes;
    final doc = _open(bytes, password: password);
    try {
      for (final a in annotations) {
        if (a.page < 0 || a.page >= doc.pages.count) continue;
        final page = doc.pages[a.page];
        // A-3：メモ本文は画像化して貼る（日本語が消えない形）
        final note = a.kind == AnnKind.note && (a.text ?? '').isNotEmpty
            ? await renderNoteTextImage(a.text!, fontFamily: noteFontFamily)
            : null;
        final visual = visualSizeOf(page);
        final fill = a.isFill
            ? await renderFill(
                a,
                ui.Size(
                    a.rect[2] * visual.width, a.rect[3] * visual.height))
            : null;
        _drawVisual(page, (g, size) {
          double x(double v) => v * size.width;
          double y(double v) => v * size.height;
          switch (a.kind) {
            case AnnKind.highlight:
              g.save();
              g.setTransparency(0.45);
              g.drawRectangle(
                brush: PdfSolidBrush(PdfColor(255, 235, 59)),
                bounds: ui.Rect.fromLTWH(
                    x(a.rect[0]), y(a.rect[1]), x(a.rect[2]), y(a.rect[3])),
              );
              g.restore();
            case AnnKind.underline:
            case AnnKind.strikethrough:
              _drawLineMark(g, size, a);
            case AnnKind.note:
              g.drawRectangle(
                brush: PdfSolidBrush(PdfColor(255, 152, 0)),
                bounds: ui.Rect.fromLTWH(x(a.rect[0]), y(a.rect[1]), 14, 14),
              );
              if (note != null) {
                final scale = (size.width * 0.45) / note.width;
                final w = note.width * scale;
                final h = note.height * scale;
                var left = x(a.rect[0]) + 16;
                if (left + w > size.width) left = size.width - w - 4;
                var top = y(a.rect[1]);
                if (top + h > size.height) top = size.height - h - 4;
                g.drawImage(
                    PdfBitmap(note.png), ui.Rect.fromLTWH(left, top, w, h));
              }
            case AnnKind.stroke:
              _drawStroke(g, size, a);
            case AnnKind.text:
            case AnnKind.check:
              g.drawImage(
                  PdfBitmap(fill!),
                  ui.Rect.fromLTWH(
                      x(a.rect[0]), y(a.rect[1]), x(a.rect[2]), y(a.rect[3])));
          }
        });
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  static Future<List<int>> rotatePage(List<int> bytes, int pageIndex,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final page = doc.pages[pageIndex];
      page.rotation = switch (page.rotation) {
        PdfPageRotateAngle.rotateAngle0 => PdfPageRotateAngle.rotateAngle90,
        PdfPageRotateAngle.rotateAngle90 => PdfPageRotateAngle.rotateAngle180,
        PdfPageRotateAngle.rotateAngle180 => PdfPageRotateAngle.rotateAngle270,
        _ => PdfPageRotateAngle.rotateAngle0,
      };
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  static Future<List<int>> deletePages(
      List<int> bytes, Set<int> pageIndexes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final sorted = pageIndexes.toList()..sort((a, b) => b.compareTo(a));
      for (final i in sorted) {
        // v1.5.0：範囲外の指定は無視する（呼び出し側の不整合で落とさない）
        if (i < 0 || i >= doc.pages.count) continue;
        if (doc.pages.count > 1) doc.pages.removeAt(i);
      }
      // 追記保存だと、消したページの中身がファイルに残ってしまう
      doc.fileStructure.incrementalUpdate = false;
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// ページを [newOrder] の順に並べ替える。
  /// ページの向き・注釈・フォーム・目次・パスワードはそのまま残る。
  static Future<List<int>> reorderPages(
      List<int> bytes, List<int> newOrder,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final count = doc.pages.count;
      if (newOrder.length != count || newOrder.toSet().length != count) {
        throw ArgumentError('全ページを1回ずつ指定してください');
      }
      arrangePageTree(doc, newOrder);
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 指定ページだけを抜き出した新しいPDF（パスワードは元のまま）
  static Future<List<int>> extractPages(
      List<int> bytes, List<int> pageIndexes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    final int count;
    try {
      count = doc.pages.count;
    } finally {
      doc.dispose();
    }
    final keep = pageIndexes.where((i) => i >= 0 && i < count).toSet();
    if (keep.isEmpty) throw ArgumentError('ページがありません');
    return deletePages(bytes,
        {for (var i = 0; i < count; i++) if (!keep.contains(i)) i},
        password: password);
  }

  /// 複数PDFの結合。1つ目を土台にし、後ろへ順に足す
  static Future<List<int>> merge(List<List<int>> sources) async {
    final doc = PdfDocument(inputBytes: sources.first);
    try {
      _flattenTree(doc);
      for (final bytes in sources.skip(1)) {
        await _insertDocument(doc, bytes, doc.pages.count);
      }
      doc.fileStructure.incrementalUpdate = false;
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- 画像 ----------

  /// PDFに入れられる形の画像にそろえる。
  /// 写真の向き（EXIF）を反映し、JPEG/PNG 以外（WebP など）は PNG に直す。
  static Future<List<int>> normalizeImage(List<int> bytes) async {
    final data = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
    final isPng = data.length > 8 && data[0] == 0x89 && data[1] == 0x50;
    if (isPng) return data;
    final isJpeg = data.length > 3 && data[0] == 0xFF && data[1] == 0xD8;
    if (isJpeg) {
      final exif = img.decodeJpgExif(data);
      final orientation = exif?.imageIfd.orientation ?? 1;
      if (orientation == 1) return data;
      final decoded = img.decodeJpg(data);
      if (decoded == null) return data;
      return img.encodeJpg(img.bakeOrientation(decoded), quality: 90);
    }
    final codec = await ui.instantiateImageCodec(data);
    final frame = await codec.getNextFrame();
    final png = await frame.image.toByteData(format: ui.ImageByteFormat.png);
    frame.image.dispose();
    codec.dispose();
    return png!.buffer.asUint8List();
  }

  /// 画像1枚を、余白なしの1ページとして足す
  static void _addImagePage(
      PdfDocument doc, PdfBitmap bitmap, ui.Size size) {
    doc.pageSettings.margins.all = 0;
    // Syncfusion は size の縦横だけでは横向きにならない（orientation が正）
    doc.pageSettings.orientation = size.width > size.height
        ? PdfPageOrientation.landscape
        : PdfPageOrientation.portrait;
    doc.pageSettings.size = size;
    final page = doc.pages.add();
    page.graphics.drawImage(
        bitmap, ui.Rect.fromLTWH(0, 0, size.width, size.height));
  }

  /// 画像ファイル群からPDFを作る。
  /// 1枚ずつ読んで組み立てるため、全画像をメモリに抱えない。
  static Future<List<int>> imagesToPdf(List<File> images) async {
    final doc = PdfDocument();
    try {
      for (final f in images) {
        final bitmap = PdfBitmap(await normalizeImage(await f.readAsBytes()));
        _addImagePage(doc, bitmap,
            ui.Size(bitmap.width.toDouble(), bitmap.height.toDouble()));
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  static Future<List<int>> imagesFilesToPdf(List<File> images) =>
      imagesToPdf(images);

  /// 画像バイト列群からPDFを作る。
  /// [pageSizes] を渡すと、その大きさのページにする（画像の解像度に引きずられない）。
  /// [password] を渡すと、開くためのパスワードを付ける。
  static Future<List<int>> imagesBytesToPdf(List<List<int>> images,
      {List<ui.Size>? pageSizes,
      String? password,
      List<PdfPermissionsFlags>? permissions}) async {
    final doc = PdfDocument();
    try {
      for (var i = 0; i < images.length; i++) {
        final bitmap = PdfBitmap(images[i]);
        _addImagePage(
            doc,
            bitmap,
            pageSizes?[i] ??
                ui.Size(bitmap.width.toDouble(), bitmap.height.toDouble()));
      }
      if (password != null && password.isNotEmpty) {
        _protect(doc, password, permissions);
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- ページ挿入（F26） ----------
  // 元の文書に直接ページを足す。元のページのフォーム・目次・
  // パスワードはそのまま残る。

  /// 入れ子のページツリーは挿入位置がずれるため、先に1段へ平らにする
  static void _flattenTree(PdfDocument doc) => arrangePageTree(
      doc, List<int>.generate(doc.pages.count, (i) => i));

  static PdfPage _insertPage(PdfDocument doc, int at, ui.Size size) =>
      doc.pages.insert(at, size, PdfMargins()..all = 0);

  static ui.Size _neighborSize(PdfDocument doc, int at) =>
      visualSizeOf(doc.pages[(at > 0 ? at - 1 : 0).clamp(0, doc.pages.count - 1)]);

  /// 別PDFの全ページを [at] の位置へ写す。入れたページ数を返す
  static Future<int> _insertDocument(
      PdfDocument doc, List<int> bytes, int at,
      {String? password}) async {
    final other = _open(await _flattenInteractive(bytes, password: password));
    try {
      for (var i = 0; i < other.pages.count; i++) {
        final src = other.pages[i];
        final s = src.size;
        final page = _insertPage(doc, at + i, visualSizeOf(src));
        final g = page.graphics;
        g.save();
        switch (src.rotation) {
          case PdfPageRotateAngle.rotateAngle90:
            g.translateTransform(s.height, 0);
            g.rotateTransform(90);
          case PdfPageRotateAngle.rotateAngle180:
            g.translateTransform(s.width, s.height);
            g.rotateTransform(180);
          case PdfPageRotateAngle.rotateAngle270:
            g.translateTransform(0, s.width);
            g.rotateTransform(-90);
          case PdfPageRotateAngle.rotateAngle0:
            break;
        }
        g.drawPdfTemplate(src.createTemplate(), ui.Offset.zero);
        g.restore();
      }
      return other.pages.count;
    } finally {
      other.dispose();
    }
  }

  /// フォームの記入内容と注釈を、ページの絵として固定する。
  /// ページの複写では中身の絵しか写らず、記入内容や署名が消えるため。
  static Future<List<int>> _flattenInteractive(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      if (password != null && password.isNotEmpty) _unprotect(doc);
      if (doc.form.fields.count > 0) doc.form.flattenAllFields();
      for (var i = 0; i < doc.pages.count; i++) {
        final annotations = doc.pages[i].annotations;
        if (annotations.count > 0) annotations.flattenAllAnnotations();
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// [atIndex] の位置（0-based、そのページの前）に空白ページを [count] 枚挿入
  static Future<List<int>> insertBlankPages(List<int> bytes, int atIndex,
      {int count = 1, String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      _flattenTree(doc);
      final size = _neighborSize(doc, atIndex);
      for (var k = 0; k < count; k++) {
        _insertPage(doc, atIndex, size);
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// [atIndex] の位置に画像をページとして挿入（ページサイズに収まるよう配置）
  static Future<List<int>> insertImagePages(
      List<int> bytes, List<List<int>> imageBytesList, int atIndex,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      _flattenTree(doc);
      final size = _neighborSize(doc, atIndex);
      for (var k = 0; k < imageBytesList.length; k++) {
        final bitmap = PdfBitmap(await normalizeImage(imageBytesList[k]));
        final scale = math.min(
            size.width / bitmap.width, size.height / bitmap.height);
        final w = bitmap.width * scale;
        final h = bitmap.height * scale;
        _insertPage(doc, atIndex + k, size).graphics.drawImage(
            bitmap,
            ui.Rect.fromLTWH(
                (size.width - w) / 2, (size.height - h) / 2, w, h));
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// [atIndex] の位置に別PDFの全ページを挿入
  static Future<List<int>> insertPdfPages(
      List<int> bytes, List<int> otherBytes, int atIndex,
      {String? password, String? otherPassword}) async {
    final doc = _open(bytes, password: password);
    try {
      _flattenTree(doc);
      await _insertDocument(doc, otherBytes, atIndex,
          password: otherPassword);
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- 白紙PDFの作成（F27） ----------

  /// スタイル付きの白紙PDF（1ページ）を新規作成する
  static Future<List<int>> createStyledPdf({
    required ui.Size pageSize,
    bool landscape = false,
    BlankPageStyle style = BlankPageStyle.plain,
  }) async {
    final doc = PdfDocument();
    try {
      doc.pageSettings.margins.all = 0;
      doc.pageSettings.size = pageSize;
      // Syncfusion は size の入れ替えだけでは横向きにならない（orientation が正）
      if (landscape) {
        doc.pageSettings.orientation = PdfPageOrientation.landscape;
      }
      final page = doc.pages.add();
      final size = page.size;
      if (style != BlankPageStyle.plain) {
        final pen = PdfPen(PdfColor(189, 189, 189), width: 0.6);
        if (style == BlankPageStyle.lined || style == BlankPageStyle.grid) {
          for (var y = 56.0; y < size.height - 40; y += 28) {
            page.graphics.drawLine(pen, ui.Offset(40, y),
                ui.Offset(size.width - 40, y));
          }
        }
        if (style == BlankPageStyle.grid) {
          for (var x = 40.0; x < size.width - 39; x += 20) {
            page.graphics.drawLine(pen, ui.Offset(x, 40),
                ui.Offset(x, size.height - 40));
          }
          for (var y = 40.0; y < size.height - 39; y += 20) {
            page.graphics.drawLine(pen, ui.Offset(40, y),
                ui.Offset(size.width - 40, y));
          }
        }
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- 透かし（F28） ----------

  /// 透かし文字を斜めの半透明画像にする（日本語対応のため画像化する）
  static Future<({Uint8List png, double width, double height})>
      renderWatermarkImage(String text) async {
    const fontSize = 84.0;
    final painter = painting.TextPainter(
      text: painting.TextSpan(
        text: text,
        style: const painting.TextStyle(
          fontSize: fontSize,
          fontWeight: ui.FontWeight.bold,
          color: ui.Color(0x8A757575),
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    final tw = painter.width;
    final th = painter.height;
    // -30° 回転後の外接矩形ぶんの余白を確保する
    final w = tw + th + 120;
    final h = tw * 0.58 + th + 120;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    canvas.translate(w / 2, h / 2);
    canvas.rotate(-0.5236); // -30°
    painter.paint(canvas, ui.Offset(-tw / 2, -th / 2));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w.ceil(), h.ceil());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return (png: data!.buffer.asUint8List(), width: w, height: h);
  }

  /// 全ページの中央に透かし画像を入れる
  static Future<List<int>> addWatermark(List<int> bytes, List<int> pngBytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final bitmap = PdfBitmap(pngBytes);
      for (var i = 0; i < doc.pages.count; i++) {
        _drawVisual(doc.pages[i], (g, size) {
          var w = size.width * 0.85;
          var h = w * bitmap.height / bitmap.width;
          if (h > size.height * 0.75) {
            h = size.height * 0.75;
            w = h * bitmap.width / bitmap.height;
          }
          g.drawImage(
              bitmap,
              ui.Rect.fromLTWH(
                  (size.width - w) / 2, (size.height - h) / 2, w, h));
        });
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- ページ番号（F29） ----------

  /// 全ページの下部に「n / N」のページ番号を入れる（数字のみ＝標準フォント可）
  static Future<List<int>> addPageNumbers(List<int> bytes,
      {PageNumberPosition position = PageNumberPosition.bottomCenter,
      String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final font = PdfStandardFont(PdfFontFamily.helvetica, 10);
      final brush = PdfSolidBrush(PdfColor(117, 117, 117));
      final count = doc.pages.count;
      for (var i = 0; i < count; i++) {
        final text = '${i + 1} / $count';
        final tw = font.measureString(text).width;
        _drawVisual(doc.pages[i], (g, size) {
          final x = switch (position) {
            PageNumberPosition.bottomCenter => (size.width - tw) / 2,
            PageNumberPosition.bottomRight => size.width - tw - 36,
            PageNumberPosition.bottomLeft => 36.0,
          };
          g.drawString(text, font,
              brush: brush,
              bounds: ui.Rect.fromLTWH(x, size.height - 26, tw + 4, 14));
        });
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- スタンプ（F30） ----------

  /// 定型スタンプ（赤い枠＋文字）を画像にする（日本語対応のため画像化）
  static Future<({Uint8List png, double width, double height})>
      renderStampImage(String label) async {
    const fontSize = 46.0;
    const color = ui.Color(0xFFC62828);
    final painter = painting.TextPainter(
      text: painting.TextSpan(
        text: label,
        style: const painting.TextStyle(
          fontSize: fontSize,
          fontWeight: ui.FontWeight.bold,
          color: color,
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    const padX = 26.0;
    const padY = 12.0;
    final w = painter.width + padX * 2 + 16;
    final h = painter.height + padY * 2 + 16;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final outer = ui.RRect.fromRectAndRadius(
        ui.Rect.fromLTWH(3, 3, w - 6, h - 6), const ui.Radius.circular(10));
    canvas.drawRRect(
        outer,
        ui.Paint()
          ..color = color
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 5);
    final inner = ui.RRect.fromRectAndRadius(
        ui.Rect.fromLTWH(10, 10, w - 20, h - 20),
        const ui.Radius.circular(6));
    canvas.drawRRect(
        inner,
        ui.Paint()
          ..color = color
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 1.5);
    painter.paint(canvas, ui.Offset((w - painter.width) / 2, (h - painter.height) / 2));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w.ceil(), h.ceil());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return (png: data!.buffer.asUint8List(), width: w, height: h);
  }

  /// 指定ページの右上にスタンプ画像を押す
  static Future<List<int>> stampOnPages(
      List<int> bytes, List<int> stampPng, Set<int> pageIndexes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final bitmap = PdfBitmap(stampPng);
      for (final i in pageIndexes) {
        if (i < 0 || i >= doc.pages.count) continue;
        _drawVisual(doc.pages[i], (g, size) {
          final w = size.width * 0.26;
          final h = w * bitmap.height / bitmap.width;
          g.drawImage(
              bitmap,
              ui.Rect.fromLTWH(size.width - w - size.width * 0.05,
                  size.height * 0.04, w, h));
        });
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 署名用の文字画像（F41：名前を文字で作る署名）。
  /// 透過地にインク色の筆記風文字を描く。
  static Future<({Uint8List png, double width, double height})>
      renderSignatureTextImage(String text) async {
    final painter = painting.TextPainter(
      text: painting.TextSpan(
        text: text,
        style: const painting.TextStyle(
          fontSize: 72,
          fontStyle: ui.FontStyle.italic,
          fontWeight: ui.FontWeight.w600,
          color: ui.Color(0xFF1A237E),
        ),
      ),
      textDirection: ui.TextDirection.ltr,
    )..layout();
    const pad = 16.0;
    final w = painter.width + pad * 2;
    final h = painter.height + pad * 2;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    painter.paint(canvas, const ui.Offset(pad, pad));
    final picture = recorder.endRecording();
    final image = await picture.toImage(w.ceil(), h.ceil());
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return (png: data!.buffer.asUint8List(), width: w, height: h);
  }

  // ---------- セキュリティ（F59/F60/F61） ----------

  /// 権限フラグの全集合（none を除く）
  static const List<PdfPermissionsFlags> allPermissionFlags = [
    PdfPermissionsFlags.print,
    PdfPermissionsFlags.editContent,
    PdfPermissionsFlags.copyContent,
    PdfPermissionsFlags.editAnnotations,
    PdfPermissionsFlags.fillFields,
    PdfPermissionsFlags.accessibilityCopyContent,
    PdfPermissionsFlags.assembleDocument,
    PdfPermissionsFlags.fullQualityPrint,
  ];

  /// 現在の権限フラグを読む（パスワードなしで開ける文書は全許可として扱う）
  static Future<List<PdfPermissionsFlags>> readPermissions(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      final result = <PdfPermissionsFlags>[];
      doc.security.permissions
          .forEach((f) => result.add(f));
      return result.where((f) => f != PdfPermissionsFlags.none).toList();
    } finally {
      doc.dispose();
    }
  }

  /// 開く用のパスワードと権限を付ける。
  /// 所有者用は推測できない別の値にする。同じにすると、開いた人が全員
  /// 所有者として扱われ、印刷やコピーの制限が効かない。
  static void _protect(PdfDocument doc, String password,
      List<PdfPermissionsFlags>? permissions) {
    final random = math.Random.secure();
    doc.security.algorithm = PdfEncryptionAlgorithm.aesx128Bit;
    doc.security.userPassword = password;
    doc.security.ownerPassword = base64Url
        .encode(List<int>.generate(24, (_) => random.nextInt(256)));
    _setPermissions(doc, permissions ?? allPermissionFlags);
  }

  static void _unprotect(PdfDocument doc) {
    doc.security.userPassword = '';
    doc.security.ownerPassword = '';
    _setPermissions(doc, const []);
  }

  static void _setPermissions(
      PdfDocument doc, List<PdfPermissionsFlags> want) {
    final perms = doc.security.permissions;
    for (final f in [...allPermissionFlags, PdfPermissionsFlags.none]) {
      perms.remove(f);
    }
    perms.addAll(want.isEmpty ? const [PdfPermissionsFlags.none] : want);
  }

  /// パスワードを設定する
  static Future<List<int>> setPassword(List<int> bytes,
      {String? currentPassword,
      required String newPassword,
      List<PdfPermissionsFlags>? permissions}) async {
    final doc = _open(bytes, password: currentPassword);
    try {
      _protect(doc, newPassword, permissions);
      // 追記保存だと、暗号化前の中身がファイルに残る
      doc.fileStructure.incrementalUpdate = false;
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// パスワードを外す（正しいパスワードを知っている前提）
  static Future<List<int>> removePassword(List<int> bytes,
      {required String password}) async {
    final doc = _open(bytes, password: password);
    try {
      _unprotect(doc);
      doc.fileStructure.incrementalUpdate = false;
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 画面を固めないよう、裏で外す
  static Future<List<int>> removePasswordIsolated(List<int> bytes,
          {required String password}) =>
      compute(_removePasswordEntry, (bytes, password));

  static Future<List<int>> _removePasswordEntry((List<int>, String) args) =>
      removePassword(args.$1, password: args.$2);

  // ---------- 圧縮（F62） ----------

  /// ストリーム圧縮による圧縮（文字はそのまま残る方式）
  static Future<List<int>> compressStreams(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      doc.compressionLevel = PdfCompressionLevel.best;
      markUncompressedStreams(doc);
      // 編集のたびに溜まった古い版を捨てる
      doc.fileStructure.incrementalUpdate = false;
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }
}

/// 白紙PDFのスタイル（F27）
enum BlankPageStyle { plain, lined, grid }

/// ページ番号の位置（F29）
enum PageNumberPosition { bottomCenter, bottomRight, bottomLeft }

/// 最小構成の DOCX 生成（段落テキストのみの簡易版）
class DocxBuilder {
  /// XML に書けない制御文字。混ざると Word が「破損」と判断して開けない
  static final _notXml = RegExp(
      '[\\u0000-\\u0008\\u000B\\u000C\\u000E-\\u001F\\uFFFE\\uFFFF]');

  static List<int> build(Map<int, String> pageTexts) {
    final pages = pageTexts.keys.toList()..sort();
    final buf = StringBuffer();
    buf.write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>');
    for (final pg in pages) {
      for (final line in pageTexts[pg]!.split('\n')) {
        final esc = line
            .replaceAll(_notXml, '')
            .replaceAll('&', '&amp;')
            .replaceAll('<', '&lt;')
            .replaceAll('>', '&gt;');
        buf.write('<w:p><w:r><w:t xml:space="preserve">$esc</w:t></w:r></w:p>');
      }
      buf.write('<w:p><w:r><w:br w:type="page"/></w:r></w:p>');
    }
    buf.write('</w:body></w:document>');

    final archive = Archive();
    archive.addFile(ArchiveFile('[Content_Types].xml', 0,
        utf8.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
            '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
            '<Default Extension="xml" ContentType="application/xml"/>'
            '<Override PartName="/word/document.xml" ContentType="application/vnd.openxmlformats-officedocument.wordprocessingml.document.main+xml"/>'
            '</Types>')));
    archive.addFile(ArchiveFile('_rels/.rels', 0,
        utf8.encode('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
            '<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
            '<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="word/document.xml"/>'
            '</Relationships>')));
    archive.addFile(
        ArchiveFile('word/document.xml', 0, utf8.encode(buf.toString())));
    return ZipEncoder().encode(archive)!;
  }
}
