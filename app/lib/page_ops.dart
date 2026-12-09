import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'core.dart';
import 'pdf_ops.dart';
import 'services.dart';

/// ページ操作の実行前確認に出す文面（UX-01）。
/// 注釈がある文書では「注釈は消えます」を実行前に伝える。
/// 取り消し不能な操作はその旨も先に書く。
String pageOpConfirmMessage({
  required String actionDescription,
  required int annotationCount,
  bool irreversible = false,
}) {
  final lines = <String>[actionDescription];
  if (irreversible) lines.add('この操作は取り消せません。');
  if (annotationCount > 0) {
    lines.add('この操作をすると、この文書の注釈（$annotationCount件）はすべて消えます。');
  }
  return lines.join('\n');
}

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
    bool irreversible = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(pageOpConfirmMessage(
          actionDescription: actionDescription,
          annotationCount: doc.annotations.length,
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

  Future<void> _apply(Future<List<int>> Function(List<int>) op,
      {bool clearAnnotations = true}) async {
    final hadAnnotations = doc.annotations.isNotEmpty;
    setState(() => _busy = true);
    try {
      final out = await op(await _bytes());
      // v1.5.0：書き込み途中の失敗で元のPDFを壊さないよう原子的に差し替える
      await writeFileAtomically(File(path), out);
      final info = await PdfOps.info(out, password: widget.password);
      doc.pageCount = info.pageCount;
      if (doc.lastPage >= doc.pageCount) {
        doc.lastPage = (doc.pageCount - 1).clamp(0, 1 << 30);
      }
      if (clearAnnotations) doc.annotations = [];
      await store.save();
      _selected.clear();
      _thumbs.clear(); // ページ構成が変わったのでサムネイルを作り直す
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(hadAnnotations && clearAnnotations
                ? 'ページ操作を保存しました（注釈は消えました）'
                : 'ページ操作を保存しました')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('ページ操作を保存する'))));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _rotate() async {
    if (_selected.length != 1) return;
    final ok = await _confirmOp(
      title: 'ページを回転しますか？',
      actionLabel: '回転する',
      actionDescription: '選択したページを右へ90°回します。',
    );
    if (!ok) return;
    await _apply((b) => PdfOps.rotatePage(b, _selected.first,
        password: widget.password));
  }

  Future<void> _delete() async {
    if (_selected.isEmpty) return;
    if (_selected.length >= doc.pageCount) {
      ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('全部のページは消せません')));
      return;
    }
    final ok = await _confirmOp(
      title: 'ページを消しますか？',
      actionLabel: '消す',
      actionDescription: '選択した${_selected.length}ページを消します。',
      irreversible: true,
    );
    if (!ok) return;
    await _apply(
        (b) => PdfOps.deletePages(b, _selected, password: widget.password));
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
    await _apply((b) => PdfOps.reorderPages(b, order, password: widget.password));
    setState(() => _selected.add(next));
  }

  /// 挿入位置：選択中ページの直後（未選択なら末尾）
  int get _insertIndex =>
      _selected.isEmpty ? doc.pageCount : _selected.reduce((a, b) => a > b ? a : b) + 1;

  // ---------- ページ挿入（F26） ----------
  // 挿入は文書を作り直すため注釈が消える。実行前に確認する（UX-01と同じ形）。

  Future<void> _insertBlank() async {
    final at = _insertIndex;
    final ok = await _confirmOp(
      title: '空白ページを挿入しますか？',
      actionLabel: '挿入する',
      actionDescription: '${at + 1}ページ目の位置に空白ページを1枚入れます。',
    );
    if (!ok) return;
    await _apply((b) => PdfOps.insertBlankPages(b, at,
        password: widget.password));
  }

  Future<void> _insertImages() async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.image, allowMultiple: true);
    if (result == null) return;
    final images = <List<int>>[];
    for (final f in result.files) {
      if (f.path != null) images.add(await File(f.path!).readAsBytes());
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
        password: widget.password));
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
    final otherBytes = await File(pathPicked).readAsBytes();
    if (await PdfOps.needsPassword(otherBytes)) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content: Text('パスワード付きのPDFは挿入できません')));
      }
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
        password: widget.password));
  }

  // ---------- 飾り付け（F28 透かし／F29 ページ番号／F30 スタンプ） ----------
  // ページ構成は変わらないので注釈は消えない（clearAnnotations: false）。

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
      clearAnnotations: false,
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
      clearAnnotations: false,
    );
  }

  Future<void> _stamp() async {
    if (_selected.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
          content: Text('スタンプを押すページを先に選んでください')));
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
      clearAnnotations: false,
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
      final info = await PdfOps.info(out);
      nd.pageCount = info.pageCount;
      await store.save();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('抜き出したPDFを本棚に置きました')));
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('抜き出し'))));
      }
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
    return Scaffold(
      appBar: AppBar(
        title: Text('ページ操作（${_selected.length}件 選択中）'),
        actions: [
          PopupMenuButton<String>(
            icon: const Icon(Icons.more_vert),
            tooltip: '挿入と飾り付け',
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
    );
  }
}
