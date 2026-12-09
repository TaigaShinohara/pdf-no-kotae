import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdfx/pdfx.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' show PdfPermissionsFlags;
import 'package:wakelock_plus/wakelock_plus.dart';

import 'core.dart';
import 'page_ops.dart';
import 'pdf_ops.dart';
import 'services.dart';
import 'tool_sheet.dart';

class ReaderScreen extends StatefulWidget {
  const ReaderScreen({
    super.key,
    required this.store,
    required this.jobs,
    required this.doc,
    required this.onImportImages,
    this.onImportScanPdf,
    this.startWithSign = false,
  });

  final LibraryStore store;
  final JobManager jobs;
  final PdfDoc doc;

  /// テスト用シーム（R-07）：文書オープンの差し替え口。実運用では常に null。
  /// pdfx のネイティブ描画が動かないテスト環境でも、最重要導線
  /// 「サインして返す」を通しで自動テストで守るためにある。
  @visibleForTesting
  static Future<PdfDocument> Function(String path, String? password)?
      debugOpenDocument;

  final Future<void> Function(List<File> images) onImportImages;
  // 本棚の「サインして返したい」入り口から開いた時は、読み込み完了後に
  // 署名シートを自動で出す（v1.4.0：使用ケース起点の直行導線）
  final bool startWithSign;
  // スキャンで作ったPDFの取り込み（F42：読む画面の道具からも作れる）
  final Future<void> Function(File pdfFile)? onImportScanPdf;

  @override
  State<ReaderScreen> createState() => _ReaderScreenState();
}

class _ReaderScreenState extends State<ReaderScreen> {
  PdfDocument? _pdf;
  PageController? _pageController;
  int _page = 0;
  bool _showBars = true;
  bool _loading = true;
  String? _error;
  String? _password;
  int _version = 0; // ファイル差し替え時の再描画キー
  Map<int, String> _texts = {};
  List<OutlineItem> _outline = [];
  AnnKind? _annMode;
  List<int>? _pendingSignature; // 署名画像バイト列（配置待ち）
  bool _signKickDone = false; // 署名直行の自動表示は初回読み込みの1回だけ
  bool _keepAwake = false;
  bool _speaking = false;
  int _speakingPage = 0; // 読み上げ中のページ（UX-15の帯表示用）
  final FlutterTts _tts = FlutterTts();
  bool _textMode = false;
  Timer? _autoHideTimer;
  // A-4：ページ画像の先読みキャッシュ（前後のページを先に描いておく）
  final PageImageCache _pageCache = PageImageCache();
  // F06：連続スクロール表示の操作キー
  final _continuousKey = GlobalKey<_ContinuousScrollViewState>();

  LibraryStore get store => widget.store;
  PdfDoc get doc => widget.doc;
  String get path => store.filePathOf(doc);
  int get pageCount => _pdf?.pagesCount ?? doc.pageCount;

  @override
  void initState() {
    super.initState();
    _page = doc.lastPage;
    // v1.5.0：読み上げが失敗した時は「読み上げ中」を必ず戻す
    _tts.setErrorHandler((_) {
      if (mounted) setState(() => _speaking = false);
    });
    _open();
    _loadTexts();
    // UX-03：開いた直後だけバーを数秒見せ、その後は本文だけにする（FLOW_v2 §2）
    _autoHideTimer = Timer(const Duration(seconds: 3), () {
      if (mounted && _annMode == null && _pendingSignature == null) {
        setState(() => _showBars = false);
      }
    });
  }

  @override
  void dispose() {
    _autoHideTimer?.cancel();
    _tts.stop();
    WakelockPlus.disable();
    _pdf?.close();
    _pageController?.dispose();
    super.dispose();
  }

  // v1.5.0：_open の世代。署名貼り・ページ操作などで _open が重なった時、
  // 古い世代の完了が新しい文書を上書きしないようにする
  int _openGen = 0;

