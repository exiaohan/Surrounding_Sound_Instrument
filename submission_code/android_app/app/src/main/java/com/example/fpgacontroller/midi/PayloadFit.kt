package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Shrinks a converted song that is over the device's single-song size so it can still play.
 * First removes messages that do not change anything (a controller, pressure or pitch-bend value
 * equal to the one already in effect on that channel). If that is not enough, continuous streams
 * (CC1/2/7/11, channel pressure, pitch bend) keep one value per channel within a growing time
 * window; the last value of each window is kept so every ramp still ends where the score ends it.
 * Notes, programs, pedals and every other message are never touched.
 */
internal object PayloadFit {
    data class Result(val events: List<TimedChannelEvent>, val removedRedundant: Int, val thinned: Int, val windowMs: Int)

    private val CONTINUOUS_CONTROLLERS = setOf(1, 2, 7, 11)
    private val WINDOWS_MS = intArrayOf(5, 10, 20, 40, 80)

    fun notice(result: Result): String? {
        val parts = listOfNotNull(
            result.removedRedundant.takeIf { it > 0 }?.let { "去掉 ${it} 条重复的控制数值" },
            result.thinned.takeIf { it > 0 }?.let { "连续渐变控制按 ${result.windowMs} 毫秒精简 ${it} 条" },
        )
        return parts.takeIf { it.isNotEmpty() }?.joinToString("，", prefix = "曲目较长，为放入设备：", postfix = "。")
    }

    /** Returns [events] unchanged when [fits] already holds, otherwise the smallest step that fits. */
    fun fit(events: List<TimedChannelEvent>, fits: (List<TimedChannelEvent>) -> Boolean): Result {
        if (fits(events)) return Result(events, 0, 0, 0)
        val deduplicated = removeRedundant(events)
        val removed = events.size - deduplicated.size
        if (fits(deduplicated)) return Result(deduplicated, removed, 0, 0)
        var last = Result(deduplicated, removed, 0, 0)
        for (window in WINDOWS_MS) {
            val thinned = thin(deduplicated, window * 1000L)
            last = Result(thinned, removed, deduplicated.size - thinned.size, window)
            if (fits(thinned)) return last
        }
        return last
    }

    /** Stream key of a continuous message (channel and controller), or null for anything else. */
    private fun continuousKey(event: TimedChannelEvent): Int? {
        if (event.opaqueSystem || event.bytes.isEmpty()) return null
        val status = event.bytes[0].toInt() and 0xff
        val channel = status and 0x0f
        return when (status and 0xf0) {
            0xb0 -> (event.bytes.getOrNull(1)?.toInt()?.and(0x7f))?.takeIf { it in CONTINUOUS_CONTROLLERS || it in REDUNDANT_ONLY }
                ?.let { channel * 256 + it }
            0xd0 -> channel * 256 + 200
            0xe0 -> channel * 256 + 201
            else -> null
        }
    }

    /** Controllers whose repeats are redundant but which are not thinned in time. */
    private val REDUNDANT_ONLY = setOf(10, 91, 93)

    private fun valueOf(event: TimedChannelEvent): Int {
        val b = event.bytes
        return when (b[0].toInt() and 0xf0) {
            0xd0 -> b[1].toInt() and 0x7f
            0xe0 -> (b[1].toInt() and 0x7f) or ((b[2].toInt() and 0x7f) shl 7)
            else -> b[2].toInt() and 0x7f
        }
    }

    private fun isReset(event: TimedChannelEvent): Boolean {
        if (event.opaqueSystem || event.bytes.size < 2) return event.opaqueSystem
        val status = event.bytes[0].toInt() and 0xff
        return status >= 0xf0 || (status and 0xf0 == 0xb0 && (event.bytes[1].toInt() and 0x7f) == 121)
    }

    private fun removeRedundant(events: List<TimedChannelEvent>): List<TimedChannelEvent> {
        val current = HashMap<Int, Int>()
        val out = ArrayList<TimedChannelEvent>(events.size)
        for (event in events) {
            // A controller reset or system message can change any value; forget what was sent.
            if (isReset(event)) current.clear()
            val key = continuousKey(event)
            if (key != null) {
                val value = valueOf(event)
                if (current[key] == value) continue
                current[key] = value
            }
            out += event
        }
        return out
    }

    private fun thin(events: List<TimedChannelEvent>, windowUs: Long): List<TimedChannelEvent> {
        // For each continuous stream keep the first event of a window and the last one before
        // the next kept event, so the final value of every ramp is preserved.
        val keep = BooleanArray(events.size) { true }
        val lastKeptTime = HashMap<Int, Long>()
        val pendingDrop = HashMap<Int, Int>() // stream -> index of the latest dropped event
        for ((index, event) in events.withIndex()) {
            if (isReset(event)) { lastKeptTime.clear(); pendingDrop.clear() }
            val key = continuousKey(event) ?: continue
            if (key % 256 in REDUNDANT_ONLY) continue
            val kept = lastKeptTime[key]
            if (kept != null && event.timeUs - kept < windowUs) {
                keep[index] = false
                pendingDrop[key] = index
            } else {
                // Restore the previous window's final value before starting a new window.
                pendingDrop.remove(key)?.let { keep[it] = true }
                lastKeptTime[key] = event.timeUs
            }
        }
        for (index in pendingDrop.values) keep[index] = true
        return events.filterIndexed { index, _ -> keep[index] }
    }
}
