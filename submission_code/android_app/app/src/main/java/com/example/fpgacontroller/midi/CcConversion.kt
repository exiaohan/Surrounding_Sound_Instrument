package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent

/**
 * Rewrites score controllers that the 138K synth ignores into controls it already implements.
 *
 * Runs on the routed stream, so channels are output channels: CH1/2 FM, CH3 piano,
 * CH4–15 PCM ("orchestra") and CH16 drums. The audio-tuning M1 firmware keeps CC11 (expression
 * gain) and CC1 (dynamics, i.e. low-pass brightness) independent on CH4–15, so breath (CC2) is
 * folded multiplicatively into CC11 and brightness (CC74) into CC1.
 * The ESP rebuilds controller state on seek by replaying the latest values in the stream, so
 * emitting converted controllers in place keeps seeking correct.
 *
 * RPN/NRPN: the FM engine implements only RPN 0 (pitch-bend range). On an FM channel that
 * bends, the score's RPN/NRPN stream is reduced to self-contained RPN 0 blocks
 * (101 0, 100 0, 6 semitones, 38 cents, 101 127, 100 127), sent where the range changes and again
 * before every bend gesture. The ESP's seek snapshot replays controllers in numeric order and so
 * cannot rebuild an RPN selection; the closing RPN null makes the replay harmless, and the
 * per-gesture block restores the correct range for the next bend after any seek. This keeps the
 * song in the seekable container.
 */
internal object CcConversion {
    enum class OutputKind { FM, PIANO, ORCH, DRUM }

    data class Stats(
        val breathToExpression: Int = 0,
        val breathToModulation: Int = 0,
        val brightnessToDynamics: Int = 0,
        val softPedalNotes: Int = 0,
        val sostenutoPresses: Int = 0,
        val portamentoDropped: Int = 0,
        val otherDropped: Int = 0,
    ) {
        val notice: String? get() {
            val converted = listOfNotNull(
                breathToExpression.takeIf { it > 0 }?.let { "CC2→CC11 ×$it" },
                breathToModulation.takeIf { it > 0 }?.let { "CC2→CC1 ×$it" },
                brightnessToDynamics.takeIf { it > 0 }?.let { "CC74→CC1 ×$it" },
                softPedalNotes.takeIf { it > 0 }?.let { "CC67弱音踏板→力度×0.75（${it}个音符）" },
                sostenutoPresses.takeIf { it > 0 }?.let { "CC66选择延音→保持踏下时的音符 ×$it" },
            )
            val parts = listOfNotNull(
                converted.takeIf(List<String>::isNotEmpty)?.joinToString("、")?.let { "已转换 $it" },
                portamentoDropped.takeIf { it > 0 }?.let { "忽略不支持的 CC65/CC5/CC84（无滑音）×$it" },
                otherDropped.takeIf { it > 0 }?.let { "已删除其他不支持的控制器 ×$it" },
            )
            return parts.takeIf(List<String>::isNotEmpty)?.joinToString("；")?.plus("。")
        }
    }

    data class Result(val events: List<TimedChannelEvent>, val stats: Stats)

    /** Controllers forwarded unchanged: implemented by the synth, or RPN/NRPN and bank state. */
    private val KEPT_CONTROLLERS = setOf(0, 1, 6, 7, 10, 11, 20, 32, 38, 64, 91, 96, 97, 98, 99, 100, 101, 120, 121, 123)
    private val PORTAMENTO_CONTROLLERS = setOf(5, 65, 84)
    private val PARAMETER_CONTROLLERS = setOf(6, 38, 96, 97, 98, 99, 100, 101)
    private const val CC_BREATH = 2
    private const val CC_SOSTENUTO = 66
    private const val CC_SOFT = 67
    private const val CC_BRIGHTNESS = 74
    private const val PEDAL_ON = 64
    private const val CC_DATA_MSB = 6
    private const val CC_DATA_LSB = 38
    private const val CC_NRPN_LSB = 98
    private const val CC_NRPN_MSB = 99
    private const val CC_RPN_LSB = 100
    private const val CC_RPN_MSB = 101
    private const val RPN_NULL = 127
    private const val BEND_CENTER = 8192
    /** The FM engine's range before any RPN 0: +/-2 semitones, 0 cents. */
    private val DEFAULT_BEND_RANGE = 2 to 0
    const val NEUTRAL_BRIGHTNESS = 64

    fun outputKind(channel: Int): OutputKind = when (channel) {
        0, 1 -> OutputKind.FM
        2 -> OutputKind.PIANO
        15 -> OutputKind.DRUM
        else -> OutputKind.ORCH
    }

