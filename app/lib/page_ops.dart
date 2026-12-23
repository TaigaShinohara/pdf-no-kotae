import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'core.dart';
import 'pdf_ops.dart';
import 'services.dart';

/// ページ操作の実行前確認に出す文面（UX-01）。
/// 一緒に消える印がある時と、取り消せない時だけ、その旨を先に伝える。
String pageOpConfirmMessage({
  required String actionDescription,
  int lostAnnotationCount = 0,
  bool irreversible = false,
}) =>
    [
      actionDescription,
      if (lostAnnotationCount > 0) 'このページに付けた印（$lostAnnotationCount件）も消えます。',
      if (irreversible) 'この操作は取り消せません。',
    ].join('\n');

/// ページ操作画面：サムネイル一覧から選んで 回転／削除／並べ替え／抽出
class PageOpsScreen extends StatefulWidget {
  const PageOpsScreen({
    super.key,
    required this.store,
    required this.doc,
    this.password,
  });

  final LibraryStore store;
  final PdfDoc doc;
  final String? password;

  @override
  State<PageOpsScreen> createState() => _PageOpsScreenState();
}

class _PageOpsScreenState extends State<PageOpsScreen> {
  final Set<int> _selected = {};
  bool _busy = false;
  // サムネイルの Future はページごとにキャッシュする（本棚と同じ方式）。
  // 毎ビルド作り直すと再描画が繰り返され、失敗した Future が漏れるため。
  final Map<int, Future<List<int>?>> _thumbs = {};

  Future<List<int>?> _thumbFor(int pageNumber) {
    return _thumbs.putIfAbsent(pageNumber, () async {
      // ファイルが無い時はレンダリングしない（本棚の _thumb と同じガード）
      if (!File(path).existsSync()) return null;
      try {
        return await PageRenderer.renderPagePng(path, pageNumber,
            password: widget.password, scale: 0.3);
      } catch (_) {
        return null;
      }
    });
  }

  LibraryStore get store => widget.store;
  PdfDoc get doc => widget.doc;
  String get path => store.filePathOf(doc);

  Future<List<int>> _bytes() => File(path).readAsBytes();

