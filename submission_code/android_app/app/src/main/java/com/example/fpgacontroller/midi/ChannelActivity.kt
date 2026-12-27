package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * When each output channel is sounding, for highlighting the playing channels in the UI.
 * Windows are [start, end) in milliseconds, sorted, and stored flat as start0, end0, start1, ...
 * Short notes (drums) are held for at least [MIN_NOTE_MS] so they stay visible between
 * status updates, and gaps up to [MERGE_GAP_MS] are bridged so a phrase does not flicker.
 */
object ChannelActivity {
    private const val MIN_NOTE_MS = 150L
    private const val MERGE_GAP_MS = 150L

    /** Keyed by 1-based output channel. */
    internal fun windows(events: List<TimedChannelEvent>): Map<Int, LongArray> {
        val held = Array(16) { IntArray(128) }
        val sounding = IntArray(16)
        val openedMs = LongArray(16)
        val lastOnMs = LongArray(16)
        val result = Array(16) { ArrayList<Long>() }
        fun close(channel: Int, endMs: Long) {
            val end = maxOf(endMs, lastOnMs[channel] + MIN_NOTE_MS)
            val list = result[channel]
            if (list.isNotEmpty() && openedMs[channel] - list[list.size - 1] <= MERGE_GAP_MS) list[list.size - 1] = maxOf(list[list.size - 1], end)
            else { list += openedMs[channel]; list += end }
        }
        for (event in events) {
            if (event.opaqueSystem || event.bytes.size < 3) continue
            val status = event.bytes[0].toInt() and 0xff
            val command = status and 0xf0
            if (command != 0x80 && command != 0x90) continue
            val channel = status and 0x0f
            val pitch = event.bytes[1].toInt() and 0x7f
            val timeMs = event.timeUs / 1000L
            if (command == 0x90 && (event.bytes[2].toInt() and 0x7f) > 0) {
                if (sounding[channel]++ == 0) openedMs[channel] = timeMs
                held[channel][pitch]++
                lastOnMs[channel] = timeMs
            } else if (held[channel][pitch] > 0) {
                held[channel][pitch]--
                if (--sounding[channel] == 0) close(channel, timeMs)
            }
        }
        val endMs = (events.lastOrNull()?.timeUs ?: 0L) / 1000L
        for (channel in 0 until 16) if (sounding[channel] > 0) close(channel, endMs)
        return (0 until 16).filter { result[it].isNotEmpty() }.associate { (it + 1) to result[it].toLongArray() }
    }

    /** True when [windows] (from [windows]) contains [positionMs]. */
    fun isActive(windows: LongArray?, positionMs: Long): Boolean {
        if (windows == null || windows.isEmpty()) return false
        var low = 0
        var high = windows.size / 2 - 1
        while (low <= high) {
            val mid = (low + high) ushr 1
            when {
                positionMs < windows[2 * mid] -> high = mid - 1
                positionMs >= windows[2 * mid + 1] -> low = mid + 1
                else -> return true
            }
        }
        return false
    }
}
