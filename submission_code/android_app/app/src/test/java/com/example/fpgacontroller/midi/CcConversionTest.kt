package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.MidiTestFiles.ev
import com.example.fpgacontroller.midi.MidiTestFiles.messages
import com.example.fpgacontroller.midi.MidiTestFiles.smf
import java.io.ByteArrayOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class CcConversionTest {
    private val violin = ev(0, 0xc0, 40)
    private val orchChannel = 3 // A single violin source is routed to output CH4.

    private fun parse(vararg events: Pair<Int, IntArray>): ParsedSmf =
        SmfParser.parseForSampleChannels(smf(listOf(*events)))

    private fun controllerValues(parsed: ParsedSmf, channel: Int, number: Int): List<Int> =
        messages(parsed).filter { it.channel == channel && it.isController(number) }.map { it.bytes[2] }

    @Test
    fun breathBecomesExpressionOnPcmChannels() {
        val parsed = parse(violin, ev(0, 0xb0, 2, 64), ev(0, 0x90, 67, 100), ev(480, 0x80, 67, 0))
        assertEquals(mapOf(1 to 4), parsed.channelMapping)
        assertEquals(listOf(64), controllerValues(parsed, orchChannel, 11))
        assertTrue(controllerValues(parsed, orchChannel, 2).isEmpty())
        assertTrue(parsed.routingNotice.orEmpty().contains("已转换 CC2→CC11 ×1"))
    }

    @Test
    fun breathMultipliesWithScoreExpressionAndIsReEmittedWhenEitherChanges() {
        val parsed = parse(
            violin, ev(0, 0xb0, 11, 100), ev(0, 0xb0, 2, 64), ev(0, 0x90, 67, 100),
            ev(240, 0xb0, 11, 80), ev(240, 0xb0, 2, 127), ev(0, 0x80, 67, 0),
        )
        // 100, then 100*64/127, then 80*64/127, then 80*127/127.
        assertEquals(listOf(100, 50, 40, 80), controllerValues(parsed, orchChannel, 11))
        assertTrue(controllerValues(parsed, orchChannel, 2).isEmpty())
    }

    @Test
    fun brightnessFoldsIntoCc1DynamicsAndLeavesExpressionGainAlone() {
        val parsed = parse(
            violin, ev(0, 0xb0, 1, 100), ev(0, 0xb0, 11, 90), ev(0, 0xb0, 74, 32), ev(0, 0x90, 67, 100),
            ev(240, 0xb0, 74, 100), ev(240, 0x80, 67, 0),
        )
        // CC74 64 is neutral; 32 halves the dynamics, values above 64 restore the score's CC1.
        assertEquals(listOf(100, 50, 100), controllerValues(parsed, orchChannel, 1))
        assertEquals(listOf(90), controllerValues(parsed, orchChannel, 11))
        assertTrue(controllerValues(parsed, orchChannel, 74).isEmpty())
        assertTrue(parsed.routingNotice.orEmpty().contains("CC74→CC1 ×2"))
        assertEquals(127, CcConversion.combinedDynamics(127, 127))
        assertEquals(50, CcConversion.combinedDynamics(100, 32))
        assertEquals(127, CcConversion.combinedExpression(127, 127))
        assertEquals(50, CcConversion.combinedExpression(100, 64))
    }

    @Test
    fun breathScalesOnlyExpressionGainNotDynamics() {
        val parsed = parse(
            violin, ev(0, 0xb0, 1, 80), ev(0, 0xb0, 11, 100), ev(0, 0xb0, 2, 64), ev(0, 0x90, 67, 100),
            ev(240, 0x80, 67, 0),
        )
        assertEquals(listOf(80), controllerValues(parsed, orchChannel, 1))
        assertEquals(listOf(100, 50), controllerValues(parsed, orchChannel, 11))
    }

    @Test
    fun channelsWithoutBreathOrBrightnessKeepTheirCc1AndCc11Untouched() {
        val parsed = parse(violin, ev(0, 0xb0, 1, 90), ev(0, 0xb0, 11, 70), ev(0, 0x90, 67, 100), ev(480, 0x80, 67, 0))
        assertEquals(listOf(90), controllerValues(parsed, orchChannel, 1))
        assertEquals(listOf(70), controllerValues(parsed, orchChannel, 11))
        assertNull(CcConversion.Stats().notice)
    }

    @Test
    fun breathDrivesFmModulationOnlyWhenTheChannelHasNoCc1() {
        val fm = listOf(ev(0, 0xb0, 0, 1), ev(0, 0xc0, 4))
        // PCM channels are preferred; fill them so this part is routed to FM.
        val breathOnly = SmfParser.parseForSampleChannels(smf(fm + listOf(
            ev(0, 0xb0, 2, 90), ev(0, 0x90, 60, 100), ev(480, 0x80, 60, 0)), MidiTestFiles.pcmFillers(listOf(60))))
        assertEquals(1, breathOnly.channelMapping[1])
        assertEquals(listOf(90), controllerValues(breathOnly, 0, 1))
        assertTrue(controllerValues(breathOnly, 0, 2).isEmpty())
        assertTrue(breathOnly.routingNotice.orEmpty().contains("CC2→CC1 ×1"))

        val withOwnCc1 = SmfParser.parseForSampleChannels(smf(fm + listOf(
            ev(0, 0xb0, 1, 20), ev(0, 0xb0, 2, 90), ev(0, 0x90, 60, 100), ev(480, 0x80, 60, 0)), MidiTestFiles.pcmFillers(listOf(60))))
        assertEquals(listOf(20), controllerValues(withOwnCc1, 0, 1))
        assertTrue(controllerValues(withOwnCc1, 0, 2).isEmpty())
    }

    @Test
    fun breathAndBrightnessAreDroppedOnPianoAndDrums() {
        val piano = SmfParser.parseForSampleChannels(smf(listOf(
            ev(0, 0xc0, 0), ev(0, 0xb0, 2, 50), ev(0, 0xb0, 74, 20), ev(0, 0x90, 60, 100), ev(480, 0x80, 60, 0))))
        assertEquals(mapOf(1 to 3), piano.channelMapping)
        assertTrue(messages(piano).none { it.command == 0xb0 && it.bytes[1] in setOf(1, 2, 11, 74) })
        val drums = SmfParser.parseForSampleChannels(smf(listOf(
            ev(0, 0xb9, 2, 50), ev(0, 0x99, 36, 100), ev(480, 0x89, 36, 0))))
        assertTrue(messages(drums).none { it.command == 0xb0 && it.bytes[1] in setOf(1, 2, 11) })
        assertTrue(drums.routingNotice.orEmpty().contains("已删除其他不支持的控制器 ×1"))
    }

    @Test
    fun unsupportedControllersAndSampleChannelRpnAreRemovedWhileSupportedOnesStay() {
        val parsed = parse(
            violin, ev(0, 0xb0, 65, 127), ev(0, 0xb0, 5, 10), ev(0, 0xb0, 84, 60),
            ev(0, 0xb0, 71, 64), ev(0, 0xb0, 93, 40), ev(0, 0xb0, 4, 10),
            ev(0, 0xb0, 7, 90), ev(0, 0xb0, 10, 30), ev(0, 0xb0, 91, 50), ev(0, 0xb0, 20, 64),
            ev(0, 0xb0, 101, 0), ev(0, 0xb0, 100, 0), ev(0, 0xb0, 6, 2), ev(0, 0xb0, 38, 0),
            ev(0, 0x90, 67, 100), ev(480, 0x80, 67, 0),
        )
        val numbers = messages(parsed).filter { it.command == 0xb0 }.map { it.bytes[1] }
        assertTrue(numbers.none { it in setOf(65, 5, 84, 71, 93, 4) })
        // RPN/NRPN only act on the FM channels; the violin's sample channel ignores them.
        assertEquals(listOf(7, 10, 91, 20), numbers)
        assertFalse(parsed.music.requiresFpm3)
        assertTrue(parsed.routingNotice.orEmpty().contains(
            "忽略不支持的 CC65/CC5/CC84（无滑音）×3；已删除其他不支持的控制器 ×7。"))
    }

    @Test
    fun noticeListsConversionsBeforeDrops() {
        val stats = CcConversion.Stats(breathToExpression = 2, softPedalNotes = 1, portamentoDropped = 1, otherDropped = 4)
        assertEquals("已转换 CC2→CC11 ×2、CC67弱音踏板→力度×0.75（1个音符）；" +
            "忽略不支持的 CC65/CC5/CC84（无滑音）×1；已删除其他不支持的控制器 ×4。", stats.notice)
    }

    @Test
    fun softPedalScalesVelocityAndThePlanUsesTheFinalVelocityLayer() {
        val strings = ev(0, 0xc0, 48)
        val parsed = parse(
            strings, ev(0, 0xb0, 67, 127), ev(0, 0x90, 67, 100), ev(240, 0x80, 67, 0),
            ev(0, 0xb0, 67, 0), ev(0, 0x90, 69, 100), ev(240, 0x80, 69, 0),
        )
        val noteOns = messages(parsed).filter { it.isNoteOn }
        assertEquals(listOf(75, 100), noteOns.map { it.bytes[2] })
        assertTrue(messages(parsed).none { it.command == 0xb0 && it.bytes[1] == 67 })
        assertEquals(listOf(75, 100), parsed.sampleNoteUses.map { it.velocity })
        val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
        assertTrue(136 in plan.resourceIds) // Strings soft-velocity layer selected by velocity 75.
        assertTrue(plan.flags and SampleResourceCatalog.PLAN_FLAG_SOFT_LAYERS != 0)
        assertEquals(1, CcConversion.softVelocity(1))
        assertTrue(parsed.routingNotice.orEmpty().contains("CC67弱音踏板→力度×0.75（1个音符）"))
    }

    @Test
    fun sostenutoHoldsOnlyNotesDownAtPressUntilRelease() {
        val parsed = parse(
            violin, ev(0, 0x90, 67, 100), ev(10, 0xb0, 66, 127), ev(10, 0x80, 67, 0),
            ev(10, 0x90, 72, 100), ev(10, 0x80, 72, 0), ev(10, 0xb0, 66, 0), ev(10, 0x90, 74, 100), ev(10, 0x80, 74, 0),
        )
        val notes = messages(parsed).filter { it.isNoteOn || it.isNoteOff }
        assertEquals(listOf("on67", "on72", "off72", "off67", "on74", "off74"),
            notes.map { (if (it.isNoteOn) "on" else "off") + it.bytes[1] })
        val releaseUs = 50L * 500_000L / 480L
        assertEquals(releaseUs, notes.first { it.isNoteOff && it.bytes[1] == 67 }.timeUs)
        assertTrue(messages(parsed).none { it.command == 0xb0 && it.bytes[1] in setOf(64, 66) })
        assertTrue(parsed.routingNotice.orEmpty().contains("CC66选择延音→保持踏下时的音符 ×1"))
    }

    @Test
    fun sostenutoReleasesALatchedVoiceBeforeTheSameKeyIsStruckAgain() {
        val parsed = parse(
            violin, ev(0, 0x90, 67, 100), ev(10, 0xb0, 66, 127), ev(10, 0x80, 67, 0),
            ev(10, 0x90, 67, 90), ev(10, 0x80, 67, 0), ev(10, 0xb0, 66, 0),
        )
        val notes = messages(parsed).filter { it.isNoteOn || it.isNoteOff }
        assertEquals(listOf("on", "off", "on", "off"), notes.map { if (it.isNoteOn) "on" else "off" })
        assertEquals(notes[1].timeUs, notes[2].timeUs)
    }

    @Test
    fun sostenutoStillDownAtTheEndReleasesItsNotes() {
        val parsed = parse(violin, ev(0, 0x90, 67, 100), ev(10, 0xb0, 66, 127), ev(10, 0x80, 67, 0))
        assertEquals(1, messages(parsed).count { it.isNoteOff })
        assertFalse(messages(parsed).any { it.command == 0xb0 && it.bytes[1] == 66 })
    }

    @Test
    fun plainDetailedParseKeepsEveryController() {
        val parsed = SmfParser.parseDetailed(smf(listOf(violin, ev(0, 0xb0, 2, 64), ev(0, 0xb0, 65, 127),
            ev(0, 0x90, 67, 100), ev(480, 0x80, 67, 0))))
        assertEquals(listOf(2, 65), messages(parsed).filter { it.command == 0xb0 }.map { it.bytes[1] })
    }
}

