import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import 'about.dart';
import 'core.dart';
import 'desk_parts.dart';
import 'device_scan.dart';
import 'doc_convert.dart';
import 'office.dart';
import 'pdf_ops.dart';
import 'services.dart';
import 'theme.dart';
import 'tool_sheet.dart';

final _thumbCache = <String, Future<List<int>?>>{};

/// サムネイルキャッシュの上限（v1.5.0：無制限に溜めない）
const _thumbCacheMax = 80;

Future<List<int>?> _thumb(LibraryStore store, PdfDoc doc) {
  final file = File(store.filePathOf(doc));
  // v1.5.0：ファイルサイズもキーに含め、内容が差し替わった文書で
  // 古いサムネイルが出続けないようにする
  final length = file.existsSync() ? file.lengthSync() : -1;
  final key = '${doc.id}_${doc.pageCount}_$length';
  final hit = _thumbCache.remove(key);
  if (hit != null) {
    _thumbCache[key] = hit; // 最近使ったものを末尾へ
    return hit;
  }
  while (_thumbCache.length >= _thumbCacheMax) {
    _thumbCache.remove(_thumbCache.keys.first);
  }
  return _thumbCache.putIfAbsent(key, () async {
    try {
      if (!file.existsSync()) return null;
      return await PageRenderer.renderPagePng(file.path, 1, scale: 0.35);
    } catch (_) {
      return null;
    }
  });
}

class ShelfScreen extends StatefulWidget {
  const ShelfScreen({
    super.key,
    required this.store,
    required this.jobs,
    required this.onOpenDoc,
    required this.onImportImages,
    this.onOpenForSign,
  });

  final LibraryStore store;
  final JobManager jobs;
  final void Function(PdfDoc doc) onOpenDoc;
  final Future<void> Function(List<File> images) onImportImages;
  // v1.4.0：「サインして返したい」入り口専用の開き方（署名シートまで直行）。
  // 未指定なら通常の開き方にフォールバックする
  final void Function(PdfDoc doc)? onOpenForSign;

  @override
  State<ShelfScreen> createState() => _ShelfScreenState();
}

class _ShelfScreenState extends State<ShelfScreen> {
  int _tab = 0; // 0=最近 1=お気に入り 2=フォルダ
  String _folder = '';
  bool _searching = false;
  String _query = '';
  final Set<String> _selected = {};
  bool get _selectMode => _selected.isNotEmpty;

  LibraryStore get store => widget.store;

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  /// 選んだ順の文書（結合はこの順につながる）
  List<PdfDoc> get _selectedDocs => [
        for (final id in _selected)
          if (store.byId(id) case final d? when !d.isOffice) d
      ];

  List<PdfDoc> get _visibleDocs {
    var docs = store.recentDocs;
    if (_query.isNotEmpty) {
      final q = _query.toLowerCase();
      docs = docs.where((d) => d.title.toLowerCase().contains(q)).toList();
    }
    if (_tab == 1) docs = docs.where((d) => d.favorite).toList();
    if (_tab == 2 && _folder.isNotEmpty) {
      docs = docs.where((d) => d.folder == _folder).toList();
    }
    // UX-07：続きカードが出ている間は、その文書をリストに出さない
    // （同じ題名・ページ数・進捗が上下で二重に出るのを防ぐ）。
    // 検索中と選択モード（結合の対象に選べる必要がある）では全件出す。
    final cont = store.continueDoc;
    // フォルダとお気に入りは、件数と中身が合うよう省かない。
    if (_tab == 0 && cont != null && !_searching && !_selectMode) {
      docs = docs.where((d) => d.id != cont.id).toList();
    }
    return docs;
  }

  List<String> get _folders {
    final set = <String>{};
    for (final d in store.docs) {
      if (d.folder.isNotEmpty) set.add(d.folder);
    }
    return set.toList()..sort();
  }

  /// 選んだファイル1件を本棚へ取り込む（PDFはページ数も取っておく。
  /// Office 文書は元の形式のまま取り込み、簡易ビューアで開く。v1.7.0）
  Future<PdfDoc?> _importPicked(PlatformFile f) async {
    if (f.path == null) return null;
    final file = File(f.path!);
    final kind = officeKindOfFileName(f.name);
    if (kind == 'legacy') {
      _toast(legacyOfficeMessage);
      return null;
    }
    try {
      if (kind != null) {
        final doc = await store.importOfficeFile(file, kind: kind);
        await deleteTempCopy(file);
        if (mounted) setState(() {});
        return doc;
      }
      final doc = await store.importFile(file);
      await deleteTempCopy(file);
      try {
        final bytes = await File(store.filePathOf(doc)).readAsBytes();
        final info = await PdfOps.info(bytes);
        doc.pageCount = info.pageCount;
      } catch (_) {
        doc.pageCount = 0; // パスワード付き等は開く時に聞く
      }
      await store.save();
      return doc;
    } catch (_) {
      _toast(friendlyErrorMessage('「${f.name}」を取り込めませんでした'));
      return null;
    }
  }

  /// ファイル選択で選べる拡張子（PDF＋Office。旧形式は案内を出すため含む）
  static const _pickExtensions = [
    'pdf', 'docx', 'pptx', 'xlsx', 'doc', 'ppt', 'xls',
  ];

