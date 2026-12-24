import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:google_mlkit_document_scanner/google_mlkit_document_scanner.dart';
import 'package:google_mlkit_text_recognition/google_mlkit_text_recognition.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:pdfx/pdfx.dart';
import 'package:share_plus/share_plus.dart';

import 'core.dart';
import 'pdf_ops.dart';

/// 利用者向けの短いエラー文（C-5）。
/// 例外オブジェクトの生文（英語・コード）は利用者に出さない。
/// [what] は「送れませんでした」のように、起きたことをそのまま書く。
String friendlyErrorMessage(String what) => '$what。もう一度試してください。';

/// 文書を共有する。共有先を選んだ時だけ true（選ばずに閉じたら false）。
/// 署名した文書なら、返した日も残す
Future<bool> shareDocFile(LibraryStore store, PdfDoc doc, File file) async {
  final result =
      await Share.shareXFiles([XFile(file.path)], subject: doc.title);
  if (result.status != ShareResultStatus.success) return false;
  if (doc.signedAt > 0) {
    doc.sharedAt = DateTime.now().millisecondsSinceEpoch;
    try {
      await store.save();
    } catch (_) {
      // 共有はできている。記録が残せないことを、送れなかったとは伝えない
    }
  }
  return true;
}

/// バイト数を人が読める形にする（例：3.2MB）
String formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

/// 描画済みページ画像：(PNGバイト列, 縦横比)
typedef PageImage = (Uint8List?, double);

/// ページ画像の先読みキャッシュ（A-4）。
/// 表示中ページの前後を先に描いておき、ページ送りで
/// 読み込み表示が出ないようにする。保持は最大 [maxEntries] 件で、
/// 古いものから捨てる（LRU）。
class PageImageCache {
  PageImageCache({this.maxEntries = 12, this.maxBytes = 48 * 1024 * 1024});

  final int maxEntries;
  // v1.5.0：件数だけでなく合計バイト数でも上限をかける。
  // 大きな判型のページ画像は1枚で数MBになるため、件数だけでは
  // メモリを圧迫しうる。
  final int maxBytes;
  final Map<String, Future<PageImage>> _entries = {};
  final Map<String, int> _sizes = {};
  int _totalBytes = 0;

  Future<PageImage> get(String key, Future<PageImage> Function() render) {
    final hit = _entries.remove(key);
    if (hit != null) {
      _entries[key] = hit; // 最近使ったものを末尾へ（LRU）
      return hit;
    }
    final future = render();
    _entries[key] = future;
    // v1.5.0：失敗した描画はキャッシュに残さない（残すと、そのページは
    // 再表示しても同じ失敗が返り続ける）。サイズもここで数える。
    future.then((image) {
      if (!_entries.containsKey(key)) return; // 既に追い出された
      final size = image.$1?.length ?? 0;
      _sizes[key] = size;
      _totalBytes += size;
      _evict();
    }, onError: (_) {
      if (identical(_entries[key], future)) {
        _entries.remove(key);
      }
    });
    _evict();
    return future;
  }

  void _evict() {
    // 最も新しい1件は常に残す（表示中ページの再描画を防ぐ）
    while ((_entries.length > maxEntries || _totalBytes > maxBytes) &&
        _entries.length > 1) {
      final oldest = _entries.keys.first;
      _entries.remove(oldest);
      final size = _sizes.remove(oldest);
      if (size != null) _totalBytes -= size;
    }
  }

  /// 先読みだけする（結果はキャッシュに残り、表示時は即返る）
  void prefetch(String key, Future<PageImage> Function() render) {
    if (_entries.containsKey(key)) return;
    // 先読みの失敗は表示側の再試行に任せるので、ここでは飲み込む
    get(key, render).then((_) {}, onError: (_) {});
  }

  void clear() {
    _entries.clear();
    _sizes.clear();
    _totalBytes = 0;
  }
  int get length => _entries.length;
  bool contains(String key) => _entries.containsKey(key);
}

enum JobKind { ocr, toText, toImages, toWord, compress }

