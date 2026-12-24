package com.example.music_player

import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.util.Log
import androidx.documentfile.provider.DocumentFile
import com.ryanheise.audioservice.AudioServiceActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * 必须继承 AudioServiceActivity（它是 FlutterActivity 的子类）。
 * audio_service 会比对「共享 FlutterEngine」与「插件所在 engine」，
 * 若用普通 FlutterActivity 会判定 wrongEngineDetected，导致后台播放/通知栏全部失效。
 */
class MainActivity : AudioServiceActivity() {

    companion object {
        private const val TAG = "MusicPlayer"
        private const val CHANNEL = "com.example.music_player/saf"
        private const val REQ_PICK_TREE = 1001
        private const val REQ_NOTIFICATION = 1002
        private val AUDIO_EXT = setOf(
            "mp3", "m4a", "wav", "flac", "aac", "ogg", "oga",
            "wma", "ape", "opus", "mp2", "wv", "tta", "amr", "3gp", "mp4"
        )
    }

    private var pendingResult: MethodChannel.Result? = null
    private var notifPermResult: MethodChannel.Result? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "pickMusicFolder" -> {
                        // 若上一次还有未完成的结果，先安全结束它
                        pendingResult?.success(null)
                        pendingResult = result
                        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                            addFlags(Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION)
                        }
                        try {
                            startActivityForResult(intent, REQ_PICK_TREE)
                        } catch (e: Exception) {
                            pendingResult = null
                            Log.e(TAG, "cannot open document tree picker", e)
                            result.error("NO_PICKER", "无法打开系统目录选择器：$e", null)
                        }
                    }
                    "rescanFolder" -> {
                        val uriStr = call.argument<String>("uri")
                        if (uriStr.isNullOrEmpty()) {
                            result.error("BAD_ARG", "uri 为空", null)
                            return@setMethodCallHandler
                        }
                        val treeUri = Uri.parse(uriStr)
                        rescanAsync(treeUri, result)
                    }
                    "ensureNotificationPermission" -> ensureNotificationPermission(result)
                    else -> result.notImplemented()
                }
            }
    }

    /** 异步扫描已保存的目录，结果回传 {uri, songs} */
    private fun rescanAsync(treeUri: Uri, result: MethodChannel.Result) {
        Thread {
            val songs = scanTree(treeUri)
            runOnUiThread {
                result.success(
                    mapOf("uri" to treeUri.toString(), "songs" to songs)
                )
            }
        }.start()
    }

    private fun scanTree(treeUri: Uri): List<Map<String, String>> {
        try {
            contentResolver.takePersistableUriPermission(
                treeUri,
                Intent.FLAG_GRANT_READ_URI_PERMISSION
            )
        } catch (e: Exception) {
            Log.w(TAG, "takePersistableUriPermission failed: $e")
        }

        val out = mutableListOf<Map<String, String>>()
        val root = try {
            DocumentFile.fromTreeUri(this, treeUri)
        } catch (e: Exception) {
            Log.e(TAG, "fromTreeUri error", e)
            null
        }

        if (root == null) {
            Log.w(TAG, "DocumentFile.fromTreeUri returned null: $treeUri")
        } else {
            collectAudio(root, out, 0)
        }

        Log.d(TAG, "scanned ${out.size} audio files under $treeUri")
        if (out.isNotEmpty()) Log.d(TAG, "first entry = ${out[0]}")
        return out
    }

    private fun collectAudio(
        dir: DocumentFile?,
        out: MutableList<Map<String, String>>,
        depth: Int
    ) {
        if (dir == null || !dir.isDirectory || depth > 30) return
        val files = try {
            dir.listFiles()
        } catch (e: Exception) {
            Log.w(TAG, "listFiles failed at depth $depth: $e")
            return
        }
        for (f in files) {
            val name = f.name ?: continue
            if (name.startsWith(".")) continue
            if (f.isDirectory) {
                collectAudio(f, out, depth + 1)
                continue
            }
            val ext = name.substringAfterLast('.', "").lowercase()
            val mime = f.type
            val isAudio = AUDIO_EXT.contains(ext) ||
                (mime != null && mime.startsWith("audio/"))
            if (isAudio) {
                out.add(mapOf("uri" to f.uri.toString(), "name" to name))
            }
        }
    }

    /** Android 13+ 需要动态申请通知权限，否则通知栏控制条不显示 */
    private fun ensureNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT < 33) {
            result.success(true)
            return
        }
        val granted = checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
            PackageManager.PERMISSION_GRANTED
        if (granted) {
            result.success(true)
            return
        }
        notifPermResult?.success(false)
        notifPermResult = result
        requestPermissions(
            arrayOf(android.Manifest.permission.POST_NOTIFICATIONS),
            REQ_NOTIFICATION
        )
    }

    @Deprecated("Deprecated in Java")
    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        if (requestCode != REQ_NOTIFICATION) return
        val r = notifPermResult
        notifPermResult = null
        val ok = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        r?.success(ok)
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode != REQ_PICK_TREE) return

        val result = pendingResult
        pendingResult = null
        if (result == null) return

        if (resultCode != RESULT_OK || data == null) {
            Log.d(TAG, "picker cancelled (resultCode=$resultCode)")
            result.success(null)
            return
        }

        val treeUri: Uri = data.data ?: run {
            Log.w(TAG, "picker returned null uri")
            result.success(null)
            return
        }

        Thread {
            val songs = scanTree(treeUri)
            runOnUiThread {
                result.success(
                    mapOf("uri" to treeUri.toString(), "songs" to songs)
                )
            }
        }.start()
    }
}