  Future<void> _open() async {
    final gen = ++_openGen;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final pdf = await (ReaderScreen.debugOpenDocument
              ?.call(path, _password) ??
          PdfDocument.openFile(path, password: _password));
      if (gen != _openGen) {
        await pdf.close();
        return;
      }
      await _pdf?.close();
      _pdf = pdf;
      doc.pageCount = pdf.pagesCount;
      if (_page >= pdf.pagesCount) _page = 0;
      _resetPageController();
      doc.lastOpenedAt = DateTime.now().millisecondsSinceEpoch;
      doc.lastPage = _page;
      await store.save();
      // 目次は裏で取る
      final bytes = await File(path).readAsBytes();
      PdfOps.info(bytes, password: _password).then((info) {
        if (mounted) setState(() => _outline = info.outline);
      }).catchError((_) {});
      _pageCache.clear();
      setState(() => _loading = false);
      _notifyPendingJobResult();
      _prefetchAround(_page);
      // v1.4.0：「サインして返したい」から開いたら、署名シートまで一直線に進む
      if (widget.startWithSign && !_signKickDone) {
        _signKickDone = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _showSignSheet();
        });
      }
    } catch (e) {
      if (gen != _openGen) return; // 新しい _open が走っている
      // パスワード付きか確認（ファイル自体が読めない場合もここで受ける）
      var needs = false;
      try {
        final bytes = await File(path).readAsBytes();
        needs = await PdfOps.needsPassword(bytes);
      } catch (_) {
        needs = false;
      }
      if (needs && mounted) {
        final ok = await _askPassword(wrong: _password != null);
        if (ok) {
          _open();
          return;
        }
      }
      if (mounted) {
        setState(() {
          _loading = false;
          _error = '開けませんでした。ファイルが壊れているか、対応できない形式です。';
        });
      }
    }
  }

  // ---------- ページ先読み（A-4） ----------

  String _pageKey(int i) => '${doc.id}_${_version}_$i';

  Future<PageImage> _renderPage(int i) async {
    final pdf = _pdf!;
    final page = await pdf.getPage(i + 1);
    try {
      final aspect = page.width / page.height;
      final image = await page.render(
        width: page.width * 2,
        height: page.height * 2,
        format: PdfPageImageFormat.png,
      );
      return (image?.bytes, aspect);
    } finally {
      await page.close();
    }
  }

  Future<PageImage> _pageFuture(int i) =>
      _pageCache.get(_pageKey(i), () => _renderPage(i));

  /// 表示中ページの前後を先読みしておく
  void _prefetchAround(int i) {
    if (_pdf == null) return;
    for (final j in [i + 1, i - 1, i + 2]) {
      if (j < 0 || j >= pageCount) continue;
      _pageCache.prefetch(_pageKey(j), () => _renderPage(j));
    }
  }

  Future<bool> _askPassword({bool wrong = false}) async {
    // v1.5.0：再帰ではなくループで聞き直す（間違うたびに呼び出しが
    // 積み上がらないように）
    var showWrong = wrong;
    while (true) {
      final ctrl = TextEditingController();
      final pw = await showDialog<String>(
        context: context,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          title: const Text('パスワード付きPDF'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            if (showWrong)
              const Text('パスワードが違います。もう一度入れてください。',
                  style: TextStyle(color: Colors.red)),
            const Text('開くためのパスワードを入れてください。'),
            TextField(
              controller: ctrl,
              obscureText: true,
              autofocus: true,
              decoration: const InputDecoration(labelText: 'パスワード'),
            ),
          ]),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, ''),
                child: const Text('やめる')),
            FilledButton(
                onPressed: () => Navigator.pop(c, ctrl.text),
                child: const Text('開く')),
          ],
        ),
      );
      if (pw == null || pw.isEmpty) return false;
      final bytes = await File(path).readAsBytes();
      final valid = await PdfOps.checkPassword(bytes, pw);
      if (valid) {
        _password = pw;
        return true;
      }
      showWrong = true;
    }
  }

  Future<void> _loadTexts() async {
    final cached = await store.loadTexts(doc.id);
    if (cached.isNotEmpty) {
      if (mounted) setState(() => _texts = cached);
      return;
    }
    try {
      final bytes = await File(path).readAsBytes();
      // v1.5.0：抽出は別 isolate で（大きなPDFでも画面が固まらない）
      final texts =
          await PdfOps.extractTextsIsolated(bytes, password: _password);
      await store.saveTexts(doc.id, texts);
      if (mounted) setState(() => _texts = texts);
    } catch (_) {
      // 抽出できない文書（スキャンのみ等）は OCR で補う
    }
  }

  String _pageText(int page) => _texts[page] ?? '';

  // ---------- ジョブ結果の受け皿（UX-02） ----------

  /// ジョブを終え、結果を文書に残す。
  /// 本棚のタイルに印が出て、次に文書を開いた時に知らせる（FLOW_v2 §3）。
  /// [outputs] は変換の成果物（UX-06：結果通知から「送る」を出すための受け皿）。
  Future<void> _finishJob(Job job,
      {bool failed = false,
      required String note,
      List<String> outputs = const []}) async {
    widget.jobs.finish(job, failed: failed, note: note);
    doc.lastJobNote = note;
    doc.lastJobFailed = failed;
    doc.lastJobOutputs = failed ? [] : outputs;
    await store.save();
  }

  /// 開いた時、まだ見せていないジョブ結果があれば1回だけ知らせて消す。
  /// 成果物がある結果では「送る」アクションを付ける（UX-06）。
  void _notifyPendingJobResult() {
    final note = doc.lastJobNote;
    if (note == null) return;
    final failed = doc.lastJobFailed;
    final outputs = failed ? const <String>[] : [...doc.lastJobOutputs];
    doc.lastJobNote = null;
    doc.lastJobFailed = false;
    doc.lastJobOutputs = [];
    store.save();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(note),
        backgroundColor: failed ? Colors.red.shade700 : null,
        duration: Duration(seconds: failed ? 8 : 4),
        action: outputs.isEmpty
            ? null
            : SnackBarAction(
                label: '送る',
                onPressed: () => Share.shareXFiles(
                    outputs.map((f) => XFile(f)).toList(),
                    subject: doc.title),
              ),
      ));
    });
  }

  /// 見開き時は2ページで1表示になるため、ページ番号と表示位置を変換する（F03）
  int _displayIndex(int page) => doc.spreadMode ? page ~/ 2 : page;

  void _resetPageController() {
    _pageController?.dispose();
    _pageController = PageController(initialPage: _displayIndex(_page));
  }

  void _jumpTo(int page) {
    final target = page.clamp(0, pageCount - 1);
    if (_textMode) {
      // UX-05：テキスト表示中は PageView が無いので _page を直接切り替える。
      // 元の見た目に戻した時も同じページが出るようコントローラも作り直す。
      if (target == _page) return;
      setState(() => _page = target);
      doc.lastPage = target;
      store.save();
      _resetPageController();
      return;
    }
    if (doc.effectiveViewMode == 2) {
      // F06：連続スクロールはスクロール位置で移動する
      setState(() => _page = target);
      doc.lastPage = target;
      store.save();
      _continuousKey.currentState?.jumpTo(target);
      return;
    }
    _pageController?.animateToPage(_displayIndex(target),
        duration: const Duration(milliseconds: 250), curve: Curves.easeOut);
  }

  Future<void> _onPageChanged(int page) async {
    setState(() => _page = page);
    doc.lastPage = page;
    await store.save();
    _prefetchAround(page);
  }

  // ---------- 注釈 ----------
  void _handleAnnotateDrag(int page, Offset start, Offset end, Size size) {
    if (_annMode == null) return;
    double nx(double v) => (v / size.width).clamp(0.0, 1.0);
    double ny(double v) => (v / size.height).clamp(0.0, 1.0);
    switch (_annMode!) {
      case AnnKind.highlight:
      case AnnKind.underline:
      case AnnKind.strikethrough:
        final rect = [
          nx(start.dx < end.dx ? start.dx : end.dx),
          ny(start.dy < end.dy ? start.dy : end.dy),
          nx((start.dx - end.dx).abs()),
          ny((start.dy - end.dy).abs()),
        ];
        if (rect[2] < 0.01 || rect[3] < 0.005) return;
        doc.annotations = [
          ...doc.annotations,
          Annotation(
            id: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
            page: page,
            kind: _annMode!,
            rect: rect,
          )
        ];
        store.save();
        setState(() {});
      case AnnKind.stroke:
        // ドラッグ中は _stroke に貯めて終了時に確定（_handleStrokeEnd）
        break;
      case AnnKind.note:
        break;
    }
  }

  Future<void> _handleTap(int page, Offset pos, Size size) async {
    if (_pendingSignature != null) {
      await _placeSignature(page, pos, size);
      return;
    }
    if (_annMode == AnnKind.note) {
      // v1.5.0：座標が取れていない時は割り算で壊れた値を作らない
      if (size.width <= 0 || size.height <= 0) return;
      final ctrl = TextEditingController();
      final text = await showDialog<String>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('メモ'),
          content: TextField(controller: ctrl, autofocus: true, maxLines: 3),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c), child: const Text('やめる')),
            FilledButton(
                onPressed: () => Navigator.pop(c, ctrl.text.trim()),
                child: const Text('残す')),
          ],
        ),
      );
      if (text != null && text.isNotEmpty) {
        doc.annotations = [
          ...doc.annotations,
          Annotation(
            id: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
            page: page,
            kind: AnnKind.note,
            rect: [
              (pos.dx / size.width).clamp(0.0, 1.0),
              (pos.dy / size.height).clamp(0.0, 1.0),
              0,
              0
            ],
            text: text,
          )
        ];
        await store.save();
        setState(() {});
      }
      return;
    }
    // UX-09：書くモード中はタップでバーを切り替えない
    // （書くバーが消えて、モードの出口を見失うのを防ぐ）
    if (_annMode != null) return;
    setState(() => _showBars = !_showBars);
  }

  Future<void> _placeSignature(int page, Offset pos, Size size) async {
    final sig = _pendingSignature!;
    setState(() => _pendingSignature = null);
    try {
      final bytes = await File(path).readAsBytes();
      // 署名画像の縦横比に合わせて貼る（F41：文字・画像の署名でも潰れない形）
      var aspect = 0.35 / 0.12; // 従来の手書き署名の想定比
      try {
        final codec = await ui.instantiateImageCodec(Uint8List.fromList(sig));
        final frame = await codec.getNextFrame();
        aspect = frame.image.width / frame.image.height;
        frame.image.dispose();
      } catch (_) {}
      const w = 0.35;
      var h = w * (size.width / size.height) / aspect;
      if (h > 0.5) h = 0.5;
      final rect = [
        (pos.dx / size.width - w / 2).clamp(0.0, 1 - w),
        (pos.dy / size.height - h / 2).clamp(0.0, 1 - h),
        w,
        h,
      ];
      final out = await PdfOps.stampImage(bytes, page, sig, rect,
          password: _password);
      await writeFileAtomically(File(path), out);
      _version++;
      await _open();
      if (mounted) {
        if (widget.startWithSign) {
          // v1.4.0：直行導線の仕上げとして、そのまま「送る」へつなぐ
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('署名を貼りました。次は相手に送りましょう'),
            action: SnackBarAction(
                label: '送る', onPressed: () => _showSendSheet()),
            duration: const Duration(seconds: 6),
          ));
        } else {
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('署名を貼って、この文書に保存しました')));
        }
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('署名を貼る'))));
      }
    }
  }

  // ---------- ツールシートのアクション ----------
  Future<void> _showTools() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (c) => ToolSheet(
        actions: ToolActions(
          keepAwake: _keepAwake,
          spreadMode: doc.spreadMode,
          onWrite: () {
            Navigator.pop(c);
            _showWriteBar();
          },
          onSign: () {
            Navigator.pop(c);
            _showSignSheet();
          },
          onPages: () async {
            Navigator.pop(c);
            await Navigator.push(
              context,
              MaterialPageRoute(
                builder: (_) => PageOpsScreen(
                    store: store, doc: doc, password: _password),
              ),
            );
            _version++;
            _open();
          },
          onSend: () {
            Navigator.pop(c);
            _showSendSheet();
          },
          onOcr: () {
            Navigator.pop(c);
            _startOcr();
          },
          onConvert: () {
            Navigator.pop(c);
            _showConvertSheet();
          },
          onImageToPdf: () async {
            Navigator.pop(c);
            final result = await FilePicker.platform
                .pickFiles(type: FileType.image, allowMultiple: true);
            if (result == null) return;
            final files = result.files
                .where((f) => f.path != null)
                .map((f) => File(f.path!))
                .toList();
            if (files.isNotEmpty) {
              await widget.onImportImages(files);
              if (mounted) Navigator.pop(context);
            }
          },
          onReadAloud: () {
            Navigator.pop(c);
            _toggleReadAloud();
          },
          onToggleKeepAwake: () async {
            Navigator.pop(c);
            setState(() => _keepAwake = !_keepAwake);
            if (_keepAwake) {
              await WakelockPlus.enable();
            } else {
              await WakelockPlus.disable();
            }
          },
          onSecurity: () {
            Navigator.pop(c);
            _showSecuritySheet();
          },
          onCompress: () {
            Navigator.pop(c);
            _showCompressSheet();
          },
          onToggleSpread: () async {
            Navigator.pop(c);
            doc.spreadMode = !doc.spreadMode;
            await store.save();
            _resetPageController();
            setState(() {});
          },
          onScan: () async {
            Navigator.pop(c);
            await _runScan();
          },
        ),
      ),
    );
  }

  /// 表示モードを順に切り替える（F06：めくり→縦ページ→連続スクロール）
  Future<void> _cycleViewMode() async {
    doc.effectiveViewMode = (doc.effectiveViewMode + 1) % 3;
    await store.save();
    _resetPageController();
    setState(() {});
  }

  /// カメラスキャン（F42）。作ったPDFは本棚へ入れ、読む画面は閉じる。
  Future<void> _runScan() async {
    final import = widget.onImportScanPdf;
    if (import == null) return;
    try {
      final file = await ScanService.scanToPdfFile();
      if (file == null) return; // キャンセル
      await import(file);
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('スキャン'))));
      }
    }
  }

  // ---------- パスワード（F59/F60/F61） ----------

  Future<void> _showSecuritySheet() async {
    final hasPassword = _password != null;
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.lock),
            title: Text(hasPassword ? 'パスワードを変える' : 'パスワードを付ける'),
            subtitle: const Text('開く時にパスワードが必要になります。印刷・コピーなどの許可も選べます'),
            onTap: () => Navigator.pop(c, 'set'),
          ),
          if (hasPassword)
            ListTile(
              leading: const Icon(Icons.lock_open),
              title: const Text('パスワードを外す'),
              subtitle: const Text('この文書のコピーは、パスワードなしで開けるようになります'),
              onTap: () => Navigator.pop(c, 'remove'),
            ),
        ]),
      ),
    );
    if (choice == 'set') {
      await _setPasswordFlow();
    } else if (choice == 'remove') {
      await _removePasswordFlow();
    }
  }

  Future<void> _setPasswordFlow() async {
    final pwCtrl = TextEditingController();
    final pw2Ctrl = TextEditingController();
    var allowPrint = true;
    var allowCopy = true;
    var allowEdit = true;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setDialogState) => AlertDialog(
          title: const Text('パスワードを付ける'),
          content: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              TextField(
                controller: pwCtrl,
                obscureText: true,
                autofocus: true,
                decoration: const InputDecoration(labelText: 'パスワード'),
              ),
              TextField(
                controller: pw2Ctrl,
                obscureText: true,
                decoration: const InputDecoration(labelText: 'パスワード（確認）'),
              ),
              const SizedBox(height: 8),
              const Align(
                alignment: Alignment.centerLeft,
                child: Text('開いた人に許可すること',
                    style: TextStyle(fontSize: 13, color: Colors.grey)),
              ),
              CheckboxListTile(
                value: allowPrint,
                onChanged: (v) =>
                    setDialogState(() => allowPrint = v ?? true),
                title: const Text('印刷'),
                dense: true,
              ),
              CheckboxListTile(
                value: allowCopy,
                onChanged: (v) =>
                    setDialogState(() => allowCopy = v ?? true),
                title: const Text('文字のコピー'),
                dense: true,
              ),
              CheckboxListTile(
                value: allowEdit,
                onChanged: (v) =>
                    setDialogState(() => allowEdit = v ?? true),
                title: const Text('編集・注釈'),
                dense: true,
              ),
              const Text('許可の設定は、対応したアプリで守られます。',
                  style: TextStyle(fontSize: 12, color: Colors.grey)),
            ]),
          ),
          actions: [
            TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('やめる')),
            FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('付ける')),
          ],
        ),
      ),
    );
    if (ok != true) return;
    final pw = pwCtrl.text;
    if (pw.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('パスワードが空です。もう一度試してください。')));
      }
      return;
    }
    if (pw != pw2Ctrl.text) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('確認のパスワードが一致しません。もう一度試してください。')));
      }
      return;
    }
    final permissions = <PdfPermissionsFlags>[
      if (allowPrint) ...[
        PdfPermissionsFlags.print,
        PdfPermissionsFlags.fullQualityPrint,
      ],
      if (allowCopy) ...[
        PdfPermissionsFlags.copyContent,
        PdfPermissionsFlags.accessibilityCopyContent,
      ],
      if (allowEdit) ...[
        PdfPermissionsFlags.editContent,
        PdfPermissionsFlags.editAnnotations,
        PdfPermissionsFlags.fillFields,
        PdfPermissionsFlags.assembleDocument,
      ],
    ];
    try {
      final bytes = await File(path).readAsBytes();
      final out = await PdfOps.setPassword(bytes,
          currentPassword: _password,
          newPassword: pw,
          permissions: permissions);
      await writeFileAtomically(File(path), out);
      _password = pw;
      _version++;
      await _open();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('パスワードを設定しました')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('パスワードの設定'))));
      }
    }
  }

  Future<void> _removePasswordFlow() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('パスワードを外しますか？'),
        content: const Text('この文書は、パスワードなしで開けるようになります。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('外す')),
        ],
      ),
    );
    if (ok != true || _password == null) return;
    try {
      final bytes = await File(path).readAsBytes();
      final out = await PdfOps.removePassword(bytes, password: _password!);
      await writeFileAtomically(File(path), out);
      _password = null;
      _version++;
      await _open();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('パスワードを外しました')));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('パスワードを外す'))));
      }
    }
  }

  // ---------- 圧縮（F62） ----------

  Future<void> _showCompressSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.compress),
            title: const Text('そのまま圧縮'),
            subtitle: const Text('文字はそのまま残ります。減り方は控えめです'),
            onTap: () => Navigator.pop(c, 'stream'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_size_select_small),
            title: const Text('しっかり圧縮'),
            subtitle: const Text('ページが画像になります（文字の検索・コピーはできなくなります）'),
            onTap: () => Navigator.pop(c, 'render'),
          ),
        ]),
      ),
    );
    if (choice == null) return;
    if (widget.jobs.jobForDoc(doc.id) != null) return;
    final job = widget.jobs.start(doc.id, JobKind.compress, '圧縮中');
    unawaited(_runCompress(choice, job));
  }

  Future<void> _runCompress(String choice, Job job) async {
    try {
      final bytes = await File(path).readAsBytes();
      final before = bytes.length;
      List<int> out;
      var lostAnnotations = false;
      if (choice == 'stream') {
        out = await PdfOps.compressStreams(bytes, password: _password);
      } else {
        // ページを画像にして組み直す（文字は画像になる）
        // v1.5.0：文書は1回だけ開いて全ページを描く
        final images = <List<int>>[];
        final total = pageCount;
        await PageRenderer.renderAllPages(path,
            password: _password, scale: 1.5, onPage: (pageNumber, png) async {
          if (png != null) {
            final decoded = img.decodeImage(png);
            if (decoded != null) {
              images.add(img.encodeJpg(decoded, quality: 72));
            }
          }
          if (total > 0) widget.jobs.update(job, pageNumber / total);
        });
        if (images.isEmpty) throw StateError('no pages rendered');
        out = await PdfOps.imagesBytesToPdf(images);
        lostAnnotations = doc.annotations.isNotEmpty;
      }
      final after = out.length;
      if (after < before) {
        await writeFileAtomically(File(path), out);
        if (lostAnnotations) {
          doc.annotations = [];
          await store.save();
        }
        _version++;
        await _open();
        await _finishJob(job,
            note: '圧縮が終わりました：${formatBytes(before)} → ${formatBytes(after)}'
                '${lostAnnotations ? '（注釈は消えました）' : ''}');
      } else {
        await _finishJob(job,
            note: '圧縮しましたが、サイズはほとんど変わりませんでした'
                '（${formatBytes(before)}）');
      }
    } catch (_) {
      await _finishJob(job,
          failed: true,
          note: '圧縮できませんでした。時間をおいて、もう一度試してください。');
    }
  }

  void _showWriteBar() {
    setState(() => _annMode = AnnKind.highlight);
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: const Text('書くモード：ページの上でなぞると印がつきます'),
      action: SnackBarAction(
          label: '終わる', onPressed: () => setState(() => _annMode = null)),
      duration: const Duration(seconds: 4),
    ));
  }

  Future<void> _showSignSheet() async {
    final bytes = await File(path).readAsBytes();
    final fields = await PdfOps.formFields(bytes, password: _password);
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => _SignSheet(
        fields: fields,
        savedSignatures: store.listSignatures(),
        onFillForm: (values) async {
          final out =
              await PdfOps.fillForm(bytes, values, password: _password);
          await writeFileAtomically(File(path), out);
          _version++;
          await _open();
        },
        onSignatureReady: (png, save) async {
          // F41：作った署名は保存して次回も使えるようにする
          if (save) {
            try {
              await store.saveSignature(png);
            } catch (_) {}
          }
          setState(() => _pendingSignature = png);
          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
              content: Text('署名の置き場所を、ページの上でタップしてください')));
        },
        onDeleteSaved: (f) async {
          await store.deleteSignature(f);
        },
      ),
    );
  }

  Future<void> _showSendSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.share),
            title: const Text('共有する（印を付けたまま送ります）'),
            subtitle: const Text('印はPDFの注釈として入るので、他のアプリでも見えます'),
            onTap: () => Navigator.pop(c, 'share'),
          ),
          ListTile(
            leading: const Icon(Icons.save_alt),
            title: const Text('ファイルとして保存（印つき）'),
            subtitle: const Text('印を付けたPDFを本棚にもう1件置きます'),
            onTap: () => Navigator.pop(c, 'save'),
          ),
          ListTile(
            leading: const Icon(Icons.print),
            title: const Text('印刷する'),
            onTap: () => Navigator.pop(c, 'print'),
          ),
        ]),
      ),
    );
    if (choice == null) return;
    try {
      final bytes = await File(path).readAsBytes();
      if (choice == 'share') {
        // A-1：共有は PDF 標準注釈つきで送る（他のアプリ・PCでも見える）
        final out = await PdfOps.applyStandardAnnotations(
            bytes, doc.annotations,
            password: _password);
        final tmp = File(p.join(store.exportsDir.path, '${doc.title}.pdf'));
        await tmp.writeAsBytes(out);
        await Share.shareXFiles([XFile(tmp.path)], subject: doc.title);
      } else if (choice == 'save') {
        // A-2：保存先が見える形（本棚にもう1件）で残す
        final out = await PdfOps.applyStandardAnnotations(
            bytes, doc.annotations,
            password: _password);
        final nd = await store.registerBytes(out, '${doc.title}（印つき）');
        final info = await PdfOps.info(out);
        nd.pageCount = info.pageCount;
        await store.save();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(SnackBar(
              content:
                  Text('「${nd.title}」を本棚に保存しました（このアプリの中にあります）')));
        }
      } else {
        // 印刷は平らに焼き込む（メモの日本語は画像化して入れる：A-3）
        final baked = await PdfOps.bakeAnnotations(bytes, doc.annotations,
            password: _password);
        await Printing.layoutPdf(
            onLayout: (_) async => Uint8List.fromList(baked));
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(friendlyErrorMessage('送る'))));
      }
    }
  }

  Future<void> _startOcr() async {
    if (widget.jobs.jobForDoc(doc.id) != null) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('文字化（OCR）'),
        content: const Text(
            '画質が低いと文字化できないことがあります。\n処理は端末の中だけで行い、裏で回ります。'),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('始める')),
        ],
      ),
    );
    if (ok != true) return;
    final job = widget.jobs.start(doc.id, JobKind.ocr, '文字化中');
    try {
      final result = await OcrService.recognizeAll(path,
          password: _password,
          pageCount: pageCount,
          onProgress: (v) => widget.jobs.update(job, v));
      final merged = {..._texts};
      result.forEach((k, v) {
        if ((merged[k] ?? '').trim().isEmpty && v.trim().isNotEmpty) {
          merged[k] = v;
        }
      });
      await store.saveTexts(doc.id, merged);
      doc.ocrDone = true;
      await store.save();
      if (mounted) setState(() => _texts = merged);
      await _finishJob(job,
          note: '文字化（OCR）が終わりました。文字を探したり、読み上げたりできるようになりました。');
    } catch (e) {
      await _finishJob(job,
          failed: true,
          note: '文字化（OCR）できませんでした。'
              '画質が低いと文字化できないことがあります。'
              '別のPDFで試すか、文字化なしでそのまま読めます。');
    }
  }

  Future<void> _showConvertSheet() async {
    final choice = await showModalBottomSheet<String>(
      context: context,
      builder: (c) => SafeArea(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          ListTile(
            leading: const Icon(Icons.text_snippet),
            title: const Text('テキストにする'),
            onTap: () => Navigator.pop(c, 'text'),
          ),
          ListTile(
            leading: const Icon(Icons.image),
            title: const Text('画像にする（ページごと）'),
            onTap: () => Navigator.pop(c, 'images'),
          ),
          if (doc.annotations.isNotEmpty)
            ListTile(
              leading: const Icon(Icons.brush),
              title: const Text('画像にする（印つき）'),
              subtitle: const Text('付けた印も一緒に画像に入ります'),
              onTap: () => Navigator.pop(c, 'imagesAnn'),
            ),
          ListTile(
            leading: const Icon(Icons.description),
            title: const Text('Wordにする（簡易版）'),
            subtitle: const Text('表や段組は崩れることがあります'),
            onTap: () => Navigator.pop(c, 'word'),
          ),
        ]),
      ),
    );
    if (choice == null) return;
    if (_texts.isEmpty) await _loadTexts();
    final hasText = _texts.values.any((t) => t.trim().isNotEmpty);
    if (!hasText && (choice == 'text' || choice == 'word')) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content:
                Text('文字が入っていないPDFです。先に文字化（OCR）をすると変換できます。')));
      }
      return;
    }
    final kind = switch (choice) {
      'text' => JobKind.toText,
      'images' || 'imagesAnn' => JobKind.toImages,
      _ => JobKind.toWord,
    };
    final job = widget.jobs.start(doc.id, kind, '変換中');
    // UX-06：変換は裏で回す。完了しても共有シートで読書に割り込まず、
    // 成果物は exports に置いて結果通知（本棚の印／開いた時の「送る」）から渡す。
    unawaited(_runConvert(choice, job));
  }

  /// 変換の実処理（裏で回る）。終わったら結果と成果物を文書に残す。
  Future<void> _runConvert(String choice, Job job) async {
    try {
      if (choice == 'text') {
        final pages = _texts.keys.toList()..sort();
        final text = pages.map((i) => _texts[i] ?? '').join('\n\n');
        final f = File(p.join(store.exportsDir.path, '${doc.title}.txt'));
        await f.writeAsString(text);
        await _finishJob(job,
            note: '変換が終わりました：テキストファイルを作りました',
            outputs: [f.path]);
      } else if (choice == 'word') {
        final docx = DocxBuilder.build(_texts);
        final f = File(p.join(store.exportsDir.path, '${doc.title}.docx'));
        await f.writeAsBytes(docx);
        await _finishJob(job,
            note: '変換が終わりました：Wordファイルを作りました',
            outputs: [f.path]);
      } else {
        // F22：印つきの場合は、先に注釈を焼き込んだ写しから描く
        var renderPath = path;
        File? tmpAnnotated;
        if (choice == 'imagesAnn') {
          final bytes = await File(path).readAsBytes();
          final baked = await PdfOps.bakeAnnotations(bytes, doc.annotations,
              password: _password);
          tmpAnnotated = File(p.join(
              store.exportsDir.path, '.annotated_${doc.id}.pdf'));
          await tmpAnnotated.writeAsBytes(baked);
          renderPath = tmpAnnotated.path;
        }
        final outputs = <String>[];
        final total = pageCount;
        await PageRenderer.renderAllPages(renderPath,
            password: _password, scale: 2.0, onPage: (pageNumber, png) async {
          if (png != null) {
            final f = File(p.join(
                store.exportsDir.path, '${doc.title}_$pageNumber.png'));
            await f.writeAsBytes(png);
            outputs.add(f.path);
          }
          if (total > 0) widget.jobs.update(job, pageNumber / total);
        });
        if (tmpAnnotated != null) {
          await tmpAnnotated.delete().catchError((_) => tmpAnnotated!);
        }
        await _finishJob(job,
            note: choice == 'imagesAnn'
                ? '変換が終わりました：印つきの画像を作りました'
                : '変換が終わりました：画像を作りました',
            outputs: outputs);
      }
    } catch (e) {
      await _finishJob(job,
          failed: true,
          note: '変換できませんでした。'
              'もう一度試すか、別の形式で試してください。');
    }
  }

  Future<void> _toggleReadAloud() async {
    if (_speaking) {
      await _tts.stop();
      setState(() => _speaking = false);
      return;
    }
    if (_texts.isEmpty) await _loadTexts();
    final text = _pageText(_page);
    if (text.trim().isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
            content:
                Text('このページには読み上げられる文字がありません（文字化すると読める場合があります）')));
      }
      return;
    }
    await _tts.setLanguage('ja-JP');
    _tts.setCompletionHandler(() {
      if (mounted) setState(() => _speaking = false);
    });
    setState(() {
      _speaking = true;
      _speakingPage = _page;
    });
    await _tts.speak(text);
  }

  // ---------- 検索・目次・しおり ----------
  Future<void> _showSearch() async {
    if (_texts.isEmpty) await _loadTexts();
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (c) => _SearchSheet(
        texts: _texts,
        onJump: (page) {
          Navigator.pop(c);
          _jumpTo(page);
        },
      ),
    );
  }

  Future<void> _showOutline() async {
    await showModalBottomSheet<void>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, setSheetState) => OutlineSheet(
          bookmarks: [...doc.bookmarks]..sort(),
          outline: _outline,
          onJump: (page) {
            Navigator.pop(c);
            _jumpTo(page);
          },
          onRemoveBookmark: (page) async {
            doc.bookmarks = [...doc.bookmarks]..remove(page);
            await store.save();
            setSheetState(() {});
            if (mounted) setState(() {});
          },
        ),
      ),
    );
  }

  Future<void> _showDocSwitcher() async {
    final target = await showModalBottomSheet<PdfDoc>(
      context: context,
      builder: (c) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('別のPDFを開く')),
            for (final d in store.recentDocs)
              ListTile(
                leading: const Icon(Icons.picture_as_pdf),
                title: Text(d.title),
                selected: d.id == doc.id,
                onTap: () => Navigator.pop(c, d),
              ),
          ],
        ),
      ),
    );
    if (target != null && target.id != doc.id && mounted) {
      Navigator.pushReplacement(
        context,
        MaterialPageRoute(
          builder: (_) => ReaderScreen(
            store: store,
            jobs: widget.jobs,
            doc: target,
            onImportImages: widget.onImportImages,
            onImportScanPdf: widget.onImportScanPdf,
          ),
        ),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final job = widget.jobs.jobForDoc(doc.id);
    return Scaffold(
      backgroundColor: doc.darkMode ? Colors.black : Colors.grey.shade200,
      body: Stack(
        children: [
          Positioned.fill(child: _buildBody()),
          if (_showBars)
            Positioned(top: 0, left: 0, right: 0, child: _buildTopBar()),
          // UX-09：書くバーと署名の案内は、バーの表示状態と切り離して常設する
          // （タップでバーが消えても、モードの出口は画面に残る）
          Positioned(
            bottom: 0,
            left: 0,
            right: 0,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (_annMode != null) _buildWriteBar(),
                if (_pendingSignature != null)
                  Material(
                    color: Colors.orange.shade100,
                    child: const Padding(
                      padding: EdgeInsets.all(8),
                      child: Text('署名の置き場所をタップしてください'),
                    ),
                  ),
                if (_showBars)
                  ReaderBottomBar(
                    page: _page,
                    pageCount: pageCount == 0 ? 1 : pageCount,
                    onJump: _jumpTo,
                    viewMode: doc.effectiveViewMode,
                    dark: doc.darkMode,
                    onCycleViewMode: _cycleViewMode,
                    onToggleDark: () async {
                      doc.darkMode = !doc.darkMode;
                      await store.save();
                      setState(() {});
                    },
                    onOpenTools: _showTools,
                  ),
              ],
            ),
          ),
          // UX-03：バーを隠した状態でも、ページ番号だけは小さく残す（FLOW_v2 §2）
          if (!_showBars && !_loading && _error == null)
            Positioned(
              bottom: 12.0 + (job != null ? 30 : 0) + (_speaking ? 50 : 0),
              left: 0,
              right: 0,
              child: Center(
                child: IgnorePointer(
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
                    decoration: BoxDecoration(
                      color: Colors.black54,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                        '${_page + 1} / ${pageCount == 0 ? 1 : pageCount}',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 12)),
                  ),
                ),
              ),
            ),
          if (job != null)
            Positioned(
              bottom: 0,
              left: 0,
              right: 0,
              child: Container(
                color: Colors.black87,
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
                child: Row(
                  children: [
                    Expanded(
                      child: LinearProgressIndicator(value: job.progress),
                    ),
                    const SizedBox(width: 8),
                    Text('${job.label} ${(job.progress * 100).round()}%',
                        style:
                            const TextStyle(color: Colors.white, fontSize: 11)),
                  ],
                ),
              ),
            ),
          // UX-15：読み上げ中は、ジョブ帯と同じ場所に状態と「止める」を出す
          if (_speaking)
            Positioned(
              bottom: job != null ? 30 : 0,
              left: 0,
              right: 0,
              child: SpeakingBand(
                  page: _speakingPage, onStop: _toggleReadAloud),
            ),
        ],
      ),
    );
  }

  Widget _buildTopBar() {
    final bookmarked = doc.bookmarks.contains(_page);
    return Material(
      elevation: 4,
      child: SafeArea(
        bottom: false,
        child: Row(
          children: [
            IconButton(
              icon: const Icon(Icons.arrow_back),
              onPressed: () => Navigator.pop(context),
            ),
            Expanded(
              child: InkWell(
                onTap: _showDocSwitcher,
                child: Text(doc.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 15, fontWeight: FontWeight.bold)),
              ),
            ),
            IconButton(
              icon: const Icon(Icons.list),
              tooltip: '目次',
              onPressed: _showOutline,
            ),
            IconButton(
              icon: const Icon(Icons.search),
              tooltip: '文書内検索',
              onPressed: _showSearch,
            ),
            IconButton(
              icon: Icon(_textMode ? Icons.picture_as_pdf : Icons.text_fields),
              tooltip: _textMode ? '元の見た目に戻す' : 'テキスト表示',
              onPressed: () => setState(() => _textMode = !_textMode),
            ),
            IconButton(
              icon: Icon(bookmarked ? Icons.bookmark : Icons.bookmark_border),
              tooltip: 'しおり',
              onPressed: () async {
                if (bookmarked) {
                  doc.bookmarks = [...doc.bookmarks]..remove(_page);
                } else {
                  doc.bookmarks = [...doc.bookmarks, _page]..sort();
                }
                await store.save();
                setState(() {});
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildWriteBar() {
    Widget chip(AnnKind kind, String label, IconData icon) {
      final active = _annMode == kind;
      return Padding(
        padding: const EdgeInsets.only(right: 6),
        child: ChoiceChip(
          avatar: Icon(icon, size: 16),
          label: Text(label),
          selected: active,
          onSelected: (_) => setState(() => _annMode = kind),
        ),
      );
    }

    return Material(
      color: Theme.of(context).colorScheme.surfaceContainerHighest,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
        child: Row(
          children: [
            chip(AnnKind.highlight, 'ハイライト', Icons.highlight),
            chip(AnnKind.underline, '下線', Icons.format_underlined),
            chip(AnnKind.strikethrough, '取り消し線', Icons.strikethrough_s),
            chip(AnnKind.note, 'メモ', Icons.note_add),
            chip(AnnKind.stroke, '手書き', Icons.gesture),
            const Spacer(),
            TextButton(
              onPressed: () async {
                if (doc.annotations.isNotEmpty) {
                  doc.annotations = [...doc.annotations]..removeLast();
                  await store.save();
                  setState(() {});
                }
              },
              child: const Text('1つ戻す'),
            ),
            IconButton(
              icon: const Icon(Icons.close),
              onPressed: () => setState(() => _annMode = null),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) return const Center(child: CircularProgressIndicator());
    if (_error != null) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.error_outline, size: 48),
            const SizedBox(height: 12),
            Text(_error!, textAlign: TextAlign.center),
            const SizedBox(height: 12),
            FilledButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('本棚に戻る')),
          ]),
        ),
      );
    }
    if (_textMode) {
      // UX-05：テキスト表示中もページ移動でき、「元の見た目に戻す」と
      // 「読み上げで聞く」をその場に並べる（FLOW_v2 §2の代替経路）
      return TextPageView(
        text: _pageText(_page),
        page: _page,
        pageCount: pageCount == 0 ? 1 : pageCount,
        dark: doc.darkMode,
        speaking: _speaking,
        onPageChanged: _jumpTo,
        onReadAloud: _toggleReadAloud,
        onExit: () => setState(() => _textMode = false),
        onOcr: _startOcr,
      );
    }
    final pdf = _pdf;
    if (pdf == null) return const Center(child: CircularProgressIndicator());
    if (doc.effectiveViewMode == 2) {
      // F06：連続スクロール
      return _ContinuousScrollView(
        key: _continuousKey,
        pdf: pdf,
        pageCount: pdf.pagesCount,
        initialPage: _page,
        futureFor: _pageFuture,
        dark: doc.darkMode,
        annotating: _annMode != null || _pendingSignature != null,
        annMode: _annMode,
        annotationsFor: (i) =>
            doc.annotations.where((a) => a.page == i).toList(),
        pageKeyPrefix: 'page_${doc.id}',
        version: _version,
        onPageChanged: _onPageChanged,
        onTap: (i, pos, size) => _handleTap(i, pos, size),
        onDrag: (i, s, e, size) => _handleAnnotateDrag(i, s, e, size),
        onStroke: (i, points, size) => _handleStroke(i, points, size),
      );
    }
    final spread = doc.spreadMode;
    final displayCount = spread ? (pdf.pagesCount + 1) ~/ 2 : pdf.pagesCount;
    return PageView.builder(
      controller: _pageController,
      scrollDirection:
          doc.effectiveViewMode == 1 ? Axis.vertical : Axis.horizontal,
      itemCount: displayCount,
      onPageChanged: (di) => _onPageChanged(spread ? di * 2 : di),
      itemBuilder: (c, di) {
        if (!spread) return _buildPageViewItem(di);
        // F03：見開き2ページ
        final first = di * 2;
        final second = first + 1;
        final pair = <Widget>[
          Expanded(child: _buildPageViewItem(first)),
          if (second < pdf.pagesCount)
            Expanded(child: _buildPageViewItem(second))
          else
            const Expanded(child: SizedBox()),
        ];
        return doc.effectiveViewMode == 1
            ? Column(children: pair)
            : Row(children: pair);
      },
    );
  }

  Widget _buildPageViewItem(int i) {
    return _PageView(
      key: ValueKey('page_${doc.id}_${i}_$_version'),
      pdf: _pdf!,
      pageIndex: i,
      futureFactory: () => _pageFuture(i),
      dark: doc.darkMode,
      annotating: _annMode != null || _pendingSignature != null,
      annMode: _annMode,
      annotations: doc.annotations.where((a) => a.page == i).toList(),
      onTap: (pos, size) => _handleTap(i, pos, size),
      onDrag: (s, e, size) => _handleAnnotateDrag(i, s, e, size),
      onStroke: (points, size) => _handleStroke(i, points, size),
    );
  }

  void _handleStroke(int page, List<double> points, Size size) {
    if (points.length < 4) return;
    final rel = <double>[];
    for (var k = 0; k + 1 < points.length; k += 2) {
      rel.add((points[k] / size.width).clamp(0.0, 1.0));
      rel.add((points[k + 1] / size.height).clamp(0.0, 1.0));
    }
    doc.annotations = [
      ...doc.annotations,
      Annotation(
        id: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
        page: page,
        kind: AnnKind.stroke,
        rect: const [0, 0, 0, 0],
        points: rel,
      )
    ];
    store.save();
    setState(() {});
  }
}

/// 連続スクロール表示（F06）：全ページを縦に並べ、切れ目なく読める形。
/// 現在ページはビューポート中央にあるページで判定する。
class _ContinuousScrollView extends StatefulWidget {
  const _ContinuousScrollView({
    super.key,
    required this.pdf,
    required this.pageCount,
    required this.initialPage,
    required this.futureFor,
    required this.dark,
    required this.annotating,
    required this.annMode,
    required this.annotationsFor,
    required this.pageKeyPrefix,
    required this.version,
    required this.onPageChanged,
    required this.onTap,
    required this.onDrag,
    required this.onStroke,
  });

  final PdfDocument pdf;
  final int pageCount;
  final int initialPage;
  final Future<PageImage> Function(int page) futureFor;
  final bool dark;
  final bool annotating;
  final AnnKind? annMode;
  final List<Annotation> Function(int page) annotationsFor;
  final String pageKeyPrefix;
  final int version;
  final void Function(int page) onPageChanged;
  final void Function(int page, Offset pos, Size size) onTap;
  final void Function(int page, Offset start, Offset end, Size size) onDrag;
  final void Function(int page, List<double> points, Size size) onStroke;

  @override
  State<_ContinuousScrollView> createState() => _ContinuousScrollViewState();
}

class _ContinuousScrollViewState extends State<_ContinuousScrollView> {
  final ScrollController _controller = ScrollController();
  final Map<int, double> _aspects = {};
  int _current = 0;
  double _width = 0;

  @override
  void initState() {
    super.initState();
    _current = widget.initialPage;
    _controller.addListener(_onScroll);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _controller.hasClients) {
        _controller.jumpTo(_offsetOf(_current));
      }
    });
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  double _aspectOf(int i) => _aspects[i] ?? 0.7071; // 未確定時は A4 比
  double _heightOf(int i) => _width / _aspectOf(i);

  double _offsetOf(int page) {
    var o = 0.0;
    for (var i = 0; i < page && i < widget.pageCount; i++) {
      o += _heightOf(i);
    }
    return o;
  }

  void jumpTo(int page) {
    if (!_controller.hasClients) return;
    _controller.animateTo(_offsetOf(page),
        duration: const Duration(milliseconds: 250),
        curve: Curves.easeOut);
  }

  void _onScroll() {
    if (!_controller.hasClients || _width == 0) return;
    final center = _controller.offset +
        (context.size?.height ?? 0) / 2;
    var acc = 0.0;
    var page = widget.pageCount - 1;
    for (var i = 0; i < widget.pageCount; i++) {
      final h = _heightOf(i);
      if (center < acc + h) {
        page = i;
        break;
      }
      acc += h;
    }
    if (page != _current) {
      _current = page;
      widget.onPageChanged(page);
    }
  }

  @override
  Widget build(BuildContext context) {
    _width = MediaQuery.of(context).size.width;
    return ListView.builder(
      controller: _controller,
      itemCount: widget.pageCount,
      itemBuilder: (c, i) {
        return FutureBuilder<PageImage>(
          future: widget.futureFor(i),
          builder: (c, snap) {
            if (snap.hasData) _aspects[i] = snap.data!.$2;
            final aspect = snap.data?.$2 ?? _aspectOf(i);
            return SizedBox(
              width: _width,
              height: _width / aspect,
              child: _PageView(
                key: ValueKey(
                    '${widget.pageKeyPrefix}_cont_${i}_${widget.version}'),
                pdf: widget.pdf,
                pageIndex: i,
                futureFactory: () => widget.futureFor(i),
                dark: widget.dark,
                annotating: widget.annotating,
                annMode: widget.annMode,
                annotations: widget.annotationsFor(i),
                onTap: (pos, size) => widget.onTap(i, pos, size),
                onDrag: (s, e, size) => widget.onDrag(i, s, e, size),
                onStroke: (points, size) =>
                    widget.onStroke(i, points, size),
              ),
            );
          },
        );
      },
    );
  }
}

