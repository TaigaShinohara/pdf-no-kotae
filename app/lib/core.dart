import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

/// 注釈の種類
enum AnnKind { highlight, underline, strikethrough, note, stroke, text, check }

class Annotation {
  Annotation({
    required this.id,
    required this.page,
    required this.kind,
    required this.rect,
    this.text,
    this.points,
    this.color = _defaultColor,
    this.turns = 0,
  });

  final String id;
  final int page; // 0-based
  final AnnKind kind;
  // highlight/underline/text/check: [x, y, w, h] (0..1 relative). note: [x, y, 0, 0]
  final List<double> rect;
  final String? text; // note と text の本文
  final List<double>? points; // stroke: [x0,y0,x1,y1,...] (0..1 relative)
  final int color;
  final int turns; // text/check を置いた後に、ページを右へ何回まわしたか

  /// 書類の空欄を埋めるもの（文字・チェック）
  bool get isFill => kind == AnnKind.text || kind == AnnKind.check;

  static const _defaultColor = 0xFFFFEB3B;

  /// 手書きの線の色。色の指定が無い線は墨色
  int get strokeColor => color == _defaultColor ? 0xFF212121 : color;

  Annotation withPage(int newPage) => Annotation(
      id: id,
      page: newPage,
      kind: kind,
      rect: rect,
      text: text,
      points: points,
      color: color,
      turns: turns);

  Annotation withRect(List<double> newRect) => Annotation(
      id: id,
      page: page,
      kind: kind,
      rect: newRect,
      text: text,
      points: points,
      color: color,
      turns: turns);

  Annotation withText(String newText) => Annotation(
      id: id,
      page: page,
      kind: kind,
      rect: rect,
      text: newText,
      points: points,
      color: color,
      turns: turns);

