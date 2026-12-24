import 'dart:async';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart' show DragStartBehavior;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_tts/flutter_tts.dart';
import 'package:pdfx/pdfx.dart';
import 'package:printing/printing.dart';
import 'package:share_plus/share_plus.dart';
import 'package:syncfusion_flutter_pdf/pdf.dart' show PdfPermissionsFlags;
import 'package:wakelock_plus/wakelock_plus.dart';

import 'core.dart';
import 'desk_parts.dart';
import 'fill_mark.dart';
import 'page_ops.dart';
import 'pdf_ops.dart';
import 'services.dart';
import 'theme.dart';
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
  // 本棚の「サイン」から開いた時は、まず書類を読めるように見せ、
  // 署名を済ませるまで道具バー（朱の「署名」）を出したままにする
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
  _SignaturePlacement? _signature; // 置き場所を決めている途中の署名
  // 直前の署名の取り消し用（貼る前と後の中身）
  ({List<int> before, List<int> after, int signedAt, int sharedAt})? _signUndo;
  bool _justShared = false; // 署名した文書を、いま共有し終えたか
  // 今回の「書く」で付けた印（1つ戻す用）
  final List<String> _writtenIds = [];
  bool _jobRunning = false;
  bool _ownJob = false; // この画面で始めた処理か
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

  // 「暗くする」を反映した、画面の内側の context
  BuildContext? _themed;
  BuildContext get _ui => _themed?.mounted == true ? _themed! : context;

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
    _jobRunning = widget.jobs.jobForDoc(doc.id) != null;
    widget.jobs.addListener(_onJobsChanged);
    _open();
    // UX-03：開いた直後だけバーを数秒見せ、その後は本文だけにする（FLOW_v2 §2）
    _autoHideTimer = Timer(const Duration(seconds: 3), () {
      // 返す前の文書では「相手に返す」を消さない
      if (mounted &&
          _annMode == null &&
          _signature == null &&
          !doc.awaitingReturn &&
          !(widget.startWithSign && doc.signedAt == 0)) {
        setState(() => _showBars = false);
      }
    });
  }

  /// 裏で回る処理の進み具合を画面に映す。
  /// 開き直す前に始めた処理が終わった時は、結果の入ったファイルを読み直す。
  void _onJobsChanged() {
    if (!mounted) return;
    final running = widget.jobs.jobForDoc(doc.id) != null;
    final ended = _jobRunning && !running;
    _jobRunning = running;
    setState(() {});
    if (ended && !_ownJob) {
      _texts = {};
      _reopen();
    }
    if (ended) _ownJob = false;
  }

  Job _startJob(JobKind kind, String label) {
    _ownJob = true;
    return widget.jobs.start(doc.id, kind, label);
  }

  void _toast(String message, {String? action, VoidCallback? onAction}) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
        content: Text(message),
        margin: _noticeMargin,
        behavior: SnackBarBehavior.floating,
        persist: false,
        duration: Duration(seconds: action == null ? 4 : 6),
        action: action == null
            ? null
            : SnackBarAction(label: action, onPressed: onAction!),
      ));
  }

  /// 知らせは道具バーの上に出す。隠すと、次の操作まで数秒待たせてしまう
  EdgeInsets get _noticeMargin => EdgeInsets.fromLTRB(
      20,
      0,
      20,
      _annMode != null
          ? 152
          : _showBars
              ? (_showReturnBar ? 220 : 156)
              : 48);

  /// 中身を書き換えた後に読み直す
  Future<void> _reopen() async {
    _version++;
    if (mounted) await _open();
  }

  @override
  void dispose() {
    widget.jobs.removeListener(_onJobsChanged);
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
    if (!mounted) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final pdf = await (ReaderScreen.debugOpenDocument
              ?.call(path, _password) ??
          openPdfForRender(path, password: _password));
      if (gen != _openGen || !mounted) {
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
      if (!mounted || gen != _openGen) return;
      _pageCache.clear();
      setState(() => _loading = false);
      if (_texts.isEmpty) unawaited(_loadTexts());
      _notifyPendingJobResult();
      _prefetchAround(_page);
    } catch (e) {
      if (gen != _openGen || !mounted) return; // 新しい _open が走っている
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
        backgroundColor: '#FFFFFF',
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
        context: _ui,
        barrierDismissible: false,
        builder: (c) => AlertDialog(
          title: const Text('パスワード付きPDF'),
          content: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
            if (showWrong)
              Row(children: [
                Icon(Icons.error_outline,
                    size: 20, color: Theme.of(c).colorScheme.error),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('パスワードが違います。',
                      style: TextStyle(color: Theme.of(c).colorScheme.error)),
                ),
              ])
            else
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
    final version = _version;
    final cached = await store.loadTexts(doc.id);
    if (cached.isNotEmpty) {
      if (mounted && version == _version) setState(() => _texts = cached);
      return;
    }
    try {
      final bytes = await File(path).readAsBytes();
      // v1.5.0：抽出は別 isolate で（大きなPDFでも画面が固まらない）
      final texts =
          await PdfOps.extractTextsIsolated(bytes, password: _password);
      // 抽出している間にページ構成が変わったら、古い結果は使わない
      if (version != _version) return;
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
    if (store.isRemoved(doc)) {
      // 処理中に文書が消された。作りかけの成果物も残さない
      doc.lastJobOutputs = outputs;
      await store.purgeExports(doc);
      widget.jobs.finish(job, failed: true, note: note);
      return;
    }
    doc.lastJobNote = note;
    doc.lastJobFailed = failed;
    doc.lastJobOutputs = failed ? [] : outputs;
    await store.save();
    widget.jobs.finish(job, failed: failed, note: note);
    if (mounted) _notifyPendingJobResult();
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
    // 成果物の記録は残す。知らせを見逃しても、本棚の長押しから送り直せる
    store.save();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: failed
            ? Row(children: [
                const Icon(Icons.error_outline, color: AppColors.paper, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Text(note)),
              ])
            : Text(note),
        backgroundColor: failed ? AppColors.danger : null,
        margin: _noticeMargin,
        behavior: SnackBarBehavior.floating,
        persist: false,
        duration: Duration(seconds: failed || outputs.isNotEmpty ? 8 : 4),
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

  /// なぞって書く間はページを固定する（指の動きがページ送りに取られるため）
  bool get _pageLocked =>
      (_annMode != null && _annMode != AnnKind.note) ||
      _signature?.page != null;

  void _addAnnotation(int page, AnnKind kind,
      {List<double> rect = const [0, 0, 0, 0],
      List<double>? points,
      String? text}) {
    final a = Annotation(
      id: DateTime.now().microsecondsSinceEpoch.toRadixString(36),
      page: page,
      kind: kind,
      rect: rect,
      points: points,
      text: text,
    );
    _writtenIds.add(a.id);
    setState(() => doc.annotations = [...doc.annotations, a]);
    store.save();
  }

  void _removeAnnotation(Annotation a) {
    _writtenIds.remove(a.id);
    setState(() => doc.annotations =
        doc.annotations.where((x) => x.id != a.id).toList());
    store.save();
  }

  void _undoLastMark() {
    if (_writtenIds.isEmpty) return;
    final last =
        doc.annotations.where((a) => a.id == _writtenIds.last).firstOrNull;
    if (last == null) {
      _writtenIds.removeLast();
      return;
    }
    // 別のページの印を黙って消さず、その場所を見せる
    if (last.page != _page) _jumpTo(last.page);
    _removeAnnotation(last);
  }

  /// 触った場所にある印（重なっていれば新しいもの）
  Annotation? _annotationAt(int page, Offset pos, Size size) {
    for (final a in doc.annotations.reversed) {
      if (a.page != page) continue;
      final r = Rect.fromLTWH(a.rect[0] * size.width, a.rect[1] * size.height,
          a.rect[2] * size.width, a.rect[3] * size.height);
      final hit = switch (a.kind) {
        AnnKind.note => (r.topLeft - pos).distance < 24,
        AnnKind.stroke => () {
            final pts = a.points ?? const <double>[];
            for (var i = 0; i + 1 < pts.length; i += 2) {
              final q = Offset(pts[i] * size.width, pts[i + 1] * size.height);
              if ((q - pos).distance < 18) return true;
            }
            return false;
          }(),
        _ => r.inflate(8).contains(pos),
      };
      if (hit) return a;
    }
    return null;
  }

  Future<String?> _askText(
      {required String title,
      required String done,
      String initial = '',
      bool withDate = false}) async {
    final ctrl = TextEditingController(text: initial);
    final text = await showDialog<String>(
      context: _ui,
      builder: (c) => AlertDialog(
        title: Text(title),
        scrollable: true,
        content: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TextField(
                  controller: ctrl, autofocus: true, minLines: 1, maxLines: 6),
              if (withDate)
                TextButton.icon(
                  icon: const Icon(Icons.today_outlined),
                  label: const Text('今日の日付'),
                  onPressed: () {
                    final t = DateTime.now();
                    ctrl.text += '${t.year}年${t.month}月${t.day}日';
                    ctrl.selection =
                        TextSelection.collapsed(offset: ctrl.text.length);
                  },
                ),
            ]),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('やめる')),
          FilledButton(
              onPressed: () => Navigator.pop(c, ctrl.text.trim()),
              child: Text(done)),
        ],
      ),
    );
    return text == null || text.isEmpty ? null : text;
  }

  Future<String?> _askNote({String initial = ''}) =>
      _askText(title: 'メモ', done: '残す', initial: initial);

  Future<String?> _askFill({String initial = ''}) => _askText(
      title: '文字', done: '書き込む', initial: initial, withDate: true);

  double _fillScale = 1; // 直前に決めた文字の大きさを、次にも使う
  bool _fillHinted = false;

  void _addFill(int page, AnnKind kind, Offset pos, Size size, String text) {
    _addAnnotation(page, kind,
        rect: fillRect(kind, text, pos, size, _fillScale),
        text: kind == AnnKind.text ? text : null);
    if (_fillHinted) return;
    _fillHinted = true;
    _toast('指で動かせます。触ると直せます');
  }

  void _replaceAnnotation(Annotation a) {
    setState(() => doc.annotations = [
          for (final x in doc.annotations) x.id == a.id ? a : x
        ]);
    store.save();
  }

  /// 付けた印を触った時：メモは読めて直せる。どの印も消せる
  Future<void> _showAnnotation(Annotation a) async {
    final isNote = a.kind == AnnKind.note;
    final isText = a.kind == AnnKind.text;
    ListTile item(
            BuildContext c, IconData icon, String label, String value) =>
        ListTile(
          leading: Icon(icon),
          title: Text(label),
          onTap: () => Navigator.pop(c, value),
        );
    final choice = await showActionSheet<String>(
      _ui,
      (c) => [
        if (isNote) ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 20, 16, 12),
            child: Align(
              alignment: Alignment.centerLeft,
              child: SelectableText(a.text ?? '',
                  style: const TextStyle(fontSize: 16, height: 1.6)),
            ),
          ),
        ],
        if (isNote || isText) item(c, Icons.edit_outlined, '書き直す', 'edit'),
        if (a.isFill) ...[
          item(c, Icons.add, '大きくする', 'bigger'),
          item(c, Icons.remove, '小さくする', 'smaller'),
        ],
        item(
            c,
            Icons.delete_outline,
            isNote
                ? 'メモを消す'
                : isText
                    ? '文字を消す'
                    : 'この印を消す',
            'delete'),
      ],
    );
    if (!mounted) return;
    if (choice == 'delete') {
      _removeAnnotation(a);
    } else if (choice == 'edit') {
      final now = a.text ?? '';
      final text =
          await (isText ? _askFill(initial: now) : _askNote(initial: now));
      if (text == null || !mounted) return;
      _replaceAnnotation(
          (isText ? a.withRect(fillRectForText(a, text)) : a).withText(text));
    } else if (choice == 'bigger' || choice == 'smaller') {
      final by = choice == 'bigger' ? 1.25 : 0.8;
      _fillScale = (_fillScale * by).clamp(0.5, 4.0);
      _replaceAnnotation(a.withRect(fillRectScaled(a, by)));
    }
  }

  void _handleAnnotateDrag(int page, Offset start, Offset end, Size size) {
    if (_annMode == null) return;
    double nx(double v) => (v / size.width).clamp(0.0, 1.0);
    double ny(double v) => (v / size.height).clamp(0.0, 1.0);
    switch (_annMode!) {
      case AnnKind.highlight:
      case AnnKind.underline:
      case AnnKind.strikethrough:
        final r = markRect(_annMode!, start, end, size);
        // 触っただけ・縦に動かしただけは、印にしない
        if (r.width < size.width * 0.01) return;
        final left = nx(r.left);
        final top = ny(r.top);
        final rect = [left, top, nx(r.right) - left, ny(r.bottom) - top];
        _addAnnotation(page, _annMode!, rect: rect);
      case AnnKind.stroke:
        // ドラッグ中は _stroke に貯めて終了時に確定（_handleStrokeEnd）
        break;
      case AnnKind.note:
        break;
      case AnnKind.text:
      case AnnKind.check:
        final a = fillAt(
            doc.annotations.where((a) => a.page == page).toList(), start, size);
        if (a == null) return;
        _replaceAnnotation(a.withRect(fillRectMoved(a, end - start, size)));
    }
  }

  Future<void> _handleTap(int page, Offset pos, Size size) async {
    if (size.width <= 0 || size.height <= 0) return;
    final signature = _signature;
    if (signature != null) {
      setState(() => _signature = signature.at(
          page, Offset(pos.dx / size.width, pos.dy / size.height)));
      return;
    }
    // 書くモードでは印を、普段はメモだけを触れるようにする
    // （読んでいる時のタップは、バーの出し入れが優先）
    final hit = _annotationAt(page, pos, size);
    if (hit != null && (_annMode != null || hit.kind == AnnKind.note)) {
      await _showAnnotation(hit);
      return;
    }
    if (_annMode == AnnKind.check) {
      _addFill(page, AnnKind.check, pos, size, '');
      return;
    }
    if (_annMode == AnnKind.text) {
      final text = await _askFill();
      if (text == null || !mounted) return;
      _addFill(page, AnnKind.text, pos, size, text);
      return;
    }
    if (_annMode == AnnKind.note) {
      final text = await _askNote();
      if (text == null || !mounted) return;
      _addAnnotation(page, AnnKind.note,
          rect: [
            (pos.dx / size.width).clamp(0.0, 1.0),
            (pos.dy / size.height).clamp(0.0, 1.0),
            0,
            0
          ],
          text: text);
      return;
    }
    _toggleBars();
  }

  void _toggleBars() {
    // UX-09：書くモード中はタップでバーを切り替えない
    // （書くバーが消えて、モードの出口を見失うのを防ぐ）
    if (_annMode != null || _signature != null) return;
    setState(() => _showBars = !_showBars);
  }

  // ---------- 署名：置く → 動かす → 確定 ----------

  Future<void> _beginSignature(List<int> png) async {
    // 縦横比に合わせて置く（文字・画像の署名でも潰れない形）
    var aspect = 3.0;
    List<int> image = png;
    try {
      image = await PdfOps.normalizeImage(png);
      final codec = await ui.instantiateImageCodec(Uint8List.fromList(image));
      final frame = await codec.getNextFrame();
      aspect = frame.image.width / frame.image.height;
      frame.image.dispose();
      codec.dispose();
    } catch (_) {
      _toast('この画像は署名に使えません。別の画像を選んでください。');
      return;
    }
    if (!mounted) return;
    setState(() {
      _signature =
          _SignaturePlacement(Uint8List.fromList(image), aspect);
      _annMode = null;
      _textMode = false;
      _showBars = true;
    });
  }

  Future<void> _confirmSignature() async {
    final signature = _signature;
    final page = signature?.page;
    if (signature == null || page == null) return;
    setState(() => _signature = null);
    try {
      late List<int> before;
      final after = await store.rewriteFile(doc, (bytes) async {
        before = bytes;
        final sizes = await PdfOps.pageSizes(bytes, password: _password);
        final rect = signature.rectIn(sizes[page]);
        return PdfOps.stampImage(bytes, page, signature.png,
            [rect.left, rect.top, rect.width, rect.height],
            password: _password);
      });
      _signUndo = (
        before: before,
        after: after!,
        signedAt: doc.signedAt,
        sharedAt: doc.sharedAt
      );
      doc.signedAt = DateTime.now().millisecondsSinceEpoch;
      _justShared = false;
      _showBars = true;
      await _saveReturnState();
      // どこから開いた文書でも、続けて「相手に返す」が下に出る
      await _reopen();
    } catch (_) {
      if (mounted) setState(() => _signature = signature);
      _toast(friendlyErrorMessage('署名を貼れませんでした'));
    }
  }

  /// 文書はもう書き換え終わっている。記録だけ残せなくても、
  /// 署名の失敗とは伝えない（もう一度貼って二重になるのを防ぐ）
  Future<void> _saveReturnState() async {
    try {
      await store.save();
    } catch (_) {}
  }

  Future<void> _undoSignature() async {
    final undo = _signUndo;
    if (undo == null) return;
    try {
      final out = await store.rewriteFile(
          doc,
          (bytes) async =>
              listEquals(bytes, undo.after) ? undo.before : null);
      _signUndo = null;
      if (out == null) {
        if (mounted) setState(() {});
        _toast('署名の後に文書が変わったため、元に戻せません');
        return;
      }
      doc.signedAt = undo.signedAt;
      doc.sharedAt = undo.sharedAt;
      _justShared = false;
      await _saveReturnState();
      await _reopen();
      _toast('署名を取り消しました');
    } catch (_) {
      _toast(friendlyErrorMessage('元に戻せませんでした'));
    }
  }

  // ---------- ツールシートのアクション ----------
  Future<void> _showTools() async {
    await showModalBottomSheet<void>(
      context: _ui,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (c) {
        VoidCallback close(void Function() then) => () {
              Navigator.pop(c);
              then();
            };
        return ToolSheet(
          onOcr: close(_startOcr),
          onConvert: close(_showConvertSheet),
          onCompress: close(_showCompressSheet),
          onSecurity: close(_showSecuritySheet),
          onScan: close(_runScan),
          onImageToPdf: close(_imageToPdf),
        );
      },
    );
  }

  Future<void> _openPageOps() async {
    if (_jobRunning) {
      _toast('いまの処理が終わってから、もう一度開いてください');
      return;
    }
    await Navigator.push(
      context,
      MaterialPageRoute(
        builder: (_) =>
            PageOpsScreen(store: store, doc: doc, password: _password),
      ),
    );
    if (!mounted) return;
    // ページの並びが変わっているので、位置と文字も取り直す
    _page = doc.lastPage;
    _texts = {};
    _writtenIds.clear();
    await _reopen();
  }

  Future<void> _imageToPdf() async {
    final result = await FilePicker.platform
        .pickFiles(type: FileType.image, allowMultiple: true);
    if (result == null) return;
    final files = result.files
        .where((f) => f.path != null)
        .map((f) => File(f.path!))
        .toList();
    if (files.isEmpty) return;
    try {
      await widget.onImportImages(files);
      if (mounted) Navigator.pop(context);
    } catch (_) {
      _toast(friendlyErrorMessage('PDFを作れませんでした'));
    }
  }

  /// 読み方：見え方の切り替えと、文書の中の移動
  Future<void> _showReading() async {
    await showModalBottomSheet<void>(
      context: _ui,
      isScrollControlled: true,
      useSafeArea: true,
      // 「暗くする」を押した瞬間に、シートの色も変える
      backgroundColor: Colors.transparent,
      builder: (c) => StatefulBuilder(builder: (c, setSheetState) {
        // 見え方の切り替えはシートを閉じず、後ろの紙で結果を見せる
        void apply(VoidCallback change) {
          setState(change);
          setSheetState(() {});
          store.save();
        }

        final theme = doc.darkMode ? darkTheme : lightTheme;
        return Theme(
          data: theme,
          child: Material(
            color: theme.bottomSheetTheme.backgroundColor,
            shape: theme.bottomSheetTheme.shape,
            clipBehavior: Clip.antiAlias,
            child: ReadingSheet(
              viewMode: doc.effectiveViewMode,
              spread: doc.spreadMode,
              dark: doc.darkMode,
              keepAwake: _keepAwake,
              textMode: _textMode,
              bookmarked: doc.bookmarks.contains(_page),
              speaking: _speaking,
              onViewMode: (v) => apply(() {
                doc.effectiveViewMode = v;
                _resetPageController();
              }),
              onSpread: (v) => apply(() {
                doc.spreadMode = v;
                _resetPageController();
              }),
              onDark: (v) => apply(() => doc.darkMode = v),
              onKeepAwake: (v) async {
                apply(() => _keepAwake = v);
                v ? await WakelockPlus.enable() : await WakelockPlus.disable();
              },
              onTextMode: () {
                Navigator.pop(c);
                setState(() => _textMode = !_textMode);
              },
              onBookmark: () {
                Navigator.pop(c);
                _toggleBookmark();
              },
              onOutline: () {
                Navigator.pop(c);
                _showOutline();
              },
              onReadAloud: () {
                Navigator.pop(c);
                _toggleReadAloud();
              },
            ),
          ),
        );
      }),
    );
  }

  Future<void> _toggleBookmark() async {
    final had = doc.bookmarks.contains(_page);
    setState(() => doc.bookmarks = had
        ? ([...doc.bookmarks]..remove(_page))
        : ([...doc.bookmarks, _page]..sort()));
    await store.save();
    _toast(had ? 'しおりを外しました' : 'しおりを付けました');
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
      _toast(friendlyErrorMessage('スキャンできませんでした'));
    }
  }

  // ---------- パスワード（F59/F60/F61） ----------

  Future<void> _showSecuritySheet() async {
    final hasPassword = _password != null;
    final choice = await showActionSheet<String>(
      _ui,
      (c) => [
        ListTile(
          leading: const Icon(Icons.lock_outline),
          title: Text(hasPassword ? 'パスワードを変える' : 'パスワードを付ける'),
          subtitle: const Text('印刷やコピーの許可も選べます'),
          onTap: () => Navigator.pop(c, 'set'),
        ),
        if (hasPassword)
          ListTile(
            leading: const Icon(Icons.lock_open_outlined),
            title: const Text('パスワードを外す'),
                        onTap: () => Navigator.pop(c, 'remove'),
          ),
      ],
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
      context: _ui,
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
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ),
              CheckboxListTile(
                value: allowPrint,
                onChanged: (v) =>
                    setDialogState(() => allowPrint = v ?? true),
                title: const Text('印刷'),
                contentPadding: EdgeInsets.zero,
              ),
              CheckboxListTile(
                value: allowCopy,
                onChanged: (v) =>
                    setDialogState(() => allowCopy = v ?? true),
                title: const Text('文字のコピー'),
                contentPadding: EdgeInsets.zero,
              ),
              CheckboxListTile(
                value: allowEdit,
                onChanged: (v) =>
                    setDialogState(() => allowEdit = v ?? true),
                title: const Text('編集・注釈'),
                contentPadding: EdgeInsets.zero,
              ),
              Text('許可の設定は、対応したアプリで守られます。',
                  style: Theme.of(c).textTheme.bodySmall),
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
      _toast('パスワードが空です。もう一度試してください。');
      return;
    }
    if (pw != pw2Ctrl.text) {
      _toast('確認のパスワードが一致しません。もう一度試してください。');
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
      await store.rewriteFile(
          doc,
          (bytes) => PdfOps.setPassword(bytes,
              currentPassword: _password,
              newPassword: pw,
              permissions: permissions));
      _password = pw;
      _signUndo = null;
      await _reopen();
      _toast('パスワードを設定しました');
    } catch (_) {
      _toast(friendlyErrorMessage('パスワードを付けられませんでした'));
    }
  }

  Future<void> _removePasswordFlow() async {
    final ok = await showDialog<bool>(
      context: _ui,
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
      await store.rewriteFile(doc,
          (bytes) => PdfOps.removePassword(bytes, password: _password!));
      _password = null;
      _signUndo = null;
      await _reopen();
      _toast('パスワードを外しました');
    } catch (_) {
      _toast(friendlyErrorMessage('パスワードを外せませんでした'));
    }
  }

  // ---------- 圧縮（F62） ----------

  Future<void> _showCompressSheet() async {
    final choice = await showActionSheet<String>(
      _ui,
      (c) => [
        ListTile(
          leading: const Icon(Icons.compress),
          title: const Text('そのまま圧縮'),
          subtitle: const Text('文字は残ります。減り方は控えめです'),
          onTap: () => Navigator.pop(c, 'stream'),
        ),
        ListTile(
          leading: const Icon(Icons.photo_size_select_small),
          title: const Text('しっかり圧縮'),
          subtitle: const Text('他のアプリで文字を探せなくなります'),
          onTap: () => Navigator.pop(c, 'render'),
        ),
      ],
    );
    if (choice == null) return;
    if (widget.jobs.jobForDoc(doc.id) != null) return;
    final job = _startJob(JobKind.compress, '圧縮中');
    unawaited(_runCompress(choice, job));
  }

  Future<void> _runCompress(String choice, Job job) async {
    final password = _password;
    try {
      final bytes = await File(path).readAsBytes();
      final before = bytes.length;
      List<int> out;
      if (choice == 'stream') {
        out = await PdfOps.compressStreams(bytes, password: password);
      } else {
        // ページを画像にして組み直す（文字は画像になる）。
        // ページの大きさは元のまま保つので、付けた印の位置もずれない
        final sizes = await PdfOps.pageSizes(bytes, password: password);
        final images = <List<int>>[];
        await PageRenderer.renderAllPages(path,
            password: password,
            scale: 1.5,
            jpegQuality: 72, onPage: (pageNumber, jpeg) async {
          // 1ページでも欠けたら中止する（ページが消えた文書を作らない）
          if (jpeg == null) throw StateError('page $pageNumber');
          images.add(jpeg);
          widget.jobs.update(job, pageNumber / sizes.length);
        });
        if (images.length != sizes.length) throw StateError('page count');
        out = await PdfOps.imagesBytesToPdf(images,
            pageSizes: sizes,
            password: password,
            permissions: password == null
                ? null
                : await PdfOps.readPermissions(bytes, password: password));
      }
      if (out.length >= before) {
        await _finishJob(job, note: 'これ以上は小さくなりませんでした（${formatBytes(before)}）');
        return;
      }
      // 圧縮している間に署名などで中身が変わっていたら、上書きしない
      final written = await store.rewriteFile(
          doc, (now) async => listEquals(now, bytes) ? out : null);
      if (written == null) {
        await _finishJob(job,
            failed: true, note: '圧縮中に文書が変わったので、圧縮をやめました。もう一度試してください。');
        return;
      }
      await _reopen();
      await _finishJob(job,
          note: '圧縮が終わりました：${formatBytes(before)} → ${formatBytes(out.length)}');
    } catch (_) {
      await _finishJob(job,
          failed: true, note: friendlyErrorMessage('圧縮できませんでした'));
    }
  }

  void _showWriteBar() {
    setState(() {
      _annMode = AnnKind.highlight;
      _writtenIds.clear();
      _textMode = false;
      _showBars = true;
    });
  }

  Future<void> _showSignSheet() async {
    final List<FormFieldInfo> fields;
    try {
      final bytes = await File(path).readAsBytes();
      fields = await PdfOps.formFields(bytes, password: _password);
    } catch (_) {
      _toast(friendlyErrorMessage('署名を始められませんでした'));
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: _ui,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (c) => _SignSheet(
        fields: fields,
        savedSignatures: store.listSignatures(),
        onUndo: _signUndo == null
            ? null
            : () {
                Navigator.pop(c);
                _undoSignature();
              },
        onFillForm: (values) async {
          try {
            await store.rewriteFile(doc,
                (bytes) => PdfOps.fillForm(bytes, values, password: _password));
            await _reopen();
            _toast('フォームを保存しました');
          } catch (_) {
            _toast(friendlyErrorMessage('フォームを保存できませんでした'));
          }
        },
        onSignatureReady: (png, save) async {
          // F41：作った署名は保存して次回も使えるようにする
          if (save) {
            try {
              await store.saveSignature(png);
            } catch (_) {}
          }
          await _beginSignature(png);
        },
        onDeleteSaved: (f) async {
          await store.deleteSignature(f);
        },
      ),
    );
  }

  bool get _showReturnBar => doc.awaitingReturn || _justShared;

  bool _sharing = false; // 続けて押しても、共有の画面を2つ出さない

  Future<void> _shareDoc() async {
    if (_sharing) return;
    _sharing = true;
    try {
      // A-1：共有は PDF 標準注釈つきで送る（他のアプリ・PCでも見える）
      final out = await PdfOps.applyStandardAnnotations(
          await File(path).readAsBytes(), doc.annotations,
          password: _password);
      final tmp = await store.exportFile(doc, '${safeFileName(doc.title)}.pdf');
      await tmp.writeAsBytes(out);
      final shared = await shareDocFile(store, doc, tmp);
      if (mounted && shared && doc.returned) {
        setState(() {
          _justShared = true;
          _showBars = true;
        });
      }
    } catch (_) {
      _toast(friendlyErrorMessage('送れませんでした'));
    } finally {
      _sharing = false;
    }
  }

  Future<void> _showSendSheet() async {
    final choice = await showActionSheet<String>(
      _ui,
      (c) => [
        ListTile(
          leading: const Icon(Icons.ios_share),
          title: const Text('共有する（印つき）'),
          subtitle: const Text('印は他のアプリでも見えます'),
          onTap: () => Navigator.pop(c, 'share'),
        ),
        ListTile(
          leading: const Icon(Icons.download_outlined),
          title: const Text('端末に保存する（印つき）'),
          subtitle: const Text('好きなフォルダを選べます'),
          onTap: () => Navigator.pop(c, 'device'),
        ),
        ListTile(
          leading: const Icon(Icons.save_outlined),
          title: const Text('ファイルとして保存（印つき）'),
          subtitle: const Text('本棚にもう1件置きます'),
          onTap: () => Navigator.pop(c, 'save'),
        ),
        ListTile(
          leading: const Icon(Icons.print_outlined),
          title: const Text('印刷する'),
          onTap: () => Navigator.pop(c, 'print'),
        ),
      ],
    );
    if (choice == null) return;
    try {
      if (choice == 'share') {
        await _shareDoc();
        return;
      }
      final bytes = await File(path).readAsBytes();
      if (choice == 'device') {
        final out = await PdfOps.applyStandardAnnotations(
            bytes, doc.annotations,
            password: _password);
        final saved = await FilePicker.platform.saveFile(
            fileName: '${safeFileName(doc.title)}.pdf',
            type: FileType.custom,
            allowedExtensions: ['pdf'],
            bytes: Uint8List.fromList(out));
        if (saved != null) _toast('端末に保存しました');
      } else if (choice == 'save') {
        // A-2：保存先が見える形（本棚にもう1件）で残す
        final out = await PdfOps.applyStandardAnnotations(
            bytes, doc.annotations,
            password: _password);
        final nd = await store.registerBytes(out, '${doc.title}（印つき）');
        final info = await PdfOps.info(out, password: _password);
        nd.pageCount = info.pageCount;
        await store.save();
        _toast('「${nd.title}」を本棚に保存しました（このアプリの中にあります）');
      } else {
        // 印刷は平らに焼き込む（メモの日本語は画像化して入れる：A-3）
        final baked = await PdfOps.bakeAnnotations(bytes, doc.annotations,
            password: _password);
        await Printing.layoutPdf(
            onLayout: (_) async => Uint8List.fromList(baked));
      }
    } catch (_) {
      _toast(friendlyErrorMessage(choice == 'print'
          ? '送れませんでした'
          : '保存できませんでした'));
    }
  }

  Future<void> _startOcr() async {
    if (widget.jobs.jobForDoc(doc.id) != null) return;
    final ok = await showDialog<bool>(
      context: _ui,
      builder: (c) => AlertDialog(
        title: const Text('文字化（OCR）'),
        content: const Text(
            '画質が低いと、読み取れないことがあります。'),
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
    final job = _startJob(JobKind.ocr, '文字化中');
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
    final choice = await showActionSheet<String>(
      _ui,
      (c) => [
        ListTile(
          leading: const Icon(Icons.text_snippet_outlined),
          title: const Text('テキストにする'),
          onTap: () => Navigator.pop(c, 'text'),
        ),
        ListTile(
          leading: const Icon(Icons.image_outlined),
          title: const Text('画像にする（ページごと）'),
          onTap: () => Navigator.pop(c, 'images'),
        ),
        if (doc.annotations.isNotEmpty)
          ListTile(
            leading: const Icon(Icons.brush_outlined),
            title: const Text('画像にする（印つき）'),
            subtitle: const Text('付けた印も一緒に画像に入ります'),
            onTap: () => Navigator.pop(c, 'imagesAnn'),
          ),
        ListTile(
          leading: const Icon(Icons.article_outlined),
          title: const Text('Wordにする（簡易版）'),
          subtitle: const Text('表や段組は崩れることがあります'),
          onTap: () => Navigator.pop(c, 'word'),
        ),
      ],
    );
    if (choice == null) return;
    if (_texts.isEmpty) await _loadTexts();
    final hasText = _texts.values.any((t) => t.trim().isNotEmpty);
    if (!hasText && (choice == 'text' || choice == 'word')) {
      _toast('文字が入っていないPDFです。先に文字化（OCR）をすると変換できます。');
      return;
    }
    final kind = switch (choice) {
      'text' => JobKind.toText,
      'images' || 'imagesAnn' => JobKind.toImages,
      _ => JobKind.toWord,
    };
    if (widget.jobs.jobForDoc(doc.id) != null) return;
    final job = _startJob(kind, '変換中');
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
        final f =
            await store.exportFile(doc, '${safeFileName(doc.title)}.txt');
        await f.writeAsString(text);
        await _finishJob(job,
            note: '変換が終わりました：テキストファイルを作りました',
            outputs: [f.path]);
      } else if (choice == 'word') {
        final docx = DocxBuilder.build(_texts);
        final f =
            await store.exportFile(doc, '${safeFileName(doc.title)}.docx');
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
          tmpAnnotated = await store.exportFile(doc, '.annotated.pdf');
          await tmpAnnotated.writeAsBytes(baked);
          renderPath = tmpAnnotated.path;
        }
        final outputs = <String>[];
        final total = pageCount;
        try {
          await PageRenderer.renderAllPages(renderPath,
              password: _password, scale: 2.0, onPage: (pageNumber, png) async {
            if (png == null) throw StateError('page $pageNumber');
            final f = await store.exportFile(
                doc, '${safeFileName(doc.title)}_$pageNumber.png');
            await f.writeAsBytes(png);
            outputs.add(f.path);
            if (total > 0) widget.jobs.update(job, pageNumber / total);
          });
        } finally {
          try {
            await tmpAnnotated?.delete();
          } catch (_) {}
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
      _toast('このページには読み上げられる文字がありません（文字化すると読める場合があります）');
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
      context: _ui,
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
      context: _ui,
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
    final target = await showActionSheet<PdfDoc>(
      _ui,
      (c) => [
        const SheetTitle('別のPDFを開く'),
        // Office文書は別の画面で開くため、ここには出さない
        for (final d in store.recentDocs.where((d) => !d.isOffice))
          ListTile(
            leading: const Icon(Icons.description_outlined),
            title: Text(d.title),
            selected: d.id == doc.id,
            trailing: d.id == doc.id ? const Icon(Icons.check) : null,
            onTap: () => Navigator.pop(c, d),
          ),
      ],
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
    // 「暗くする」は、この画面から出すシートや確認にも効かせる
    return Theme(
      data: doc.darkMode ? darkTheme : lightTheme,
      child: Builder(builder: (c) {
        _themed = c;
        return _buildScreen(c);
      }),
    );
  }

  Widget _buildScreen(BuildContext context) {
    final job = widget.jobs.jobForDoc(doc.id);
    final editing = _annMode != null || _signature != null;
    final inset = MediaQuery.paddingOf(context);
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: doc.darkMode
          ? SystemUiOverlayStyle.light
          : SystemUiOverlayStyle.dark,
      child: PopScope(
        // 書いている途中の「戻る」は、文書を閉じずに書くのをやめる
        canPop: !editing,
        onPopInvokedWithResult: (didPop, _) {
          if (didPop) return;
          setState(() {
            _annMode = null;
            _signature = null;
          });
        },
        child: Scaffold(
          body: Stack(
            children: [
              // 書く・置く間は、上下のバーに隠れる所がないよう紙を間に収める
              Positioned.fill(
                top: editing ? inset.top + 56 : 0,
                bottom: editing
                    ? inset.bottom + (_annMode != null ? 156 : 136)
                    : 0,
                // ページの上のタップはページが受ける。ここに届くのは余白だけ
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTap: _toggleBars,
                  excludeFromSemantics: true,
                  child: _buildBody(),
                ),
              ),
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
                    // 進み具合と読み上げは、操作バーを隠さないよう上に並べる
                    // UX-15：読み上げ中は、同じ場所に状態と「止める」を出す
                    if (_speaking)
                      SpeakingBand(
                          page: _speakingPage, onStop: _toggleReadAloud),
                    if (job != null) _buildJobBand(job),
                    if (_annMode != null)
                      _buildWriteBar()
                    else if (_signature != null)
                      _buildSignatureBar()
                    else if (_showBars && !_loading && _error == null) ...[
                      if (_showReturnBar)
                        ReturnBar(
                          done: !doc.awaitingReturn,
                          onReturn: _shareDoc,
                          onUndo: _signUndo == null ? null : _undoSignature,
                          onClose: () => Navigator.maybePop(context),
                        ),
                      ReaderBottomBar(
                        page: _page,
                        pageCount: pageCount == 0 ? 1 : pageCount,
                        onJump: _jumpTo,
                        onWrite: _showWriteBar,
                        onSign: _showSignSheet,
                        signed: doc.signedAt > 0,
                        onPages: _openPageOps,
                        onSend: _showSendSheet,
                        onMore: _showTools,
                      ),
                    ]
                    // UX-03：バーを隠した状態でも、ページ番号だけは小さく残す
                    else if (!_loading && _error == null)
                      SafeArea(
                        top: false,
                        child: Padding(
                          padding: const EdgeInsets.only(bottom: 12),
                          child: IgnorePointer(
                            child: DeskLabel(
                                '${_page + 1} / ${pageCount == 0 ? 1 : pageCount}'),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildJobBand(Job job) {
    return _StatusBand(children: [
      Expanded(
        child: LinearProgressIndicator(
          value: job.progress,
          color: AppColors.paper,
          backgroundColor: AppColors.sub,
        ),
      ),
      const SizedBox(width: 12),
      Text('${job.label} ${(job.progress * 100).round()}%',
          style: const TextStyle(color: AppColors.paper, fontSize: 14)),
    ]);
  }

  /// 署名を置く・動かす間の下側。決める瞬間だけ朱を大きく使う
  Widget _buildSignatureBar() {
    final placed = _signature?.page != null;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (placed || pageCount <= 1)
            DeskLabel(placed
                ? '指で動かせます。角で大きさを変えられます'
                : '署名を置く場所をタップ')
          else
            // 置くページを探せるように、ページ送りを添える
            Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              IconButton(
                icon: const Icon(Icons.chevron_left),
                tooltip: '前のページ',
                onPressed: _page > 0 ? () => _stepPage(-1) : null,
              ),
              const Flexible(child: DeskLabel('署名を置く場所をタップ')),
              IconButton(
                icon: const Icon(Icons.chevron_right),
                tooltip: '次のページ',
                onPressed:
                    _page < pageCount - 1 ? () => _stepPage(1) : null,
              ),
            ]),
          if (placed) ...[
            const SizedBox(height: 12),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 520),
              child: SizedBox(
                width: double.infinity,
                child: CapsuleButton(
                  label: 'ここにサインする',
                  seal: true,
                  height: 60,
                  onPressed: _confirmSignature,
                ),
              ),
            ),
          ],
        ]),
      ),
    );
  }

  Widget? _signatureOverlayFor(int page) {
    final signature = _signature;
    if (signature == null || signature.page != page) return null;
    return _SignatureOverlay(
      dark: doc.darkMode,
      placement: signature,
      onChanged: (change) {
        final now = _signature;
        if (now != null) setState(() => _signature = change(now));
      },
    );
  }

  Widget _buildTopBar() {
    final colors = Theme.of(_ui).colorScheme;
    final editing = _annMode != null || _signature != null;
    return Material(
      color: Theme.of(_ui).scaffoldBackgroundColor,
      child: SafeArea(
        bottom: false,
        child: SizedBox(
          height: 56,
          child: Row(
            children: [
              const SizedBox(width: 4),
              IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: '戻る',
                // 書く・置く途中は、文書を閉じずにその操作だけをやめる
                onPressed: () => Navigator.maybePop(context),
              ),
              Expanded(
                child: InkWell(
                  onTap: editing ? null : _showDocSwitcher,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 48),
                    child: Row(children: [
                      Flexible(
                        child: Text(doc.title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                                fontSize: 16,
                                fontWeight: FontWeight.w700,
                                color: colors.onSurface)),
                      ),
                      if (!editing)
                        Icon(Icons.arrow_drop_down,
                            color: colors.onSurfaceVariant),
                    ]),
                  ),
                ),
              ),
              if (_signature != null) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  child: Text('${_page + 1} / $pageCount',
                      style: TextStyle(
                          fontSize: 14, color: colors.onSurfaceVariant)),
                ),
                TextButton(
                  onPressed: () => setState(() => _signature = null),
                  child: const Text('やめる'),
                ),
              ]
              else if (!editing) ...[
                IconButton(
                  icon: const Icon(Icons.search),
                  tooltip: '文書内検索',
                  onPressed: _showSearch,
                ),
                IconButton(
                  icon: const Icon(Icons.more_vert),
                  tooltip: '読み方',
                  onPressed: _showReading,
                ),
              ],
              const SizedBox(width: 4),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildWriteBar() {
    Widget tool(AnnKind kind, String label, IconData icon) => InkBarButton(
          icon: icon,
          label: label,
          selected: _annMode == kind,
          onTap: () => setState(() => _annMode = kind),
        );
    Widget step(IconData icon, String tooltip, VoidCallback? onPressed) =>
        IconButton(
          icon: Icon(icon),
          tooltip: tooltip,
          color: AppColors.paper,
          disabledColor: AppColors.paper.withValues(alpha: 0.38),
          onPressed: onPressed,
        );
    final textButton = TextButton.styleFrom(
      foregroundColor: AppColors.paper,
      disabledForegroundColor: AppColors.paper.withValues(alpha: 0.38),
    );
    // 幅の狭い端末でも「1つ戻す」と「終わる」が必ず見えるよう、
    // 種類の選択と操作を2段に分ける
    return SafeArea(
      top: false,
      child: Padding(
        // 幅360の端末でも、道具1つに48の幅を残す
        padding: const EdgeInsets.fromLTRB(8, 0, 8, 16),
        child: InkBar(
          radius: 28,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(children: [
                  tool(AnnKind.text, '文字', Icons.title),
                  tool(AnnKind.check, 'チェック', Icons.check),
                  tool(AnnKind.highlight, 'マーカー', Icons.border_color_outlined),
                  tool(AnnKind.underline, '下線', Icons.format_underlined),
                  tool(AnnKind.strikethrough, '取消線', Icons.strikethrough_s),
                  tool(AnnKind.note, 'メモ', Icons.sticky_note_2_outlined),
                  tool(AnnKind.stroke, '手書き', Icons.gesture),
                ]),
                Row(
                  children: [
                    step(Icons.chevron_left, '前のページ',
                        _page > 0 ? () => _stepPage(-1) : null),
                    step(Icons.chevron_right, '次のページ',
                        _page < pageCount - 1 ? () => _stepPage(1) : null),
                    Expanded(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerRight,
                        child: Row(children: [
                          TextButton(
                            style: textButton,
                            onPressed:
                                _writtenIds.isEmpty ? null : _undoLastMark,
                            child: const Text('1つ戻す'),
                          ),
                          TextButton(
                            style: textButton,
                            onPressed: () => setState(() => _annMode = null),
                            child: const Text('終わる'),
                          ),
                        ]),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _stepPage(int delta) =>
      _jumpTo(_page + delta * (doc.spreadMode && doc.effectiveViewMode != 2 ? 2 : 1));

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
        annotating: _pageLocked,
        annMode: _annMode,
        annotationsFor: (i) =>
            doc.annotations.where((a) => a.page == i).toList(),
        pageKeyPrefix: 'page_${doc.id}',
        version: _version,
        onPageChanged: _onPageChanged,
        onTap: (i, pos, size) => _handleTap(i, pos, size),
        onDrag: (i, s, e, size) => _handleAnnotateDrag(i, s, e, size),
        onStroke: (i, points, size) => _handleStroke(i, points, size),
        overlayFor: _signatureOverlayFor,
      );
    }
    final spread = doc.spreadMode;
    final displayCount = spread ? (pdf.pagesCount + 1) ~/ 2 : pdf.pagesCount;
    return PageView.builder(
      controller: _pageController,
      physics: _pageLocked ? const NeverScrollableScrollPhysics() : null,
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
      annotating: _pageLocked,
      annMode: _annMode,
      annotations: doc.annotations.where((a) => a.page == i).toList(),
      onTap: (pos, size) => _handleTap(i, pos, size),
      onDrag: (s, e, size) => _handleAnnotateDrag(i, s, e, size),
      onStroke: (points, size) => _handleStroke(i, points, size),
      overlay: _signatureOverlayFor(i),
      // 書く・置く間は紙の範囲が別に決まる。途中で動かさない
      top: _annMode != null || _signature != null || doc.spreadMode
          ? null
          : MediaQuery.paddingOf(context).top + 60,
    );
  }

  void _handleStroke(int page, List<double> points, Size size) {
    if (points.length < 4) return;
    final rel = <double>[];
    for (var k = 0; k + 1 < points.length; k += 2) {
      rel.add((points[k] / size.width).clamp(0.0, 1.0));
      rel.add((points[k + 1] / size.height).clamp(0.0, 1.0));
    }
    _addAnnotation(page, AnnKind.stroke, points: rel);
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
    required this.overlayFor,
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
  final Widget? Function(int page) overlayFor;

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
  double _heightOf(int i) => _slotHeight(_aspectOf(i));
  // 紙の高さ＋上下のすき間（_PageView の余白と同じ値）
  double _slotHeight(double aspect) =>
      (_width - _paperMargin.horizontal) / aspect + _paperMargin.vertical;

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
      physics:
          widget.annotating ? const NeverScrollableScrollPhysics() : null,
      itemCount: widget.pageCount,
      itemBuilder: (c, i) {
        return FutureBuilder<PageImage>(
          future: widget.futureFor(i),
          builder: (c, snap) {
            if (snap.hasData) _aspects[i] = snap.data!.$2;
            final aspect = snap.data?.$2 ?? _aspectOf(i);
            return SizedBox(
              width: _width,
              height: _slotHeight(aspect),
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
                overlay: widget.overlayFor(i),
              ),
            );
          },
        );
      },
    );
  }
}

/// 紙を置く高さ。余りがある時は上のバーのすぐ下へ寄せ、
/// 下のページ番号と道具に重ねない。[top] が null なら真ん中
class _PagePlace extends SingleChildLayoutDelegate {
  const _PagePlace(this.top);

  final double? top;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen();

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    final middle = (size.height - childSize.height) / 2;
    final top = this.top;
    return Offset((size.width - childSize.width) / 2,
        top != null && top < middle ? top : middle);
  }

  @override
  bool shouldRelayout(_PagePlace old) => old.top != top;
}

/// 「暗くする」の間、紙の白と黒を入れ替える
const _darkPaper = ColorFilter.matrix([
  -1, 0, 0, 0, 255, //
  0, -1, 0, 0, 255, //
  0, 0, -1, 0, 255, //
  0, 0, 0, 1, 0,
]);

/// 紙のまわりに見せる机の幅
const _paperMargin = EdgeInsets.symmetric(horizontal: 10, vertical: 6);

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
    this.overlay,
    this.top,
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
  final Widget? overlay; // ページの上に重ねるもの（配置中の署名）
  final double? top; // 紙を寄せる高さ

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
        backgroundColor: '#FFFFFF',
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
            colorFilter: _darkPaper,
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
                  dark: widget.dark,
                  draftRect: _dragStart != null && _dragNow != null
                      ? Rect.fromPoints(_dragStart!, _dragNow!)
                      : null,
                  dragFrom: _dragStart,
                  dragTo: _dragNow,
                  draftKind: widget.annMode),
            ),
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.translucent,
                onTapUp: (d) =>
                    widget.onTap(d.localPosition, _contentSize()),
                // 指が触れた位置から印を付ける（既定では動いたと分かった
                // 位置から始まり、なぞった先頭の1文字が欠ける）
                dragStartBehavior: DragStartBehavior.down,
                onPanStart: widget.annotating && widget.annMode != null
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
                onPanUpdate: widget.annotating && widget.annMode != null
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
                onPanEnd: widget.annotating && widget.annMode != null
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
            if (widget.overlay != null) Positioned.fill(child: widget.overlay!),
          ],
        );
        final sized = CustomSingleChildLayout(
          delegate: _PagePlace(widget.top),
          child: Padding(
            padding: _paperMargin,
            child: AspectRatio(
              aspectRatio: aspect,
              child: DecoratedBox(
                decoration: BoxDecoration(
                    boxShadow: widget.dark ? null : paperShadow),
                child: content,
              ),
            ),
          ),
        );
        // 注釈モードではズームを止めて描画ジェスチャを優先する
        if (widget.annotating) return sized;
        return InteractiveViewer(minScale: 1, maxScale: 4, child: sized);
      },
    );
  }
}

