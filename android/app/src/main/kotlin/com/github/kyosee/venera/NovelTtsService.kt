package io.github.kyosee.venera

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import androidx.core.content.ContextCompat

/**
 * 小說朗讀時的前台服務：關掉螢幕後系統會在一兩分鐘內把 App 凍結，
 * Dart 端就送不出下一句。朗讀中開著這個服務（加上 CPU 喚醒鎖），息屏也能一直唸下去。
 * 不碰朗讀邏輯，只負責讓 App 保持在前台優先級；按暫停、停止或關掉工具列就收掉。
 */
class NovelTtsService : Service() {
    private var cpuLock: PowerManager.WakeLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        ensureChannel()
        val type = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
        } else {
            0
        }
        ServiceCompat.startForeground(this, NOTE_ID, notification(intent?.getStringExtra(KEY_TITLE)), type)
        if (cpuLock?.isHeld != true) {
            val power = getSystemService(POWER_SERVICE) as PowerManager
            cpuLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "venera:novel-tts").apply {
                setReferenceCounted(false)
                // 保險：最多六小時，忘了關也不會一直耗電
                acquire(6 * 60 * 60 * 1000L)
            }
        }
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        stopSelf()
        super.onTaskRemoved(rootIntent)
    }

    override fun onDestroy() {
        cpuLock?.takeIf { it.isHeld }?.release()
        cpuLock = null
        super.onDestroy()
    }

    private fun notification(title: String?): Notification {
        val open = PendingIntent.getActivity(
            this, NOTE_ID,
            Intent(this, MainActivity::class.java)
                .addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.ic_media_play)
            .setContentTitle(getString(R.string.app_name))
            .setContentText(if (title.isNullOrBlank()) "正在朗讀小說" else "正在朗讀：$title")
            .setContentIntent(open)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setPriority(NotificationCompat.PRIORITY_LOW)
            .setCategory(NotificationCompat.CATEGORY_TRANSPORT)
            .build()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
        val manager = getSystemService(NotificationManager::class.java) ?: return
        manager.createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "小說朗讀", NotificationManager.IMPORTANCE_LOW).apply {
                description = "朗讀小說時顯示，讓關掉螢幕也能繼續唸"
                setShowBadge(false)
            }
        )
    }

    companion object {
        private const val CHANNEL_ID = "novel.tts"
        private const val NOTE_ID = 1300
        private const val KEY_TITLE = "title"

        @Volatile
        private var running = false

        /** 開始（或更新通知）。在背景時系統可能不准開前台服務，那就算了，照樣唸。 */
        fun start(context: Context, title: String?) {
            try {
                ContextCompat.startForegroundService(
                    context,
                    Intent(context, NovelTtsService::class.java).putExtra(KEY_TITLE, title),
                )
                running = true
            } catch (_: Exception) {
            }
        }

        fun stop(context: Context) {
            if (!running) return
            running = false
            // 直接 stopService：服務已經在跑，不需要再走一次 startForeground
            context.stopService(Intent(context, NovelTtsService::class.java))
        }
    }
}
