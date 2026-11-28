package local.edgebar.portal

import android.content.ContentResolver
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.os.Build
import android.util.Base64
import android.util.Size
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Generates compact (~20 KB) JPEG thumbnails encoded as Base64 for images, videos, and PDFs.
 */
object ThumbnailGenerator {
    private const val MAX_DIMENSION = 240
    private const val MAX_BYTES = 22_000

    suspend fun generateBase64(resolver: ContentResolver, uri: Uri, mimeType: String): String? =
        withContext(Dispatchers.IO) {
            val bitmap = runCatching {
                when {
                    mimeType.startsWith("image/") -> decodeImage(resolver, uri)
                    mimeType.startsWith("video/") -> decodeVideo(resolver, uri)
                    mimeType == "application/pdf" -> decodePdf(resolver, uri)
                    else -> null
                }
            }.getOrNull() ?: return@withContext null

            try {
                compressToBase64(scaleDown(bitmap))
            } finally {
                bitmap.recycle()
            }
        }

    private fun decodeImage(resolver: ContentResolver, uri: Uri): Bitmap? {
        val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, bounds) }
        val maxSide = max(bounds.outWidth, bounds.outHeight)
        if (maxSide <= 0) return null

        var sample = 1
        while (maxSide / sample > MAX_DIMENSION * 2) {
            sample *= 2
        }
        val opts = BitmapFactory.Options().apply { inSampleSize = sample }
        return resolver.openInputStream(uri)?.use { BitmapFactory.decodeStream(it, null, opts) }
    }

    private fun decodeVideo(resolver: ContentResolver, uri: Uri): Bitmap? {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            runCatching {
                return resolver.loadThumbnail(uri, Size(MAX_DIMENSION, MAX_DIMENSION), null)
            }
        }
        val retriever = MediaMetadataRetriever()
        return try {
            resolver.openFileDescriptor(uri, "r")?.use { pfd ->
                retriever.setDataSource(pfd.fileDescriptor)
                retriever.getFrameAtTime(0, MediaMetadataRetriever.OPTION_CLOSEST_SYNC)
            }
        } finally {
            runCatching { retriever.release() }
        }
    }

    private fun decodePdf(resolver: ContentResolver, uri: Uri): Bitmap? {
        return resolver.openFileDescriptor(uri, "r")?.use { pfd ->
            PdfRenderer(pfd).use { renderer ->
                if (renderer.pageCount <= 0) return@use null
                renderer.openPage(0).use { page ->
                    val ratio = minOf(
                        MAX_DIMENSION.toFloat() / max(1, page.width),
                        MAX_DIMENSION.toFloat() / max(1, page.height)
                    )
                    val w = max(1, (page.width * ratio).roundToInt())
                    val h = max(1, (page.height * ratio).roundToInt())
                    val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
                    Canvas(out).drawColor(Color.WHITE)
                    page.render(out, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)
                    out
                }
            }
        }
    }

    private fun scaleDown(source: Bitmap): Bitmap {
        val maxSide = max(source.width, source.height)
        if (maxSide <= MAX_DIMENSION) return source
        val scale = MAX_DIMENSION.toFloat() / maxSide
        val w = max(1, (source.width * scale).roundToInt())
        val h = max(1, (source.height * scale).roundToInt())
        return Bitmap.createScaledBitmap(source, w, h, true)
    }

    private fun compressToBase64(bitmap: Bitmap): String? {
        val stream = ByteArrayOutputStream()
        for (quality in listOf(80, 65, 50, 35)) {
            stream.reset()
            bitmap.compress(Bitmap.CompressFormat.JPEG, quality, stream)
            if (stream.size() <= MAX_BYTES) break
        }
        if (bitmap.isRecycled) return null
        val bytes = stream.toByteArray()
        return Base64.encodeToString(bytes, Base64.NO_WRAP)
    }
}

