package com.meteor.kikoeruflutter

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.provider.DocumentsContract
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.BufferedOutputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.ArrayDeque
import java.util.Locale
import java.util.UUID
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

class SubtitleDirectoryPicker(
    private val activity: Activity,
    messenger: BinaryMessenger
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL_NAME = "com.meteor.kikoeruflutter/subtitle_directory_picker"
        const val REQUEST_CODE = 0x5344
        private const val TEMP_DIRECTORY_PREFIX = "subtitle_import_"
        private const val MAX_SUBTITLE_ENTRY_BYTES = 64L * 1024L * 1024L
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

    private data class ArchiveResult(
        val root: File,
        val archive: File,
        val archiveName: String,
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
                val archiveResult = archiveTreeToCache(treeUri, request.allowedExtensions)
                val token = UUID.randomUUID().toString()
                activity.runOnUiThread {
                    temporaryRoots[token] = archiveResult.root
                    pendingRequest = null
                    request.result.success(
                        mapOf(
                            "path" to archiveResult.archive.path,
                            "token" to token,
                            "archive" to true,
                            "archiveName" to archiveResult.archiveName,
                            "skippedCount" to archiveResult.skippedCount,
                            "errorCount" to archiveResult.errorCount
                        )
                    )
                }
            } catch (error: Exception) {
                activity.runOnUiThread {
                    pendingRequest = null
                    request.result.error("directory_read_failed", error.message, null)
                }
            }
        }, "subtitle-directory-archive").start()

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

    private fun archiveTreeToCache(
        treeUri: Uri,
        allowedExtensions: Set<String>
    ): ArchiveResult {
        val tempRoot = File(activity.cacheDir, "$TEMP_DIRECTORY_PREFIX${UUID.randomUUID()}")
        if (!tempRoot.mkdirs()) {
            throw IOException("Unable to create the subtitle import cache directory.")
        }
        val archiveFile = File(tempRoot, "subtitle_import.zip")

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
            val pendingDirectories = ArrayDeque<PendingDirectory>()
            pendingDirectories.add(PendingDirectory(rootDocumentUri, selectedName))

            ZipOutputStream(BufferedOutputStream(FileOutputStream(archiveFile))).use { target ->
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
                            DocumentsContract.Document.COLUMN_MIME_TYPE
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

                            val bytes = try {
                                readEntryBytes(childUri, rawName)
                            } catch (error: Exception) {
                                errorCount++
                                null
                            }
                            if (bytes != null) {
                                target.putNextEntry(ZipEntry(entryName))
                                target.write(bytes)
                                target.closeEntry()
                            }
                        }
                    } ?: throw IOException("Unable to read the selected directory.")
                }
            }

            return ArchiveResult(
                root = tempRoot,
                archive = archiveFile,
                archiveName = selectedName,
                skippedCount = skippedCount,
                errorCount = errorCount
            )
        } catch (error: Exception) {
            tempRoot.deleteRecursively()
            throw error
        }
    }

    private fun readEntryBytes(uri: Uri, name: String): ByteArray {
        val input = activity.contentResolver.openInputStream(uri)
            ?: throw IOException("Unable to open: $name")
        input.use { source ->
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            val output = ByteArrayOutputStream()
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
        // This is a SAF staging copy, not the library. Preserve raw Unicode
        // and meaningful spaces; Dart applies the platform storage policy.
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
    }
}