/// なぞった線を、印の範囲にする。
/// 文字の上をまっすぐ横になぞると高さがほぼ無いため、1行分の高さを補う。
Rect markRect(AnnKind kind, Offset start, Offset end, Size page) {
  final r = Rect.fromPoints(start, end);
  final line = page.height * 0.02;
  if (r.height >= line) return r;
  final top = kind == AnnKind.underline
      ? r.bottom - line // 下線は、なぞった高さに引く
      : r.center.dy - line / 2;
  return Rect.fromLTWH(r.left, top, r.width, line);
}

class _AnnPainter extends CustomPainter {
  _AnnPainter(this.annotations, this.liveStroke,
      {this.dark = false,
      this.draftRect,
      this.draftKind,
      this.dragFrom,
      this.dragTo});

  final bool dark; // 紙を黒くしている間。黒い線が沈まないよう明るくする
  final List<Annotation> annotations;
  final List<double> liveStroke;
  final Rect? draftRect;
  final AnnKind? draftKind;
  final Offset? dragFrom; // 文字・チェックを動かしている指の、始まりと今
  final Offset? dragTo;

  Color _pen(int value) {
    final color = Color(value);
    return dark && color.computeLuminance() < 0.2 ? AppColors.textDark : color;
  }

  @override
  void paint(Canvas canvas, Size size) {
    final from = dragFrom, to = dragTo;
    final moving = from != null &&
            to != null &&
            (draftKind == AnnKind.text || draftKind == AnnKind.check)
        ? fillAt(annotations, from, size)
        : null;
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
          canvas.drawCircle(pos, 12, Paint()..color = const Color(0xFFFFEB3B));
          // 道具の「メモ」と同じ絵
          const icon = Icons.sticky_note_2_outlined;
          final tp = TextPainter(
            text: TextSpan(
                text: String.fromCharCode(icon.codePoint),
                style: TextStyle(
                    fontFamily: icon.fontFamily,
                    fontSize: 16,
                    color: AppColors.ink)),
            textDirection: TextDirection.ltr,
          )..layout();
          tp.paint(canvas, pos - Offset(tp.width / 2, tp.height / 2));
        case AnnKind.stroke:
          final pts = a.points ?? [];
          final paint = Paint()
            ..color = _pen(a.strokeColor)
            ..strokeWidth = 2
            ..strokeCap = StrokeCap.round;
          for (var i = 0; i + 3 < pts.length; i += 2) {
            canvas.drawLine(
              Offset(pts[i] * size.width, pts[i + 1] * size.height),
              Offset(pts[i + 2] * size.width, pts[i + 3] * size.height),
              paint,
            );
          }
        case AnnKind.text:
        case AnnKind.check:
          final r =
              a == moving ? fillRectMoved(a, to! - from!, size) : a.rect;
          paintFill(
              canvas,
              Rect.fromLTWH(r[0] * size.width, r[1] * size.height,
                  r[2] * size.width, r[3] * size.height),
              a,
              color: _pen(0xFF212121));
      }
    }
    if (liveStroke.length >= 4) {
      final paint = Paint()
        ..color = _pen(0xFF212121)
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
          markRect(draftKind!, draftRect!.topLeft, draftRect!.bottomRight,
              size),
          Paint()
            ..color = const Color(0x33FFEB3B)
            ..style = PaintingStyle.fill);
    }
  }

  @override
  bool shouldRepaint(covariant _AnnPainter old) => true;
}