    /** CH4–15 expression gain: the latest CC11 scaled by breath (0..127, neutral 127). */
    fun combinedExpression(base: Int, breath: Int): Int = scaled(base, breath, 127)

    /**
     * CH4–15 dynamics (low-pass brightness): the latest CC1 scaled by CC74 brightness. 64 is
     * neutral; lower values darken proportionally and higher values cannot exceed the score's CC1.
     */
    fun combinedDynamics(base: Int, brightness: Int): Int =
        scaled(base, minOf(brightness, NEUTRAL_BRIGHTNESS), NEUTRAL_BRIGHTNESS)

    private fun scaled(base: Int, factor: Int, unity: Int): Int =
        ((base * factor + unity / 2) / unity).coerceIn(0, 127)

    /** Soft pedal: 75% of the Note On velocity, never turning a note into a Note Off. */
    fun softVelocity(velocity: Int): Int = ((velocity * 3 + 2) / 4).coerceIn(1, 127)

    fun convert(events: List<TimedChannelEvent>): Result {
        if (events.none { isController(it) }) return Result(events.toList(), Stats())
        return Converter(events).run()
    }

    private fun isController(event: TimedChannelEvent): Boolean =
        !event.opaqueSystem && event.bytes.size == 3 && (event.bytes[0].toInt() and 0xf0) == 0xb0

    private class Converter(private val events: List<TimedChannelEvent>) {
        private val out = ArrayList<TimedChannelEvent>(events.size)
        private val usesCc1 = BooleanArray(16)
        private val usesBend = BooleanArray(16)
        private val foldsBreath = BooleanArray(16)
        private val foldsBrightness = BooleanArray(16)
        private val expressionBase = IntArray(16) { 127 }
        private val dynamicsBase = IntArray(16) { 127 }
        private val breath = IntArray(16) { 127 }
        private val brightness = IntArray(16) { NEUTRAL_BRIGHTNESS }
        private val emittedExpression = IntArray(16) { -1 }
        private val emittedDynamics = IntArray(16) { -1 }
        private val soft = BooleanArray(16)
        private val sostenuto = Array(16) { Sostenuto() }
        private val bendRange = Array(16) { BendRange() }
        private var stats = Stats()

        fun run(): Result {
            scanControllers()
            for (event in events) process(event)
            val endUs = events.lastOrNull()?.timeUs ?: 0L
            for (channel in 0 until 16) flushDeferred(channel, endUs)
            return Result(out.toList(), stats)
        }

        private fun scanControllers() {
            for (event in events) {
                if (!event.opaqueSystem && event.bytes.size == 3 && (event.bytes[0].toInt() and 0xf0) == 0xe0) {
                    usesBend[event.bytes[0].toInt() and 0x0f] = true
                }
                if (!isController(event)) continue
                val channel = event.bytes[0].toInt() and 0x0f
                val orchestra = outputKind(channel) == OutputKind.ORCH
                when (event.bytes[1].toInt() and 0x7f) {
                    1 -> usesCc1[channel] = true
                    CC_BREATH -> if (orchestra) foldsBreath[channel] = true
                    CC_BRIGHTNESS -> if (orchestra) foldsBrightness[channel] = true
                }
            }
        }

        private fun process(event: TimedChannelEvent) {
            val bytes = event.bytes
            val status = bytes.firstOrNull()?.toInt()?.and(0xff) ?: return
            if (event.opaqueSystem || status !in 0x80..0xef) {
                out += event
                return
            }
            val channel = status and 0x0f
            val command = status and 0xf0
            when {
                command == 0xb0 && bytes.size == 3 -> controller(event, channel, bytes[1].toInt() and 0x7f, bytes[2].toInt() and 0x7f)
                command == 0xe0 && bytes.size == 3 && outputKind(channel) == OutputKind.FM -> pitchBend(event, channel)
                command == 0x90 && bytes.size == 3 && (bytes[2].toInt() and 0x7f) > 0 -> noteOn(event, channel)
                (command == 0x80 || command == 0x90) && bytes.size == 3 -> noteOff(event, channel)
                else -> out += event
            }
        }