class Job {
  Job(this.id, this.docId, this.kind, this.label);
  final String id;
  final String docId;
  final JobKind kind;
  final String label;
  double progress = 0;
  bool running = true;
  bool failed = false;
  String? resultNote;
}

/// OCR・変換のバックグラウンド実行と進み具合（読書中は細い帯だけ出す）
class JobManager extends ChangeNotifier {
  final List<Job> jobs = [];

  Job? jobForDoc(String docId) {
    for (final j in jobs) {
      if (j.docId == docId && j.running) return j;
    }
    return null;
  }

  Job start(String docId, JobKind kind, String label) {
    final job = Job(
        DateTime.now().microsecondsSinceEpoch.toRadixString(36),
        docId,
        kind,
        label);
    jobs.add(job);
    notifyListeners();
    return job;
  }

  void update(Job job, double progress) {
    job.progress = progress;
    notifyListeners();
  }

  void finish(Job job, {bool failed = false, String? note}) {
    job.running = false;
    job.failed = failed;
    job.resultNote = note;
    job.progress = 1;
    notifyListeners();
    Future.delayed(const Duration(seconds: 6), () {
      // v1.5.0：破棄後に notifyListeners を呼ばないためのガード
      if (_disposed) return;
      jobs.remove(job);
      notifyListeners();
    });
  }

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// 描画用にPDFを開く。
/// Android の描画部品はパスワードを受け取っても使わず、付いた文書は必ず
/// 失敗する。解除した一時ファイルを開き、開いた直後に消す
/// （Android では、開いている間は消した後も読める）。
Future<PdfDocument> openPdfForRender(String path, {String? password}) async {
  if (!Platform.isAndroid || password == null || password.isEmpty) {
    return PdfDocument.openFile(path, password: password);
  }
  return withUnlockedCopy(path, password, (f) => PdfDocument.openFile(f.path));
}

/// パスワードを外した一時コピーを [use] に渡し、終わったら必ず消す。
Future<T> withUnlockedCopy<T>(
    String path, String password, Future<T> Function(File file) use) async {
  final plain = await PdfOps.removePasswordIsolated(
      await File(path).readAsBytes(),
      password: password);
  final tmp = File(p.join((await getTemporaryDirectory()).path,
      'unlocked_${DateTime.now().microsecondsSinceEpoch}.pdf'));
  try {
    await tmp.writeAsBytes(plain, flush: true);
    return await use(tmp);
  } finally {
    if (await tmp.exists()) await tmp.delete();
  }
}

/// pdfx でページを PNG にレンダリングする
class PageRenderer {
  static Future<Uint8List?> renderPagePng(
      String path, int pageNumber, // 1-based
      {String? password, double scale = 2.0}) async {
    final doc = await openPdfForRender(path, password: password);
    try {
      return await _renderFromDoc(doc, pageNumber, scale);
    } finally {
      await doc.close();
    }
  }

  static Future<Uint8List?> _renderFromDoc(
      PdfDocument doc, int pageNumber, double scale,
      {int? jpegQuality}) async {
    if (pageNumber < 1 || pageNumber > doc.pagesCount) return null;
    final page = await doc.getPage(pageNumber);
    try {
      final image = await page.render(
        width: page.width * scale,
        height: page.height * scale,
        format: jpegQuality == null
            ? PdfPageImageFormat.png
            : PdfPageImageFormat.jpeg,
        quality: jpegQuality ?? 100,
        // 既定は透明。黒い背景のアプリで開くと文字が読めなくなる
        backgroundColor: '#FFFFFF',
      );
      return image?.bytes;
    } finally {
      await page.close();
    }
  }