/// 1ページ分の表示（レンダリング画像＋注釈オーバーレイ）
class _PageView extends StatefulWidget {
  const _PageView({
    super.key,
    required this.pdf,
    required this.pageIndex,
    required this.dark,
    required this.annotating,
    required this.annMode,
    required this.annotations,
    required this.onTap,
    required this.onDrag,
    required this.onStroke,
    this.futureFactory,
  });

  final PdfDocument pdf;
  final int pageIndex;
  // A-4：先読みキャッシュ経由で描画結果を得るための工場。
  // Future そのものではなく工場で受けるのは、描画に失敗した時に
  // 作り直して再試行できるようにするため（v1.5.0）
  final Future<PageImage> Function()? futureFactory;
  final bool dark;
  final bool annotating;
  final AnnKind? annMode;
  final List<Annotation> annotations;
  final void Function(Offset pos, Size size) onTap;
  final void Function(Offset start, Offset end, Size size) onDrag;
  final void Function(List<double> points, Size size) onStroke;

  @override
  State<_PageView> createState() => _PageViewState();
}

class _PageViewState extends State<_PageView> {
  Future<PageImage>? _future;
  Offset? _dragStart;
  Offset? _dragNow;
  final List<double> _liveStroke = [];
  final GlobalKey _contentKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    _future = widget.futureFactory?.call() ?? _render();
  }

  void _retry() {
    setState(() {
      _future = widget.futureFactory?.call() ?? _render();
    });
  }

  Future<PageImage> _render() async {
    final page = await widget.pdf.getPage(widget.pageIndex + 1);
    try {
      final aspect = page.width / page.height;
      final image = await page.render(
        width: page.width * 2,
        height: page.height * 2,
        format: PdfPageImageFormat.png,
      );
      return (image?.bytes, aspect);
    } finally {
      await page.close();
    }
  }

  Size _contentSize() {
    final box = _contentKey.currentContext?.findRenderObject() as RenderBox?;
    return box?.size ?? Size.zero;
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder<(Uint8List?, double)>(
      future: _future,
      builder: (c, snap) {
        if (snap.hasError) {
          // v1.5.0：描画に失敗したページは回し続けず、理由と再試行を出す
          return Center(
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              const Icon(Icons.error_outline, size: 36),
              const SizedBox(height: 8),
              const Text('ページを表示できませんでした'),
              const SizedBox(height: 8),
              FilledButton(onPressed: _retry, child: const Text('もう一度試す')),
            ]),
          );
        }
        if (!snap.hasData) {
          return const Center(child: CircularProgressIndicator());
        }
        final (bytes, aspect) = snap.data!;
        if (bytes == null) {
          return const Center(child: Text('ページを表示できませんでした'));
        }
        Widget img = Image.memory(bytes, fit: BoxFit.fill);
        if (widget.dark) {
          img = ColorFiltered(
            colorFilter: const ColorFilter.matrix([
              -1, 0, 0, 0, 255, //
              0, -1, 0, 0, 255, //
              0, 0, -1, 0, 255, //
              0, 0, 0, 1, 0,
            ]),
            child: img,
          );
        }
        // ジェスチャはページコンテンツ（実比率の領域）の中で受ける。
        // 座標はコンテンツ左上原点で、注釈の相対座標と一致する。
        final content = Stack(
          key: _contentKey,
          fit: StackFit.expand,
          children: [
            img,
            CustomPaint(
              painter: _AnnPainter(widget.annotations, _liveStroke,
                  draftRect: _dragStart != null && _dragNow != null
                      ? Rect.fromPoints(_dragStart!, _dragNow!)
                      : null,
                  draftKind: widget.annMode),
            ),
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTapUp: (d) =>
                    widget.onTap(d.localPosition, _contentSize()),
                onPanStart: widget.annotating
                    ? (d) {
                        if (widget.annMode == AnnKind.stroke) {
                          _liveStroke.clear();
                          _liveStroke.addAll(
                              [d.localPosition.dx, d.localPosition.dy]);
                        } else {
                          _dragStart = d.localPosition;
                          _dragNow = d.localPosition;
                        }
                        setState(() {});
                      }
                    : null,
                onPanUpdate: widget.annotating
                    ? (d) {
                        if (widget.annMode == AnnKind.stroke) {
                          _liveStroke.addAll(
                              [d.localPosition.dx, d.localPosition.dy]);
                        } else {
                          _dragNow = d.localPosition;
                        }
                        setState(() {});
                      }
                    : null,
                onPanEnd: widget.annotating
                    ? (d) {
                        if (widget.annMode == AnnKind.stroke) {
                          widget.onStroke([..._liveStroke], _contentSize());
                          _liveStroke.clear();
                        } else if (_dragStart != null && _dragNow != null) {
                          widget.onDrag(
                              _dragStart!, _dragNow!, _contentSize());
                        }
                        _dragStart = null;
                        _dragNow = null;
                        setState(() {});
                      }
                    : null,
              ),
            ),
          ],
        );
        final sized = Center(
          child: AspectRatio(aspectRatio: aspect, child: content),
        );
        // 注釈モードではズームを止めて描画ジェスチャを優先する
        if (widget.annotating) return sized;
        return InteractiveViewer(minScale: 1, maxScale: 4, child: sized);
      },
    );
  }
}

