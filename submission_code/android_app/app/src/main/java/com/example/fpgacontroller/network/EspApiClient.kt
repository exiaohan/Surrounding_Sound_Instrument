package com.example.fpgacontroller.network

import android.net.Network
import com.example.fpgacontroller.midi.SmfParser
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.io.ByteArrayOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID
import java.util.zip.CRC32

fun interface NetworkProvider { fun currentNetwork(): Network? }

data class AudioChunk(val sequence: Long, val offset: Long, val crc32: Long, val bytes: ByteArray, val blockCount: Int = 1)

class EspApiClient(
    private val networkProvider: NetworkProvider,
    private val host: String = "192.168.4.1",
    private val controlPort: Int = 80,
    private val audioPortProvider: () -> Int = { 8081 },
) {
    @Volatile var audioBatchSupported: Boolean = false
        private set

    fun resetSession(bootId: String?, audioBatchSupported: Boolean = false) {
        lastKnownBootId = bootId?.takeIf(String::isNotBlank)
        this.audioBatchSupported = audioBatchSupported
    }

    suspend fun getInfo(): DeviceInfo = withContext(Dispatchers.IO) {
        DeviceInfo.parse(jsonRequest("GET", control("/api/info")))
    }

    suspend fun upload(payload: ByteArray, requestId: String = UUID.randomUUID().toString()): UploadResult =
        withContext(Dispatchers.IO) {
            validateRequestId(requestId)
            val info = getInfo()
            if (!info.capabilities.midi) throw ProtocolException("CAPABILITY_UNAVAILABLE", "设备不支持 MIDI 播放")
            if (payload.size >= 4 && payload[0] == 'F'.code.toByte() && payload[1] == 'P'.code.toByte() &&
                payload[2] == 'M'.code.toByte() && payload[3] == '3'.code.toByte() && !info.capabilities.extendedMidi) {
                throw ProtocolException("EXTENDED_MIDI_UNAVAILABLE", "请更新设备软件后播放包含系统指令的曲目")
            }
            if (payload.isEmpty() || payload.size > info.maxFileSize || payload.size > MAX_FPM2_BYTES) {
                throw ProtocolException("FILE_SIZE_INVALID", "音乐数据超出设备允许范围")
            }
            val fileCrc = crc32(payload)
            val createBody = JSONObject().put("size", payload.size).put("crc32", fileCrc).put("request_id", requestId)
            val session = retrySameRequest(3) { jsonRequest("POST", control("/api/v2/uploads"), createBody) }
            val uploadId = session.optString("upload_id")
            if (uploadId.isBlank()) throw ProtocolException("UPLOAD_ID_MISSING", "设备未返回上传会话编号")
            val safeUploadId = pathSegment(uploadId)
            var commitAccepted = false
            try {
                var offset = 0
                var index = 0
                while (offset < payload.size) {
                    if (index % 32 == 0) ensureBoot(info.bootId)
                    val length = minOf(info.chunkSize, payload.size - offset)
                    val part = payload.copyOfRange(offset, offset + length)
                    val expectedEnd = offset + length
                    var accepted = false
                    var attempts = 0
                    while (!accepted && attempts < 4) {
                        attempts++
                        val status = try {
                            jsonRequest("GET", control("/api/v2/uploads/$safeUploadId"))
                        } catch (e: Exception) {
                            if (!e.isRetryable()) throw e
                            null
                        }
                        val received = status?.optInt("received", -1) ?: -1
                        when {
                            received == expectedEnd -> accepted = true
                            received == offset || received < 0 -> {
                                try {
                                    val headers = mapOf("X-Offset" to offset.toString(), "X-CRC32" to crc32(part).toString())
                                    val response = request("PUT", control("/api/v2/uploads/$safeUploadId/chunks/$index"), part, headers)
                                    if (response.code !in 200..299) throw response.asException()
                                    val chunkAck = parseJson(response.body)
                                    if (chunkAck.optInt("received", -1) != expectedEnd) {
                                        throw ProtocolException("UPLOAD_ACK_MISMATCH", "设备确认的上传偏移不匹配")
                                    }
                                    accepted = true
                                } catch (e: Exception) {
                                    if (!e.isRetryable() || attempts == 4) throw e
                                }
                            }
                            else -> throw ProtocolException("UPLOAD_OFFSET_CONFLICT", "设备上传偏移与本地数据不一致")
                        }
                    }
                    if (!accepted) throw ProtocolException("UPLOAD_RETRY_EXHAUSTED", "上传块多次失败")
                    offset = expectedEnd
                    index++
                }
                ensureBoot(info.bootId)
                val commitRequestId = UUID.randomUUID().toString()
                val committed = retrySameRequest(3) {
                    jsonRequest("POST", control("/api/v2/uploads/$safeUploadId/commit"), JSONObject().put("request_id", commitRequestId))
                }
                commitAccepted = true
                val musicId = committed.optString("music_id")
                if (musicId.isBlank()) throw ProtocolException("MUSIC_ID_MISSING", "设备未确认曲目就绪")
                UploadResult(uploadId, musicId, payload.size, fileCrc)
            } catch (e: Exception) {
                if (!commitAccepted) {
                    val cleaned = runCatching { deleteUploadBlocking(safeUploadId) }.isSuccess
                    if (!cleaned) {
                        throw ProtocolException(
                            "UPLOAD_SESSION_MAY_REMAIN",
                            "上传失败，设备会在 120 秒内自动清理未完成的上传。${e.message ?: ""}",
                            e,
                        )
                    }
                }
                throw e
            }
        }

    suspend fun control(
        action: PlaybackAction,
        musicId: String = "",
        targetUs: Long? = null,
        volume: Int? = null,
        muted: Boolean? = null,
        enabled: Boolean? = null,
        reverb: Int? = null,
        requestId: String = UUID.randomUUID().toString(),
    ): JSONObject = withContext(Dispatchers.IO) {
        validateRequestId(requestId)
        val path = when (action) {
            PlaybackAction.PLAY -> "/api/v2/playback"
            PlaybackAction.PAUSE -> "/api/v2/playback/pause"
            PlaybackAction.RESUME -> "/api/v2/playback/resume"
            PlaybackAction.STOP -> "/api/v2/playback/reset"
            PlaybackAction.SEEK -> "/api/v2/playback/seek"
            PlaybackAction.VOLUME -> "/api/v2/volume"
            PlaybackAction.REVERB -> "/api/v2/reverb"
            PlaybackAction.RECORDING -> "/api/v2/recording"
        }
        val body = JSONObject().put("request_id", requestId).put("music_id", musicId.takeIf(String::isNotBlank) ?: JSONObject.NULL)
        when (action) {
            PlaybackAction.SEEK -> body.put("target_us", targetUs ?: throw ProtocolException("TARGET_REQUIRED", "跳转时间缺失"))
            PlaybackAction.VOLUME -> {
                val v = volume ?: throw ProtocolException("VOLUME_REQUIRED", "音量缺失")
                if (v !in 0..100) throw ProtocolException("VOLUME_INVALID", "音量范围应为 0–100")
                body.put("volume", v).put("muted", muted ?: false)
            }
            PlaybackAction.RECORDING -> body.put("enabled", enabled ?: throw ProtocolException("ENABLED_REQUIRED", "录音状态缺失"))
            PlaybackAction.REVERB -> {
                val value = reverb ?: throw ProtocolException("REVERB_REQUIRED", "混响值缺失")
                if (value !in 0..100) throw ProtocolException("REVERB_INVALID", "混响范围应为 0–100")
                body.put("reverb", value)
            }
            else -> Unit
        }
        val json = retrySameRequest(3) { jsonRequest("POST", control(path), body) }
        val boot = json.optString("boot_id")
        if (boot.isNotBlank()) lastKnownBootId = boot
        json
    }

    suspend fun deleteUpload(uploadId: String) = withContext(Dispatchers.IO) {
        deleteUploadBlocking(pathSegment(uploadId))
    }

    suspend fun status(): PlaybackStatus = withContext(Dispatchers.IO) {
        val parsed = PlaybackStatus.parse(jsonRequest("GET", control("/api/v2/status")))
        val expected = lastKnownBootId
        if (expected != null && parsed.bootId != expected) throw ProtocolException("DEVICE_REBOOTED", "设备已重启，请重新连接")
        lastKnownBootId = parsed.bootId
        parsed
    }

    /** Starts an asynchronous SD-to-RAM resource preparation job. The returned status is only
     * an acknowledgement; callers must poll status() until the exact manifest reports ready. */
    suspend fun prepareResources(
        musicId: String,
        catalogId: Int,
        resourceIds: List<Int>,
        requestId: String = UUID.randomUUID().toString(),
        sampleIds: List<Int> = emptyList(),
        sampleCrc32: Long = 0L,
        planFlags: Int = 0,
    ): PlaybackStatus = withContext(Dispatchers.IO) {
        validateRequestId(requestId)
        if (musicId.isBlank() || musicId.any { !(it.isLetterOrDigit() || it == '-' || it == '_') })
            throw ProtocolException("MUSIC_ID_INVALID", "曲目标识无效")
        if (catalogId !in 1..16383 || resourceIds.size > 32 ||
            resourceIds != resourceIds.distinct().sorted() || resourceIds.any { it !in 0..16383 } ||
            sampleIds.size > 16383 || sampleIds != sampleIds.distinct().sorted() ||
            sampleIds.any { it !in 0..16383 } || planFlags !in 0..127 || sampleCrc32 !in 0..0xffffffffL ||
            (catalogId == 4 && sampleCrc32 != com.example.fpgacontroller.midi.SampleResourceCatalog.sampleCrc32(sampleIds)))
            throw ProtocolException("RESOURCE_MANIFEST_INVALID", "音色清单无效")
        val info = getInfo()
        val expectedBoot = lastKnownBootId
        if (expectedBoot != null && info.bootId != expectedBoot)
            throw ProtocolException("DEVICE_REBOOTED", "设备已重启，请重新连接")
        if (!info.capabilities.resourcePrepare)
            throw ProtocolException("RESOURCE_PREPARATION_UNAVAILABLE", "当前设备软件不支持音色准备")
        val body = JSONObject().put("request_id", requestId).put("music_id", musicId)
            .put("catalog_id", catalogId).put("resource_ids", resourceIds.joinToString(","))
        if (catalogId == 4) body.put("sample_ids", sampleIds.joinToString(","))
            .put("sample_crc32", sampleCrc32.toString(16).padStart(8, '0'))
            .put("plan_flags", planFlags)
        val json = retrySameRequest(3) { jsonRequest("POST", control("/api/v2/resources/prepare"), body) }
        val parsed = PlaybackStatus.parse(json)
        if (parsed.bootId.isNotBlank()) lastKnownBootId = parsed.bootId
        parsed
    }

    /**
     * Loads [plan] (one CH15 timbre, all keys) into the 138K and selects it on CH15 for a MIDI
     * keyboard; no song is needed. Asynchronous like [prepareResources]: poll status() until
     * resources_music_id is "live-ch15" and resources_state is ready.
     */
    suspend fun setLiveCh15(
        plan: com.example.fpgacontroller.midi.SampleResourcePlan,
        timbre: com.example.fpgacontroller.midi.PcmTimbre,
        requestId: String = UUID.randomUUID().toString(),
    ): PlaybackStatus = withContext(Dispatchers.IO) {
        validateRequestId(requestId)
        val info = getInfo()
        val expectedBoot = lastKnownBootId
        if (expectedBoot != null && info.bootId != expectedBoot)
            throw ProtocolException("DEVICE_REBOOTED", "设备已重启，请重新连接")
        if (!info.capabilities.resourcePrepare)
            throw ProtocolException("RESOURCE_PREPARATION_UNAVAILABLE", "当前设备软件不支持音色准备")
        val body = JSONObject().put("request_id", requestId)
            .put("resource_ids", plan.wireIds).put("sample_ids", plan.wireSampleIds)
            .put("sample_crc32", plan.sampleCrc32Hex).put("plan_flags", plan.flags)
            .put("bank_msb", timbre.bankMsb).put("bank_lsb", timbre.bankLsb).put("program", timbre.program)
        val json = retrySameRequest(3) { jsonRequest("POST", control("/api/v2/ch15/live"), body) }
        val parsed = PlaybackStatus.parse(json)
        if (parsed.bootId.isNotBlank()) lastKnownBootId = parsed.bootId
        parsed
    }

    /** Configure one of the two FM timbres. MIDI channel/program are 1-based;
     * bank is CC0 0..3 and program is the hardware's 32 presets (0..31). */
    suspend fun setFmVoice(
        channel: Int,
        bank: Int,
        program: Int,
        requestId: String = UUID.randomUUID().toString(),
    ): PlaybackStatus = withContext(Dispatchers.IO) {
        validateRequestId(requestId)
        if (channel !in 1..2 || bank !in 0..3 || program !in 0..31) {
            throw ProtocolException("FM_VOICE_INVALID", "FM 通道应为 1–2，Bank 应为 0–3，Program 应为 0–31")
        }
        val info = getInfo()
        if (!info.capabilities.fmVoice) {
            throw ProtocolException("FM_VOICE_UNAVAILABLE", "当前设备软件不支持 FM 音色配置")
        }
        val body = JSONObject().put("request_id", requestId)
            .put("channel", channel).put("bank", bank).put("program", program)
        val json = retrySameRequest(3) { jsonRequest("POST", control("/api/v2/fm/voice"), body) }
        val parsed = PlaybackStatus.parse(json)
        if (parsed.bootId.isNotBlank()) lastKnownBootId = parsed.bootId
        parsed
    }

    suspend fun recording(
        id: String,
        connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
        readTimeoutMs: Int = READ_TIMEOUT_MS,
    ): RecordingMetadata = withContext(Dispatchers.IO) {
        val safeId = pathSegment(id)
        val metadata = RecordingMetadata.parse(jsonRequest("GET", control("/api/v2/recordings/$safeId"), connectTimeoutMs = connectTimeoutMs, readTimeoutMs = readTimeoutMs))
        if (metadata.id != id || metadata.totalBytes < 0 || metadata.nextSequence < 0 || metadata.firstSequence < 0) {
            throw ProtocolException("RECORDING_METADATA_INVALID", "设备录音元数据不完整")
        }
        if (metadata.crc32 != null && metadata.crc32 !in 0..0xFFFFFFFFL) throw ProtocolException("RECORDING_METADATA_INVALID", "设备录音信息无效")
        metadata
    }

    suspend fun audioChunk(
        id: String,
        sequence: Long,
        connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
        readTimeoutMs: Int = READ_TIMEOUT_MS,
        maxBlocks: Int = 1,
    ): AudioChunk? = withContext(Dispatchers.IO) {
        if (sequence < 0) throw ProtocolException("SEQUENCE_INVALID", "音频序号无效")
        if (maxBlocks !in 1..MAX_AUDIO_BATCH_BLOCKS) throw ProtocolException("AUDIO_BATCH_INVALID", "音频批量大小无效")
        val batchQuery = if (maxBlocks > 1) "&blocks=$maxBlocks" else ""
        val response = request("GET", audio("/api/v2/recordings/${pathSegment(id)}/stream?seq=$sequence$batchQuery"),
            connectTimeoutMs = connectTimeoutMs, readTimeoutMs = readTimeoutMs, responseLimit = MAX_AUDIO_CHUNK * maxBlocks)
        when (response.code) {
            204 -> null
            410 -> throw ProtocolException("AUDIO_CHUNK_EXPIRED", "音频块已超出设备保留窗口")
            404 -> throw ProtocolException("RECORDING_NOT_FOUND", "设备上的录音不存在")
            in 200..299 -> {
                val seq = response.headers["X-Sequence"]?.toLongOrNull()
                    ?: throw ProtocolException("AUDIO_HEADER_INVALID", "音频序号头缺失")
                val offset = response.headers["X-Offset"]?.toLongOrNull()
                    ?: throw ProtocolException("AUDIO_HEADER_INVALID", "音频偏移头缺失")
                val checksum = response.headers["X-CRC32"]?.toLongOrNull()
                    ?: throw ProtocolException("AUDIO_HEADER_INVALID", "音频数据缺少校验信息")
                val countHeader = response.headers["X-Block-Count"].orEmpty()
                val count = if (maxBlocks == 1 && countHeader.isEmpty()) 1 else countHeader.toIntOrNull()
                    ?: throw ProtocolException("AUDIO_HEADER_INVALID", "音频批量块数缺失或无效")
                AudioBatchValidation.validate(sequence, maxBlocks, seq, offset, checksum, count, response.body)
                AudioChunk(seq, offset, checksum, response.body, count)
            }
            else -> throw response.asException()
        }
    }

    private suspend fun ensureBoot(bootId: String) {
        val now = getInfo().bootId
        if (now != bootId) throw ProtocolException("DEVICE_REBOOTED", "设备已重启，本次上传已失效")
    }

    private var lastKnownBootId: String? = null

    private fun control(path: String) = URL("http://$host:$controlPort$path")
    private fun audio(path: String) = URL("http://$host:${audioPortProvider()}$path")

    private fun jsonRequest(
        method: String,
        url: URL,
        body: JSONObject? = null,
        connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
        readTimeoutMs: Int = READ_TIMEOUT_MS,
    ): JSONObject {
        val response = request(
            method, url, body?.toString()?.toByteArray(Charsets.UTF_8),
            mapOf("Content-Type" to "application/json"), connectTimeoutMs, readTimeoutMs,
        )
        if (response.code !in 200..299) throw response.asException()
        return parseJson(response.body)
    }

    private fun deleteUploadBlocking(safeUploadId: String) {
        val response = request("DELETE", control("/api/v2/uploads/$safeUploadId"))
        if (response.code == 404) return
        if (response.code !in 200..299) throw response.asException()
    }

    private fun request(
        method: String,
        url: URL,
        body: ByteArray? = null,
        headers: Map<String, String> = emptyMap(),
        connectTimeoutMs: Int = CONNECT_TIMEOUT_MS,
        readTimeoutMs: Int = READ_TIMEOUT_MS,
        responseLimit: Int = MAX_HTTP_RESPONSE,
    ): HttpReply {
        val network = networkProvider.currentNetwork()
            ?: throw ProtocolException("NETWORK_LOST", "设备 Wi-Fi 连接已断开")
        val connection = network.openConnection(url) as HttpURLConnection
        var responseConsumed = false
        try {
            connection.requestMethod = method
            connection.connectTimeout = connectTimeoutMs
            connection.readTimeout = readTimeoutMs
            connection.useCaches = false
            headers.forEach(connection::setRequestProperty)
            if (body != null) {
                connection.doOutput = true
                connection.setFixedLengthStreamingMode(body.size)
                connection.outputStream.use { it.write(body) }
            }
            val code = connection.responseCode
            val stream = if (code in 200..299) connection.inputStream else connection.errorStream
            val bytes = stream?.use { readBounded(it, responseLimit) } ?: ByteArray(0)
            val responseHeaders = mapOf(
                "X-Sequence" to connection.getHeaderField("X-Sequence").orEmpty(),
                "X-Offset" to connection.getHeaderField("X-Offset").orEmpty(),
                "X-CRC32" to connection.getHeaderField("X-CRC32").orEmpty(),
                "X-Block-Count" to connection.getHeaderField("X-Block-Count").orEmpty(),
            )
            responseConsumed = true
            return HttpReply(code, bytes, responseHeaders)
        } catch (e: ProtocolException) {
            throw e
        } catch (e: Exception) {
            throw ProtocolException("NETWORK_IO", e.message ?: "网络请求失败", e)
        } finally {
            // A fully read and closed response can return its socket to Android's pool.
            // Disconnect only failed/partial requests so truncated bodies are never reused.
            if (!responseConsumed) connection.disconnect()
        }
    }

    private fun parseJson(bytes: ByteArray): JSONObject = try {
        JSONObject(bytes.toString(Charsets.UTF_8))
    } catch (e: Exception) {
        throw ProtocolException("INVALID_JSON", "设备返回的数据格式无效", e)
    }

    private fun HttpReply.asException(): ProtocolException {
        val json = runCatching { parseJson(body) }.getOrNull()
        val code = json?.optString("error")?.takeIf(String::isNotBlank) ?: "HTTP_$code"
        val message = json?.optString("message")?.takeIf(String::isNotBlank) ?: "设备请求失败（$code）"
        return ProtocolException(code, message, httpStatus = this.code)
    }

    private inline fun <T> retrySameRequest(count: Int, block: () -> T): T {
        var last: Exception? = null
        repeat(count) {
            try { return block() } catch (e: Exception) { last = e }
            if (last?.isRetryable() != true) throw last!!
        }
        throw last ?: ProtocolException("RETRY_FAILED", "请求失败")
    }

    private fun Exception.isRetryable(): Boolean = when (this) {
        is ProtocolException -> code == "NETWORK_IO" || code == "NETWORK_LOST" || code == "RECEIVE_TIMEOUT" ||
            httpStatus == 408 || httpStatus == 429 || (httpStatus != null && httpStatus in 500..599)
        else -> false
    }

    private fun readBounded(input: InputStream, limit: Int): ByteArray {
        val out = ByteArrayOutputStream()
        val buffer = ByteArray(8192)
        while (true) {
            val n = input.read(buffer)
            if (n < 0) break
            if (out.size() + n > limit) throw ProtocolException("RESPONSE_TOO_LARGE", "设备响应超过限制")
            out.write(buffer, 0, n)
        }
        return out.toByteArray()
    }

    private fun pathSegment(value: String): String {
        if (value.isBlank() || value.any { !(it.isLetterOrDigit() || it == '-' || it == '_') }) {
            throw ProtocolException("ID_INVALID", "设备标识格式无效")
        }
        return value
    }

    private fun validateRequestId(value: String) {
        try { UUID.fromString(value) }
        catch (e: Exception) { throw ProtocolException("REQUEST_ID_INVALID", "请求编号必须是 UUID", e) }
    }

    companion object {
        const val MAX_FPM2_BYTES = SmfParser.MAX_PAYLOAD_BYTES
        const val MAX_AUDIO_CHUNK = 16384
        const val MAX_AUDIO_BATCH_BLOCKS = 16
        private const val PCM_FRAME_BYTES = 4
        private const val MAX_HTTP_RESPONSE = 65536
        private const val CONNECT_TIMEOUT_MS = 8000
        private const val READ_TIMEOUT_MS = 15000
        fun crc32(bytes: ByteArray): Long = CRC32().apply { update(bytes) }.value
    }
}

enum class PlaybackAction { PLAY, PAUSE, RESUME, STOP, SEEK, VOLUME, REVERB, RECORDING }

private data class HttpReply(val code: Int, val body: ByteArray, val headers: Map<String, String>)
