package com.openplayx.openplayx

import android.content.ContentResolver
import android.content.ContentValues
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import kotlin.concurrent.thread

/**
 * Adds pictures to Pictures/OpenPlayX, where gallery apps show them. From
 * Android 10, the oldest version this app runs on, an app needs no permission
 * for pictures it adds itself.
 */
class PhotoLibrary(private val resolver: ContentResolver, messenger: BinaryMessenger) {
    private val main = Handler(Looper.getMainLooper())

    init {
        MethodChannel(messenger, "openplayx/photo_library").setMethodCallHandler { call, result ->
            val bytes = call.argument<ByteArray>("bytes")
            val name = call.argument<String>("name")
            if (call.method != "addPng") {
                result.notImplemented()
            } else if (bytes == null || name == null) {
                result.error("invalid_arguments", "Expected a picture and its name", null)
            } else {
                thread(name = "photo-library") {
                    try {
                        addPng(bytes, name)
                        main.post { result.success(null) }
                    } catch (error: Exception) {
                        main.post { result.error("save_failed", "Unable to save the picture", error.toString()) }
                    }
                }
            }
        }
    }

    private fun addPng(bytes: ByteArray, name: String) {
        val values = ContentValues().apply {
            put(MediaStore.Images.Media.DISPLAY_NAME, name)
            put(MediaStore.Images.Media.MIME_TYPE, "image/png")
            put(MediaStore.Images.Media.RELATIVE_PATH, "${Environment.DIRECTORY_PICTURES}/OpenPlayX")
            // Hidden from other apps until the file is complete.
            put(MediaStore.Images.Media.IS_PENDING, 1)
        }
        val collection = MediaStore.Images.Media.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values) ?: throw IOException("No media entry")
        try {
            val output = resolver.openOutputStream(uri) ?: throw IOException("No media file")
            output.use { it.write(bytes) }
            val done = ContentValues().apply { put(MediaStore.Images.Media.IS_PENDING, 0) }
            if (resolver.update(uri, done, null, null) != 1) throw IOException("Media entry is gone")
        } catch (error: Exception) {
            try {
                resolver.delete(uri, null, null)
            } catch (_: Exception) {
                // The system removes unfinished entries by itself.
            }
            throw error
        }
    }
}
