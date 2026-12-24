import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as path_lib;
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/main.dart';
import 'package:pdf_no_kotae/reader.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdfx/pdfx.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' as sf;

/// テスト用の実PDF（Syncfusion で生成する純Dart経路）
Future<List<int>> makePdf(List<String> pageTexts) async {
  final doc = sf.PdfDocument();
  for (final t in pageTexts) {
    final page = doc.pages.add();
    page.graphics.drawString(
        t, sf.PdfStandardFont(sf.PdfFontFamily.helvetica, 14),
        bounds: const Rect.fromLTWH(10, 10, 500, 100));
  }
  final out = await doc.save();
  doc.dispose();
  return out;
}

/// 1x1 の透明PNG（フェイク描画の返り値用）
final Uint8List fakePngBytes = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA60e6kgAAAABJRU5ErkJggg==');

class FakePdfPageImage extends PdfPageImage {
  FakePdfPageImage({
    required super.pageNumber,
    required super.width,
    required super.height,
    required super.bytes,
  }) : super(id: 'img-$pageNumber', format: PdfPageImageFormat.png, quality: 100);

  @override
  bool operator ==(Object other) => identical(this, other);

  @override
  int get hashCode => identityHashCode(this);
}

class FakePdfPage extends PdfPage {
  FakePdfPage({required super.document, required super.pageNumber})
      : super(
            id: 'page-$pageNumber',
            width: 595,
            height: 842,
            autoCloseAndroid: false);

  @override
  Future<PdfPageImage?> render({
    required double width,
    required double height,
    PdfPageImageFormat format = PdfPageImageFormat.jpeg,
    String? backgroundColor,
    Rect? cropRect,
    int quality = 100,
    bool forPrint = false,
    bool removeTempFile = true,
  }) async {
    return FakePdfPageImage(
      pageNumber: pageNumber,
      width: width.toInt(),
      height: height.toInt(),
      bytes: fakePngBytes,
    );
  }

  @override
  Future<PdfPageTexture> createTexture() =>
      throw UnimplementedError('テストではテクスチャ経路は使わない');

  @override
  Future<void> close() async {}

  @override
  bool operator ==(Object other) => identical(this, other);

  @override
  int get hashCode => identityHashCode(this);
}

class FakePdfDocument extends PdfDocument {
  FakePdfDocument({required int pagesCount})
      : super(sourceName: 'fake', id: 'fake-doc', pagesCount: pagesCount);

  @override
  Future<PdfPage> getPage(int pageNumber,
          {bool autoCloseAndroid = false}) async =>
      FakePdfPage(document: this, pageNumber: pageNumber);

  @override
  Future<void> close() async {}

  @override
  bool operator ==(Object other) => identical(this, other);

  @override
  int get hashCode => identityHashCode(this);
}

/// 実IO（ファイル読み書き・画像化）を進めるための待ち。
/// testWidgets の疑似非同期では実IOが進まないため、runAsync で
/// 実時間に逃がしてから pump で画面へ反映させる。
Future<void> flushIo(WidgetTester tester, {int times = 12}) async {
  for (var i = 0; i < times; i++) {
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)));
    await tester.pump();
  }
}

/// finder が見つかるまで実IOを進め続ける（見つからなければ呼び出し側の
/// expect で失敗として可視化される）。
Future<void> flushUntil(WidgetTester tester, Finder finder,
    {int maxTimes = 40}) async {
  for (var i = 0; i < maxTimes; i++) {
    if (finder.evaluate().isNotEmpty) return;
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }
}

/// flushUntil の時計進行つき版。スナックバーのように「前の表示が
/// 時間で閉じてから次が出る」表示を待つときに使う。
Future<void> flushUntilWithClock(WidgetTester tester, Finder finder,
    {int maxTimes = 25}) async {
  for (var i = 0; i < maxTimes; i++) {
    if (finder.evaluate().isNotEmpty) return;
    await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump(const Duration(seconds: 2));
  }
}

