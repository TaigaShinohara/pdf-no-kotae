import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/reader.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdf_no_kotae/shelf.dart';
import 'package:pdf_no_kotae/theme.dart';

import 'release_fix_test.dart'
    show FakePdfDocument, fakePngBytes, flushIo, flushUntil, makePdf, mockPlatformPlugins;

/// 署名してから、相手に返して終わるまで（docs/CONCEPT_v4.md「目指す体験」）
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const shareChannel = MethodChannel('dev.fluttercommunity.plus/share');
  late List<MethodCall> shares;
  late String shareResult; // 選んだアプリ。空は、選ばずに閉じた

  Future<(LibraryStore, PdfDoc)> open(WidgetTester tester,
      {Size size = const Size(412, 915),
      double textScale = 1,
      int signedAt = 0,
      bool savedSignature = false}) async {
    mockPlatformPlugins();
    shares = [];
    shareResult = 'com.example.mail/.Send';
    tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(shareChannel, (c) async {
      shares.add(c);
      return shareResult;
    });
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final pdf = await makePdf(['1', '2']);
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(
        id: 'r1', title: '契約書', fileName: 'r1.pdf', signedAt: signedAt);
    store.docs.add(doc);
    await tester.runAsync(() async {
      final file = await File(store.filePathOf(doc)).create(recursive: true);
      await file.writeAsBytes(pdf);
      if (savedSignature) await store.saveSignature(fakePngBytes);
    });
    ReaderScreen.debugOpenDocument =
        (_, _) async => FakePdfDocument(pagesCount: 2);
    addTearDown(() => ReaderScreen.debugOpenDocument = null);
    await tester.pumpWidget(MaterialApp(
      theme: lightTheme,
      builder: (c, child) => MediaQuery(
          data: MediaQuery.of(c)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!),
      home: const Scaffold(body: Text('本棚')),
    ));
    // メールなどから届いた時と同じ、署名直行ではない開き方
    tester.state<NavigatorState>(find.byType(Navigator)).push(
        MaterialPageRoute<void>(
            builder: (_) => ReaderScreen(
                store: store,
                jobs: JobManager(),
                doc: doc,
                onImportImages: (_) async {})));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    await flushUntil(tester, find.text('署名'));
    return (store, doc);
  }

  Future<void> sign(WidgetTester tester) async {
    await tester.tap(find.text('署名'));
    await flushUntil(tester, find.text('フォームと署名'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.text('文字'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).last, 'テスト');
    await tester.pump();
    await tester.ensureVisible(find.text('この署名を使う'));
    await tester.tap(find.text('この署名を使う'));
    await flushUntil(tester, find.text('署名を置く場所をタップしてください'));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tapAt(tester.getCenter(find.byType(Image).first));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('ここにサインする'));
    await flushUntil(tester, find.text('相手に返す'));
    await flushIo(tester, times: 3);
  }

  Future<void> tapReturn(WidgetTester tester) async {
    await tester.tap(find.text('相手に返す'));
    for (var i = 0; i < 40 && shares.isEmpty; i++) {
      await flushIo(tester, times: 1);
    }
    await flushIo(tester, times: 4);
  }

  Future<void> close(WidgetTester tester) async {
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  }

  testWidgets('届いた書類：署名→返す→終わり、まで続けて進める', (tester) async {
    final (_, doc) = await open(tester);
    await sign(tester);
    expect(doc.awaitingReturn, isTrue);

    // 時間がたっても消えない
    await tester.pump(const Duration(seconds: 20));
    expect(find.text('相手に返す'), findsOneWidget);

    // 途中で選ばせず、そのまま共有の画面へ
    await tapReturn(tester);
    expect(shares.single.method, 'shareFiles');
    expect(find.text('共有する（印つき）'), findsNothing);
    await flushUntil(tester, find.text('共有しました'));
    expect(doc.returned, isTrue);
    expect(find.text('共有しました'), findsOneWidget);
    expect(find.text('相手に返す'), findsNothing);

    await tester.tap(find.text('本棚に戻る'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('本棚'), findsOneWidget);
    await close(tester);
  });

  testWidgets('共有先を選ばずに閉じたら、返したことにしない', (tester) async {
    final (_, doc) = await open(tester);
    await sign(tester);
    shareResult = '';
    await tapReturn(tester);
    expect(shares, hasLength(1));
    expect(doc.returned, isFalse);
    expect(find.text('共有しました'), findsNothing);
    expect(find.text('相手に返す'), findsOneWidget);
    await close(tester);
  });

  testWidgets('元に戻すと、「相手に返す」も消える', (tester) async {
    final (_, doc) = await open(tester);
    await sign(tester);
    await tester.tap(find.text('元に戻す'));
    await flushUntil(tester, find.text('署名を取り消しました'));
    expect(doc.signedAt, 0);
    expect(find.text('相手に返す'), findsNothing);
    await close(tester);
  });

  for (final (size, scale) in [
    (const Size(360, 640), 1.6),
    (const Size(800, 360), 1.0),
  ]) {
    testWidgets('返す前に閉じた文書は、開き直すと続きから返せる（$size 文字$scale倍）',
        (tester) async {
      await open(tester, size: size, textScale: scale, signedAt: 1);
      await tester.pump(const Duration(seconds: 5));
      expect(find.text('相手に返す').hitTestable(), findsOneWidget);
      expect(find.text('署名').hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
      // 紙を見たい時は、触れば隠れる
      await tester.tapAt(Offset(size.width / 2, 120));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('相手に返す'), findsNothing);
      await close(tester);
    });
  }

  testWidgets('保存した署名があれば、最初に出る。全部消すと手書きに戻る', (tester) async {
    await open(tester, savedSignature: true);
    await tester.tap(find.text('署名'));
    await flushUntil(tester, find.text('フォームと署名'));
    await tester.pump(const Duration(milliseconds: 500));
    bool selected(String label) => tester
        .widget<ChoiceChip>(find.widgetWithText(ChoiceChip, label))
        .selected;
    expect(selected('保存済み'), isTrue);
    await tester.tap(find.text('消す'));
    await flushUntil(tester, find.text('書き直す'));
    expect(find.text('保存済み'), findsNothing);
    expect(selected('書く'), isTrue);
    await close(tester);
  });

  testWidgets('本棚：返していない文書と、返した文書が見分けられる', (tester) async {
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(
        id: 'a', title: '契約書', fileName: 'a.pdf', pageCount: 2, signedAt: 1);
    store.docs.add(doc);
    Future<void> show() async {
      await tester.pumpWidget(MaterialApp(
        key: UniqueKey(),
        home: ShelfScreen(
            store: store,
            jobs: JobManager(),
            onOpenDoc: (_) {},
            onImportImages: (_) async {}),
      ));
      await tester.pump();
    }

    await show();
    expect(find.textContaining('まだ返していません'), findsOneWidget);
    expect(find.text('開いて返す'), findsOneWidget);
    doc.sharedAt = DateTime(2026, 12, 24).millisecondsSinceEpoch;
    await show();
    expect(find.textContaining('12/24に共有'), findsOneWidget);
    expect(find.text('もう一度見る'), findsOneWidget);
    expect(find.text('続きを読む'), findsNothing);
  });

  test('署名と共有の日は保存され、前の版のデータも読める', () {
    final doc =
        PdfDoc(id: 'a', title: 'a', fileName: 'a.pdf', signedAt: 5, sharedAt: 9);
    final back = PdfDoc.fromJson(doc.toJson());
    expect(back.returned, isTrue);
    final old = PdfDoc.fromJson(doc.toJson()
      ..remove('signedAt')
      ..remove('sharedAt'));
    expect(old.awaitingReturn, isFalse);
    expect(old.returned, isFalse);
  });
}