        private fun controller(event: TimedChannelEvent, channel: Int, number: Int, value: Int) {
            val kind = outputKind(channel)
            when {
                number == 11 && foldsBreath[channel] -> {
                    expressionBase[channel] = value
                    emitExpression(event.timeUs, channel)
                }
                number == 1 && foldsBrightness[channel] -> {
                    dynamicsBase[channel] = value
                    emitDynamics(event.timeUs, channel)
                }
                number == 120 || number == 123 -> {
                    sostenuto[channel].clear()
                    out += event
                }
                number == 121 -> resetControllers(event, channel)
                // RPN/NRPN only act on the FM engine, which implements only RPN 0 (pitch-bend
                // range); sample channels and FM channels that never bend drop them.
                number in PARAMETER_CONTROLLERS && (kind != OutputKind.FM || !usesBend[channel]) ->
                    stats = stats.copy(otherDropped = stats.otherDropped + 1)
                number in PARAMETER_CONTROLLERS -> parameterController(event.timeUs, channel, number, value)
                number in KEPT_CONTROLLERS -> out += event
                number == CC_BREATH -> breathController(event, channel, kind, value)
                number == CC_BRIGHTNESS && kind == OutputKind.ORCH -> {
                    brightness[channel] = value
                    stats = stats.copy(brightnessToDynamics = stats.brightnessToDynamics + 1)
                    emitDynamics(event.timeUs, channel)
                }
                number == CC_SOFT -> soft[channel] = value >= PEDAL_ON
                number == CC_SOSTENUTO -> sostenutoPedal(event.timeUs, channel, value >= PEDAL_ON)
                number in PORTAMENTO_CONTROLLERS -> stats = stats.copy(portamentoDropped = stats.portamentoDropped + 1)
                else -> stats = stats.copy(otherDropped = stats.otherDropped + 1)
            }
        }

        private fun breathController(event: TimedChannelEvent, channel: Int, kind: OutputKind, value: Int) {
            when {
                kind == OutputKind.ORCH -> {
                    breath[channel] = value
                    stats = stats.copy(breathToExpression = stats.breathToExpression + 1)
                    emitExpression(event.timeUs, channel)
                }
                kind == OutputKind.FM && !usesCc1[channel] -> {
                    out += controlChange(event.timeUs, channel, 1, value)
                    stats = stats.copy(breathToModulation = stats.breathToModulation + 1)
                }
                else -> stats = stats.copy(otherDropped = stats.otherDropped + 1)
            }
        }

        /**
         * Follows the score's RPN/NRPN selection on a bending FM channel. Only data entry for
         * RPN 0 changes anything the synth implements; it updates the range, which is then sent
         * as one block. NRPN, other RPNs and data increment/decrement are not implemented by the
         * synth and are dropped.
         */
        private fun parameterController(timeUs: Long, channel: Int, number: Int, value: Int) {
            val state = bendRange[channel]
            when (number) {
                CC_RPN_MSB -> { state.rpnMsb = value; state.nrpn = false }
                CC_RPN_LSB -> { state.rpnLsb = value; state.nrpn = false }
                CC_NRPN_MSB, CC_NRPN_LSB -> state.nrpn = true
                CC_DATA_MSB, CC_DATA_LSB -> if (!state.nrpn && state.rpnMsb == 0 && state.rpnLsb == 0) {
                    state.range = if (number == CC_DATA_MSB) value to state.range.second else state.range.first to value
                    state.used = true
                    // At the centre the next bend gesture carries the range; mid-bend it applies now.
                    if (state.bend != BEND_CENTER) emitBendRange(timeUs, channel)
                    return
                }
            }
            stats = stats.copy(otherDropped = stats.otherDropped + 1)
        }

        /** A bend leaving the centre starts a gesture; it is preceded by the range it needs. */
        private fun pitchBend(event: TimedChannelEvent, channel: Int) {
            val value = (event.bytes[1].toInt() and 0x7f) or ((event.bytes[2].toInt() and 0x7f) shl 7)
            val state = bendRange[channel]
            if (state.used && state.bend == BEND_CENTER && value != BEND_CENTER) emitBendRange(event.timeUs, channel)
            state.bend = value
            out += event
        }

        private fun emitBendRange(timeUs: Long, channel: Int) {
            val (semitones, cents) = bendRange[channel].range
            for ((number, value) in listOf(CC_RPN_MSB to 0, CC_RPN_LSB to 0, CC_DATA_MSB to semitones,
                CC_DATA_LSB to cents, CC_RPN_MSB to RPN_NULL, CC_RPN_LSB to RPN_NULL)) {
                out += controlChange(timeUs, channel, number, value)
            }
        }