/// 実機では存在するプラグインの受け口をテスト用に用意する。
/// ReaderScreen の dispose が呼ぶ 読み上げ停止／画面常時ON解除 が
/// チャンネル不在で例外にならないようにするためのもの。
void mockPlatformPlugins() {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
      const MethodChannel('flutter_tts'), (call) async => 1);
  messenger.setMockMessageHandler(
    'dev.flutter.pigeon.wakelock_plus_platform_interface.WakelockPlusApi.toggle',
    (message) async =>
        const StandardMessageCodec().encodeMessage(<Object?>[null]),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('R-07 サインから開く：書類を読む→署名→置く→確定→送るシートまで通し',
      (tester) async {
    mockPlatformPlugins();
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final pdfBytes = await makePdf(['契約書テスト']);
    final tmp = await tester.runAsync(() => Directory.systemTemp.createTemp());
    final store = LibraryStore.withBase(tmp!);
    final doc = PdfDoc(
      id: 'sign1',
      title: '契約書',
      fileName: 'sign1.pdf',
      pageCount: 1,
    );
    store.docs.add(doc);
    await tester.runAsync(() async {
      await File(store.filePathOf(doc)).create(recursive: true);
      await File(store.filePathOf(doc)).writeAsBytes(pdfBytes);
    });

    ReaderScreen.debugOpenDocument =
        (path, password) async => FakePdfDocument(pagesCount: 1);
    addTearDown(() => ReaderScreen.debugOpenDocument = null);

    await tester.pumpWidget(MaterialApp(
      home: ReaderScreen(
        store: store,
        jobs: JobManager(),
        doc: doc,
        onImportImages: (_) async {},
        startWithSign: true,
      ),
    ));
    // まず書類を見せる。署名の画面は、読んでから自分で開く
    await flushUntil(tester, find.text('署名'));
    await tester.pump(const Duration(seconds: 5));
    expect(find.text('フォームと署名'), findsNothing);
    await tester.tap(find.text('署名'));
    await flushUntil(tester, find.text('フォームと署名'));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('フォームと署名'), findsOneWidget);

    // 「文字」で署名を作る
    await tester.tap(find.text('文字'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'テスト署名');
    await tester.pump();
    await tester.tap(find.text('この署名を使う'));
    await flushUntil(
        tester, find.text('署名を置く場所をタップしてください'));
    await tester.pump(const Duration(milliseconds: 500));

    // シートが閉じて、配置の案内が出る
    expect(find.text('フォームと署名'), findsNothing);
    expect(find.text('署名を置く場所をタップしてください'),
        findsOneWidget);

    // ページをタップして置き、確定で貼る
    await tester.tap(find.byType(Image).first, warnIfMissed: false);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('ここにサインする'));
    // 直行導線の仕上げ：「相手に返す」が出る（続きは return_flow_test.dart）
    await flushUntil(tester, find.text('相手に返す'));
    expect(find.text('相手に返す'), findsOneWidget);
    // 保存や印刷は、これまでどおり「送る」から選べる
    await tester.tap(find.text('送る'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    // 送信シートまで届く
    expect(find.text('共有する（印つき）'), findsOneWidget);
    expect(find.text('ファイルとして保存（印つき）'), findsOneWidget);

    // タイマーを残さず終わる
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('R-06 実行中に共有されたPDFが取り込まれて開く', (tester) async {
    mockPlatformPlugins();
    tester.view.physicalSize = const Size(900, 1600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final pdfBytes = await makePdf(['共有された契約書']);
    final root =
        await tester.runAsync(() => Directory.systemTemp.createTemp());
    final rootDir = root!;
    final docsRoot = Directory(path_lib.join(rootDir.path, 'documents'));
    await tester.runAsync(() => docsRoot.create(recursive: true));

    // path_provider を一時フォルダへ向ける
    const pathProviderChannel =
        MethodChannel('plugins.flutter.io/path_provider');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, (call) async {
      switch (call.method) {
        case 'getApplicationDocumentsDirectory':
        case 'getApplicationSupportDirectory':
        case 'getTemporaryDirectory':
          return docsRoot.path;
        default:
          return null;
      }
    });
    addTearDown(() => TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .setMockMethodCallHandler(pathProviderChannel, null));

    // 本棚に既存文書を1件仕込んでおく（サンプル取り込みを避ける）。
    // 実ファイルは置かない：本棚のサムネイル生成はファイルが無い文書では
    // 短絡し、テスト環境で動かない pdfx ネイティブ描画に入らない。
    final base = Directory(path_lib.join(docsRoot.path, 'pdf_no_kotae'));
    await tester.runAsync(() async {
      await base.create(recursive: true);
      final seed = LibraryStore.withBase(base);
      final d = PdfDoc(
        id: 'seed1',
        title: '既存の文書',
        fileName: 'seed1.pdf',
        pageCount: 1,
        lastOpenedAt: 100,
      );
      seed.docs.add(d);
      await seed.save();
    });

    // ネイティブ側がキャッシュへ置いた共有ファイルを模す
    final sharedFile =
        File(path_lib.join(rootDir.path, 'shared_src.pdf'));
    await tester.runAsync(() => sharedFile.writeAsBytes(pdfBytes));

    ReaderScreen.debugOpenDocument =
        (path, password) async => FakePdfDocument(pagesCount: 1);
    addTearDown(() => ReaderScreen.debugOpenDocument = null);

    await tester.pumpWidget(const PdfNoKotaeApp());
    await flushUntil(tester, find.text('既存の文書'));
    // 本棚が出て、既存文書が見える
    expect(find.text('既存の文書'), findsOneWidget);
    expect(find.byType(ReaderScreen), findsNothing);

    // 実行中の共有（ネイティブ→Dart の "onSharedFile"）を模す。
    // 応答は Dart 側の取り込み（実IO）完了まで返らないため、await すると
    // 疑似非同期ゾーンで固まる。投げっぱなしにして flush で進める。
    const codec = StandardMethodCodec();
    unawaited(TestDefaultBinaryMessengerBinding
        .instance.defaultBinaryMessenger
        .handlePlatformMessage(
      'pdf_no_kotae/intent',
      codec.encodeMethodCall(MethodCall('onSharedFile', sharedFile.path)),
      (_) {},
    ));
    await flushUntil(tester, find.byType(ReaderScreen));
    await tester.pump(const Duration(milliseconds: 500));

    // 取り込まれて、そのまま読む画面が開く
    expect(find.byType(ReaderScreen), findsOneWidget);

    await tester.pump(const Duration(seconds: 10));
    await tester.pumpWidget(const SizedBox());
  });
}
