import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

import 'doc_convert.dart';

/// Office 文書（docx/pptx/xlsx）の簡易パーサ（v1.7.0）。
///
/// OOXML は ZIP＋XML なので、端末内で解凍してテキスト・表・画像だけを
/// 取り出す。元のレイアウト・色・フォント・図形の再現はしない
/// （呼び出し側と利用者向け文言でその旨を明示すること）。
/// 旧形式（.doc/.ppt/.xls）はバイナリ形式で対象外。

/// ファイル名から形式を判定する。
/// docx/pptx/xlsx はその文字列、旧形式は 'legacy'、それ以外は null。
String? officeKindOfFileName(String name) {
  final lower = name.toLowerCase();
  for (final k in const ['docx', 'pptx', 'xlsx']) {
    if (lower.endsWith('.$k')) return k;
  }
  for (final k in const ['doc', 'ppt', 'xls']) {
    if (lower.endsWith('.$k')) return 'legacy';
  }
  return null;
}

/// 旧形式を開こうとした時の案内文（人の言葉）
const String legacyOfficeMessage =
    'このファイルは古い形式です。パソコンなどで新しい形式（.docx / .pptx / .xlsx）に保存し直してから開いてください。';

// ---------------- 中間表現 ----------------

class OfficeRun {
  const OfficeRun(this.text, {this.bold = false, this.italic = false});
  final String text;
  final bool bold;
  final bool italic;
}

enum OfficeBlockType { paragraph, table, image }

class OfficeBlock {
  OfficeBlock.paragraph(this.runs,
      {this.headingLevel = 0, this.bullet = false})
      : type = OfficeBlockType.paragraph,
        rows = null,
        imageBytes = null;

  OfficeBlock.table(this.rows)
      : type = OfficeBlockType.table,
        runs = const [],
        headingLevel = 0,
        bullet = false,
        imageBytes = null;

  OfficeBlock.image(this.imageBytes)
      : type = OfficeBlockType.image,
        runs = const [],
        headingLevel = 0,
        bullet = false,
        rows = null;

  final OfficeBlockType type;
  final List<OfficeRun> runs;
  final int headingLevel; // 0=本文, 1..3=見出し
  final bool bullet;
  final List<List<String>>? rows;
  final Uint8List? imageBytes;

  String get text => runs.map((r) => r.text).join();
}

class PptxSlide {
  PptxSlide({this.title = '', this.lines = const [], this.images = const []});
  final String title;
  final List<String> lines;
  final List<Uint8List> images;
}

class XlsxSheet {
  XlsxSheet({required this.name, required this.rows, this.truncated = false});
  final String name;
  final List<List<String>> rows;
  final bool truncated;
}

abstract class OfficeContent {
  /// 全文のプレーンテキスト（検索用）
  String get plainText;

  /// PDF 変換用の中間表現（簡易変換：テキスト主体、表は行テキスト化）
  List<DocParagraph> toParagraphs();
}

class DocxContent implements OfficeContent {
  DocxContent(this.blocks);
  final List<OfficeBlock> blocks;

  @override
  String get plainText => blocks
      .map((b) => b.type == OfficeBlockType.table
          ? (b.rows ?? []).map((r) => r.join(' ')).join('\n')
          : b.text)
      .join('\n');

  @override
  List<DocParagraph> toParagraphs() {
    final out = <DocParagraph>[];
    for (final b in blocks) {
      switch (b.type) {
        case OfficeBlockType.paragraph:
          final size = switch (b.headingLevel) {
            1 => 18.0,
            2 => 15.0,
            3 => 13.5,
            _ => 11.5,
          };
          out.add(DocParagraph(b.bullet ? '・${b.text}' : b.text,
              fontSize: size, bold: b.headingLevel > 0 || b.runs.any((r) => r.bold)));
        case OfficeBlockType.table:
          for (final row in b.rows ?? const <List<String>>[]) {
            out.add(DocParagraph(row.join(' ｜ ')));
          }
        case OfficeBlockType.image:
          break; // 画像は変換に入らない（実行前に予告する）
      }
    }
    return out;
  }
}

class PptxContent implements OfficeContent {
  PptxContent(this.slides);
  final List<PptxSlide> slides;

  @override
  String get plainText =>
      slides.map((s) => [s.title, ...s.lines].join('\n')).join('\n');

