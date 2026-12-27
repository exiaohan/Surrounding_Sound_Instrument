package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Helpers for merging a source part into a PCM output channel that another part already uses.
 * Channel controllers act on the whole output channel, so a merged part carries its own
 * volume (CC7) and expression (CC11) in each Note On velocity, and its sustain pedal (CC64)
 * becomes longer notes. Its other controllers are dropped by the router.
 */
internal object PcmMerge {
    const val DEFAULT_LEVEL = 127 // The ESP sends CC7 127 (master-scaled) when a part has none.
    private const val CC_SUSTAIN = 64
    private const val CC_RESET_ALL = 121
    private const val CC_ALL_SOUND_OFF = 120
    private const val CC_ALL_NOTES_OFF = 123

    /**
     * Returns [events] with the sustain pedal of each channel in [sources] replaced by delayed
     * Note Offs. Event order is kept; released notes are placed where the pedal lifts.
     */
    fun bakeSustain(events: List<TimedChannelEvent>, sources: Set<Int>): List<TimedChannelEvent> {
        if (sources.isEmpty()) return events
        val pedal = BooleanArray(16)
        val deferred = Array(16) { IntArray(128) }
        val lastTime = LongArray(16)
        val out = ArrayList<TimedChannelEvent>(events.size)
        fun release(channel: Int, timeUs: Long) {
            for (pitch in 0..127) repeat(deferred[channel][pitch]) { out += noteOff(timeUs, channel, pitch) }
            deferred[channel].fill(0)
        }
        for (event in events) {
            val channel = channelOf(event)
            if (channel == null || channel !in sources) {
                out += event
                continue
            }
            lastTime[channel] = event.timeUs
            val bytes = event.bytes
            val command = bytes[0].toInt() and 0xf0
            val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            val data2 = bytes.getOrElse(2) { 0 }.toInt() and 0x7f
            when {
                command == 0xb0 && data1 == CC_SUSTAIN -> {
                    val down = data2 >= 64
                    if (pedal[channel] && !down) release(channel, event.timeUs)
                    pedal[channel] = down
                }
                command == 0xb0 && data1 in setOf(CC_RESET_ALL, CC_ALL_SOUND_OFF, CC_ALL_NOTES_OFF) -> {
                    release(channel, event.timeUs)
                    if (data1 != CC_ALL_NOTES_OFF) pedal[channel] = false
                    out += event
                }
                command == 0x90 && data2 > 0 -> {
                    // Re-striking a pedal-held pitch ends the held note first.
                    if (deferred[channel][data1] > 0) {
                        out += noteOff(event.timeUs, channel, data1)
                        deferred[channel][data1]--
                    }
                    out += event
                }
                command == 0x80 || command == 0x90 -> {
                    if (pedal[channel]) deferred[channel][data1]++ else out += event
                }
                else -> out += event
            }
        }
        for (channel in sources) release(channel, lastTime[channel])
        return out
    }

    /** Velocity that gives a merged note its own CC7×CC11 level under the host channel's level. */
    fun scaledVelocity(velocity: Int, sourceVolume: Int, sourceExpression: Int, hostVolume: Int, hostExpression: Int): Int {
        val host = hostVolume.toLong() * hostExpression
        if (host == 0L) return 127
        val scaled = (velocity.toLong() * sourceVolume * sourceExpression + host / 2) / host
        return scaled.coerceIn(1L, 127L).toInt()
    }

    /** Number of note pairs of [first] and [second] that sound at the same time, any pitch. */
    fun overlapCost(events: List<TimedChannelEvent>, first: Int, second: Int): Int {
        val a = intervals(events, first)
        val b = intervals(events, second)
        var cost = 0
        var j = 0
        for (x in a) {
            while (j < b.size && b[j].last < x.first) j++
            var k = j
            while (k < b.size && b[k].first <= x.last) { cost++; k++ }
        }
        return cost
    }

    private fun intervals(events: List<TimedChannelEvent>, channel: Int): List<LongRange> {
        val active = Array(128) { ArrayDeque<Long>() }
        val result = ArrayList<LongRange>()
        for (event in events) {
            if (channelOf(event) != channel || event.bytes.size < 3) continue
            val command = event.bytes[0].toInt() and 0xf0
            val pitch = event.bytes[1].toInt() and 0x7f
            if (command == 0x90 && (event.bytes[2].toInt() and 0x7f) > 0) active[pitch].addLast(event.timeUs)
            else if (command == 0x80 || command == 0x90) active[pitch].removeFirstOrNull()?.let { result += it..event.timeUs }
        }
        return result.sortedBy { it.first }
    }

    private fun channelOf(event: TimedChannelEvent): Int? {
        if (event.opaqueSystem) return null
        val status = event.bytes.firstOrNull()?.toInt()?.and(0xff) ?: return null
        return if (status in 0x80..0xef) status and 0x0f else null
    }

    private fun noteOff(timeUs: Long, channel: Int, pitch: Int) =
        TimedChannelEvent(timeUs, byteArrayOf((0x80 or channel).toByte(), pitch.toByte(), 0))
}
