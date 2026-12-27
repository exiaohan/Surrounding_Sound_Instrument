package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Moves PCM notes (output CH3–CH15) that the selected timbre cannot play by whole octaves
 * until they fall inside its sampled range. Notes no octave can place are removed. Each
 * Note Off follows its Note On, so held notes stay balanced.
 */
internal object OctaveFit {
    private const val FIRST_PCM_CHANNEL = 2
    private const val LAST_PCM_CHANNEL = 14
    private const val OCTAVE = 12

    data class Result(val events: List<TimedChannelEvent>, val shifted: Map<Int, Int>, val removed: Map<Int, Int>)

    fun notice(result: Result): String? {
        val parts = (result.shifted.keys + result.removed.keys).toSortedSet().map { channel ->
            val shifted = result.shifted[channel]?.let { "${it}个移八度" }
            val removed = result.removed[channel]?.let { "${it}个无法放入音域已省略" }
            "CH${channel + 1}超出音色音域的音符：" + listOfNotNull(shifted, removed).joinToString("，")
        }
        return parts.takeIf { it.isNotEmpty() }?.joinToString("；")?.plus("。")
    }

    fun apply(events: List<TimedChannelEvent>): Result {
        val program = IntArray(16)
        val bankMsb = IntArray(16)
        val bankLsb = IntArray(16)
        // Per channel and source pitch: the pitch each held Note On was moved to, or null if removed.
        val held = Array(16) { Array(128) { ArrayDeque<Int?>() } }
        val shifted = sortedMapOf<Int, Int>()
        val removed = sortedMapOf<Int, Int>()
        val out = ArrayList<TimedChannelEvent>(events.size)
        for (event in events) {
            val bytes = event.bytes
            val status = bytes.firstOrNull()?.toInt()?.and(0xff)
            if (event.opaqueSystem || status == null || status !in 0x80..0xef) {
                out += event
                continue
            }
            val channel = status and 0x0f
            val command = status and 0xf0
            val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            val data2 = bytes.getOrElse(2) { 0 }.toInt() and 0x7f
            when {
                command == 0xb0 && data1 == 0 -> bankMsb[channel] = data2
                command == 0xb0 && data1 == 32 -> bankLsb[channel] = data2
                command == 0xc0 -> program[channel] = data1
            }
            if (channel !in FIRST_PCM_CHANNEL..LAST_PCM_CHANNEL || (command != 0x80 && command != 0x90) || bytes.size < 3) {
                out += event
                continue
            }
            if (command == 0x90 && data2 > 0) {
                val target = fit(channel, program[channel], bankMsb[channel], bankLsb[channel], data1, data2)
                held[channel][data1].addLast(target)
                when (target) {
                    null -> removed.merge(channel, 1, Int::plus)
                    data1 -> out += event
                    else -> {
                        shifted.merge(channel, 1, Int::plus)
                        out += withPitch(event, target)
                    }
                }
            } else {
                val queue = held[channel][data1]
                if (queue.isEmpty()) {
                    out += event
                } else {
                    queue.removeFirst()?.let { target -> out += if (target == data1) event else withPitch(event, target) }
                }
            }
        }
        return Result(out, shifted, removed)
    }

    /** Nearest octave of [pitch] the timbre can play, the pitch itself if playable, or null. */
    fun fit(channel: Int, program: Int, msb: Int, lsb: Int, pitch: Int, velocity: Int): Int? {
        fun playable(candidate: Int) = SampleResourceCatalog.isPlayable(
            SampleNoteUse(channel + 1, program, msb, lsb, candidate, velocity))
        if (playable(pitch)) return pitch
        for (octaves in 1..10) {
            for (candidate in intArrayOf(pitch - octaves * OCTAVE, pitch + octaves * OCTAVE)) {
                if (candidate in 0..127 && playable(candidate)) return candidate
            }
        }
        return null
    }

    private fun withPitch(event: TimedChannelEvent, pitch: Int): TimedChannelEvent {
        val bytes = event.bytes.copyOf()
        bytes[1] = pitch.toByte()
        return TimedChannelEvent(event.timeUs, bytes)
    }
}