/// 置き場所を決めている途中の署名。
/// 位置と大きさは、ページに対する割合（0〜1）で持つ。
class _SignaturePlacement {
  const _SignaturePlacement(this.png, this.aspect,
      {this.page, this.center = Offset.zero, this.width = 0.35});

  final Uint8List png;
  final double aspect; // 画像の 幅 / 高さ
  final int? page; // まだ置いていない間は null
  final Offset center;
  final double width;

  _SignaturePlacement at(int page, Offset center) =>
      _SignaturePlacement(png, aspect,
          page: page, center: center, width: width);

  _SignaturePlacement scaled(double width) =>
      _SignaturePlacement(png, aspect,
          page: page, center: center, width: width.clamp(0.08, 1.0));

  /// 大きさ [size] のページの中での矩形（割合）。ページからはみ出さない
  Rect rectIn(Size size) {
    final ratio = size.width / size.height / aspect;
    var w = width;
    var h = w * ratio;
    if (h > 0.9) {
      h = 0.9;
      w = h / ratio;
    }
    return Rect.fromLTWH((center.dx - w / 2).clamp(0.0, 1 - w),
        (center.dy - h / 2).clamp(0.0, 1 - h), w, h);
  }
}

/// 配置中の署名。本体をなぞると動き、右下の角で大きさが変わる
class _SignatureOverlay extends StatefulWidget {
  const _SignatureOverlay(
      {required this.placement, required this.onChanged, this.dark = false});