  @override
  List<DocParagraph> toParagraphs() {
    final out = <DocParagraph>[];
    for (var i = 0; i < slides.length; i++) {
      final s = slides[i];
      out.add(DocParagraph('― スライド ${i + 1} ―',
          fontSize: 10.5, bold: false));
      if (s.title.isNotEmpty) {
        out.add(DocParagraph(s.title, fontSize: 16, bold: true));
      }
      for (final line in s.lines) {
        out.add(DocParagraph(line));
      }
    }
    return out;
  }
}

class XlsxContent implements OfficeContent {
  XlsxContent(this.sheets);
  final List<XlsxSheet> sheets;

  @override
  String get plainText => sheets
      .map((s) => s.rows.map((r) => r.join(' ')).join('\n'))
      .join('\n');

  @override
  List<DocParagraph> toParagraphs() {
    final out = <DocParagraph>[];
    for (final s in sheets) {
      out.add(DocParagraph(s.name, fontSize: 15, bold: true));
      for (final row in s.rows) {
        out.add(DocParagraph(row.join(' ｜ '), fontSize: 10.5));
      }
    }
    return out;
  }
}

// ---------------- パーサ ----------------

class OfficeParser {
  static const int _maxRows = 1000;
  static const int _maxCols = 100;

  /// kind は 'docx' | 'pptx' | 'xlsx'。読めない場合は FormatException。
  static OfficeContent parse(String kind, List<int> bytes) {
    final Map<String, List<int>> files;
    try {
      final archive = ZipDecoder().decodeBytes(bytes);
      files = {
        for (final f in archive.files)
          if (f.isFile) f.name: f.content as List<int>,
      };
    } catch (_) {
      throw const FormatException('ファイルが読み取れませんでした');
    }
    return switch (kind) {
      'docx' => _parseDocx(files),
      'pptx' => _parsePptx(files),
      'xlsx' => _parseXlsx(files),
      _ => throw const FormatException('対応していない形式です'),
    };
  }

  static XmlDocument _xml(Map<String, List<int>> files, String name) {
    final raw = files[name];
    if (raw == null) throw const FormatException('ファイルが読み取れませんでした');
    return XmlDocument.parse(utf8.decode(raw));
  }

  static T? _firstOrNull<T>(Iterable<T> it) => it.isEmpty ? null : it.first;

  static Iterable<XmlElement> _children(XmlElement e, String local) =>
      e.childElements.where((c) => c.name.local == local);

  static XmlElement? _firstChild(XmlElement e, String local) {
    for (final c in e.childElements) {
      if (c.name.local == local) return c;
    }
    return null;
  }

  static Iterable<XmlElement> _all(XmlNode n, String local) => n
      .descendants
      .whereType<XmlElement>()
      .where((e) => e.name.local == local);

  static String? _attr(XmlElement e, String local) {
    for (final a in e.attributes) {
      if (a.name.local == local) return a.value;
    }
    return null;
  }

  /// 関係（rels）ファイルを読む：Id → Target
  static Map<String, String> _rels(Map<String, List<int>> files, String name) {
    final raw = files[name];
    if (raw == null) return {};
    final doc = XmlDocument.parse(utf8.decode(raw));
    return {
      for (final r in _all(doc, 'Relationship'))
        if (_attr(r, 'Id') != null) _attr(r, 'Id')!: _attr(r, 'Target') ?? '',
    };
  }

  /// base ディレクトリからの相対パスを ZIP 内パスへ解決する
  static String _resolve(String baseDir, String target) {
    if (target.startsWith('/')) return target.substring(1);
    final parts = <String>[];
    for (final seg in '$baseDir/$target'.split('/')) {
      if (seg.isEmpty || seg == '.') continue;
      if (seg == '..') {
        if (parts.isNotEmpty) parts.removeLast();
      } else {
        parts.add(seg);
      }
    }
    return parts.join('/');
  }

  // ---- DOCX ----

  static DocxContent _parseDocx(Map<String, List<int>> files) {
    final doc = _xml(files, 'word/document.xml');
    final rels = _rels(files, 'word/_rels/document.xml.rels');
    final body = _firstOrNull(_all(doc, 'body'));
    if (body == null) throw const FormatException('本文が見つかりませんでした');
    final blocks = <OfficeBlock>[];
    for (final child in body.childElements) {
      if (child.name.local == 'p') {
        blocks.addAll(_docxParagraph(child, files, rels));
      } else if (child.name.local == 'tbl') {
        blocks.add(_docxTable(child));
      }
    }
    return DocxContent(blocks);
  }

