// 厳しめレビュー（v1.7.1）で見つけた、PDFの中身が壊れる・消える不具合の回帰テスト
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf;

/// 縦・横・縦・縦の4ページ。各ページにフォーム、目次、注釈が付く
Future<List<int>> richPdf({String? password, bool compress = true}) async {
  final doc = sf.PdfDocument();
  if (!compress) doc.compressionLevel = sf.PdfCompressionLevel.none;
  doc.pageSettings.margins.all = 0;
  for (var i = 0; i < 4; i++) {
    doc.pageSettings.orientation = i == 1
        ? sf.PdfPageOrientation.landscape
        : sf.PdfPageOrientation.portrait;
    doc.pageSettings.size = const ui.Size(595, 842);
    final page = doc.pages.add();
    page.graphics.drawString('PAGE${i + 1} BODY',
        sf.PdfStandardFont(sf.PdfFontFamily.helvetica, 20),
        bounds: const ui.Rect.fromLTWH(20, 20, 300, 40));
    doc.form.fields.add(sf.PdfTextBoxField(
        page, 'field${i + 1}', const ui.Rect.fromLTWH(20, 100, 200, 24),
        text: 'VALUE${i + 1}'));
    page.annotations.add(sf.PdfRectangleAnnotation(
        const ui.Rect.fromLTWH(20, 200, 50, 50), 'ann${i + 1}',
        color: sf.PdfColor(255, 0, 0), setAppearance: true));
    doc.bookmarks.add('BM${i + 1}').destination = sf.PdfDestination(page);
  }
  if (password != null) {
    doc.security.userPassword = password;
    doc.security.ownerPassword = password;
  }
  final out = await doc.save();
  doc.dispose();
  return out;
}

Future<List<String>> pageNames(List<int> bytes, {String? password}) async {
  final texts = await PdfOps.extractTexts(bytes, password: password);
  return [
    for (var i = 0; i < texts.length; i++)
      RegExp(r'PAGE\d').firstMatch(texts[i]!)?.group(0) ?? '-'
  ];
}

Future<List<String>> formValues(List<int> bytes, {String? password}) async => [
      for (final f in await PdfOps.formFields(bytes, password: password))
        f.value
    ];

/// 圧縮を解いた全ストリームも含めて、文字列がファイルに残っているか
Future<bool> containsText(List<int> bytes, String needle,
    {String? password}) async {
  if (latin1.decode(bytes).contains(needle)) return true;
  final raw = latin1.decode(bytes);
  for (final m in RegExp(r'stream\r?\n').allMatches(raw)) {
    final end = raw.indexOf('endstream', m.end);
    if (end < 0) continue;
    try {
      final data = zlib.decode(bytes.sublist(m.end, end));
      if (latin1.decode(data).contains(needle)) return true;
    } catch (_) {}
  }
  return false;
}

Uint8List jpeg(int w, int h) =>
    img.encodeJpg(img.fill(img.Image(width: w, height: h),
        color: img.ColorRgb8(0, 120, 200)));