class _AnnPainter extends CustomPainter {
  _AnnPainter(this.annotations, this.liveStroke,
      {this.draftRect, this.draftKind});

  final List<Annotation> annotations;
  final List<double> liveStroke;
  final Rect? draftRect;
  final AnnKind? draftKind;

  @override
  void paint(Canvas canvas, Size size) {
    for (final a in annotations) {
      switch (a.kind) {
        case AnnKind.highlight:
          canvas.drawRect(
            Rect.fromLTWH(a.rect[0] * size.width, a.rect[1] * size.height,
                a.rect[2] * size.width, a.rect[3] * size.height),
            Paint()..color = const Color(0x66FFEB3B),
          );
        case AnnKind.underline:
          canvas.drawLine(
            Offset(a.rect[0] * size.width,
                (a.rect[1] + a.rect[3]) * size.height),
            Offset((a.rect[0] + a.rect[2]) * size.width,
                (a.rect[1] + a.rect[3]) * size.height),
            Paint()
              ..color = const Color(0xFFF44336)
              ..strokeWidth = 2,
          );
        case AnnKind.strikethrough:
          canvas.drawLine(
            Offset(a.rect[0] * size.width,
                (a.rect[1] + a.rect[3] / 2) * size.height),
            Offset((a.rect[0] + a.rect[2]) * size.width,
                (a.rect[1] + a.rect[3] / 2) * size.height),
            Paint()
              ..color = const Color(0xFFF44336)
              ..strokeWidth = 2,
          );
        case AnnKind.note:
          final pos =
              Offset(a.rect[0] * size.width, a.rect[1] * size.height);
          canvas.drawCircle(pos, 10, Paint()..color = const Color(0xFFFF9800));
          final tp = TextPainter(
            text: const TextSpan(
                text: '✎', style: TextStyle(color: Colors.white, fontSize: 11)),
            textDirection: TextDirection.ltr,
          )..layout();
          tp.paint(canvas, pos - const Offset(5, 6));
        case AnnKind.stroke:
          final pts = a.points ?? [];
          final paint = Paint()
            ..color = const Color(0xFF212121)
            ..strokeWidth = 2
            ..strokeCap = StrokeCap.round;
          for (var i = 0; i + 3 < pts.length; i += 2) {
            canvas.drawLine(
              Offset(pts[i] * size.width, pts[i + 1] * size.height),
              Offset(pts[i + 2] * size.width, pts[i + 3] * size.height),
              paint,
            );
          }
      }
    }
    if (liveStroke.length >= 4) {
      final paint = Paint()
        ..color = const Color(0xFF212121)
        ..strokeWidth = 2
        ..strokeCap = StrokeCap.round;
      for (var i = 0; i + 3 < liveStroke.length; i += 2) {
        canvas.drawLine(Offset(liveStroke[i], liveStroke[i + 1]),
            Offset(liveStroke[i + 2], liveStroke[i + 3]), paint);
      }
    }
    if (draftRect != null &&
        (draftKind == AnnKind.highlight ||
            draftKind == AnnKind.underline ||
            draftKind == AnnKind.strikethrough)) {
      canvas.drawRect(
          draftRect!,
          Paint()
            ..color = const Color(0x33FFEB3B)
            ..style = PaintingStyle.fill);
    }
  }

