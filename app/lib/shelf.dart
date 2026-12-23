import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import 'about.dart';
import 'core.dart';
import 'device_scan.dart';
import 'doc_convert.dart';
import 'office.dart';
import 'pdf_ops.dart';
import 'services.dart';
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
    if (cont != null && _query.isEmpty && !_selectMode) {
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
    final recent = store.recentDocs.take(5).toList();
    final choice = await showActionSheet<String>(
      context,
      (c) => [
        const ListTile(
          title: Text('サインして返したい書類は？',
              style: TextStyle(fontWeight: FontWeight.bold)),
        ),
        ListTile(
          leading: const Icon(Icons.folder_open),
          title: const Text('ファイルから選ぶ'),
          onTap: () => Navigator.pop(c, 'file'),
        ),
        for (final d in recent)
          ListTile(
            leading: const Icon(Icons.picture_as_pdf),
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
          leading: const Icon(Icons.picture_as_pdf),
          title: const Text('PDFを開く'),
          onTap: () => Navigator.pop(c, 'pdf'),
        ),
        ListTile(
          leading: const Icon(Icons.find_in_page),
          title: const Text('端末から探す'),
          subtitle: const Text('フォルダの中のPDFを一覧して取り込みます'),
          onTap: () => Navigator.pop(c, 'device'),
        ),
        ListTile(
          leading: const Icon(Icons.description),
          title: const Text('Word／Excel／PowerPointを開く（簡易表示）'),
          subtitle: const Text('元のレイアウトは再現されません。読むだけならそのまま開けます'),
          onTap: () => Navigator.pop(c, 'office'),
        ),
        ListTile(
          leading: const Icon(Icons.document_scanner),
          title: const Text('スキャンしてPDFを作る'),
          subtitle: const Text('紙をカメラで撮ってPDFにします'),
          onTap: () => Navigator.pop(c, 'scan'),
        ),
        ListTile(
          leading: const Icon(Icons.image),
          title: const Text('画像からPDFを作る'),
          onTap: () => Navigator.pop(c, 'images'),
        ),
        ListTile(
          leading: const Icon(Icons.description),
          title: const Text('WordからPDFを作る'),
          subtitle: const Text('簡易変換です。表や段組は再現されません'),
          onTap: () => Navigator.pop(c, 'docx'),
        ),
        ListTile(
          leading: const Icon(Icons.text_snippet),
          title: const Text('テキストからPDFを作る'),
          onTap: () => Navigator.pop(c, 'text'),
        ),
        ListTile(
          leading: const Icon(Icons.note_add),
          title: const Text('白紙のPDFを作る'),
          subtitle: const Text('大きさと罫線のスタイルが選べます'),
          onTap: () => Navigator.pop(c, 'blank'),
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
      case 'scan':
        await _scan();
      case 'docx':
        await _createFromDocx();
      case 'text':
        await _createFromText();
      case 'blank':
        await _createBlank();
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
          leading: const Icon(Icons.text_snippet),
          title: const Text('テキストにする'),
          onTap: () => Navigator.pop(c, BatchFormat.text),
        ),
        ListTile(
          leading: const Icon(Icons.description),
          title: const Text('Wordにする（簡易版）'),
          onTap: () => Navigator.pop(c, BatchFormat.word),
        ),
        ListTile(
          leading: const Icon(Icons.image),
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
            leading: const Icon(Icons.check_circle_outline),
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
          leading: const Icon(Icons.folder),
          title: const Text('フォルダを決める'),
          onTap: () => Navigator.pop(c, 'folder'),
        ),
        ListTile(
          leading: const Icon(Icons.share),
          title: const Text('共有する'),
          onTap: () => Navigator.pop(c, 'share'),
        ),
        if (!doc.isOffice)
          ListTile(
            leading: const Icon(Icons.save_alt),
            title: const Text('ファイルとして保存（印つき）'),
            subtitle: const Text('印を付けたPDFを本棚にもう1件置きます'),
            onTap: () => Navigator.pop(c, 'savecopy'),
          ),
        if (doc.lastJobOutputs.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.output),
            title: const Text('変換したファイルを送る'),
            onTap: () => Navigator.pop(c, 'sendoutputs'),
          ),
        ListTile(
          leading: const Icon(Icons.delete, color: Colors.red),
          title: const Text('消す', style: TextStyle(color: Colors.red)),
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
          await Share.shareXFiles([XFile(file.path)], subject: doc.title);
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

  /// Office 文書のアイコン（形式ごとに色と形を変える）
  Widget _officeIcon(PdfDoc doc) {
    final (icon, color) = switch (doc.kind) {
      'docx' => (Icons.description, Colors.blue),
      'pptx' => (Icons.slideshow, Colors.orange),
      'xlsx' => (Icons.table_chart, Colors.green),
      _ => (Icons.insert_drive_file, Colors.grey),
    };
    return Container(
      color: Colors.grey.shade200,
      child: Icon(icon, color: color),
    );
  }

  /// Office 文書の補足行（簡易表示であることを本棚でも示す）
  String _officeSubtitle(PdfDoc doc) {
    return switch (doc.kind) {
      'pptx' => doc.pageCount > 0
          ? 'PowerPoint文書 ・ ${doc.pageCount}スライド（簡易表示）'
          : 'PowerPoint文書（簡易表示）',
      'xlsx' => doc.pageCount > 0
          ? 'Excel文書 ・ ${doc.pageCount}シート（簡易表示）'
          : 'Excel文書（簡易表示）',
      _ => 'Word文書（簡易表示）',
    };
  }

  /// OCR・変換の結果の印。成果物がある時は、触るとそのまま送れる
  Widget _jobNote(PdfDoc doc) {
    return InkWell(
      // UX-06：変換の成果物がある印は、タップでそのまま送れる
      onTap: (!doc.lastJobFailed && doc.lastJobOutputs.isNotEmpty)
          ? () => Share.shareXFiles(
              doc.lastJobOutputs.map((f) => XFile(f)).toList(),
              subject: doc.title)
          : null,
      child: Padding(
        padding: const EdgeInsets.only(top: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              doc.lastJobFailed ? Icons.error : Icons.check_circle,
              size: 14,
              color: doc.lastJobFailed ? Colors.red : Colors.green,
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                doc.lastJobNote!,
                style: TextStyle(
                  fontSize: 11,
                  fontWeight: doc.lastJobFailed
                      ? FontWeight.bold
                      : FontWeight.normal,
                  color: doc.lastJobFailed
                      ? Colors.red
                      : Colors.green.shade800,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (!doc.lastJobFailed && doc.lastJobOutputs.isNotEmpty)
              const Padding(
                padding: EdgeInsets.only(left: 4),
                child: Icon(Icons.share, size: 14, color: Colors.green),
              ),
          ],
        ),
      ),
    );
  }

  Widget _docTile(PdfDoc doc) {
    final selected = _selected.contains(doc.id);
    return ListTile(
      selected: selected,
      leading: SizedBox(
        width: 44,
        height: 56,
        child: doc.isOffice
            ? _officeIcon(doc)
            : FutureBuilder<List<int>?>(
                future: _thumb(store, doc),
                builder: (c, snap) {
                  if (snap.hasData && snap.data != null) {
                    return Image.memory(Uint8List.fromList(snap.data!),
                        fit: BoxFit.cover);
                  }
                  return Container(
                    color: Colors.grey.shade200,
                    child:
                        const Icon(Icons.picture_as_pdf, color: Colors.red),
                  );
                },
              ),
      ),
      title: Row(
        children: [
          Expanded(
              child: Text(doc.title,
                  maxLines: 1, overflow: TextOverflow.ellipsis)),
          if (doc.isSample)
            const Chip(
                label: Text('サンプル', style: TextStyle(fontSize: 10)),
                visualDensity: VisualDensity.compact),
          if (doc.favorite)
            const Icon(Icons.star, size: 16, color: Colors.amber),
        ],
      ),
      subtitle: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // UX-16：OCR完了は意味の読めないアイコンではなく文言で出す
          if (doc.isOffice)
            Text(_officeSubtitle(doc))
          else ...[
            Text(doc.pageCount > 0
                ? '${doc.lastPage + 1} / ${doc.pageCount} ページ${doc.ocrDone ? ' ・ 文字化済み' : ''}'
                : 'ページ数は開くと分かります'),
            if (doc.pageCount > 0)
              LinearProgressIndicator(value: doc.progress, minHeight: 3),
          ],
          // F44：スキャンした文書は、文字化で編集可能な形（Word等）にできることを伝える
          if (doc.fromScan && !doc.ocrDone)
            const Padding(
              padding: EdgeInsets.only(top: 2),
              child: Text('スキャンした文書です。開いて文字化すると、探したりWordにしたりできます',
                  style: TextStyle(fontSize: 11, color: Colors.grey)),
            ),
          // OCR・変換の結果の印（UX-02）。失敗は成功より目立つ形で残す。
          // 文書を開いて結果を見たら消える。
          if (doc.lastJobNote != null) _jobNote(doc),
        ],
      ),
      trailing: _selectMode
          // 結合は選んだ順につながるため、順番を数字で見せる
          ? selected
              ? CircleAvatar(
                  radius: 12,
                  backgroundColor: Theme.of(context).colorScheme.primary,
                  foregroundColor: Theme.of(context).colorScheme.onPrimary,
                  child: Text('${_selected.toList().indexOf(doc.id) + 1}',
                      style: const TextStyle(fontSize: 13)),
                )
              : const Icon(Icons.radio_button_unchecked)
          : null,
      onTap: () {
        if (_selectMode) {
          if (doc.isOffice) {
            ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                content: Text('Office文書は、開いて「PDFにする」から選べるようになります')));
            return;
          }
          setState(() {
            selected ? _selected.remove(doc.id) : _selected.add(doc.id);
          });
        } else {
          widget.onOpenDoc(doc);
        }
      },
      onLongPress: () {
        if (_selectMode) {
          setState(() => _selected.clear());
        } else {
          _docMenu(doc);
        }
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: store,
      builder: (context, _) {
        final cont = store.continueDoc;
        final docs = _visibleDocs;
        return Scaffold(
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
              if (_selectMode) ...[
                IconButton(
                  icon: const Icon(Icons.merge_type),
                  tooltip: '結合する',
                  onPressed: _selected.length >= 2 ? _mergeSelected : null,
                ),
                IconButton(
                  icon: const Icon(Icons.swap_horiz),
                  tooltip: '一括変換',
                  onPressed: _batchConvert,
                ),
                IconButton(
                  icon: const Icon(Icons.close),
                  tooltip: '選択をやめる',
                  onPressed: () => setState(() => _selected.clear()),
                ),
              ] else ...[
                IconButton(
                  icon: Icon(_searching ? Icons.close : Icons.search),
                  tooltip: '探す',
                  onPressed: () => setState(() {
                    _searching = !_searching;
                    if (!_searching) _query = '';
                  }),
                ),
                IconButton(
                  icon: const Icon(Icons.folder_open),
                  tooltip: '開く',
                  onPressed: _openMenu,
                ),
                IconButton(
                  icon: const Icon(Icons.info_outline),
                  tooltip: 'このアプリについて',
                  onPressed: () => Navigator.push(
                    context,
                    MaterialPageRoute(
                        builder: (_) => AboutScreen(store: store)),
                  ),
                ),
              ],
            ],
          ),
          // 小さい画面や横向きでも一覧に届くよう、全体を1つのスクロールにする
          body: CustomScrollView(slivers: [
            SliverToBoxAdapter(
              child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
              // B-2：初回（サンプルだけの本棚）は MOCK_v1 §2 の形にする。
              // 続きカードではなく「試し読み」の案内として一段弱く見せ、
              // 「開いてみる」ボタンと、自分のPDFの入れ方を添える。
              if (_isFirstRun(cont))
                _firstRunPanel(cont!)
              else if (cont != null && !_searching && !_selectMode)
                _continueCard(cont),
              // v1.4.0：使用ケース起点の入り口。続きカードの主役の座は
              // そのままに、その下へ「用事の言葉」で3件だけ置く（近道であり、
              // 既存導線の置き換えではない）。初回はリスト領域側に出す
              if (!_searching && !_selectMode && !_isFirstRun(cont))
                _useCaseEntries(),
              if (!_isFirstRun(cont))
              SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(horizontal: 12),
                child: Row(
                  children: [
                    ChoiceChip(
                      label: const Text('最近'),
                      selected: _tab == 0,
                      onSelected: (_) => setState(() => _tab = 0),
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: const Text('お気に入り'),
                      selected: _tab == 1,
                      onSelected: (_) => setState(() => _tab = 1),
                    ),
                    const SizedBox(width: 8),
                    ChoiceChip(
                      label: const Text('フォルダ'),
                      selected: _tab == 2,
                      onSelected: (_) => setState(() => _tab = 2),
                    ),
                    if (_tab == 2 && _folder.isNotEmpty) ...[
                      const SizedBox(width: 8),
                      DropdownButton<String>(
                        value: _folders.contains(_folder) ? _folder : null,
                        hint: const Text('選ぶ'),
                        items: _folders
                            .map((f) =>
                                DropdownMenuItem(value: f, child: Text(f)))
                            .toList(),
                        onChanged: (v) => setState(() => _folder = v ?? ''),
                      ),
                      IconButton(
                        icon: const Icon(Icons.close, size: 18),
                        tooltip: 'フォルダ選択をやめる',
                        onPressed: () => setState(() => _folder = ''),
                      ),
                    ],
                  ],
                ),
              ),
              if (!_isFirstRun(cont)) const Divider(height: 1),
              // UX-11：常設の使い方フッターは置かない（入口の文言側で伝える）
              ]),
            ),
            _buildListArea(docs),
          ]),
        );
      },
    );
  }

  /// リスト領域：フォルダ未選択時はフォルダ一覧、空の時は状態に合った案内を出す
  Widget _buildListArea(List<PdfDoc> docs) {
    Widget centered(Widget child) => SliverFillRemaining(
          hasScrollBody: false,
          child: Center(
              child: Padding(padding: const EdgeInsets.all(24), child: child)),
        );
    // B-2：初回はパネル側で案内する。v1.4.0：その下に使用ケースの
    // 入り口を並べ、試し読みと並んで最初に目に入る形にする
    if (_isFirstRun(store.continueDoc)) {
      return SliverToBoxAdapter(child: _useCaseEntries());
    }
    // UX-12：フォルダを選ぶ前の「フォルダ」タブは全件リストにしない
    if (_tab == 2 && _folder.isEmpty && _query.isEmpty && !_selectMode) {
      if (_folders.isEmpty) {
        return centered(const Text(
            'フォルダはまだありません。\n文書を長押しして「フォルダを決める」で作れます。',
            textAlign: TextAlign.center));
      }
      return SliverList.list(
        children: [
          const Padding(
            padding: EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Text('フォルダを選んでください',
                style: TextStyle(fontSize: 13, color: Colors.grey)),
          ),
          for (final f in _folders)
            ListTile(
              leading: const Icon(Icons.folder),
              title: Text(f),
              trailing:
                  Text('${store.docs.where((d) => d.folder == f).length}件'),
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
              const Icon(Icons.picture_as_pdf, size: 48, color: Colors.grey),
              const SizedBox(height: 12),
              const Text('まだ何もありません。'),
              const SizedBox(height: 12),
              FilledButton.icon(
                onPressed: _openMenu,
                icon: const Icon(Icons.folder_open),
                label: const Text('PDFを開く'),
              ),
            ],
          ),
        );
      }
      return centered(const Text('ここにはまだ何もありません。',
          style: TextStyle(color: Colors.grey)));
    }
    return SliverList.builder(
      itemCount: docs.length,
      itemBuilder: (c, i) => _docTile(docs[i]),
    );
  }

  /// 初回状態か（本棚にサンプルしかない）
  bool _isFirstRun(PdfDoc? cont) =>
      cont != null &&
      cont.isSample &&
      store.docs.length == 1 &&
      !_searching &&
      !_selectMode;

  /// 初回体験のパネル（B-2、MOCK_v1 §2）
  Widget _firstRunPanel(PdfDoc sample) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('まだ何もありません',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.bold)),
          const SizedBox(height: 12),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 44,
                height: 56,
                child: FutureBuilder<List<int>?>(
                  future: _thumb(store, sample),
                  builder: (c, snap) {
                    if (snap.hasData && snap.data != null) {
                      return Image.memory(Uint8List.fromList(snap.data!),
                          fit: BoxFit.cover);
                    }
                    return Container(
                      color: Colors.grey.shade200,
                      child: const Icon(Icons.picture_as_pdf,
                          color: Colors.red),
                    );
                  },
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(sample.title,
                        style: const TextStyle(
                            fontSize: 15, fontWeight: FontWeight.bold)),
                    Text(
                        sample.pageCount > 0
                            ? '${sample.pageCount}ページ・試し読み用'
                            : '試し読み用',
                        style: const TextStyle(
                            fontSize: 12, color: Colors.grey)),
                    const Text('開いて「書く」「署名」を試せます。',
                        style: TextStyle(fontSize: 12, color: Colors.grey)),
                    const SizedBox(height: 8),
                    FilledButton(
                      onPressed: () => widget.onOpenDoc(sample),
                      child: const Text('開いてみる'),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          const Text('自分のPDFは右上の「開く」から入れられます。',
              style: TextStyle(fontSize: 12, color: Colors.grey)),
        ],
      ),
    );
  }

  /// v1.4.0：使用ケース起点の入り口（需要調査のきっかけ上位から3件）。
  /// 文言は機能名ではなく用事の言葉で書き、既存機能への近道としてつなぐ
  Widget _useCaseEntries() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 4),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Padding(
            padding: EdgeInsets.only(left: 4, bottom: 6),
            child: Text('何をしたいですか？',
                style: TextStyle(
                    fontSize: 13,
                    fontWeight: FontWeight.bold,
                    color: Colors.grey)),
          ),
          _entryTile(
            icon: Icons.draw,
            title: 'サインして返したい',
            subtitle: '契約書・申込書に署名して、そのまま送る',
            onTap: _startSignFlow,
          ),
          _entryTile(
            icon: Icons.menu_book,
            title: '書類を読みたい',
            subtitle: '届いたPDFを選んで開く',
            onTap: _pickAndOpen,
          ),
          _entryTile(
            icon: Icons.document_scanner,
            title: '紙をスキャンして送りたい',
            subtitle: 'カメラで撮ってPDFにする',
            onTap: _scanAndOpen,
          ),
        ],
      ),
    );
  }

  Widget _entryTile({
    required IconData icon,
    required String title,
    required String subtitle,
    required VoidCallback onTap,
  }) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: ListTile(
        leading: Icon(icon, color: Theme.of(context).colorScheme.primary),
        title:
            Text(title, style: const TextStyle(fontWeight: FontWeight.bold)),
        subtitle: Text(subtitle),
        trailing: const Icon(Icons.chevron_right),
        onTap: onTap,
      ),
    );
  }

  Widget _continueCard(PdfDoc doc) {
    return Card(
      margin: const EdgeInsets.fromLTRB(12, 12, 12, 4),
      color: Theme.of(context).colorScheme.primaryContainer,
      child: InkWell(
        onTap: () => widget.onOpenDoc(doc),
        onLongPress: () => _docMenu(doc),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Row(
            children: [
              const Icon(Icons.play_circle_fill, size: 40),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('続きから読む',
                        style: TextStyle(
                            fontSize: 12, fontWeight: FontWeight.bold)),
                    Text(doc.title,
                        style: const TextStyle(
                            fontSize: 17, fontWeight: FontWeight.bold),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis),
                    Text(doc.pageCount > 0
                        ? '${doc.lastPage + 1} / ${doc.pageCount} ページ'
                        : ''),
                    if (doc.pageCount > 0)
                      LinearProgressIndicator(
                          value: doc.progress, minHeight: 4),
                    if (doc.lastJobNote != null) _jobNote(doc),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

// ファイル名ユーティリティ（未使用 import 防止用に公開）
String baseName(String path) => p.basename(path);