Uint8List png(int w, int h) =>
    img.encodePng(img.fill(img.Image(width: w, height: h),
        color: img.ColorRgb8(200, 0, 0)));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final pw in [null, 'secret']) {
    final label = pw == null ? '' : '（パスワード付き）';

    test('並べ替え：向き・フォーム・目次・注釈が残る$label', () async {
      final out = await PdfOps.reorderPages(
          await richPdf(password: pw), [1, 0, 3, 2],
          password: pw);
      if (pw != null) expect(await PdfOps.needsPassword(out), isTrue);
      expect(await pageNames(out, password: pw),
          ['PAGE2', 'PAGE1', 'PAGE4', 'PAGE3']);
      final sizes = await PdfOps.pageSizes(out, password: pw);
      expect(sizes[0].width, greaterThan(sizes[0].height));
      expect(sizes[1].width, lessThan(sizes[1].height));
      expect((await formValues(out, password: pw)).toSet(),
          {'VALUE1', 'VALUE2', 'VALUE3', 'VALUE4'});
      final info = await PdfOps.info(out, password: pw);
      expect({for (final o in info.outline) o.title: o.page},
          {'BM1': 1, 'BM2': 0, 'BM3': 3, 'BM4': 2});
      final doc = sf.PdfDocument(inputBytes: out, password: pw);
      expect([for (var i = 0; i < 4; i++) doc.pages[i].annotations.count],
          everyElement(greaterThanOrEqualTo(1)));
      doc.dispose();
    });

    test('削除：残りはそのまま、消したページの中身はファイルに残らない$label',
        () async {
      final out = await PdfOps.deletePages(
          await richPdf(password: pw), {3},
          password: pw);
      if (pw != null) expect(await PdfOps.needsPassword(out), isTrue);
      expect(await pageNames(out, password: pw), ['PAGE1', 'PAGE2', 'PAGE3']);
      expect((await formValues(out, password: pw)).toSet(),
          {'VALUE1', 'VALUE2', 'VALUE3'});
      if (pw == null) {
        expect(await containsText(out, 'PAGE4'), isFalse);
        expect(await containsText(out, 'VALUE4'), isFalse);
      }
    });

    test('抜き出し：選んだページだけが入り、他は残らない$label', () async {
      final out = await PdfOps.extractPages(
          await richPdf(password: pw), [1, 2],
          password: pw);
      if (pw != null) expect(await PdfOps.needsPassword(out), isTrue);
      expect(await pageNames(out, password: pw), ['PAGE2', 'PAGE3']);
      final sizes = await PdfOps.pageSizes(out, password: pw);
      expect(sizes[0].width, greaterThan(sizes[0].height));
      expect((await formValues(out, password: pw)).toSet(),
          {'VALUE2', 'VALUE3'});
      if (pw == null) {
        for (final leak in ['PAGE1', 'VALUE1', 'PAGE4', 'VALUE4']) {
          expect(await containsText(out, leak), isFalse, reason: leak);
        }
      }
    });

    test('挿入：空白・画像・別PDFが狙った位置に入り、元は変わらない$label',
        () async {
      final src = await richPdf(password: pw);
      final blank =
          await PdfOps.insertBlankPages(src, 2, count: 2, password: pw);
      expect(await pageNames(blank, password: pw),
          ['PAGE1', 'PAGE2', '-', '-', 'PAGE3', 'PAGE4']);
      final blankSizes = await PdfOps.pageSizes(blank, password: pw);
      // 直前のページ（横向き）に合わせる
      expect(blankSizes[2], blankSizes[1]);
      expect(await formValues(blank, password: pw), hasLength(4));
      if (pw != null) expect(await PdfOps.needsPassword(blank), isTrue);

      final image = await PdfOps.insertImagePages(
          src, [png(40, 20), jpeg(20, 40)], 4,
          password: pw);
      expect(await pageNames(image, password: pw),
          ['PAGE1', 'PAGE2', 'PAGE3', 'PAGE4', '-', '-']);

      final other = await PdfOps.insertPdfPages(src, await richPdf(), 0,
          password: pw);
      expect(await pageNames(other, password: pw), [
        for (var k = 0; k < 2; k++) ...['PAGE1', 'PAGE2', 'PAGE3', 'PAGE4']
      ]);
      // 差し込んだ側の記入内容も、絵として残る
      final texts = await PdfOps.extractTexts(other, password: pw);
      expect(texts[0], contains('VALUE1'));
      final sizes = await PdfOps.pageSizes(other, password: pw);
      expect(sizes[1].width, greaterThan(sizes[1].height));
    });
  }

  test('結合：横向きも回転ページも向きが保たれる', () async {
    final rotated = await PdfOps.rotatePage(await richPdf(), 0);
    final out = await PdfOps.merge([await richPdf(), rotated]);
    expect(await pageNames(out), hasLength(8));
    final sizes = await PdfOps.pageSizes(out);
    expect([for (final s in sizes) s.width > s.height],
        [false, true, false, false, true, true, false, false]);
  });

  test('画像→PDF：横長は横向き、写真の向き（EXIF）も反映する', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final tagged = img.Image(width: 40, height: 20);
    tagged.exif.imageIfd.orientation = 6; // 右へ90°回して見る写真
    final files = [
      File('${dir.path}/a.jpg')..writeAsBytesSync(jpeg(40, 20)),
      File('${dir.path}/b.png')..writeAsBytesSync(png(20, 40)),
      File('${dir.path}/c.jpg')..writeAsBytesSync(img.encodeJpg(tagged)),
    ];
    final sizes = await PdfOps.pageSizes(await PdfOps.imagesToPdf(files));
    expect(sizes, const [ui.Size(40, 20), ui.Size(20, 40), ui.Size(20, 40)]);
  });

  test('しっかり圧縮の土台：元のページサイズとパスワードを保つ', () async {
    final out = await PdfOps.imagesBytesToPdf([jpeg(1684, 1190)],
        pageSizes: const [ui.Size(842, 595)], password: 'pw');
    expect(await PdfOps.needsPassword(out), isTrue);
    expect(await PdfOps.pageSizes(out, password: 'pw'),
        const [ui.Size(842, 595)]);
  });

  test('そのまま圧縮：無圧縮のPDFは実際に小さくなり、文字も残る', () async {
    for (final pw in [null, 'pw']) {
      final doc = sf.PdfDocument();
      doc.compressionLevel = sf.PdfCompressionLevel.none;
      final font = sf.PdfStandardFont(sf.PdfFontFamily.helvetica, 10);
      final page = doc.pages.add();
      for (var i = 0; i < 300; i++) {
        page.graphics.drawString('LINE $i repeated text repeated text', font,
            bounds: ui.Rect.fromLTWH(0, (i % 60) * 12, 400, 12));
      }
      if (pw != null) doc.security.userPassword = pw;
      final src = await doc.save();
      doc.dispose();
      final out = await PdfOps.compressStreams(src, password: pw);
      expect(out.length, lessThan(src.length ~/ 2));
      expect((await PdfOps.extractTexts(out, password: pw))[0],
          contains('LINE 299'));
    }
  });

  test('権限の制限：開く用のパスワードでは所有者になれない', () async {
    final src = await richPdf();
    final out = await PdfOps.setPassword(src,
        newPassword: 'pw', permissions: [sf.PdfPermissionsFlags.print]);
    final doc = sf.PdfDocument(inputBytes: out, password: 'pw');
    // 所有者用が同じ値なら、ここに 'pw' が入る
    expect(doc.security.ownerPassword, isNot('pw'));
    doc.dispose();
    expect(await PdfOps.readPermissions(out, password: 'pw'),
        [sf.PdfPermissionsFlags.print]);
    // アプリの中では、開く用のパスワードで変更も解除もできる
    final changed = await PdfOps.setPassword(out,
        currentPassword: 'pw', newPassword: 'new');
    expect(await PdfOps.checkPassword(changed, 'pw'), isFalse);
    expect(await PdfOps.checkPassword(changed, 'new'), isTrue);
    final removed = await PdfOps.removePassword(changed, password: 'new');
    expect(await PdfOps.needsPassword(removed), isFalse);
    expect(await pageNames(removed), ['PAGE1', 'PAGE2', 'PAGE3', 'PAGE4']);
    expect(await formValues(removed), hasLength(4));
  });

  test('パスワードを付けた後、暗号化前の中身がファイルに残らない', () async {
    final src = await richPdf(compress: false);
    expect(await containsText(src, 'PAGE1'), isTrue);
    final out = await PdfOps.setPassword(src, newPassword: 'pw');
    expect(await containsText(out, 'PAGE1'), isFalse);
    expect(await containsText(out, 'VALUE1'), isFalse);
  });

  test('壊れたファイルにパスワードを求めない', () async {
    expect(await PdfOps.needsPassword(utf8.encode('これはPDFではない')), isFalse);
    final src = await richPdf();
    expect(await PdfOps.needsPassword(src.sublist(0, 200)), isFalse);
    expect(await PdfOps.needsPassword(await richPdf(password: 'x')), isTrue);
  });

  test('回転したページでも、注釈は見えている位置に付く', () async {
    var bytes = await PdfOps.rotatePage(await richPdf(), 0);
    bytes = await PdfOps.applyStandardAnnotations(bytes, [
      Annotation(
          id: 'h',
          page: 0,
          kind: AnnKind.highlight,
          rect: const [0.1, 0.2, 0.3, 0.05]),
    ]);
    final doc = sf.PdfDocument(inputBytes: bytes);
    final a = doc.pages[0].annotations;
    final bounds = a[a.count - 1].bounds;
    // 見た目 842x595 の (84.2, 119, 252.6, 29.75) → 用紙 595x842
    expect(bounds.left, closeTo(119, 1));
    expect(bounds.top, closeTo(842 - 84.2 - 252.6, 1));
    expect(bounds.width, closeTo(29.75, 1));
    expect(bounds.height, closeTo(252.6, 1));
    doc.dispose();
  });

  test('Word変換：制御文字が混ざっても正しいXMLになる', () {
    final docx = DocxBuilder.build({0: 'A\u0000B\u000CC\u001FD\tE'});
    final xml = utf8.decode(ZipDecoder()
        .decodeBytes(docx)
        .findFile('word/document.xml')!
        .content as List<int>);
    expect(xml, contains('ABCD\tE'));
  });
}
