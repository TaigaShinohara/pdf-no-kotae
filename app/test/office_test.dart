import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/office.dart';
import 'package:pdf_no_kotae/office_viewer.dart';

/// v1.7.0：Office 簡易ビューアのテスト。
/// 最小フィクスチャ（ZIP＋XML）をメモリ上で組み立ててパーサを通し、
/// ビューアの表示とスライド遷移、PDF 変換の入口までを守る。

List<int> zipOf(Map<String, List<int>> files) {
  final archive = Archive();
  files.forEach((name, bytes) {
    archive.addFile(ArchiveFile(name, bytes.length, bytes));
  });
  return ZipEncoder().encode(archive)!;
}

List<int> str(String s) => utf8.encode(s);

/// 1x1 PNG
final pngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');

List<int> docxFixture() {
  final documentXml = '''
<?xml version="1.0"?>
<w:document xmlns:w="http://schemas.openxmlformats.org/wordprocessingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<w:body>
<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>見出しテスト</w:t></w:r></w:p>
<w:p><w:r><w:t>通常の文。</w:t></w:r><w:r><w:rPr><w:b/></w:rPr><w:t>太字の部分</w:t></w:r></w:p>
<w:p><w:pPr><w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr></w:pPr><w:r><w:t>箇条書き項目</w:t></w:r></w:p>
<w:tbl>
<w:tr><w:tc><w:p><w:r><w:t>名前</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>値</w:t></w:r></w:p></w:tc></w:tr>
<w:tr><w:tc><w:p><w:r><w:t>りんご</w:t></w:r></w:p></w:tc><w:tc><w:p><w:r><w:t>100</w:t></w:r></w:p></w:tc></w:tr>
</w:tbl>
<w:p><w:r><w:drawing><wp:inline xmlns:wp="http://schemas.openxmlformats.org/drawingml/2006/wordprocessingDrawing"><a:graphic xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main"><a:graphicData><pic:pic xmlns:pic="http://schemas.openxmlformats.org/drawingml/2006/picture"><pic:blipFill><a:blip r:embed="rId5"/></pic:blipFill></pic:pic></a:graphicData></a:graphic></wp:inline></w:drawing></w:r></w:p>
</w:body>
</w:document>
''';
  final rels = '''
<?xml version="1.0"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId5" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="media/image1.png"/>
</Relationships>
''';
  return zipOf({
    'word/document.xml': str(documentXml),
    'word/_rels/document.xml.rels': str(rels),
    'word/media/image1.png': pngBytes,
  });
}

String slideXml(String title, List<String> lines, {bool withImage = false}) {
  final bodyParas = lines
      .map((l) =>
          '<a:p><a:r><a:t>$l</a:t></a:r></a:p>')
      .join();
  final pic = withImage
      ? '<p:pic><p:blipFill><a:blip r:embed="rId2"/></p:blipFill></p:pic>'
      : '';
  return '''
<?xml version="1.0"?>
<p:sld xmlns:p="http://schemas.openxmlformats.org/presentationml/2006/main" xmlns:a="http://schemas.openxmlformats.org/drawingml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<p:cSld><p:spTree>
<p:sp><p:nvSpPr><p:nvPr><p:ph type="title"/></p:nvPr></p:nvSpPr><p:txBody><a:p><a:r><a:t>$title</a:t></a:r></a:p></p:txBody></p:sp>
<p:sp><p:nvSpPr><p:nvPr><p:ph type="body"/></p:nvPr></p:nvSpPr><p:txBody>$bodyParas</p:txBody></p:sp>
$pic
</p:spTree></p:cSld>
</p:sld>
''';
}

List<int> pptxFixture() {
  final rels1 = '''
<?xml version="1.0"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/image" Target="../media/image1.png"/>
</Relationships>
''';
  return zipOf({
    'ppt/slides/slide1.xml': str(slideXml('一枚目の題', ['要点その一', '要点その二'], withImage: true)),
    'ppt/slides/_rels/slide1.xml.rels': str(rels1),
    'ppt/slides/slide2.xml': str(slideXml('二枚目の題', ['まとめ'])),
    'ppt/media/image1.png': pngBytes,
  });
}

