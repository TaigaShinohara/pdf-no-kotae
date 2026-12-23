// 厳しめレビュー（v1.7.1）で見つけた、画面と保存まわりの不具合の回帰テスト
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pdf_no_kotae/about.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/page_ops.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:pdf_no_kotae/reader.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:pdf_no_kotae/shelf.dart';
import 'package:pdf_no_kotae/tool_sheet.dart';

import 'release_fix_test.dart'
    show FakePdfDocument, flushIo, flushUntil, makePdf, mockPlatformPlugins;

Future<LibraryStore> newStore() async {
  final store =
      LibraryStore.withBase(await Directory.systemTemp.createTemp('strict'));
  for (final d in [
    store.filesDir,
    store.textsDir,
    store.exportsDir,
  ]) {
    await d.create(recursive: true);
  }
  return store;
}

void setScreen(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

Future<(LibraryStore, PdfDoc, JobManager)> openReader(WidgetTester tester,
    {int pages = 3, int viewMode = 0, List<Annotation>? annotations}) async {
  mockPlatformPlugins();
  ReaderScreen.debugOpenDocument =
      (path, password) async => FakePdfDocument(pagesCount: pages);
  addTearDown(() => ReaderScreen.debugOpenDocument = null);
  final jobs = JobManager();
  addTearDown(jobs.dispose);
  late LibraryStore store;
  late PdfDoc doc;
  await tester.runAsync(() async {
    store = await newStore();
    doc = await store.registerBytes(
        await makePdf([for (var i = 0; i < pages; i++) 'PAGE${i + 1}']),
        '契約書');
    doc
      ..pageCount = pages
      ..viewMode = viewMode
      ..annotations = annotations ?? [];
  });
  await tester.pumpWidget(MaterialApp(
    home: ReaderScreen(
      store: store,
      jobs: jobs,
      doc: doc,
      onImportImages: (_) async {},
    ),
  ));
  await flushUntil(tester, find.byType(Image));
  await flushIo(tester, times: 4);
  return (store, doc, jobs);
}

/// 残ったタイマー（バーの自動非表示など）を流して終わる
Future<void> closeReader(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  await tester.pump(const Duration(seconds: 10));
}

/// シートの出入りが終わるまで進める
Future<void> settle(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

Future<void> openTool(WidgetTester tester, String label) async {
  await tester.tap(find.text('その他').first);
  await settle(tester);
  final item =
      find.descendant(of: find.byType(ToolSheet), matching: find.text(label));
  await tester.ensureVisible(item);
  await tester.pump(const Duration(milliseconds: 300));
  await tester.tap(item);
}

Future<void> startWriting(WidgetTester tester) async {
  await tester.tap(find.text('書く'));
  await tester.pump(const Duration(milliseconds: 500));
}

void expectOnScreen(WidgetTester tester, Finder finder) {
  final screen = Offset.zero & (tester.view.physicalSize);
  final rect = tester.getRect(finder);
  expect(screen.contains(rect.topLeft) && screen.contains(rect.bottomRight),
      isTrue,
      reason: '$finder が画面の外：$rect');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('ページの外の余白でも、バーを出し入れできる', (tester) async {
    setScreen(tester, const Size(360, 800));
    await openReader(tester);
    final shown = find.text('その他').evaluate().isNotEmpty;
    for (final want in [!shown, shown]) {
      await tester.tapAt(const Offset(180, 610)); // ページの下の余白
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.text('その他').evaluate().isNotEmpty, want);
    }
    // ページの上は、これまでどおり1回のタップで1回だけ切り替わる
    await tester.tapAt(const Offset(180, 400));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('その他').evaluate().isNotEmpty, !shown);
    await closeReader(tester);
  });

  group('書く', () {
    // 0=横めくり 1=縦めくり 2=連続
    for (final mode in [0, 1, 2]) {
      testWidgets('なぞると印が付き、ページは動かない（表示$mode）', (tester) async {
        setScreen(tester, const Size(360, 640));
        final (_, doc, _) = await openReader(tester, viewMode: mode);
        await startWriting(tester);
        // 指の動きを細かく送る（1回で飛ばすと、ページ送りとの競合が出ない）
        for (final d in const [Offset(150, 0), Offset(20, 120)]) {
          await tester.timedDragFrom(
              const Offset(90, 200), d, const Duration(milliseconds: 300));
          await tester.pump(const Duration(milliseconds: 400));
        }
        expect(doc.annotations, hasLength(2));
        // 触れた位置から始まる（先頭の文字が欠けない）
        expect(doc.annotations.first.rect[2], greaterThan(0.4));
        // まっすぐ横になぞっても、見える太さになる
        expect(doc.annotations.first.rect[3], greaterThan(0.015));
        expect(doc.annotations.map((a) => a.page), everyElement(0));
        expect(doc.lastPage, 0);
        await flushIo(tester, times: 2);
        await closeReader(tester);
      });
    }

    for (final size in const [Size(320, 568), Size(360, 640), Size(412, 915)]) {
      testWidgets('「1つ戻す」「終わる」が画面内にあり、効く（$size）',
          (tester) async {
        setScreen(tester, size);
        final old = Annotation(
            id: 'old',
            page: 0,
            kind: AnnKind.highlight,
            rect: const [0, 0, 0.1, 0.1]);
        final (_, doc, _) = await openReader(tester, annotations: [old]);
        await startWriting(tester);
        expectOnScreen(tester, find.text('1つ戻す'));
        expectOnScreen(tester, find.text('終わる'));
        // 前から付いている印は、「1つ戻す」で消えない
        await tester.tap(find.text('1つ戻す'));
        await tester.pump();
        expect(doc.annotations, hasLength(1));

        await tester.timedDragFrom(const Offset(90, 200), const Offset(100, 4),
            const Duration(milliseconds: 300));
        await tester.pump();
        expect(doc.annotations, hasLength(2));
        await tester.tap(find.text('1つ戻す'));
        await tester.pump();
        expect(doc.annotations.single.id, 'old');
        await tester.tap(find.text('終わる'));
        await tester.pump(const Duration(milliseconds: 400));
        expect(find.text('1つ戻す'), findsNothing);
        await flushIo(tester, times: 2);
        await closeReader(tester);
      });
    }

    testWidgets('メモを触ると本文が読め、消せる', (tester) async {
      setScreen(tester, const Size(412, 915));
      final (_, doc, _) = await openReader(tester, annotations: [
        Annotation(
            id: 'n',
            page: 0,
            kind: AnnKind.note,
            rect: const [0.5, 0.5, 0, 0],
            text: '金額を確認する'),
      ]);
      await tester.tapAt(tester.getCenter(find.byType(Image).first));
      await settle(tester);
      expect(find.text('金額を確認する'), findsOneWidget);
      await tester.tap(find.text('メモを消す'));
      await settle(tester);
      expect(doc.annotations, isEmpty);
      await flushIo(tester, times: 2);
      await closeReader(tester);
    });
  });

  group('署名', () {
    Future<void> makeSignature(WidgetTester tester) async {
      await tester.tap(find.text('署名'));
      await flushUntil(tester, find.text('フォームと署名'));
      await settle(tester);
      await tester.tap(find.text('文字'));
      await tester.pump();
      await tester.enterText(find.byType(TextField).last, 'テスト');
      await tester.pump();
      await tester.ensureVisible(find.text('この署名を使う'));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('この署名を使う'));
      await flushUntil(tester, find.text('署名を置く場所をタップしてください'));
      await settle(tester);
    }

    testWidgets('置く→動かす→大きさを変える→確定→元に戻す', (tester) async {
      setScreen(tester, const Size(412, 915));
      // 端での「戻る」を止める範囲（null は解除）
      final kept = <Object?>[];
      const gestures = MethodChannel('pdf_no_kotae/gestures');
      tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(gestures, (c) async {
        kept.add(c.arguments);
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger
          .setMockMethodCallHandler(gestures, null));
      final (store, doc, _) = await openReader(tester);
      final file = File(store.filePathOf(doc));
      final original = file.readAsBytesSync();
      await makeSignature(tester);
      expect(find.text('ここにサインする'), findsNothing);

      final body = find.byKey(const ValueKey('signature_body'));
      await tester.tapAt(tester.getCenter(find.byType(Image).first));
      await tester.pump(const Duration(milliseconds: 400));
      // 置いただけでは、まだ書き込まない
      expect(file.readAsBytesSync(), original);
      final placed = tester.getRect(body);

      await tester.timedDrag(
          body, const Offset(60, 90), const Duration(milliseconds: 300));
      await tester.pump();
      final moved = tester.getRect(body);
      expect(moved.top, greaterThan(placed.top + 50));
      expect(moved.size.width, closeTo(placed.width, 0.5));
      expect(doc.lastPage, 0);

      // 1回の描画の間に指の動きが何度も届いても、取りこぼさない
      final finger = await tester.startGesture(tester.getCenter(body));
      for (var i = 0; i < 12; i++) {
        await finger.moveBy(const Offset(0, -5));
      }
      await finger.up();
      await tester.pump();
      expect(tester.getRect(body).top, lessThan(moved.top - 35));

      await tester.timedDrag(find.byKey(const ValueKey('signature_handle')),
          const Offset(-20, 0), const Duration(milliseconds: 200));
      await tester.pump();
      expect(tester.getSize(body).width, lessThan(moved.width));
      // 署名の範囲では「戻る」を止め、確定したら元に戻す
      final area = (kept.last as List).cast<int>();
      final ratio = tester.view.devicePixelRatio;
      expect(area[2], greaterThan(tester.getRect(body).right * ratio));

      // 署名の外をなぞっても、何も起きない
      await tester.timedDragFrom(const Offset(60, 200), const Offset(80, 0),
          const Duration(milliseconds: 200));
      await tester.pump();
      expect(doc.annotations, isEmpty);

      await tester.tap(find.text('ここにサインする'));
      await flushUntil(tester, find.text('元に戻す'));
      await tester.pump(const Duration(milliseconds: 700));
      expect(kept.last, isNull);
      expect(listEquals(file.readAsBytesSync(), original), isFalse);
      await tester.tap(find.text('元に戻す'));
      await flushUntil(tester, find.text('署名を取り消しました'));
      expect(file.readAsBytesSync(), original);
      await closeReader(tester);
    });

    testWidgets('「やめる」で何も書き込まない', (tester) async {
      setScreen(tester, const Size(360, 640));
      final (store, doc, _) = await openReader(tester);
      final original = File(store.filePathOf(doc)).readAsBytesSync();
      await makeSignature(tester);
      await tester.tapAt(tester.getCenter(find.byType(Image).first));
      await tester.pump(const Duration(milliseconds: 400));
      expectOnScreen(tester, find.text('ここにサインする'));
      await tester.tap(find.text('やめる'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byKey(const ValueKey('signature_body')), findsNothing);
      expect(File(store.filePathOf(doc)).readAsBytesSync(), original);
      await closeReader(tester);
    });
  });

  group('保存', () {
    test('同じ文書の書き換えは順番に行い、どちらの結果も残る', () async {
      final store = await newStore();
      final doc = await store.registerBytes([0], '順番');
      await Future.wait([
        store.rewriteFile(doc, (b) async {
          await Future<void>.delayed(const Duration(milliseconds: 40));
          return [...b, 1];
        }),
        store.rewriteFile(doc, (b) async => [...b, 2]),
      ]);
      expect(await File(store.filePathOf(doc)).readAsBytes(), [0, 1, 2]);
      // 途中の失敗は、次の書き換えを止めない
      await expectLater(
          store.rewriteFile(doc, (_) async => throw StateError('x')),
          throwsStateError);
      await store.rewriteFile(doc, (b) async => [...b, 3]);
      expect(await File(store.filePathOf(doc)).readAsBytes(), [0, 1, 2, 3]);
    });

    test('「消す」と、成果物・控えの題名・文字まで残らない', () async {
      final store = await newStore();
      final keep = await store.registerBytes([1], '残す文書');
      final doc = await store.registerBytes([1], 'ひみつの文書');
      await store.saveTexts(doc.id, {0: 'ひみつの本文'});
      final now = await store.exportFile(doc, 'ひみつの文書.txt');
      await now.writeAsString('ひみつの本文');
      // 以前の版は、exports の直下に置いていた
      final legacy = File(p.join(store.exportsDir.path, 'ひみつの文書.docx'));
      await legacy.writeAsString('ひみつの本文');
      doc.lastJobOutputs = [now.path, legacy.path];
      await store.save();
      await store.save();
      final keepOut = await store.exportFile(keep, '残す文書.txt');
      await keepOut.writeAsString('残す');

      await store.remove(doc);
      final base = store.filesDir.parent;
      await for (final f in base.list(recursive: true)) {
        expect(f.path, isNot(contains('ひみつ')));
        if (f is File) {
          expect(await f.readAsString(), isNot(contains('ひみつ')),
              reason: f.path);
        }
      }
      expect(await keepOut.exists(), isTrue);
      // 裏で動いていた処理が、後から書き戻せない
      await store.saveTexts(doc.id, {0: 'ひみつの本文'});
      expect(await store.loadTexts(doc.id), isEmpty);
      await expectLater(
          store.rewriteFile(doc, (b) async => b), throwsStateError);
    });

    test('パスワード付きの文書は、外した一時コピーで描き、直後に消す', () async {
      // Android の描画部品はパスワードを無視するため、外してから渡す
      final locked = File(p.join(Directory.systemTemp.createTempSync().path,
          'locked.pdf'));
      addTearDown(() => locked.parent.deleteSync(recursive: true));
      const provider = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
          provider, (_) async => locked.parent.path);
      addTearDown(() => messenger.setMockMethodCallHandler(provider, null));
      await locked.writeAsBytes(await PdfOps.setPassword(
          File('assets/sample.pdf').readAsBytesSync(),
          newPassword: 'test-pw'));
      late File copy;
      final pages = await withUnlockedCopy(locked.path, 'test-pw', (f) async {
        copy = f;
        final bytes = await f.readAsBytes();
        expect(await PdfOps.needsPassword(bytes), isFalse);
        return (await PdfOps.info(bytes)).pageCount;
      });
      expect(pages, 3);
      expect(copy.existsSync(), isFalse);
      // 開くのに失敗しても残さない。違うパスワードなら開かない
      await expectLater(
          withUnlockedCopy(locked.path, 'test-pw', (f) async {
            copy = f;
            throw StateError('open');
          }),
          throwsStateError);
      expect(copy.existsSync(), isFalse);
      await expectLater(
          withUnlockedCopy(locked.path, 'wrong', (f) async => 0),
          throwsA(anything));
      expect(await PdfOps.needsPassword(locked.readAsBytesSync()), isTrue);
    });

    test('化けた文字は本文として扱わない（文字化に案内する）', () {
      // macOS が作ったPDFから、実際に取り出された文字
      expect(looksGarbled('1\r\nϖʔδ໨ͷ\r\n1\r\nߦɿܖ໿ॻͷຊจͰ͢\r\n10,000'),
          isTrue);
      for (final text in [
        '1ページ目の1行：契約書の本文です。金額は10,000円。',
        'Žluťoučký kůň – déjà vu, Tiếng Việt',
        'Съешь ещё этих мягких французских булок',
        'Ελληνικά, Русский, العربية, עברית, ไทย, ລາວ, हिन्दी, 한국어',
        'α, β, γ と Δx の関係',
        '',
      ]) {
        expect(looksGarbled(text), isFalse, reason: text);
      }
    });

    test('題名に / があっても、一括変換できる', () async {
      final store = await newStore();
      final doc =
          await store.registerBytes(await makePdf(['HELLO']), 'スキャン 12/23');
      doc.pageCount = 1;
      for (final f in [BatchFormat.text, BatchFormat.word]) {
        final r = await BatchConvert.convertOne(store, doc, f);
        expect(r.failed, isFalse, reason: r.note);
        expect(File(r.outputs.single).existsSync(), isTrue);
        expect(p.basenameWithoutExtension(r.outputs.single), 'スキャン 12-23');
      }
    });

    test('ファイル名：使えない文字・長すぎる題名・空の題名', () {
      expect(safeFileName('a/b\\c:d*e?"<>|'), 'a-b-c-d-e-----');
      expect(safeFileName('../../etc'), isNot(contains('/')));
      expect(safeFileName('...'), '文書');
      expect(safeFileName('  '), '文書');
      expect(safeFileName('あ' * 300).length, 50);
    });
  });

  group('ページ操作', () {
    Future<(LibraryStore, PdfDoc)> openOps(WidgetTester tester) async {
      setScreen(tester, const Size(412, 915));
      late LibraryStore store;
      late PdfDoc doc;
      await tester.runAsync(() async {
        store = await newStore();
        doc = await store.registerBytes(
            await makePdf(['PAGE1', 'PAGE2', 'PAGE3']), '資料');
        doc
          ..pageCount = 3
          ..lastPage = 1
          ..bookmarks = [1, 2]
          ..annotations = [
            for (var i = 0; i < 3; i++)
              Annotation(
                  id: 'a$i',
                  page: i,
                  kind: AnnKind.highlight,
                  rect: const [0.1, 0.2, 0.3, 0.05])
          ];
        await store.saveTexts(doc.id, {0: 'OCR1', 1: 'OCR2', 2: 'OCR3'});
      });
      await tester.pumpWidget(
          MaterialApp(home: PageOpsScreen(store: store, doc: doc)));
      await flushIo(tester, times: 3);
      return (store, doc);
    }

    Future<void> run(WidgetTester tester, String op, String confirm) async {
      await tester.tap(find.text('2'));
      await tester.pump();
      await tester.tap(find.text(op));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text(confirm).last);
      await tester.pump(const Duration(milliseconds: 400));
      await flushUntil(tester, find.text('保存しました'));
    }

    testWidgets('移動：印・しおり・文字・読んだ位置がページに付いてくる',
        (tester) async {
      final (store, doc) = await openOps(tester);
      await run(tester, '前へ', '移動する');
      expect({for (final a in doc.annotations) a.id: a.page},
          {'a0': 1, 'a1': 0, 'a2': 2});
      expect(doc.bookmarks, [0, 2]);
      expect(doc.lastPage, 0);
      final texts = await tester.runAsync(() => store.loadTexts(doc.id));
      expect(texts, {0: 'OCR2', 1: 'OCR1', 2: 'OCR3'});
    });

    testWidgets('削除：消えるのは、そのページの印だけ', (tester) async {
      final (store, doc) = await openOps(tester);
      await run(tester, '消す', '消す');
      expect({for (final a in doc.annotations) a.id: a.page},
          {'a0': 0, 'a2': 1});
      expect(doc.bookmarks, [1]);
      expect(doc.pageCount, 2);
      final texts = await tester.runAsync(() => store.loadTexts(doc.id));
      expect(texts, {0: 'OCR1', 1: 'OCR3'});
    });

    testWidgets('回転：印も一緒に回る', (tester) async {
      final (_, doc) = await openOps(tester);
      await run(tester, '回転', '回転する');
      final r = doc.annotations.firstWhere((a) => a.id == 'a1').rect;
      final want = [0.75, 0.1, 0.05, 0.3];
      for (var i = 0; i < 4; i++) {
        expect(r[i], closeTo(want[i], 1e-9));
      }
      expect(doc.annotations.firstWhere((a) => a.id == 'a0').rect,
          [0.1, 0.2, 0.3, 0.05]);
    });

    testWidgets('抜き出し：印と題名が付いた新しい文書になる', (tester) async {
      final (store, _) = await openOps(tester);
      await tester.tap(find.text('3'));
      await tester.pump();
      await tester.tap(find.text('抜き出し'));
      await flushUntil(tester, find.text('抜き出したPDFを本棚に置きました'));
      final nd = store.docs.last;
      expect(nd.title, '資料（抜き出し）');
      expect(nd.pageCount, 1);
      expect(nd.annotations.map((a) => (a.id, a.page)), [('a2', 0)]);
    });
  });

  group('小さい画面', () {
    Future<LibraryStore> pumpShelf(WidgetTester tester) async {
      late LibraryStore store;
      await tester.runAsync(() async {
        store = await newStore();
        for (var i = 0; i < 6; i++) {
          final d = await store.registerBytes([0], '文書$i');
          d
            ..pageCount = 4
            ..lastPage = 1
            ..lastOpenedAt = 100 + i;
        }
        store.docs.last
          ..lastJobNote = '変換が終わりました'
          ..lastJobOutputs = ['/x/a.txt'];
      });
      await tester.pumpWidget(MaterialApp(
        home: ShelfScreen(
          store: store,
          jobs: JobManager(),
          onOpenDoc: (_) {},
          onImportImages: (_) async {},
        ),
      ));
      await tester.pump();
      return store;
    }

    for (final size in const [Size(360, 640), Size(800, 360)]) {
      testWidgets('本棚の一番下と、長押しメニューの「消す」に届く（$size）',
          (tester) async {
        setScreen(tester, size);
        final store = await pumpShelf(tester);
        final last = find.text('文書0');
        await tester.scrollUntilVisible(last, 120,
            scrollable: find.byType(Scrollable).first);
        await tester.pump();
        await tester.longPress(last);
        await settle(tester);
        final delete = find.text('消す');
        await tester.ensureVisible(delete);
        await tester.pump(const Duration(milliseconds: 300));
        expectOnScreen(tester, delete);
        await tester.tap(delete);
        await settle(tester);
        await tester.tap(find.widgetWithText(FilledButton, '消す'));
        await flushIo(tester);
        expect(store.docs.map((d) => d.title), isNot(contains('文書0')));
        expect(tester.takeException(), isNull);
      });

      testWidgets('道具シートの最後の項目に届く（$size）', (tester) async {
        setScreen(tester, size);
        await openReader(tester);
        await tester.tap(find.text('その他').first);
        await settle(tester);
        final sheet = find.byType(ToolSheet);
        expect(sheet, findsOneWidget);
        final items = find.descendant(of: sheet, matching: find.byType(Text));
        await tester.ensureVisible(items.last);
        await tester.pump(const Duration(milliseconds: 300));
        expectOnScreen(tester, items.last);
        expect(tester.takeException(), isNull);
        await closeReader(tester);
      });
    }

    testWidgets('続きカード：完了の印が見え、長押しでメニューが出る',
        (tester) async {
      setScreen(tester, const Size(412, 915));
      await pumpShelf(tester);
      expect(find.text('続きを読む'), findsOneWidget);
      expect(find.text('変換が終わりました'), findsOneWidget);
      await tester.longPress(find.text('続きを読む'));
      await settle(tester);
      expect(find.text('名前を変える'), findsOneWidget);
    });
  });

  testWidgets('変換が終わると、読む画面にそのまま知らせが出る', (tester) async {
    setScreen(tester, const Size(412, 915));
    final (_, doc, jobs) = await openReader(tester);
    await openTool(tester, '変換');
    await settle(tester);
    await tester.tap(find.text('テキストにする'));
    await flushUntil(tester, find.byType(SnackBar));
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.byType(SnackBar), findsOneWidget);
    expect(jobs.jobForDoc(doc.id), isNull);
    await flushIo(tester, times: 2);
    await closeReader(tester);
  });

  test('表示する版数・プライバシーポリシーが、正本と一致する', () {
    final version = RegExp(r'^version: ([\d.]+)\+', multiLine: true)
        .firstMatch(File('pubspec.yaml').readAsStringSync())!
        .group(1);
    expect(appVersionLabel, version);
    String plain(String s) =>
        s.replaceAll(RegExp(r'[#*\s]'), '');
    expect(plain(File('../docs/PRIVACY_POLICY.md').readAsStringSync()),
        contains(plain(privacyPolicyText.split('\n').skip(1).join('\n'))));
  });

  test('エラー文は自然な日本語になる', () {
    expect(friendlyErrorMessage('送れませんでした'), '送れませんでした。もう一度試してください。');
    for (final f in Directory('lib').listSync().whereType<File>()) {
      for (final m in RegExp(r"friendlyErrorMessage\('([^']*)'\)")
          .allMatches(f.readAsStringSync())) {
        expect(m.group(1), endsWith('ませんでした'), reason: f.path);
      }
    }
  });
}
