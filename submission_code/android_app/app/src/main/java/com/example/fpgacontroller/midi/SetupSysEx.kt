package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Global setup SysEx that the 138K does not implement and that never selects a channel or drum
 * part, so the auto-routing import may drop it instead of rejecting the song:
 * - Roland GS DT1 system mode (00 00 7F), system parameters and GS Reset (40 00 xx),
 *   reverb/chorus/delay (40 01 xx), EQ (40 02 xx) and insertion effect (40 03 xx);
 * - GS per-part EQ/EFX switches (40 4x 20–22), which affect effects only;
 * - Universal Real-Time Master Volume / Balance (F0 7F dd 04 01|02 ll mm F7).
 * GS part parameters in 40 1x/2x (receive channel, rhythm part, tone) are kept and still rejected.
 *
 * A GM/GM2 System On before the first channel message is also removed: the ESP starts and seeks
 * every song with All Sound Off, Reset All Controllers and each channel's program, which is what
 * that reset does at the song start. Removing it lets the song use the seekable FPM2 container.
 * A later GM reset is kept because it changes state mid-song.
 */
internal object SetupSysEx {
    private const val SYSEX = 0xf0
    private const val ROLAND = 0x41
    private const val GS_MODEL = 0x42
    private const val DT1 = 0x12
    private const val UNIVERSAL_REALTIME = 0x7f
    private const val UNIVERSAL_NON_REALTIME = 0x7e
    private const val GENERAL_MIDI = 0x09
    private const val DEVICE_CONTROL = 0x04
    private const val MIN_GS_DT1_SIZE = 11 // F0 41 dd 42 12 a1 a2 a3 data sum F7

    data class Result(val events: List<TimedChannelEvent>, val removedSetup: Int, val leadingResets: Int)

    /** Returns [events] without unsupported global setup SysEx and leading GM resets. */
    fun removeUnsupported(events: List<TimedChannelEvent>): Result {
        val firstChannel = events.indexOfFirst { !it.opaqueSystem && (it.bytes.firstOrNull()?.toInt()?.and(0xff) ?: 0xf0) < 0xf0 }
            .let { if (it < 0) events.size else it }
        var setup = 0
        var resets = 0
        val kept = events.filterIndexed { index, event ->
            when {
                isUnsupportedGlobalSetup(event) -> { setup++; false }
                index < firstChannel && isGmSystemOn(event) -> { resets++; false }
                else -> true
            }
        }
        return Result(kept, setup, resets)
    }

    fun notice(result: Result): String? = listOfNotNull(
        result.removedSetup.takeIf { it > 0 }?.let { "已省略${it}条设备不支持的 GS/通用系统设置（复位、效果、主音量），不影响声部分配" },
        result.leadingResets.takeIf { it > 0 }?.let { "曲首 GM 复位由设备在播放开始和跳转时完成" },
    ).takeIf { it.isNotEmpty() }?.joinToString("；", postfix = "。")

    /** GM System On (F0 7E dd 09 01 F7) or GM2 System On (F0 7E dd 09 03 F7). */
    private fun isGmSystemOn(event: TimedChannelEvent): Boolean {
        if (event.opaqueStatus != SYSEX) return false
        val b = event.bytes.map { it.toInt() and 0xff }
        return b.size == 6 && b[0] == SYSEX && b[1] == UNIVERSAL_NON_REALTIME && b[2] < 0x80 &&
            b[3] == GENERAL_MIDI && b[4] in setOf(0x01, 0x03) && b[5] == 0xf7
    }

    private fun isUnsupportedGlobalSetup(event: TimedChannelEvent): Boolean {
        if (event.opaqueStatus != SYSEX) return false
        val b = event.bytes.map { it.toInt() and 0xff }
        if (b.firstOrNull() != SYSEX || b.last() != 0xf7) return false
        return isGsGlobal(b) || isMasterVolumeOrBalance(b)
    }

    private fun isGsGlobal(b: List<Int>): Boolean {
        if (b.size < MIN_GS_DT1_SIZE || b[1] != ROLAND || b[3] != GS_MODEL || b[4] != DT1) return false
        val (a1, a2, a3) = Triple(b[5], b[6], b[7])
        return (a1 == 0x00 && a2 == 0x00 && a3 == 0x7f) ||
            (a1 == 0x40 && a2 in 0x00..0x03) ||
            (a1 == 0x40 && a2 in 0x40..0x4f && a3 in 0x20..0x22)
    }

    private fun isMasterVolumeOrBalance(b: List<Int>): Boolean =
        b.size == 8 && b[1] == UNIVERSAL_REALTIME && b[3] == DEVICE_CONTROL && b[4] in 0x01..0x02
}
