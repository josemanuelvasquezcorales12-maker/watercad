package com.watercad.lector.lector_para_watercad

import android.content.ContentUris
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.provider.Settings
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.charset.Charset

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.watercad.lector/inp_intent"
    private var methodChannel: MethodChannel? = null
    private var pendingFileName: String? = null
    private var pendingFileContent: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        handleIncomingIntent(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingIntent(intent)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        methodChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
        methodChannel?.setMethodCallHandler { call, result ->
            when (call.method) {
                "getInitialInp" -> {
                    if (pendingFileContent != null) {
                        val data = mapOf(
                            "fileName" to (pendingFileName ?: "modelo.inp"),
                            "content" to pendingFileContent
                        )
                        pendingFileName = null
                        pendingFileContent = null
                        result.success(data)
                    } else {
                        result.success(null)
                    }
                }
                "scanDeviceInpFiles" -> {
                    Thread {
                        val scanData = scanAllInpFilesOnDevice()
                        runOnUiThread {
                            result.success(scanData)
                        }
                    }.start()
                }
                "readScannedInp" -> {
                    val path = call.argument<String>("path")
                    val uriStr = call.argument<String>("uri")
                    val fallbackName = call.argument<String>("name") ?: "modelo.inp"
                    Thread {
                        val readData = readInpFromPathOrUri(path, uriStr, fallbackName)
                        runOnUiThread {
                            result.success(readData)
                        }
                    }.start()
                }
                "requestAllFilesAccess" -> {
                    val opened = openAllFilesAccessSettings()
                    result.success(opened)
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun openAllFilesAccessSettings(): Boolean {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val intent = Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION)
                intent.data = Uri.parse("package:$packageName")
                startActivity(intent)
                true
            } else {
                false
            }
        } catch (e: Exception) {
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                    val fallback = Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION)
                    startActivity(fallback)
                    true
                } else {
                    false
                }
            } catch (_: Exception) {
                false
            }
        }
    }

    private fun hasAllFilesPermission(): Boolean {
        return if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            Environment.isExternalStorageManager()
        } else {
            true
        }
    }

    private fun scanAllInpFilesOnDevice(): Map<String, Any> {
        val foundMap = LinkedHashMap<String, Map<String, Any>>()
        val allAccess = hasAllFilesPermission()

        // 1. MediaStore.Files query (works on Android 10-16 without special permissions for Downloads/Documents)
        try {
            val collection = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                MediaStore.Files.getContentUri(MediaStore.VOLUME_EXTERNAL)
            } else {
                MediaStore.Files.getContentUri("external")
            }

            val projection = arrayOf(
                MediaStore.Files.FileColumns._ID,
                MediaStore.Files.FileColumns.DISPLAY_NAME,
                MediaStore.Files.FileColumns.DATA,
                MediaStore.Files.FileColumns.SIZE,
                MediaStore.Files.FileColumns.DATE_MODIFIED
            )
            val selection = "${MediaStore.Files.FileColumns.DISPLAY_NAME} LIKE ?"
            val selectionArgs = arrayOf("%.inp")
            val sortOrder = "${MediaStore.Files.FileColumns.DATE_MODIFIED} DESC"

            contentResolver.query(collection, projection, selection, selectionArgs, sortOrder)?.use { cursor ->
                val idCol = cursor.getColumnIndex(MediaStore.Files.FileColumns._ID)
                val nameCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DISPLAY_NAME)
                val dataCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATA)
                val sizeCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.SIZE)
                val modCol = cursor.getColumnIndex(MediaStore.Files.FileColumns.DATE_MODIFIED)

                while (cursor.moveToNext()) {
                    val id = if (idCol >= 0) cursor.getLong(idCol) else -1L
                    val name = if (nameCol >= 0) cursor.getString(nameCol) ?: "" else ""
                    if (!name.lowercase().endsWith(".inp")) continue

                    val path = if (dataCol >= 0) cursor.getString(dataCol) ?: "" else ""
                    val size = if (sizeCol >= 0) cursor.getLong(sizeCol) else 0L
                    val modSec = if (modCol >= 0) cursor.getLong(modCol) else 0L
                    val contentUri = if (id >= 0) ContentUris.withAppendedId(collection, id).toString() else ""
                    val folder = if (path.isNotEmpty()) File(path).parentFile?.name ?: "Almacenamiento" else "Almacenamiento"
                    val key = if (path.isNotEmpty()) path.lowercase() else "${name.lowercase()}_$size"

                    foundMap[key] = mapOf(
                        "name" to name,
                        "path" to path,
                        "uri" to contentUri,
                        "size" to size,
                        "modified" to (modSec * 1000L),
                        "folder" to folder
                    )
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }

        // 2. Direct filesystem scan across root (if All Files Access granted) or standard folders
        val rootStorage = Environment.getExternalStorageDirectory()
        val dirsToScan = if (allAccess && rootStorage != null && rootStorage.exists()) {
            listOf(rootStorage)
        } else {
            listOfNotNull(
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
                Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOCUMENTS),
                if (rootStorage != null) File(rootStorage, "Android/media/com.whatsapp/WhatsApp/Media/WhatsApp Documents") else null,
                if (rootStorage != null) File(rootStorage, "WhatsApp/Media/WhatsApp Documents") else null,
                if (rootStorage != null) File(rootStorage, "Telegram/Telegram Documents") else null
            )
        }

        for (dir in dirsToScan) {
            if (dir.exists() && dir.canRead()) {
                scanDirectoryRecursive(dir, 0, if (allAccess) 6 else 3, foundMap)
            }
        }

        val sortedList = foundMap.values.sortedByDescending { (it["modified"] as? Long) ?: 0L }
        return mapOf(
            "hasAllFilesAccess" to allAccess,
            "files" to sortedList
        )
    }

    private fun scanDirectoryRecursive(
        dir: File,
        depth: Int,
        maxDepth: Int,
        foundMap: LinkedHashMap<String, Map<String, Any>>
    ) {
        if (depth > maxDepth) return
        val dirName = dir.name
        if (dirName.startsWith(".") || dirName == "cache" || dirName == "code_cache") return
        // Skip Android/data and Android/obb unless explicitly inside WhatsApp media
        if (depth == 2 && dir.parentFile?.name == "Android" && (dirName == "data" || dirName == "obb")) return

        val children = dir.listFiles() ?: return
        for (child in children) {
            if (child.isDirectory) {
                scanDirectoryRecursive(child, depth + 1, maxDepth, foundMap)
            } else if (child.isFile && child.name.lowercase().endsWith(".inp")) {
                val path = child.absolutePath
                val key = path.lowercase()
                if (!foundMap.containsKey(key)) {
                    foundMap[key] = mapOf(
                        "name" to child.name,
                        "path" to path,
                        "uri" to "",
                        "size" to child.length(),
                        "modified" to child.lastModified(),
                        "folder" to (child.parentFile?.name ?: "Carpeta")
                    )
                }
            }
        }
    }

    private fun decodeBytes(bytes: ByteArray): String {
        val utf8Text = String(bytes, Charsets.UTF_8)
        return if (utf8Text.contains('�')) {
            String(bytes, Charset.forName("windows-1252"))
        } else {
            utf8Text
        }
    }

    private fun readInpFromPathOrUri(path: String?, uriStr: String?, fallbackName: String): Map<String, String>? {
        try {
            if (!path.isNullOrBlank()) {
                val file = File(path)
                if (file.exists() && file.canRead()) {
                    val bytes = file.readBytes()
                    return mapOf(
                        "fileName" to file.name,
                        "content" to decodeBytes(bytes)
                    )
                }
            }
            if (!uriStr.isNullOrBlank()) {
                val uri = Uri.parse(uriStr)
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                if (bytes != null && bytes.isNotEmpty()) {
                    return mapOf(
                        "fileName" to resolveFileName(uri, fallbackName),
                        "content" to decodeBytes(bytes)
                    )
                }
            }
        } catch (e: Exception) {
            e.printStackTrace()
        }
        return null
    }

    private fun handleIncomingIntent(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        val uri: Uri? = when (action) {
            Intent.ACTION_VIEW -> intent.data
            Intent.ACTION_SEND -> {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    @Suppress("DEPRECATION")
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
            }
            else -> null
        }

        if (uri != null) {
            try {
                val fileName = resolveFileName(uri, "modelo_watercad.inp")
                val bytes = contentResolver.openInputStream(uri)?.use { it.readBytes() }
                if (bytes != null && bytes.isNotEmpty()) {
                    val content = decodeBytes(bytes)

                    if (methodChannel != null) {
                        val payload = mapOf(
                            "fileName" to fileName,
                            "content" to content
                        )
                        methodChannel?.invokeMethod("onInpReceived", payload)
                    } else {
                        pendingFileName = fileName
                        pendingFileContent = content
                    }
                }
            } catch (e: Exception) {
                e.printStackTrace()
            }
        }
    }

    private fun resolveFileName(uri: Uri, fallback: String): String {
        var name: String? = null
        if (uri.scheme == "content") {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
                if (cursor.moveToFirst()) {
                    val idx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                    if (idx >= 0) {
                        name = cursor.getString(idx)
                    }
                }
            }
        }
        if (name.isNullOrBlank()) {
            name = uri.lastPathSegment?.substringAfterLast('/')
        }
        if (name.isNullOrBlank()) {
            name = fallback
        }
        return name!!
    }
}
