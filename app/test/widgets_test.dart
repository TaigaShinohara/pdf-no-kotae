import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/about.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/page_ops.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:pdf_no_kotae/reader.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdf_no_kotae/shelf.dart';
import 'package:pdf_no_kotae/tool_sheet.dart';

ToolActions dummyActions({void Function(String)? onTap}) {
  return ToolActions(
    onWrite: () => onTap?.call('write'),
    onSign: () => onTap?.call('sign'),
    onPages: () => onTap?.call('pages'),
    onSend: () => onTap?.call('send'),
    onOcr: () => onTap?.call('ocr'),
    onConvert: () => onTap?.call('convert'),
    onImageToPdf: () => onTap?.call('image'),
    onReadAloud: () => onTap?.call('tts'),
    onToggleKeepAwake: () => onTap?.call('awake'),
    onSecurity: () => onTap?.call('security'),
    onCompress: () => onTap?.call('compress'),
    onToggleSpread: () => onTap?.call('spread'),
    onScan: () => onTap?.call('scan'),
  );
}

void main() {
  testWidgets('ツールシート：1段目4種と2段目が見え、タップが届く', (tester) async {
    String? tapped;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ToolSheet(actions: dummyActions(onTap: (v) => tapped = v))),
    ));
    expect(find.text('書く'), findsOneWidget);
    expect(find.text('署名'), findsOneWidget);
    expect(find.text('ページ'), findsOneWidget);
    expect(find.text('送る'), findsOneWidget);
    // B-5：専門用語「OCR」は単独で出さず「文字化」と平易化する
    expect(find.text('文字化'), findsOneWidget);
    expect(find.text('変換'), findsOneWidget);
    expect(find.text('読み上げ'), findsOneWidget);
    // v1.3.0：2段目に新機能（見開き／パスワード／圧縮／スキャン）が入る
    expect(find.text('見開き'), findsOneWidget);
    expect(find.text('パスワード'), findsOneWidget);
    expect(find.text('圧縮'), findsOneWidget);
    expect(find.text('スキャン'), findsOneWidget);
    await tester.tap(find.text('署名'));
    expect(tapped, 'sign');
    await tester.tap(find.text('文字化'));
    expect(tapped, 'ocr');
    await tester.tap(find.text('パスワード'));
    expect(tapped, 'security');
    await tester.tap(find.text('圧縮'));
    expect(tapped, 'compress');
    await tester.tap(find.text('見開き'));
    expect(tapped, 'spread');
    await tester.tap(find.text('スキャン'));
    expect(tapped, 'scan');
    // UX-10：3行目は横長1タイルで「画面常時ON」が届く
    expect(find.text('画面常時ON'), findsOneWidget);
    await tester.tap(find.text('画面常時ON'));
    expect(tapped, 'awake');
  });

  testWidgets('ツールシート golden', (tester) async {
    tester.view.physicalSize = const Size(800, 1000);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(body: ToolSheet(actions: dummyActions())),
    ));
    await expectLater(find.byType(ToolSheet),
        matchesGoldenFile('goldens/tool_sheet.png'));
  });

  testWidgets('読む画面の下バー：ページ表示とジャンプ', (tester) async {
    int? jumped;
    var cycled = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: ReaderBottomBar(
          page: 2,
          pageCount: 10,
          viewMode: 0,
          onJump: (v) => jumped = v,
          onCycleViewMode: () => cycled++,
          onToggleDark: () {},
          onOpenTools: () {},
        ),
      ),
    ));
    expect(find.text('3 / 10'), findsOneWidget);
    expect(find.text('道具'), findsOneWidget);
    await tester.drag(find.byType(Slider), const Offset(120, 0));
    await tester.pump();
    expect(jumped, isNotNull);
    // v1.3.0：表示モード切替ボタン（ページめくり→縦→連続の循環）
    expect(find.byTooltip('縦ページ送りにする'), findsOneWidget);
    await tester.tap(find.byTooltip('縦ページ送りにする'));
    expect(cycled, 1);
  });

  testWidgets('読む画面の下バー：連続スクロール時は次の切替先がページめくり', (tester) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        bottomNavigationBar: ReaderBottomBar(
          page: 0,
          pageCount: 5,
          viewMode: 2,
          onJump: (_) {},
          onCycleViewMode: () {},
          onToggleDark: () {},
          onOpenTools: () {},
        ),
      ),
    ));
    expect(find.byTooltip('ページめくりにする'), findsOneWidget);
    expect(find.byIcon(Icons.menu_book), findsOneWidget);
  });

  testWidgets('本棚：続きカードとリストが見える', (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'x1',
      title: '契約書サンプル',
      fileName: 'x1.pdf',
      pageCount: 30,
      lastPage: 11,
      lastOpenedAt: 100,
    ));
    store.docs.add(PdfDoc(
      id: 'x2',
      title: '取扱説明書',
      fileName: 'x2.pdf',
      pageCount: 120,
      lastPage: 57,
      lastOpenedAt: 50,
      isSample: true,
    ));
    PdfDoc? opened;
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (d) => opened = d,
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    expect(find.text('続きから読む'), findsOneWidget);
    // UX-07：続きの文書はカードだけに出て、リストに二重に出ない
    expect(find.text('契約書サンプル'), findsOneWidget);
    expect(find.text('取扱説明書'), findsOneWidget);
    expect(find.text('サンプル'), findsOneWidget);
    await tester.tap(find.text('取扱説明書'));
    expect(opened?.id, 'x2');
  });

  testWidgets('本棚：ジョブ結果の印が成功／失敗ともタイルに出る（UX-02）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    // 続き文書（カード側）とは別に、印つき文書をリスト側に置く（UX-07の除外と両立）
    store.docs.add(PdfDoc(
      id: 'jcont',
      title: '続きの文書',
      fileName: 'jcont.pdf',
      pageCount: 5,
      lastOpenedAt: 300,
    ));
    store.docs.add(PdfDoc(
      id: 'jok',
      title: '成功した文書',
      fileName: 'jok.pdf',
      pageCount: 5,
      lastOpenedAt: 200,
      lastJobNote: 'OCRが終わりました',
      lastJobFailed: false,
    ));
    store.docs.add(PdfDoc(
      id: 'jng',
      title: '失敗した文書',
      fileName: 'jng.pdf',
      pageCount: 5,
      lastOpenedAt: 100,
      lastJobNote: 'OCRできませんでした。別のPDFで試すか、そのまま読めます。',
      lastJobFailed: true,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    expect(find.text('OCRが終わりました'), findsOneWidget);
    expect(find.text('OCRできませんでした。別のPDFで試すか、そのまま読めます。'),
        findsOneWidget);
    // 成功と失敗でアイコンが区別できる
    expect(find.byIcon(Icons.check_circle), findsWidgets);
    expect(find.byIcon(Icons.error), findsOneWidget);
  });

  testWidgets('ページ操作：回転の前に確認が出て、やめると実行されない（UX-01）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(
      id: 'p1',
      title: '確認テスト',
      fileName: 'p1.pdf',
      pageCount: 3,
    );
    store.docs.add(doc);
    await tester.pumpWidget(MaterialApp(
      home: PageOpsScreen(store: store, doc: doc),
    ));
    await tester.pump();
    await tester.tap(find.text('1'));
    await tester.pump();
    // UX-08：操作は文字ラベル付きの下部バーに出る
    expect(find.text('回転'), findsOneWidget);
    expect(find.text('前へ'), findsOneWidget);
    expect(find.text('後へ'), findsOneWidget);
    expect(find.text('抜き出し'), findsOneWidget);
    await tester.tap(find.text('回転'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 確認ダイアログが出る。注釈が無いので警告は出ない
    expect(find.text('ページを回転しますか？'), findsOneWidget);
    expect(find.textContaining('注釈'), findsNothing);
    await tester.tap(find.text('やめる'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('ページを回転しますか？'), findsNothing);
    expect(doc.annotations, isEmpty);
  });

  testWidgets('ページ操作：削除の確認に「取り消せません」と、消える印の件数が出る（UX-01）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(
      id: 'p2',
      title: '削除確認テスト',
      fileName: 'p2.pdf',
      pageCount: 3,
      annotations: [
        Annotation(
            id: 'a1', page: 0, kind: AnnKind.highlight, rect: [0, 0, 0.5, 0.1]),
        Annotation(
            id: 'a2', page: 1, kind: AnnKind.note, rect: [0.2, 0.2, 0, 0]),
      ],
    );
    store.docs.add(doc);
    await tester.pumpWidget(MaterialApp(
      home: PageOpsScreen(store: store, doc: doc),
    ));
    await tester.pump();
    await tester.tap(find.text('2'));
    await tester.pump();
    await tester.tap(find.text('消す'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('ページを消しますか？'), findsOneWidget);
    expect(find.textContaining('取り消せません'), findsOneWidget);
    // 消えるのは、選んだページに付けた印だけ
    expect(find.textContaining('印（1件）も消えます'), findsOneWidget);
    // やめる → 注釈は残る
    await tester.tap(find.text('やめる'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(doc.annotations.length, 2);
  });

  testWidgets('本棚 golden', (tester) async {
    tester.view.physicalSize = const Size(800, 1280);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'g1',
      title: '契約書サンプル',
      fileName: 'g1.pdf',
      pageCount: 30,
      lastPage: 11,
      lastOpenedAt: 100,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    await expectLater(find.byType(ShelfScreen),
        matchesGoldenFile('goldens/shelf.png'));
  });

  testWidgets('本棚：OCR完了は「文字化済み」の文言で出る（UX-16）', (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'c1',
      title: '続きの文書',
      fileName: 'c1.pdf',
      pageCount: 10,
      lastOpenedAt: 200,
    ));
    store.docs.add(PdfDoc(
      id: 'o1',
      title: 'スキャン資料',
      fileName: 'o1.pdf',
      pageCount: 8,
      lastPage: 2,
      lastOpenedAt: 100,
      ocrDone: true,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    expect(find.textContaining('文字化済み'), findsOneWidget);
    // 意味の読めない小アイコンは使わない
    expect(find.byIcon(Icons.text_fields), findsNothing);
    // UX-11：常設の使い方フッターは無い
    expect(find.textContaining('長押し＝メニュー'), findsNothing);
  });

  testWidgets('本棚：フォルダ未選択ではフォルダ一覧が出る（UX-12）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'f1',
      title: '契約書',
      fileName: 'f1.pdf',
      pageCount: 5,
      lastOpenedAt: 200,
      folder: '仕事',
    ));
    store.docs.add(PdfDoc(
      id: 'f2',
      title: 'レシピ',
      fileName: 'f2.pdf',
      pageCount: 3,
      lastOpenedAt: 100,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    await tester.tap(find.text('フォルダ'));
    await tester.pump();
    // 未選択の間は全件リストではなく、フォルダを選ぶ画面
    expect(find.text('フォルダを選んでください'), findsOneWidget);
    expect(find.text('仕事'), findsOneWidget);
    expect(find.text('レシピ'), findsNothing);
    // フォルダを選ぶと中身が出る
    await tester.tap(find.text('仕事'));
    await tester.pump();
    expect(find.text('フォルダを選んでください'), findsNothing);
  });

  testWidgets('本棚：空の時は文字付き「PDFを開く」ボタンが出る（UX-13）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    expect(find.text('まだ何もありません。'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, 'PDFを開く'), findsOneWidget);
    // 実在しないラベルを指す文案は使わない
    expect(find.textContaining('右上の'), findsNothing);
  });

  testWidgets('目次シート：しおり一覧からジャンプと取り外しができる（UX-04）',
      (tester) async {
    int? jumped;
    int? removed;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: OutlineSheet(
          bookmarks: const [0, 4],
          outline: [OutlineItem('第1章', 1, 0)],
          onJump: (p) => jumped = p,
          onRemoveBookmark: (p) => removed = p,
        ),
      ),
    ));
    expect(find.text('しおり'), findsOneWidget);
    expect(find.text('1ページ'), findsOneWidget);
    expect(find.text('5ページ'), findsOneWidget);
    expect(find.text('第1章'), findsOneWidget);
    await tester.tap(find.text('5ページ'));
    expect(jumped, 4);
    await tester.tap(find.byTooltip('しおりを外す').first);
    expect(removed, 0);
  });

  testWidgets('テキスト表示：代替経路が並び、読み上げが届く（UX-05）',
      (tester) async {
    var readAloud = 0;
    var exited = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: TextPageView(
          text: 'これは本文です。',
          page: 0,
          pageCount: 3,
          dark: false,
          speaking: false,
          onPageChanged: (_) {},
          onReadAloud: () => readAloud++,
          onExit: () => exited++,
          onOcr: () {},
        ),
      ),
    ));
    expect(find.text('これは本文です。'), findsOneWidget);
    expect(find.text('元の見た目に戻す'), findsOneWidget);
    await tester.tap(find.text('読み上げで聞く'));
    expect(readAloud, 1);
    await tester.tap(find.text('元の見た目に戻す'));
    expect(exited, 1);
  });

  testWidgets('本棚：初回はサンプルの試し読みパネルが出る（B-2）', (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 's1',
      title: 'はじめに（サンプル）',
      fileName: 's1.pdf',
      pageCount: 3,
      lastOpenedAt: 1,
      isSample: true,
    ));
    PdfDoc? opened;
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (d) => opened = d,
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    // MOCK_v1 §2：続きカードではなく試し読みの案内
    expect(find.text('続きから読む'), findsNothing);
    expect(find.text('まだ何もありません'), findsOneWidget);
    expect(find.textContaining('試し読み用'), findsOneWidget);
    expect(find.textContaining('自分のPDFは右上の'), findsOneWidget);
    await tester.tap(find.text('開いてみる'));
    expect(opened?.id, 's1');
  });

  testWidgets('このアプリについて：版数・保存先・プライバシーが出る（C-3/C-4）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    await tester.pumpWidget(MaterialApp(home: AboutScreen(store: store)));
    await tester.pump();
    expect(find.text('このアプリについて'), findsOneWidget);
    expect(find.textContaining('バージョン $appVersionLabel'), findsOneWidget);
    expect(find.text('データの置き場所'), findsOneWidget);
    expect(find.textContaining('端末の外へ送りません'), findsOneWidget);
    await tester.tap(find.text('プライバシー'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('プライバシーポリシー'), findsOneWidget);
    expect(find.textContaining('個人情報を収集しません'), findsOneWidget);
  });

  testWidgets('読み上げ帯：状態と「止める」が出る（UX-15）', (tester) async {
    var stopped = 0;
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: SpeakingBand(page: 2, onStop: () => stopped++),
      ),
    ));
    expect(find.text('読み上げ中（3ページ）'), findsOneWidget);
    await tester.tap(find.text('止める'));
    expect(stopped, 1);
  });

  testWidgets('本棚：使用ケースの入り口3件が用事の言葉で見える（v1.4.0）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'e1',
      title: '契約書サンプル',
      fileName: 'e1.pdf',
      pageCount: 30,
      lastPage: 11,
      lastOpenedAt: 100,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    // 続きカード（主役）はそのまま残る
    expect(find.text('続きから読む'), findsOneWidget);
    // 入り口は機能名ではなく用事の言葉で3件
    expect(find.text('何をしたいですか？'), findsOneWidget);
    expect(find.text('サインして返したい'), findsOneWidget);
    expect(find.text('書類を読みたい'), findsOneWidget);
    expect(find.text('紙をスキャンして送りたい'), findsOneWidget);
    expect(find.textContaining('契約書・申込書に署名して'), findsOneWidget);
  });

  testWidgets('本棚：入り口「サインして返したい」は書類を選ぶと署名直行に届く（v1.4.0）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 'e2',
      title: '賃貸の申込書',
      fileName: 'e2.pdf',
      pageCount: 4,
      lastOpenedAt: 200,
    ));
    store.docs.add(PdfDoc(
      id: 'e3',
      title: '保険の同意書',
      fileName: 'e3.pdf',
      pageCount: 2,
      lastOpenedAt: 100,
    ));
    PdfDoc? signedDoc;
    PdfDoc? openedDoc;
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (d) => openedDoc = d,
        onOpenForSign: (d) => signedDoc = d,
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    await tester.tap(find.text('サインして返したい'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 書類の選択肢（ファイルから／本棚の文書）が出る
    expect(find.text('サインして返したい書類は？'), findsOneWidget);
    expect(find.text('ファイルから選ぶ'), findsOneWidget);
    final inSheet = find.descendant(
        of: find.byType(BottomSheet), matching: find.text('保険の同意書'));
    expect(inSheet, findsOneWidget);
    await tester.tap(inSheet);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // 通常の開き方ではなく、署名直行のコールバックに届く
    expect(signedDoc?.id, 'e3');
    expect(openedDoc, isNull);
  });

  testWidgets('本棚：初回は試しパネルと使用ケースの入り口が並ぶ（v1.4.0）',
      (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    store.docs.add(PdfDoc(
      id: 's2',
      title: 'はじめに（サンプル）',
      fileName: 's2.pdf',
      pageCount: 3,
      lastOpenedAt: 1,
      isSample: true,
    ));
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: (_) {},
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    // MOCK_v1 §2 の試しパネルはそのまま
    expect(find.text('まだ何もありません'), findsOneWidget);
    expect(find.text('開いてみる'), findsOneWidget);
    // あわせて使用ケースの入り口が最初に見える
    expect(find.text('サインして返したい'), findsOneWidget);
    expect(find.text('書類を読みたい'), findsOneWidget);
    expect(find.text('紙をスキャンして送りたい'), findsOneWidget);
  });
}