  /// ページを右へ90°回した時に、同じ場所へ付いてくる注釈。
  /// 下線・取り消し線は横線しか持てないため、縦になる時は線として持つ。
  Annotation rotatedRight() {
    if (kind == AnnKind.underline || kind == AnnKind.strikethrough) {
      final y = rect[1] + (kind == AnnKind.underline ? rect[3] : rect[3] / 2);
      return Annotation(
        id: id,
        page: page,
        kind: AnnKind.stroke,
        rect: const [0, 0, 0, 0],
        points: [1 - y, rect[0], 1 - y, rect[0] + rect[2]],
        color: 0xFFF44336,
      );
    }
    final pts = points;
    return Annotation(
      id: id,
      page: page,
      kind: kind,
      rect: kind == AnnKind.stroke
          ? rect
          : [1 - rect[1] - rect[3], rect[0], rect[3], rect[2]],
      text: text,
      points: pts == null
          ? null
          : [
              for (var i = 0; i + 1 < pts.length; i += 2) ...[
                1 - pts[i + 1],
                pts[i]
              ]
            ],
      color: color,
      turns: isFill ? (turns + 1) % 4 : 0,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'page': page,
        'kind': kind.name,
        'rect': rect,
        'text': text,
        'points': points,
        'color': color,
        if (turns != 0) 'turns': turns,
      };

  factory Annotation.fromJson(Map<String, dynamic> j) => Annotation(
        id: j['id'] as String,
        page: (j['page'] as num).toInt(),
        kind: AnnKind.values.byName(j['kind'] as String),
        rect: (j['rect'] as List).map((e) => (e as num).toDouble()).toList(),
        text: j['text'] as String?,
        points: (j['points'] as List?)
            ?.map((e) => (e as num).toDouble())
            .toList(),
        color: (j['color'] as num?)?.toInt() ?? _defaultColor,
        turns: j['turns'] is num ? (j['turns'] as num).toInt() % 4 : 0,
      );

  /// 防御的パース（v1.5.0）。壊れた注釈1件で文書ごと読めなくならないよう、
  /// 必須項目が欠けた注釈は null を返して呼び出し側でスキップする。
  /// rect は描画側が常に4要素前提で触るため、不足分は 0 で埋めて正規化する。
  static Annotation? tryFromJson(Map<String, dynamic> j) {
    try {
      final id = j['id'];
      final page = j['page'];
      final kindName = j['kind'];
      final rectRaw = j['rect'];
      if (id is! String || page is! num || kindName is! String) return null;
      AnnKind kind;
      try {
        kind = AnnKind.values.byName(kindName);
      } catch (_) {
        return null; // 未知の種類（将来版のデータ等）は読み飛ばす
      }
      if (rectRaw is! List) return null;
      final rect = rectRaw
          .map((e) => e is num ? e.toDouble() : 0.0)
          .toList();
      while (rect.length < 4) {
        rect.add(0);
      }
      final pointsRaw = j['points'];
      return Annotation(
        id: id,
        page: page.toInt(),
        kind: kind,
        rect: rect,
        text: j['text'] is String ? j['text'] as String : null,
        points: pointsRaw is List
            ? pointsRaw.map((e) => e is num ? e.toDouble() : 0.0).toList()
            : null,
        color: (j['color'] as num?)?.toInt() ?? _defaultColor,
        turns: j['turns'] is num ? (j['turns'] as num).toInt() % 4 : 0,
      );
    } catch (_) {
      return null;
    }
  }
}

/// PDFから取り出した文字が、化けているか。
/// 日本語の文字番号だけを持つPDF（macOSの印刷など）では、取り出し部品が
/// 番号をそのまま文字にしてしまい、ギリシャ文字やラオス文字が1文字ごとに
/// 入れ替わる。普通の文章では、別の文字体系がすき間なく続くことはまずない。
bool looksGarbled(String text) {
  // 日本語・中国語・韓国語・欧文・記号は、混ざっていて当たり前なので数えない
  bool common(int r) =>
      r < 0x250 ||
      (r >= 0x1E00 && r < 0x1F00) ||
      (r >= 0x2000 && r < 0xA000) ||
      r >= 0xAC00;
  var pairs = 0;
  var switches = 0;
  int? previous;
  for (final r in text.runes) {
    if (common(r)) {
      previous = null;
      continue;
    }
    final script = r >> 7; // 文字体系は、おおむね128文字ごとに割り当てられている
    if (previous != null) {
      pairs++;
      if (previous != script) switches++;
    }
    previous = script;
  }
  return pairs >= 5 && switches > pairs * 0.5;
}

/// 題名を、どの端末でも使えるファイル名にする（拡張子は付けない）。
/// 「スキャン 12/23」のような題名をそのまま使うと、`/` がフォルダの区切りに
/// なって保存に失敗する。
String safeFileName(String title) {
  final cleaned = title
      .replaceAll(RegExp(r'[\\/:*?"<>|\x00-\x1F\x7F]'), '-')
      .trim()
      .replaceAll(RegExp(r'^\.+|[. ]+$'), '');
  // ファイル名の上限は255バイト。日本語は1文字3バイトなので短めに切る
  final out = StringBuffer();
  var size = 0;
  for (final r in cleaned.runes) {
    final ch = String.fromCharCode(r);
    size += utf8.encode(ch).length;
    if (size > 150) break;
    out.write(ch);
  }
  return out.isEmpty ? '文書' : out.toString();
}

/// 取り込みが済んだ一時コピーを消す。
/// アプリの一時フォルダの中だけを対象にし、利用者の元ファイルには触れない。
Future<void> deleteTempCopy(File file) async {
  try {
    final tmp = await getTemporaryDirectory();
    if (!p.isWithin(tmp.path, file.path)) return;
    if (await file.exists()) await file.delete();
    final parent = file.parent;
    if (p.isWithin(tmp.path, parent.path) && await parent.list().isEmpty) {
      await parent.delete();
    }
  } catch (_) {
    // 消せなくても取り込みは成功している。次の起動時の掃除に任せる
  }
}

/// 受け取り・共有・文字化で残った一時ファイルを片付ける（起動時）。
/// 使っている最中のものを消さないよう、1時間より古いものに限る。
Future<void> sweepTempFiles() async {
  const names = ['unlocked_', 'shared_', 'device_import_', 'ocr_', 'file_picker', 'share_plus'];
  try {
    final tmp = await getTemporaryDirectory();
    final limit = DateTime.now().subtract(const Duration(hours: 1));
    await for (final e in tmp.list()) {
      final name = p.basename(e.path);
      if (!names.any(name.startsWith)) continue;
      if ((await e.stat()).modified.isAfter(limit)) continue;
      await e.delete(recursive: true);
    }
  } catch (_) {
    // 片付けの失敗で起動を止めない
  }
}

/// ファイルを原子的に書き換える（v1.5.0）。
/// 一時ファイルへ書いてから rename するため、書き込みの途中で
/// プロセスが落ちても元のファイルは無傷のまま残る。
Future<void> writeFileAtomically(File file, List<int> bytes) async {
  final tmp = File('${file.path}.tmp');
  await tmp.writeAsBytes(bytes, flush: true);
  await tmp.rename(file.path);
}

class PdfDoc {
  PdfDoc({
    required this.id,
    required this.title,
    required this.fileName,
    this.pageCount = 0,
    this.lastPage = 0,
    this.lastOpenedAt = 0,
    this.favorite = false,
    this.folder = '',
    this.isSample = false,
    this.ocrDone = false,
    this.darkMode = false,
    this.verticalMode = false,
    this.viewMode = -1,
    this.spreadMode = false,
    this.fromScan = false,
    this.kind = 'pdf',
    this.bookmarks = const [],
    this.annotations = const [],
    this.lastJobNote,
    this.lastJobFailed = false,
    this.lastJobOutputs = const [],
    this.signedAt = 0,
    this.sharedAt = 0,
  });

