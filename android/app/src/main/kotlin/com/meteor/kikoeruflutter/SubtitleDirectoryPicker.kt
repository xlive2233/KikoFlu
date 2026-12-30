package com.meteor.kikoeruflutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.ArrayDeque
import java.util.Locale
import java.util.UUID
import org.json.JSONObject

class SubtitleDirectoryPicker(
    private val activity: Activity,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/subtitle_directory_picker"
        const val REQUEST_CODE = 0x5344
        private const val TEMP_DIRECTORY_PREFIX = "subtitle_import_"
        private const val MAX_SUBTITLE_ENTRY_BYTES = 64L * 1024L * 1024L
        private const val MAX_ARCHIVE_ENTRY_BYTES = 2L * 1024L * 1024L * 1024L
        private const val COPY_BUFFER_BYTES = 32 * 1024
    }

    private data class PendingRequest(
        val result: MethodChannel.Result,
        val allowedExtensions: Set<String>
    )

    private data class PendingDirectory(
        val uri: Uri,
        val entryPrefix: String
    )

    private data class ManifestResult(
        val root: File,
        val manifest: File,
        val archiveName: String,
        val skippedCount: Int,
        val errorCount: Int
    )

    private val channel = MethodChannel(messenger, CHANNEL_NAME)
    private val temporaryRoots = mutableMapOf<String, File>()
    private val manifestCache = LinkedHashMap<String, Map<String, Uri>>(2, 0.75f, true)
    private val manifestCacheLock = Any()
    private var pendingRequest: PendingRequest? = null

    init {
        channel.setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "pickDirectory" -> pickDirectory(call, result)
            "releaseDirectory" -> releaseDirectory(call, result)
            "readSafEntry" -> readSafEntry(call, result)
            "copySafEntry" -> copySafEntry(call, result)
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
            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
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

        try {
            activity.contentResolver.takePersistableUriPermission(
                treeUri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (_: SecurityException) {
            // 某些文件管理器不支持持久授权，仍可按本次会话授权读取。
        }

        Thread({
            try {
                val manifestResult = scanTreeToManifest(treeUri, request.allowedExtensions)
                val token = UUID.randomUUID().toString()
                activity.runOnUiThread {
                    temporaryRoots[token] = manifestResult.root
                    pendingRequest = null
                    request.result.success(
                        mapOf(
                            "path" to manifestResult.manifest.path,
                            "token" to token,
                            "manifest" to true,
                            "archiveName" to manifestResult.archiveName,
                            "skippedCount" to manifestResult.skippedCount,
                            "errorCount" to manifestResult.errorCount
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

    /// 只遍历 SAF 目录元数据并流式写 JSON 索引，不读取任何字幕内容、不重打包 ZIP。
    private fun scanTreeToManifest(
        treeUri: Uri,
        allowedExtensions: Set<String>
    ): ManifestResult {
        val tempRoot = File(activity.cacheDir, "$TEMP_DIRECTORY_PREFIX${UUID.randomUUID()}")
        if (!tempRoot.mkdirs()) {
            throw IOException("Unable to create the subtitle import cache directory.")
        }
        val manifestFile = File(tempRoot, "manifest.json")

        try {
            val rootDocumentId = DocumentsContract.getTreeDocumentId(treeUri)
            val rootDocumentUri =
                DocumentsContract.buildDocumentUriUsingTree(treeUri, rootDocumentId)
            val selectedName = sanitizeName(
                queryDisplayName(rootDocumentUri)
                    ?: rootDocumentId.substringAfterLast('/').substringAfterLast(':')
            )

            var skippedCount = 0
            var errorCount = 0
            var entryCount = 0
            val pendingDirectories = ArrayDeque<PendingDirectory>()
            pendingDirectories.add(PendingDirectory(rootDocumentUri, selectedName))

            FileOutputStream(manifestFile).bufferedWriter(Charsets.UTF_8).use { writer ->
                writer.write("{\"version\":1,\"rootName\":")
                writer.write(JSONObject.quote(selectedName))
                writer.write(",\"entries\":[")
                var firstEntry = true
                while (pendingDirectories.isNotEmpty()) {
                    val pendingDirectory = pendingDirectories.removeFirst()
                    val documentId = DocumentsContract.getDocumentId(pendingDirectory.uri)
                    val childrenUri = DocumentsContract.buildChildDocumentsUriUsingTree(
                        pendingDirectory.uri,
                        documentId
                    )

                    activity.contentResolver.query(
                        childrenUri,
                        arrayOf(
                            DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                            DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                            DocumentsContract.Document.COLUMN_MIME_TYPE,
                            DocumentsContract.Document.COLUMN_SIZE,
                            DocumentsContract.Document.COLUMN_LAST_MODIFIED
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
                        val sizeColumn = cursor.getColumnIndex(
                            DocumentsContract.Document.COLUMN_SIZE
                        )
                        val modifiedColumn = cursor.getColumnIndex(
                            DocumentsContract.Document.COLUMN_LAST_MODIFIED
                        )

                        while (cursor.moveToNext()) {
                            val childId = cursor.getString(idColumn)
                            val rawName = cursor.getString(nameColumn)
                                ?: childId.substringAfterLast('/')
                            val childName = sanitizeName(rawName)
                            val mimeType = cursor.getString(mimeTypeColumn)
                            val childUri = DocumentsContract.buildDocumentUriUsingTree(
                                pendingDirectory.uri,
                                childId
                            )
                            val entryName = "${pendingDirectory.entryPrefix}/$childName"

                            if (mimeType == DocumentsContract.Document.MIME_TYPE_DIR) {
                                pendingDirectories.add(
                                    PendingDirectory(childUri, entryName)
                                )
                                continue
                            }

                            val extension = rawName.substringAfterLast('.', "")
                                .lowercase(Locale.ROOT)
                            if (extension !in allowedExtensions) {
                                skippedCount++
                                continue
                            }

                            val size = if (sizeColumn >= 0 && !cursor.isNull(sizeColumn)) {
                                cursor.getLong(sizeColumn)
                            } else {
                                0L
                            }
                            val modified = if (modifiedColumn >= 0 && !cursor.isNull(modifiedColumn)) {
                                cursor.getLong(modifiedColumn)
                            } else {
                                0L
                            }
                            val maxBytes = if (extension == "zip") {
                                MAX_ARCHIVE_ENTRY_BYTES
                            } else {
                                MAX_SUBTITLE_ENTRY_BYTES
                            }
                            if (size > maxBytes) {
                                errorCount++
                                continue
                            }

                            if (!firstEntry) writer.write(",")
                            firstEntry = false
                            writer.write("{\"path\":")
                            writer.write(JSONObject.quote(entryName))
                            writer.write(",\"size\":")
                            writer.write(size.toString())
                            writer.write(",\"modified\":")
                            writer.write(modified.toString())
                            writer.write(",\"uri\":")
                            writer.write(JSONObject.quote(childUri.toString()))
                            writer.write("}")
                            entryCount++
                        }
                    } ?: throw IOException("Unable to read the selected directory.")
                }
                writer.write("],\"skippedCount\":")
                writer.write(skippedCount.toString())
                writer.write(",\"errorCount\":")
                writer.write(errorCount.toString())
                writer.write(",\"entryCount\":")
                writer.write(entryCount.toString())
                writer.write("}")
            }

            return ManifestResult(
                root = tempRoot,
                manifest = manifestFile,
                archiveName = selectedName,
                skippedCount = skippedCount,
                errorCount = errorCount
            )
        } catch (error: Exception) {
            tempRoot.deleteRecursively()
            throw error
        }
    }

    private fun readSafEntry(call: MethodCall, result: MethodChannel.Result) {
        val manifestPath = call.argument<String>("manifestPath")
        val entry = call.argument<String>("entry")
        if (manifestPath.isNullOrEmpty() || entry.isNullOrEmpty()) {
            result.error("invalid_arguments", "manifestPath and entry are required.", null)
            return
        }
        Thread({
            try {
                val entries = loadManifestEntries(manifestPath)
                val uri = entries[entry]
                    ?: throw IOException("Subtitle entry is missing from manifest: $entry")
                val bytes = readEntryBytes(uri, entry)
                activity.runOnUiThread { result.success(bytes) }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    result.error("subtitle_read_failed", error.message, null)
                }
            }
        }, "subtitle-saf-read").start()
    }

    private fun copySafEntry(call: MethodCall, result: MethodChannel.Result) {
        val manifestPath = call.argument<String>("manifestPath")
        val entry = call.argument<String>("entry")
        val destinationPath = call.argument<String>("destinationPath")
        if (manifestPath.isNullOrEmpty() || entry.isNullOrEmpty() || destinationPath.isNullOrEmpty()) {
            result.error(
                "invalid_arguments",
                "manifestPath, entry and destinationPath are required.",
                null
            )
            return
        }
        Thread({
            var destination: File? = null
            try {
                val canonicalDestination = File(destinationPath).canonicalFile
                // Flutter 的 app_flutter 私有目录与 filesDir 同级，同属应用私有 dataDir；
                // canonicalFile 会解析符号链接，外部存储和 /sdcard 不在该根目录内。
                val allowedRoot = activity.dataDir.canonicalFile
                if (canonicalDestination != allowedRoot &&
                    !canonicalDestination.path.startsWith(allowedRoot.path + File.separator)) {
                    throw IOException("Destination is outside the app private data directory.")
                }
                val entries = loadManifestEntries(manifestPath)
                val uri = entries[entry]
                    ?: throw IOException("Subtitle entry is missing from manifest: $entry")
                destination = canonicalDestination
                destination.parentFile?.mkdirs()
                val input = activity.contentResolver.openInputStream(uri)
                    ?: throw IOException("Unable to open: $entry")
                input.use { source ->
                    FileOutputStream(destination).use { output ->
                        val buffer = ByteArray(COPY_BUFFER_BYTES)
                        var total = 0L
                        while (true) {
                            val read = source.read(buffer)
                            if (read < 0) break
                            total += read
                            if (total > MAX_ARCHIVE_ENTRY_BYTES) {
                                throw IOException("Subtitle archive exceeds size limit: $entry")
                            }
                            output.write(buffer, 0, read)
                        }
                        output.flush()
                    }
                }
                val copied = destination
                activity.runOnUiThread { result.success(copied.length()) }
            } catch (error: Exception) {
                try {
                    destination?.delete()
                } catch (_: Exception) {
                }
                activity.runOnUiThread {
                    result.error("subtitle_copy_failed", error.message, null)
                }
            }
        }, "subtitle-saf-copy").start()
    }

    private fun loadManifestEntries(manifestPath: String): Map<String, Uri> {
        synchronized(manifestCacheLock) {
            manifestCache[manifestPath]?.let { return it }
        }
        val root = JSONObject(File(manifestPath).readText(Charsets.UTF_8))
        val array = root.optJSONArray("entries") ?: throw IOException("Invalid manifest.")
        val entries = HashMap<String, Uri>(array.length() * 2)
        for (index in 0 until array.length()) {
            val item = array.optJSONObject(index) ?: continue
            val path = item.optString("path")
            val uri = item.optString("uri")
            if (path.isNotEmpty() && uri.isNotEmpty()) {
                entries[path] = Uri.parse(uri)
            }
        }
        synchronized(manifestCacheLock) {
            manifestCache[manifestPath] = entries
            if (manifestCache.size > 2) {
                val iterator = manifestCache.entries.iterator()
                if (iterator.hasNext()) {
                    iterator.next()
                    iterator.remove()
                }
            }
        }
        return entries
    }

    private fun readEntryBytes(uri: Uri, name: String): ByteArray {
        val input = activity.contentResolver.openInputStream(uri)
            ?: throw IOException("Unable to open: $name")
        input.use { source ->
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            val output = java.io.ByteArrayOutputStream()
            var total = 0L
            while (true) {
                val read = source.read(buffer)
                if (read < 0) break
                total += read
                if (total > MAX_SUBTITLE_ENTRY_BYTES) {
                    throw IOException("Subtitle entry exceeds size limit: $name")
                }
                output.write(buffer, 0, read)
            }
            return output.toByteArray()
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
        val sanitized = name.map { character ->
            if (character == '/' || character == '\\' || character == '\u0000') {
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

    private fun stableNameSuffix(value: String): String = java.security.MessageDigest
        .getInstance("SHA-256").digest(value.toByteArray(Charsets.UTF_8))
        .take(6).joinToString("") { "%02x".format(it) }

    fun dispose() {
        channel.setMethodCallHandler(null)
        pendingRequest = null
        synchronized(manifestCacheLock) {
            manifestCache.clear()
        }
    }
}