  final bool dark; // 貼った後と同じ色で見せる

  final _SignaturePlacement placement;
  /// 指の動きは1回の描画の間に何度も届く。描画時の値を元にすると
  /// 途中の動きが消えるので、その時点の最新の値から計算する
  final void Function(_SignaturePlacement Function(_SignaturePlacement now))
      onChanged;

  @override
  State<_SignatureOverlay> createState() => _SignatureOverlayState();
}

class _SignatureOverlayState extends State<_SignatureOverlay> {
  static const _handle = 40.0;

  final _bodyKey = GlobalKey();

  @override
  void dispose() {
    SystemGestures.release();
    super.dispose();
  }

  /// 画面の端に置いた署名を動かしても「戻る」にならないようにする。
  /// 戻ると、置いた署名が消えてしまう
  void _keepFromBackGesture() {
    final box = _bodyKey.currentContext?.findRenderObject() as RenderBox?;
    if (!mounted || box == null || !box.hasSize) return;
    SystemGestures.keep(
        (box.localToGlobal(Offset.zero) & box.size).inflate(_handle / 2),
        MediaQuery.devicePixelRatioOf(context));
  }

  @override
  Widget build(BuildContext context) {
    final placement = widget.placement;
    final onChanged = widget.onChanged;
    final signature = Image.memory(widget.placement.png,
        fit: BoxFit.fill, gaplessPlayback: true);
    WidgetsBinding.instance
        .addPostFrameCallback((_) => _keepFromBackGesture());
    return LayoutBuilder(builder: (context, box) {
      final size = box.biggest;
      final r = placement.rectIn(size);
      final rect = Rect.fromLTWH(r.left * size.width, r.top * size.height,
          r.width * size.width, r.height * size.height);
      // 小さい署名では、つまみが本体を覆って動かせなくなるため右下だけにする
      final corners = rect.width < _handle * 2.5
          ? const [Alignment.bottomRight]
          : const [
              Alignment.topLeft,
              Alignment.topRight,
              Alignment.bottomLeft,
              Alignment.bottomRight,
            ];
      return Stack(children: [
        Positioned.fromRect(
          rect: rect,
          child: GestureDetector(
            key: const ValueKey('signature_body'),
            behavior: HitTestBehavior.opaque,
            onPanUpdate: (d) => onChanged((now) => now.at(
                now.page!,
                now.rectIn(size).center +
                    Offset(d.delta.dx / size.width, d.delta.dy / size.height))),
            child: Container(
              key: _bodyKey,
              decoration: BoxDecoration(
                  border: Border.all(color: AppColors.seal, width: 1.5)),
              child: widget.dark
                  ? ColorFiltered(colorFilter: _darkPaper, child: signature)
                  : signature,
            ),
          ),
        ),
        for (final c in corners)
          _buildHandle(c, c.withinRect(rect), size, onChanged),
      ]);
    });
  }