  final String id;
  String title;
  final String fileName; // files/ 以下のファイル名
  int pageCount;
  int lastPage; // 0-based
  int lastOpenedAt; // epoch millis
  bool favorite;
  String folder;
  bool isSample;
  bool ocrDone;
  bool darkMode;
  bool verticalMode;
  // 表示モード（F06ほか）：0=ページめくり（横） 1=縦ページ送り 2=連続スクロール。
  // -1 は「未設定（verticalMode から決める）」で、実効値は effectiveViewMode。
  int viewMode;
  // 見開き2ページ表示（F03）
  bool spreadMode;
  // カメラスキャンで作った文書か（F42/F44：本棚で文字化への案内を出す）
  bool fromScan;
  // 文書の形式（v1.7.0）：'pdf' | 'docx' | 'pptx' | 'xlsx'。
  // Office 文書は簡易ビューアで開く。旧データ（項目なし）は 'pdf' として読む
  final String kind;
  List<int> bookmarks; // 0-based pages
  List<Annotation> annotations;
  // OCR・変換ジョブの直近の結果（UX-02：本棚の印と、開いた時の通知の受け皿。
  // 利用者が開いて見たら消す）
  String? lastJobNote;
  bool lastJobFailed;
  // 直近の変換ジョブが作った成果物ファイルのパス（UX-06：結果通知から「送る」を出す）
  List<String> lastJobOutputs;
  // 最後に署名した時と、署名した文書を最後に共有した時（epoch millis、0＝まだ）
  int signedAt;
  int sharedAt;

  /// 署名したが、まだ相手に返していない
  bool get awaitingReturn => signedAt > sharedAt;

  /// 署名した文書を共有した。送信まで終えたかは、共有先のアプリの中なので分からない
  bool get returned => signedAt > 0 && !awaitingReturn;

  double get progress =>
      pageCount <= 0 ? 0 : ((lastPage + 1) / pageCount).clamp(0.0, 1.0);

  /// Office 文書（簡易ビューアで開く）か
  bool get isOffice => kind != 'pdf';

