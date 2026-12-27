package com.example.fpgacontroller

import com.example.fpgacontroller.network.ProtocolException
import com.example.fpgacontroller.midi.MidiParseException
import java.io.IOException
import java.net.SocketTimeoutException
import java.net.UnknownHostException

/** Maps implementation and peer errors to stable Chinese UI text without exposing raw messages. */
object UserFacingErrors {
    fun statusError(rawCode: String): String = when (rawCode.uppercase()) {
        "BUFFER_OVERFLOW", "AUDIO_BUFFER_OVERFLOW" -> "设备音频缓存已满，录制已停止；已保存部分可在录音页播放。"
        "RECORDING_LIMIT_REACHED" -> "录音已达 100 MiB 上限并停止，已录制部分可播放和导出。"
        "RECORDING_INCOMPLETE" -> "录音采集已停止，已保存部分可在录音页播放。"
        "I2S_DMA_OVERFLOW", "DMA_OVERFLOW" -> "音频采集发生中断，当前录音可能不完整。"
        "NO_AUDIO", "NO_AUDIO_DATA" -> "没有收到音频，请检查音频连接。"
        else -> "设备操作失败，请检查设备状态后重试。"
    }

    fun message(error: Throwable, fallback: String): String {
        val chain = generateSequence(error) { it.cause }.take(8).toList()
        chain.filterIsInstance<MidiParseException>().firstOrNull()?.message?.let { message ->
            if (message.length <= 180 && message.any { it in '\u4e00'..'\u9fff' }) return message
        }
        val localOperation = fallback.contains("MIDI") || fallback.contains("录音") || fallback.contains("导出") || fallback.contains("保存")
        if (localOperation && chain.none { it is ProtocolException }) return fallback
        if (chain.any { it is SecurityException }) return "请授予附近 Wi-Fi 与本地网络权限后重试。"
        if (chain.any { it is UnknownHostException || it is SocketTimeoutException || it is IOException }) {
            return "与设备的连接中断，请确认手机仍连接设备热点后重试。"
        }
        val protocol = chain.filterIsInstance<ProtocolException>().firstOrNull()
        return when (protocol?.code) {
            "DEVICE_REBOOTED" -> "设备已重启，请重新连接后再操作。"
            "NETWORK_LOST", "NETWORK_IO", "RECEIVE_TIMEOUT", "RETRY_FAILED" -> "与设备的连接中断，请确认手机仍连接设备热点后重试。"
            "CAPABILITY_UNAVAILABLE" -> "当前设备软件版本不支持此操作。"
            "RESOURCE_PREPARATION_UNAVAILABLE" -> "设备不支持音色准备，请更新设备软件。"
            "RESOURCE_PREPARATION_FAILED", "RESOURCE_PREPARATION_TIMEOUT", "RESOURCE_STATUS_INVALID" -> "音色准备失败，可重试。"
            "RESOURCE_MANIFEST_MISMATCH", "RESOURCE_MANIFEST_INVALID" -> "音色清单与曲目不匹配，请重试准备。"
            "EXTENDED_MIDI_UNAVAILABLE" -> "这首曲目包含系统指令，请更新设备软件后重新发送。"
            "RECORDING_BUSY" -> "录音正在接收或另存为，请等待完成后重试。"
            "MUSIC_NOT_FOUND", "MUSIC_ID_INVALID" -> "设备上的曲目已失效，请重新发送 MIDI。"
            "SEEK_BACKWARD_FORBIDDEN" -> "录制期间不能回退进度。"
            "RECORDING_NOT_FOUND", "AUDIO_CHUNK_EXPIRED" -> "设备上的录音缓存已过期，请重新录制。"
            "INFO_INVALID", "INFO_CAPABILITIES_MISSING", "INVALID_JSON" -> "设备返回的数据无法识别，请检查设备软件版本。"
            null -> fallback
            else -> when (protocol.httpStatus) {
                401, 403 -> "设备拒绝了此操作，请重新连接后重试。"
                404 -> "当前设备软件版本不支持此操作，请检查更新。"
                409 -> "设备当前状态不允许此操作，请刷新状态后重试。"
                413 -> "文件超过设备允许的大小。"
                in 500..599 -> "设备暂时无法处理请求，请稍后重试。"
                else -> fallback
            }
        }
    }

    fun deviceFailure(raw: String, fallback: String): String {
        val value = raw.lowercase()
        return when {
            value.contains("cancel") || value.contains("取消") -> "已取消连接。"
            value.contains("permission") || value.contains("权限") -> "需要附近 Wi-Fi 权限才能连接设备。"
            value.contains("location") || value.contains("定位") -> "请在系统设置中开启定位服务后重试。"
            value.contains("timeout") || value.contains("超时") -> "连接设备超时，请靠近设备后重试。"
            value.contains("firmware") || value.contains("协议") || value.contains("protocol") || value.contains("固件") -> "设备软件版本不兼容，请更新后重试。"
            value.contains("device id") || value.contains("device_id") || value.contains("设备编号") || value.contains("身份") -> "所选热点与设备身份不匹配，请确认连接的是目标设备。"
            value.contains("network") || value.contains("wifi") || value.contains("wi-fi") || value.contains("连接") -> "无法连接设备，请确认设备热点可用后重试。"
            else -> fallback
        }
    }
}