  static List<OfficeBlock> _docxParagraph(
      XmlElement p, Map<String, List<int>> files, Map<String, String> rels) {
    var headingLevel = 0;
    var bullet = false;
    final pPr = _firstChild(p, 'pPr');
    if (pPr != null) {
      final style = _firstChild(pPr, 'pStyle');
      final val = style != null ? _attr(style, 'val') ?? '' : '';
      if (val.startsWith('Title') || val == 'タイトル') {
        headingLevel = 1;
      } else if (val.startsWith('Heading') || val.startsWith('見出し')) {
        final n = int.tryParse(val.replaceAll(RegExp(r'\D'), '')) ?? 1;
        headingLevel = n.clamp(1, 3);
      }
      if (_firstChild(pPr, 'numPr') != null) bullet = true;
    }
    final runs = <OfficeRun>[];
    void addRun(XmlElement r) {
      final rPr = _firstChild(r, 'rPr');
      bool flag(String name) {
        final el = rPr != null ? _firstChild(rPr, name) : null;
        if (el == null) return false;
        final v = _attr(el, 'val');
        return v != 'false' && v != '0' && v != 'off';
      }

      final buf = StringBuffer();
      for (final node in r.descendants.whereType<XmlElement>()) {
        if (node.name.local == 't') {
          buf.write(node.innerText);
        } else if (node.name.local == 'tab') {
          buf.write(' ');
        } else if (node.name.local == 'br' || node.name.local == 'cr') {
          buf.write('\n');
        }
      }
      if (buf.isNotEmpty) {
        runs.add(OfficeRun(buf.toString(),
            bold: flag('b'), italic: flag('i')));
      }
    }

    for (final child in p.childElements) {
      if (child.name.local == 'r') {
        addRun(child);
      } else if (child.name.local == 'hyperlink') {
        for (final r in _children(child, 'r')) {
          addRun(r);
        }
      }
    }
    final out = <OfficeBlock>[
      OfficeBlock.paragraph(runs, headingLevel: headingLevel, bullet: bullet),
    ];
    // 埋め込み画像は段落の直後に置く
    for (final blip in _all(p, 'blip')) {
      final id = _attr(blip, 'embed');
      final target = id != null ? rels[id] : null;
      if (target == null) continue;
      final bytes = files[_resolve('word', target)];
      if (bytes != null) out.add(OfficeBlock.image(Uint8List.fromList(bytes)));
    }
    return out;
  }

  static OfficeBlock _docxTable(XmlElement tbl) {
    final rows = <List<String>>[];
    for (final tr in _children(tbl, 'tr')) {
      final row = <String>[];
      for (final tc in _children(tr, 'tc')) {
        final texts = _children(tc, 'p')
            .map((p) => _all(p, 't').map((t) => t.innerText).join())
            .where((s) => s.isNotEmpty);
        row.add(texts.join('\n'));
      }
      rows.add(row);
    }
    return OfficeBlock.table(rows);
  }

  // ---- PPTX ----

  static PptxContent _parsePptx(Map<String, List<int>> files) {
    final names = files.keys
        .where((n) => RegExp(r'^ppt/slides/slide\d+\.xml$').hasMatch(n))
        .toList()
      ..sort((a, b) {
        int num(String s) =>
            int.parse(RegExp(r'(\d+)\.xml$').firstMatch(s)!.group(1)!);
        return num(a).compareTo(num(b));
      });
    if (names.isEmpty) {
      throw const FormatException('スライドが見つかりませんでした');
    }
    final slides = <PptxSlide>[];
    for (final name in names) {
      final base = name.split('/').last; // slideN.xml
      final rels = _rels(files, 'ppt/slides/_rels/$base.rels');
      final doc = _xml(files, name);
      var title = '';
      final lines = <String>[];
      for (final sp in _all(doc, 'sp')) {
        var isTitle = false;
        for (final ph in _all(sp, 'ph')) {
          final type = _attr(ph, 'type');
          if (type == 'title' || type == 'ctrTitle') isTitle = true;
        }
        final paras = _all(sp, 'p')
            .map((p) => _all(p, 't').map((t) => t.innerText).join())
            .where((s) => s.trim().isNotEmpty)
            .toList();
        if (isTitle) {
          if (title.isEmpty && paras.isNotEmpty) title = paras.join('\n');
        } else {
          lines.addAll(paras);
        }
      }
      final images = <Uint8List>[];
      for (final blip in _all(doc, 'blip')) {
        final id = _attr(blip, 'embed');
        final target = id != null ? rels[id] : null;
        if (target == null) continue;
        final bytes = files[_resolve('ppt/slides', target)];
        if (bytes != null) images.add(Uint8List.fromList(bytes));
      }
      slides.add(PptxSlide(title: title, lines: lines, images: images));
    }
    return PptxContent(slides);
  }