  /// 文書を1回だけ開いて、ページを順に描く（v1.5.0の最適化）。
  /// 従来はページごとに文書を開閉していたため、OCR・画像変換・圧縮など
  /// 全ページを描く処理でページ数分の開閉コストがかかっていた。
  /// 各ページの結果は [onPage] に（1-based ページ番号, 画像）で渡す。
  /// 画像は PNG。[jpegQuality] を渡すと JPEG になる。
  /// 文書のページ数を返す。
  static Future<int> renderAllPages(
    String path, {
    String? password,
    double scale = 2.0,
    int? jpegQuality,
    required Future<void> Function(int pageNumber, Uint8List? png) onPage,
  }) async {
    final doc = await openPdfForRender(path, password: password);
    try {
      for (var i = 1; i <= doc.pagesCount; i++) {
        final png =
            await _renderFromDoc(doc, i, scale, jpegQuality: jpegQuality);
        await onPage(i, png);
      }
      return doc.pagesCount;
    } finally {
      await doc.close();
    }
  }
}

/// カメラスキャン（F42：ML Kit Document Scanner・端末内処理）
/// 紙を撮ると台形補正済みのPDFが返る。戻り値はPDFファイル（キャンセル時は null）。
class ScanService {
  static Future<File?> scanToPdfFile() async {
    final scanner = DocumentScanner(
      options: DocumentScannerOptions(
        documentFormats: const {DocumentFormat.pdf},
        pageLimit: 20,
        mode: ScannerMode.full,
        isGalleryImport: true,
      ),
    );
    try {
      final result = await scanner.scanDocument();
      final uri = result.pdf?.uri;
      if (uri == null || uri.isEmpty) return null;
      final f = File(uri);
      return await f.exists() ? f : null;
    } finally {
      await scanner.close();
    }
  }
}

/// 端末内PDFの自動検出（F13）。
/// Android の制限上、全ストレージの走査はできないため、利用者が一度だけ
/// フォルダ（例：ダウンロード）を選ぶと、その中を再帰的に探す方式。
/// ネイティブ側（MainActivity）が DocumentsContract で列挙する。
class DevicePdf {
  const DevicePdf({
    required this.name,
    required this.uri,
    required this.size,
    required this.modified,
  });

  final String name;
  final String uri;
  final int size;
  final int modified; // epoch millis
}

/// 画面の端から始まる「戻る」の操作を、指定した範囲だけ止める。
class SystemGestures {
  static const _channel = MethodChannel('pdf_no_kotae/gestures');

  static void keep(Rect area, double pixelRatio) => _send([
        (area.left * pixelRatio).round(),
        (area.top * pixelRatio).round(),
        (area.right * pixelRatio).round(),
        (area.bottom * pixelRatio).round(),
      ]);

  static void release() => _send(null);

  static void _send(List<int>? area) =>
      _channel.invokeMethod('exclude', area).catchError((_) => null);
}

class DeviceScanService {
  static const _channel = MethodChannel('pdf_no_kotae/device_scan');