/** Builds small Standard MIDI Files and reads routed FPM2/FPM3 payloads back for assertions. */
internal object MidiTestFiles {
    data class Message(val timeUs: Long, val bytes: List<Int>) {
        val channel: Int get() = bytes[0] and 0x0f
        val command: Int get() = bytes[0] and 0xf0
        fun isController(number: Int): Boolean = command == 0xb0 && bytes[1] == number
        val isNoteOn: Boolean get() = command == 0x90 && bytes[2] > 0
        val isNoteOff: Boolean get() = command == 0x80 || (command == 0x90 && bytes[2] == 0)
    }

    /**
     * A track of 12 parts (source CH3–CH9, CH11–CH15) holding [pitches] for [ticks]. Their programs
     * are the 12 fixed orchestral timbres, whose home channels are CH4–CH15, so they claim every
     * melodic PCM channel first; a further part sounding one of those pitches must use FM.
     */
    fun pcmFillers(pitches: List<Int>, ticks: Int = 100_000): List<Pair<Int, IntArray>> {
        val channels = (2..14).filter { it != 9 }
        val programs = listOf(40, 41, 42, 43, 71, 68, 56, 57, 60, 58, 73, 46)
        return channels.mapIndexed { i, ch -> ev(0, 0xc0 or ch, programs[i]) } +
            channels.flatMap { ch -> pitches.map { ev(0, 0x90 or ch, it, 100) } } +
            channels.flatMapIndexed { i, ch -> pitches.mapIndexed { j, p -> ev(if (i == 0 && j == 0) ticks else 0, 0x80 or ch, p, 0) } }
    }

