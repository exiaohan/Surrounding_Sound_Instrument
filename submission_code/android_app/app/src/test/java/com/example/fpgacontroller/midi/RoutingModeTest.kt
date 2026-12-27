package com.example.fpgacontroller.midi

import java.io.ByteArrayOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RoutingModeTest {
    // At 480 PPQN and the default tempo one tick is ~1042 µs. Every part is PCM-compatible.
    // A (src CH1, violin): three notes 0–200. B (src CH2, trumpet): two notes 0–200.
    // C (src CH3, strings): one note 50–150, sounding with A and B. D (src CH5, strings): one note 400–500.
    private val song = smf(
        track(0x00, 40, bytes(0, 0x90, 60, 100, 0, 0x90, 64, 100, 100, 0x80, 60, 0, 0, 0x80, 64, 0,
            0, 0x90, 67, 100, 100, 0x80, 67, 0)),
        track(0x01, 56, bytes(0, 0x91, 72, 100, 100, 0x81, 72, 0, 0, 0x91, 74, 100, 100, 0x81, 74, 0)),
        track(0x02, 48, bytes(50, 0x92, 55, 100, 100, 0x82, 55, 0)),
        track(0x04, 48, bytes(0x83, 0x10, 0x94, 50, 100, 100, 0x84, 50, 0)), // delta 400 as a two-byte VLQ
    )

    @Test
    fun pcmLeadIsTheDefaultAndKeepsSampleCompatiblePartsOffFm() {
        val parsed = SmfParser.parseForSampleChannels(song)
        assertEquals(parsed.channelMapping, SmfParser.parseForSampleChannels(song, mode = RoutingMode.PCM_LEAD).channelMapping)
        assertTrue(parsed.channelMapping.toString(), parsed.channelMapping.values.all { it in 3..15 })
        assertFalse(parsed.channels.any { it.isFm })
    }

    @Test
    fun fmLeadPacksPartsOntoFmUntilFullThenFallsBackToPcm() {
        val parsed = SmfParser.parseForSampleChannels(song, mode = RoutingMode.FM_LEAD)
        val mapping = parsed.channelMapping
        // The two busiest parts take the two FM channels.
        assertEquals(setOf(1, 2), setOf(mapping.getValue(1), mapping.getValue(2)))
        // C sounds with both FM parts on other voices, so it falls back to PCM.
        assertTrue(mapping.toString(), mapping.getValue(3) in 3..15)
        // D plays alone later and joins CH1's part on FM.
        assertEquals(mapping.getValue(1), mapping.getValue(5))
        assertTrue(parsed.routingNotice.orEmpty(), parsed.routingNotice.orEmpty().contains("源CH5并入CH${mapping.getValue(5)}"))

        // The shared FM channel re-selects each part's voice before its notes.
        val fm = mapping.getValue(1) - 1
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
            .filter { (it[0].toInt() and 0x0f) == fm }
        val programs = messages.filter { (it[0].toInt() and 0xf0) == 0xc0 }
        assertEquals(2, programs.size)
        val lastProgram = messages.indexOfLast { (it[0].toInt() and 0xf0) == 0xc0 }
        val dNote = messages.indexOfFirst { (it[0].toInt() and 0xf0) == 0x90 && (it[1].toInt() and 0x7f) == 50 }
        assertTrue(lastProgram in 0 until dNote)
        SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
    }

    @Test
    fun fmLeadGivesFmToPartsWithAMatchingDx7VoiceBeforeBusierApproximatedParts() {
        // String Ensemble (48) has no own DX7 voice and plays the most notes; flute (73) and
        // clarinet (71) have their own voices. All three sound together.
        val parsed = SmfParser.parseForSampleChannels(smf(
            track(0x00, 48, bytes(0, 0x90, 48, 90, 0, 0x90, 52, 90, 0, 0x90, 55, 90,
                100, 0x80, 48, 0, 0, 0x80, 52, 0, 0, 0x80, 55, 0)),
            track(0x01, 73, bytes(0, 0x91, 72, 90, 100, 0x81, 72, 0)),
            track(0x02, 71, bytes(0, 0x92, 64, 90, 100, 0x82, 64, 0)),
        ), mode = RoutingMode.FM_LEAD)
        val mapping = parsed.channelMapping
        assertEquals(setOf(1, 2), setOf(mapping.getValue(2), mapping.getValue(3)))
        assertTrue(mapping.toString(), mapping.getValue(1) in 3..15)
        val notice = parsed.routingNotice.orEmpty()
        assertTrue(notice, notice.contains("FLUTE 2，对应音色") && notice.contains("CLARINET，对应音色"))
    }

    @Test
    fun fmLeadKeepsSamePresetChordPartsTogetherWithinFmPolyphony() {
        // Three string parts play chords together; with one preset they may share FM unless the
        // channel would need more than 32 voices.
        fun chord(channel: Int, pitches: IntRange) = track(channel, 48, concat(
            *pitches.map { bytes(0, 0x90 or channel, it, 90) }.toTypedArray(),
            bytes(100), *pitches.mapIndexed { i, p -> if (i == 0) bytes(0x80 or channel, p, 0) else bytes(0, 0x80 or channel, p, 0) }.toTypedArray(),
        ))
        val parsed = SmfParser.parseForSampleChannels(smf(chord(0, 30..49), chord(1, 50..69), chord(2, 70..81)),
            mode = RoutingMode.FM_LEAD)
        val mapping = parsed.channelMapping
        assertEquals(setOf(1, 2), setOf(mapping.getValue(1), mapping.getValue(2)))
        // 12 more voices fit beside either FM channel's 20 (32 in all); 13 would exceed both.
        assertTrue(mapping.toString(), mapping.getValue(3) in 1..2)

        val crowded = SmfParser.parseForSampleChannels(smf(chord(0, 30..49), chord(1, 50..69), chord(2, 70..82)),
            mode = RoutingMode.FM_LEAD)
        assertTrue(crowded.channelMapping.toString(), crowded.channelMapping.getValue(3) in 3..15)
    }

    private fun track(channel: Int, program: Int, notes: ByteArray): ByteArray =
        concat(bytes(0, 0xC0 or channel, program), notes, bytes(0, 0xFF, 0x2F, 0))

    private fun smf(vararg tracks: ByteArray): ByteArray = ByteArrayOutputStream().apply {
        write("MThd".toByteArray(Charsets.US_ASCII))
        write(be32(6)); write(be16(1)); write(be16(tracks.size)); write(be16(480))
        for (track in tracks) {
            write("MTrk".toByteArray(Charsets.US_ASCII)); write(be32(track.size)); write(track)
        }
    }.toByteArray()

    private fun fpm2Message(payload: ByteArray, index: Int): ByteArray {
        val record = SmfParser.HEADER_SIZE + index * SmfParser.RECORD_SIZE
        val length = payload[record + 8].toInt() and 0xff
        return payload.copyOfRange(record + 9, record + 9 + length)
    }

    private fun be16(value: Int) = byteArrayOf((value ushr 8).toByte(), value.toByte())
    private fun be32(value: Int) = byteArrayOf((value ushr 24).toByte(), (value ushr 16).toByte(), (value ushr 8).toByte(), value.toByte())
    private fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }
    private fun concat(vararg arrays: ByteArray) = ByteArrayOutputStream().apply { arrays.forEach(::write) }.toByteArray()
}
