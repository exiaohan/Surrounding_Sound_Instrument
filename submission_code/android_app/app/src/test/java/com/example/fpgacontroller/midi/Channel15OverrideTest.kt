package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.MidiTestFiles.ev
import com.example.fpgacontroller.midi.MidiTestFiles.messages
import com.example.fpgacontroller.midi.MidiTestFiles.smf
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class Channel15OverrideTest {
    private val ch15 = Channel15Override.OUTPUT_CHANNEL

    /** Harp routes to output CH15 by score assignment; the violin stays on CH4. */
    private fun song(vararg harpPitches: Int, velocity: Int = 100): ByteArray = smf(
        listOf(ev(0, 0xc0, 46)) + harpPitches.flatMap { listOf(ev(0, 0x90, it, velocity), ev(120, 0x80, it, 0)) },
        listOf(ev(0, 0xc1, 40), ev(0, 0x91, 67, 100), ev(480, 0x81, 67, 0)),
    )

    private fun option(resourceId: Int): PcmTimbreOption =
        SampleResourceCatalog.pcmTimbreOption(resourceId) ?: throw AssertionError("missing option $resourceId")

    private fun controllers(parsed: ParsedSmf, channel: Int, number: Int): List<Int> =
        messages(parsed).filter { it.channel == channel && it.isController(number) }.map { it.bytes[2] }

    private fun programs(parsed: ParsedSmf, channel: Int): List<Int> =
        messages(parsed).filter { it.channel == channel && it.command == 0xc0 }.map { it.bytes[1] }

    @Test
    fun scoreRoutingAssignsHarpToChannel15() {
        val parsed = SmfParser.parseForSampleChannels(song(60))
        assertEquals(mapOf(1 to 15, 2 to 4), parsed.channelMapping)
        assertTrue(programs(parsed, ch15).isNotEmpty() && programs(parsed, ch15).all { it == 46 })
    }

    @Test
    fun overrideRewritesProgramAndBankOnChannel15Only() {
        val flute = option(11)
        val parsed = SmfParser.parseForSampleChannels(song(60, 72), ch15Override = flute.timbre)
        assertTrue(programs(parsed, ch15).isNotEmpty() && programs(parsed, ch15).all { it == 73 })
        assertEquals(listOf(0), controllers(parsed, ch15, 0))
        assertEquals(listOf(0), controllers(parsed, ch15, 32))
        assertTrue(programs(parsed, 3).isNotEmpty() && programs(parsed, 3).all { it == 40 })
        val summary = parsed.channels.single { it.channel == 15 }
        assertEquals(flute.name, summary.routedVoiceName)
        assertEquals(73, summary.instrument.program)
        assertEquals(listOf(73), parsed.sampleNoteUses.filter { it.channel == 15 }.map { it.program }.distinct())
        assertTrue(11 in SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses).resourceIds)
        assertTrue(parsed.routingNotice.orEmpty().contains("CH15已改用所选音色：${flute.name}。"))
    }

    @Test
    fun bankedOverrideSelectsItsBankBeforeTheProgram() {
        val ukulele = option(128)
        val parsed = SmfParser.parseForSampleChannels(song(60), ch15Override = ukulele.timbre)
        val ch15Messages = messages(parsed).filter { it.channel == ch15 }
        assertEquals(listOf(0xb0, 0xb0, 0xc0), ch15Messages.take(3).map { it.command })
        assertEquals(listOf(1), controllers(parsed, ch15, 0))
        assertTrue(programs(parsed, ch15).all { it == 24 })
        assertEquals(listOf(128), SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses).resourceIds
            .filter { it == 128 })
    }

    @Test
    fun notesOutsideTheOverrideRangeMoveByOctavesWithTheirNoteOffs() {
        val flute = option(11) // 59..94
        val parsed = SmfParser.parseForSampleChannels(song(40, 60, 100), ch15Override = flute.timbre)
        val notes = messages(parsed).filter { it.channel == ch15 && (it.isNoteOn || it.isNoteOff) }
        assertEquals(listOf(64, 64, 60, 60, 88, 88), notes.map { it.bytes[1] })
        assertEquals(listOf(64, 60, 88), parsed.sampleNoteUses.filter { it.channel == 15 }.map { it.pitch })
        assertTrue(parsed.routingNotice.orEmpty().contains(
            "CH15已改用所选音色：${flute.name}；2个音符超出音域，已移八度。"))
        SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
    }

    @Test
    fun nullOverrideRestoresTheScoreAssignment() {
        val bytes = song(40, 60)
        val score = SmfParser.parseForSampleChannels(bytes)
        val restored = SmfParser.parseForSampleChannels(bytes, ch15Override = null)
        assertArrayEquals(score.music.payload, restored.music.payload)
        assertEquals(score.routingNotice, restored.routingNotice)
        val overridden = SmfParser.parseForSampleChannels(bytes, ch15Override = option(11).timbre)
        assertFalse(score.music.payload.contentEquals(overridden.music.payload))
    }

    @Test
    fun withoutAChannel15PartTheTimbreIsPreloadedForAnExternalKeyboard() {
        val violinOnly = smf(listOf(ev(0, 0xc0, 40), ev(0, 0x90, 67, 100), ev(480, 0x80, 67, 0)))
        val flute = option(11)
        val overridden = SmfParser.parseForSampleChannels(violinOnly, ch15Override = flute.timbre)
        assertEquals(flute.timbre, overridden.liveCh15)
        val ch15Messages = messages(overridden).filter { it.channel == ch15 }
        assertEquals(listOf(0xb0, 0xb0, 0xc0), ch15Messages.map { it.command })
        assertEquals(0L, ch15Messages.first().timeUs)
        assertTrue(ch15Messages.none { it.isNoteOn })
        val plan = SampleResourceCatalog.plan(overridden.channels, overridden.sampleNoteUses, overridden.liveCh15)
        assertTrue(11 in plan.resourceIds)
        assertTrue(plan.sampleIds.containsAll(Catalog4SampleIndex.allSampleIds(11)))
        assertTrue(overridden.routingNotice.orEmpty().contains("外接键盘"))
        assertNull(SmfParser.parseForSampleChannels(violinOnly).liveCh15)
    }

    @Test
    fun rejectsATimbreThatDoesNotMatchTheCatalog() {
        try {
            SmfParser.parseForSampleChannels(song(60), ch15Override = PcmTimbre(11, 40, 0, 0))
            fail("Expected MidiParseException")
        } catch (e: MidiParseException) {
            assertTrue(e.message.orEmpty().contains("CH15"))
        }
    }

    @Test
    fun everyOptionProducesAPlanThatDoesNotThrow() {
        val loud = song(24, 40, 60, 90, 103)
        val soft = song(24, 40, 60, 90, 103, velocity = 50)
        for (choice in SampleResourceCatalog.pcmTimbreOptions()) {
            for (bytes in listOf(loud, soft)) {
                val parsed = SmfParser.parseForSampleChannels(bytes, ch15Override = choice.timbre)
                SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
                assertTrue(parsed.sampleNoteUses.filter { it.channel == 15 }.all { it.program == choice.timbre.program })
            }
        }
    }

    @Test
    fun optionsExcludeLayersDrumsAndPedalPianosAndAreSortedByProgram() {
        val options = SampleResourceCatalog.pcmTimbreOptions()
        val ids = options.map { it.timbre.resourceId }
        assertSame(options, SampleResourceCatalog.pcmTimbreOptions())
        assertTrue(11 in ids && 128 in ids && 12 in ids)
        assertTrue(ids.none { it == 0 || it == 131 || it in 136..143 })
        assertEquals(ids.distinct(), ids)
        assertEquals(options.sortedWith(compareBy({ it.timbre.program }, { it.timbre.bankMsb }, { it.timbre.bankLsb })), options)
        for (choice in options) {
            val timbre = choice.timbre
            assertEquals(timbre.resourceId, SampleResourceCatalog.resourceForProgram(timbre.program, timbre.bankMsb, timbre.bankLsb))
            assertTrue(choice.name.isNotBlank() && !choice.pitchRange.isEmpty())
        }
        assertEquals("74. 长笛", option(11).name)
    }
}
