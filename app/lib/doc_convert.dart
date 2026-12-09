import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/painting.dart' as painting;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'pdf_ops.dart';

/// 変換用の中間表現：1段落分のテキストと見た目
class DocParagraph {
  const DocParagraph(this.text, {this.fontSize = 11.5, this.bold = false});

  final String text;
  final double fontSize; // pt
  final bool bold;
}

/// Word（.docx）→ PDF と テキスト → PDF（F33 / F36）。
///
/// 端末内には Office の描画エンジンが無いため、docx からは段落テキストと
/// 見出し・太字・文字サイズの目安だけを取り出し、端末フォントで組み直して
/// ページ画像化してから PDF にする簡易変換。表・図・段組の再現はしない
/// （呼び出し側の文面でその旨を伝えること）。
class DocConverter {
  static String _unescapeXml(String s) {
    return s
        .replaceAllMapped(RegExp(r'&#x([0-9a-fA-F]+);'),
            (m) => String.fromCharCode(int.parse(m.group(1)!, radix: 16)))
        .replaceAllMapped(RegExp(r'&#(\d+);'),
            (m) => String.fromCharCode(int.parse(m.group(1)!)))
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&apos;', "'")
        .replaceAll('&amp;', '&');
  }

  /// docx バイト列から段落を取り出す
  static List<DocParagraph> extractDocxParagraphs(List<int> docxBytes) {
    final archive = ZipDecoder().decodeBytes(docxBytes);
    ArchiveFile? docFile;
    for (final f in archive.files) {
      if (f.name == 'word/document.xml') docFile = f;
    }
    if (docFile == null) return [];
    final xml = utf8.decode(docFile.content as List<int>);
    return parseDocumentXml(xml);
  }

  /// word/document.xml の文字列から段落を取り出す（テスト可能な純関数）
  static List<DocParagraph> parseDocumentXml(String xml) {
    final result = <DocParagraph>[];
    // 段落 <w:p ...> ... </w:p> を順に拾う
    final paraRe = RegExp(r'<w:p[ >][\s\S]*?</w:p>|<w:p/>');
    final styleRe = RegExp(r'<w:pStyle w:val="([^"]+)"');
    final szRe = RegExp(r'<w:sz w:val="(\d+)"');
    for (final m in paraRe.allMatches(xml)) {
      final chunk = m.group(0)!;
      if (chunk == '<w:p/>') continue;
      final buf = StringBuffer();
      // タブ・改行を文字の流れに含めるため、要素順に走査する
      final tokenRe = RegExp(r'<w:t[^>]*>([^<]*)</w:t>|<w:tab/>|<w:br/>');
      for (final t in tokenRe.allMatches(chunk)) {
        final g = t.group(0)!;
        if (g.startsWith('<w:t')) {
          buf.write(_unescapeXml(t.group(1) ?? ''));
        } else if (g == '<w:tab/>') {
          buf.write(' ');
        } else {
          buf.write('\n');
        }
      }
      final text = buf.toString();
      var fontSize = 11.5;
      var bold = chunk.contains('<w:b/>') || chunk.contains('<w:b ');
      final style = styleRe.firstMatch(chunk)?.group(1) ?? '';
      if (style.startsWith('Heading') || style.startsWith('見出し')) {
        final level = int.tryParse(style.replaceAll(RegExp(r'\D'), '')) ?? 1;
        fontSize = switch (level) { 1 => 18.0, 2 => 15.0, _ => 13.5 };
        bold = true;
      } else {
        final sz = szRe.firstMatch(chunk);
        if (sz != null) {
          fontSize = (int.parse(sz.group(1)!) / 2).clamp(8.0, 28.0);
        }
      }
      result.add(DocParagraph(text, fontSize: fontSize, bold: bold));
    }
    return result;
  }

  static Future<List<int>> docxToPdf(List<int> docxBytes) async {
    final paras = extractDocxParagraphs(docxBytes);
    if (paras.isEmpty) {
      throw const FormatException('テキストが取り出せませんでした');
    }
    return TextPdfRenderer.renderToPdf(paras);
  }

  static Future<List<int>> textToPdf(String text) async {
    final paras = <DocParagraph>[];
    for (final line in text.replaceAll('\r\n', '\n').split('\n')) {
      paras.add(DocParagraph(line));
    }
    if (paras.every((p) => p.text.trim().isEmpty)) {
      throw const FormatException('テキストが空です');
    }
    return TextPdfRenderer.renderToPdf(paras);
  }
}