  /// 触る範囲はページの外に出ると触れなくなるため内側へ寄せる。
  /// 丸は、枠からずれて見えないよう角に描く
  Widget _buildHandle(
      Alignment c,
      Offset corner,
      Size size,
      void Function(_SignaturePlacement Function(_SignaturePlacement now))
          onChanged) {
    final box = Rect.fromLTWH(
        (corner.dx - _handle / 2).clamp(0.0, size.width - _handle),
        (corner.dy - _handle / 2).clamp(0.0, size.height - _handle),
        _handle,
        _handle);
    return Positioned.fromRect(
      rect: box,
      child: GestureDetector(
        key: c == Alignment.bottomRight
            ? const ValueKey('signature_handle')
            : ValueKey('signature_handle_$c'),
        behavior: HitTestBehavior.opaque,
        onPanUpdate: (d) => onChanged((now) => now.scaled(
            now.rectIn(size).width + 2 * c.x * d.delta.dx / size.width)),
        child: Transform.translate(
          offset: corner - box.center,
          child: Center(
            child: Container(
              width: 18,
              height: 18,
              decoration: const BoxDecoration(
                  color: AppColors.seal, shape: BoxShape.circle),
            ),
          ),
        ),
      ),
    );
  }
}

/// 署名シート：フォーム入力＋署名の作成（F41：手書き／文字／画像／保存済み）
class _SignSheet extends StatefulWidget {
  const _SignSheet({
    required this.fields,
    required this.onFillForm,
    required this.onSignatureReady,
    this.savedSignatures = const [],
    this.onDeleteSaved,
    this.onUndo,
  });