  @override
  bool shouldRepaint(covariant _AnnPainter old) => true;
}

/// 署名シート：フォーム入力＋署名の作成（F41：手書き／文字／画像／保存済み）
class _SignSheet extends StatefulWidget {
  const _SignSheet({
    required this.fields,
    required this.onFillForm,
    required this.onSignatureReady,
    this.savedSignatures = const [],
    this.onDeleteSaved,
  });

  final List<FormFieldInfo> fields;
  final Future<void> Function(Map<String, String> values) onFillForm;
  // (署名PNG, 保存して再利用するか)
  final Future<void> Function(List<int> pngBytes, bool save) onSignatureReady;
  final List<File> savedSignatures;
  final Future<void> Function(File file)? onDeleteSaved;

  @override
  State<_SignSheet> createState() => _SignSheetState();
}

class _SignSheetState extends State<_SignSheet> {
  final Map<String, TextEditingController> _ctrls = {};
  final GlobalKey _padKey = GlobalKey();
  final List<Offset?> _points = [];
  final TextEditingController _nameCtrl = TextEditingController();
  int _mode = 0; // 0=書く 1=文字 2=画像 3=保存済み
  bool _saveSignature = true;
  List<File> _saved = [];
  List<int>? _pickedImage;

  @override
  void initState() {
    super.initState();
    _saved = [...widget.savedSignatures];
    for (final f in widget.fields.where((f) => f.isText)) {
      _ctrls[f.name] = TextEditingController(text: f.value);
    }
  }

