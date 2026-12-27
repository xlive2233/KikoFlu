package com.meteor.kikoeruflutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.ArrayDeque
import java.util.Locale
import java.util.UUID

/// 字幕目录选择器（Android SAF）。
///
/// 性能改动：旧实现会把选中目录整棵树复制到 cache 目录，Dart 侧再二次复制进字幕库，
/// 造成双重复制。新实现只把整棵树下字幕文件的清单（URI、相对路径、显示名、大小、
/// 跳过/错误计数）返回给 Dart；物理文件仍按需由 Dart 经内容解析器读取。缓存目录仅用于
/// 承载 SAF 授权期间的临时本地路径，不再落地非字幕文件与整棵目录骨架。
class SubtitleDirectoryPicker(
    private val activity: Activity,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/subtitle_directory_picker"
        const val REQUEST_CODE = 0x5344
        private const val TEMP_DIRECTORY_PREFIX = "subtitle_import_"
    }

    private data class PendingRequest(
        val result: MethodChannel.Result,
        val allowedExtensions: Set<String>
    )

    private data class SubtitleEntry(
        val documentUri: Uri,
        val relativePath: String,
        val displayName: String,
        val fileSize: Long,
        val errorCount: Int
    )

    private data class TreeResult(
        val root: File,
        val selectedDirectory: File,
        val entries: List<SubtitleEntry>,
        val skippedCount: Int,
        val errorCount: Int
    )

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val temporaryRoots = mutableMapOf<String, File>()
    private var pendingRequest: PendingRequest? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickDirectory" -> pickDirectory(call, result)
            "releaseDirectory" -> releaseDirectory(call, result)
            else -> result.notImplemented()
        }
    }

    private fun pickDirectory(call: MethodCall, result: MethodChannel.Result) {
        if (pendingRequest != null) {
            result.error("already_active", "A subtitle directory import is already active.", null)
            return
        }

        val allowedExtensions = call.argument<List<String>>("allowedExtensions")
            ?.map { it.trim().lowercase(Locale.ROOT).removePrefix(".") }
            ?.filter { it.isNotEmpty() }
            ?.toSet()
            .orEmpty()
        if (allowedExtensions.isEmpty()) {
            result.error("invalid_arguments", "No subtitle extensions were provided.", null)
            return
        }

        pendingRequest = PendingRequest(result, allowedExtensions)
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            addFlags(Intent.FLAG_GRANT_PREFIX_URI_PERMISSION)
        }

        try {
            activity.startActivityForResult(intent, REQUEST_CODE)
        } catch (error: Exception) {
            pendingRequest = null
            result.error("picker_unavailable", error.message, null)
        }
    }

    fun handleActivityResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (requestCode != REQUEST_CODE) return false

        val request = pendingRequest ?: return true
        val treeUri = data?.data
        if (resultCode != Activity.RESULT_OK || treeUri == null) {
            pendingRequest = null
            request.result.success(null)
            return true
        }

        Thread({
            try {
                val treeResult = scanTree(treeUri, request.allowedExtensions)
                val token = UUID.randomUUID().toString()
                activity.runOnUiThread {
                    temporaryRoots[token] = treeResult.root
                    pendingRequest = null
                    request.result.success(
                        mapOf(
                            "path" to treeResult.selectedDirectory.path,
                            "token" to token,
                            "skippedCount" to treeResult.skippedCount,
                            "errorCount" to treeResult.errorCount,
                            // 旧版缓存目录下所选目录本身相对根目录为空；多级子目录选择
                            // 由应用内浏览对话框配合 Dart 侧 prefix 完成，原生不解析子路径。
                            "relativePrefix" to emptyList<String>()
                        )
                    )
                }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    pendingRequest = null
                    request.result.error("directory_read_failed", error.message, null)
                }
            }
        }, "subtitle-directory-scan").start()

        return true
    }

    private fun releaseDirectory(call: MethodCall, result: MethodChannel.Result) {
        val token = call.argument<String>("token")
        if (token.isNullOrEmpty()) {
            result.error("invalid_arguments", "A temporary directory token is required.", null)
            return
        }

        val root = temporaryRoots.remove(token)
        if (root == null) {
            result.success(null)
            return
        }

        Thread({
            try {
                root.deleteRecursively()
                activity.runOnUiThread { result.success(null) }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    result.error("cleanup_failed", error.message, null)
                }
            }
        }, "subtitle-directory-cleanup").start()
    }

    /// 只遍历 SAF 目录树并收集字幕文件清单；不再把整棵树复制到本地缓存。
    private fun scanTree(
        treeUri: Uri,
        allowedExtensions: Set<String>
    ): TreeResult {
        val tempRoot = File(activity.cacheDir, "$TEMP_DIRECTORY_PREFIX${UUID.randomUUID()}")
        if (!tempRoot.mkdirs()) {
            throw IOException("Unable to create the subtitle import cache directory.")
        }

        try {
            val rootDocumentId = DocumentsContract.getTreeDocumentId(treeUri)
            val rootDocumentUri =
                DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocumentId)
            val selectedName = queryDisplayName(rootDocumentUri)
                ?: rootDocumentId.substringAfterLast('/').substringAfterLast(':')
            val selectedDirectory = File(tempRoot, sanitizeName(selectedName))
            if (!selectedDirectory.mkdirs()) {
                throw IOException("Unable to create the selected subtitle directory cache.")
            }

            var skippedCount = 0
            var errorCount = 0
            val entries = mutableListOf<SubtitleEntry>()
            // 队列项：当前文档 URI、相对所选根目录的相对路径（目录层级，不含文件名）。
            val pendingDirectories = ArrayDeque<Pair<Uri, String>>()
            pendingDirectories.add(Pair(rootDocumentUri, ""))

            while (pendingDirectories.isNotEmpty()) {
                val (directoryUri, parentRelative) = pendingDirectories.removeFirst()
                val documentId = DocumentsContract.getDocumentId(directoryUri)
                val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                    directoryUri,
                    documentId
                )

                activity.contentResolver.query(
                    childrenUri,
                    arrayOf(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                        DocumentsContract.Document.COLUMN_MIME_TYPE,
                        DocumentsContract.Document.COLUMN_SIZE
                    ),
                    null,
                    null,
                    null
                )?.use { cursor ->
                    val idColumn = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_DOCUMENT_ID
                    )
                    val nameColumn = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_DISPLAY_NAME
                    )
                    val mimeTypeColumn = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_MIME_TYPE
                    )
                    val sizeColumn = cursor.getColumnIndexOrThrow(
                        DocumentsContract.Document.COLUMN_SIZE
                    )

                    while (cursor.moveToNext()) {
                        val childId = cursor.getString(idColumn)
                        val childName = cursor.getString(nameColumn) ?: childId.substringAfterLast('/')
                        val mimeType = cursor.getString(mimeTypeColumn)
                        val childUri = DocumentsContract.buildDocumentUriUsingTree(
                            directoryUri,
                            childId
                        )

                        if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                            val childRelative = if (parentRelative.isEmpty()) {
                                sanitizeName(childName)
                            } else {
                                "$parentRelative/${sanitizeName(childName)}"
                            }
                            pendingDirectories.add(Pair(childUri, childRelative))
                            continue
                        }

                        val extension = childName.substringAfterLast('.', "")
                            .lowercase(Locale.ROOT)
                        if (extension !in allowedExtensions) {
                            skippedCount++
                            continue
                        }

                        val relativePath = if (parentRelative.isEmpty()) {
                            sanitizeName(childName)
                        } else {
                            "$parentRelative/${sanitizeName(childName)}"
                        }
                        val size = if (sizeColumn >= 0) {
                            cursor.getLong(sizeColumn).coerceAtLeast(0)
                        } else {
                            0L
                        }
                        val parentDir = File(selectedDirectory, parentRelative)
                        if (!parentDir.exists() && !parentDir.mkdirs()) {
                            errorCount++
                            continue
                        }
                        val destination = availableDestination(parentDir, childName, childId)
                        try {
                            val input = activity.contentResolver.openInputStream(childUri)
                                ?: throw IOException("Unable to open: $childName")
                            input.use { source ->
                                destination.outputStream().use { target ->
                                    source.copyTo(target)
                                }
                            }
                        } catch (error: Exception) {
                            destination.delete()
                            errorCount++
                            continue
                        }
                        entries.add(
                            SubtitleEntry(
                                documentUri = childUri,
                                relativePath = relativePath,
                                displayName = childName,
                                fileSize = size,
                                errorCount = 0
                            )
                        )
                    }
                } ?: throw IOException("Unable to read the selected directory.")
            }

            return TreeResult(
                root = tempRoot,
                selectedDirectory = selectedDirectory,
                entries = entries,
                skippedCount = skippedCount,
                errorCount = errorCount
            )
        } catch (error: Exception) {
            tempRoot.deleteRecursively()
            throw error
        }
    }

    private fun queryDisplayName(uri: Uri): String? {
        return try {
            activity.contentResolver.query(
                uri,
                arrayOf(DocumentsContract.Document.COLUMN_DISPLAY_NAME),
                null,
                null,
                null
            )?.use { cursor ->
                if (!cursor.moveToFirst()) return@use null
                val column = cursor.getColumnIndex(
                    DocumentsContract.Document.COLUMN_DISPLAY_NAME
                )
                if (column < 0) null else cursor.getString(column)
            }
        } catch (error: Exception) {
            null
        }
    }

    private fun sanitizeName(name: String): String {
        // SAF 清单路径只参与 Dart 侧相对层级解析；物理名称规范化由 Dart 存储策略完成。
        val sanitized = name.map { character ->
            if (character == '/' || character == '\u0000') {
                "%%%04x".format(character.code)
            } else {
                character.toString()
            }
        }.joinToString("")
        if (sanitized.isEmpty() || sanitized == "." || sanitized == "..") {
            return "selected_folder~${stableNameSuffix(name)}"
        }
        if (sanitized.toByteArray(Charsets.UTF_8).size <= 240) return sanitized
        val extension = sanitized.substringAfterLast('.', "").take(16)
        val prefix = StringBuilder()
        var bytes = 0
        var index = 0
        while (index < sanitized.length) {
            val codePoint = Character.codePointAt(sanitized, index)
            index += Character.charCount(codePoint)
            val next = String(Character.toChars(codePoint))
            bytes += next.toByteArray(Charsets.UTF_8).size
            if (bytes > 180) break
            prefix.append(next)
        }
        return "$prefix~${stableNameSuffix(name)}${if (extension.isEmpty()) "" else ".$extension"}"
    }

    private fun availableDestination(parent: File, name: String, identity: String): File {
        val safe = sanitizeName(name)
        var candidate = File(parent, safe)
        var counter = 0
        while (candidate.exists()) {
            counter++
            val extension = safe.substringAfterLast(".", "")
            val stem = if (extension.isEmpty()) safe else safe.dropLast(extension.length + 1)
            candidate = File(parent, sanitizeName("$stem~${stableNameSuffix(identity)}-$counter" +
                if (extension.isEmpty()) "" else ".$extension"))
        }
        return candidate
    }

    private fun stableNameSuffix(value: String): String = java.security.MessageDigest
        .getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        .take(6).joinToString("") { "%02x".format(it) }

    fun dispose() {
        channel.setMethodCallHandler(null)
        pendingRequest = null
    }
}
