package com.example.fpgacontroller.audio

import android.content.ContentResolver
import android.content.Context
import android.media.MediaPlayer
import android.net.Uri
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import com.example.fpgacontroller.network.AudioChunk
import com.example.fpgacontroller.network.EspApiClient
import com.example.fpgacontroller.network.RecordingMetadata
import com.example.fpgacontroller.network.RecordingState
import com.example.fpgacontroller.network.ProtocolException
import com.example.fpgacontroller.network.PlaybackAction
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.RandomAccessFile
import java.util.concurrent.ConcurrentHashMap
import java.util.zip.CRC32
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

enum class LocalRecordingState { RECEIVING, PAUSED, COMPLETE, INCOMPLETE }

data class RecordingItem(
    val id: String,
    val fileName: String,
    val state: LocalRecordingState,
    val bytes: Long,
    val durationUs: Long?,
    val localFile: File?,
    val error: String? = null,
    val canPlay: Boolean = state == LocalRecordingState.COMPLETE,
    val errorCode: String? = null,
    val locallyFinalized: Boolean = state == LocalRecordingState.COMPLETE,
    val stopConfirmed: Boolean? = null,
)

sealed interface LocalPlaybackState {
    data object Idle : LocalPlaybackState
    data class Preparing(val recordingId: String) : LocalPlaybackState
    data class Playing(val recordingId: String, val positionMs: Long, val durationMs: Long) : LocalPlaybackState
    data class Paused(val recordingId: String, val positionMs: Long, val durationMs: Long) : LocalPlaybackState
    data class Failed(val recordingId: String?, val message: String) : LocalPlaybackState
}

class AudioRecordingRepository(context: Context, private val api: EspApiClient) {
    private val appContext = context.applicationContext
    private val recordingsDir = File(appContext.filesDir, "recordings")
    private val mutableRecordings = MutableStateFlow<List<RecordingItem>>(emptyList())
    val recordings: StateFlow<List<RecordingItem>> = mutableRecordings.asStateFlow()
    private val mutablePlayback = MutableStateFlow<LocalPlaybackState>(LocalPlaybackState.Idle)
    val playbackState: StateFlow<LocalPlaybackState> = mutablePlayback.asStateFlow()
    val receivingIds: StateFlow<Set<String>> = mutableReceivingIds.asStateFlow()
    private val playerScope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var progressJob: Job? = null
    private var player: MediaPlayer? = null
    private var playingId: String? = null

    init { recordingsDir.mkdirs() }

    suspend fun refreshList(): List<RecordingItem> = withContext(Dispatchers.IO) {
        recordingsDir.mkdirs()
        val items = recordingsDir.listFiles { file -> file.name.endsWith(META_SUFFIX) }
            .orEmpty()
            .mapNotNull { readCatalog(it) }
            .sortedByDescending { it.localFile?.lastModified() ?: 0L }
        mutableRecordings.value = items
        items
    }

    /** Pulls and durably stores all available blocks until ESP reports a finalized recording. */
    suspend fun receiveUntilFinalized(recordingId: String) = recordingMutex(recordingId).withLock {
        validateId(recordingId)
        // A service request may have been queued just before the user deleted this recording.
        if (recordingId in deletedIds) return@withLock
        setReceiving(recordingId, true)
        try {
            val recoveredLimit = withContext(Dispatchers.IO) {
                val sidecar = readSidecar(recordingId)
                val pcm = pcmFile(recordingId)
                val storedBytes = sidecar?.optLong("bytes", 0L) ?: 0L
                val isLimit = RecordingByteLimit.needsRecovery(sidecar?.optString("state"), storedBytes, pcm.length())
                if (!isLimit || !pcm.isFile) false else {
                    val bytes = minOf(pcm.length(), MAX_RECORDING_BYTES).let { it - it % PCM_FRAME_BYTES }
                    val progress = LocalProgress(
                        recordingId,
                        sidecar?.optLong("next_sequence", 0L) ?: 0L,
                        bytes,
                        pcm,
                        sidecar?.optInt("sample_rate", AUDIO_SAMPLE_RATE) ?: AUDIO_SAMPLE_RATE,
                        sidecar?.optInt("channels", AUDIO_CHANNELS) ?: AUDIO_CHANNELS,
                    )
                    val stopConfirmed = confirmDeviceRecordingStopped(recordingId)
                    val warning = if (stopConfirmed) RECORDING_LIMIT_WARNING else RECORDING_LIMIT_STOP_UNCONFIRMED_WARNING
                    savePartialWav(recordingId, progress, progress.sampleRate, progress.channels, warning,
                        "limit_reached", "RECORDING_LIMIT_REACHED", stopConfirmed)
                    refreshList()
                    true
                }
            }
            if (recoveredLimit) return@withLock
            withContext(Dispatchers.IO) { receiveUntilFinalizedLocked(recordingId) }
        } finally {
            setReceiving(recordingId, false)
        }
    }

    fun isReceiving(recordingId: String): Boolean = recordingId in activeReceiveIds

    private fun setReceiving(id: String, active: Boolean) = synchronized(activeReceiveIds) {
        if (active) activeReceiveIds.add(id) else activeReceiveIds.remove(id)
        mutableReceivingIds.value = activeReceiveIds.toSet()
    }