List<int> xlsxFixture() {
  final workbook = '''
<?xml version="1.0"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
<sheets>
<sheet name="売上" sheetId="1" r:id="rId1"/>
<sheet name="メモ" sheetId="2" r:id="rId2"/>
</sheets>
</workbook>
''';
  final rels = '''
<?xml version="1.0"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet1.xml"/>
<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet2.xml"/>
</Relationships>
''';
  final shared = '''
<?xml version="1.0"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" count="3" uniqueCount="3">
<si><t>品目</t></si><si><t>数量</t></si><si><t>りんご</t></si>
</sst>
''';
  final sheet1 = '''
<?xml version="1.0"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<sheetData>
<row r="1"><c r="A1" t="s"><v>0</v></c><c r="B1" t="s"><v>1</v></c></row>
<row r="2"><c r="A2" t="s"><v>2</v></c><c r="B2"><v>5</v></c></row>
</sheetData>
</worksheet>
''';
  final sheet2 = '''
<?xml version="1.0"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
<sheetData>
<row r="1"><c r="A1" t="inlineStr"><is><t>覚え書き</t></is></c></row>
</sheetData>
</worksheet>
''';
  return zipOf({
    'xl/workbook.xml': str(workbook),
    'xl/_rels/workbook.xml.rels': str(rels),
    'xl/sharedStrings.xml': str(shared),
    'xl/worksheets/sheet1.xml': str(sheet1),
    'xl/worksheets/sheet2.xml': str(sheet2),
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('形式の判定', () {
    test('拡張子から docx/pptx/xlsx と旧形式を見分ける', () {
      expect(officeKindOfFileName('報告.docx'), 'docx');
      expect(officeKindOfFileName('資料.PPTX'), 'pptx');
      expect(officeKindOfFileName('表.xlsx'), 'xlsx');
      expect(officeKindOfFileName('古い.doc'), 'legacy');
      expect(officeKindOfFileName('古い.xls'), 'legacy');
      expect(officeKindOfFileName('文書.pdf'), isNull);
      expect(officeKindOfFileName('写真.png'), isNull);
    });

    test('PdfDoc の kind は JSON を往復し、旧データは pdf になる', () {
      final doc = PdfDoc(
          id: 'a', title: 't', fileName: 'a.docx', kind: 'docx');
      final back = PdfDoc.fromJson(doc.toJson());
      expect(back.kind, 'docx');
      expect(back.isOffice, isTrue);
      final legacy = PdfDoc.fromJson(
          {'id': 'b', 'title': 't', 'fileName': 'b.pdf'});
      expect(legacy.kind, 'pdf');
      expect(legacy.isOffice, isFalse);
    });
  });

  group('DOCX パーサ', () {
    test('見出し・太字・箇条書き・表・画像を取り出す', () {
      final content = OfficeParser.parse('docx', docxFixture());
      expect(content, isA<DocxContent>());
      final blocks = (content as DocxContent).blocks;
      final heading = blocks.firstWhere((b) => b.headingLevel == 1);
      expect(heading.text, '見出しテスト');
      final para = blocks.firstWhere((b) => b.text.contains('通常の文'));
      expect(para.runs.any((r) => r.bold && r.text == '太字の部分'), isTrue);
      final bullet = blocks.firstWhere((b) => b.bullet);
      expect(bullet.text, '箇条書き項目');
      final table =
          blocks.firstWhere((b) => b.type == OfficeBlockType.table);
      expect(table.rows, [
        ['名前', '値'],
        ['りんご', '100'],
      ]);
      final image =
          blocks.firstWhere((b) => b.type == OfficeBlockType.image);
      expect(image.imageBytes, isNotNull);
      expect(content.plainText, contains('見出しテスト'));
    });
  });

  group('PPTX パーサ', () {
    test('スライド順・タイトル・本文・画像を取り出す', () {
      final content = OfficeParser.parse('pptx', pptxFixture());
      expect(content, isA<PptxContent>());
      final slides = (content as PptxContent).slides;
      expect(slides.length, 2);
      expect(slides[0].title, '一枚目の題');
      expect(slides[0].lines, ['要点その一', '要点その二']);
      expect(slides[0].images.length, 1);
      expect(slides[1].title, '二枚目の題');
      expect(slides[1].lines, ['まとめ']);
    });
  });

  group('XLSX パーサ', () {
    test('シート・共有文字列・数値・インライン文字列を取り出す', () {
      final content = OfficeParser.parse('xlsx', xlsxFixture());
      expect(content, isA<XlsxContent>());
      final sheets = (content as XlsxContent).sheets;
      expect(sheets.length, 2);
      expect(sheets[0].name, '売上');
      expect(sheets[0].rows, [
        ['品目', '数量'],
        ['りんご', '5'],
      ]);
      expect(sheets[1].name, 'メモ');
      expect(sheets[1].rows, [
        ['覚え書き'],
      ]);
    });
  });

  group('PDF 変換', () {
    test('3形式とも PDF バイト列になる', () async {
      for (final (kind, bytes) in [
        ('docx', docxFixture()),
        ('pptx', pptxFixture()),
        ('xlsx', xlsxFixture()),
      ]) {
        final pdf = await OfficeConverter.toPdf(kind, bytes);
        expect(String.fromCharCodes(pdf.take(4)), '%PDF', reason: kind);
      }
    });

    test('壊れたファイルは FormatException', () {
      expect(() => OfficeParser.parse('docx', [1, 2, 3]),
          throwsFormatException);
    });
  });

  group('ビューア', () {
    late Directory tmp;
    late LibraryStore store;

    // 実IOは runAsync の1ブロックにまとめる（分割すると進まない環境がある）
    Future<PdfDoc> register(
        WidgetTester tester, String kind, List<int> bytes) async {
      late PdfDoc doc;
      await tester.runAsync(() async {
        tmp = await Directory.systemTemp.createTemp();
        await Directory('${tmp.path}/files').create(recursive: true);
        store = LibraryStore.withBase(tmp);
        final src = File('${tmp.path}/fixture.$kind');
        await src.writeAsBytes(bytes);
        doc = await store.importOfficeFile(src, kind: kind);
      });
      return doc;
    }

    /// ビューアの読み込み（実IO）が終わって目当ての文言が出るまで待つ
    Future<void> pumpUntilFound(WidgetTester tester, String needle) async {
      for (var i = 0; i < 30; i++) {
        await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 100)));
        await tester.pump();
        if (find
            .textContaining(needle, findRichText: true)
            .evaluate()
            .isNotEmpty) {
          return;
        }
      }
    }

    testWidgets('DOCX：簡易表示の注意と本文が見える', (tester) async {
      final doc = await register(tester, 'docx', docxFixture());
      await tester.pumpWidget(MaterialApp(
        home: OfficeViewerScreen(store: store, doc: doc),
      ));
      await pumpUntilFound(tester, '見出しテスト');
      expect(find.textContaining('簡易表示です'), findsOneWidget);
      expect(
          find.textContaining('見出しテスト', findRichText: true), findsOneWidget);
      expect(
          find.textContaining('太字の部分', findRichText: true), findsOneWidget);
      expect(find.textContaining('りんご', findRichText: true), findsWidgets);
    });

    testWidgets('DOCX：端末の文字の大きさに合わせる', (tester) async {
      final doc = await register(tester, 'docx', docxFixture());
      await tester.pumpWidget(MaterialApp(
        home: MediaQuery(
          data: const MediaQueryData(textScaler: TextScaler.linear(2)),
          child: OfficeViewerScreen(store: store, doc: doc),
        ),
      ));
      await pumpUntilFound(tester, '太字の部分');
      final text = tester.widget<RichText>(
          find.textContaining('太字の部分', findRichText: true));
      expect(text.textScaler.scale(10), 20);
    });

    testWidgets('PPTX：次ボタンで2枚目へ進む', (tester) async {
      final doc = await register(tester, 'pptx', pptxFixture());
      await tester.pumpWidget(MaterialApp(
        home: OfficeViewerScreen(store: store, doc: doc),
      ));
      await pumpUntilFound(tester, '一枚目の題');
      expect(find.textContaining('一枚目の題', findRichText: true),
          findsOneWidget);
      expect(find.text('1 / 2'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.chevron_right));
      await tester.pump();
      expect(find.textContaining('二枚目の題', findRichText: true),
          findsOneWidget);
      expect(find.text('2 / 2'), findsOneWidget);
      expect(doc.lastPage, 1);
    });
  });
}
