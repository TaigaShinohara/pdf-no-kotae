import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/fill_mark.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:pdf_no_kotae/reader.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdf_no_kotae/theme.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' hide PdfDocument;
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf show PdfDocument;

import 'release_fix_test.dart'
    show FakePdfDocument, fakePngBytes, flushIo, flushUntil, makePdf, mockPlatformPlugins;

/// 書類を読んで、空欄を埋めて、署名するまで（docs/CONCEPT_v4.md「目指す体験」）
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late File docFile;

  Future<PdfDoc> open(WidgetTester tester,
      {Size size = const Size(412, 915),
      bool saved = false,
      List<int>? bytes}) async {
    mockPlatformPlugins();
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final pdf = bytes ?? await makePdf(['1', '2', '3']);
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(id: 'f1', title: '申込書', fileName: 'f1.pdf');
    store.docs.add(doc);
    docFile = File(store.filePathOf(doc));
    await tester.runAsync(() async {
      final file = await File(store.filePathOf(doc)).create(recursive: true);
      await file.writeAsBytes(pdf);
      if (saved) await store.saveSignature(fakePngBytes);
    });
    ReaderScreen.debugOpenDocument =
        (_, _) async => FakePdfDocument(pagesCount: 3);
    addTearDown(() => ReaderScreen.debugOpenDocument = null);
    await tester.pumpWidget(MaterialApp(
      theme: lightTheme,
      home: ReaderScreen(
          store: store,
          jobs: JobManager(),
          doc: doc,
          startWithSign: true,
          onImportImages: (_) async {}),
    ));
    await flushUntil(tester, find.text('署名'));
    await tester.pump(const Duration(milliseconds: 500));
    return doc;
  }

  Future<void> tool(WidgetTester tester, String name) async {
    await tester.tap(find.text('書く'));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text(name));
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> settle(WidgetTester tester) async {
    await flushIo(tester, times: 2);
    await tester.pump(const Duration(milliseconds: 500));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  }

  Rect paper(WidgetTester tester) =>
      tester.getRect(find.byType(Image).first);

  testWidgets('文字：日付を入れて置き、動かし、大きくし、直し、戻せる', (tester) async {
    final doc = await open(tester);
    await tool(tester, '文字');
    final at = paper(tester).topLeft + const Offset(80, 120);
    await tester.tapAt(at);
    await settle(tester);
    await tester.tap(find.text('今日の日付'));
    await tester.pump();
    await tester.tap(find.text('書き込む'));
    await settle(tester);
    final t = DateTime.now();
    final placed = doc.annotations.single;
    expect(placed.text, '${t.year}年${t.month}月${t.day}日');
    expect(placed.rect[0], closeTo(80 / paper(tester).width, 0.01));

    await tester.timedDragFrom(at + const Offset(10, 0), const Offset(60, 90),
        const Duration(milliseconds: 300));
    await settle(tester);
    final moved = doc.annotations.single;
    expect(moved.rect[1],
        closeTo(placed.rect[1] + 90 / paper(tester).height, 0.01));

    await tester.tapAt(at + const Offset(75, 90));
    await settle(tester);
    await tester.tap(find.text('大きくする'));
    await settle(tester);
    final big = doc.annotations.single;
    expect(big.rect[3], closeTo(moved.rect[3] * 1.25, 1e-6));

    await tester.tapAt(at + const Offset(75, 90));
    await settle(tester);
    await tester.tap(find.text('書き直す'));
    await settle(tester);
    await tester.enterText(find.byType(TextField), '山田');
    await tester.tap(find.text('書き込む'));
    await settle(tester);
    expect(doc.annotations.single.text, '山田');
    expect(doc.annotations.single.rect[3], closeTo(big.rect[3], 1e-6));
    expect(doc.annotations.single.rect[2], lessThan(big.rect[2]));

    await tester.tap(find.text('1つ戻す'));
    await settle(tester);
    expect(doc.annotations, isEmpty);
    await close(tester);
  });

  testWidgets('チェック：触った所の真ん中に付き、消せる。幅360でも道具に触れる',
      (tester) async {
    final doc = await open(tester, size: const Size(360, 640));
    await tool(tester, 'チェック');
    for (final name in ['文字', 'チェック', 'マーカー', '下線', '取消線', 'メモ', '手書き']) {
      final box = tester.getSize(
          find.ancestor(of: find.text(name), matching: find.byType(InkWell)).first);
      expect(box.width, greaterThanOrEqualTo(48), reason: name);
    }
    final p = paper(tester);
    final at = p.topLeft + const Offset(100, 100);
    await tester.tapAt(at);
    await settle(tester);
    final r = doc.annotations.single.rect;
    expect((r[0] + r[2] / 2) * p.width, closeTo(100, 1));
    expect((r[1] + r[3] / 2) * p.height, closeTo(100, 1));
    await tester.tapAt(at);
    await settle(tester);
    await tester.tap(find.text('この印を消す'));
    await settle(tester);
    expect(doc.annotations, isEmpty);
    await close(tester);
  });

  testWidgets('署名を置く間、ページ番号が見え、次のページへ送れる', (tester) async {
    await open(tester, saved: true);
    await tester.tap(find.text('署名'));
    await flushUntil(tester, find.text('フォームと署名'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byWidgetPredicate(
        (w) => w is Image && w.image is FileImage));
    await flushUntil(tester, find.text('署名を置く場所をタップしてください'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('1 / 3'), findsOneWidget);
    await tester.tap(find.byTooltip('次のページ'));
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await settle(tester);
    expect(find.text('2 / 3'), findsOneWidget);
    await tester.tapAt(const Offset(206, 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('ここにサインする'), findsOneWidget);
    expect(find.text('2 / 3'), findsOneWidget);
    // 置いた後は、見えないページに貼らないようページ送りを出さない
    expect(find.byTooltip('次のページ'), findsNothing);
    await close(tester);
  });

  testWidgets('入力欄のある書類：署名の画面でチェックと選択ができる。署名のボタンは朱',
      (tester) async {
    final d = sf.PdfDocument();
    final p = d.pages.add();
    d.form.fields
      ..add(PdfCheckBoxField(p, '同意する', const Rect.fromLTWH(10, 50, 20, 20)))
      ..add(PdfComboBoxField(p, 'pref', const Rect.fromLTWH(10, 110, 90, 20),
          items: [
            PdfListFieldItem('Tokyo', '13'),
            PdfListFieldItem('Osaka', '27'),
          ]));
    final bytes = await d.save();
    d.dispose();
    await open(tester, bytes: bytes);
    await tester.tap(find.text('署名'));
    await flushUntil(tester, find.text('フォームと署名'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('入力できない欄があります。'), findsNothing);
    final use = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'この署名を使う'));
    expect(use.style!.backgroundColor!.resolve({}), AppColors.seal);

    await tester.tap(find.text('同意する'));
    await tester.tap(find.byType(DropdownButtonFormField<String>));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('Osaka').last);
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('フォームを保存する'));
    await flushUntil(tester, find.text('フォームを保存しました'));
    final after = await tester.runAsync(
        () async => PdfOps.formFields(await docFile.readAsBytes()));
    expect({for (final f in after!) f.name: f.value},
        {'同意する': FormFieldInfo.checkedValue, 'pref': 'Osaka'});
    await close(tester);
  });

  test('ページを右へ4回まわすと、文字は元の場所と向きに戻る。保存しても残る', () {
    final a = Annotation(
        id: 'a',
        page: 0,
        kind: AnnKind.text,
        rect: const [0.1, 0.2, 0.3, 0.05],
        text: '山田');
    var b = a.rotatedRight();
    expect(b.turns, 1);
    b = Annotation.tryFromJson(
        jsonDecode(jsonEncode(b.toJson())) as Map<String, dynamic>)!;
    expect(b.turns, 1);
    b = b.rotatedRight().rotatedRight().rotatedRight();
    expect(b.turns, 0);
    for (var i = 0; i < 4; i++) {
      expect(b.rect[i], closeTo(a.rect[i], 1e-9));
    }
  });

  testWidgets('ページの端で置いても、長い文字でも、紙からはみ出さない', (tester) async {
    const page = Size(400, 560);
    for (final (kind, text) in [
      (AnnKind.check, ''),
      (AnnKind.text, '東京都千代田区丸の内一丁目二番三号' * 5),
    ]) {
      final r = fillRect(kind, text, const Offset(399, 559), page, 4);
      expect(r[0] + r[2], lessThanOrEqualTo(1.0001));
      expect(r[1] + r[3], lessThanOrEqualTo(1.0001));
      expect(r[0], greaterThanOrEqualTo(0));
    }
  });

  group('送るPDFと入力欄', () {
    test('共有と印刷のどちらにも、文字とチェックが入る', () async {
      final pdf = await makePdf(['1']);
      final marks = [
        Annotation(
            id: 't',
            page: 0,
            kind: AnnKind.text,
            rect: const [0.1, 0.2, 0.2, 0.03],
            text: '山田'),
        Annotation(
            id: 'c', page: 0, kind: AnnKind.check, rect: const [0.5, 0.2, 0.03, 0.02]),
      ];
      int images(List<int> b) =>
          RegExp(r'/Subtype\s*/Image').allMatches(latin1.decode(b)).length;
      final before = images(pdf);
      for (final out in [
        await PdfOps.applyStandardAnnotations(pdf, marks),
        await PdfOps.bakeAnnotations(pdf, marks),
      ]) {
        expect(images(out), greaterThanOrEqualTo(before + 2));
        expect((await PdfOps.info(out)).pageCount, 1);
      }
    });

    test('チェック欄・1つ選ぶ欄・日本語の文字欄を埋められる', () async {
      final d = sf.PdfDocument();
      final p = d.pages.add();
      final radio = PdfRadioButtonListField(p, 'pay')
        ..items.add(PdfRadioButtonListItem(
            'cash', const Rect.fromLTWH(10, 80, 20, 20)))
        ..items.add(PdfRadioButtonListItem(
            'card', const Rect.fromLTWH(40, 80, 20, 20)));
      d.form.fields
        ..add(PdfTextBoxField(p, 'name', const Rect.fromLTWH(10, 10, 200, 20)))
        ..add(PdfTextBoxField(p, 'memo', const Rect.fromLTWH(10, 30, 200, 20)))
        ..add(PdfCheckBoxField(p, 'ok', const Rect.fromLTWH(10, 50, 20, 20)))
        ..add(radio)
        ..add(PdfComboBoxField(p, 'pref', const Rect.fromLTWH(10, 110, 90, 20),
            items: [
              PdfListFieldItem('Tokyo', '13'),
              PdfListFieldItem('Osaka', '27'),
            ]));
      final bytes = await d.save();
      d.dispose();
      final fields = await PdfOps.formFields(bytes);
      expect(fields.every((f) => f.canFill), isTrue);
      expect(fields.firstWhere((f) => f.name == 'pay').options,
          ['cash', 'card']);

      final out = await PdfOps.fillForm(bytes, {
        'name': '山田太郎',
        'memo': '',
        'ok': FormFieldInfo.checkedValue,
        'pay': 'card',
        'pref': 'Osaka',
      });
      final after = {
        for (final f in await PdfOps.formFields(out)) f.name: f.value
      };
      expect(after, {
        'name': '山田太郎',
        'memo': '',
        'ok': FormFieldInfo.checkedValue,
        'pay': 'card',
        'pref': 'Osaka',
      });
      // 値だけでなく、紙の上に出す字体も日本語のものになっている
      expect(latin1.decode(out), contains('HeiseiKakuGo'));

      // 付けたチェックは外せる
      final off = await PdfOps.fillForm(out, {'ok': ''});
      expect(
          (await PdfOps.formFields(off)).firstWhere((f) => f.name == 'ok').value,
          '');
    });
  });
}
