package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Replaces the score-assigned PCM timbre on output CH15 (index 14) with a user-selected one.
 *
 * Every bank select and Program Change on CH15, including the router's per-Note-On re-emits,
 * is rewritten to the selected timbre. Notes outside its range move by octaves ([OctaveFit]);
 * notes no octave can place are removed with their Note Offs, so [SampleResourceCatalog.plan]
 * never fails because of the override.
 */
internal object Channel15Override {
    const val OUTPUT_CHANNEL = 14

    data class Result(val events: List<TimedChannelEvent>, val removedNotes: Int, val shiftedNotes: Int = 0)

    fun notice(name: String, removedNotes: Int, shiftedNotes: Int = 0): String =
        "CH15已改用所选音色：$name" +
            (if (shiftedNotes > 0) "；${shiftedNotes}个音符超出音域，已移八度" else "") +
            (if (removedNotes > 0) "；${removedNotes}个音符无法放入音域，已移除" else "") + "。"

    fun apply(events: List<TimedChannelEvent>, timbre: PcmTimbre): Result {
        val out = ArrayList<TimedChannelEvent>(events.size + 2)
        // Per source pitch: the pitch each held note was moved to, or null when removed.
        val keptByPitch = Array(128) { ArrayDeque<Int?>() }
        var bankSent = false
        var programmed = false
        var removed = 0
        var shifted = 0
        fun selectTimbre(timeUs: Long) {
            if (!bankSent) {
                // Original bank selects on CH15 are discarded, so the bank is sent once up front.
                out += message(timeUs, 0xb0, 0, timbre.bankMsb)
                out += message(timeUs, 0xb0, 32, timbre.bankLsb)
                bankSent = true
            }
            out += message(timeUs, 0xc0, timbre.program)
            programmed = true
        }
        for (event in events) {
            val bytes = event.bytes
            val status = bytes.firstOrNull()?.toInt()?.and(0xff)
            if (event.opaqueSystem || status == null || status !in 0x80..0xef || (status and 0x0f) != OUTPUT_CHANNEL) {
                out += event
                continue
            }
            val command = status and 0xf0
            val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            val data2 = bytes.getOrElse(2) { 0 }.toInt() and 0x7f
            when {
                command == 0xb0 && (data1 == 0 || data1 == 32) -> Unit
                command == 0xc0 -> selectTimbre(event.timeUs)
                command == 0x90 && data2 > 0 -> {
                    val pitch = OctaveFit.fit(OUTPUT_CHANNEL, timbre.program, timbre.bankMsb, timbre.bankLsb, data1, data2)
                    keptByPitch[data1].addLast(pitch)
                    if (pitch == null) {
                        removed++
                    } else {
                        if (!programmed) selectTimbre(event.timeUs)
                        if (pitch != data1) shifted++
                        out += withPitch(event, pitch)
                    }
                }
                command == 0x80 || command == 0x90 -> {
                    val queue = keptByPitch[data1]
                    if (queue.isEmpty()) out += event
                    else queue.removeFirst()?.let { out += withPitch(event, it) }
                }
                else -> out += event
            }
        }
        return Result(out.toList(), removed, shifted)
    }

    /** Bank select and Program Change that select [timbre] on output CH15. */
    fun selection(timeUs: Long, timbre: PcmTimbre): List<TimedChannelEvent> = listOf(
        message(timeUs, 0xb0, 0, timbre.bankMsb), message(timeUs, 0xb0, 32, timbre.bankLsb),
        message(timeUs, 0xc0, timbre.program))

    private fun withPitch(event: TimedChannelEvent, pitch: Int): TimedChannelEvent {
        if ((event.bytes[1].toInt() and 0x7f) == pitch) return event
        val bytes = event.bytes.copyOf()
        bytes[1] = pitch.toByte()
        return TimedChannelEvent(event.timeUs, bytes)
    }

    private fun message(timeUs: Long, command: Int, data1: Int, data2: Int? = null): TimedChannelEvent {
        val status = (command or OUTPUT_CHANNEL).toByte()
        val bytes = if (data2 == null) byteArrayOf(status, data1.toByte()) else byteArrayOf(status, data1.toByte(), data2.toByte())
        return TimedChannelEvent(timeUs, bytes)
    }
}