  /// 形式の表示名（本棚・ビューア用）
  String get kindLabel => switch (kind) {
        'docx' => 'Word文書',
        'pptx' => 'PowerPoint文書',
        'xlsx' => 'Excel文書',
        _ => 'PDF',
      };

  /// 実効の表示モード。旧データ（viewMode 未設定）は verticalMode から決める。
  int get effectiveViewMode =>
      viewMode >= 0 ? viewMode : (verticalMode ? 1 : 0);

  set effectiveViewMode(int v) {
    viewMode = v;
    verticalMode = v == 1;
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'fileName': fileName,
        'pageCount': pageCount,
        'lastPage': lastPage,
        'lastOpenedAt': lastOpenedAt,
        'favorite': favorite,
        'folder': folder,
        'isSample': isSample,
        'ocrDone': ocrDone,
        'darkMode': darkMode,
        'verticalMode': verticalMode,
        'viewMode': viewMode,
        'spreadMode': spreadMode,
        'fromScan': fromScan,
        'kind': kind,
        'bookmarks': bookmarks,
        'annotations': annotations.map((a) => a.toJson()).toList(),
        'lastJobNote': lastJobNote,
        'lastJobFailed': lastJobFailed,
        'lastJobOutputs': lastJobOutputs,
        'signedAt': signedAt,
        'sharedAt': sharedAt,
      };

  factory PdfDoc.fromJson(Map<String, dynamic> j) => PdfDoc(
        id: j['id'] as String,
        title: j['title'] as String,
        fileName: j['fileName'] as String,
        pageCount: (j['pageCount'] as num?)?.toInt() ?? 0,
        lastPage: (j['lastPage'] as num?)?.toInt() ?? 0,
        lastOpenedAt: (j['lastOpenedAt'] as num?)?.toInt() ?? 0,
        favorite: j['favorite'] as bool? ?? false,
        folder: j['folder'] as String? ?? '',
        isSample: j['isSample'] as bool? ?? false,
        ocrDone: j['ocrDone'] as bool? ?? false,
        darkMode: j['darkMode'] as bool? ?? false,
        verticalMode: j['verticalMode'] as bool? ?? false,
        viewMode: (j['viewMode'] as num?)?.toInt() ?? -1,
        spreadMode: j['spreadMode'] as bool? ?? false,
        fromScan: j['fromScan'] as bool? ?? false,
        kind: j['kind'] as String? ?? 'pdf',
        bookmarks: (j['bookmarks'] as List?)
                ?.whereType<num>()
                .map((e) => e.toInt())
                .toList() ??
            [],
        annotations: (j['annotations'] as List?)
                ?.whereType<Map<String, dynamic>>()
                .map(Annotation.tryFromJson)
                .whereType<Annotation>()
                .toList() ??
            [],
        lastJobNote: j['lastJobNote'] as String?,
        lastJobFailed: j['lastJobFailed'] as bool? ?? false,
        lastJobOutputs: (j['lastJobOutputs'] as List?)
                ?.whereType<String>()
                .toList() ??
            [],
        signedAt: (j['signedAt'] as num?)?.toInt() ?? 0,
        sharedAt: (j['sharedAt'] as num?)?.toInt() ?? 0,
      );

  /// 防御的パース（v1.5.0）。必須項目（id/title/fileName）が欠けた文書は
  /// null を返し、呼び出し側でその1件だけスキップする。
  static PdfDoc? tryFromJson(Map<String, dynamic> j) {
    try {
      if (j['id'] is! String ||
          j['title'] is! String ||
          j['fileName'] is! String) {
        return null;
      }
      return PdfDoc.fromJson(j);
    } catch (_) {
      return null;
    }
  }

  /// ページ構成が変わった時に、ページ番号を持つ情報を付け替える。
  /// [toNew] は元の番号→新しい番号（消えたページは null）。
  void remapPages(int? Function(int old) toNew) {
    annotations = [
      for (final a in annotations)
        if (toNew(a.page) case final page?) a.withPage(page)
    ];
    bookmarks = {for (final b in bookmarks) ?toNew(b)}.toList()..sort();
    lastPage = toNew(lastPage) ?? lastPage;
  }