  final List<FormFieldInfo> fields;
  final Future<void> Function(Map<String, String> values) onFillForm;
  // (署名PNG, 保存して再利用するか)
  final Future<void> Function(List<int> pngBytes, bool save) onSignatureReady;
  final List<File> savedSignatures;
  final Future<void> Function(File file)? onDeleteSaved;
  final VoidCallback? onUndo; // 直前の署名の取り消し（できる時だけ）

  @override
  State<_SignSheet> createState() => _SignSheetState();
}

class _SignSheetState extends State<_SignSheet> {
  final Map<String, TextEditingController> _ctrls = {};
  final Map<String, String> _picked = {}; // チェック欄・1つ選ぶ欄の値

  static final _sealButton = FilledButton.styleFrom(
      backgroundColor: AppColors.seal, foregroundColor: AppColors.paper);
  final GlobalKey _padKey = GlobalKey();
  final List<Offset?> _points = [];
  final TextEditingController _nameCtrl = TextEditingController();
  // 0=書く 1=文字 2=画像 3=保存済み。保存した署名があれば、それを先に見せる
  late int _mode = widget.savedSignatures.isEmpty ? 0 : 3;
  bool _saveSignature = true;
  List<File> _saved = [];
  List<int>? _pickedImage;

  @override
  void initState() {
    super.initState();
    _saved = widget.savedSignatures.reversed.toList(); // 新しい順
    for (final f in widget.fields.where((f) => f.isText)) {
      _ctrls[f.name] = TextEditingController(text: f.value);
    }
    for (final f in widget.fields.where((f) => f.canFill && !f.isText)) {
      _picked[f.name] = f.value;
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
              // 中身が少ない時も、シートの幅を変えない
              const SizedBox(width: double.infinity),
              const Text('フォームと署名',
                  style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700)),
              if (widget.onUndo != null)
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.undo),
                  title: const Text('直前の署名を取り消す'),
                  onTap: widget.onUndo,
                ),
              if (widget.fields.any((f) => !f.canFill))
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('入力できない欄があります。',
                      style: TextStyle(
                          color:
                              Theme.of(context).colorScheme.onSurfaceVariant)),
                ),
              if (_ctrls.isNotEmpty || _picked.isNotEmpty) ...[
                const SizedBox(height: 8),
                const Text('フォーム入力',
                    style: TextStyle(fontWeight: FontWeight.w700)),
                for (final f in widget.fields)
                  if (f.isText)
                    TextField(
                      controller: _ctrls[f.name],
                      decoration: InputDecoration(labelText: f.name),
                    )
                  else if (f.isCheck)
                    CheckboxListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(f.name),
                      value: _picked[f.name]!.isNotEmpty,
                      onChanged: (v) => setState(() => _picked[f.name] =
                          v == true ? FormFieldInfo.checkedValue : ''),
                    )
                  else if (f.canFill)
                    DropdownButtonFormField<String>(
                      isExpanded: true,
                      // 文字の欄と同じ太さにそろえる
                      style: Theme.of(context).textTheme.bodyLarge,
                      initialValue: f.options.contains(_picked[f.name])
                          ? _picked[f.name]
                          : null,
                      decoration: InputDecoration(labelText: f.name),
                      items: [
                        for (final o in f.options.toSet())
                          DropdownMenuItem(value: o, child: Text(o)),
                      ],
                      onChanged: (v) => _picked[f.name] = v ?? '',
                    ),
                const SizedBox(height: 8),
                FilledButton(
                  onPressed: () async {
                    await widget.onFillForm({
                      ..._picked,
                      for (final e in _ctrls.entries) e.key: e.value.text,
                    });
                    if (mounted) Navigator.pop(context);
                  },
                  child: const Text('フォームを保存する'),
                ),
                const SizedBox(height: 16),
              ],
              const Text('署名の作り方',
                  style: TextStyle(fontWeight: FontWeight.w700)),
              const SizedBox(height: 6),
              Wrap(
                children: [
                  if (_saved.isNotEmpty) _modeChip(3, '保存済み'),
                  _modeChip(0, '書く'),
                  _modeChip(1, '文字'),
                  _modeChip(2, '画像'),
                ],
              ),
              const SizedBox(height: 8),
              if (_mode == 0) ...[
                Container(
                  height: 140,
                  decoration: BoxDecoration(
                    border: Border.all(color: AppColors.sub),
                    color: AppColors.paper,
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
                      style: _sealButton,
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
                      hintText: '例：山田 太郎'),
                  onChanged: (_) => setState(() {}),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    style: _sealButton,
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
                    color: AppColors.paper,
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
                      style: _sealButton,
                      onPressed: _pickedImage == null
                          ? null
                          : () => _useSignature(_pickedImage!,
                              save: _saveSignature),
                      child: const Text('この署名を使う'),
                    ),
                  ],
                ),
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
                                border: Border.all(color: AppColors.sub),
                                color: AppColors.paper,
                              ),
                              child: Image.file(f, fit: BoxFit.contain),
                            ),
                          ),
                          TextButton(
                            onPressed: () async {
                              await widget.onDeleteSaved?.call(f);
                              if (!mounted) return;
                              setState(() {
                                _saved.remove(f);
                                if (_saved.isEmpty) _mode = 0;
                              });
                            },
                            child: const Text('消す'),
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
                  title: const Text('次も使えるように保存する'),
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
              const SheetTitle('しおり'),
              for (final b in bookmarks)
                ListTile(
                  leading: const Icon(Icons.bookmark),
                  title: Text('${b + 1}ページ'),
                  trailing: onRemoveBookmark == null
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.close),
                          tooltip: 'しおりを外す',
                          onPressed: () => onRemoveBookmark!(b),
                        ),
                  onTap: () => onJump(b),
                ),
            ],
            if (outline.isNotEmpty) ...[
              const SheetTitle('目次'),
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
      color: dark ? AppColors.deskDark : AppColors.paper,
      padding: EdgeInsets.fromLTRB(
          20,
          MediaQuery.paddingOf(context).top + 64,
          20,
          MediaQuery.paddingOf(context).bottom + 168),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            children: [
              TextButton.icon(
                onPressed: onExit,
                icon: const Icon(Icons.description_outlined, size: 20),
                label: const Text('元の見た目に戻す'),
              ),
              TextButton.icon(
                onPressed: onReadAloud,
                icon: Icon(
                    speaking ? Icons.stop_circle_outlined : Icons.volume_up_outlined,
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
                              icon: const Icon(Icons.text_fields),
                              label: const Text('文字化する'),
                            ),
                          ]),
                    )
                  : SingleChildScrollView(
                      child: SelectableText(text,
                          style: TextStyle(
                              fontSize: 16,
                              height: 1.7,
                              color: dark ? AppColors.textDark : AppColors.ink)),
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
    return _StatusBand(children: [
      const Icon(Icons.volume_up_outlined, color: AppColors.paper, size: 20),
      const SizedBox(width: 8),
      Expanded(
        child: Text('読み上げ中（${page + 1}ページ）',
            style: const TextStyle(color: AppColors.paper, fontSize: 14)),
      ),
      TextButton(
        style: TextButton.styleFrom(foregroundColor: AppColors.paper),
        onPressed: onStop,
        child: const Text('止める'),
      ),
    ]);
  }
}

/// 進み具合・読み上げの帯。道具バーと同じ墨色で、その上に並べる
class _StatusBand extends StatelessWidget {
  const _StatusBand({required this.children});

  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
      child: InkBar(
        radius: 24,
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 48),
          child: Padding(
            padding: const EdgeInsets.only(left: 20, right: 16),
            child: Row(children: children),
          ),
        ),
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
