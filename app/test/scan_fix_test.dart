import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdf_no_kotae/shelf.dart';

import 'release_fix_test.dart' show makePdf, flushUntil;

/// v1.6.1 回帰テスト：入り口「紙をスキャンして送りたい」の導線。
///
/// 実機クラッシュ（v1.6.0）の本体はネイティブ側（ML Kit ロガーが参照する
/// CCTDestination が依存除外で消え、NoClassDefFoundError）で、そちらは
/// verify_release_apk.sh が APK 実測で守る（修正前 v1.6.0 の APK は不合格、
/// 修正後は合格）。ここでは Dart 側の導線を守る：
///  - 成功：スキャン結果の PDF が本棚へ取り込まれ、そのまま開く先へ渡る
///  - 失敗：スキャナが PlatformException を返してもアプリは落ちず、
///    人間語の案内が出て本棚に戻れる
///  - キャンセル（結果なし）も同様に静かに戻る
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const scannerChannel = MethodChannel('google_mlkit_document_scanner');

  late Directory tmp;
  late LibraryStore store;
  late File scannedPdf;

  Future<void> setUpStore(WidgetTester tester) async {
    tmp = await tester.runAsync(() => Directory.systemTemp.createTemp()) ??
        Directory.systemTemp;
    // withBase は load() を経ないため、実アプリでは load() が作る
    // files/ ディレクトリをここで用意する（無いと importFile の copy が落ちる）
    await tester.runAsync(
        () => Directory('${tmp.path}/files').create(recursive: true));
    store = LibraryStore.withBase(tmp);
    // 入り口が見える状態にする（続きカードのある通常の本棚）
    store.docs.add(PdfDoc(
      id: 'seed',
      title: '既存の文書',
      fileName: 'seed.pdf',
      pageCount: 1,
      lastOpenedAt: 100,
    ));
    // スキャナが返してくる PDF の実ファイル
    final bytes = await makePdf(['スキャンした紙']);
    scannedPdf = File('${tmp.path}/scanned_result.pdf');
    await tester.runAsync(() => scannedPdf.writeAsBytes(bytes));
  }

  void mockScanner(Future<Object?> Function(MethodCall) handler) {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(scannerChannel, handler);
  }

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(scannerChannel, null);
  });

  Future<void> pumpShelf(WidgetTester tester,
      {required void Function(PdfDoc) onOpen}) async {
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: ShelfScreen(
        store: store,
        jobs: JobManager(),
        onOpenDoc: onOpen,
        onImportImages: (_) async {},
      ),
    ));
    await tester.pump();
    expect(find.text('紙をスキャンして送りたい'), findsOneWidget);
  }

  testWidgets('スキャン成功：取り込まれてそのまま開く先へ渡る', (tester) async {
    await setUpStore(tester);
    mockScanner((call) async {
      switch (call.method) {
        case 'vision#startDocumentScanner':
          return <String, dynamic>{
            'pdf': <String, dynamic>{
              'pageCount': 1,
              'uri': scannedPdf.path,
            },
            'images': null,
          };
        case 'vision#closeDocumentScanner':
          return null;
        default:
          return null;
      }
    });

    PdfDoc? opened;
    await pumpShelf(tester, onOpen: (doc) => opened = doc);

    await tester.tap(find.text('紙をスキャンして送りたい'));
    // 取り込み（実IO）が終わるまで進める
    for (var i = 0; i < 40 && opened == null; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }

    expect(opened, isNotNull, reason: 'スキャンした文書が開く先へ渡ること');
    expect(opened!.fromScan, isTrue);
    expect(opened!.pageCount, 1);
    expect(store.docs.any((d) => d.id == opened!.id), isTrue,
        reason: '本棚へ取り込まれていること');
  });

  testWidgets('スキャン失敗：落ちずに人間語の案内が出て本棚に戻る', (tester) async {
    await setUpStore(tester);
    mockScanner((call) async {
      if (call.method == 'vision#startDocumentScanner') {
        throw PlatformException(
            code: 'DocumentScanner', message: 'Failed to start document scanner');
      }
      return null;
    });

    PdfDoc? opened;
    await pumpShelf(tester, onOpen: (doc) => opened = doc);

    await tester.tap(find.text('紙をスキャンして送りたい'));
    await flushUntil(
        tester, find.text('スキャンできませんでした。時間をおいて、もう一度試してください。'));

    expect(find.text('スキャンできませんでした。時間をおいて、もう一度試してください。'),
        findsOneWidget);
    expect(opened, isNull);
    // アプリは生きていて本棚のまま
    expect(find.byType(ShelfScreen), findsOneWidget);
    expect(find.text('紙をスキャンして送りたい'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('スキャンキャンセル：静かに本棚に戻る', (tester) async {
    await setUpStore(tester);
    mockScanner((call) async {
      if (call.method == 'vision#startDocumentScanner') {
        throw PlatformException(
            code: 'DocumentScanner', message: 'Operation cancelled');
      }
      return null;
    });

    PdfDoc? opened;
    await pumpShelf(tester, onOpen: (doc) => opened = doc);

    await tester.tap(find.text('紙をスキャンして送りたい'));
    for (var i = 0; i < 20; i++) {
      await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump();
    }

    expect(opened, isNull);
    expect(store.docs.length, 1, reason: '取り込みが起きていないこと');
    expect(find.byType(ShelfScreen), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  });

  test('ScanService：結果PDFが無い返り値は null（キャンセル扱い）', () async {
    mockScanner((call) async {
      if (call.method == 'vision#startDocumentScanner') {
        return <String, dynamic>{'pdf': null, 'images': null};
      }
      return null;
    });
    final file = await ScanService.scanToPdfFile();
    expect(file, isNull);
  });
}