  PdfDoc copy() => PdfDoc.fromJson(toJson());
}

/// 端末内ライブラリ（JSON 1ファイル＋files/ ディレクトリ）
class LibraryStore extends ChangeNotifier {
  LibraryStore({Directory? baseDir}) : _baseDirOverride = baseDir;

  /// テスト用：baseDir を同期的に確定させる（実IOの load を待たない）
  LibraryStore.withBase(Directory dir)
      : _baseDirOverride = dir,
        _baseDir = dir,
        loaded = true;

  final Directory? _baseDirOverride;
  Directory? _baseDir;
  final List<PdfDoc> docs = [];
  bool loaded = false;

  Directory get baseDir => _baseDir!;
  Directory get filesDir => Directory(p.join(baseDir.path, 'files'));
  Directory get textsDir => Directory(p.join(baseDir.path, 'texts'));
  Directory get exportsDir => Directory(p.join(baseDir.path, 'exports'));
  Directory get signaturesDir => Directory(p.join(baseDir.path, 'signatures'));
  File get _indexFile => File(p.join(baseDir.path, 'library.json'));

  Future<Directory> _resolveBase() async {
    if (_baseDirOverride != null) return _baseDirOverride;
    final docs = await getApplicationDocumentsDirectory();
    return Directory(p.join(docs.path, 'pdf_no_kotae'));
  }

  File get _indexBackupFile => File('${_indexFile.path}.bak');

  Future<void> load() async {
    _baseDir = await _resolveBase();
    await filesDir.create(recursive: true);
    await textsDir.create(recursive: true);
    await exportsDir.create(recursive: true);
    await signaturesDir.create(recursive: true);
    // v1.5.0：正本が壊れていたらバックアップから復旧する。
    // 壊れた文書エントリは1件ずつスキップし、読める分は全部残す
    // （従来は例外ひとつで本棚ごと空になっていた）。
    final parsed = await _readIndex(_indexFile) ??
        await _readIndex(_indexBackupFile);
    docs
      ..clear()
      ..addAll(parsed ?? const []);
    loaded = true;
    notifyListeners();
    // 一覧を読めた時だけ片付ける（読めないまま消すと、復旧の余地を失う）
    if (parsed != null) await _sweepExports();
  }

  /// どの文書からもたどれない成果物を消す
  Future<void> _sweepExports() async {
    final ids = {for (final d in docs) d.id};
    final linked = {for (final d in docs) ...d.lastJobOutputs};
    try {
      await for (final e in exportsDir.list()) {
        final keep = e is Directory
            ? ids.contains(p.basename(e.path))
            : linked.contains(e.path);
        if (!keep) await e.delete(recursive: true);
      }
    } catch (_) {
      // 片付けの失敗で本棚を止めない
    }
  }

  /// 文書ごとの成果物の置き場。文書を消す時にまとめて消せる
  Future<File> exportFile(PdfDoc doc, String name) async {
    final dir = Directory(p.join(exportsDir.path, doc.id));
    await dir.create(recursive: true);
    return File(p.join(dir.path, name));
  }

  // 消した文書のID。裏で動いていた処理が、消した後に書き戻すのを防ぐ
  final Set<String> _removedIds = {};
  bool isRemoved(PdfDoc doc) => _removedIds.contains(doc.id);

  final Map<String, Future<void>> _fileChains = {};