  Future<void> _useSignature(List<int> png, {bool save = false}) async {
    await widget.onSignatureReady(png, save);
    if (mounted) Navigator.pop(context);
  }

  Future<void> _captureSignature() async {
    final boundary = _padKey.currentContext!.findRenderObject()
        as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 3.0);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    if (data != null) {
      await _useSignature(data.buffer.asUint8List(), save: _saveSignature);
    }
  }

  Future<void> _makeTextSignature() async {
    final name = _nameCtrl.text.trim();
    if (name.isEmpty) return;
    final img = await PdfOps.renderSignatureTextImage(name);
    await _useSignature(img.png, save: _saveSignature);
  }

  Future<void> _pickSignatureImage() async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.image, allowMultiple: false);
    if (result == null || result.files.isEmpty) return;
    final path = result.files.first.path;
    if (path == null) return;
    final bytes = await File(path).readAsBytes();
    setState(() => _pickedImage = bytes);
  }

  Widget _modeChip(int mode, String label) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label),
        selected: _mode == mode,
        onSelected: (_) => setState(() => _mode = mode),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            16, 12, 16, MediaQuery.of(context).viewInsets.bottom + 16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('フォームと署名',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.bold)),
              if (widget.fields.any((f) => !f.isText))
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('一部のフォームは入力できない形式です（チェックボックス等）。',
                      style: TextStyle(color: Colors.orange)),
                ),
              if (_ctrls.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Text('フォーム入力'),
                for (final e in _ctrls.entries)
                  TextField(
                    controller: e.value,
                    decoration: InputDecoration(labelText: e.key),
                  ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: () async {
                    await widget.onFillForm(
                        _ctrls.map((k, v) => MapEntry(k, v.text)));
                    if (mounted) Navigator.pop(context);
                  },
                  child: const Text('フォームを保存する'),
                ),
                const SizedBox(height: 16),
              ],
              const Text('署名の作り方'),
              const SizedBox(height: 6),
              Wrap(
                children: [
                  _modeChip(0, '書く'),
                  _modeChip(1, '文字'),
                  _modeChip(2, '画像'),
                  if (_saved.isNotEmpty) _modeChip(3, '保存済み'),
                ],
              ),
              const SizedBox(height: 8),
              if (_mode == 0) ...[
                Container(
                  height: 140,
                  decoration: BoxDecoration(
                    border: Border.all(color: Colors.grey),
                    borderRadius: BorderRadius.circular(8),
                    color: Colors.white,
                  ),
                  child: RepaintBoundary(
                    key: _padKey,
                    child: GestureDetector(
                      onPanUpdate: (d) {
                        final box = _padKey.currentContext!.findRenderObject()
                            as RenderBox;
                        setState(() =>
                            _points.add(box.globalToLocal(d.globalPosition)));
                      },
                      onPanEnd: (_) => setState(() => _points.add(null)),
                      child: CustomPaint(
                        painter: _StrokePainter(_points),
                        child: const SizedBox.expand(),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    TextButton(
                      onPressed: () => setState(() => _points.clear()),
                      child: const Text('書き直す'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: _points.isEmpty ? null : _captureSignature,
                      child: const Text('この署名を使う'),
                    ),
                  ],
                ),
              ] else if (_mode == 1) ...[
                TextField(
                  controller: _nameCtrl,
                  decoration: const InputDecoration(
                      labelText: '名前（署名になります）',
                      hintText: '例：篠原 大河'),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed:
                        _nameCtrl.text.trim().isEmpty ? null : _makeTextSignature,
                    child: const Text('この署名を使う'),
                  ),
                ),
              ] else if (_mode == 2) ...[
                if (_pickedImage != null)
                  Container(
                    height: 120,
                    width: double.infinity,
                    color: Colors.white,
                    child: Image.memory(Uint8List.fromList(_pickedImage!),
                        fit: BoxFit.contain),
                  ),
                const SizedBox(height: 8),
                Row(
                  children: [
                    TextButton(
                      onPressed: _pickSignatureImage,
                      child: const Text('画像を選ぶ'),
                    ),
                    const Spacer(),
                    FilledButton(
                      onPressed: _pickedImage == null
                          ? null
                          : () => _useSignature(_pickedImage!,
                              save: _saveSignature),
                      child: const Text('この署名を使う'),
                    ),
                  ],
                ),
                const Text('署名の画像は、そのままの形で貼られます。',
                    style: TextStyle(fontSize: 12, color: Colors.grey)),
              ] else ...[
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    for (final f in _saved)
                      Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            onTap: () async {
                              final bytes = await f.readAsBytes();
                              await _useSignature(bytes);
                            },
                            child: Container(
                              width: 120,
                              height: 64,
                              decoration: BoxDecoration(
                                border: Border.all(color: Colors.grey),
                                borderRadius: BorderRadius.circular(8),
                                color: Colors.white,
                              ),
                              child: Image.file(f, fit: BoxFit.contain),
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              await widget.onDeleteSaved?.call(f);
                              setState(() => _saved.remove(f));
                            },
                            child: const Text('消す',
                                style: TextStyle(fontSize: 12)),
                          ),
                        ],
                      ),
                  ],
                ),
              ],
              if (_mode == 0 || _mode == 1 || _mode == 2)
                CheckboxListTile(
                  value: _saveSignature,
                  onChanged: (v) =>
                      setState(() => _saveSignature = v ?? true),
                  title: const Text('この署名を保存して次回も使う',
                      style: TextStyle(fontSize: 13)),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _StrokePainter extends CustomPainter {
  _StrokePainter(this.points);
  final List<Offset?> points;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xFF212121)
      ..strokeWidth = 2.5
      ..strokeCap = StrokeCap.round;
    for (var i = 0; i + 1 < points.length; i++) {
      final a = points[i], b = points[i + 1];
      if (a != null && b != null) canvas.drawLine(a, b, paint);
    }
  }

  @override
  bool shouldRepaint(covariant _StrokePainter old) => true;
}