  /// 文書を書き換える操作の実行前確認（UX-01）。
  /// 本棚の文書削除と同じダイアログ形式に揃える。
  Future<bool> _confirmOp({
    required String title,
    required String actionLabel,
    required String actionDescription,
    int lostAnnotationCount = 0,
    bool irreversible = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(pageOpConfirmMessage(
          actionDescription: actionDescription,
          lostAnnotationCount: lostAnnotationCount,
          irreversible: irreversible,
        )),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: Text(actionLabel)),
        ],
      ),
    );
    return ok == true;
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 文書を書き換える。[pageMap] は元のページ番号→新しい番号（消えたら null）。
  /// 印・しおり・文字化の結果も、同じページに付いたまま移す。
  Future<bool> _apply(Future<List<int>> Function(List<int>) op,
      {int? Function(int old)? pageMap, VoidCallback? onApplied}) async {
    setState(() => _busy = true);
    try {
      final out = (await store.rewriteFile(doc, op))!;
      final info = await PdfOps.info(out, password: widget.password);
      doc.pageCount = info.pageCount;
      if (pageMap != null) {
        doc.remapPages(pageMap);
        await _remapTexts(out, pageMap);
      }
      onApplied?.call();
      doc.lastPage = doc.lastPage.clamp(0, doc.pageCount - 1);
      await store.save();
      _selected.clear();
      _thumbs.clear(); // ページ構成が変わったのでサムネイルを作り直す
      _toast('保存しました');
      return true;
    } catch (_) {
      _toast(friendlyErrorMessage('保存できませんでした'));
      return false;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 文字のデータ（検索・読み上げ用）を新しい並びに合わせる。
  /// 文字化（OCR）の結果は作り直しに時間がかかるため、捨てずに移す。
  Future<void> _remapTexts(
      List<int> out, int? Function(int old) pageMap) async {
    final old = await store.loadTexts(doc.id);
    if (old.isEmpty) return;
    final moved = <int, String>{
      for (final e in old.entries) ?pageMap(e.key): e.value
    };
    if (moved.length < doc.pageCount) {
      // 新しく入ったページの文字を足す
      final fresh =
          await PdfOps.extractTextsIsolated(out, password: widget.password);
      for (final e in fresh.entries) {
        moved.putIfAbsent(e.key, () => e.value);
      }
    }
    await store.saveTexts(doc.id, moved);
  }

  Future<void> _rotate() async {
    if (_selected.length != 1) return;
    final ok = await _confirmOp(
      title: 'ページを回転しますか？',
      actionLabel: '回転する',
      actionDescription: '選択したページを右へ90°回します。',
    );
    if (!ok) return;
    final page = _selected.first;
    await _apply(
      (b) => PdfOps.rotatePage(b, page, password: widget.password),
      onApplied: () => doc.annotations = [
        for (final a in doc.annotations) a.page == page ? a.rotatedRight() : a
      ],
    );
  }

  Future<void> _delete() async {
    if (_selected.isEmpty) return;
    if (_selected.length >= doc.pageCount) {
      _toast('全部のページは消せません');
      return;
    }
    final ok = await _confirmOp(
      title: 'ページを消しますか？',
      actionLabel: '消す',
      actionDescription: '選択した${_selected.length}ページを消します。',
      lostAnnotationCount:
          doc.annotations.where((a) => _selected.contains(a.page)).length,
      irreversible: true,
    );
    if (!ok) return;
    final gone = {..._selected};
    await _apply(
      (b) => PdfOps.deletePages(b, gone, password: widget.password),
      pageMap: (old) => gone.contains(old)
          ? null
          : old - gone.where((g) => g < old).length,
    );
  }

  Future<void> _move(int delta) async {
    if (_selected.length != 1) return;
    final cur = _selected.first;
    final next = cur + delta;
    if (next < 0 || next >= doc.pageCount) return;
    final ok = await _confirmOp(
      title: 'ページを移動しますか？',
      actionLabel: '移動する',
      actionDescription: '選択したページを${delta < 0 ? '前' : '後'}へ移動します。',
    );
    if (!ok) return;
    final order = List<int>.generate(doc.pageCount, (i) => i);
    order.removeAt(cur);
    order.insert(next, cur);
    final moved = await _apply(
      (b) => PdfOps.reorderPages(b, order, password: widget.password),
      pageMap: order.indexOf,
    );
    if (moved && mounted) setState(() => _selected.add(next));
  }

  /// 挿入位置：選択中ページの直後（未選択なら末尾）
  int get _insertIndex =>
      _selected.isEmpty ? doc.pageCount : _selected.reduce((a, b) => a > b ? a : b) + 1;

  // ---------- ページ挿入（F26） ----------

  /// [at] の位置に、増えた枚数だけページが入った時の付け替え。
  /// 枚数は書き換え後に決まる（別PDFの挿入）ため、保存後のページ数から求める
  int? Function(int) _shiftFrom(int at) {
    final before = doc.pageCount;
    return (old) => old < at ? old : old + doc.pageCount - before;
  }

  Future<void> _insertBlank() async {
    final at = _insertIndex;
    final ok = await _confirmOp(
      title: '空白ページを挿入しますか？',
      actionLabel: '挿入する',
      actionDescription: '${at + 1}ページ目の位置に空白ページを1枚入れます。',
    );
    if (!ok) return;
    await _apply((b) => PdfOps.insertBlankPages(b, at,
        password: widget.password), pageMap: _shiftFrom(at));
  }

  Future<void> _insertImages() async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.image, allowMultiple: true);
    if (result == null) return;
    final images = <List<int>>[];
    for (final f in result.files) {
      if (f.path == null) continue;
      final file = File(f.path!);
      images.add(await file.readAsBytes());
      await deleteTempCopy(file);
    }
    if (images.isEmpty || !mounted) return;
    final at = _insertIndex;
    final ok = await _confirmOp(
      title: '画像を挿入しますか？',
      actionLabel: '挿入する',
      actionDescription: '${at + 1}ページ目の位置に画像${images.length}枚をページとして入れます。',
    );
    if (!ok) return;
    await _apply((b) => PdfOps.insertImagePages(b, images, at,
        password: widget.password), pageMap: _shiftFrom(at));
  }

  Future<void> _insertPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['pdf'],
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;
    final pathPicked = result.files.first.path;
    if (pathPicked == null) return;
    final picked = File(pathPicked);
    final otherBytes = await picked.readAsBytes();
    await deleteTempCopy(picked);
    if (await PdfOps.needsPassword(otherBytes)) {
      _toast('パスワード付きのPDFは挿入できません');
      return;
    }
    if (!mounted) return;
    final at = _insertIndex;
    final ok = await _confirmOp(
      title: '別のPDFを挿入しますか？',
      actionLabel: '挿入する',
      actionDescription: '${at + 1}ページ目の位置に、選んだPDFの全ページを入れます。',
    );
    if (!ok) return;
    await _apply((b) => PdfOps.insertPdfPages(b, otherBytes, at,
        password: widget.password), pageMap: _shiftFrom(at));
  }

  // ---------- 飾り付け（F28 透かし／F29 ページ番号／F30 スタンプ） ----------

  Future<void> _watermark() async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('透かしを入れる'),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: const InputDecoration(
              labelText: '透かしの文字', hintText: '例：社外秘'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text.trim()),
              child: const Text('入れる')),
        ],
      ),
    );
    if (text == null || text.isEmpty) return;
    final img = await PdfOps.renderWatermarkImage(text);
    await _apply(
      (b) => PdfOps.addWatermark(b, img.png, password: widget.password),
    );
  }

  Future<void> _pageNumbers() async {
    final position = await showDialog<PageNumberPosition>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('ページ番号の位置'),
        children: [
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, PageNumberPosition.bottomCenter),
            child: const Text('下の真ん中'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, PageNumberPosition.bottomRight),
            child: const Text('下の右'),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, PageNumberPosition.bottomLeft),
            child: const Text('下の左'),
          ),
        ],
      ),
    );
    if (position == null) return;
    await _apply(
      (b) => PdfOps.addPageNumbers(b,
          position: position, password: widget.password),
    );
  }

  Future<void> _stamp() async {
    if (_selected.isEmpty) {
      _toast('スタンプを押すページを先に選んでください');
      return;
    }
    const labels = ['確認済', '重要', '回覧', '済', '承認'];
    final label = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('スタンプを選ぶ'),
        children: [
          for (final l in labels)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, l),
              child: Text(l),
            ),
        ],
      ),
    );
    if (label == null) return;
    final img = await PdfOps.renderStampImage(label);
    final targets = {..._selected};
    await _apply(
      (b) => PdfOps.stampOnPages(b, img.png, targets,
          password: widget.password),
    );
  }

  Future<void> _onMenuSelected(String value) async {
    switch (value) {
      case 'insertBlank':
        await _insertBlank();
      case 'insertImage':
        await _insertImages();
      case 'insertPdf':
        await _insertPdf();
      case 'watermark':
        await _watermark();
      case 'pageNumbers':
        await _pageNumbers();
      case 'stamp':
        await _stamp();
    }
  }

  Future<void> _extract() async {
    if (_selected.isEmpty) return;
    setState(() => _busy = true);
    try {
      final pages = _selected.toList()..sort();
      final out = await PdfOps.extractPages(await _bytes(), pages,
          password: widget.password);
      final nd = await store.registerBytes(out, '${doc.title}（抜き出し）');
      nd.pageCount = pages.length;
      // 印と文字化の結果も、抜き出した側に写す
      int? toNew(int old) => pages.contains(old) ? pages.indexOf(old) : null;
      nd.annotations = [
        for (final a in doc.annotations)
          if (toNew(a.page) case final page?) a.withPage(page)
      ];
      if (doc.ocrDone) {
        final texts = await store.loadTexts(doc.id);
        await store.saveTexts(nd.id, {
          for (final e in texts.entries) ?toNew(e.key): e.value,
        });
        nd.ocrDone = true;
      }
      await store.save();
      _toast('抜き出したPDFを本棚に置きました');
    } catch (_) {
      _toast(friendlyErrorMessage('抜き出せませんでした'));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  /// 操作バーのボタン（アイコン＋文字ラベル。UX-08：初見でも意味が読める形）
  Widget _opButton(
      IconData icon, String label, VoidCallback? onPressed, Color? color) {
    final c = onPressed == null ? Colors.grey : color;
    return Expanded(
      child: InkWell(
        onTap: onPressed,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 24, color: c),
              const SizedBox(height: 2),
              Text(label, style: TextStyle(fontSize: 12, color: c)),
            ],
          ),
        ),
      ),
    );
  }

  /// 選択中だけ出す、文字ラベル付きの操作バー（UX-08）
  Widget _actionBar() {
    final single = _selected.length == 1 ? _selected.first : null;
    return Material(
      elevation: 8,
      child: SafeArea(
        top: false,
        child: _selected.isEmpty
            ? const Padding(
                padding: EdgeInsets.symmetric(vertical: 14, horizontal: 16),
                child: SizedBox(
                  width: double.infinity,
                  child: Text('ページをタップして選んでください',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 13, color: Colors.grey)),
                ),
              )
            : Row(
                children: [
                  _opButton(Icons.rotate_right, '回転',
                      _busy || single == null ? null : _rotate, null),
                  _opButton(
                      Icons.arrow_upward,
                      '前へ',
                      _busy || single == null || single == 0
                          ? null
                          : () => _move(-1),
                      null),
                  _opButton(
                      Icons.arrow_downward,
                      '後へ',
                      _busy || single == null || single >= doc.pageCount - 1
                          ? null
                          : () => _move(1),
                      null),
                  _opButton(Icons.content_cut, '抜き出し',
                      _busy ? null : _extract, null),
                  _opButton(
                      Icons.delete, '消す', _busy ? null : _delete, Colors.red),
                ],
              ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    // 書き換えの途中で戻ると、読む画面が古い内容を開いてしまう
    return PopScope(
      canPop: !_busy,
      child: Scaffold(
      appBar: AppBar(
        title: Text('ページ操作（${_selected.length}件 選択中）'),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            tooltip: '挿入と飾り付け',
            enabled: !_busy,
            onSelected: _onMenuSelected,
            itemBuilder: (c) => const [
              PopupMenuItem(
                  value: 'insertBlank', child: Text('空白ページを挿入')),
              PopupMenuItem(
                  value: 'insertImage', child: Text('画像を挿入')),
              PopupMenuItem(
                  value: 'insertPdf', child: Text('別のPDFを挿入')),
              PopupMenuDivider(),
              PopupMenuItem(value: 'watermark', child: Text('透かしを入れる')),
              PopupMenuItem(
                  value: 'pageNumbers', child: Text('ページ番号を入れる')),
              PopupMenuItem(value: 'stamp', child: Text('スタンプを押す')),
            ],
          ),
        ],
      ),
      bottomNavigationBar: _busy ? null : _actionBar(),
      body: _busy
          ? const Center(child: CircularProgressIndicator())
          : GridView.builder(
              padding: const EdgeInsets.all(8),
              gridDelegate: const SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: 3,
                  childAspectRatio: 0.72,
                  crossAxisSpacing: 8,
                  mainAxisSpacing: 8),
              itemCount: doc.pageCount,
              itemBuilder: (c, i) {
                final selected = _selected.contains(i);
                return InkWell(
                  onTap: () => setState(() {
                    selected ? _selected.remove(i) : _selected.add(i);
                  }),
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border.all(
                          color: selected ? Colors.blue : Colors.grey.shade300,
                          width: selected ? 3 : 1),
                      borderRadius: BorderRadius.circular(6),
                    ),
                    child: Column(
                      children: [
                        Expanded(
                          child: FutureBuilder<List<int>?>(
                            future: _thumbFor(i + 1),
                            builder: (c, snap) {
                              if (snap.hasData && snap.data != null) {
                                return Image.memory(Uint8List.fromList(snap.data!),
                                    fit: BoxFit.contain);
                              }
                              return const Center(
                                  child: Icon(Icons.picture_as_pdf));
                            },
                          ),
                        ),
                        Text('${i + 1}',
                            style: const TextStyle(fontSize: 12)),
                      ],
                    ),
                  ),
                );
              },
            ),
      ),
    );
  }
}