  /// 文書ファイルを書き換える。同じ文書の書き換えは順番に行い、
  /// 後の処理は必ず前の結果を読む。[edit] が null を返すと書き換えない。
  Future<List<int>?> rewriteFile(PdfDoc doc,
      Future<List<int>?> Function(List<int> bytes) edit) {
    final previous = _fileChains[doc.id] ?? Future<void>.value();
    final run = previous.then((_) async {
      if (isRemoved(doc)) throw StateError('消された文書です');
      final file = File(filePathOf(doc));
      final out = await edit(await file.readAsBytes());
      if (out == null) return null;
      if (isRemoved(doc)) throw StateError('消された文書です');
      await writeFileAtomically(file, out);
      return out;
    });
    _fileChains[doc.id] = run.then((_) {}, onError: (_) {});
    return run;
  }

  Future<List<PdfDoc>?> _readIndex(File file) async {
    try {
      if (!await file.exists()) return null;
      final raw = jsonDecode(await file.readAsString());
      if (raw is! List) return null;
      return raw
          .whereType<Map<String, dynamic>>()
          .map(PdfDoc.tryFromJson)
          .whereType<PdfDoc>()
          .toList();
    } catch (_) {
      return null;
    }
  }

  // 保存の直列化（v1.5.0）：ページ送り等で save が重なっても、
  // 書き込み同士が競合してファイルを壊さないよう1本化する
  Future<void> _saveChain = Future.value();

  Future<void> save() {
    final run = _saveChain.then((_) => _saveNow());
    // 1回の失敗で以降の保存まで道連れにしない
    _saveChain = run.catchError((_) {});
    return run;
  }

  Future<void> _saveNow() async {
    final content =
        jsonEncode(docs.map((d) => d.toJson()).toList());
    // 旧正本をバックアップへ退避してから、原子的に差し替える
    if (await _indexFile.exists()) {
      try {
        await _indexFile.copy(_indexBackupFile.path);
      } catch (_) {
        // バックアップに失敗しても保存自体は続ける
      }
    }
    await writeFileAtomically(
        _indexFile, utf8.encode(content));
    notifyListeners();
  }

  String filePathOf(PdfDoc doc) => p.join(filesDir.path, doc.fileName);

  PdfDoc? byId(String id) {
    for (final d in docs) {
      if (d.id == id) return d;
    }
    return null;
  }

  /// 続きカードの対象：最後に開いた文書（サンプル単独の初回はサンプル）
  PdfDoc? get continueDoc {
    if (docs.isEmpty) return null;
    final sorted = [...docs]
      ..sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
    return sorted.first;
  }

  List<PdfDoc> get recentDocs {
    final sorted = [...docs]
      ..sort((a, b) => b.lastOpenedAt.compareTo(a.lastOpenedAt));
    return sorted;
  }

  Future<PdfDoc> importFile(File src,
      {String? title, bool isSample = false, bool fromScan = false}) async {
    final id = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final fileName = '$id.pdf';
    await src.copy(p.join(filesDir.path, fileName));
    final doc = PdfDoc(
      id: id,
      title: title ??
          p.basenameWithoutExtension(src.path).replaceAll('_', ' '),
      fileName: fileName,
      isSample: isSample,
      fromScan: fromScan,
      lastOpenedAt: isSample ? 1 : DateTime.now().millisecondsSinceEpoch,
    );
    docs.add(doc);
    await save();
    return doc;
  }

  /// Office 文書（docx/pptx/xlsx）を本棚へ取り込む（v1.7.0）。
  /// 元の形式のまま files/ に置き、簡易ビューアで開く。
  Future<PdfDoc> importOfficeFile(File src,
      {required String kind, String? title}) async {
    final id = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final fileName = '$id.$kind';
    await src.copy(p.join(filesDir.path, fileName));
    final doc = PdfDoc(
      id: id,
      title: title ??
          p.basenameWithoutExtension(src.path).replaceAll('_', ' '),
      fileName: fileName,
      kind: kind,
      lastOpenedAt: DateTime.now().millisecondsSinceEpoch,
    );
    docs.add(doc);
    await save();
    return doc;
  }

