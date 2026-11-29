package com.example.my_nav_app

import android.graphics.Bitmap
import android.graphics.Color
import android.graphics.pdf.PdfRenderer
import android.os.ParcelFileDescriptor
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream
import java.io.File

class MainActivity : FlutterActivity() {
    private val channelName = "my_nav_app/pdf"

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "renderFirstPage" -> renderFirstPage(call, result)
                    else -> result.notImplemented()
                }
            }
    }

    /**
     * 把 PDF 第 1 页渲染成 PNG，返回字节、像素尺寸和页面点数（1/72 inch）。
     * 页面点数用于按图上比例尺（如 1:4000）反推蓝线的真实间距。
     */
    private fun renderFirstPage(call: MethodCall, result: MethodChannel.Result) {
        val path = call.argument<String>("path")
        val targetWidth = call.argument<Int>("targetWidth") ?: 3200
        if (path.isNullOrEmpty()) {
            result.error("bad_args", "path is empty", null)
            return
        }

        Thread {
            var pfd: ParcelFileDescriptor? = null
            var renderer: PdfRenderer? = null
            var page: PdfRenderer.Page? = null
            var bitmap: Bitmap? = null
            try {
                pfd = ParcelFileDescriptor.open(
                    File(path),
                    ParcelFileDescriptor.MODE_READ_ONLY,
                )
                renderer = PdfRenderer(pfd)
                if (renderer.pageCount < 1) {
                    throw IllegalStateException("PDF has no pages")
                }
                page = renderer.openPage(0)
                val pageWidthPt = page.width
                val pageHeightPt = page.height
                val width = targetWidth.coerceAtLeast(512)
                val height = (pageHeightPt.toFloat() / pageWidthPt * width)
                    .toInt()
                    .coerceAtLeast(1)

                bitmap = Bitmap.createBitmap(width, height, Bitmap.Config.ARGB_8888)
                bitmap.eraseColor(Color.WHITE)
                page.render(bitmap, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY)

                val out = ByteArrayOutputStream()
                bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
                val payload = mapOf(
                    "bytes" to out.toByteArray(),
                    "width" to width,
                    "height" to height,
                    "pageWidthPt" to pageWidthPt,
                    "pageHeightPt" to pageHeightPt,
                )
                runOnUiThread { result.success(payload) }
            } catch (e: Exception) {
                runOnUiThread { result.error("pdf_render_failed", e.message, null) }
            } finally {
                try {
                    page?.close()
                } catch (_: Exception) {
                }
                try {
                    renderer?.close()
                } catch (_: Exception) {
                }
                try {
                    pfd?.close()
                } catch (_: Exception) {
                }
                bitmap?.recycle()
            }
        }.start()
    }
}
