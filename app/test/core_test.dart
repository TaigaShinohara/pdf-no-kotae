import 'dart:convert';
import 'dart:ui';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/doc_convert.dart';
import 'package:pdf_no_kotae/page_ops.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

Future<List<int>> makePdf(List<String> pageTexts) async {
  final doc = PdfDocument();
  for (final t in pageTexts) {
    final page = doc.pages.add();
    page.graphics.drawString(
        t, PdfStandardFont(PdfFontFamily.helvetica, 14),
        bounds: const Rect.fromLTWH(10, 10, 500, 100));
  }
  final out = await doc.save();
  doc.dispose();
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('モデル', () {
    test('PdfDoc の JSON 往復', () {
      final doc = PdfDoc(
        id: 'a1',
        title: '契約書',
        fileName: 'a1.pdf',
        pageCount: 10,
        lastPage: 3,
        favorite: true,
        folder: '仕事',
        bookmarks: [0, 5],
        annotations: [
          Annotation(
              id: 'n1',
              page: 2,
              kind: AnnKind.highlight,
              rect: [0.1, 0.2, 0.3, 0.05]),
          Annotation(
              id: 'n2',
              page: 1,
              kind: AnnKind.note,
              rect: [0.5, 0.5, 0, 0],
              text: 'ここ確認'),
        ],
      );
      final back = PdfDoc.fromJson(doc.toJson());
      expect(back.title, '契約書');
      expect(back.pageCount, 10);
      expect(back.lastPage, 3);
      expect(back.favorite, isTrue);
      expect(back.folder, '仕事');
      expect(back.bookmarks, [0, 5]);
      expect(back.annotations.length, 2);
      expect(back.annotations[1].text, 'ここ確認');
      expect(back.progress, closeTo(0.4, 0.001));
    });

    test('ジョブ結果（UX-02）の JSON 往復', () {
      final doc = PdfDoc(
        id: 'j1',
        title: '結果つき',
        fileName: 'j1.pdf',
        lastJobNote: 'OCRできませんでした。別のPDFで試してください。',
        lastJobFailed: true,
      );
      final back = PdfDoc.fromJson(doc.toJson());
      expect(back.lastJobNote, 'OCRできませんでした。別のPDFで試してください。');
      expect(back.lastJobFailed, isTrue);

      final plain = PdfDoc(id: 'j2', title: '通常', fileName: 'j2.pdf');
      final back2 = PdfDoc.fromJson(plain.toJson());
      expect(back2.lastJobNote, isNull);
      expect(back2.lastJobFailed, isFalse);
    });

    test('変換の成果物（UX-06）の JSON 往復', () {
      final doc = PdfDoc(
        id: 'j3',
        title: '変換済み',
        fileName: 'j3.pdf',
        lastJobNote: '変換が終わりました：テキストファイルを作りました',
        lastJobOutputs: ['/data/exports/a.txt', '/data/exports/b.txt'],
      );
      final back = PdfDoc.fromJson(doc.toJson());
      expect(back.lastJobOutputs,
          ['/data/exports/a.txt', '/data/exports/b.txt']);

      final plain = PdfDoc(id: 'j4', title: '通常', fileName: 'j4.pdf');
      expect(PdfDoc.fromJson(plain.toJson()).lastJobOutputs, isEmpty);
      // 旧バージョンの JSON（キーなし）でも壊れない
      final legacy = PdfDoc.fromJson(
          {'id': 'j5', 'title': '旧', 'fileName': 'j5.pdf'});
      expect(legacy.lastJobOutputs, isEmpty);
    });

    test('検索はページとスニペットを返す', () {
      final texts = {
        0: 'これは契約書です。金額は12,000円です。',
        1: '次のページ。金額の確認をしてください。',
        2: '関係ないページ',
      };
      final hits = searchInTexts(texts, '金額');
      expect(hits.length, 2);
      expect(hits.map((h) => h.page), [0, 1]);
      expect(searchInTexts(texts, '存在しない語'), isEmpty);
      expect(searchInTexts(texts, '  '), isEmpty);
    });
  });

  group('ページ操作の実行前確認（UX-01）', () {
    test('注釈がある時だけ「注釈は消えます」が出る', () {
      final withAnn = pageOpConfirmMessage(
        actionDescription: '選択したページを右へ90°回します。',
        annotationCount: 3,
      );
      expect(withAnn, contains('注釈（3件）はすべて消えます'));

      final noAnn = pageOpConfirmMessage(
        actionDescription: '選択したページを右へ90°回します。',
        annotationCount: 0,
      );
      expect(noAnn, isNot(contains('注釈')));
      expect(noAnn, isNot(contains('取り消せません')));
    });

    test('取り消し不能な操作はその旨が出る', () {
      final msg = pageOpConfirmMessage(
        actionDescription: '選択した1ページを消します。',
        annotationCount: 0,
        irreversible: true,
      );
      expect(msg, contains('取り消せません'));
    });
  });

  group('ジョブ結果の保持（UX-02）', () {
    test('finish で結果が保持され、実行中ジョブから外れる', () {
      final jobs = JobManager();
      final job = jobs.start('doc1', JobKind.ocr, 'OCR中');
      expect(jobs.jobForDoc('doc1'), job);
      jobs.finish(job, failed: true, note: 'OCRできませんでした');
      expect(job.running, isFalse);
      expect(job.failed, isTrue);
      expect(job.resultNote, 'OCRできませんでした');
      expect(jobs.jobForDoc('doc1'), isNull);
    });
  });

  group('PdfOps', () {
    test('ページ数とテキスト抽出', () async {
      final bytes = await makePdf(['Hello contract', 'Second page text']);
      final info = await PdfOps.info(bytes);
      expect(info.pageCount, 2);
      final texts = await PdfOps.extractTexts(bytes);
      expect(texts[0], contains('Hello contract'));
      expect(texts[1], contains('Second page'));
    });

    test('回転・削除・抜き出し・結合', () async {
      final bytes = await makePdf(['p1', 'p2', 'p3']);
      final deleted = await PdfOps.deletePages(bytes, {1});
      expect((await PdfOps.info(deleted)).pageCount, 2);

      final extracted = await PdfOps.extractPages(bytes, [0, 2]);
      expect((await PdfOps.info(extracted)).pageCount, 2);

      final merged = await PdfOps.merge([bytes, bytes]);
      expect((await PdfOps.info(merged)).pageCount, 6);

      final rotated = await PdfOps.rotatePage(bytes, 0);
      expect((await PdfOps.info(rotated)).pageCount, 3);
    });

    test('注釈の焼き込みで壊れない', () async {
      final bytes = await makePdf(['bake me']);
      final baked = await PdfOps.bakeAnnotations(bytes, [
        Annotation(
            id: 'a',
            page: 0,
            kind: AnnKind.highlight,
            rect: [0.1, 0.1, 0.5, 0.05]),
        Annotation(
            id: 'b',
            page: 0,
            kind: AnnKind.stroke,
            rect: [0, 0, 0, 0],
            points: [0.1, 0.1, 0.2, 0.2, 0.3, 0.15]),
      ]);
      expect((await PdfOps.info(baked)).pageCount, 1);
    });

    test('パスワード付きPDFの検出と確認', () async {
      final doc = PdfDocument();
      doc.security.userPassword = 'secret123';
      doc.pages.add().graphics.drawString(
          'locked', PdfStandardFont(PdfFontFamily.helvetica, 12));
      final bytes = await doc.save();
      doc.dispose();
      expect(await PdfOps.needsPassword(bytes), isTrue);
      expect(await PdfOps.checkPassword(bytes, 'wrong'), isFalse);
      expect(await PdfOps.checkPassword(bytes, 'secret123'), isTrue);
      final texts = await PdfOps.extractTexts(bytes, password: 'secret123');
      expect(texts[0], contains('locked'));
    });

    test('空ドキュメントでも落ちない（C-5）', () async {
      // Syncfusion は空ドキュメントを1ページに正規化する。
      // ここでの確認は「例外で落ちずに情報が取れること」。
      final doc = PdfDocument();
      final bytes = await doc.save();
      doc.dispose();
      final info = await PdfOps.info(bytes);
      expect(info.pageCount, greaterThanOrEqualTo(0));
      final texts = await PdfOps.extractTexts(bytes);
      expect(texts.values.every((t) => t.trim().isEmpty), isTrue);
    });

    test('フォーム入力', () async {
      final doc = PdfDocument();
      final page = doc.pages.add();
      final field = PdfTextBoxField(
          page, 'name', const Rect.fromLTWH(10, 10, 200, 20),
          text: '');
      doc.form.fields.add(field);
      final bytes = await doc.save();
      doc.dispose();

      final fields = await PdfOps.formFields(bytes);
      expect(fields.any((f) => f.name == 'name' && f.isText), isTrue);
      final filled = await PdfOps.fillForm(bytes, {'name': 'Yamada'});
      final after = await PdfOps.formFields(filled);
      expect(after.firstWhere((f) => f.name == 'name').value, 'Yamada');
    });

    test('画像→PDF', () async {
      // 1x1 PNG
      final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');
      final tmp = await Directory.systemTemp.createTemp();
      final img = File('${tmp.path}/a.png');
      await img.writeAsBytes(png);
      final pdf = await PdfOps.imagesToPdf([img]);
      expect((await PdfOps.info(pdf)).pageCount, 1);
    });
  });

  group('標準注釈（A-1）', () {
    test('ハイライト・下線・メモが標準注釈として保存され、メモ本文の日本語が残る',
        () async {
      final bytes = await makePdf(['annotate me']);
      final out = await PdfOps.applyStandardAnnotations(bytes, [
        Annotation(
            id: 'h',
            page: 0,
            kind: AnnKind.highlight,
            rect: [0.05, 0.05, 0.4, 0.03]),
        Annotation(
            id: 'u',
            page: 0,
            kind: AnnKind.underline,
            rect: [0.05, 0.12, 0.4, 0.03]),
        Annotation(
            id: 'n',
            page: 0,
            kind: AnnKind.note,
            rect: [0.2, 0.3, 0, 0],
            text: 'ここを確認してください'),
        Annotation(
            id: 's',
            page: 0,
            kind: AnnKind.stroke,
            rect: [0, 0, 0, 0],
            points: [0.1, 0.5, 0.2, 0.55, 0.3, 0.5]),
      ]);
      final doc = PdfDocument(inputBytes: out);
      final anns = doc.pages[0].annotations;
      expect(anns.count, 3); // 手書きは線として平らに描かれる
      final kinds = [for (var i = 0; i < anns.count; i++) anns[i].runtimeType];
      expect(kinds, contains(PdfPopupAnnotation));
      expect(kinds.where((t) => t == PdfTextMarkupAnnotation).length, 2);
      String? noteText;
      for (var i = 0; i < anns.count; i++) {
        if (anns[i] is PdfPopupAnnotation) noteText = anns[i].text;
      }
      expect(noteText, 'ここを確認してください');
      doc.dispose();
      expect((await PdfOps.info(out)).pageCount, 1);
    });

    test('注釈が無ければ元のバイト列のまま', () async {
      final bytes = await makePdf(['plain']);
      final out = await PdfOps.applyStandardAnnotations(bytes, []);
      expect(out, same(bytes));
    });
  });

  group('メモ焼き込みの日本語（A-3）', () {
    test('メモ本文の画像化が動き、焼き込みで壊れない', () async {
      final img = await PdfOps.renderNoteTextImage('ここを確認してください');
      expect(img.png, isNotEmpty);
      expect(img.width, greaterThan(100));
      expect(img.height, greaterThan(20));

      final bytes = await makePdf(['bake note']);
      final baked = await PdfOps.bakeAnnotations(bytes, [
        Annotation(
            id: 'n',
            page: 0,
            kind: AnnKind.note,
            rect: [0.2, 0.3, 0, 0],
            text: 'ここを確認してください'),
      ]);
      expect((await PdfOps.info(baked)).pageCount, 1);
      // 焼き込み後はメモ画像が入るぶん、元のPDFより大きくなる
      expect(baked.length, greaterThan(bytes.length));
    });
  });

  group('ページ先読みキャッシュ（A-4）', () {
    test('同じキーは1回だけ描き、上限を超えると古いものから捨てる', () async {
      final cache = PageImageCache(maxEntries: 3);
      var renders = 0;
      Future<PageImage> render() async {
        renders++;
        return (null, 1.4);
      }

      await cache.get('a', render);
      await cache.get('a', render);
      expect(renders, 1);
      await cache.get('b', render);
      await cache.get('c', render);
      await cache.get('d', render);
      expect(cache.length, 3);
      expect(cache.contains('a'), isFalse); // 最も古い a が捨てられる
      expect(cache.contains('d'), isTrue);
      cache.prefetch('d', render); // 既にあるキーは再描画しない
      expect(renders, 4);
    });

    test('利用者向けエラー文には例外の生文が入らない（C-5）', () {
      final msg = friendlyErrorMessage('保存');
      expect(msg, contains('保存できませんでした'));
      expect(msg, isNot(contains('Exception')));
    });
  });

  group('DocxBuilder', () {
    test('簡易Wordが生成できる', () {
      final docx = DocxBuilder.build({0: 'first line', 1: 'second page'});
      final archive = ZipDecoder().decodeBytes(docx);
      final names = archive.files.map((f) => f.name).toList();
      expect(names, contains('word/document.xml'));
      final docFile =
          archive.files.firstWhere((f) => f.name == 'word/document.xml');
      final xml = utf8.decode(docFile.content as List<int>);
      expect(xml, contains('first line'));
      expect(xml, contains('second page'));
    });
  });

  group('表示モード・文書フラグ（v1.3.0）', () {
    test('viewMode／見開き／スキャン由来の JSON 往復', () {
      final doc = PdfDoc(
        id: 'v1',
        title: '表示モード',
        fileName: 'v1.pdf',
        viewMode: 2,
        spreadMode: true,
        fromScan: true,
      );
      final back = PdfDoc.fromJson(doc.toJson());
      expect(back.viewMode, 2);
      expect(back.spreadMode, isTrue);
      expect(back.fromScan, isTrue);
      expect(back.effectiveViewMode, 2);
    });

    test('旧データは verticalMode から実効モードを決め、setter は同期する', () {
      final legacy = PdfDoc.fromJson(
          {'id': 'v2', 'title': '旧', 'fileName': 'v2.pdf', 'verticalMode': true});
      expect(legacy.viewMode, -1);
      expect(legacy.effectiveViewMode, 1);
      legacy.effectiveViewMode = 0;
      expect(legacy.viewMode, 0);
      expect(legacy.verticalMode, isFalse);
      legacy.effectiveViewMode = 1;
      expect(legacy.verticalMode, isTrue);
    });
  });

  group('取り消し線（F20）', () {
    test('取り消し線が標準のテキストマークアップ注釈として保存される', () async {
      final bytes = await makePdf(['strike me']);
      final out = await PdfOps.applyStandardAnnotations(bytes, [
        Annotation(
            id: 'h',
            page: 0,
            kind: AnnKind.highlight,
            rect: [0.05, 0.05, 0.4, 0.03]),
        Annotation(
            id: 'u',
            page: 0,
            kind: AnnKind.underline,
            rect: [0.05, 0.12, 0.4, 0.03]),
        Annotation(
            id: 'st',
            page: 0,
            kind: AnnKind.strikethrough,
            rect: [0.05, 0.19, 0.4, 0.03]),
      ]);
      final doc = PdfDocument(inputBytes: out);
      final anns = doc.pages[0].annotations;
      expect(anns.count, 3);
      final types = <PdfTextMarkupAnnotationType>{};
      for (var i = 0; i < anns.count; i++) {
        final a = anns[i];
        if (a is PdfTextMarkupAnnotation) types.add(a.textMarkupAnnotationType);
      }
      expect(types, contains(PdfTextMarkupAnnotationType.highlight));
      expect(types, contains(PdfTextMarkupAnnotationType.underline));
      expect(types, contains(PdfTextMarkupAnnotationType.strikethrough));
      doc.dispose();
    });
  });

  group('ページ挿入（F26）', () {
    test('空白・画像・別PDFの挿入でページ数が増える', () async {
      final bytes = await makePdf(['p1', 'p2', 'p3']);
      final blank = await PdfOps.insertBlankPages(bytes, 1);
      expect((await PdfOps.info(blank)).pageCount, 4);
      // 挿入位置の前後は元のテキストが残る
      final texts = await PdfOps.extractTexts(blank);
      expect(texts[0], contains('p1'));
      expect(texts[2], contains('p2'));

      final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');
      final withImage = await PdfOps.insertImagePages(bytes, [png], 0);
      expect((await PdfOps.info(withImage)).pageCount, 4);

      final other = await makePdf(['x1', 'x2']);
      final withPdf = await PdfOps.insertPdfPages(bytes, other, 3);
      expect((await PdfOps.info(withPdf)).pageCount, 5);
      final mergedTexts = await PdfOps.extractTexts(withPdf);
      expect(mergedTexts[3], contains('x1'));
      expect(mergedTexts[4], contains('x2'));
    });
  });

  group('白紙PDF作成（F27）', () {
    test('無地・横線・方眼が作れて、横向きは幅と高さが入れ替わる', () async {
      for (final style in BlankPageStyle.values) {
        final pdf = await PdfOps.createStyledPdf(
            pageSize: const Size(595.28, 841.89), style: style);
        expect((await PdfOps.info(pdf)).pageCount, 1);
      }
      final landscape = await PdfOps.createStyledPdf(
          pageSize: const Size(595.28, 841.89), landscape: true);
      final doc = PdfDocument(inputBytes: landscape);
      expect(doc.pages[0].size.width, greaterThan(doc.pages[0].size.height));
      doc.dispose();
      // 罫線入りは無地より大きくなる（線が描かれる）
      final plain = await PdfOps.createStyledPdf(
          pageSize: const Size(595.28, 841.89));
      final lined = await PdfOps.createStyledPdf(
          pageSize: const Size(595.28, 841.89),
          style: BlankPageStyle.lined);
      expect(lined.length, greaterThan(plain.length));
    });
  });

  group('透かし・ページ番号・スタンプ（F28/F29/F30）', () {
    test('透かしは全ページに入り、ページ数は変わらない', () async {
      final bytes = await makePdf(['wm1', 'wm2']);
      final img = await PdfOps.renderWatermarkImage('社外秘');
      expect(img.png, isNotEmpty);
      final out = await PdfOps.addWatermark(bytes, img.png);
      expect((await PdfOps.info(out)).pageCount, 2);
      expect(out.length, greaterThan(bytes.length));
    });

    test('ページ番号は「n / N」の形で全ページに入る', () async {
      final bytes = await makePdf(['n1', 'n2']);
      final out = await PdfOps.addPageNumbers(bytes);
      final texts = await PdfOps.extractTexts(out);
      expect(texts[0], contains('1 / 2'));
      expect(texts[1], contains('2 / 2'));
      final right = await PdfOps.addPageNumbers(bytes,
          position: PageNumberPosition.bottomRight);
      expect((await PdfOps.extractTexts(right))[0], contains('1 / 2'));
    });

    test('スタンプは指定ページだけに入る', () async {
      final bytes = await makePdf(['s1', 's2']);
      final img = await PdfOps.renderStampImage('確認済');
      expect(img.png, isNotEmpty);
      final out = await PdfOps.stampOnPages(bytes, img.png, {0});
      expect((await PdfOps.info(out)).pageCount, 2);
      expect(out.length, greaterThan(bytes.length));
    });

    test('文字で作る署名画像（F41）が描ける', () async {
      final img = await PdfOps.renderSignatureTextImage('山田太郎');
      expect(img.png, isNotEmpty);
      expect(img.width, greaterThan(50));
      expect(img.height, greaterThan(20));
    });
  });

  group('セキュリティ（F59/F60/F61）', () {
    test('パスワード設定→権限の読み戻し→解除', () async {
      final bytes = await makePdf(['secret body']);
      final locked = await PdfOps.setPassword(bytes,
          newPassword: 'pw1234',
          permissions: const [
            PdfPermissionsFlags.print,
            PdfPermissionsFlags.fullQualityPrint,
          ]);
      expect(await PdfOps.needsPassword(locked), isTrue);
      expect(await PdfOps.checkPassword(locked, 'pw1234'), isTrue);
      expect(await PdfOps.checkPassword(locked, 'nope'), isFalse);
      final perms = await PdfOps.readPermissions(locked, password: 'pw1234');
      expect(perms, contains(PdfPermissionsFlags.print));
      expect(perms, isNot(contains(PdfPermissionsFlags.copyContent)));

      final unlocked =
          await PdfOps.removePassword(locked, password: 'pw1234');
      expect(await PdfOps.needsPassword(unlocked), isFalse);
      final texts = await PdfOps.extractTexts(unlocked);
      expect(texts[0], contains('secret body'));
    });

    test('権限なし指定なら既定（全許可）になる', () async {
      final bytes = await makePdf(['perm']);
      final locked = await PdfOps.setPassword(bytes, newPassword: 'pw');
      final perms = await PdfOps.readPermissions(locked, password: 'pw');
      expect(perms, contains(PdfPermissionsFlags.copyContent));
      expect(perms, contains(PdfPermissionsFlags.editContent));
    });
  });

  group('圧縮（F62）', () {
    test('ストリーム圧縮後もページ数とテキストが保たれる', () async {
      final bytes = await makePdf(['compress me', 'second']);
      final out = await PdfOps.compressStreams(bytes);
      expect((await PdfOps.info(out)).pageCount, 2);
      final texts = await PdfOps.extractTexts(out);
      expect(texts[0], contains('compress me'));
    });
  });

  group('Word／テキスト→PDF（F33/F36）', () {
    test('document.xml から見出しと本文が段落として取れる', () {
      const xml = '''
<?xml version="1.0"?>
<w:document><w:body>
<w:p><w:pPr><w:pStyle w:val="Heading1"/></w:pPr><w:r><w:t>Title Here</w:t></w:r></w:p>
<w:p><w:r><w:t>Body text &amp; more</w:t></w:r></w:p>
</w:body></w:document>''';
      final paras = DocConverter.parseDocumentXml(xml);
      expect(paras.length, 2);
      expect(paras[0].text, 'Title Here');
      expect(paras[0].bold, isTrue);
      expect(paras[0].fontSize, greaterThan(paras[1].fontSize));
      expect(paras[1].text, 'Body text & more');
    });

    test('DocxBuilder の往復でテキストが残り、PDF化できる', () async {
      final docx = DocxBuilder.build({0: 'hello docx world'});
      final paras = DocConverter.extractDocxParagraphs(docx);
      expect(paras.any((p) => p.text.contains('hello docx world')), isTrue);
      final pdf = await DocConverter.docxToPdf(docx);
      expect((await PdfOps.info(pdf)).pageCount, greaterThanOrEqualTo(1));
    });

    test('テキスト→PDF は1ページ以上のPDFになる', () async {
      final pdf = await DocConverter.textToPdf('first line\nsecond line');
      expect((await PdfOps.info(pdf)).pageCount, greaterThanOrEqualTo(1));
      // 長文は改ページされる
      final long = List.filled(200, 'a long line of text for paging test').join('\n');
      final pdf2 = await DocConverter.textToPdf(long);
      expect((await PdfOps.info(pdf2)).pageCount, greaterThan(1));
    });
  });

  group('一括変換（F38）', () {
    test('テキスト・Wordへの一括変換と、文字なし文書の失敗メモ', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore(baseDir: tmp);
      await store.load();
      final bytes = await makePdf(['batch text here']);
      final doc = await store.registerBytes(bytes, '一括テスト');
      doc.pageCount = 1;
      await store.save();

      final r1 = await BatchConvert.convertOne(store, doc, BatchFormat.text);
      expect(r1.failed, isFalse);
      expect(r1.outputs.length, 1);
      final txt = await File(r1.outputs.first).readAsString();
      expect(txt, contains('batch text here'));

      final r2 = await BatchConvert.convertOne(store, doc, BatchFormat.word);
      expect(r2.failed, isFalse);
      expect(File(r2.outputs.first).existsSync(), isTrue);

      // 文字のない文書（画像だけ）は失敗メモでOCRを勧める
      final png = base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==');
      final imgPdf = await PdfOps.imagesBytesToPdf([png]);
      final doc2 = await store.registerBytes(imgPdf, '画像だけ');
      await store.save();
      final r3 =
          await BatchConvert.convertOne(store, doc2, BatchFormat.text);
      expect(r3.failed, isTrue);
      expect(r3.note, contains('文字化'));
    });
  });

  group('LibraryStore', () {
    test('署名の保存・一覧・削除（F41）', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore(baseDir: tmp);
      await store.load();
      expect(store.listSignatures(), isEmpty);
      final f = await store.saveSignature([1, 2, 3]);
      expect(store.listSignatures().length, 1);
      expect(await f.readAsBytes(), [1, 2, 3]);
      await store.deleteSignature(f);
      expect(store.listSignatures(), isEmpty);
    });

    test('登録・保存・再読み込み・削除', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore(baseDir: tmp);
      await store.load();
      final bytes = await makePdf(['stored']);
      final doc = await store.registerBytes(bytes, '保存テスト');
      expect(doc.pageCount, 0);
      doc.pageCount = 1;
      doc.lastPage = 0;
      await store.save();

      final store2 = LibraryStore(baseDir: tmp);
      await store2.load();
      expect(store2.docs.length, 1);
      expect(store2.docs.first.title, '保存テスト');
      expect(store2.continueDoc?.id, doc.id);
      expect(File(store2.filePathOf(store2.docs.first)).existsSync(), isTrue);

      await store2.remove(store2.docs.first);
      expect(store2.docs, isEmpty);
    });
  });
}
