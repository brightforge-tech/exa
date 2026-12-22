package com.brightforge.exa.phone

import android.content.Context
import android.content.Intent
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.DocumentsContract
import java.io.File
import java.io.FileOutputStream
import java.security.MessageDigest

/**
 * WhatsApp's own voice-note folder, read through a folder grant the user gives
 * once in Android's picker.
 *
 * WhatsApp's notification says a voice note arrived but carries no audio. The
 * file itself is in shared storage, so with this one folder - and nothing else
 * on the phone - Exa can read it. The grant is kept by Android and works in
 * every engine of the process, background jobs included.
 *
 * Read-only. Which message a file belongs to is decided in Dart
 * (`VoiceNoteCollector`). Nothing here logs a file name.
 */
object VoiceNoteFolder {
    private const val AUTHORITY = "com.android.externalstorage.documents"
    private const val FOLDER = "WhatsApp Voice Notes"
    private const val START =
        "primary:Android/media/com.whatsapp/WhatsApp/Media/$FOLDER"

    /** Week folders looked in: this week's and the one before it. */
    private const val WEEKS = 2
    private const val MAX_FILES = 40
    private const val MAX_BYTES = 8 * 1024 * 1024

    /** Android's folder picker, opened on the voice-note folder. */
    fun pickerIntent(): Intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE)
        .putExtra(
            DocumentsContract.EXTRA_INITIAL_URI,
            DocumentsContract.buildDocumentUri(AUTHORITY, START),
        )
        .addFlags(
            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
        )

    /** `granted`, or `wrong_folder` when another folder was picked. */
    fun accept(context: Context, tree: Uri): String {
        if (!isVoiceNotes(tree)) return "wrong_folder"
        context.contentResolver.takePersistableUriPermission(
            tree, Intent.FLAG_GRANT_READ_URI_PERMISSION,
        )
        return "granted"
    }

    fun granted(context: Context): Boolean = tree(context) != null

    fun release(context: Context) {
        for (permission in context.contentResolver.persistedUriPermissions) {
            if (isVoiceNotes(permission.uri)) {
                context.contentResolver.releasePersistableUriPermission(
                    permission.uri, Intent.FLAG_GRANT_READ_URI_PERMISSION,
                )
            }
        }
    }

    private fun tree(context: Context): Uri? =
        context.contentResolver.persistedUriPermissions
            .firstOrNull { it.isReadPermission && isVoiceNotes(it.uri) }?.uri

    private fun isVoiceNotes(tree: Uri): Boolean = try {
        tree.authority == AUTHORITY &&
            DocumentsContract.getTreeDocumentId(tree).endsWith("/$FOLDER")
    } catch (e: Exception) {
        false
    }

    /**
     * Voice notes that landed since [sinceMs], each with its length. A file
     * whose length cannot be read is still being written and is left out.
     */
    fun list(context: Context, sinceMs: Long): List<Map<String, Any?>> {
        val tree = tree(context) ?: return emptyList()
        val weeks = children(context, tree, DocumentsContract.getTreeDocumentId(tree))
            .filter { it.isDirectory && it.name.all(Char::isDigit) }
            .sortedByDescending { it.name }
            .take(WEEKS)
        return weeks.flatMap { children(context, tree, it.id) }
            .filter {
                !it.isDirectory && it.modified >= sinceMs &&
                    it.size in 1..MAX_BYTES && it.name.endsWith(".opus")
            }
            .sortedByDescending { it.modified }
            .take(MAX_FILES)
            .mapNotNull { doc ->
                val duration = durationMs(context, uri(tree, doc.id))
                    ?: return@mapNotNull null
                mapOf(
                    "id" to doc.id,
                    "name" to doc.name,
                    "modified" to doc.modified,
                    "duration_ms" to duration,
                )
            }
    }

    /**
     * Copies one listed voice note beside the media Exa captures itself, under
     * the same content-hash name. Null when it cannot be read.
     */
    fun copy(context: Context, id: String): Map<String, Any?>? {
        val tree = tree(context) ?: return null
        val root = DocumentsContract.getTreeDocumentId(tree)
        if (!id.startsWith("$root/") || id.contains("..")) return null
        val dir = File(File(context.filesDir, "exa_media"), "incoming")
        if (!dir.isDirectory && !dir.mkdirs()) return null
        val part = File.createTempFile("note", ".part", dir)
        try {
            val digest = MessageDigest.getInstance("SHA-256")
            var size = 0
            val input = context.contentResolver.openInputStream(uri(tree, id)) ?: return null
            input.use {
                FileOutputStream(part).use { out ->
                    val buffer = ByteArray(16 * 1024)
                    while (true) {
                        val read = it.read(buffer)
                        if (read < 0) break
                        size += read
                        if (size > MAX_BYTES) return null
                        digest.update(buffer, 0, read)
                        out.write(buffer, 0, read)
                    }
                }
            }
            if (size == 0) return null
            val hash = digest.digest().joinToString("") { "%02x".format(it) }.take(32)
            val file = File(dir, "$hash.ogg")
            if (!file.exists() && !part.renameTo(file)) return null
            return mapOf("file" to file.name, "size_bytes" to size, "content_hash" to hash)
        } catch (e: Exception) {
            return null
        } finally {
            part.delete()
        }
    }

    private class Doc(
        val id: String,
        val name: String,
        val isDirectory: Boolean,
        val modified: Long,
        val size: Long,
    )

    private fun uri(tree: Uri, id: String): Uri =
        DocumentsContract.buildDocumentUriUsingTree(tree, id)

    private fun children(context: Context, tree: Uri, parent: String): List<Doc> {
        val docs = ArrayList<Doc>()
        context.contentResolver.query(
            DocumentsContract.buildChildDocumentsUriUsingTree(tree, parent),
            arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                DocumentsContract.Document.COLUMN_SIZE,
            ),
            null, null, null,
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                docs.add(
                    Doc(
                        id = cursor.getString(0) ?: continue,
                        name = cursor.getString(1) ?: continue,
                        isDirectory = cursor.getString(2) ==
                            DocumentsContract.Document.MIME_TYPE_DIR,
                        modified = cursor.getLong(3),
                        size = cursor.getLong(4),
                    ),
                )
            }
        }
        return docs
    }

    private fun durationMs(context: Context, uri: Uri): Long? {
        val retriever = MediaMetadataRetriever()
        return try {
            context.contentResolver.openFileDescriptor(uri, "r")?.use {
                retriever.setDataSource(it.fileDescriptor)
                retriever.extractMetadata(MediaMetadataRetriever.METADATA_KEY_DURATION)
                    ?.toLongOrNull()
            }
        } catch (e: Exception) {
            null
        } finally {
            retriever.release()
        }
    }
}
