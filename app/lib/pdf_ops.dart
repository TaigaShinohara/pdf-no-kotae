import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart' as painting;
import 'package:syncfusion_flutter_pdf/pdf.dart';

import 'core.dart';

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
  FormFieldInfo(this.name, this.value, this.isText);
  final String name;
  String value;
  final bool isText;
}

/// Syncfusion を使った PDF 操作（純Dart・端末内で完結）
class PdfOps {
  static PdfDocument _open(List<int> bytes, {String? password}) {
    if (password != null && password.isNotEmpty) {
      return PdfDocument(inputBytes: bytes, password: password);
    }
    return PdfDocument(inputBytes: bytes);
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
    } catch (_) {
      return true;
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
        result[i] = extractor.extractText(startPageIndex: i, endPageIndex: i);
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
        } else {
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

  /// フォーム入力を保存した新しいバイト列を返す
  static Future<List<int>> fillForm(
      List<int> bytes, Map<String, String> values,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      for (var i = 0; i < doc.form.fields.count; i++) {
        final f = doc.form.fields[i];
        if (f is PdfTextBoxField && values.containsKey(f.name ?? '')) {
          f.text = values[f.name ?? '']!;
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
      final size = page.getClientSize();
      final rect = ui.Rect.fromLTWH(rectRel[0] * size.width,
          rectRel[1] * size.height, rectRel[2] * size.width, rectRel[3] * size.height);
      page.graphics.drawImage(PdfBitmap(imageBytes), rect);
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
      final size = page.getClientSize();
      double x(double v) => v * size.width;
      double y(double v) => v * size.height;
      switch (a.kind) {
        case AnnKind.highlight:
        case AnnKind.underline:
        case AnnKind.strikethrough:
          final ann = PdfTextMarkupAnnotation(
            ui.Rect.fromLTWH(
                x(a.rect[0]), y(a.rect[1]), x(a.rect[2]), y(a.rect[3])),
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
          );
          page.annotations.add(ann);
        case AnnKind.note:
          final ann = PdfPopupAnnotation(
            ui.Rect.fromLTWH(x(a.rect[0]), y(a.rect[1]), 18, 18),
            a.text ?? '',
            color: PdfColor(255, 152, 0),
            icon: PdfPopupIcon.note,
            setAppearance: true,
            flags: [PdfAnnotationFlags.print],
          );
          page.annotations.add(ann);
        case AnnKind.stroke:
          final pts = a.points ?? [];
          final pen = PdfPen(PdfColor(33, 33, 33), width: 1.8);
          for (var i = 0; i + 3 < pts.length; i += 2) {
            page.graphics.drawLine(pen, ui.Offset(x(pts[i]), y(pts[i + 1])),
                ui.Offset(x(pts[i + 2]), y(pts[i + 3])));
          }
      }
    }
    return await doc.save();
    } finally {
      doc.dispose();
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
      final size = page.getClientSize();
      double x(double v) => v * size.width;
      double y(double v) => v * size.height;
      switch (a.kind) {
        case AnnKind.highlight:
          page.graphics.save();
          page.graphics
              .setTransparency(0.45);
          page.graphics.drawRectangle(
            brush: PdfSolidBrush(PdfColor(255, 235, 59)),
            bounds: ui.Rect.fromLTWH(
                x(a.rect[0]), y(a.rect[1]), x(a.rect[2]), y(a.rect[3])),
          );
          page.graphics.restore();
        case AnnKind.underline:
          page.graphics.drawLine(
            PdfPen(PdfColor(244, 67, 54), width: 2),
            ui.Offset(x(a.rect[0]), y(a.rect[1] + a.rect[3])),
            ui.Offset(x(a.rect[0] + a.rect[2]), y(a.rect[1] + a.rect[3])),
          );
        case AnnKind.strikethrough:
          page.graphics.drawLine(
            PdfPen(PdfColor(244, 67, 54), width: 2),
            ui.Offset(x(a.rect[0]), y(a.rect[1] + a.rect[3] / 2)),
            ui.Offset(x(a.rect[0] + a.rect[2]), y(a.rect[1] + a.rect[3] / 2)),
          );
        case AnnKind.note:
          page.graphics.drawRectangle(
            brush: PdfSolidBrush(PdfColor(255, 152, 0)),
            bounds: ui.Rect.fromLTWH(x(a.rect[0]), y(a.rect[1]), 14, 14),
          );
          if (a.text != null && a.text!.isNotEmpty) {
            // A-3：メモ本文は画像化して貼る（日本語が消えない形）
            final img = await renderNoteTextImage(a.text!,
                fontFamily: noteFontFamily);
            final scale = (size.width * 0.45) / img.width;
            final w = img.width * scale;
            final h = img.height * scale;
            var left = x(a.rect[0]) + 16;
            if (left + w > size.width) left = size.width - w - 4;
            var top = y(a.rect[1]);
            if (top + h > size.height) top = size.height - h - 4;
            page.graphics.drawImage(
              PdfBitmap(img.png),
              ui.Rect.fromLTWH(left, top, w, h),
            );
          }
        case AnnKind.stroke:
          final pts = a.points ?? [];
          final pen = PdfPen(PdfColor(33, 33, 33), width: 1.8);
          for (var i = 0; i + 3 < pts.length; i += 2) {
            page.graphics.drawLine(pen, ui.Offset(x(pts[i]), y(pts[i + 1])),
                ui.Offset(x(pts[i + 2]), y(pts[i + 3])));
          }
      }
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
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// ページ順を新しい順序で作り直す（テンプレート複写方式）
  static Future<List<int>> reorderPages(
      List<int> bytes, List<int> newOrder,
      {String? password}) async {
    final src = _open(bytes, password: password);
    final out = PdfDocument();
    try {
      out.pageSettings.margins.all = 0;
      for (final idx in newOrder) {
        final srcPage = src.pages[idx];
        out.pageSettings.size = srcPage.size;
        final page = out.pages.add();
        page.graphics.drawPdfTemplate(
            srcPage.createTemplate(), ui.Offset.zero);
      }
      return await out.save();
    } finally {
      out.dispose();
      src.dispose();
    }
  }

  /// 指定ページだけを抜き出した新しいPDF
  static Future<List<int>> extractPages(
      List<int> bytes, List<int> pageIndexes,
      {String? password}) async {
    return reorderPages(bytes, pageIndexes, password: password);
  }

  /// 複数PDFの結合
  static Future<List<int>> merge(List<List<int>> sources) async {
    final out = PdfDocument();
    try {
      out.pageSettings.margins.all = 0;
      for (final bytes in sources) {
        final src = PdfDocument(inputBytes: bytes);
        try {
          for (var i = 0; i < src.pages.count; i++) {
            final srcPage = src.pages[i];
            out.pageSettings.size = srcPage.size;
            final page = out.pages.add();
            page.graphics
                .drawPdfTemplate(srcPage.createTemplate(), ui.Offset.zero);
          }
        } finally {
          src.dispose();
        }
      }
      return await out.save();
    } finally {
      out.dispose();
    }
  }

  /// 画像ファイル群からPDFを作る（画像→PDF）
  static Future<List<int>> imagesToPdf(List<File> images) async {
    final doc = PdfDocument();
    try {
      doc.pageSettings.margins.all = 0;
      for (final img in images) {
        final bytes = await img.readAsBytes();
        final bitmap = PdfBitmap(bytes);
        doc.pageSettings.size =
            ui.Size(bitmap.width.toDouble(), bitmap.height.toDouble());
        final page = doc.pages.add();
        page.graphics.drawImage(
            bitmap, ui.Rect.fromLTWH(0, 0, page.getClientSize().width, page.getClientSize().height));
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 画像バイト列群からPDFを作る（変換レンダリング結果の受け皿）
  static Future<List<int>> imagesBytesToPdf(List<List<int>> images) async {
    final doc = PdfDocument();
    try {
      doc.pageSettings.margins.all = 0;
      for (final bytes in images) {
        final bitmap = PdfBitmap(bytes);
        doc.pageSettings.size =
            ui.Size(bitmap.width.toDouble(), bitmap.height.toDouble());
        final page = doc.pages.add();
        page.graphics.drawImage(bitmap,
            ui.Rect.fromLTWH(0, 0, page.getClientSize().width, page.getClientSize().height));
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  /// 画像ファイル群からPDFを作る（v1.5.0）。
  /// 1枚ずつ読んで組み立てるため、全画像をメモリに抱えない。
  static Future<List<int>> imagesFilesToPdf(List<File> images) async {
    final doc = PdfDocument();
    try {
      doc.pageSettings.margins.all = 0;
      for (final img in images) {
        final bytes = await img.readAsBytes();
        final bitmap = PdfBitmap(bytes);
        doc.pageSettings.size =
            ui.Size(bitmap.width.toDouble(), bitmap.height.toDouble());
        final page = doc.pages.add();
        page.graphics.drawImage(bitmap,
            ui.Rect.fromLTWH(0, 0, page.getClientSize().width, page.getClientSize().height));
      }
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- ページ挿入（F26） ----------
  // 挿入はテンプレート複写で文書を作り直す（並べ替えと同じ方式）。
  // フォームや目次は引き継がれないので、呼び出し側で事前に知らせること。

  static void _copyPageInto(PdfDocument out, PdfPage srcPage) {
    out.pageSettings.size = srcPage.size;
    final page = out.pages.add();
    page.graphics.drawPdfTemplate(srcPage.createTemplate(), ui.Offset.zero);
  }

  /// [atIndex] の位置（0-based、そのページの前）に空白ページを [count] 枚挿入
  static Future<List<int>> insertBlankPages(List<int> bytes, int atIndex,
      {int count = 1, String? password}) async {
    final src = _open(bytes, password: password);
    final out = PdfDocument();
    try {
      out.pageSettings.margins.all = 0;
      final neighbor =
          src.pages[atIndex > 0 ? atIndex - 1 : 0];
      for (var i = 0; i < src.pages.count; i++) {
        if (i == atIndex) {
          for (var k = 0; k < count; k++) {
            out.pageSettings.size = neighbor.size;
            out.pages.add();
          }
        }
        _copyPageInto(out, src.pages[i]);
      }
      if (atIndex >= src.pages.count) {
        for (var k = 0; k < count; k++) {
          out.pageSettings.size = neighbor.size;
          out.pages.add();
        }
      }
      return await out.save();
    } finally {
      out.dispose();
      src.dispose();
    }
  }

  /// [atIndex] の位置に画像をページとして挿入（ページサイズに収まるよう配置）
  static Future<List<int>> insertImagePages(
      List<int> bytes, List<List<int>> imageBytesList, int atIndex,
      {String? password}) async {
    final src = _open(bytes, password: password);
    final out = PdfDocument();
    try {
      out.pageSettings.margins.all = 0;
      final neighbor = src.pages[atIndex > 0 ? atIndex - 1 : 0];

      void insertImages() {
        for (final imgBytes in imageBytesList) {
          final bitmap = PdfBitmap(imgBytes);
          out.pageSettings.size = neighbor.size;
          final page = out.pages.add();
          final size = page.getClientSize();
          final scale = (size.width / bitmap.width) <
                  (size.height / bitmap.height)
              ? (size.width / bitmap.width)
              : (size.height / bitmap.height);
          final w = bitmap.width * scale;
          final h = bitmap.height * scale;
          page.graphics.drawImage(
              bitmap,
              ui.Rect.fromLTWH(
                  (size.width - w) / 2, (size.height - h) / 2, w, h));
        }
      }

      for (var i = 0; i < src.pages.count; i++) {
        if (i == atIndex) insertImages();
        _copyPageInto(out, src.pages[i]);
      }
      if (atIndex >= src.pages.count) insertImages();
      return await out.save();
    } finally {
      out.dispose();
      src.dispose();
    }
  }

  /// [atIndex] の位置に別PDFの全ページを挿入
  static Future<List<int>> insertPdfPages(
      List<int> bytes, List<int> otherBytes, int atIndex,
      {String? password, String? otherPassword}) async {
    final src = _open(bytes, password: password);
    final other = _open(otherBytes, password: otherPassword);
    final out = PdfDocument();
    try {
      out.pageSettings.margins.all = 0;
      void insertOther() {
        for (var i = 0; i < other.pages.count; i++) {
          _copyPageInto(out, other.pages[i]);
        }
      }

      for (var i = 0; i < src.pages.count; i++) {
        if (i == atIndex) insertOther();
        _copyPageInto(out, src.pages[i]);
      }
      if (atIndex >= src.pages.count) insertOther();
      return await out.save();
    } finally {
      out.dispose();
      other.dispose();
      src.dispose();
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
        final page = doc.pages[i];
        final size = page.getClientSize();
        var w = size.width * 0.85;
        var h = w * bitmap.height / bitmap.width;
        if (h > size.height * 0.75) {
          h = size.height * 0.75;
          w = h * bitmap.width / bitmap.height;
        }
        page.graphics.drawImage(
            bitmap,
            ui.Rect.fromLTWH(
                (size.width - w) / 2, (size.height - h) / 2, w, h));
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
        final page = doc.pages[i];
        final size = page.getClientSize();
        final text = '${i + 1} / $count';
        final tw = font.measureString(text).width;
        final x = switch (position) {
          PageNumberPosition.bottomCenter => (size.width - tw) / 2,
          PageNumberPosition.bottomRight => size.width - tw - 36,
          PageNumberPosition.bottomLeft => 36.0,
        };
        page.graphics.drawString(text, font,
            brush: brush, bounds: ui.Rect.fromLTWH(x, size.height - 26, tw + 4, 14));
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
        final page = doc.pages[i];
        final size = page.getClientSize();
        final w = size.width * 0.26;
        final h = w * bitmap.height / bitmap.width;
        page.graphics.drawImage(
            bitmap,
            ui.Rect.fromLTWH(
                size.width - w - size.width * 0.05, size.height * 0.04, w, h));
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

  /// パスワードを設定する（開く用＝所有者用は同じ文字列にし、権限を付ける）
  static Future<List<int>> setPassword(List<int> bytes,
      {String? currentPassword,
      required String newPassword,
      List<PdfPermissionsFlags>? permissions}) async {
    final doc = _open(bytes, password: currentPassword);
    try {
      doc.security.algorithm = PdfEncryptionAlgorithm.aesx128Bit;
      doc.security.userPassword = newPassword;
      doc.security.ownerPassword = newPassword;
      final perms = doc.security.permissions;
      for (final f in allPermissionFlags) {
        perms.remove(f);
      }
      perms.remove(PdfPermissionsFlags.none);
      final want = permissions ?? allPermissionFlags;
      if (want.isEmpty) {
        perms.add(PdfPermissionsFlags.none);
      } else {
        perms.addAll(want);
      }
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
      doc.security.userPassword = '';
      doc.security.ownerPassword = '';
      final perms = doc.security.permissions;
      for (final f in allPermissionFlags) {
        perms.remove(f);
      }
      var hasNone = false;
      perms.forEach((f) => hasNone = hasNone || f == PdfPermissionsFlags.none);
      if (!hasNone) perms.add(PdfPermissionsFlags.none);
      return await doc.save();
    } finally {
      doc.dispose();
    }
  }

  // ---------- 圧縮（F62） ----------

  /// ストリーム圧縮による圧縮（文字はそのまま残る方式）
  static Future<List<int>> compressStreams(List<int> bytes,
      {String? password}) async {
    final doc = _open(bytes, password: password);
    try {
      doc.compressionLevel = PdfCompressionLevel.best;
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
  static List<int> build(Map<int, String> pageTexts) {
    final pages = pageTexts.keys.toList()..sort();
    final buf = StringBuffer();
    buf.write('<?xml version="1.0" encoding="UTF-8" standalone="yes"?>'
        '<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main"><w:body>');
    for (final pg in pages) {
      for (final line in pageTexts[pg]!.split('\n')) {
        final esc = line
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
