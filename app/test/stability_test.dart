import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/core.dart';
import 'package:pdf_no_kotae/pdf_ops.dart';
import 'package:pdf_no_kotae/services.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart';

Future<List<int>> makePdf(int pages) async {
  final doc = PdfDocument();
  for (var i = 0; i < pages; i++) {
    final page = doc.pages.add();
    page.graphics.drawString(
        'page ${i + 1} stability test', PdfStandardFont(PdfFontFamily.helvetica, 14),
        bounds: const Rect.fromLTWH(10, 10, 500, 100));
  }
  final out = await doc.save();
  doc.dispose();
  return out;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('v1.5.0 安定性：ライブラリ保存の保全', () {
    test('save で正本とバックアップができ、load で戻る', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore.withBase(tmp);
      store.docs.add(PdfDoc(id: 'a', title: '文書A', fileName: 'a.pdf'));
      await store.save();
      // 2回目の保存で、前回の正本がバックアップへ退避される
      store.docs.add(PdfDoc(id: 'b', title: '文書B', fileName: 'b.pdf'));
      await store.save();

      final index = File('${tmp.path}/library.json');
      final backup = File('${tmp.path}/library.json.bak');
      expect(await index.exists(), isTrue);
      expect(await backup.exists(), isTrue);
      final bakRaw = jsonDecode(await backup.readAsString()) as List;
      expect(bakRaw.length, 1); // バックアップは1件時点の内容

      final store2 = LibraryStore.withBase(tmp);
      await store2.load();
      expect(store2.docs.length, 2);
    });

    test('正本が壊れていてもバックアップから復旧する', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore.withBase(tmp);
      store.docs.add(PdfDoc(id: 'a', title: '文書A', fileName: 'a.pdf'));
      await store.save();
      store.docs.add(PdfDoc(id: 'b', title: '文書B', fileName: 'b.pdf'));
      await store.save();
      // 正本を破損させる（書き込み中クラッシュの再現）
      await File('${tmp.path}/library.json')
          .writeAsString('{"broken": tru');

      final store2 = LibraryStore.withBase(tmp);
      await store2.load();
      // 従来は0件になっていた。バックアップ（1件）から復旧する
      expect(store2.docs.length, 1);
      expect(store2.docs.first.title, '文書A');
    });

    test('壊れた文書・注釈エントリはスキップし、読める分は残す', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final good = PdfDoc(
        id: 'good',
        title: '正常な文書',
        fileName: 'good.pdf',
        bookmarks: [0, 2],
        annotations: [
          Annotation(
              id: 'n1',
              page: 0,
              kind: AnnKind.highlight,
              rect: [0.1, 0.2, 0.3, 0.05]),
        ],
      ).toJson();
      // 注釈の一部が壊れた文書（未知の種類・rect不足）
      final mixed = PdfDoc(id: 'mix', title: '混在', fileName: 'mix.pdf')
          .toJson();
      mixed['annotations'] = [
        {
          'id': 'bad1',
          'page': 0,
          'kind': 'futureKind',
          'rect': [0, 0, 1, 1]
        },
        {'id': 'bad2', 'page': 0, 'kind': 'note', 'rect': 'notalist'},
        {
          'id': 'ok',
          'page': 1,
          'kind': 'note',
          'rect': [0.5], // rect 不足 → 4要素へ正規化される
          'text': 'メモ'
        },
      ];
      final broken = {'id': 123, 'title': '型が違う'}; // 必須項目が不正
      await File('${tmp.path}/library.json')
          .writeAsString(jsonEncode([good, mixed, broken]));

      final store = LibraryStore.withBase(tmp);
      await store.load();
      expect(store.docs.length, 2);
      expect(store.docs[0].annotations.length, 1);
      final mix = store.docs.firstWhere((d) => d.id == 'mix');
      expect(mix.annotations.length, 1);
      expect(mix.annotations.single.id, 'ok');
      expect(mix.annotations.single.rect.length, 4);
    });

    test('save が重なっても壊れない（直列化）', () async {
      final tmp = await Directory.systemTemp.createTemp();
      final store = LibraryStore.withBase(tmp);
      store.docs.add(PdfDoc(id: 'a', title: '文書A', fileName: 'a.pdf'));
      await Future.wait([store.save(), store.save(), store.save()]);
      final raw =
          jsonDecode(await File('${tmp.path}/library.json').readAsString());
      expect(raw, isList);
      expect((raw as List).length, 1);
    });
  });

  group('v1.5.0 安定性：原子的な書き込み', () {
    test('writeFileAtomically は内容を差し替え、一時ファイルを残さない',
        () async {
      final tmp = await Directory.systemTemp.createTemp();
      final f = File('${tmp.path}/doc.pdf');
      await f.writeAsBytes([1, 2, 3]);
      await writeFileAtomically(f, [9, 8, 7, 6]);
      expect(await f.readAsBytes(), [9, 8, 7, 6]);
      expect(await File('${f.path}.tmp').exists(), isFalse);
    });
  });

  group('v1.5.0 安定性：ページ画像キャッシュ', () {
    test('失敗した描画はキャッシュに残らず、次は描き直せる', () async {
      final cache = PageImageCache();
      var attempts = 0;
      Future<PageImage> flaky() async {
        attempts++;
        if (attempts == 1) throw StateError('render failed');
        return (Uint8List.fromList([1, 2, 3]), 1.0);
      }

      await expectLater(cache.get('k', flaky), throwsStateError);
      // 失敗が残っていれば同じ失敗が返る。残っていないので成功する
      final ok = await cache.get('k', flaky);
      expect(ok.$1, isNotNull);
      expect(attempts, 2);
    });

    test('バイト予算を超えたら古いものから捨てる', () async {
      final cache = PageImageCache(maxEntries: 100, maxBytes: 10);
      Future<PageImage> big() async =>
          (Uint8List.fromList(List.filled(8, 1)), 1.0);
      await cache.get('a', big);
      await cache.get('b', big);
      await cache.get('c', big);
      // 合計24バイト > 予算10バイト。最新(c)は残り、古いものは捨てられる
      expect(cache.contains('c'), isTrue);
      expect(cache.length, lessThan(3));
    });
  });

  group('v1.5.0 安定性：PdfOps のガード', () {
    test('deletePages は範囲外の指定を無視する', () async {
      final bytes = await makePdf(3);
      final out = await PdfOps.deletePages(bytes, {0, 99, -1});
      final info = await PdfOps.info(out);
      expect(info.pageCount, 2);
    });

    test('extractTextsIsolated は同期版と同じ結果を返す', () async {
      final bytes = await makePdf(2);
      final sync = await PdfOps.extractTexts(bytes);
      final iso = await PdfOps.extractTextsIsolated(bytes);
      expect(iso, sync);
      expect(iso[0], contains('stability'));
    });
  });
}
