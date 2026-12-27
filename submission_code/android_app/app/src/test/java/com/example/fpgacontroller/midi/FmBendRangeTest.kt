package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.MidiTestFiles.ev
import com.example.fpgacontroller.midi.MidiTestFiles.messages
import com.example.fpgacontroller.midi.MidiTestFiles.smf
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** RPN/NRPN on bending FM parts become self-contained RPN 0 blocks so the song stays seekable. */
class FmBendRangeTest {
    private val block12 = listOf(101 to 0, 100 to 0, 6 to 12, 38 to 0, 101 to 127, 100 to 127)

    private fun fmLead(vararg events: Pair<Int, IntArray>): ParsedSmf =
        SmfParser.parseForSampleChannels(smf(listOf(*events)), mode = RoutingMode.FM_LEAD)

    private fun fmChannel(parsed: ParsedSmf): Int = parsed.channelMapping.getValue(1) - 1

    /** Controllers and bends on [channel], in order: CC as number to value, bends as -1 to 14-bit value. */
    private fun stream(parsed: ParsedSmf, channel: Int): List<Pair<Int, Int>> =
        messages(parsed).filter { it.channel == channel && (it.command == 0xb0 || it.command == 0xe0) }
            .filter { it.command == 0xe0 || it.bytes[1] in setOf(6, 38, 98, 99, 100, 101) }
            .map { if (it.command == 0xe0) -1 to (it.bytes[1] or (it.bytes[2] shl 7)) else it.bytes[1] to it.bytes[2] }

    @Test
    fun scoreRpnBecomesARangeBlockBeforeEachBendAndTheSongStaysSeekable() {
        val parsed = fmLead(
            ev(0, 0xc0, 81),
            ev(0, 0xb0, 101, 0), ev(0, 0xb0, 100, 0), ev(0, 0xb0, 6, 12), // range ±12
            ev(0, 0xb0, 99, 1), ev(0, 0xb0, 98, 8), ev(0, 0xb0, 6, 70),   // NRPN: not implemented
            ev(0, 0x90, 60, 100),
            ev(100, 0xe0, 0, 80), ev(100, 0xe0, 0, 64),                  // first bend gesture
            ev(100, 0xe0, 0, 48), ev(100, 0xe0, 0, 64),                  // second bend gesture
            ev(100, 0x80, 60, 0),
        )
        val fm = fmChannel(parsed)
        assertTrue(parsed.channelMapping.toString(), fm in 0..1)
        assertFalse("RPN alone must not force the unseekable container", parsed.music.requiresFpm3)
        val expected = block12 + listOf(-1 to 80 * 128, -1 to 8192) + block12 + listOf(-1 to 48 * 128, -1 to 8192)
        assertEquals(expected, stream(parsed, fm))
    }

    @Test
    fun rangeChangedDuringABendIsSentAtOnce() {
        val parsed = fmLead(
            ev(0, 0xc0, 81), ev(0, 0x90, 60, 100),
            ev(0, 0xe0, 0, 80),
            ev(10, 0xb0, 101, 0), ev(0, 0xb0, 100, 0), ev(0, 0xb0, 6, 12),
            ev(10, 0xe0, 0, 64), ev(10, 0x80, 60, 0),
        )
        assertEquals(listOf(-1 to 80 * 128) + block12 + listOf(-1 to 8192), stream(parsed, fmChannel(parsed)))
        assertFalse(parsed.music.requiresFpm3)
    }

    @Test
    fun fmPartWithoutBendDropsParameterControllersAsBefore() {
        val parsed = fmLead(
            ev(0, 0xc0, 81), ev(0, 0xb0, 101, 0), ev(0, 0xb0, 100, 0), ev(0, 0xb0, 6, 12),
            ev(0, 0x90, 60, 100), ev(100, 0x80, 60, 0),
        )
        assertEquals(emptyList<Pair<Int, Int>>(), stream(parsed, fmChannel(parsed)))
        assertFalse(parsed.music.requiresFpm3)
    }
}