/// 目次＋しおり一覧シート（UX-04：しおりは付けるだけでなく、開いて飛べる）
class OutlineSheet extends StatelessWidget {
  const OutlineSheet({
    super.key,
    required this.bookmarks,
    required this.outline,
    required this.onJump,
    this.onRemoveBookmark,
  });

  final List<int> bookmarks; // 0-based pages（ソート済み）
  final List<OutlineItem> outline;
  final void Function(int page) onJump;
  final void Function(int page)? onRemoveBookmark;

  @override
  Widget build(BuildContext context) {
    if (bookmarks.isEmpty && outline.isEmpty) {
      return const SafeArea(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Text('このPDFには目次が入っていません'),
        ),
      );
    }
    return SafeArea(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 480),
        child: ListView(
          shrinkWrap: true,
          children: [
            if (bookmarks.isNotEmpty) ...[
              const ListTile(
                title: Text('しおり',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                dense: true,
              ),
              for (final b in bookmarks)
                ListTile(
                  leading: const Icon(Icons.bookmark, size: 20),
                  title: Text('${b + 1}ページ'),
                  trailing: onRemoveBookmark == null
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close, size: 18),
                          tooltip: 'しおりを外す',
                          onPressed: () => onRemoveBookmark!(b),
                        ),
                  onTap: () => onJump(b),
                ),
            ],
            if (outline.isNotEmpty) ...[
              const ListTile(
                title: Text('目次',
                    style: TextStyle(fontWeight: FontWeight.bold)),
                dense: true,
              ),
              for (final o in outline)
                ListTile(
                  contentPadding:
                      EdgeInsets.only(left: 16.0 + o.level * 20, right: 16),
                  title: Text(o.title),
                  trailing: Text('${o.page + 1}'),
                  onTap: () => onJump(o.page),
                ),
            ] else if (bookmarks.isNotEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('このPDFには目次が入っていません'),
              ),
          ],
        ),
      ),
    );
  }
}