  Future<void> _pickPdf() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _pickExtensions,
      allowMultiple: true,
    );
    if (result == null) return;
    for (final f in result.files) {
      await _importPicked(f);
    }
    if (mounted) setState(() {});
  }

  /// v1.7.0：Office 文書だけを選んで取り込む（簡易表示）
  Future<void> _pickOffice() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: const ['docx', 'pptx', 'xlsx', 'doc', 'ppt', 'xls'],
      allowMultiple: true,
    );
    if (result == null) return;
    for (final f in result.files) {
      await _importPicked(f);
    }
    if (mounted) setState(() {});
  }

  /// v1.4.0 入り口「書類を読みたい」：選んだらそのまま開く
  Future<void> _pickAndOpen() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: _pickExtensions,
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;
    final doc = await _importPicked(result.files.first);
    if (doc != null && mounted) widget.onOpenDoc(doc);
  }

  void _openForSign(PdfDoc doc) {
    final f = widget.onOpenForSign;
    if (f != null) {
      f(doc);
    } else {
      widget.onOpenDoc(doc);
    }
  }

  /// v1.4.0 入り口「サインして返したい」：書類を選ぶ→署名→送る、の直行導線。
  /// 既存の署名・送信機能へつなぐだけで、導線そのものは置き換えない
  Future<void> _startSignFlow() async {
    final recent = store.recentDocs.where((d) => !d.isOffice).take(5).toList();
    final choice = await showActionSheet<String>(
      context,
      (c) => [
        const SheetTitle('サインして返したい書類は？'),
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('ファイルから選ぶ'),
          onTap: () => Navigator.pop(c, 'file'),
        ),
        for (final d in recent)
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(d.title,
                maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle:
                d.pageCount > 0 ? Text('${d.pageCount}ページ') : null,
            onTap: () => Navigator.pop(c, 'doc:${d.id}'),
          ),
      ],
    );
    if (choice == null || !mounted) return;
    if (choice == 'file') {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['pdf'],
        allowMultiple: false,
      );
      if (result == null || result.files.isEmpty) return;
      final doc = await _importPicked(result.files.first);
      if (doc != null && mounted) _openForSign(doc);
    } else if (choice.startsWith('doc:')) {
      final doc = store.byId(choice.substring(4));
      if (doc != null) _openForSign(doc);
    }
  }

  /// v1.4.0 入り口「紙をスキャンして送りたい」：撮ったらそのまま開く
  Future<void> _scanAndOpen() async {
    final doc = await _scan();
    if (doc != null && mounted) widget.onOpenDoc(doc);
  }

  Future<void> _pickImages() async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.image, allowMultiple: true);
    if (result == null) return;
    final files = result.files
        .where((f) => f.path != null)
        .map((f) => File(f.path!))
        .toList();
    if (files.isEmpty) return;
    await _withProgress(() => widget.onImportImages(files));
  }

  Future<void> _openMenu() async {
    final choice = await showActionSheet<String>(
      context,
      (c) => [
        ListTile(
          leading: const Icon(Icons.library_add_outlined),
          title: const Text('PDFをまとめて入れる'),
          onTap: () => Navigator.pop(c, 'pdf'),
        ),
        ListTile(
          leading: const Icon(Icons.find_in_page_outlined),
          title: const Text('端末から探す'),
          onTap: () => Navigator.pop(c, 'device'),
        ),
        ListTile(
          leading: const Icon(Icons.post_add_outlined),
          title: const Text('Word・Excel・PowerPointを入れる'),
          subtitle: const Text('元のレイアウトは再現されません'),
          onTap: () => Navigator.pop(c, 'office'),
        ),
        ListTile(
          leading: const Icon(Icons.image_outlined),
          title: const Text('画像からPDFを作る'),
          onTap: () => Navigator.pop(c, 'images'),
        ),
        ListTile(
          leading: const Icon(Icons.article_outlined),
          title: const Text('WordからPDFを作る'),
          subtitle: const Text('表や段組は再現されません'),
          onTap: () => Navigator.pop(c, 'docx'),
        ),
        ListTile(
          leading: const Icon(Icons.text_snippet_outlined),
          title: const Text('テキストからPDFを作る'),
          onTap: () => Navigator.pop(c, 'text'),
        ),
        ListTile(
          leading: const Icon(Icons.note_add_outlined),
          title: const Text('白紙のPDFを作る'),
          onTap: () => Navigator.pop(c, 'blank'),
        ),
        const Divider(),
        ListTile(
          leading: const Icon(Icons.info_outline),
          title: const Text('このアプリについて'),
          onTap: () => Navigator.pop(c, 'about'),
        ),
      ],
    );
    switch (choice) {
      case 'pdf':
        await _pickPdf();
      case 'office':
        await _pickOffice();
      case 'images':
        await _pickImages();
      case 'device':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => DeviceScanScreen(store: store)),
        );
        if (mounted) setState(() {});
      case 'docx':
        await _createFromDocx();
      case 'text':
        await _createFromText();
      case 'blank':
        await _createBlank();
      case 'about':
        await Navigator.push(
          context,
          MaterialPageRoute(builder: (_) => const AboutScreen()),
        );
    }
  }

  /// 変換中ダイアログを出しながら処理する（作成系の簡易変換用）
  Future<T?> _withProgress<T>(Future<T> Function() task) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => const AlertDialog(
        content: Row(children: [
          CircularProgressIndicator(),
          SizedBox(width: 16),
          Text('作っています…'),
        ]),
      ),
    );
    try {
      final result = await task();
      if (mounted) Navigator.pop(context);
      return result;
    } catch (_) {
      if (mounted) {
        Navigator.pop(context);
        _toast(friendlyErrorMessage('PDFを作れませんでした'));
      }
      return null;
    }
  }

  /// スキャンして本棚へ取り込む。作れた文書を返す（キャンセル・失敗は null）
  Future<PdfDoc?> _scan() async {
    try {
      final file = await ScanService.scanToPdfFile();
      if (file == null) return null; // キャンセル
      final doc = await store.importFile(file,
          title: 'スキャン ${DateTime.now().month}/${DateTime.now().day}',
          fromScan: true);
      await deleteTempCopy(file);
      final bytes = await File(store.filePathOf(doc)).readAsBytes();
      try {
        final info = await PdfOps.info(bytes);
        doc.pageCount = info.pageCount;
      } catch (_) {
        doc.pageCount = 0;
      }
      await store.save();
      if (mounted) setState(() {});
      return doc;
    } catch (_) {
      _toast(friendlyErrorMessage('スキャンできませんでした'));
      return null;
    }
  }

  Future<void> _createFromDocx() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['docx'],
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;
    final pathPicked = result.files.first.path;
    if (pathPicked == null) return;
    final name = result.files.first.name.replaceAll(
        RegExp(r'\.docx$', caseSensitive: false), '');
    final pdf = await _withProgress(() async {
      final bytes = await File(pathPicked).readAsBytes();
      return DocConverter.docxToPdf(bytes);
    });
    if (pdf == null) return;
    final doc = await store.registerBytes(pdf, name);
    final info = await PdfOps.info(pdf);
    doc.pageCount = info.pageCount;
    await store.save();
    if (mounted) setState(() {});
  }

  Future<void> _createFromText() async {
    final result = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['txt'],
      allowMultiple: false,
    );
    if (result == null || result.files.isEmpty) return;
    final pathPicked = result.files.first.path;
    if (pathPicked == null) return;
    final name = result.files.first.name
        .replaceAll(RegExp(r'\.txt$', caseSensitive: false), '');
    final pdf = await _withProgress(() async {
      final raw = await File(pathPicked).readAsBytes();
      String text;
      try {
        text = utf8.decode(raw);
      } catch (_) {
        text = utf8.decode(raw, allowMalformed: true);
      }
      return DocConverter.textToPdf(text);
    });
    if (pdf == null) return;
    final doc = await store.registerBytes(pdf, name);
    final info = await PdfOps.info(pdf);
    doc.pageCount = info.pageCount;
    await store.save();
    if (mounted) setState(() {});
  }

  Future<void> _createBlank() async {
    var sizeName = 'A4';
    var landscape = false;
    var style = BlankPageStyle.plain;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setDialogState) => AlertDialog(
          title: const Text('白紙のPDFを作る'),
          scrollable: true,
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            DropdownButton<String>(
              value: sizeName,
              isExpanded: true,
              borderRadius: BorderRadius.circular(20),
              items: const [
                DropdownMenuItem(value: 'A4', child: Text('A4')),
                DropdownMenuItem(value: 'A5', child: Text('A5')),
                DropdownMenuItem(value: 'レター', child: Text('レター')),
              ],
              onChanged: (v) => setDialogState(() => sizeName = v ?? 'A4'),
            ),
            SwitchListTile(
              value: landscape,
              onChanged: (v) => setDialogState(() => landscape = v),
              title: const Text('横向き'),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('無地'),
                  selected: style == BlankPageStyle.plain,
                  onSelected: (_) =>
                      setDialogState(() => style = BlankPageStyle.plain),
                ),
                ChoiceChip(
                  label: const Text('横線'),
                  selected: style == BlankPageStyle.lined,
                  onSelected: (_) =>
                      setDialogState(() => style = BlankPageStyle.lined),
                ),
                ChoiceChip(
                  label: const Text('方眼'),
                  selected: style == BlankPageStyle.grid,
                  onSelected: (_) =>
                      setDialogState(() => style = BlankPageStyle.grid),
                ),
              ],
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('やめる')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('作る')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final size = switch (sizeName) {
      'A5' => const Size(419.53, 595.28),
      'レター' => const Size(612, 792),
      _ => const Size(595.28, 841.89),
    };
    final pdf = await PdfOps.createStyledPdf(
        pageSize: size, landscape: landscape, style: style);
    final doc = await store.registerBytes(pdf, '白紙のPDF');
    doc.pageCount = 1;
    await store.save();
    if (mounted) setState(() {});
  }

  /// 一括変換（F38）：選択中の文書を同じ形式へまとめて変換する
  Future<void> _batchConvert() async {
    final format = await showActionSheet<BatchFormat>(
      context,
      (c) => [
        ListTile(
          leading: const Icon(Icons.text_snippet_outlined),
          title: const Text('テキストにする'),
          onTap: () => Navigator.pop(c, BatchFormat.text),
        ),
        ListTile(
          leading: const Icon(Icons.article_outlined),
          title: const Text('Wordにする（簡易版）'),
          onTap: () => Navigator.pop(c, BatchFormat.word),
        ),
        ListTile(
          leading: const Icon(Icons.image_outlined),
          title: const Text('画像にする（ページごと）'),
          onTap: () => Navigator.pop(c, BatchFormat.images),
        ),
      ],
    );
    if (format == null) return;
    final targets = _selectedDocs;
    if (targets.isEmpty) return;
    final progress = ValueNotifier<String>('0 / ${targets.length}');
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (c) => AlertDialog(
        title: const Text('一括変換中'),
        content: ValueListenableBuilder<String>(
          valueListenable: progress,
          builder: (_, v, __) => Row(children: [
            const CircularProgressIndicator(),
            const SizedBox(width: 16),
            Text('$v 件 変換しました'),
          ]),
        ),
      ),
    );
    var failed = 0;
    // v1.5.0：途中で例外が出ても、閉じられない進捗ダイアログが
    // 残らないよう finally で必ず閉じる
    try {
      for (var i = 0; i < targets.length; i++) {
        final d = targets[i];
        final r = await BatchConvert.convertOne(store, d, format);
        d.lastJobNote = r.note;
        d.lastJobFailed = r.failed;
        d.lastJobOutputs = r.failed ? [] : r.outputs;
        if (r.failed) failed++;
        progress.value = '${i + 1} / ${targets.length}';
      }
      await store.save();
    } finally {
      progress.dispose();
      if (mounted) Navigator.pop(context); // 進捗ダイアログを閉じる
    }
    if (!mounted) return;
    setState(() => _selected.clear());
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(failed == 0
            ? '一括変換が終わりました（${targets.length}件）'
            : '一括変換が終わりました（${targets.length}件中 ${targets.length - failed}件 成功）')));
  }

  Future<void> _mergeSelected() async {
    final targets = _selectedDocs;
    if (targets.length < 2) return;
    try {
      // v1.5.0：ファイル読み込みも try の中へ（欠けたファイルで
      // 未処理の例外にならないように）
      final sources = <List<int>>[];
      final marks = <Annotation>[];
      var offset = 0;
      for (final d in targets) {
        final bytes = await File(store.filePathOf(d)).readAsBytes();
        if (await PdfOps.needsPassword(bytes)) {
          _toast('「${d.title}」はパスワード付きのため結合できません');
          return;
        }
        sources.add(bytes);
        // 付けた印も、結合後のページ番号に直して引き継ぐ
        marks.addAll(d.annotations.map((a) => a.withPage(a.page + offset)));
        offset += (await PdfOps.info(bytes)).pageCount;
      }
      final merged = await PdfOps.merge(sources);
      final doc =
          await store.registerBytes(merged, '${targets.first.title} ほか（結合）');
      doc.pageCount = offset;
      doc.annotations = marks;
      await store.save();
      if (mounted) setState(() => _selected.clear());
      _toast('結合したPDFを本棚に置きました');
    } catch (_) {
      _toast(friendlyErrorMessage('結合できませんでした'));
    }
  }

  /// 印を付けた状態の中身。パスワード付きの時は聞く（やめたら null）
  Future<List<int>?> _markedBytes(PdfDoc doc) async {
    final bytes = await File(store.filePathOf(doc)).readAsBytes();
    if (doc.annotations.isEmpty) return bytes;
    String? password;
    if (await PdfOps.needsPassword(bytes)) {
      password = await _askPassword();
      if (password == null) return null;
      if (!await PdfOps.checkPassword(bytes, password)) {
        _toast('パスワードが違います');
        return null;
      }
    }
    return PdfOps.applyStandardAnnotations(bytes, doc.annotations,
        password: password);
  }

  Future<String?> _askPassword() {
    final ctrl = TextEditingController();
    return showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('パスワード'),
        content:
            TextField(controller: ctrl, autofocus: true, obscureText: true),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text),
              child: const Text('決める')),
        ],
      ),
    );
  }

  Future<void> _docMenu(PdfDoc doc) async {
    final action = await showActionSheet<String>(
      context,
      (c) => [
        // Office 文書は結合・印つき保存の対象外（PDFにしてから使う）
        if (!doc.isOffice)
          ListTile(
            leading: const Icon(Icons.checklist),
            title: const Text('複数選ぶ（結合）'),
            onTap: () => Navigator.pop(c, 'select'),
          ),
        ListTile(
          leading: Icon(doc.favorite ? Icons.star : Icons.star_border),
          title: Text(doc.favorite ? 'お気に入りから外す' : 'お気に入りにする'),
          onTap: () => Navigator.pop(c, 'fav'),
        ),
        ListTile(
          leading: const Icon(Icons.drive_file_rename_outline),
          title: const Text('名前を変える'),
          onTap: () => Navigator.pop(c, 'rename'),
        ),
        ListTile(
          leading: const Icon(Icons.folder_outlined),
          title: const Text('フォルダを決める'),
          onTap: () => Navigator.pop(c, 'folder'),
        ),
        ListTile(
          leading: const Icon(Icons.ios_share),
          title: const Text('共有する'),
          onTap: () => Navigator.pop(c, 'share'),
        ),
        if (!doc.isOffice)
          ListTile(
            leading: const Icon(Icons.save_outlined),
            title: const Text('ファイルとして保存（印つき）'),
            subtitle: const Text('本棚にもう1件置きます'),
            onTap: () => Navigator.pop(c, 'savecopy'),
          ),
        if (doc.lastJobOutputs.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.output),
            title: const Text('変換したファイルを送る'),
            onTap: () => Navigator.pop(c, 'sendoutputs'),
          ),
        ListTile(
          leading: const Icon(Icons.delete_outline),
          title: const Text('消す'),
          onTap: () => Navigator.pop(c, 'delete'),
        ),
      ],
    );
    switch (action) {
      case 'select':
        setState(() => _selected.add(doc.id));
        return;
      case 'fav':
        doc.favorite = !doc.favorite;
        await store.save();
      case 'rename':
        final ctrl = TextEditingController(text: doc.title);
        final name = await showDialog<String>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('名前を変える'),
            content: TextField(controller: ctrl, autofocus: true),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('やめる')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, ctrl.text.trim()),
                  child: const Text('決める')),
            ],
          ),
        );
        if (name != null && name.isNotEmpty) {
          doc.title = name;
          await store.save();
        }
      case 'folder':
        final ctrl = TextEditingController(text: doc.folder);
        final name = await showDialog<String>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('フォルダ（空欄で なし）'),
            content: TextField(controller: ctrl, autofocus: true),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('やめる')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, ctrl.text.trim()),
                  child: const Text('決める')),
            ],
          ),
        );
        if (name != null) {
          doc.folder = name;
          await store.save();
        }
      case 'share':
        try {
          final out = doc.isOffice
              ? await File(store.filePathOf(doc)).readAsBytes()
              : await _markedBytes(doc);
          if (out == null) return;
          final ext = doc.isOffice ? doc.kind : 'pdf';
          final file =
              await store.exportFile(doc, '${safeFileName(doc.title)}.$ext');
          await file.writeAsBytes(out);
          await shareDocFile(store, doc, file);
          if (mounted) setState(() {});
        } catch (_) {
          _toast(friendlyErrorMessage('送れませんでした'));
        }
      case 'savecopy':
        // A-2：印を PDF 標準注釈として付けた写しを本棚に置く。
        // 保存先が見える形（本棚にもう1件）で、元文書はそのまま残す。
        try {
          final out = await _markedBytes(doc);
          if (out == null) return;
          final nd = await store.registerBytes(out, '${doc.title}（印つき）');
          nd.pageCount = doc.pageCount;
          await store.save();
          _toast('「${nd.title}」を本棚に保存しました（このアプリの中にあります）');
        } catch (_) {
          _toast(friendlyErrorMessage('保存できませんでした'));
        }
      case 'sendoutputs':
        await Share.shareXFiles(
            doc.lastJobOutputs.map((f) => XFile(f)).toList(),
            subject: doc.title);
      case 'delete':
        final ok = await showDialog<bool>(
          context: context,
          builder: (c) => AlertDialog(
            title: const Text('消しますか？'),
            content: Text('「${doc.title}」を本棚から消します。'),
            actions: [
              TextButton(
                  onPressed: () => Navigator.pop(c, false),
                  child: const Text('やめる')),
              FilledButton(
                  onPressed: () => Navigator.pop(c, true),
                  child: const Text('消す')),
            ],
          ),
        );
        if (ok == true) await store.remove(doc);
    }
    if (mounted) setState(() {});
  }

  /// 絵の代わりに紙へ置く印（形で種類を見分ける）
  IconData _docIcon(PdfDoc doc) => switch (doc.kind) {
        'docx' => Icons.article_outlined,
        'pptx' => Icons.slideshow_outlined,
        'xlsx' => Icons.table_chart_outlined,
        _ => Icons.description_outlined,
      };

  /// 文書名の下の1行。どこまで読んだか、または何の文書か
  String _docStatus(PdfDoc doc) {
    final n = doc.pageCount;
    return switch (doc.kind) {
      'docx' => 'Word',
      'pptx' => n > 0 ? 'PowerPoint・$n枚' : 'PowerPoint',
      'xlsx' => n > 0 ? 'Excel・$nシート' : 'Excel',
      _ => [
          if (n > 0) '${doc.lastPage + 1} / $nページ',
          // UX-16：OCR完了は意味の読めないアイコンではなく文言で出す
          if (doc.ocrDone) '文字化済み',
          if (doc.awaitingReturn) 'まだ返していません',
          if (doc.returned) '${_monthDay(doc.sharedAt)}に共有',
        ].join('・'),
    };
  }

  String _monthDay(int millis) {
    final t = DateTime.fromMillisecondsSinceEpoch(millis);
    return '${t.month}/${t.day}';
  }

  /// OCR・変換の結果の印（UX-02）。文書を開いて結果を見たら消える。
  /// 成果物がある時は、触るとそのまま送れる
  Widget _jobNote(PdfDoc doc) {
    final failed = doc.lastJobFailed;
    final canSend = !failed && doc.lastJobOutputs.isNotEmpty;
    final color = failed ? AppColors.danger : AppColors.ink;
    return InkWell(
      onTap: canSend
          ? () => Share.shareXFiles(
              doc.lastJobOutputs.map((f) => XFile(f)).toList(),
              subject: doc.title)
          : null,
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: canSend ? 48 : 0),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Icon(failed ? Icons.error_outline : Icons.check_circle_outline,
                  size: 16, color: color),
              const SizedBox(width: 4),
              Expanded(
                child: Text(
                  doc.lastJobNote!,
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: failed ? FontWeight.w700 : FontWeight.w400,
                    color: color,
                  ),
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (canSend) const Icon(Icons.ios_share, size: 16),
            ],
          ),
        ),
      ),
    );
  }

  Widget _docTile(PdfDoc doc) {
    final selected = _selected.contains(doc.id);
    return Semantics(
      selected: selected,
      child: InkWell(
        onTap: () {
          if (!_selectMode) {
            widget.onOpenDoc(doc);
          } else if (doc.isOffice) {
            _toast('Office文書は、開いて「PDFにする」から選べるようになります');
          } else {
            setState(() {
              selected ? _selected.remove(doc.id) : _selected.add(doc.id);
            });
          }
        },
        onLongPress: () {
          if (_selectMode) {
            setState(() => _selected.clear());
          } else {
            _docMenu(doc);
          }
        },
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            AspectRatio(
              aspectRatio: 0.78,
              child: Stack(fit: StackFit.expand, children: [
                if (doc.isOffice)
                  PaperSheet(icon: _docIcon(doc), selected: selected)
                else
                  FutureBuilder<List<int>?>(
                    future: _thumb(store, doc),
                    builder: (c, snap) => PaperSheet(
                      image: snap.data,
                      icon: snap.connectionState == ConnectionState.done
                          ? _docIcon(doc)
                          : null,
                      selected: selected,
                    ),
                  ),
                if (_selectMode && !doc.isOffice)
                  Positioned(
                    top: 6,
                    right: 6,
                    // 結合は選んだ順につながるため、順番を数字で見せる
                    child: SelectMark(
                        order: selected
                            ? _selected.toList().indexOf(doc.id) + 1
                            : null),
                  )
                else if (doc.favorite)
                  const Positioned(
                    top: 4,
                    right: 4,
                    child: Icon(Icons.star,
                        size: 20,
                        color: AppColors.ink,
                        semanticLabel: 'お気に入り'),
                  ),
              ]),
            ),
            const SizedBox(height: 8),
            Text(doc.title,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(fontSize: 14, color: AppColors.ink)),
            if (doc.isSample) _small('サンプル'),
            if (_docStatus(doc).isNotEmpty) _small(_docStatus(doc)),
            if (doc.lastJobNote != null) _jobNote(doc),
          ],
        ),
      ),
    );
  }

  /// 大きな紙の高さ。横向きの電話では、続きのボタンまで1画面に入れる
  double _paperHeight(double screen) =>
      screen < 480 ? 84 : (screen * 0.38).clamp(120.0, 324.0);

  Widget _small(String text) => Text(text,
      style: const TextStyle(fontSize: 12, color: AppColors.sub));

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final cont = store.continueDoc;
        final docs = _visibleDocs;
        final firstRun = _isFirstRun(cont);
        final inFolder = _tab == 2 && _folder.isNotEmpty;
        // 端末の「戻る」は、開いているものを1つ閉じる。本棚だけの時に終わる
        return PopScope(
          canPop: !_searching && !_selectMode && !inFolder,
          onPopInvokedWithResult: (didPop, _) {
            if (didPop) return;
            setState(() {
              if (_selectMode) {
                _selected.clear();
              } else if (_searching) {
                _searching = false;
                _query = '';
              } else {
                _folder = '';
              }
            });
          },
          child: Scaffold(
            backgroundColor: AppColors.desk,
            appBar: AppBar(
              title: _searching
                  ? TextField(
                      autofocus: true,
                      decoration: const InputDecoration(
                          hintText: '題名で探す', border: InputBorder.none),
                      onChanged: (v) => setState(() => _query = v),
                    )
                  : Text(_selectMode ? '${_selected.length}件 選択中' : 'PDFのこたえ'),
              actions: [
                if (_selectMode)
                  IconButton(
                    icon: const Icon(Icons.close),
                    tooltip: '選択をやめる',
                    onPressed: () => setState(() => _selected.clear()),
                  )
                else ...[
                  IconButton(
                    icon: Icon(_searching ? Icons.close : Icons.search),
                    tooltip: _searching ? '探すのをやめる' : '探す',
                    onPressed: () => setState(() {
                      _searching = !_searching;
                      if (!_searching) _query = '';
                    }),
                  ),
                  IconButton(
                    icon: const Icon(Icons.more_vert),
                    tooltip: 'その他',
                    onPressed: _openMenu,
                  ),
                ],
                const SizedBox(width: 4),
              ],
            ),
            bottomNavigationBar: _bottomBar(),
            // 小さい画面や横向きでも一覧に届くよう、全体を1つのスクロールにする
            body: CustomScrollView(slivers: [
              if (cont != null && !_searching && !_selectMode)
                SliverToBoxAdapter(child: _continuePaper(cont, firstRun)),
              if (!firstRun && store.docs.isNotEmpty)
                SliverToBoxAdapter(
                  child: DeskTabs(
                    labels: const ['最近', 'お気に入り', 'フォルダ'],
                    index: _tab,
                    onChanged: (i) => setState(() => _tab = i),
                  ),
                ),
              if (_tab == 2 && _folder.isNotEmpty)
                SliverToBoxAdapter(
                  child: Align(
                    alignment: Alignment.centerLeft,
                    child: Tooltip(
                      message: 'フォルダの一覧に戻る',
                      child: TextButton.icon(
                        onPressed: () => setState(() => _folder = ''),
                        icon: const Icon(Icons.arrow_back, size: 20),
                        label: Text(_folder),
                      ),
                    ),
                  ),
                ),
              if (!firstRun) _buildListArea(docs),
            ]),
          ),
        );
      },
    );
  }

  /// 下に固定した3つの用事。選択中は、選んだ文書への操作に替わる
  Widget _bottomBar() {
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 16),
        child: Row(
          children: _selectMode
              ? [
                  Expanded(
                    child: CapsuleButton(
                      icon: Icons.merge_type,
                      label: '結合する',
                      onPressed: _selected.length >= 2 ? _mergeSelected : null,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: CapsuleButton(
                      icon: Icons.swap_horiz,
                      label: '変換する',
                      onPressed: _batchConvert,
                    ),
                  ),
                ]
              : [
                  Expanded(
                    flex: 10,
                    child: CapsuleButton(
                      icon: Icons.folder_outlined,
                      label: '開く',
                      onPressed: _pickAndOpen,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 12,
                    child: CapsuleButton(
                      icon: Icons.document_scanner_outlined,
                      label: 'スキャン',
                      onPressed: _scanAndOpen,
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 11,
                    child: CapsuleButton(
                      icon: Icons.draw_outlined,
                      label: 'サイン',
                      seal: true,
                      onPressed: _startSignFlow,
                    ),
                  ),
                ],
        ),
      ),
    );
  }

  /// リスト領域：フォルダ未選択時はフォルダ一覧、空の時は状態に合った案内を出す
  Widget _buildListArea(List<PdfDoc> docs) {
    Widget centered(Widget child) => SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
              child: Padding(padding: const EdgeInsets.all(24), child: child)),
        );
    Widget message(String text) => centered(Text(text,
        textAlign: TextAlign.center,
        style: const TextStyle(fontSize: 14, color: AppColors.sub)));
    // UX-12：フォルダを選ぶ前の「フォルダ」タブは全件リストにしない
    if (_tab == 2 && _folder.isEmpty && _query.isEmpty && !_selectMode) {
      if (_folders.isEmpty) {
        return message('フォルダはまだありません。\n文書を長押しして「フォルダを決める」で作れます。');
      }
      return SliverList.list(
        children: [
          for (final f in _folders)
            ListTile(
              contentPadding: const EdgeInsets.symmetric(horizontal: 20),
              leading: const Icon(Icons.folder_outlined),
              title: Text(f),
              trailing: Text(
                  '${store.docs.where((d) => d.folder == f).length}件',
                  style:
                      const TextStyle(fontSize: 14, color: AppColors.sub)),
              onTap: () => setState(() => _folder = f),
            ),
        ],
      );
    }
    if (docs.isEmpty) {
      // UX-13：本棚そのものが空の時は、実在する文字付きボタンで案内する
      if (store.docs.isEmpty) {
        return centered(
          Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text('まだ何もありません。',
                  style: TextStyle(fontSize: 16, color: AppColors.ink)),
              const SizedBox(height: 16),
              FilledButton(
                onPressed: _pickAndOpen,
                child: const Text('PDFを開く'),
              ),
            ],
          ),
        );
      }
      return message(_query.isNotEmpty
          ? '見つかりませんでした。'
          : _tab == 1
              ? 'お気に入りはまだありません。\n文書を長押しして付けられます。'
              : 'ほかの文書はまだありません。');
    }
    return _paperGrid(docs);
  }

  /// 紙を机に並べる。題名や知らせの長さが違っても切れないよう、
  /// 高さを決めずに1段ずつ組む
  Widget _paperGrid(List<PdfDoc> docs) {
    return SliverLayoutBuilder(builder: (context, constraints) {
      const gap = 16.0;
      final width = constraints.crossAxisExtent - 40;
      // 文字を大きくしている時は、1枚の幅も広げる
      final tile =
          96 * MediaQuery.textScalerOf(context).scale(14).clamp(14, 24) / 14;
      final columns = ((width + gap) / (tile + gap)).floor().clamp(1, 8);
      return SliverPadding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        sliver: SliverList.builder(
          itemCount: (docs.length / columns).ceil(),
          itemBuilder: (c, row) => Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (var i = 0; i < columns; i++) ...[
                  if (i > 0) const SizedBox(width: gap),
                  Expanded(
                    child: row * columns + i < docs.length
                        ? _docTile(docs[row * columns + i])
                        : const SizedBox(),
                  ),
                ],
              ],
            ),
          ),
        ),
      );
    });
  }

  /// 初回状態か（本棚にサンプルしかない）
  bool _isFirstRun(PdfDoc? cont) =>
      cont != null &&
      cont.isSample &&
      store.docs.length == 1 &&
      !_searching &&
      !_selectMode;

  /// 主役：読みかけのページそのものを、机に置いた紙として見せる
  Widget _continuePaper(PdfDoc doc, bool firstRun) {
    final height = _paperHeight(MediaQuery.sizeOf(context).height);
    final title = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(doc.title,
            style: const TextStyle(
                fontSize: 24,
                height: 1.3,
                fontWeight: FontWeight.w700,
                color: AppColors.ink),
            maxLines: 2,
            overflow: TextOverflow.ellipsis),
        if (_docStatus(doc).isNotEmpty)
          Text(_docStatus(doc),
              style: const TextStyle(fontSize: 14, color: AppColors.sub)),
      ],
    );
    final button = FilledButton(
      onPressed: () => widget.onOpenDoc(doc),
      child: Text(firstRun
          ? '開いてみる'
          : doc.awaitingReturn
              ? '開いて返す'
              : doc.returned
                  ? 'もう一度見る'
                  : '続きを読む'),
    );
    return InkWell(
      onTap: () => widget.onOpenDoc(doc),
      onLongPress: () => _docMenu(doc),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 紙の下は机の手前へ続く。影も含めて、ここで切る
          ClipRect(
            child: Container(
              height: height,
              width: double.infinity,
              padding: const EdgeInsets.fromLTRB(36, 4, 36, 0),
              alignment: Alignment.topCenter,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 420),
                child: SizedBox.expand(
                  child: doc.isOffice
                      ? PaperSheet(icon: _docIcon(doc), small: false)
                      : _CurrentPagePaper(store: store, doc: doc),
                ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 8),
            // 文字を大きくしている時は、題名が切れないようボタンを下へ回す
            child: MediaQuery.textScalerOf(context).scale(16) > 20
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [title, const SizedBox(height: 12), button],
                  )
                : Row(children: [
                    Expanded(child: title),
                    const SizedBox(width: 12),
                    button,
                  ]),
          ),
          if (doc.lastJobNote != null)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 20),
              child: _jobNote(doc),
            ),
          if (firstRun)
            const Padding(
              padding: EdgeInsets.fromLTRB(20, 16, 20, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(appPromise,
                      style: TextStyle(
                          fontSize: 16,
                          height: 1.6,
                          fontWeight: FontWeight.w700,
                          color: AppColors.ink)),
                  SizedBox(height: 12),
                  Text('自分のPDFは、下の「開く」から入れられます。',
                      style: TextStyle(
                          fontSize: 14, height: 1.6, color: AppColors.sub)),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

/// 読みかけのページの絵。読む画面が上に出ている間は描き直さない
/// （ページをめくるたびに裏でPDFを開かないため）
class _CurrentPagePaper extends StatefulWidget {
  const _CurrentPagePaper({required this.store, required this.doc});

  final LibraryStore store;
  final PdfDoc doc;

  @override
  State<_CurrentPagePaper> createState() => _CurrentPagePaperState();
}

class _CurrentPagePaperState extends State<_CurrentPagePaper> {
  String? _key;
  List<int>? _image;
  bool _failed = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _refresh();
  }

  @override
  void didUpdateWidget(_CurrentPagePaper old) {
    super.didUpdateWidget(old);
    _refresh();
  }

  Future<void> _refresh() async {
    if (!(ModalRoute.of(context)?.isCurrent ?? true)) return;
    final doc = widget.doc;
    final file = File(widget.store.filePathOf(doc));
    final stat = file.statSync();
    final key =
        '${doc.id}_${doc.lastPage}_${stat.size}_${stat.modified.millisecondsSinceEpoch}';
    if (key == _key) return;
    // 別の文書に替わった時は、前の文書のページを残さない
    if (_key?.startsWith('${doc.id}_') != true) _image = null;
    _key = key;
    _failed = false;
    List<int>? image;
    try {
      if (stat.type != FileSystemEntityType.notFound) {
        image = await PageRenderer.renderPagePng(file.path, doc.lastPage + 1,
            scale: 1.6);
      }
    } catch (_) {
      // パスワード付きなど。紙に印だけを出す
    }
    if (!mounted || _key != key) return;
    setState(() {
      _image = image;
      _failed = image == null;
    });
  }

  @override
  Widget build(BuildContext context) => PaperSheet(
        image: _image,
        icon: _failed ? Icons.description_outlined : null,
        small: false,
        fit: BoxFit.fitWidth,
      );
}

// ファイル名ユーティリティ（未使用 import 防止用に公開）
String baseName(String path) => p.basename(path);
