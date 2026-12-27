package com.example.fpgacontroller.network

import org.json.JSONObject

data class DeviceCapabilities(
    val midi: Boolean,
    val volume: Boolean,
    val recording: Boolean,
    val extendedMidi: Boolean = false,
    val reverb: Boolean = false,
    val audioBatch: Boolean = false,
    val fmVoice: Boolean = false,
    val resourcePrepare: Boolean = false,
)

data class DeviceInfo(
    val protocolVersion: Int,
    val deviceId: String,
    val deviceName: String,
    val bootId: String,
    val maxFileSize: Int,
    val chunkSize: Int,
    val audioPort: Int,
    val sampleRate: Int,
    val sampleBits: Int,
    val channels: Int,
    val capabilities: DeviceCapabilities,
) {
    companion object {
        fun parse(json: JSONObject): DeviceInfo {
            val caps = json.optJSONObject("capabilities")
                ?: throw ProtocolException("INFO_CAPABILITIES_MISSING", "设备未提供能力信息")
            val value = DeviceInfo(
                protocolVersion = json.optInt("protocol_version", -1),
                deviceId = json.optString("device_id"),
                deviceName = json.optString("device_name"),
                bootId = json.optString("boot_id"),
                maxFileSize = json.optInt("max_file_size", -1),
                chunkSize = json.optInt("chunk_size", -1),
                audioPort = json.optInt("audio_port", -1),
                sampleRate = json.optInt("sample_rate", -1),
                sampleBits = json.optInt("sample_bits", -1),
                channels = json.optInt("channels", -1),
                capabilities = DeviceCapabilities(
                    midi = caps.optBoolean("midi", false),
                    volume = caps.optBoolean("volume", false),
                    recording = caps.optBoolean("recording", false),
                    extendedMidi = caps.optBoolean("midi_extended", false),
                    reverb = caps.optBoolean("reverb", false),
                    audioBatch = caps.optBoolean("audio_batch", false),
                    fmVoice = caps.optBoolean("fm_voice", false),
                    resourcePrepare = caps.optBoolean("resource_prepare", false),
                ),
            )
            if (value.protocolVersion != 2 || value.deviceId.isBlank() || value.bootId.isBlank() ||
                value.maxFileSize <= 0 || value.chunkSize !in 1..16384 || value.audioPort !in 1..65535 ||
                value.sampleRate <= 0 || value.sampleBits <= 0 || value.channels !in 1..2
            ) throw ProtocolException("INFO_INVALID", "设备软件版本不兼容，请更新后重试")
            return value
        }
    }
}

data class UploadResult(val uploadId: String, val musicId: String, val size: Int, val crc32: Long)

data class PlaybackStatus(
    val bootId: String,
    val musicId: String,
    val state: String,
    val positionUs: Long,
    val durationUs: Long,
    val volume: Int,
    val muted: Boolean,
    val recordEnabled: Boolean,
    val captureActive: Boolean,
    val recordingId: String,
    val pendingAudioBytes: Long,
    val seekBackwardAllowed: Boolean,
    val error: String?,
    val seekSupported: Boolean = true,
    val reverb: Int = 0,
    val fmVoices: List<FmVoice> = emptyList(),
    val resourcesState: String = "unprepared",
    val resourcesMusicId: String = "",
    val resourcesCatalogId: Int = -1,
    val resourceIds: String = "",
    val resourceSampleCount: Int = -1,
    val resourceSampleCrc32: Long = -1L,
    val resourcePlanFlags: Int = -1,
    val resourcesError: String = "",
) {
    companion object {
        fun parse(json: JSONObject) = PlaybackStatus(
            bootId = json.optString("boot_id"),
            musicId = json.optString("music_id"),
            state = json.optString("state"),
            positionUs = json.optLong("position_us", 0L),
            durationUs = json.optLong("duration_us", 0L),
            volume = json.optInt("volume", 0),
            muted = json.optBoolean("muted", false),
            recordEnabled = json.optBoolean("record_enabled", false),
            captureActive = json.optBoolean("capture_active", false),
            recordingId = json.optString("recording_id"),
            pendingAudioBytes = json.optLong("pending_audio_bytes", 0L),
            seekBackwardAllowed = json.optBoolean("seek_backward_allowed", false),
            error = json.optString("error").takeIf(String::isNotBlank),
            seekSupported = json.optBoolean("seek_supported", true),
            reverb = json.optInt("reverb", 0),
            fmVoices = buildList {
                val voices = json.optJSONArray("fm_voices") ?: return@buildList
                for (index in 0 until voices.length()) {
                    val voice = voices.optJSONObject(index) ?: continue
                    val channel = voice.optInt("channel", -1)
                    val bank = voice.optInt("bank", -1)
                    val program = voice.optInt("program", -1)
                    if (channel in 1..2 && bank in 0..3 && program in 0..31) {
                        add(FmVoice(channel, bank, program))
                    }
                }
            },
            resourcesState = json.optString("resources_state", "unprepared"),
            resourcesMusicId = json.optString("resources_music_id"),
            resourcesCatalogId = json.optInt("resources_catalog_id", -1),
            resourceIds = json.optString("resource_ids"),
            resourceSampleCount = json.optInt("sample_count", -1),
            resourceSampleCrc32 = parseCatalogSampleCrc(json.optString("sample_crc32")),
            resourcePlanFlags = json.optInt("plan_flags", -1),
            resourcesError = json.optString("resources_error"),
        )
    }
}

private fun parseCatalogSampleCrc(value: String): Long =
    if (value.length == 8 && value.all { it in '0'..'9' || it in 'a'..'f' })
        value.toLongOrNull(16) ?: -1L else -1L

data class FmVoice(val channel: Int, val bank: Int, val program: Int)

enum class RecordingState { CAPTURING, PAUSED, DRAINING, COMPLETE, INCOMPLETE, UNKNOWN }

data class RecordingMetadata(
    val id: String,
    val state: RecordingState,
    val totalBytes: Long,
    val nextSequence: Long,
    val firstSequence: Long,
    val crc32: Long?,
    val complete: Boolean,
    val finalized: Boolean,
    val sampleRate: Int,
    val sampleBits: Int,
    val channels: Int,
    val error: String?,
) {
    companion object {
        fun parse(json: JSONObject): RecordingMetadata {
            val state = when (json.optString("state")) {
                "capturing" -> RecordingState.CAPTURING
                "paused" -> RecordingState.PAUSED
                "draining" -> RecordingState.DRAINING
                "complete" -> RecordingState.COMPLETE
                "incomplete" -> RecordingState.INCOMPLETE
                else -> RecordingState.UNKNOWN
            }
            return RecordingMetadata(
                id = json.optString("id"), state = state,
                totalBytes = json.optLong("total_bytes", -1L),
                nextSequence = json.optLong("next_sequence", -1L),
                firstSequence = json.optLong("first_sequence", 0L),
                crc32 = if (json.has("crc32") && !json.isNull("crc32")) json.optLong("crc32") else null,
                complete = json.optBoolean("complete", false),
                finalized = json.optBoolean("finalized", false),
                sampleRate = json.optInt("sample_rate", -1),
                sampleBits = json.optInt("sample_bits", -1),
                channels = json.optInt("channels", -1),
                error = json.optString("error").takeIf(String::isNotBlank),
            )
        }
    }
}

class ProtocolException(
    val code: String,
    message: String,
    cause: Throwable? = null,
    val httpStatus: Int? = null,
) : Exception(message, cause)