/// テキスト表示（リフロー）の1ページ分（UX-05）
/// スワイプと下バーのスライダーでページ移動でき、代替経路
/// （元の見た目に戻す／読み上げで聞く）をその場に並べる。
class TextPageView extends StatelessWidget {
  const TextPageView({
    super.key,
    required this.text,
    required this.page,
    required this.pageCount,
    required this.dark,
    required this.speaking,
    required this.onPageChanged,
    required this.onReadAloud,
    required this.onExit,
    required this.onOcr,
  });

  final String text;
  final int page; // 0-based
  final int pageCount;
  final bool dark;
  final bool speaking;
  final void Function(int page) onPageChanged;
  final VoidCallback onReadAloud;
  final VoidCallback onExit;
  final VoidCallback onOcr;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: dark ? Colors.black : Colors.white,
      padding: const EdgeInsets.fromLTRB(20, 88, 20, 80),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            children: [
              TextButton.icon(
                onPressed: onExit,
                icon: const Icon(Icons.picture_as_pdf, size: 18),
                label: const Text('元の見た目に戻す'),
              ),
              TextButton.icon(
                onPressed: onReadAloud,
                icon: Icon(
                    speaking ? Icons.stop : Icons.record_voice_over,
                    size: 18),
                label: Text(speaking ? '読み上げを止める' : '読み上げで聞く'),
              ),
            ],
          ),
          const Divider(height: 1),
          Expanded(
            child: GestureDetector(
              onHorizontalDragEnd: (d) {
                final v = d.primaryVelocity ?? 0;
                if (v < -200 && page < pageCount - 1) {
                  onPageChanged(page + 1);
                } else if (v > 200 && page > 0) {
                  onPageChanged(page - 1);
                }
              },
              child: text.trim().isEmpty
                  ? Center(
                      child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Text('このページにはテキストが入っていません。'),
                            const SizedBox(height: 8),
                            FilledButton.icon(
                              onPressed: onOcr,
                              icon: const Icon(Icons.document_scanner),
                              label: const Text('文字化する'),
                            ),
                          ]),
                    )
                  : SingleChildScrollView(
                      child: SelectableText(text,
                          style: TextStyle(
                              fontSize: 17,
                              height: 1.7,
                              color: dark ? Colors.white : Colors.black87)),
                    ),
            ),
          ),
        ],
      ),
    );
  }
}

/// 読み上げ中の帯（UX-15：ジョブ帯と同じ場所に、状態と止め方を出す）
class SpeakingBand extends StatelessWidget {
  const SpeakingBand({super.key, required this.page, required this.onStop});

  final int page; // 0-based
  final VoidCallback onStop;

  @override
  Widget build(BuildContext context) {
    return Container(
      color: Colors.black87,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
      child: Row(
        children: [
          const Icon(Icons.record_voice_over, color: Colors.white, size: 18),
          const SizedBox(width: 8),
          Text('読み上げ中（${page + 1}ページ）',
              style: const TextStyle(color: Colors.white, fontSize: 12)),
          const Spacer(),
          TextButton(
            onPressed: onStop,
            child: const Text('止める',
                style: TextStyle(color: Colors.white, fontSize: 12)),
          ),
        ],
      ),
    );
  }
}

/// 文書内検索シート
class _SearchSheet extends StatefulWidget {
  const _SearchSheet({required this.texts, required this.onJump});

  final Map<int, String> texts;
  final void Function(int page) onJump;

  @override
  State<_SearchSheet> createState() => _SearchSheetState();
}

class _SearchSheetState extends State<_SearchSheet> {
  List<SearchHit> _hits = [];
  bool _searched = false;

  @override
  Widget build(BuildContext context) {
    final hasText = widget.texts.values.any((t) => t.trim().isNotEmpty);
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
            16, 12, 16, MediaQuery.of(context).viewInsets.bottom + 16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              autofocus: true,
              decoration: const InputDecoration(
                labelText: '文書内検索',
                prefixIcon: Icon(Icons.search),
              ),
              onSubmitted: (q) => setState(() {
                _hits = searchInTexts(widget.texts, q);
                _searched = true;
              }),
            ),
            if (!hasText)
              const Padding(
                padding: EdgeInsets.all(16),
                child:
                    Text('この文書には検索できる文字がまだありません。文字化（OCR）すると探せるようになります。'),
              )
            else if (_searched && _hits.isEmpty)
              const Padding(
                padding: EdgeInsets.all(16),
                child: Text('見つかりませんでした'),
              )
            else
              Flexible(
                child: ListView.builder(
                  shrinkWrap: true,
                  itemCount: _hits.length,
                  itemBuilder: (c, i) {
                    final h = _hits[i];
                    return ListTile(
                      title: Text(h.snippet,
                          maxLines: 2, overflow: TextOverflow.ellipsis),
                      trailing: Text('${h.page + 1}ページ'),
                      onTap: () => widget.onJump(h.page),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