/// 作業用の一時ディレクトリ。通常はアプリ専用キャッシュを使うが、
/// 取得できない環境（テスト等）では systemTemp へ倒す。
Future<Directory> _workDir() async {
  try {
    return await getTemporaryDirectory();
  } catch (_) {
    return Directory.systemTemp;
  }
}

/// 段落群を A4 ページ画像に組み直して PDF 化する（端末フォント使用）
class TextPdfRenderer {
  // A4（595.28 x 841.89 pt）を scale 2 で描く
  static const double _scale = 2.0;
  static const double _pageW = 595.28 * _scale;
  static const double _pageH = 841.89 * _scale;
  static const double _margin = 48.0 * _scale;

  /// 段落を指定幅で折り返して行に割る
  static List<String> splitLines(
      String text, painting.TextStyle style, double maxWidth) {
    if (text.isEmpty) return [''];
    final tp = painting.TextPainter(
      text: painting.TextSpan(text: text, style: style),
      textDirection: ui.TextDirection.ltr,
    )..layout(maxWidth: maxWidth);
    final lines = <String>[];
    var start = 0;
    while (start < text.length) {
      final lb = tp.getLineBoundary(painting.TextPosition(offset: start));
      var end = lb.end;
      if (end <= start) end = start + 1;
      if (end > text.length) end = text.length;
      lines.add(text.substring(start, end));
      start = end;
      if (start < text.length && text[start] == ' ') start++;
    }
    return lines;
  }

  static Future<List<int>> renderToPdf(List<DocParagraph> paragraphs) async {
    final contentW = _pageW - _margin * 2;
    final contentH = _pageH - _margin * 2;
    // v1.5.0：ページ画像を全てメモリに抱えず、1枚ずつ一時ファイルへ
    // 書き出してから組み立てる（長い文書でのメモリ圧迫を防ぐ）
    final tmpDir = await _workDir();
    final stamp = DateTime.now().microsecondsSinceEpoch;
    final pageFiles = <File>[];
    var pageIndex = 0;

    var recorder = ui.PictureRecorder();
    var canvas = ui.Canvas(recorder);
    void paintBackground() {
      canvas.drawRect(ui.Rect.fromLTWH(0, 0, _pageW, _pageH),
          ui.Paint()..color = const ui.Color(0xFFFFFFFF));
    }

    paintBackground();
    var y = _margin;
    var hasContent = false;

    Future<void> flushPage() async {
      final picture = recorder.endRecording();
      final image = await picture.toImage(_pageW.ceil(), _pageH.ceil());
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      final bytes = data?.buffer.asUint8List();
      if (bytes == null) throw StateError('ページ画像を作れませんでした');
      final f = File(p.join(tmpDir.path, 'textpdf_${stamp}_$pageIndex.png'));
      pageIndex++;
      await f.writeAsBytes(bytes);
      pageFiles.add(f);
      recorder = ui.PictureRecorder();
      canvas = ui.Canvas(recorder);
      paintBackground();
      y = _margin;
      hasContent = false;
    }

    try {
      for (final para in paragraphs) {
        final fontSizePx = para.fontSize * _scale;
        final style = painting.TextStyle(
          fontSize: fontSizePx,
          height: 1.5,
          color: const ui.Color(0xFF212121),
          fontWeight: para.bold ? ui.FontWeight.bold : ui.FontWeight.normal,
        );
        final lineHeight = fontSizePx * 1.5;
        // 段落内の明示改行ごとに折り返す
        final segments = para.text.split('\n');
        for (final seg in segments) {
          for (final line in splitLines(seg, style, contentW)) {
            if (y + lineHeight > _margin + contentH) {
              await flushPage();
            }
            final tp = painting.TextPainter(
              text: painting.TextSpan(text: line, style: style),
              textDirection: ui.TextDirection.ltr,
            )..layout(maxWidth: contentW);
            tp.paint(canvas, ui.Offset(_margin, y));
            hasContent = true;
            y += lineHeight;
          }
        }
        y += lineHeight * 0.5; // 段落間
        if (y > _margin + contentH && hasContent) {
          await flushPage();
        }
      }
      if (hasContent || pageFiles.isEmpty) {
        await flushPage();
      }
      return await PdfOps.imagesFilesToPdf(pageFiles);
    } finally {
      for (final f in pageFiles) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
  }
}