        /** CC121 resets expression and dynamics to 127 in the synth and, per GM RP-015, releases both pedals. */
        private fun resetControllers(event: TimedChannelEvent, channel: Int) {
            // The synth centres the bend and deselects the RPN but keeps the bend range.
            bendRange[channel].apply { bend = BEND_CENTER; rpnMsb = RPN_NULL; rpnLsb = RPN_NULL; nrpn = false }
            flushDeferred(channel, event.timeUs)
            sostenuto[channel].down = false
            soft[channel] = false
            expressionBase[channel] = 127
            dynamicsBase[channel] = 127
            breath[channel] = 127
            brightness[channel] = NEUTRAL_BRIGHTNESS
            if (outputKind(channel) == OutputKind.ORCH) {
                emittedExpression[channel] = 127
                emittedDynamics[channel] = 127
            }
            out += event
        }

        private fun emitExpression(timeUs: Long, channel: Int) {
            val value = combinedExpression(expressionBase[channel], breath[channel])
            if (value == emittedExpression[channel]) return
            emittedExpression[channel] = value
            out += controlChange(timeUs, channel, 11, value)
        }

        private fun emitDynamics(timeUs: Long, channel: Int) {
            val value = combinedDynamics(dynamicsBase[channel], brightness[channel])
            if (value == emittedDynamics[channel]) return
            emittedDynamics[channel] = value
            out += controlChange(timeUs, channel, 1, value)
        }

        private fun noteOn(event: TimedChannelEvent, channel: Int) {
            val pitch = event.bytes[1].toInt() and 0x7f
            val state = sostenuto[channel]
            // A re-struck latched key must release its deferred voice first; the synth always
            // releases the oldest matching voice, so a later Note Off would hit the wrong one.
            if (state.deferred[pitch] > 0) flushPitch(channel, pitch, event.timeUs)
            state.held[pitch]++
            if (!soft[channel]) {
                out += event
                return
            }
            val bytes = event.bytes.copyOf()
            bytes[2] = softVelocity(bytes[2].toInt() and 0x7f).toByte()
            out += TimedChannelEvent(event.timeUs, bytes)
            stats = stats.copy(softPedalNotes = stats.softPedalNotes + 1)
        }

        private fun noteOff(event: TimedChannelEvent, channel: Int) {
            val pitch = event.bytes[1].toInt() and 0x7f
            val state = sostenuto[channel]
            if (state.held[pitch] > 0) state.held[pitch]--
            if (state.down && state.latched[pitch] > 0) {
                state.latched[pitch]--
                state.deferred[pitch]++
                state.deferredOffs += event
                return
            }
            if (state.deferred[pitch] > 0) flushPitch(channel, pitch, event.timeUs)
            out += event
        }

        private fun sostenutoPedal(timeUs: Long, channel: Int, pressed: Boolean) {
            val state = sostenuto[channel]
            if (pressed == state.down) return
            if (pressed) {
                state.down = true
                state.held.copyInto(state.latched)
                stats = stats.copy(sostenutoPresses = stats.sostenutoPresses + 1)
            } else {
                flushDeferred(channel, timeUs)
                state.down = false
            }
        }

        private fun flushPitch(channel: Int, pitch: Int, timeUs: Long) {
            val state = sostenuto[channel]
            val (matching, others) = state.deferredOffs.partition { (it.bytes[1].toInt() and 0x7f) == pitch }
            matching.forEach { out += TimedChannelEvent(timeUs, it.bytes) }
            state.deferredOffs.clear()
            state.deferredOffs.addAll(others)
            state.deferred[pitch] = 0
            state.latched[pitch] = 0
        }

        private fun flushDeferred(channel: Int, timeUs: Long) {
            val state = sostenuto[channel]
            state.deferredOffs.forEach { out += TimedChannelEvent(timeUs, it.bytes) }
            state.deferredOffs.clear()
            state.deferred.fill(0)
            state.latched.fill(0)
        }
    }

    /** RPN selection and pitch-bend range of one FM output channel, as the score sets them. */
    private class BendRange {
        var rpnMsb = RPN_NULL
        var rpnLsb = RPN_NULL
        var nrpn = false
        var range = DEFAULT_BEND_RANGE
        /** True once the score set RPN 0; from then on every bend gesture carries the range. */
        var used = false
        var bend = BEND_CENTER
    }

    /** Sostenuto latch for one output channel: keys held at press keep sounding until release. */
    private class Sostenuto {
        var down = false
        val held = IntArray(128)
        val latched = IntArray(128)
        val deferred = IntArray(128)
        val deferredOffs = ArrayList<TimedChannelEvent>()

        fun clear() {
            held.fill(0)
            latched.fill(0)
            deferred.fill(0)
            deferredOffs.clear()
        }
    }

    private fun controlChange(timeUs: Long, channel: Int, number: Int, value: Int): TimedChannelEvent =
        TimedChannelEvent(timeUs, byteArrayOf((0xb0 or channel).toByte(), number.toByte(), value.toByte()))
}
