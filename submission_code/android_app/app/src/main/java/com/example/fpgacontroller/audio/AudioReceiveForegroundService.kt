package com.example.fpgacontroller.audio

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import androidx.core.content.ContextCompat
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.withContext
import java.util.concurrent.ConcurrentHashMap

/** Keeps PCM receive sessions alive while the app is backgrounded. */
class AudioReceiveForegroundService : Service() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val jobs = ConcurrentHashMap<String, Job>()
    private var wakeLock: PowerManager.WakeLock? = null

    override fun onCreate() {
        super.onCreate()
        ensureChannel()
        val manager = getSystemService(Context.POWER_SERVICE) as PowerManager
        wakeLock = manager.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "$packageName:audio_receive").apply {
            setReferenceCounted(false)
            acquire(12 * 60 * 60 * 1000L)
        }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val recordingId = intent?.getStringExtra(EXTRA_RECORDING_ID)
        if (recordingId.isNullOrBlank()) {
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        val notification = notification(recordingId)
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
        val repository = Registry.repositories[recordingId]
        if (repository == null) {
            stopSelfResult(startId)
            return START_NOT_STICKY
        }
        if (jobs[recordingId]?.isActive != true) {
            val job = serviceScope.launch(start = CoroutineStart.LAZY) {
                try {
                    repository.receiveUntilFinalized(recordingId)
                } catch (cancelled: CancellationException) {
                    withContext(NonCancellable + Dispatchers.IO) { repository.markReceiveInterrupted(recordingId) }
                    throw cancelled
                } catch (e: Exception) {
                    runCatching { repository.markReceiveFailure(recordingId, e.message ?: "录音接收失败") }
                } finally {
                    jobs.remove(recordingId)
                    Registry.repositories.remove(recordingId)
                    if (jobs.isEmpty()) {
                        stopForeground(STOP_FOREGROUND_REMOVE)
                        stopSelf()
                    }
                }
            }
            jobs[recordingId] = job
            job.start()
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onDestroy() {
        serviceScope.cancel()
        if (wakeLock?.isHeld == true) wakeLock?.release()
        wakeLock = null
        super.onDestroy()
    }

    private fun notification(recordingId: String): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) Notification.Builder(this, CHANNEL_ID) else Notification.Builder(this)
        return builder
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setContentTitle("正在接收录音")
            .setContentText("设备录音 $recordingId")
            .setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true)
            .build()
    }

    private fun ensureChannel() {
        if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(NotificationManager::class.java)
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "录音接收", NotificationManager.IMPORTANCE_LOW).apply {
                    description = "保持录音接收并保存到手机"
                },
            )
        }
    }

    companion object {
        private const val CHANNEL_ID = "esp_audio_receive"
        private const val NOTIFICATION_ID = 7301
        private const val EXTRA_RECORDING_ID = "recording_id"

        private object Registry {
            val repositories = java.util.concurrent.ConcurrentHashMap<String, AudioRecordingRepository>()
        }

        fun start(context: Context, repository: AudioRecordingRepository, recordingId: String) {
            Registry.repositories[recordingId] = repository
            val intent = Intent(context, AudioReceiveForegroundService::class.java)
                .putExtra(EXTRA_RECORDING_ID, recordingId)
            ContextCompat.startForegroundService(context, intent)
        }
    }
}
