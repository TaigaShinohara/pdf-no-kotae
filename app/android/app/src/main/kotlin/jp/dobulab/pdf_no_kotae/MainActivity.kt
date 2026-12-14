package jp.dobulab.pdf_no_kotae

import android.app.Activity
import android.content.Intent
import android.net.Uri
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
    private var initialSharedPath: String? = null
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
        initialSharedPath = extractPdfPath(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        // R-06（v1.6.0）：アプリ実行中に共有された PDF も取り込めるように、
        // 起動時用の置き場に残すだけでなく、Dart 側へ即座に知らせる。
        // チャンネル未接続（エンジン準備前）の時だけ従来どおり置き場に残し、
        // 起動時の getInitialSharedFile で回収される。
        val path = extractPdfPath(intent) ?: return
        val channel = intentChannel
        if (channel != null) {
            initialSharedPath = null
            channel.invokeMethod("onSharedFile", path)
        } else {
            initialSharedPath = path
        }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        intentChannel =
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "pdf_no_kotae/intent")
        intentChannel?.setMethodCallHandler { call, result ->
                if (call.method == "getInitialSharedFile") {
                    val p = initialSharedPath
                    initialSharedPath = null
                    result.success(p)
                } else {
                    result.notImplemented()
                }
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
                contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(dest).use { out -> input.copyTo(out) }
                }
                dest.absolutePath
            } catch (e: Exception) {
                null
            }
            mainHandler.post { result.success(path) }
        }.start()
    }

    private fun extractPdfPath(intent: Intent?): String? {
        if (intent == null) return null
        val uri: Uri? = when (intent.action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> intent.getParcelableExtra(Intent.EXTRA_STREAM)
            else -> null
        }
        if (uri == null) return null
        return try {
            if (uri.scheme == "file") {
                uri.path
            } else {
                // v1.7.0：Office 文書も受け取るため、コピー先の拡張子は
                // 元ファイル名（無ければ MIME タイプ）から決める
                val dest = File(
                    cacheDir,
                    "shared_${System.currentTimeMillis()}.${sharedExtension(uri, intent.type)}"
                )
                contentResolver.openInputStream(uri)?.use { input ->
                    FileOutputStream(dest).use { out -> input.copyTo(out) }
                }
                dest.absolutePath
            }
        } catch (e: Exception) {
            null
        }
    }

    /// 共有されたファイルの拡張子を決める（表示名 → MIME の順に判定し、
    /// 分からなければ従来どおり pdf とみなす）
    private fun sharedExtension(uri: Uri, mime: String?): String {
        val known = setOf("pdf", "docx", "pptx", "xlsx", "doc", "ppt", "xls")
        try {
            contentResolver.query(
                uri, arrayOf(android.provider.OpenableColumns.DISPLAY_NAME),
                null, null, null
            )?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val name = cursor.getString(0) ?: ""
                    val ext = name.substringAfterLast('.', "").lowercase()
                    if (ext in known) return ext
                }
            }
        } catch (e: Exception) {
            // 表示名が取れなくても MIME で判定する
        }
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