    /** Format 1 file at 480 PPQN; each track is a list of (delta ticks, message bytes). */
    fun smf(vararg tracks: List<Pair<Int, IntArray>>): ByteArray = ByteArrayOutputStream().apply {
        write("MThd".toByteArray(Charsets.US_ASCII))
        write(be32(6)); write(be16(1)); write(be16(tracks.size)); write(be16(480))
        for (track in tracks) {
            val body = ByteArrayOutputStream()
            for ((delta, message) in track) {
                body.write(vlq(delta))
                message.forEach { body.write(it) }
            }
            body.write(byteArrayOf(0, 0xff.toByte(), 0x2f, 0))
            write("MTrk".toByteArray(Charsets.US_ASCII))
            write(be32(body.size()))
            write(body.toByteArray())
        }
    }.toByteArray()

    fun ev(delta: Int, vararg bytes: Int): Pair<Int, IntArray> = delta to bytes

    fun messages(parsed: ParsedSmf): List<Message> {
        val payload = parsed.music.payload
        return (0 until parsed.music.eventCount).map { index ->
            if (parsed.music.requiresFpm3) {
                val record = SmfParser.HEADER_SIZE + index * SmfParser.FPM3_RECORD_SIZE
                val offset = le(payload, record + 8, 4).toInt()
                val length = le(payload, record + 12, 4).toInt()
                Message(le(payload, record, 8), (offset until offset + length).map { payload[it].toInt() and 0xff })
            } else {
                val record = SmfParser.HEADER_SIZE + index * SmfParser.RECORD_SIZE
                val length = payload[record + 8].toInt() and 0xff
                Message(le(payload, record, 8), (0 until length).map { payload[record + 9 + it].toInt() and 0xff })
            }
        }
    }

    private fun le(bytes: ByteArray, offset: Int, count: Int): Long =
        (0 until count).fold(0L) { acc, i -> acc or ((bytes[offset + i].toLong() and 0xff) shl (8 * i)) }

    private fun be16(value: Int): ByteArray = byteArrayOf((value ushr 8).toByte(), value.toByte())
    private fun be32(value: Int): ByteArray =
        byteArrayOf((value ushr 24).toByte(), (value ushr 16).toByte(), (value ushr 8).toByte(), value.toByte())

    private fun vlq(value: Int): ByteArray {
        var remaining = value ushr 7
        val encoded = arrayListOf(value and 0x7f)
        while (remaining > 0) {
            encoded += (remaining and 0x7f) or 0x80
            remaining = remaining ushr 7
        }
        return encoded.asReversed().map(Int::toByte).toByteArray()
    }
}