  Future<PdfDoc> registerBytes(List<int> bytes, String title) async {
    final id = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final fileName = '$id.pdf';
    await writeFileAtomically(File(p.join(filesDir.path, fileName)), bytes);
    final doc = PdfDoc(
      id: id,
      title: title,
      fileName: fileName,
      lastOpenedAt: DateTime.now().millisecondsSinceEpoch,
    );
    docs.add(doc);
    await save();
    return doc;
  }

  Future<void> remove(PdfDoc doc) async {
    _removedIds.add(doc.id);
    docs.removeWhere((d) => d.id == doc.id);
    await _fileChains.remove(doc.id);
    final f = File(filePathOf(doc));
    if (await f.exists()) await f.delete();
    final t = File(p.join(textsDir.path, '${doc.id}.json'));
    if (await t.exists()) await t.delete();
    await purgeExports(doc);
    // 直前に共有した写しが、共有機能の一時置き場に残っている
    try {
      final shared = Directory(
          p.join((await getTemporaryDirectory()).path, 'share_plus'));
      if (await shared.exists()) await shared.delete(recursive: true);
    } catch (_) {}
    await save();
    // 控えにも、消した文書の題名とメモが残っている
    try {
      await _indexFile.copy(_indexBackupFile.path);
    } catch (_) {}
  }

  /// 文書の成果物をすべて消す
  Future<void> purgeExports(PdfDoc doc) async {
    try {
      final dir = Directory(p.join(exportsDir.path, doc.id));
      if (await dir.exists()) await dir.delete(recursive: true);
      for (final path in doc.lastJobOutputs) {
        final f = File(path);
        if (await f.exists()) await f.delete();
      }
    } catch (_) {}
  }

  // ---- 保存した署名（F41：作った署名を残して再利用する） ----
  List<File> listSignatures() {
    if (!signaturesDir.existsSync()) return [];
    final files = signaturesDir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.png'))
        .toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return files;
  }

  Future<File> saveSignature(List<int> pngBytes) async {
    await signaturesDir.create(recursive: true);
    final id = DateTime.now().microsecondsSinceEpoch.toRadixString(36);
    final f = File(p.join(signaturesDir.path, 'sig_$id.png'));
    await f.writeAsBytes(pngBytes);
    return f;
  }

  Future<void> deleteSignature(File f) async {
    if (await f.exists()) await f.delete();
  }

  // ---- ページごとのテキスト（抽出 or OCR）キャッシュ ----
  File _textFile(String docId) => File(p.join(textsDir.path, '$docId.json'));

  Future<Map<int, String>> loadTexts(String docId) async {
    final f = _textFile(docId);
    if (!await f.exists()) return {};
    try {
      final raw = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      // 以前の版が、化けた文字をそのまま残していることがある
      return raw.map((k, v) => MapEntry(
          int.parse(k), looksGarbled(v as String) ? '' : v));
    } catch (_) {
      return {};
    }
  }

  Future<void> saveTexts(String docId, Map<int, String> texts) async {
    if (_removedIds.contains(docId)) return;
    await writeFileAtomically(
        _textFile(docId),
        utf8.encode(
            jsonEncode(texts.map((k, v) => MapEntry(k.toString(), v)))));
  }
}

/// テキスト検索（ページ単位・大文字小文字を区別しない）
class SearchHit {
  SearchHit(this.page, this.snippet);
  final int page; // 0-based
  final String snippet;
}

List<SearchHit> searchInTexts(Map<int, String> texts, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return [];
  final hits = <SearchHit>[];
  final pages = texts.keys.toList()..sort();
  for (final page in pages) {
    final text = texts[page]!;
    final lower = text.toLowerCase();
    var idx = lower.indexOf(q);
    while (idx >= 0) {
      final start = (idx - 20).clamp(0, text.length);
      final end = (idx + q.length + 30).clamp(0, text.length);
      hits.add(SearchHit(
          page, text.substring(start, end).replaceAll('\n', ' ')));
      idx = lower.indexOf(q, idx + q.length);
      if (hits.length > 200) return hits;
    }
  }
  return hits;
}