    private suspend fun receiveUntilFinalizedLocked(recordingId: String) = withContext(Dispatchers.IO) {
        validateId(recordingId)
        if (hasLocalLimitedFile(recordingId)) {
            refreshList()
            return@withContext
        }
        if (hasLocalCompletedFile(recordingId)) {
            refreshList()
            return@withContext
        }
        var networkLostAt: Long? = null
        var backoff = POLL_INTERVAL_MS
        var initialMeta: RecordingMetadata? = try { api.recording(recordingId, METADATA_CONNECT_TIMEOUT_MS, METADATA_READ_TIMEOUT_MS) } catch (e: ProtocolException) {
            if (!e.isTransientNetworkFailure()) throw e
            null
        }
        while (initialMeta == null) {
            if (networkLostAt == null) networkLostAt = android.os.SystemClock.elapsedRealtime()
            if (android.os.SystemClock.elapsedRealtime() - networkLostAt >= NETWORK_RECOVERY_WINDOW_MS) {
                markIncomplete(recordingId, "网络中断超过设备音频缓存窗口，录音不完整")
                return@withContext
            }
            backoff = (backoff * 2).coerceAtMost(MAX_BACKOFF_MS)
            delay(backoff)
            try {
                initialMeta = api.recording(recordingId, METADATA_CONNECT_TIMEOUT_MS, METADATA_READ_TIMEOUT_MS)
                networkLostAt = null
                backoff = POLL_INTERVAL_MS
            } catch (e: ProtocolException) {
                if (!e.isTransientNetworkFailure()) throw e
            }
        }
        var meta: RecordingMetadata = initialMeta ?: throw ProtocolException("RECORDING_METADATA_INVALID", "录音元数据缺失")
        if (meta.id != recordingId || meta.sampleBits != 16 || meta.channels != 2 || meta.sampleRate <= 0) {
            markIncomplete(recordingId, "设备录音格式无法识别")
            return@withContext
        }
        if (hasVerifiedLocalCompletion(meta)) {
            refreshList()
            return@withContext
        }
        var local = try {
            prepareLocal(recordingId, meta)
        } catch (cancelled: kotlinx.coroutines.CancellationException) {
            throw cancelled
        } catch (e: Exception) {
            markIncomplete(recordingId, e.message ?: "Local recording checkpoint is invalid")
            refreshList()
            return@withContext
        }
        updateCatalog(recordingId, LocalRecordingState.RECEIVING, local.bytes, null, local.file, null)
        var metadataCheckedAt = android.os.SystemClock.elapsedRealtime()
        while (true) {
            val now = android.os.SystemClock.elapsedRealtime()
            if (now - metadataCheckedAt >= METADATA_REFRESH_MS) {
                try {
                    meta = api.recording(recordingId, METADATA_CONNECT_TIMEOUT_MS, METADATA_READ_TIMEOUT_MS)
                    metadataCheckedAt = android.os.SystemClock.elapsedRealtime()
                    networkLostAt = null
                    backoff = POLL_INTERVAL_MS
                } catch (e: ProtocolException) {
                    if (!e.isTransientNetworkFailure()) {
                        markIncomplete(recordingId, e.message ?: "无法读取录音状态")
                        return@withContext
                    }
                    if (networkLostAt == null) networkLostAt = now
                    if (now - networkLostAt >= NETWORK_RECOVERY_WINDOW_MS) {
                        markIncomplete(recordingId, "网络中断超过设备音频缓存窗口，录音不完整")
                        return@withContext
                    }
                    delay(backoff)
                    backoff = (backoff * 2).coerceAtMost(MAX_BACKOFF_MS)
                    continue
                }
            }
            if (local.nextSequence < meta.firstSequence) {
                markIncomplete(recordingId, "部分录音已超出设备的保留时间")
                return@withContext
            }
            if (meta.finalized && local.nextSequence >= meta.nextSequence) {
                val finalAck = try {
                    retryFinalAcknowledgement(recordingId, local.nextSequence)
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (e: Exception) {
                    markIncomplete(recordingId, e.message ?: "设备未确认录音结尾")
                    return@withContext
                }
                if (finalAck != null) {
                    try { local = persistChunk(recordingId, local, finalAck) }
                    catch (cancelled: kotlinx.coroutines.CancellationException) {
                        throw cancelled
                    } catch (e: Exception) {
                        markIncomplete(recordingId, e.message ?: "最后的音频块无法保存")
                        return@withContext
                    }
                    if (local.bytes >= MAX_RECORDING_BYTES) {
                        finishAtRecordingLimit(recordingId, local, meta.sampleRate, meta.channels)
                        return@withContext
                    }
                    continue
                }
                // The next-sequence request acknowledges all locally persisted blocks. Use this
                // metadata snapshot because ESP may recycle the recording slot after the ACK.
                if (meta.complete && meta.totalBytes == local.bytes && meta.nextSequence == local.nextSequence && meta.crc32 != null) {
                    finalizeWav(recordingId, meta, local)
                } else {
                    markIncomplete(recordingId, meta.error ?: "录音数据不完整")
                }
                refreshList()
                return@withContext
            }
            var chunk: AudioChunk? = null
            var readFailure: ProtocolException? = null
            var badChunkAttempts = 0
            var noData = false
            while (badChunkAttempts < CRC_RETRY_COUNT && chunk == null && readFailure == null && !noData) {
                try {
                    val maxBlocks = if (api.audioBatchSupported) RecordingByteLimit.MAX_AUDIO_BATCH_BLOCKS else 1
                    chunk = api.audioChunk(recordingId, local.nextSequence, AUDIO_CONNECT_TIMEOUT_MS, AUDIO_READ_TIMEOUT_MS, maxBlocks)
                    if (chunk != null) {
                        networkLostAt = null
                        backoff = POLL_INTERVAL_MS
                    } else noData = true
                } catch (e: ProtocolException) {
                    if (e.isTransientNetworkFailure()) {
                        val errorAt = android.os.SystemClock.elapsedRealtime()
                        if (networkLostAt == null) networkLostAt = errorAt
                        if (errorAt - networkLostAt >= NETWORK_RECOVERY_WINDOW_MS) {
                            markIncomplete(recordingId, "网络中断超过设备音频缓存窗口，录音不完整")
                            return@withContext
                        }
                        delay(backoff)
                        backoff = (backoff * 2).coerceAtMost(MAX_BACKOFF_MS)
                    }
                    else if (e.code == "AUDIO_CHUNK_INVALID" || e.code == "AUDIO_CRC_MISMATCH") badChunkAttempts++
                    else readFailure = e
                }
            }
            if (badChunkAttempts >= CRC_RETRY_COUNT) readFailure = ProtocolException("AUDIO_CRC_MISMATCH", "同一音频块多次校验失败")
            if (readFailure != null) {
                markIncomplete(recordingId, readFailure?.message ?: "音频接收失败")
                return@withContext
            }
            if (chunk != null) {
                try {
                    local = persistChunk(recordingId, local, chunk)
                } catch (cancelled: kotlinx.coroutines.CancellationException) {
                    throw cancelled
                } catch (e: Exception) {
                    markIncomplete(recordingId, e.message ?: "无法安全保存音频块")
                    return@withContext
                }
                if (local.bytes >= MAX_RECORDING_BYTES) {
                    finishAtRecordingLimit(recordingId, local, meta.sampleRate, meta.channels)
                    return@withContext
                }
                continue
            }
            // Keep metadata refresh on its own timer; empty responses must not reset it.
            delay(NO_DATA_WAIT_MS)
        }
    }

    suspend fun markReceiveInterrupted(recordingId: String) = withContext(Dispatchers.IO) {
        recordingMutex(recordingId).withLock {
            validateId(recordingId)
            val file = pcmFile(recordingId)
            if (file.exists()) {
                val saved = readSidecar(recordingId)
                val progress = LocalProgress(recordingId, saved?.optLong("next_sequence", 0L) ?: 0L, saved?.optLong("bytes", file.length()) ?: file.length(), file)
                persistSidecar(progress, "paused", null, "手机接收进程已中断，可在设备缓存保留时恢复")
                updateCatalog(recordingId, LocalRecordingState.PAUSED, progress.bytes, null, file, "接收中断")
            }
        }
    }

    suspend fun markReceiveFailure(recordingId: String, message: String) = withContext(Dispatchers.IO) {
        recordingMutex(recordingId).withLock {
            validateId(recordingId)
            if (!pcmFile(recordingId).exists() && !sidecarFile(recordingId).exists()) return@withLock
            markIncomplete(recordingId, message)
            refreshList()
        }
    }

    private suspend fun retryFinalAcknowledgement(id: String, sequence: Long): AudioChunk? {
        var last: Exception? = null
        repeat(FINAL_ACK_RETRIES) { index ->
            try {
                val maxBlocks = if (api.audioBatchSupported) RecordingByteLimit.MAX_AUDIO_BATCH_BLOCKS else 1
                return api.audioChunk(id, sequence, AUDIO_CONNECT_TIMEOUT_MS, AUDIO_READ_TIMEOUT_MS, maxBlocks)
            } catch (e: ProtocolException) {
                last = e
                if (!e.isTransientNetworkFailure()) throw e
                if (index + 1 < FINAL_ACK_RETRIES) delay((index + 1) * FINAL_ACK_BACKOFF_MS)
            }
        }
        throw last ?: ProtocolException("FINAL_ACK_FAILED", "设备未确认录音结尾")
    }

    suspend fun play(recordingId: String) = withContext(Dispatchers.Main) {
        validateId(recordingId)
        val item = refreshList().firstOrNull { it.id == recordingId }
        val file = item?.localFile?.takeIf { item.state == LocalRecordingState.COMPLETE && it.extension == "wav" }
            ?: item?.localFile?.takeIf { item.canPlay && it.extension == "wav" }
            ?: throw ProtocolException("RECORDING_NOT_PLAYABLE", "录音文件无法播放")
        releasePlayer()
        mutablePlayback.value = LocalPlaybackState.Preparing(recordingId)
        suspendCancellableCoroutine { continuation ->
            val next = MediaPlayer()
            player = next
            playingId = recordingId
            next.setOnPreparedListener { mp ->
                mp.start()
                mutablePlayback.value = LocalPlaybackState.Playing(recordingId, 0L, mp.duration.toLong())
                progressJob?.cancel()
                progressJob = playerScope.launch {
                    while (isActive && player === mp) {
                        delay(250L)
                        if (runCatching { mp.isPlaying }.getOrDefault(false)) {
                            mutablePlayback.value = LocalPlaybackState.Playing(recordingId, mp.currentPosition.toLong(), mp.duration.toLong())
                        }
                    }
                }
                if (continuation.isActive) continuation.resume(Unit)
            }
            next.setOnCompletionListener {
                mutablePlayback.value = LocalPlaybackState.Idle
                releasePlayer()
            }
            next.setOnErrorListener { _, what, extra ->
                mutablePlayback.value = LocalPlaybackState.Failed(recordingId, "音频播放失败（$what/$extra）")
                releasePlayer()
                if (continuation.isActive) continuation.resumeWithException(IllegalStateException("音频播放失败"))
                true
            }
            try {
                next.setDataSource(file.absolutePath)
                next.prepareAsync()
            } catch (e: Exception) {
                releasePlayer()
                mutablePlayback.value = LocalPlaybackState.Failed(recordingId, e.message ?: "无法打开录音")
                continuation.resumeWithException(e)
            }
            continuation.invokeOnCancellation { releasePlayer() }
        }
    }

    suspend fun pausePlayback() = withContext(Dispatchers.Main) {
        val mp = player ?: return@withContext
        if (mp.isPlaying) {
            mp.pause()
            mutablePlayback.value = LocalPlaybackState.Paused(playingId.orEmpty(), mp.currentPosition.toLong(), mp.duration.toLong())
        }
    }

    suspend fun resumePlayback() = withContext(Dispatchers.Main) {
        val mp = player ?: return@withContext
        mp.start()
        mutablePlayback.value = LocalPlaybackState.Playing(playingId.orEmpty(), mp.currentPosition.toLong(), mp.duration.toLong())
    }

    suspend fun seekPlayback(positionMs: Long) = withContext(Dispatchers.Main) {
        val mp = player ?: return@withContext
        val target = positionMs.coerceIn(0L, mp.duration.toLong()).coerceAtMost(Int.MAX_VALUE.toLong()).toInt()
        mp.seekTo(target)
        mutablePlayback.value = if (mp.isPlaying) LocalPlaybackState.Playing(playingId.orEmpty(), target.toLong(), mp.duration.toLong())
        else LocalPlaybackState.Paused(playingId.orEmpty(), target.toLong(), mp.duration.toLong())
    }

    suspend fun stopPlayback() = withContext(Dispatchers.Main) { releasePlayer(); mutablePlayback.value = LocalPlaybackState.Idle }

    suspend fun export(recordingId: String, destination: Uri, resolver: ContentResolver = appContext.contentResolver) =
        recordingMutex(recordingId).withLock {
            withContext(Dispatchers.IO) {
                validateId(recordingId)
                val item = refreshList().firstOrNull { it.id == recordingId }
                val source = item?.localFile?.takeIf { it.extension == "wav" && it.isFile && (item.state == LocalRecordingState.COMPLETE || item.canPlay) }
                    ?: throw ProtocolException("RECORDING_NOT_PLAYABLE", "录音文件无法导出")
                if (destination.scheme.equals("file", ignoreCase = true) && !destination.path.isNullOrBlank()) {
                    val target = File(destination.path!!)
                    if (target.canonicalFile == source.canonicalFile) {
                        throw ProtocolException("EXPORT_SOURCE_EQUALS_DESTINATION", "另存位置不能是原录音文件")
                    }
                }
                resolver.openOutputStream(destination, "w")?.use { output ->
                    source.inputStream().use { input -> input.copyTo(output, 32 * 1024) }
                } ?: throw ProtocolException("EXPORT_FAILED", "无法打开导出位置")
            }
        }

    suspend fun delete(recordingId: String) {
        val lock = recordingMutex(recordingId)
        if (!lock.tryLock()) throw ProtocolException("RECORDING_BUSY", "录音正在接收或导出，请稍后重试")
        try {
            validateId(recordingId)
            withContext(Dispatchers.Main) {
                if (playingId == recordingId) stopPlayback()
            }
            withContext(Dispatchers.IO) {
                try {
                    deleteRecordingFiles(recordingsDir, recordingId)
                    deletedIds.add(recordingId)
                } finally {
                    refreshList()
                }
            }
        } finally {
            lock.unlock()
        }
    }

    private suspend fun prepareLocal(id: String, meta: RecordingMetadata): LocalProgress {
        val part = pcmFile(id)
        val saved = readSidecar(id)
        val sameSession = saved?.optString("recording_id") == id
        val nextSeq = if (sameSession) saved?.optLong("next_sequence", meta.firstSequence) ?: meta.firstSequence else meta.firstSequence
        val savedBytes = if (sameSession) saved?.optLong("bytes", 0L) ?: 0L else 0L
        val existed = part.exists()
        if (!existed) part.createNewFile()
        val actualLength = if (existed) part.length() else 0L
        val safeSavedBytes = if (existed && sameSession) {
            val recovery = RecordingCheckpointRecovery.restore(savedBytes, actualLength)
            if (!recovery.canResume) throw ProtocolException("AUDIO_CHECKPOINT_INVALID", "Invalid local checkpoint length")
            recovery.bytesToKeep
        } else {
            if (actualLength > 0L) throw ProtocolException("AUDIO_CHECKPOINT_MISSING", "Local PCM has no checkpoint")
            0L
        }
        val safeNextSequence = if (existed && sameSession) nextSeq else meta.firstSequence
        if (safeNextSequence < 0L || safeNextSequence < meta.firstSequence) {
            throw ProtocolException("AUDIO_SEQUENCE_GAP", "Local audio is older than the ESP retention window")
        }
        RandomAccessFile(part, "rw").use { file ->
            if (file.length() != safeSavedBytes) file.setLength(safeSavedBytes)
            file.fd.sync()
        }
        val progress = LocalProgress(id, safeNextSequence, safeSavedBytes, part, meta.sampleRate, meta.channels)
        persistSidecar(progress, "receiving", null, null)
        return progress
    }

    private fun persistChunk(id: String, prior: LocalProgress, chunk: AudioChunk): LocalProgress {
        val checkpoint = try {
            RecordingChunkCheckpointing.validateAndAdvance(
                prior.nextSequence, prior.bytes, chunk.sequence, chunk.offset, chunk.blockCount, chunk.bytes, chunk.crc32,
            )
        } catch (e: IllegalArgumentException) {
            val code = if (e.message?.contains("CRC") == true) "AUDIO_CRC_MISMATCH" else "AUDIO_SEQUENCE_MISMATCH"
            throw ProtocolException(code, e.message ?: "Invalid audio batch", e)
        }
        val next = prior.copy(nextSequence = checkpoint.nextSequence, bytes = checkpoint.totalBytes)
        RandomAccessFile(prior.file, "rw").use { file ->
            if (file.length() != prior.bytes) throw ProtocolException("AUDIO_FILE_OFFSET_MISMATCH", "Local PCM length does not match checkpoint")
            file.seek(prior.bytes)
            file.write(chunk.bytes, 0, checkpoint.acceptedBytes)
            RecordingCheckpointCommit.commit(
                syncPcm = { file.fd.sync() },
                persistCheckpoint = {
                    persistSidecar(next, if (next.bytes >= MAX_RECORDING_BYTES) "limit_reached" else "receiving", null,
                        if (next.bytes >= MAX_RECORDING_BYTES) RECORDING_LIMIT_WARNING else null)
                },
            )
        }
        updateCatalog(id, LocalRecordingState.RECEIVING, next.bytes, null, prior.file, null)
        return next
    }

    private suspend fun finishAtRecordingLimit(id: String, progress: LocalProgress, sampleRate: Int, channels: Int) {
        val stopConfirmed = confirmDeviceRecordingStopped(id)
        val warning = if (stopConfirmed) RECORDING_LIMIT_WARNING else RECORDING_LIMIT_STOP_UNCONFIRMED_WARNING
        savePartialWav(id, progress, sampleRate, channels, warning, "limit_reached", "RECORDING_LIMIT_REACHED", stopConfirmed)
        refreshList()
    }

    private suspend fun confirmDeviceRecordingStopped(id: String): Boolean = try {
        val status = api.status()
        // A recovered local file must never stop a newer segment on the device.
        if (status.recordingId == id && status.recordEnabled) {
            api.control(PlaybackAction.RECORDING, musicId = status.musicId, enabled = false)
        }
        true
    } catch (cancelled: kotlinx.coroutines.CancellationException) {
        throw cancelled
    } catch (_: Exception) {
        false
    }

    private suspend fun finalizeWav(id: String, meta: RecordingMetadata, progress: LocalProgress) {
        val part = progress.file
        if (meta.sampleBits != 16 || meta.channels != 2 || meta.sampleRate <= 0 || meta.totalBytes < 0 || meta.totalBytes > MAX_RIFF_DATA_BYTES) {
            markIncomplete(id, "WAV 参数或录音长度超出支持范围")
            return
        }
        if (progress.bytes != meta.totalBytes || progress.bytes % PCM_FRAME_BYTES != 0L || meta.crc32 == null || crc32File(part) != meta.crc32) {
            markIncomplete(id, "录音文件与设备记录不一致")
            return
        }
        val durationUs = (progress.bytes * 1_000_000L) / (meta.sampleRate.toLong() * PCM_FRAME_BYTES)
        val wav = wavFile(id)
        val temp = File(recordingsDir, "$id.wav.tmp")
        FileOutputStream(temp).use { output ->
            output.write(PcmWavHeader.create(progress.bytes, meta.sampleRate, meta.channels))
            part.inputStream().use { input -> input.copyTo(output, 64 * 1024) }
            output.fd.sync()
        }
        Os.rename(temp.absolutePath, wav.absolutePath)
        part.delete()
        persistSidecar(progress, "complete", durationUs, null, meta.crc32)
        updateCatalog(id, LocalRecordingState.COMPLETE, progress.bytes, durationUs, wav, null)
    }

    private fun hasVerifiedLocalCompletion(meta: RecordingMetadata): Boolean {
        if (!meta.finalized || !meta.complete || meta.crc32 == null || meta.totalBytes < 0) return false
        val sidecar = readSidecar(meta.id) ?: return false
        val wav = wavFile(meta.id)
        return sidecar.optString("state") == "complete" && wav.isFile &&
            sidecar.optLong("bytes", -1L) == meta.totalBytes &&
            sidecar.optLong("next_sequence", -1L) == meta.nextSequence &&
            sidecar.optLong("final_crc32", -1L) == meta.crc32 &&
            wav.length() == meta.totalBytes + WAV_HEADER_BYTES
    }

    private fun hasLocalCompletedFile(id: String): Boolean {
        val sidecar = readSidecar(id) ?: return false
        val wav = wavFile(id)
        val bytes = sidecar.optLong("bytes", -1L)
        val crc = sidecar.optLong("final_crc32", -1L)
        return sidecar.optString("state") == "complete" && wav.isFile && bytes >= 0 &&
            crc in 0..0xFFFFFFFFL && wav.length() == bytes + WAV_HEADER_BYTES
    }

    private suspend fun markIncomplete(id: String, reason: String) {
        val file = pcmFile(id)
        val saved = readSidecar(id)
        val bytes = minOf(file.length(), MAX_RECORDING_BYTES).let { it - it % PCM_FRAME_BYTES }
        val progress = LocalProgress(id, saved?.optLong("next_sequence", 0L) ?: 0L, bytes, file,
            saved?.optInt("sample_rate", AUDIO_SAMPLE_RATE) ?: AUDIO_SAMPLE_RATE,
            saved?.optInt("channels", AUDIO_CHANNELS) ?: AUDIO_CHANNELS)
        val errorCode = reason.takeIf { it in setOf("BUFFER_OVERFLOW", "I2S_DMA_OVERFLOW", "I2S_READ_ERROR", "I2S_FRAME_MISALIGNED", "NO_AUDIO") }
        savePartialWav(id, progress, progress.sampleRate, progress.channels, reason, "incomplete", errorCode)
    }

    private suspend fun savePartialWav(id: String, progress: LocalProgress, sampleRate: Int, channels: Int, reason: String, state: String, errorCode: String? = null, stopConfirmed: Boolean? = null) {
        if (progress.bytes <= 0L || sampleRate <= 0 || channels !in 1..2 || progress.bytes > MAX_RIFF_DATA_BYTES) {
            persistSidecar(progress, state, null, reason, errorCode = errorCode, stopConfirmed = stopConfirmed)
            updateCatalog(id, LocalRecordingState.INCOMPLETE, progress.bytes, null, progress.file.takeIf(File::exists), reason, errorCode, stopConfirmed)
            return
        }
        RandomAccessFile(progress.file, "rw").use { file -> if (file.length() != progress.bytes) file.setLength(progress.bytes) }
        val wav = wavFile(id)
        val temp = File(recordingsDir, "$id.wav.tmp")
        FileOutputStream(temp).use { output ->
            output.write(PcmWavHeader.create(progress.bytes, sampleRate, channels))
            progress.file.inputStream().use { input -> input.copyTo(output, 64 * 1024) }
            output.fd.sync()
        }
        Os.rename(temp.absolutePath, wav.absolutePath)
        progress.file.delete()
        val frameBytes = channels * (PCM_FRAME_BYTES / AUDIO_CHANNELS)
        val durationUs = progress.bytes * 1_000_000L / (sampleRate.toLong() * frameBytes)
        val wavProgress = progress.copy(file = wav)
        persistSidecar(wavProgress, state, durationUs, reason, errorCode = errorCode, stopConfirmed = stopConfirmed)
        updateCatalog(id, LocalRecordingState.INCOMPLETE, progress.bytes, durationUs, wav, reason, errorCode, stopConfirmed)
    }

    private fun hasLocalLimitedFile(id: String): Boolean {
        val sidecar = readSidecar(id) ?: return false
        val wav = wavFile(id)
        return sidecar.optString("state") == "limit_reached" && wav.isFile &&
            wav.length() == sidecar.optLong("bytes", -1L) + WAV_HEADER_BYTES
    }

    private fun persistSidecar(progress: LocalProgress, state: String, durationUs: Long?, error: String?, finalCrc32: Long? = null, errorCode: String? = null, stopConfirmed: Boolean? = null) {
        val json = JSONObject()
            .put("recording_id", progress.id)
            .put("next_sequence", progress.nextSequence)
            .put("bytes", progress.bytes)
            .put("sample_rate", progress.sampleRate)
            .put("channels", progress.channels)
            .put("state", state)
        if (durationUs != null) json.put("duration_us", durationUs)
        if (error != null) json.put("error", error)
        if (errorCode != null) json.put("error_code", errorCode)
        if (stopConfirmed != null) json.put("stop_confirmed", stopConfirmed)
        if (finalCrc32 != null) json.put("final_crc32", finalCrc32)
        val atomic = AtomicFile(sidecarFile(progress.id))
        val stream = atomic.startWrite()
        var finishStarted = false
        try {
            stream.write(json.toString().toByteArray(Charsets.UTF_8))
            stream.fd.sync()
            // After finishWrite starts the stream may be closed and failWrite is unsafe.
            finishStarted = true
            atomic.finishWrite(stream)
            verifyCommittedSidecar(atomic, progress, state)
            val directoryFd = Os.open(recordingsDir.absolutePath, OsConstants.O_RDONLY, 0)
            try {
                Os.fsync(directoryFd)
            } finally {
                Os.close(directoryFd)
            }
        } catch (e: Exception) {
            if (!finishStarted) runCatching { atomic.failWrite(stream) }
            throw ProtocolException("SIDECAR_FAILED", "无法可靠提交录音进度", e)
        }
    }

    private fun verifyCommittedSidecar(atomic: AtomicFile, progress: LocalProgress, state: String) {
        val committed = atomic.openRead().bufferedReader(Charsets.UTF_8).use { JSONObject(it.readText()) }
        if (committed.optString("recording_id") != progress.id ||
            !committed.has("next_sequence") || committed.getLong("next_sequence") != progress.nextSequence ||
            !committed.has("bytes") || committed.getLong("bytes") != progress.bytes ||
            committed.optString("state") != state
        ) {
            throw ProtocolException("SIDECAR_VERIFY_FAILED", "录音进度文件提交校验失败")
        }
    }

    private fun updateCatalog(id: String, state: LocalRecordingState, bytes: Long, durationUs: Long?, file: File?, error: String?, errorCode: String? = null, stopConfirmed: Boolean? = null) {
        val playable = file?.extension == "wav" && file.isFile && (state == LocalRecordingState.COMPLETE || error != null)
        val item = RecordingItem(id, file?.name ?: "$id.partial", state, bytes, durationUs, file, error, playable, errorCode, state == LocalRecordingState.COMPLETE || playable, stopConfirmed)
        mutableRecordings.value = (mutableRecordings.value.filterNot { it.id == id } + item).sortedByDescending { it.localFile?.lastModified() ?: 0L }
    }

    private fun readCatalog(sidecar: File): RecordingItem? = runCatching {
        val json = AtomicFile(sidecar).openRead().bufferedReader(Charsets.UTF_8).use { JSONObject(it.readText()) }
        val id = json.getString("recording_id")
        validateId(id)
        var state = when (json.optString("state")) {
            "complete" -> LocalRecordingState.COMPLETE
            "paused" -> LocalRecordingState.PAUSED
            "incomplete", "limit_reached" -> LocalRecordingState.INCOMPLETE
            else -> LocalRecordingState.RECEIVING
        }
        val wav = wavFile(id)
        val part = pcmFile(id)
        val stateName = json.optString("state")
        val local = if (wav.isFile && stateName in setOf("complete", "incomplete", "limit_reached")) wav else part.takeIf(File::exists)
        val error = if (stateName == "limit_reached" && !json.optBoolean("stop_confirmed", false)) {
            RECORDING_LIMIT_STOP_UNCONFIRMED_WARNING
        } else json.optString("error").takeIf(String::isNotBlank)
        if (state == LocalRecordingState.COMPLETE && local == null) state = LocalRecordingState.INCOMPLETE
        val canPlay = local?.extension == "wav" && local.isFile && (stateName == "complete" || stateName == "incomplete" || stateName == "limit_reached")
        RecordingItem(id, local?.name ?: "$id.partial", state, json.optLong("bytes", 0L), json.optLong("duration_us").takeIf { json.has("duration_us") }, local,
            error ?: if (state == LocalRecordingState.INCOMPLETE && !wav.isFile && stateName == "complete") "录音文件缺失，无法播放或导出" else null,
            canPlay, if (stateName == "limit_reached") "RECORDING_LIMIT_REACHED" else json.optString("error_code").takeIf(String::isNotBlank), state == LocalRecordingState.COMPLETE || canPlay,
            if (json.has("stop_confirmed")) json.optBoolean("stop_confirmed") else null)
    }.getOrNull()

    private fun crc32File(file: File): Long {
        val crc = CRC32()
        file.inputStream().use { input ->
            val buffer = ByteArray(32 * 1024)
            while (true) {
                val n = input.read(buffer)
                if (n < 0) break
                crc.update(buffer, 0, n)
            }
        }
        return crc.value
    }

    private fun ProtocolException.isTransientNetworkFailure(): Boolean =
        code in RETRYABLE_AUDIO_ERRORS || httpStatus == 408 || httpStatus == 429 || (httpStatus != null && httpStatus in 500..599)

    private fun readSidecar(id: String): JSONObject? = runCatching {
        AtomicFile(sidecarFile(id)).openRead().bufferedReader(Charsets.UTF_8).use { JSONObject(it.readText()) }
    }.getOrNull()

    private fun releasePlayer() {
        runCatching { player?.setOnPreparedListener(null) }
        runCatching { player?.setOnCompletionListener(null) }
        runCatching { player?.setOnErrorListener(null) }
        runCatching { player?.release() }
        player = null
        playingId = null
    }

    private fun validateId(id: String) {
        if (id.isBlank() || id.length > 64 || id.any { !(it.isLetterOrDigit() || it == '-' || it == '_') }) {
            throw ProtocolException("RECORDING_ID_INVALID", "录音编号格式无效")
        }
    }

    private fun recordingMutex(id: String): Mutex = synchronized(recordingLocks) {
        recordingLocks.getOrPut(id) { Mutex() }
    }

    private fun pcmFile(id: String) = File(recordingsDir, "$id.pcm.part")
    private fun wavFile(id: String) = File(recordingsDir, "$id.wav")
    private fun sidecarFile(id: String) = File(recordingsDir, "$id$META_SUFFIX")
    private data class LocalProgress(
        val id: String,
        val nextSequence: Long,
        val bytes: Long,
        val file: File,
        val sampleRate: Int = AUDIO_SAMPLE_RATE,
        val channels: Int = AUDIO_CHANNELS,
    )

    companion object {
        private val recordingLocks = mutableMapOf<String, Mutex>()
        private val activeReceiveIds = ConcurrentHashMap.newKeySet<String>()
        private val deletedIds = ConcurrentHashMap.newKeySet<String>()
        private val mutableReceivingIds = MutableStateFlow<Set<String>>(emptySet())
        private const val META_SUFFIX = ".meta.json"
        private const val POLL_INTERVAL_MS = 100L
        private const val NO_DATA_WAIT_MS = 50L
        private const val METADATA_REFRESH_MS = 1000L
        private const val METADATA_CONNECT_TIMEOUT_MS = 2500
        private const val METADATA_READ_TIMEOUT_MS = 2500
        private const val AUDIO_CONNECT_TIMEOUT_MS = 2000
        private const val AUDIO_READ_TIMEOUT_MS = 3000
        private const val NETWORK_RECOVERY_WINDOW_MS = 12_000L
        private const val MAX_BACKOFF_MS = 1500L
        private const val PCM_FRAME_BYTES = 4
        private const val AUDIO_SAMPLE_RATE = 44_100
        private const val AUDIO_CHANNELS = 2
        private const val MAX_RECORDING_BYTES = RecordingByteLimit.MAX_BYTES
        private const val RECORDING_LIMIT_WARNING = "录音已达到 100 MiB 上限并停止，已录制部分可播放和导出"
        private const val RECORDING_LIMIT_STOP_UNCONFIRMED_WARNING = "录音缓存已达 100 MiB，手机已停止接收；设备停止未确认，请重连后关闭录音。已保存部分可播放和导出"
        private const val MAX_RIFF_DATA_BYTES = 0xFFFFFFFFL - 36L
        private const val WAV_HEADER_BYTES = 44L
        private const val CRC_RETRY_COUNT = 3
        private const val FINAL_ACK_RETRIES = 3
        private const val FINAL_ACK_BACKOFF_MS = 250L
        private val RETRYABLE_AUDIO_ERRORS = setOf("NETWORK_IO", "NETWORK_LOST", "RECEIVE_TIMEOUT")
    }
}

internal fun recordingFilesForDeletion(recordingsDir: File, id: String): List<File> {
    require(id.isNotBlank() && id.length <= 64 && id.all { it.isLetterOrDigit() || it == '-' || it == '_' }) {
        "Invalid recording ID"
    }
    val root = recordingsDir.canonicalFile
    val metadata = File(root, "$id.meta.json")
    val candidates = listOf(
        File(root, "$id.wav"), File(root, "$id.pcm.part"), File(root, "$id.wav.tmp"),
        File("${metadata.absolutePath}.bak"), File("${metadata.absolutePath}.new"), metadata,
    )
    require(candidates.all { it.canonicalFile.parentFile == root }) { "Recording path escapes its directory" }
    return candidates
}

/** Keeps the catalog until data cleanup succeeds, so a failed deletion remains visible. */
internal fun deleteRecordingFiles(recordingsDir: File, id: String) {
    val files = recordingFilesForDeletion(recordingsDir, id)
    var failed = false
    files.dropLast(1).forEach { file ->
        if (file.exists() && (!file.isFile || !file.delete())) failed = true
    }
    val metadata = files.last()
    if (!failed && metadata.exists() && (!metadata.isFile || !metadata.delete())) failed = true
    if (failed) throw java.io.IOException("无法删除录音文件")
}

internal object PcmWavHeader {
    fun create(dataBytes: Long, sampleRate: Int, channels: Int): ByteArray {
        require(dataBytes >= 0 && dataBytes <= 0xFFFFFFFFL - 36L) { "WAV data length is out of range" }
        require(sampleRate > 0 && channels in 1..2) { "WAV format is invalid" }
        val out = ByteArray(44)
        fun ascii(at: Int, value: String) = value.toByteArray(Charsets.US_ASCII).copyInto(out, at)
        fun le16(at: Int, value: Int) { out[at] = value.toByte(); out[at + 1] = (value ushr 8).toByte() }
        fun le32(at: Int, value: Long) { for (i in 0..3) out[at + i] = (value ushr (8 * i)).toByte() }
        val byteRate = sampleRate.toLong() * channels * 2L
        ascii(0, "RIFF"); le32(4, dataBytes + 36L); ascii(8, "WAVE")
        ascii(12, "fmt "); le32(16, 16); le16(20, 1); le16(22, channels)
        le32(24, sampleRate.toLong()); le32(28, byteRate); le16(32, channels * 2); le16(34, 16)
        ascii(36, "data"); le32(40, dataBytes)
        return out
    }
}