  // ---- XLSX ----

  static XlsxContent _parseXlsx(Map<String, List<int>> files) {
    // 共有文字列
    final shared = <String>[];
    if (files.containsKey('xl/sharedStrings.xml')) {
      final doc = _xml(files, 'xl/sharedStrings.xml');
      for (final si in _all(doc, 'si')) {
        shared.add(_all(si, 't').map((t) => t.innerText).join());
      }
    }
    final wb = _xml(files, 'xl/workbook.xml');
    final rels = _rels(files, 'xl/_rels/workbook.xml.rels');
    final sheets = <XlsxSheet>[];
    for (final sheet in _all(wb, 'sheet')) {
      final sheetName = _attr(sheet, 'name') ?? 'シート';
      final rid = _attr(sheet, 'id');
      final target = rid != null ? rels[rid] : null;
      if (target == null) continue;
      final path = _resolve('xl', target);
      if (!files.containsKey(path)) continue;
      sheets.add(_xlsxSheet(sheetName, _xml(files, path), shared));
    }
    if (sheets.isEmpty) {
      throw const FormatException('シートが見つかりませんでした');
    }
    return XlsxContent(sheets);
  }

  static XlsxSheet _xlsxSheet(
      String name, XmlDocument doc, List<String> shared) {
    var truncated = false;
    final rows = <List<String>>[];
    final data = _firstOrNull(_all(doc, 'sheetData'));
    if (data == null) return XlsxSheet(name: name, rows: rows);
    for (final row in _children(data, 'row')) {
      if (rows.length >= _maxRows) {
        truncated = true;
        break;
      }
      final cells = <String>[];
      for (final c in _children(row, 'c')) {
        // 列位置は参照（A1形式）から決め、空セルは空文字で埋める
        final ref = _attr(c, 'r') ?? '';
        final letters = RegExp(r'^[A-Z]+').firstMatch(ref)?.group(0) ?? '';
        var col = 0;
        for (final ch in letters.codeUnits) {
          col = col * 26 + (ch - 64);
        }
        if (col > _maxCols) {
          truncated = true;
          continue;
        }
        final idx = col > 0 ? col - 1 : cells.length;
        while (cells.length < idx) {
          cells.add('');
        }
        final t = _attr(c, 't');
        String value;
        if (t == 's') {
          final v = _firstChild(c, 'v')?.innerText ?? '';
          final i = int.tryParse(v) ?? -1;
          value = (i >= 0 && i < shared.length) ? shared[i] : '';
        } else if (t == 'inlineStr') {
          final isEl = _firstChild(c, 'is');
          value = isEl == null
              ? ''
              : _all(isEl, 't').map((e) => e.innerText).join();
        } else {
          value = _firstChild(c, 'v')?.innerText ?? '';
        }
        if (cells.length == idx) {
          cells.add(value);
        } else if (idx < cells.length) {
          cells[idx] = value;
        }
      }
      rows.add(cells);
    }
    return XlsxSheet(name: name, rows: rows, truncated: truncated);
  }
}

/// Office → PDF の簡易変換（v1.7.0）。
/// テキスト主体で組み直す。画像・図形・元のレイアウトは入らない
/// （呼び出し側で実行前に予告すること）。
class OfficeConverter {
  static Future<List<int>> toPdf(String kind, List<int> bytes) async {
    final content = OfficeParser.parse(kind, bytes);
    final paras = content.toParagraphs();
    if (paras.every((p) => p.text.trim().isEmpty)) {
      throw const FormatException('テキストが取り出せませんでした');
    }
    return TextPdfRenderer.renderToPdf(paras);
  }
}
