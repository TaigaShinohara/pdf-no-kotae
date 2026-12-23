import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import 'core.dart';
import 'office.dart';
import 'office_viewer.dart';
import 'pdf_ops.dart';
import 'reader.dart';
import 'services.dart';
import 'shelf.dart';

void main() {
  runApp(const PdfNoKotaeApp());
}

class PdfNoKotaeApp extends StatelessWidget {
  const PdfNoKotaeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'PDFのこたえ',
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFFC2185B)),
        useMaterial3: true,
      ),
      home: const HomeShell(),
    );
  }
}

class HomeShell extends StatefulWidget {
  const HomeShell({super.key});

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  final LibraryStore _store = LibraryStore();
  final JobManager _jobs = JobManager();
  bool _ready = false;
  // 本棚を読み終える前に取り込むと、読み込みで上書きされて消えてしまう
  final Completer<void> _loaded = Completer<void>();
  static const _intentChannel = MethodChannel('pdf_no_kotae/intent');

  @override
  void initState() {
    super.initState();
    // R-06（v1.6.0）：実行中に他アプリから共有された PDF を受け取る。
    // ネイティブ側（onNewIntent）が "onSharedFile" で知らせてくるので、
    // 起動処理より先に受け口を登録しておく。
    _intentChannel.setMethodCallHandler(_onIntentCall);
    _init();
  }

  Future<void> _onIntentCall(MethodCall call) async {
    if (call.method == 'onSharedFailed') {
      await _loaded.future;
      _showShareError();
      return;
    }
    if (call.method != 'onSharedFile') return;
    final path = call.arguments as String?;
    if (path == null || path.isEmpty) return;
    await _importSharedFile(path);
  }

  Future<void> _init() async {
    // v1.5.0：読み込みで例外が出ても、起動画面のまま固まらないように
    // 必ず _ready へ進める
    try {
      await _store.load();
      if (_store.docs.isEmpty) {
        await _importSample();
      }
    } catch (_) {
      // ライブラリが読めなくても本棚（空）までは出す
    }
    _loaded.complete();
    unawaited(sweepTempFiles());
    if (mounted) setState(() => _ready = true);
    await _handleSharedIntent();
  }

  Future<void> _importSample() async {
    try {
      final data = await rootBundle.load('assets/sample.pdf');
      final tmp = File(p.join(_store.exportsDir.path, 'sample_src.pdf'));
      await tmp.writeAsBytes(data.buffer.asUint8List());
      final doc = await _store.importFile(tmp,
          title: 'はじめに（サンプル）', isSample: true);
      final bytes = await File(_store.filePathOf(doc)).readAsBytes();
      final info = await PdfOps.info(bytes);
      doc.pageCount = info.pageCount;
      doc.lastOpenedAt = 1;
      await _store.save();
      await tmp.delete().catchError((_) => tmp);
    } catch (_) {
      // サンプルが無くても本棚は使える
    }
  }

  Future<void> _handleSharedIntent() async {
    try {
      final path =
          await _intentChannel.invokeMethod<String>('getInitialSharedFile');
      if (path != null && path.isNotEmpty) {
        await _importSharedFile(path);
      }
    } catch (_) {
      // 共有経由でない通常起動
    }
  }

  /// 共有されたファイルを本棚に取り込んで、そのまま開く。
  /// 起動時の回収（_handleSharedIntent）と実行中の受け取り（_onIntentCall）の共通処理。
  /// v1.7.0：PDF に加えて Office 文書（簡易表示）も受け取る。
  /// 題名はファイル名から付くので、ネイティブ側は元の名前のまま渡してくる。
  Future<void> _importSharedFile(String path) async {
    await _loaded.future;
    final file = File(path);
    try {
      final kind = officeKindOfFileName(path);
      if (kind == 'legacy') {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
              const SnackBar(content: Text(legacyOfficeMessage)));
        }
        return;
      }
      if (kind != null) {
        final doc = await _store.importOfficeFile(file, kind: kind);
        await deleteTempCopy(file);
        if (mounted) _openDoc(doc);
        return;
      }
      final doc = await _store.importFile(file);
      await deleteTempCopy(file);
      final bytes = await File(_store.filePathOf(doc)).readAsBytes();
      try {
        final info = await PdfOps.info(bytes);
        doc.pageCount = info.pageCount;
        await _store.save();
      } catch (_) {}
      if (mounted) _openDoc(doc);
    } catch (_) {
      // 取り込みに失敗しても本棚はそのまま使える
      _showShareError();
    }
  }

  void _showShareError() {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(friendlyErrorMessage('受け取れませんでした'))));
  }

  Future<void> _importImages(List<File> images) async {
    final bytes = await PdfOps.imagesToPdf(images);
    for (final f in images) {
      await deleteTempCopy(f);
    }
    final doc = await _store.registerBytes(bytes, '画像から作ったPDF');
    final info = await PdfOps.info(bytes);
    doc.pageCount = info.pageCount;
    await _store.save();
  }

  /// スキャンで作ったPDFの取り込み（F42）
  Future<void> _importScanPdf(File pdfFile) async {
    final doc = await _store.importFile(pdfFile,
        title: 'スキャン ${DateTime.now().month}/${DateTime.now().day}',
        fromScan: true);
    await deleteTempCopy(pdfFile);
    try {
      final bytes = await File(_store.filePathOf(doc)).readAsBytes();
      final info = await PdfOps.info(bytes);
      doc.pageCount = info.pageCount;
    } catch (_) {
      doc.pageCount = 0;
    }
    await _store.save();
  }

  void _openDoc(PdfDoc doc, {bool startWithSign = false}) {
    // v1.7.0：Office 文書は簡易ビューアで開く
    if (doc.isOffice) {
      Navigator.push(
        context,
        MaterialPageRoute(
          builder: (_) => OfficeViewerScreen(
            store: _store,
            doc: doc,
            onOpenPdfDoc: (pdfDoc) => _openDoc(pdfDoc),
          ),
        ),
      );
      return;
    }
    Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) => ReaderScreen(
          store: _store,
          jobs: _jobs,
          doc: doc,
          onImportImages: _importImages,
          onImportScanPdf: _importScanPdf,
          startWithSign: startWithSign,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (!_ready) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return ListenableBuilder(
      listenable: _jobs,
      builder: (context, _) => ShelfScreen(
        store: _store,
        jobs: _jobs,
        onOpenDoc: _openDoc,
        onOpenForSign: (doc) => _openDoc(doc, startWithSign: true),
        onImportImages: _importImages,
      ),
    );
  }
}