  /// フォルダ選択ダイアログを出す。許可されたら true。
  static Future<bool> pickFolder() async {
    try {
      return await _channel.invokeMethod<bool>('pickFolder') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// 許可済みフォルダの表示名（未許可なら null）
  static Future<String?> folderName() async {
    try {
      return await _channel.invokeMethod<String>('getFolderName');
    } catch (_) {
      return null;
    }
  }

  static Future<List<DevicePdf>> listPdfs() async {
    try {
      final raw =
          await _channel.invokeListMethod<Map<dynamic, dynamic>>('listPdfs');
      if (raw == null) return [];
      return raw
          .map((m) => DevicePdf(
                name: m['name'] as String? ?? 'PDF',
                uri: m['uri'] as String? ?? '',
                size: (m['size'] as num?)?.toInt() ?? 0,
                modified: (m['modified'] as num?)?.toInt() ?? 0,
              ))
          .where((d) => d.uri.isNotEmpty)
          .toList();
    } catch (_) {
      return [];
    }
  }

  /// 選んだ文書をアプリのキャッシュへ複写し、そのパスを返す
  static Future<String?> importDocument(String uri) async {
    try {
      return await _channel
          .invokeMethod<String>('importDocument', {'uri': uri});
    } catch (_) {
      return null;
    }
  }
}

/// 一括変換の形式（F38）
enum BatchFormat { text, word, images }

/// 複数文書の一括変換（F38）。1件分の変換を行い、結果メモと成果物を返す。
/// 結果は呼び出し側が PdfDoc.lastJobNote / lastJobOutputs に残す（UX-02/06と同じ受け皿）。
class BatchConvert {
  static Future<({String note, List<String> outputs, bool failed})> convertOne(
    LibraryStore store,
    PdfDoc doc,
    BatchFormat format, {
    String? password,
  }) async {
    final path = store.filePathOf(doc);
    try {
      final bytes = await File(path).readAsBytes();
      if (format == BatchFormat.images) {
        final outputs = <String>[];
        await PageRenderer.renderAllPages(path,
            password: password, scale: 2.0, onPage: (pageNumber, png) async {
          if (png != null) {
            final f = await store.exportFile(
                doc, '${safeFileName(doc.title)}_$pageNumber.png');
            await f.writeAsBytes(png);
            outputs.add(f.path);
          }
        });
        return (
          note: '一括変換が終わりました：画像を作りました',
          outputs: outputs,
          failed: false
        );
      }
      var texts = await store.loadTexts(doc.id);
      if (texts.isEmpty) {
        texts = await PdfOps.extractTextsIsolated(bytes, password: password);
        if (texts.isNotEmpty) await store.saveTexts(doc.id, texts);
      }
      final hasText = texts.values.any((t) => t.trim().isNotEmpty);
      if (!hasText) {
        return (
          note: '一括変換できませんでした：文字が入っていないPDFです。'
              '先に文字化（OCR）をすると変換できます。',
          outputs: <String>[],
          failed: true
        );
      }
      if (format == BatchFormat.text) {
        final pages = texts.keys.toList()..sort();
        final text = pages.map((i) => texts[i] ?? '').join('\n\n');
        final f = await store.exportFile(doc, '${safeFileName(doc.title)}.txt');
        await f.writeAsString(text);
        return (
          note: '一括変換が終わりました：テキストファイルを作りました',
          outputs: [f.path],
          failed: false
        );
      }
      final docx = DocxBuilder.build(texts);
      final f = await store.exportFile(doc, '${safeFileName(doc.title)}.docx');
      await f.writeAsBytes(docx);
      return (
        note: '一括変換が終わりました：Wordファイルを作りました',
        outputs: [f.path],
        failed: false
      );
    } catch (_) {
      return (
        note: '一括変換できませんでした。パスワード付きのPDFは、開いてから試してください。',
        outputs: <String>[],
        failed: true
      );
    }
  }
}

/// 端末上 OCR（ML Kit・クラウド送信なし）
class OcrService {
  static Future<Map<int, String>> recognizeAll(
    String pdfPath, {
    String? password,
    required int pageCount,
    required void Function(double) onProgress,
  }) async {
    final recognizer =
        TextRecognizer(script: TextRecognitionScript.japanese);
    final tmp = await getTemporaryDirectory();
    final result = <int, String>{};
    final created = <File>[];
    try {
      // v1.5.0：文書は1回だけ開いて全ページを描く（従来はページごとに開閉）
      await PageRenderer.renderAllPages(pdfPath,
          password: password, scale: 2.0, onPage: (pageNumber, png) async {
        final i = pageNumber - 1;
        if (png == null) {
          result[i] = '';
        } else {
          final f = File(p.join(tmp.path, 'ocr_${i}_$pid.png'));
          created.add(f);
          await f.writeAsBytes(png);
          final input = InputImage.fromFilePath(f.path);
          final recognized = await recognizer.processImage(input);
          result[i] = recognized.text;
          await f.delete().catchError((_) => f);
        }
        if (pageCount > 0) onProgress(pageNumber / pageCount);
      });
    } finally {
      await recognizer.close();
      // 途中で失敗した時に残った一時ファイルを掃除する
      for (final f in created) {
        try {
          if (await f.exists()) await f.delete();
        } catch (_) {}
      }
    }
    return result;
  }
}
