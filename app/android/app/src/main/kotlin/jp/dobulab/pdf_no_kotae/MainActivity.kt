package jp.dobulab.pdf_no_kotae

import android.app.Activity
import android.content.Intent
import android.graphics.Rect
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream

class MainActivity : FlutterActivity() {
    private var initialIntent: Intent? = null
    private var intentChannel: MethodChannel? = null
    private var pickFolderResult: MethodChannel.Result? = null
    private val mainHandler = Handler(Looper.getMainLooper())

    companion object {
        private const val REQ_PICK_FOLDER = 4711
        private const val PREFS_DEVICE_SCAN = "device_scan"
        private const val KEY_TREE_URI = "tree_uri"
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // 画面の作り直しや「最近のアプリ」からの復帰では、前と同じ共有が
        // もう一度届く。取り込み済みなので受け取らない
        val fromHistory =
            intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY != 0
        if (savedInstanceState == null && !fromHistory) initialIntent = intent
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // R-06（v1.6.0）：アプリ実行中に共有された PDF も取り込む。
        // Dart 側の準備前に届いた分は、チャンネルが溜めておいてくれる
        val uri = sharedUri(intent) ?: return
        copyShared(uri, intent.type) { path ->
            if (path != null) {
                intentChannel?.invokeMethod("onSharedFile", path)
            } else {
                intentChannel?.invokeMethod("onSharedFailed", null)
            }
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        intentChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pdf_no_kotae/intent")
        intentChannel?.setMethodCallHandler { call, result ->
                if (call.method == "getInitialSharedFile") {
                    val first = initialIntent
                    initialIntent = null
                    val uri = first?.let { sharedUri(it) }
                    if (uri == null) {
                        result.success(null)
                    } else {
                        copyShared(uri, first.type) { path ->
                            result.success(path)
                            if (path == null) {
                                intentChannel?.invokeMethod("onSharedFailed", null)
                            }
                        }
                    }
                } else {
                    result.notImplemented()
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pdf_no_kotae/gestures")
            .setMethodCallHandler { call, result ->
                val area = call.arguments as? List<*>
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val edges = area?.mapNotNull { (it as? Number)?.toInt() }
                    window.decorView.systemGestureExclusionRects =
                        if (edges?.size == 4) {
                            listOf(Rect(edges[0], edges[1], edges[2], edges[3]))
                        } else {
                            emptyList()
                        }
                }
                result.success(null)
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pdf_no_kotae/device_scan")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickFolder" -> pickFolder(result)
                    "getFolderName" -> result.success(savedFolderName())
                    "listPdfs" -> listPdfs(result)
                    "importDocument" -> {
                        val uri = call.argument<String>("uri")
                        if (uri == null) {
                            result.success(null)
                        } else {
                            importDocument(uri, result)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    // ---------- 端末内PDFの自動検出（F13） ----------
    // 全ストレージ走査は Android の制限でできないため、利用者が選んだ
    // フォルダへの永続許可（SAF）を使い、その中だけを再帰的に探す。

    private fun prefs() = getSharedPreferences(PREFS_DEVICE_SCAN, MODE_PRIVATE)

    private fun savedTreeUri(): Uri? {
        val s = prefs().getString(KEY_TREE_URI, null) ?: return null
        return try {
            Uri.parse(s)
        } catch (e: Exception) {
            null
        }
    }

    private fun pickFolder(result: MethodChannel.Result) {
        if (pickFolderResult != null) {
            result.success(false)
            return
        }
        pickFolderResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PREFIX_URI_PERMISSION
            )
        }
        startActivityForResult(intent, REQ_PICK_FOLDER)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_FOLDER) return
        val result = pickFolderResult
        pickFolderResult = null
        val uri = data?.data
        if (resultCode == Activity.RESULT_OK && uri != null) {
            try {
                contentResolver.takePersistableUriPermission(
                    uri, Intent.FLAG_GRANT_READ_URI_PERMISSION
                )
                prefs().edit().putString(KEY_TREE_URI, uri.toString()).apply()
                result?.success(true)
            } catch (e: Exception) {
                result?.success(false)
            }
        } else {
            result?.success(false)
        }
    }

    private fun savedFolderName(): String? {
        val treeUri = savedTreeUri() ?: return null
        return try {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, docId)
            contentResolver.query(
                docUri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null, null, null
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            } ?: docId
        } catch (e: Exception) {
            null
        }
    }

    private fun listPdfs(result: MethodChannel.Result) {
        val treeUri = savedTreeUri()
        if (treeUri == null) {
            result.success(emptyList<Map<String, Any?>>())
            return
        }
        Thread {
            val found = try {
                collectPdfs(treeUri, DocumentsContract.getTreeDocumentId(treeUri))
            } catch (e: Exception) {
                emptyList()
            }
            mainHandler.post { result.success(found) }
        }.start()
    }

    private fun collectPdfs(treeUri: Uri, rootDocId: String): List<Map<String, Any?>> {
        val out = mutableListOf<Map<String, Any?>>()
        val queue = ArrayDeque<Pair<String, Int>>()
        queue.add(rootDocId to 0)
        while (queue.isNotEmpty() && out.size < 1000) {
            val (parentId, depth) = queue.removeFirst()
            val childrenUri =
                DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentId)
            try {
                contentResolver.query(
                    childrenUri,
                    arrayOf(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        DocumentsContract.Document.COLUMN_MIME_TYPE,
                        DocumentsContract.Document.COLUMN_SIZE,
                        DocumentsContract.Document.COLUMN_LAST_MODIFIED
                    ),
                    null, null, null
                )?.use { cursor ->
                    while (cursor.moveToNext()) {
                        val docId = cursor.getString(0) ?: continue
                        val name = cursor.getString(1) ?: continue
                        val mime = cursor.getString(2)
                        val size = if (cursor.isNull(3)) 0L else cursor.getLong(3)
                        val modified = if (cursor.isNull(4)) 0L else cursor.getLong(4)
                        if (mime == DocumentsContract.Document.MIME_TYPE_DIR) {
                            if (depth < 5) queue.add(docId to depth + 1)
                        } else if (mime == "application/pdf" ||
                            name.lowercase().endsWith(".pdf")
                        ) {
                            val docUri = DocumentsContract
                                .buildDocumentUriUsingTree(treeUri, docId)
                            out.add(
                                mapOf(
                                    "name" to name,
                                    "uri" to docUri.toString(),
                                    "size" to size,
                                    "modified" to modified
                                )
                            )
                            if (out.size >= 1000) break
                        }
                    }
                }
            } catch (e: Exception) {
                // 読めないフォルダは飛ばす
            }
        }
        return out
    }

    private fun importDocument(uriString: String, result: MethodChannel.Result) {
        Thread {
            val path = try {
                val uri = Uri.parse(uriString)
                val dest = File(cacheDir, "device_import_${System.currentTimeMillis()}.pdf")
                if (copyTo(uri, dest)) dest.absolutePath else null
            } catch (e: Exception) {
                null
            }
            mainHandler.post { result.success(path) }
        }.start()
    }

    private fun sharedUri(intent: Intent): Uri? = when (intent.action) {
        Intent.ACTION_VIEW -> intent.data
        Intent.ACTION_SEND -> intent.getParcelableExtra(Intent.EXTRA_STREAM)
        else -> null
    }

    /// 中身を写す。読めなかった時は、書きかけを残さず false を返す
    private fun copyTo(uri: Uri, dest: File): Boolean = try {
        val input = contentResolver.openInputStream(uri)
        input?.use { i -> FileOutputStream(dest).use { out -> i.copyTo(out) } }
        input != null
    } catch (e: Exception) {
        dest.delete()
        false
    }

    /// 共有されたファイルを、元のファイル名のまま一時置き場へ写す。
    /// 大きいファイルで画面が固まらないよう、裏で行う。
    private fun copyShared(uri: Uri, mime: String?, done: (String?) -> Unit) {
        Thread {
            val path = try {
                // 他のアプリから、このアプリ自身のファイルを指させない
                val own = uri.scheme == "file" &&
                    File(uri.path ?: "").canonicalPath.startsWith(dataDir.canonicalPath)
                val dir = File(cacheDir, "shared_${System.currentTimeMillis()}")
                if (own || !dir.mkdirs()) {
                    null
                } else {
                    val dest = File(dir, sharedFileName(uri, mime))
                    if (copyTo(uri, dest)) {
                        dest.absolutePath
                    } else {
                        dir.delete()
                        null
                    }
                }
            } catch (e: Exception) {
                null
            }
            mainHandler.post { done(path) }
        }.start()
    }

    /// 一時コピーの名前。本棚の題名になるので、元の名前を使う
    private fun sharedFileName(uri: Uri, mime: String?): String {
        val name = displayName(uri) ?: "受け取った文書"
        val ext = sharedExtension(name, mime)
        val base = if (name.substringAfterLast('.', "").lowercase() == ext) {
            name.substringBeforeLast('.')
        } else {
            name
        }
        val safe = base.replace(Regex("[\\\\/:*?\"<>|\\p{Cntrl}]"), "-")
            .trim().trimStart('.').take(60)
        return "${safe.ifEmpty { "受け取った文書" }}.$ext"
    }

    private fun displayName(uri: Uri): String? {
        if (uri.scheme == "file") return uri.lastPathSegment
        return try {
            contentResolver.query(
                uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                null, null, null
            )?.use { cursor ->
                if (cursor.moveToFirst()) cursor.getString(0) else null
            }
        } catch (e: Exception) {
            null
        }
    }

    /// 共有されたファイルの拡張子を決める（表示名 → MIME の順に判定し、
    /// 分からなければ従来どおり pdf とみなす）
    private fun sharedExtension(name: String, mime: String?): String {
        val known = setOf("pdf", "docx", "pptx", "xlsx", "doc", "ppt", "xls")
        val ext = name.substringAfterLast('.', "").lowercase()
        if (ext in known) return ext
        return when (mime) {
            "application/vnd.openxmlformats-officedocument.wordprocessingml.document" -> "docx"
            "application/vnd.openxmlformats-officedocument.presentationml.presentation" -> "pptx"
            "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet" -> "xlsx"
            "application/msword" -> "doc"
            "application/vnd.ms-powerpoint" -> "ppt"
            "application/vnd.ms-excel" -> "xls"
            else -> "pdf"
        }
    }
}
