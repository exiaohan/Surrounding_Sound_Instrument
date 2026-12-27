package com.example.fpgacontroller.midi

import java.io.ByteArrayOutputStream
import java.nio.file.Files
import java.nio.file.Path
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SmfParserTest {
    @Test
    fun realThreeMidiFilesKeepNotesTimingAndVelocityAfterRouting() {
        fun findMidi(predicate: (String) -> Boolean): Path {
            var directory: Path? = Path.of("").toAbsolutePath()
            while (directory != null) {
                val midiDirectory = directory.resolve("audio_library/midi")
                if (Files.isDirectory(midiDirectory)) {
                    Files.list(midiDirectory).use { files ->
                        val match = files.filter { predicate(it.fileName.toString()) }.findFirst()
                        if (match.isPresent) return match.get()
                    }
                }
                directory = directory.parent
            }
            throw AssertionError("Could not locate required MIDI asset")
        }
        fun noteRecords(parsed: ParsedSmf): List<Pair<Long, List<Int>>> =
            (0 until parsed.music.eventCount).mapNotNull { index ->
                val offset = SmfParser.HEADER_SIZE + index *
                    if (parsed.music.requiresFpm3) SmfParser.FPM3_RECORD_SIZE else SmfParser.RECORD_SIZE
                val message = if (parsed.music.requiresFpm3) fpm3Message(parsed.music.payload, index)
                    else fpm2Message(parsed.music.payload, index)
                if (message.size < 3) return@mapNotNull null
                val kind = message[0].toInt() and 0xf0
                if (kind != 0x80 && kind != 0x90) return@mapNotNull null
                recordTime(parsed.music.payload, offset) to listOf(
                    kind, message[1].toInt() and 0x7f, message[2].toInt() and 0x7f
                )
            }
        fun validate(name: String, file: Path, expectedCatalog: Int? = null, pianoOnly: Boolean = false) {
            val sourceBytes = Files.readAllBytes(file)
            val source = SmfParser.parseDetailed(sourceBytes)
            val routed = SmfParser.parseForSampleChannels(sourceBytes)
            val plan = SampleResourceCatalog.plan(routed.channels)
            val sparsePlan = SampleResourceCatalog.plan(routed.channels, routed.sampleNoteUses)
            assertEquals("duration changed: $name", source.music.durationUs, routed.music.durationUs)
            assertEquals("note events changed: $name", noteRecords(source), noteRecords(routed))
            assertTrue("too many resources: $name", plan.resourceIds.size <= 32)
            assertEquals("catalog4 ID", 4, sparsePlan.catalogId)
            assertTrue("catalog4 resource cap: $name", sparsePlan.resourceIds.size <= 32)
            assertEquals("sample CRC: $name", SampleResourceCatalog.sampleCrc32(sparsePlan.sampleIds), sparsePlan.sampleCrc32)
            assertTrue("sorted sparse IDs: $name", sparsePlan.sampleIds == sparsePlan.sampleIds.distinct().sorted())
            // CH3 piano is boot resident, so a piano-only song preloads no keys.
            if (pianoOnly) assertEquals("resident piano keys: $name", emptyList<Int>(), sparsePlan.sampleIds)
            // Songs using only boot-resident timbres (piano, its soft layer, GM kit) preload nothing.
            else assertTrue("missing sparse keys: $name",
                sparsePlan.sampleIds.isNotEmpty() || sparsePlan.resourceIds.all { it in setOf(0, 131, 137) })
            if (expectedCatalog != null) assertEquals("catalog: $name", expectedCatalog, plan.catalogId)
            if (pianoOnly) assertEquals("piano resource plan: $name", listOf(0), plan.resourceIds)
            println("CATALOG4_MIDI_RESULT|$name|catalog=${sparsePlan.catalogId}|resources=${sparsePlan.resourceIds.joinToString(",")}|samples=${sparsePlan.sampleIds.size}|sample_ids=${sparsePlan.sampleIds.joinToString(",")}|crc=${sparsePlan.sampleCrc32Hex}|flags=${sparsePlan.flags}|events=${routed.music.eventCount}|notes=${noteRecords(routed).size}|duration_us=${routed.music.durationUs}")
        }

        validate("ice_lake", findMidi { it.startsWith("冰湖") }, pianoOnly = true)
        validate("clock", findMidi { it == "钟.mid" })
        validate("genshin", findMidi { it.startsWith("时暮") || it.startsWith("[Genshin Impact]") }, expectedCatalog = 3)
    }

    @Test
    fun catalog4PianoLayersAndDrumKitAreResident() {
        val plan = SampleResourceCatalog.plan(emptyList(), listOf(
            SampleNoteUse(3, 0, 0, 0, 21, 100),
            SampleNoteUse(16, 0, 0, 0, 35, 100),
        ))
        assertEquals(4, plan.catalogId)
        assertEquals(listOf(0, 131), plan.resourceIds)
        assertEquals(emptyList<Int>(), plan.sampleIds)
        assertEquals(1, plan.flags)

        val layeredPiano = SampleResourceCatalog.plan(emptyList(), listOf(
            SampleNoteUse(3, 0, 0, 0, 21, 80), SampleNoteUse(16, 0, 0, 0, 35, 100),
        ))
        assertEquals(listOf(131, 137), layeredPiano.resourceIds)
        assertEquals(emptyList<Int>(), layeredPiano.sampleIds)
        assertTrue(listOf(0, 30, 7719, 7749).all(SampleResourceCatalog.bootResidentSampleIds::contains))
        assertEquals(3, layeredPiano.flags)
    }

    @Test
    fun bankedUkuleleKeepsItsBankAndDisplaysItsExtendedName() {
        val track = bytes(
            0, 0xB0, 0, 1, 0, 0xB0, 32, 0, 0, 0xC0, 24,
            0, 0x90, 60, 100, 10, 0x80, 60, 0, 0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals("Ukulele", parsed.channels.single().instrumentChanges.first().displayName)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        val noteIndex = messages.indexOfFirst { (it[0].toInt() and 0xf0) == 0x90 }
        assertTrue(noteIndex > 0)
        assertTrue(messages.take(noteIndex).any { (it[0].toInt() and 0xf0) == 0xb0 && (it[1].toInt() and 0x7f) == 0 && (it[2].toInt() and 0x7f) == 1 })
        assertTrue(messages.take(noteIndex).any { (it[0].toInt() and 0xf0) == 0xc0 && (it[1].toInt() and 0x7f) == 24 })
    }

    @Test
    fun gmDrumNoteOnSelectsBankZeroAndRoutesToChannelSixteen() {
        val track = bytes(
            0, 0xB9, 0, 0, 0, 0x99, 38, 100, 10, 0x89, 38, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(mapOf(10 to 16), parsed.channelMapping)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        val noteIndex = messages.indexOfFirst { (it[0].toInt() and 0xff) == 0x9f }
        assertTrue(noteIndex > 0)
        assertTrue(messages.take(noteIndex).any { (it[0].toInt() and 0xff) == 0xbf &&
            (it[1].toInt() and 0x7f) == 0 && (it[2].toInt() and 0x7f) == 0 })
        val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
        assertEquals(listOf(131), plan.resourceIds)
        assertEquals(emptyList<Int>(), plan.sampleIds)
        assertEquals(1, plan.flags)
    }

    @Test
    fun legacyPercussionPadsKeepBank127AndDoNotRequestTheGmKit() {
        val track = bytes(
            0, 0xB9, 0, 127, 0, 0x99, 36, 100, 10, 0x89, 36, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        val noteIndex = messages.indexOfFirst { (it[0].toInt() and 0xff) == 0x9f }
        assertTrue(noteIndex > 0)
        assertTrue(messages.take(noteIndex).any { (it[0].toInt() and 0xff) == 0xbf &&
            (it[1].toInt() and 0x7f) == 0 && (it[2].toInt() and 0x7f) == 127 })
        val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
        assertEquals(emptyList<Int>(), plan.resourceIds)
        assertEquals(emptyList<Int>(), plan.sampleIds)
        assertEquals(0, plan.flags)
    }

    @Test
    fun ch16Keys42And43FollowTheSongBank() {
        for (bank in listOf(127, 0)) {
            val track = bytes(
                0, 0xB9, 0, bank, 0, 0x99, 42, 30, 10, 0x89, 42, 0,
                0, 0x99, 43, 120, 10, 0x89, 43, 0,
                0, 0xFF, 0x2F, 0,
            )
            val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
            val notes = parsed.sampleNoteUses.filter { it.channel == 16 }
            assertEquals(listOf(42 to 30, 43 to 120), notes.map { it.pitch to it.velocity })
            val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
            // Bank 127: the resident Woodblock/Taiko pads. Bank 0: GM kit hi-hat/floor tom.
            // Both are boot resident, so neither lists sample keys.
            assertEquals(if (bank == 127) emptyList() else listOf(131), plan.resourceIds)
            assertEquals(emptyList<Int>(), plan.sampleIds)
            assertEquals(if (bank == 127) 0 else SampleResourceCatalog.PLAN_FLAG_GM_DRUMS, plan.flags)
        }
    }

    @Test
    fun uninstalledDrumKitsFallBackToTheGmKit() {
        for ((msb, lsb) in listOf(0 to 1, 6 to 33)) {
            val track = bytes(
                0, 0xB9, 0, msb, 0, 0xB9, 32, lsb, 0, 0xC9, 25,
                0, 0x99, 38, 90, 10, 0x89, 38, 0,
                0, 0x99, 20, 90, 10, 0x89, 20, 0,
                0, 0xFF, 0x2F, 0,
            )
            val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
            val drums = parsed.sampleNoteUses.filter { it.channel == 16 }
            assertEquals(listOf(Triple(38, 0, 0)), drums.map { Triple(it.pitch, it.bankMsb, it.bankLsb) })
            val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
            assertEquals(listOf(131), plan.resourceIds)
            assertTrue(parsed.routingNotice.orEmpty().contains("$msb/$lsb"))
            assertTrue(parsed.routingNotice.orEmpty().contains("1个鼓音符"))
        }
    }

    @Test
    fun aTrackNamedFmGetsAnFmChannelWhileTheSameProgramUnnamedUsesSamples() {
        val name = "FM Strings".toByteArray(Charsets.US_ASCII)
        fun track(channel: Int, named: Boolean) = concat(
            if (named) concat(bytes(0, 0xFF, 0x03, name.size), name) else ByteArray(0),
            bytes(0, 0xC0 or channel, 48, 0, 0x90 or channel, 60 + channel, 100, 10, 0x80 or channel, 60 + channel, 0),
            bytes(0, 0xFF, 0x2F, 0),
        )
        val named = SmfParser.parseForSampleChannels(smf(1, 480, track(3, named = true)))
        assertTrue(named.channelMapping.getValue(4) in 1..2)
        assertTrue(named.channels.single { it.channel == named.channelMapping.getValue(4) }.isFm)
        val plain = SmfParser.parseForSampleChannels(smf(1, 480, track(3, named = false)))
        assertTrue(plain.channelMapping.getValue(4) in 4..15)
    }

    @Test
    fun extendedGsDrumKeysUseTheClosestGmKitSound() {
        // 31 Sticks -> 37 Side Stick (Note Off follows); 29 Scratch has no close sound and is omitted.
        val track = bytes(
            0, 0x99, 31, 90, 10, 0x89, 31, 0,
            0, 0x99, 29, 90, 10, 0x89, 29, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(listOf(37), parsed.sampleNoteUses.filter { it.channel == 16 }.map { it.pitch })
        val notes = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
            .filter { (it[0].toInt() and 0x0f) == 15 && (it[0].toInt() and 0xe0) == 0x80 }
            .map { ((it[0].toInt() and 0xf0) == 0x90 && (it[2].toInt() and 0x7f) > 0) to (it[1].toInt() and 0x7f) }
        // The omitted 29's Note Off passes through unchanged; the device ignores it.
        assertEquals(listOf(true to 37, false to 37, false to 29), notes)
        assertTrue(parsed.routingNotice.orEmpty().contains("1个扩展鼓键位改用相近的标准鼓音色"))
        assertTrue(parsed.routingNotice.orEmpty().contains("1个鼓音符不在鼓组键位内"))
    }

    @Test
    fun aPartDoublingAnotherPartsTimbreSharesItsChannelInsteadOfFm() {
        // Fillers hold every PCM channel; the violin filler (source CH3) sounds 61 on CH4.
        // A second violin part plays 61 with it (unison) and then 65 alone.
        val part = bytes(
            0, 0xC0, 40,
            0, 0x90, 61, 100, 10, 0x80, 61, 0,
            0, 0x90, 65, 100, 10, 0x80, 65, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, part, fillerTrack(listOf(61))))
        // Both violin parts end up on the violin channel CH4, whichever claimed it first.
        assertEquals(4, parsed.channelMapping.getValue(1))
        assertEquals(4, parsed.channelMapping.getValue(3))
        val onCh4 = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
            .filter { (it[0].toInt() and 0xff) == 0x93 && (it[2].toInt() and 0x7f) > 0 }.map { it[1].toInt() and 0x7f }
        assertEquals(listOf(61, 61, 65), onCh4.sorted()) // both parts' 61 and the second part's 65
        val notice = parsed.routingNotice.orEmpty()
        assertTrue(notice, notice.contains("并入CH4") && notice.contains("1处同音重叠均保留"))
        assertFalse(notice.contains("FM"))
        SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
    }

    @Test
    fun outOfRangePcmNotesMoveByOctavesIntoTheTimbreRange() {
        // Trumpet (GM 56) is sampled 51..88: 48 moves up to 60, 100 down to 88, 70 stays.
        val track = bytes(
            0, 0xC3, 56,
            0, 0x93, 48, 90, 10, 0x83, 48, 0,
            0, 0x93, 100, 90, 10, 0x83, 100, 0,
            0, 0x93, 70, 90, 10, 0x83, 70, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val notes = parsed.sampleNoteUses.map { it.pitch }
        assertEquals(listOf(60, 88, 70), notes)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        val offs = messages.filter { (it[0].toInt() and 0xf0) == 0x80 }.map { it[1].toInt() and 0x7f }
        assertEquals(listOf(60, 88, 70), offs)
        SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
        assertTrue(parsed.routingNotice.orEmpty().contains("2个移八度"))
        val trumpet = parsed.deviceChannels.single { it.channel == parsed.channelMapping.getValue(4) }
        assertEquals(2, trumpet.octaveShiftedNotes)
        assertEquals(listOf(4), trumpet.sources)
    }

    @Test
    fun partsBeyondChannelCapacityOmitTheSmallestPart() {
        // 15 overlapping non-piano parts: 12 PCM + 2 FM channels fit 14, so one part must go.
        val sources = (0..15).filter { it != 9 }
        val tracks = sources.map { channel ->
            val notes = if (channel == 13) 1 else 2
            concat(bytes(0, 0xC0 or channel, 40 + channel),
                *Array(notes) { bytes(0, 0x90 or channel, 60, 100, 10, 0x80 or channel, 60, 0) },
                bytes(0, 0xFF, 0x2F, 0))
        }
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, tracks))
        assertFalse(14 in parsed.channelMapping)
        assertEquals(14, parsed.channelMapping.size)
        assertTrue(parsed.routingNotice.orEmpty().contains("源CH14（1个音符）"))
        assertEquals(listOf(OmittedPart(14, 1)), parsed.omittedParts)
        assertEquals(14, parsed.deviceChannels.size)
        SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
    }

    @Test
    fun overflowPartMergesIntoPcmWithItsLevelsInVelocityAndSustainAsNoteLength() {
        // Fillers on 61 hold every PCM channel; a string-ensemble part (GM 48, no home channel)
        // on 72 can only merge into one of them.
        val part = bytes(
            0, 0xC0, 48, 0, 0xB0, 7, 64, 0, 0xB0, 11, 127, 0, 0xB0, 10, 20,
            0, 0xB0, 64, 127, 0, 0x90, 72, 100, 10, 0x80, 72, 0,
            50, 0xB0, 64, 0, 0, 0xE0, 0, 80,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, part, fillerTrack(listOf(61))))
        val target = parsed.channelMapping.getValue(1) - 1
        assertTrue(target in 3..14)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
            .filter { (it[0].toInt() and 0x0f) == target }
        val on = messages.single { (it[0].toInt() and 0xf0) == 0x90 && (it[1].toInt() and 0x7f) == 72 }
        assertEquals(50, on[2].toInt() and 0x7f) // 100 × 64/127 under the host's full level
        val partEvents = messages.filter { (it[0].toInt() and 0xf0) == 0x80 && (it[1].toInt() and 0x7f) == 72 }
        assertEquals(1, partEvents.size)
        assertFalse(messages.any { (it[0].toInt() and 0xf0) == 0xe0 })
        assertFalse(messages.any { (it[0].toInt() and 0xf0) == 0xb0 && (it[1].toInt() and 0x7f) in setOf(10, 64) && (it[2].toInt() and 0x7f) in setOf(20, 127) })
        val offTime = (0 until parsed.music.eventCount).first { index ->
            val m = fpm2Message(parsed.music.payload, index)
            (m[0].toInt() and 0xff) == (0x80 or target) && (m[1].toInt() and 0x7f) == 72
        }.let { recordTime(parsed.music.payload, SmfParser.HEADER_SIZE + it * SmfParser.RECORD_SIZE) }
        assertTrue("sustained Note Off moves to the pedal release", offTime > 10L * 1_000_000 / 960)
        assertTrue(parsed.routingNotice.orEmpty().contains("源CH1并入CH${target + 1}"))
        val summary = parsed.deviceChannels.single { it.channel == target + 1 }
        assertTrue(summary.merged && 1 in summary.sources && summary.sources.size == 2)
        assertEquals(2, summary.droppedControls) // pan + pitch bend; CC7/CC11/CC64 are folded
    }

    @Test
    fun pianoOnlySongNeedsNoPlanSamples() {
        val track = bytes(
            0, 0xC0, 0, 0, 0x90, 60, 40, 10, 0x80, 60, 0,
            0, 0x90, 64, 110, 10, 0x80, 64, 0,
            0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val plan = SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses)
        assertEquals(listOf(0, 137), plan.resourceIds)
        assertEquals(emptyList<Int>(), plan.sampleIds)
        assertEquals(SampleResourceCatalog.PLAN_FLAG_SOFT_LAYERS, plan.flags)
    }

    @Test
    fun ch15ScoreProgramIsReportedOnlyForExplicitProgramChanges() {
        val explicit = bytes(0, 0xCE, 46, 0, 0x9E, 60, 90, 10, 0x8E, 60, 0, 0, 0xFF, 0x2F, 0)
        val implicit = bytes(0, 0x9E, 60, 90, 10, 0x8E, 60, 0, 0, 0xFF, 0x2F, 0)
        assertTrue(SmfParser.parseForSampleChannels(smf(0, 480, explicit)).ch15ScoreProgram)
        assertFalse(SmfParser.parseForSampleChannels(smf(0, 480, implicit)).ch15ScoreProgram)
    }

    @Test
    fun expandedPcmProgramsAreForwardedAndAllUsedResourcesArePreloaded() {
        val track = bytes(
            0, 0xC0, 72, 0, 0x90, 84, 100,
            10, 0x80, 84, 0,
            0, 0xC0, 73, 0, 0x90, 72, 100,
            10, 0x80, 72, 0, 0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val plan = SampleResourceCatalog.plan(parsed.channels)
        assertEquals(mapOf(1 to 4), parsed.channelMapping)
        assertEquals(SmfParser.gmProgramDisplayName(73).substringAfter(". "), parsed.channels.single().routedVoiceName)
        assertEquals(2, plan.catalogId)
        assertEquals(listOf(11, 13), plan.resourceIds)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        assertEquals(listOf(72, 73), messages.filter { (it[0].toInt() and 0xf0) == 0xc0 }
            .map { it[1].toInt() and 0x7f })
        assertTrue(messages.filter { (it[0].toInt() and 0xf0) in setOf(0x80, 0x90) }
            .all { (it[0].toInt() and 0x0f) == 3 })
    }

    @Test
    fun multipleLegacyPcmProgramsUseCatalogTwoAndPreloadTheirUnion() {
        val track = bytes(
            0, 0xC0, 71, 0, 0x90, 60, 100,
            10, 0x80, 60, 0,
            0, 0xC0, 73, 0, 0x90, 72, 100,
            10, 0x80, 72, 0, 0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val plan = SampleResourceCatalog.plan(parsed.channels)
        assertEquals(2, plan.catalogId)
        assertEquals(listOf(5, 11), plan.resourceIds)
        val programs = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
            .filter { (it[0].toInt() and 0xf0) == 0xc0 }.map { it[1].toInt() and 0x7f }
        assertEquals(listOf(71, 73), programs)
    }

    @Test
    fun expandedProgramSetIsPreloadedAcrossManyChannels() {
        val sourceChannels = listOf(0, 1, 2, 3, 4, 5, 6, 7, 8, 10, 11, 12, 13)
        val programs = listOf(72, 69, 70, 9, 11, 13, 14, 45, 40, 41, 42, 43, 71)
        val tracks = sourceChannels.mapIndexed { index, channel -> bytes(
            0, 0xC0 or channel, programs[index],
            0, 0x90 or channel, 55 + index, 100,
            10, 0x80 or channel, 55 + index, 0,
            0, 0xFF, 0x2F, 0,
        ) }
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, tracks))
        val plan = SampleResourceCatalog.plan(parsed.channels)
        val expectedResources = sourceChannels.indices.filter { parsed.channelMapping.getValue(sourceChannels[it] + 1) in 3..15 }
            .mapNotNull { SampleResourceCatalog.resourceForProgram(programs[it]) }.distinct().sorted()
        assertEquals("map=${parsed.channelMapping}; channels=${parsed.channels}", expectedResources, plan.resourceIds)
        assertEquals(if (expectedResources.any { it >= 21 }) 3 else 2, plan.catalogId)

        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        for (index in sourceChannels.indices) {
            if (parsed.channelMapping.getValue(sourceChannels[index] + 1) !in 3..15) continue
            val outputChannel = (parsed.channelMapping.getValue(sourceChannels[index] + 1) - 1) and 0x0f
            val pitch = 55 + index
            val noteIndex = messages.indexOfFirst {
                (it[0].toInt() and 0xff) == (0x90 or outputChannel) &&
                    ((it[1].toInt() and 0x7f) - pitch) % 12 == 0 // OctaveFit may move it into range.
            }
            assertTrue("missing note for source ${sourceChannels[index] + 1}", noteIndex > 0)
            val precedingProgram = messages.take(noteIndex).last {
                (it[0].toInt() and 0xff) == (0xC0 or outputChannel)
            }
            assertEquals(programs[index], precedingProgram[1].toInt() and 0x7f)
        }
    }

    @Test
    fun sharedPcmChannelRestoresProgramBeforeEachSourceNote() {
        val first = bytes(0, 0xC0, 40, 0, 0x90, 60, 100, 10, 0x80, 60, 0, 0, 0xFF, 0x2F, 0)
        val second = bytes(0, 0xC1, 40, 0, 0x91, 64, 100, 10, 0x81, 64, 0, 0, 0xFF, 0x2F, 0)
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, first, second))
        assertEquals(mapOf(1 to 4, 2 to 4), parsed.channelMapping)
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        // Both sources select the same program, so it is sent once; a change would be re-sent.
        assertEquals(1, messages.count { (it[0].toInt() and 0xff) == 0xC3 && (it[1].toInt() and 0x7f) == 40 })
    }

    @Test
    fun missingDefaultProgramChangeIsInsertedBeforeFirstPcmNote() {
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, bytes(
            0, 0x90, 60, 100, 10, 0x80, 60, 0, 0, 0xFF, 0x2F, 0,
        )))
        val messages = (0 until parsed.music.eventCount).map { fpm2Message(parsed.music.payload, it) }
        assertArrayEquals(bytes(0xC2, 0), messages[0])
        assertArrayEquals(bytes(0x92, 60, 100), messages[1])
        assertEquals(listOf(0), SampleResourceCatalog.plan(parsed.channels).resourceIds)
    }

    @Test
    fun resourceManifestUsesFinalChannelsFromParserWithoutApplyingMappingTwice() {
        val violin = bytes(
            0, 0xC0, 40, 0, 0x90, 67, 100,
            10, 0x80, 67, 0, 0, 0xFF, 0x2F, 0,
        )
        val piano = bytes(
            0, 0xC3, 0, 0, 0x93, 60, 100,
            10, 0x83, 60, 0, 0, 0xFF, 0x2F, 0,
        )
        val parsed = SmfParser.parseForSampleChannels(smf(1, 480, listOf(violin, piano)))

        assertEquals(mapOf(1 to 4, 4 to 3), parsed.channelMapping)
        assertEquals(listOf(3, 4), parsed.channels.map { it.channel })
        assertEquals(listOf(0, 1), SampleResourceCatalog.plan(parsed.channels).resourceIds)
    }

    @Test
    fun sampleRoutingMovesMelodyOffFmChannelsAndMovesDrumsToHardwarePercussionChannel() {
        val track = bytes(
            0, 0x90, 60, 100, 0, 0x80, 60, 0,
            0, 0x99, 36, 100, 0, 0x89, 36, 0,
            0, 0xFF, 0x2F, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(listOf(3, 16), result.channels.map { it.channel })
        assertTrue(result.channels.last().isPercussion)
        assertEquals(mapOf(1 to 3, 10 to 16), result.channelMapping)
        assertTrue(result.routingNotice.orEmpty().contains("CH10") && result.routingNotice.orEmpty().contains("CH16"))
        val messages = (0 until result.music.eventCount).map { fpm2Message(result.music.payload, it) }
        assertArrayEquals(bytes(0xC2, 0), messages[0])
        assertEquals(0x92, messages[1][0].toInt() and 0xff)
        assertTrue(messages.any { (it[0].toInt() and 0xff) == 0x9f })
    }

    @Test
    fun sampleRoutingMovesEveryChannelMessageAndKeepsOriginalChannel16Melodic() {
        val track = bytes(
            0, 0xc0, 40, 0, 0xb0, 7, 90, 0, 0xe0, 0, 64,
            0, 0xd0, 40, 0, 0xa0, 60, 80, 0, 0x90, 60, 100,
            0, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(mapOf(1 to 4), result.channelMapping)
        val statuses = (0 until result.music.eventCount).map { index ->
            result.music.payload[SmfParser.HEADER_SIZE + index * SmfParser.RECORD_SIZE + 9].toInt() and 0xff
        }
        assertTrue(statuses.all { (it and 0x0f) == 3 })
        assertTrue(result.channels.single().routedVoiceName.orEmpty().isNotBlank())

        val melodic16 = SmfParser.parseForSampleChannels(smf(0, 480, bytes(
            0, 0x9f, 72, 100, 0x83, 0x60, 0x8f, 72, 0, 0, 0xff, 0x2f, 0,
        )))
        assertEquals(mapOf(16 to 3), melodic16.channelMapping)
        assertEquals(listOf(3), melodic16.channels.map { it.channel })
        assertFalse(melodic16.channels.single().isPercussion)
    }

    @Test
    fun sampleRoutingSharesOverflowOnlyForSameFixedInstrumentAndDisjointNotes() {
        val tracks = (0..15).filter { it != 9 }.map { channel ->
            val start = channel * 20
            concat(
                vlq(start), bytes(0x90 or channel, 60 + channel, 100),
                vlq(10), bytes(0x80 or channel, 60 + channel, 0),
                bytes(0, 0xFF, 0x2F, 0),
            )
        }
        val result = SmfParser.parseForSampleChannels(smf(1, 480, tracks))
        assertEquals(listOf(3), result.channels.map { it.channel })
        val routedOverflowNotes = (0 until result.music.eventCount).map { index ->
            result.music.payload[SmfParser.HEADER_SIZE + index * SmfParser.RECORD_SIZE + 9].toInt() and 0xff
        }
        assertTrue(routedOverflowNotes.contains(0x92))
    }

    @Test
    fun sampleRoutingKeepsOverlappingSamePitchVoicesOnSeparatePhysicalChannels() {
        val tracks = (0..1).map { channel -> bytes(
            0, 0x90 or channel, 60, 100,
            0x83, 0x60, 0x80 or channel, 60, 0,
            0, 0xFF, 0x2F, 0,
        ) }
        val result = SmfParser.parseForSampleChannels(smf(1, 480, tracks))
        // Two piano parts in unison share the piano channel; both strikes are kept (two voices).
        assertEquals(mapOf(1 to 3, 2 to 3), result.channelMapping)
        assertFalse(result.channels.any { it.isFm })
        val ons = (0 until result.music.eventCount).map { fpm2Message(result.music.payload, it) }
            .count { (it[0].toInt() and 0xf0) == 0x90 && (it[2].toInt() and 0x7f) > 0 }
        assertEquals(2, ons)
    }

    @Test
    fun simultaneousDistinctPianoNotesFromManyChannelsShareThePianoDestination() {
        val tracks = (0..15).map { channel ->
            val pitch = if (channel == 9) 36 else 60 + channel
            bytes(
                0, 0x90 or channel, pitch, 100,
                0x83, 0x60, 0x80 or channel, pitch, 0,
                0, 0xff, 0x2f, 0,
            )
        }
        val result = SmfParser.parseForSampleChannels(smf(1, 480, tracks))
        assertEquals(16, result.channelMapping.size)
        assertEquals(setOf(3, 16), result.channelMapping.values.toSet())
        assertEquals(listOf(3, 16), result.channels.map { it.channel })
        assertTrue(result.channels.none { it.isFm })
        assertTrue(result.channels.single { it.channel == 16 }.isPercussion)
    }

    @Test
    fun newlyAvailableElectricPianoUsesItsCatalogThreePcmSample() {
        val track = bytes(
            0, 0xc0, 4, 0, 0x90, 60, 100,
            0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(mapOf(1 to 4), result.channelMapping)
        assertFalse(result.channels.single().isFm)
        assertEquals(3, SampleResourceCatalog.plan(result.channels).catalogId)
        assertEquals(listOf(24), SampleResourceCatalog.plan(result.channels).resourceIds)
        val messages = (0 until result.music.eventCount).map { fpm2Message(result.music.payload, it) }
        assertTrue(messages.any { (it[0].toInt() and 0xff) == 0xC3 && (it[1].toInt() and 0x7f) == 4 })
        assertTrue(messages.any { (it[0].toInt() and 0xf0) == 0x90 && (it[0].toInt() and 0x0f) == 3 })
    }

    @Test
    fun oneSourceMayChangeBetweenNewCatalogThreePcmPrograms() {
        val track = bytes(
            0, 0xc0, 4, 0, 0x90, 60, 100,
            0x81, 0x70, 0x80, 60, 0,
            0, 0xc0, 5, 0, 0x90, 64, 100,
            0x81, 0x70, 0x80, 64, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(0, 480, track))
        val messages = (0 until result.music.eventCount).map { fpm2Message(result.music.payload, it) }
        assertEquals(3, SampleResourceCatalog.plan(result.channels).catalogId)
        assertEquals(listOf(4, 5), messages.filter { (it[0].toInt() and 0xf0) == 0xc0 }
            .map { it[1].toInt() and 0x7f })
        assertEquals(listOf(24, 25), SampleResourceCatalog.plan(result.channels).resourceIds)
    }

    @Test
    fun separateSampleChannelsKeepDifferentCatalogThreePrograms() {
        fun channelTrack(channel: Int, start: Int): ByteArray = concat(
            vlq(0), bytes(0xc0 or channel, 24),
            vlq(start), bytes(0x90 or channel, 60 + channel, 100),
            vlq(10), bytes(0x80 or channel, 60 + channel, 0),
            bytes(0, 0xff, 0x2f, 0),
        )
        val result = SmfParser.parseForSampleChannels(smf(1, 480, channelTrack(0, 0), channelTrack(1, 20)))
        assertEquals(mapOf(1 to 4, 2 to 5), result.channelMapping)
        assertEquals(3, SampleResourceCatalog.plan(result.channels).catalogId)
        assertEquals(listOf(40), SampleResourceCatalog.plan(result.channels).resourceIds)
        assertTrue(result.channels.none { it.isFm })
    }

    @Test
    fun nonGmBankFallsBackToTheBankZeroPcmTimbre() {
        val track = bytes(
            0, 0xb0, 0, 1, 0, 0xc0, 4, 0, 0x90, 60, 100,
            0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(0, 480, track))
        assertEquals(mapOf(1 to 4), result.channelMapping)
        assertFalse(result.channels.single().isFm)
        val plan = SampleResourceCatalog.plan(result.channels, result.sampleNoteUses)
        assertEquals(listOf(SampleResourceCatalog.resourceForProgram(4)), plan.resourceIds)
        assertTrue(result.routingNotice.orEmpty().contains("Bank 1/0未安装"))
    }

    @Test
    fun nonGmBankUsesTheDx7FallbackWhenEveryPcmChannelIsBusy() {
        val track = bytes(
            0, 0xb0, 0, 1, 0, 0xc0, 4, 0, 0x90, 60, 100,
            0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(1, 480, track, fillerTrack(listOf(60))))
        assertEquals(1, result.channelMapping[1])
        assertTrue(result.channels.single { it.channel == 1 }.isFm)
        assertTrue(result.channels.single { it.channel == 1 }.routedVoiceName.orEmpty().contains("E.PIANO 1"))
    }

    @Test
    fun oneSourceMayChangeFmVoiceWhenNonGmBankIsSelected() {
        val track = bytes(
            0, 0xb0, 0, 1, 0, 0xc0, 4, 0, 0x90, 60, 100,
            0x81, 0x70, 0x80, 60, 0, 0, 0xc0, 5, 0, 0x90, 64, 100,
            0x81, 0x70, 0x80, 64, 0, 0, 0xff, 0x2f, 0,
        )
        val result = SmfParser.parseForSampleChannels(smf(1, 480, track, fillerTrack(listOf(60, 64))))
        // The other FM channel is idle, so each of the part's two voices gets its own FM channel.
        val all = (0 until result.music.eventCount).map { fpm2Message(result.music.payload, it) }
        fun on(channel: Int) = all.filter { (it[0].toInt() and 0x0f) == channel }
        fun programs(channel: Int) = on(channel).filter { (it[0].toInt() and 0xf0) == 0xc0 }.map { it[1].toInt() and 0x7f }
        fun banks(channel: Int) = on(channel).filter { (it[0].toInt() and 0xf0) == 0xb0 && (it[1].toInt() and 0x7f) == 0 }
            .map { it[2].toInt() and 0x7f }
        assertEquals(listOf(10, 2), programs(0) + programs(1))
        assertEquals(listOf(0, 1), banks(0) + banks(1))
        assertEquals(listOf(60), on(0).filter { (it[0].toInt() and 0xf0) == 0x90 }.map { it[1].toInt() })
        assertEquals(listOf(64), on(1).filter { (it[0].toInt() and 0xf0) == 0x90 }.map { it[1].toInt() })
        assertTrue(result.channels.single { it.channel == 2 }.routedVoiceName.orEmpty().contains("E.PIANO 2"))
    }

    @Test
    fun identicalStaticFmSourcesShareOnlyWhenNotesDoNotConflict() {
        fun channelTrack(channel: Int, start: Int, pitch: Int): ByteArray = concat(
            vlq(0), bytes(0xb0 or channel, 0, 1), vlq(0), bytes(0xc0 or channel, 5),
            vlq(start), bytes(0x90 or channel, pitch, 100),
            vlq(10), bytes(0x80 or channel, pitch, 0), bytes(0, 0xff, 0x2f, 0),
        )
        val fillers = fillerTrack(listOf(60, 61))
        val result = SmfParser.parseForSampleChannels(smf(1, 480, channelTrack(0, 0, 60), channelTrack(1, 20, 61), fillers))
        assertEquals(1, result.channelMapping[1])
        assertEquals(1, result.channelMapping[2])
        assertTrue(result.channels.filter { it.channel == 1 }.all { it.isFm })
        val conflict = SmfParser.parseForSampleChannels(smf(1, 480, channelTrack(0, 0, 60), channelTrack(1, 0, 60), fillers))
        assertEquals(setOf(1, 2), setOf(conflict.channelMapping[1], conflict.channelMapping[2]))
    }

    @Test
    fun sustainAndUnmatchedNoteOffPreventChannelSharing() {
        val sustain = bytes(
            0, 0xc0, 24, 0, 0xb0, 64, 127, 0,
            0x90, 60, 100, 0x81, 0x70, 0x80, 60, 0,
            0, 0xff, 0x2f, 0,
        )
        val ordinary = bytes(
            0, 0xc1, 24, 0x83, 0x60, 0x91, 65, 100,
            0x81, 0x70, 0x81, 65, 0, 0, 0xff, 0x2f, 0,
        )
        val controllers = SmfParser.parseForSampleChannels(smf(1, 480, sustain, ordinary))
        assertEquals(2, controllers.channelMapping.values.toSet().size)

        val unmatched = bytes(
            0, 0xc0, 24, 0, 0x80, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val valid = bytes(
            0, 0xc1, 24, 0, 0x91, 60, 100,
            0x81, 0x70, 0x81, 60, 0, 0, 0xff, 0x2f, 0,
        )
        val noteOffMismatch = SmfParser.parseForSampleChannels(smf(1, 480, unmatched, valid))
        assertEquals(2, noteOffMismatch.channelMapping.values.toSet().size)
    }

    @Test
    fun leadingGmResetIsLeftToThePlayerStartButOpaqueF7ChannelEscapesAreRejected() {
        // The ESP resets every channel when it starts or seeks, so a GM System On before the
        // first channel message is removed and the song stays seekable (FPM2).
        val resetTrack = concat(
            bytes(0, 0xf0), vlq(5), bytes(0x7e, 0x7f, 0x09, 0x01, 0xf7),
            bytes(0, 0x90, 60, 100, 0x83, 0x60, 0x80, 60, 0, 0, 0xff, 0x2f, 0),
        )
        val reset = SmfParser.parseForSampleChannels(smf(0, 480, resetTrack))
        assertFalse(reset.music.requiresFpm3)
        assertEquals(0xC2, fpm2Message(reset.music.payload, 0)[0].toInt() and 0xff)
        assertEquals(0x92, fpm2Message(reset.music.payload, 1)[0].toInt() and 0xff)
        assertTrue(reset.routingNotice.orEmpty().contains("曲首 GM 复位由设备在播放开始和跳转时完成"))
        // A reset after the first channel message changes state mid-song; routing still rejects it.
        val lateReset = concat(
            bytes(0, 0x90, 60, 100, 0x83, 0x60, 0x80, 60, 0),
            bytes(0, 0xf0), vlq(5), bytes(0x7e, 0x7f, 0x09, 0x01, 0xf7),
            bytes(0, 0xff, 0x2f, 0),
        )
        assertFails("无法识别的系统信息") { SmfParser.parseForSampleChannels(smf(0, 480, lateReset)) }

        val escapedChannel = concat(
            bytes(0, 0xf7), vlq(3), bytes(0x90, 60, 100),
            bytes(0, 0xff, 0x2f, 0),
        )
        assertFails("无法识别的系统信息") { SmfParser.parseForSampleChannels(smf(0, 480, escapedChannel)) }
        val escapedRealtime = concat(
            bytes(0, 0xf7), vlq(4), bytes(0xf8, 0x90, 60, 100),
            bytes(0, 0xff, 0x2f, 0),
        )
        assertFails("无法识别的系统信息") { SmfParser.parseForSampleChannels(smf(0, 480, escapedRealtime)) }
    }

    @Test
    fun detailedParseTracksProgramsAcrossTracksAndKeepsPercussionSeparate() {
        val controlTrack = bytes(
            0, 0xB0, 0, 0,             // bank MSB 0
            0, 0xB0, 32, 0,            // bank LSB 0
            0, 0xC0, 40,               // violin at tick 0
            0x83, 0x60, 0xC0, 0,       // piano at tick 480
            0, 0xFF, 0x2F, 0,
        )
        val notesTrack = bytes(
            0, 0x90, 60, 100,          // channel 1 uses violin
            0x83, 0x60, 0x90, 62, 100, // then piano after the other track's program change
            0, 0x99, 36, 100,          // channel 10 percussion
            0, 0xFF, 0x2F, 0,
        )

        val detailed = SmfParser.parseDetailed(smf(1, 480, controlTrack, notesTrack))

        assertEquals(7, detailed.music.eventCount)
        assertEquals(listOf(1, 10), detailed.channels.map { it.channel })
        val melodic = detailed.channels[0]
        assertTrue(melodic.hasNotes)
        assertFalse(melodic.isPercussion)
        assertEquals(listOf("Violin", "Acoustic Grand Piano"), melodic.instrumentChanges.map { it.name })
        assertEquals(listOf(true, false), melodic.instrumentChanges.map { it.isInitial })
        assertEquals(listOf(0L, 500_000L), melodic.instrumentChanges.map { it.timeUs })
        assertEquals(2, melodic.instrumentChanges.map { it.displayName }.size)
        val percussion = detailed.channels[1]
        assertTrue(percussion.isPercussion)
        assertEquals(0, percussion.instrument.program)
    }

    @Test
    fun bankSelectAppliesWhenProgramChangesAndControlOnlyChannelIsReported() {
        val track = bytes(
            0, 0xB2, 0, 1,              // non-GM bank
            0, 0xC2, 4,
            0, 0xB2, 7, 100,            // unrelated control does not add an instrument change
            0, 0xFF, 0x2F, 0,
        )
        val detailed = SmfParser.parseDetailed(smf(0, 480, track))

        assertEquals(1, detailed.channels.size)
        val channel = detailed.channels.single()
        assertEquals(3, channel.channel)
        assertFalse(channel.hasNotes)
        assertEquals(1, channel.instrumentChanges.size)
        assertEquals(1, channel.instrument.bankMsb)
        assertTrue(channel.instrument.displayName.contains("5") && channel.instrument.displayName.contains("1/0"))
    }

    @Test
    fun zeroVelocityNoteOnDoesNotMarkChannelAsUsedByNotes() {
        val parsed = SmfParser.parseDetailed(
            smf(0, 480, bytes(0, 0x90, 60, 0, 0, 0xFF, 0x2F, 0)),
        )
        assertEquals(1, parsed.channels.size)
        assertFalse(parsed.channels.single().hasNotes)
        assertEquals("Acoustic Grand Piano", parsed.channels.single().instrument.name)
    }

    @Test
    fun pendingBankWithoutProgramChangeDoesNotChangeDefaultInstrument() {
        val track = bytes(0, 0xB0, 0, 1, 0, 0xB0, 32, 2, 0, 0xFF, 0x2F, 0)
        val channel = SmfParser.parseDetailed(smf(0, 480, track)).channels.single()
        assertEquals("Acoustic Grand Piano", channel.instrument.name)
        assertEquals(0, channel.instrument.bankMsb)
        assertEquals(0, channel.instrument.bankLsb)
    }

    @Test
    fun firstNoteBeforeProgramChangeKeepsDefaultThenRecordsLaterSelection() {
        val notes = bytes(0, 0x90, 60, 90, 0x83, 0x60, 0x90, 62, 90, 0, 0xFF, 0x2F, 0)
        val programs = bytes(0x83, 0x60, 0xC0, 40, 0, 0xFF, 0x2F, 0)
        val channel = SmfParser.parseDetailed(smf(1, 480, notes, programs)).channels.single()
        assertEquals(listOf("Acoustic Grand Piano", "Violin"), channel.instrumentChanges.map { it.name })
        assertEquals(listOf(true, false), channel.instrumentChanges.map { it.isInitial })
        assertEquals(listOf(0L, 500_000L), channel.instrumentChanges.map { it.timeUs })
    }

    @Test
    fun sameTickProgramAndNoteFollowMergedTrackOrder() {
        val pcFirst = bytes(0, 0xC0, 40, 0, 0xFF, 0x2F, 0)
        val noteSecond = bytes(0, 0x90, 60, 90, 0, 0xFF, 0x2F, 0)
        val first = SmfParser.parseDetailed(smf(1, 480, pcFirst, noteSecond)).channels.single()
        assertEquals(listOf("Violin"), first.instrumentChanges.map { it.name })
        assertTrue(first.instrumentChanges.single().isInitial)

        val noteFirst = bytes(0, 0x90, 60, 90, 0, 0xFF, 0x2F, 0)
        val pcSecond = bytes(0, 0xC0, 40, 0, 0xFF, 0x2F, 0)
        val second = SmfParser.parseDetailed(smf(1, 480, noteFirst, pcSecond)).channels.single()
        assertEquals(listOf("Acoustic Grand Piano", "Violin"), second.instrumentChanges.map { it.name })
        assertEquals(listOf(true, false), second.instrumentChanges.map { it.isInitial })
    }

    @Test
    fun reportsAllSixteenChannelsAndNamesAllGmPrograms() {
        val noteTrack = ByteArrayOutputStream()
        repeat(16) { channel -> noteTrack.write(bytes(0, 0x90 or channel, 60 + channel, 90)) }
        noteTrack.write(bytes(0, 0xFF, 0x2F, 0))
        val channels = SmfParser.parseDetailed(smf(0, 480, noteTrack.toByteArray())).channels
        assertEquals((1..16).toList(), channels.map { it.channel })
        assertEquals(listOf(10), channels.filter { it.isPercussion }.map { it.channel })
        assertTrue(channels[9].instrument.name.startsWith("Percussion kit"))

        val programTrack = ByteArrayOutputStream()
        repeat(128) { program -> programTrack.write(bytes(0, 0xC0, program)) }
        programTrack.write(bytes(0, 0xFF, 0x2F, 0))
        val named = SmfParser.parseDetailed(smf(0, 480, programTrack.toByteArray()))
            .channels.single().instrumentChanges
        assertEquals(128, named.size)
        assertEquals("Acoustic Grand Piano", named.first().name)
        assertEquals("Gunshot", named.last().name)
        assertTrue(named.all { it.name.isNotBlank() && it.displayName.isNotBlank() })
    }

    @Test
    fun format0WritesLittleEndianFpm2HeaderAndChannelRecords() {
        val track = bytes(
            0x00, 0x90, 60, 100,       // note on at 0
            0x83, 0x60, 0x80, 60, 0,   // note off at 480 ticks
            0x00, 0xFF, 0x2F, 0x00,
        )

        val result = SmfParser.parse(smf(0, 480, track))

        assertEquals(2, result.eventCount)
        assertEquals(500_000L, result.durationUs)
        assertEquals(48, result.payload.size)
        assertEquals("FPM2", result.payload.copyOfRange(0, 4).toString(Charsets.US_ASCII))
        assertEquals(2, u16le(result.payload, 4))
        assertEquals(24, u16le(result.payload, 6))
        assertEquals(2L, u32le(result.payload, 8))
        assertEquals(500_000L, u64le(result.payload, 12))
        assertEquals(0L, u32le(result.payload, 20))
        assertRecord(result.payload, 24, 0L, byteArrayOf(0x90.toByte(), 60, 100), 3)
        assertRecord(result.payload, 36, 500_000L, byteArrayOf(0x80.toByte(), 60, 0), 3)
    }

    @Test
    fun format1MergesTracksAndAppliesTempoChangesGlobally() {
        val tempoTrack = bytes(
            0x00, 0xFF, 0x51, 0x03, 0x0F, 0x42, 0x40, // 1,000,000 us/qn at tick 0
            0x83, 0x60, 0xFF, 0x2F, 0x00,             // EOT at tick 480
        )
        val noteTrack = bytes(
            0x00, 0x91, 64, 90,
            0x83, 0x60, 0x81, 64, 0,
            0x83, 0x60, 0xFF, 0x2F, 0x00,             // EOT at tick 960
        )

        val result = SmfParser.parse(smf(1, 480, tempoTrack, noteTrack))

        assertEquals(2, result.eventCount)
        assertEquals(1_000_000L, recordTime(result.payload, 36))
        assertEquals(2_000_000L, result.durationUs)
        assertEquals(2_000_000L, u64le(result.payload, 12))
    }

    @Test
    fun runningStatusAndOneByteChannelMessagesAreNormalized() {
        val track = bytes(
            0x00, 0x90, 60, 100,
            0x0A, 61, 101,                // running note-on status
            0x00, 0xC2, 7,                 // program change has two bytes total
            0x00, 0xFF, 0x2F, 0x00,
        )

        val result = SmfParser.parse(smf(0, 480, track))

        assertEquals(3, result.eventCount)
        assertRecord(result.payload, 24, 0, byteArrayOf(0x90.toByte(), 60, 100), 3)
        assertRecord(result.payload, 36, 10_416, byteArrayOf(0x90.toByte(), 61, 101), 3)
        assertRecord(result.payload, 48, 10_416, byteArrayOf(0xC2.toByte(), 7), 2)
        assertEquals(10_416L, result.durationUs)
    }

    @Test
    fun acceptsFourByteVlqAndSkipsOrdinaryMetaEvents() {
        val track = bytes(
            0x00, 0xFF, 0x51, 0x03, 0x01, 0x86, 0xA0, // 100,000 us/qn
            0x00, 0xFF, 0x01, 0x03, 'a'.code, 'b'.code, 'c'.code,
            0x00, 0x90, 60, 1,
            0xFF, 0xFF, 0xFF, 0x7F, 0xFF, 0x2F, 0x00,
        )
        val result = SmfParser.parse(smf(0, 32_767, track))
        assertEquals(1, result.eventCount)
        assertEquals(819_224_997L, result.durationUs)
    }

    @Test
    fun tempoAndEotAtSameTickDoNotExtendDuration() {
        val track = bytes(
            0x00, 0x90, 60, 1,
            0x83, 0x60, 0xFF, 0x51, 0x03, 0x01, 0x86, 0xA0, // 100,000 us/qn at tick 480
            0x00, 0xFF, 0x2F, 0x00,
        )
        val result = SmfParser.parse(smf(0, 480, track))
        assertEquals(500_000L, result.durationUs)
    }

    @Test
    fun rejectsTruncatedChunksAndEvents() {
        assertFails("input bounds") { SmfParser.parse(smfWithRawTrackLength(0, 480, bytes(0, 0x90, 60))) }
        assertFails("Truncated channel event") {
            SmfParser.parse(smf(0, 480, bytes(0, 0x90, 60)))
        }
        assertFails("missing its end-of-track") {
            SmfParser.parse(smf(0, 480, bytes(0, 0x90, 60, 1)))
        }
        assertFails("End-of-track must be the last") {
            SmfParser.parse(smf(0, 480, bytes(0, 0xFF, 0x2F, 0, 0, 0x90, 60, 1)))
        }
    }

    @Test
    fun rejectsMalformedVlqRunningStatusAndHighDataBytes() {
        assertFails("exceeds four bytes") {
            SmfParser.parse(smf(0, 480, bytes(0x81, 0x80, 0x80, 0x80, 0, 0xFF, 0x2F, 0)))
        }
        assertFails("Running status") {
            SmfParser.parse(smf(0, 480, bytes(0, 60, 100, 0, 0xFF, 0x2F, 0)))
        }
        assertFails("Running status") {
            SmfParser.parse(smf(0, 480, bytes(0, 0xFF, 1, 0, 0, 60, 100, 0, 0xFF, 0x2F, 0)))
        }
    }

    @Test
    fun readsOutOfRangeDataBytesAsMaximumAndKeepsTheStreamAligned() {
        // Radetzky-style header track: CC7 written as 0xFF on two channels, then a note.
        val parsed = SmfParser.parseForSampleChannels(smf(0, 480, bytes(
            0, 0xB0, 7, 0xFF, 0, 0xB1, 7, 0xFF,
            0, 0x90, 60, 100, 96, 0x80, 60, 0,
            0, 0xFF, 0x2F, 0,
        )))
        assertTrue(parsed.routingNotice.orEmpty().contains("2 个超出范围的数值"))
        assertTrue(parsed.channels.isNotEmpty())
        // A track missing its delta before the end-of-track meta is still rejected as truncated.
        assertFails("Truncated") {
            SmfParser.parse(smf(0, 480, bytes(0, 0x90, 0x80, 1, 0xFF, 0x2F, 0)))
        }
    }

    @Test
    fun preservesSysExSystemCommonRealtimeAndRunningStatusInFpm3() {
        val sysex = byteArrayOf(0x7D, 0x01, 0x02, 0x03, 0x04, 0xF7.toByte())
        val continuation = byteArrayOf(0x05, 0x06, 0xF7.toByte())
        val track = concat(
            bytes(0, 0x90, 60, 100),
            bytes(1, 0xF8),
            bytes(0, 61, 101), // realtime preserves active channel running status
            bytes(1, 0xF1, 42),
            bytes(1, 0xF0), vlq(sysex.size), sysex,
            bytes(1, 0xF7), vlq(continuation.size), continuation,
            bytes(1, 0xF2, 1, 2),
            bytes(1, 0xF3, 3),
            bytes(1, 0xF6),
            bytes(1, 0xFA),
            bytes(0, 0xFF, 0x2F, 0),
        )
        val result = SmfParser.parseDetailed(smf(0, 480, track)).music

        assertTrue(result.requiresFpm3)
        assertEquals("FPM3", result.payload.copyOfRange(0, 4).toString(Charsets.US_ASCII))
        val messages = (0 until result.eventCount).map { fpm3Message(result.payload, it) }
        val expectedMessages = listOf(
                bytes(0x90, 60, 100), bytes(0xF8), bytes(0x90, 61, 101), bytes(0xF1, 42),
                byteArrayOf(0xF0.toByte()) + sysex, continuation, bytes(0xF2, 1, 2),
                bytes(0xF3, 3), bytes(0xF6), bytes(0xFA),
            )
        assertEquals(expectedMessages.size, messages.size)
        expectedMessages.zip(messages).forEach { (expected, actual) -> assertArrayEquals(expected, actual) }
    }

    @Test
    fun preservesEveryVoiceStatusAndAllControllerValuesAcrossAllChannels() {
        val track = ByteArrayOutputStream()
        val expected = ArrayList<ByteArray>()
        for (channel in 0 until 16) {
            for (kind in 0x8..0xE) {
                val status = (kind shl 4) or channel
                val message = if (kind == 0xC || kind == 0xD) bytes(status, 127) else bytes(status, 0, 127)
                track.write(bytes(0)); track.write(message); expected += message
            }
            for (controller in 0..127) {
                val message = bytes(0xB0 or channel, controller, if (controller == 127) 0 else controller)
                track.write(bytes(0)); track.write(message); expected += message
            }
        }
        track.write(bytes(0, 0xFF, 0x2F, 0))

        val result = SmfParser.parse(smf(0, 480, track.toByteArray()))
        assertTrue(result.requiresFpm3)
        assertEquals(expected.size, result.eventCount)
        expected.zip((0 until result.eventCount).map { fpm3Message(result.payload, it) })
            .forEach { (want, got) -> assertArrayEquals(want, got) }
    }

    @Test
    fun preservesSplitSysExPacketsAndF7EscapePayloadWithoutInventedBytes() {
        val firstPacket = bytes(0x7D, 0x01, 0x02) // packet intentionally has no EOX
        val continuation = bytes(0x03, 0x04) // delayed F7 continuation also has no EOX
        val finalPacket = bytes(0x05, 0xF7) // final delayed packet carries EOX
        val escaped = bytes(0xFF, 0xF2, 0x7F, 0, 0xF8) // Reset/common/realtime wire messages, not SMF metadata
        val track = concat(
            bytes(0, 0xF0), vlq(firstPacket.size), firstPacket,
            bytes(0x83, 0x60, 0xF7), vlq(continuation.size), continuation,
            bytes(0x83, 0x60, 0xF7), vlq(finalPacket.size), finalPacket,
            bytes(0x83, 0x60, 0xF7), vlq(escaped.size), escaped,
            bytes(0, 0xF1, 0x7F), bytes(0, 0xF8), bytes(0, 0xFF, 0x2F, 0),
        )
        val result = SmfParser.parse(smf(0, 480, track))
        val expected = listOf(
            bytes(0xF0) + firstPacket,
            continuation,
            finalPacket,
            escaped,
            bytes(0xF1, 0x7F),
            bytes(0xF8),
        )
        assertEquals(expected.size, result.eventCount)
        val expectedTimes = listOf(0L, 500_000L, 1_000_000L, 1_500_000L, 1_500_000L, 1_500_000L)
        expected.forEachIndexed { index, message ->
            val record = SmfParser.HEADER_SIZE + index * SmfParser.FPM3_RECORD_SIZE
            assertEquals(expectedTimes[index], recordTime(result.payload, record))
            assertArrayEquals(message, fpm3Message(result.payload, index))
        }
    }

    @Test
    fun preservesLongSysExPayloadBeyondOneKilobyteExactly() {
        val payload = ByteArray(1024) { (it and 0x7F).toByte() }
        payload[payload.lastIndex] = 0xF7.toByte()
        val track = concat(bytes(0, 0xF0), vlq(payload.size), payload, bytes(0, 0xFF, 0x2F, 0))
        val result = SmfParser.parse(smf(0, 480, track))

        assertTrue(result.requiresFpm3)
        assertEquals(1, result.eventCount)
        assertArrayEquals(bytes(0xF0) + payload, fpm3Message(result.payload, 0))
    }

    @Test
    fun systemCommonClearsRunningStatusAndEmptyEscapeDoesNotCreateAnEvent() {
        assertFails("Running status") {
            SmfParser.parse(smf(0, 480, bytes(0, 0x90, 60, 100, 0, 0xF1, 1, 0, 61, 100, 0, 0xFF, 0x2F, 0)))
        }
        val result = SmfParser.parse(smf(0, 480, bytes(0, 0xF7, 0, 0, 0xFF, 0x2F, 0)))
        assertEquals("FPM2", result.payload.copyOfRange(0, 4).toString(Charsets.US_ASCII))
        assertEquals(0, result.eventCount)
    }

    @Test
    fun retainsRpnAndNrpnControllerOrderInTheExtendedContainer() {
        val track = bytes(
            0, 0xB0, 101, 0, // RPN MSB
            0, 0xB0, 100, 0, // RPN LSB
            0, 0xB0, 6, 12,  // Data Entry MSB
            0, 0xB0, 38, 34, // Data Entry LSB
            0, 0xB0, 99, 1,  // NRPN MSB
            0, 0xB0, 98, 2,  // NRPN LSB
            0, 0xB0, 6, 3,
            0, 0xFF, 0x2F, 0,
        )
        val result = SmfParser.parse(smf(0, 480, track))
        assertTrue(result.requiresFpm3)
        val expected = listOf(bytes(0xB0, 101, 0), bytes(0xB0, 100, 0), bytes(0xB0, 6, 12),
            bytes(0xB0, 38, 34), bytes(0xB0, 99, 1), bytes(0xB0, 98, 2), bytes(0xB0, 6, 3))
        val actual = (0 until result.eventCount).map { fpm3Message(result.payload, it) }
        assertEquals(expected.size, actual.size)
        expected.zip(actual).forEach { (want, got) -> assertArrayEquals(want, got) }
    }

    @Test
    fun acceptsSmpteTimingAndIgnoresTempoMetadataInSmpteFiles() {
        // -29 encodes 30000/1001 frames per second, with 80 ticks per frame.
        val division = (0xE3 shl 8) or 80
        val result = SmfParser.parse(smf(0, division, bytes(
            0, 0x90, 60, 100,
            80, 0xFF, 0x51, 3, 0x01, 0x86, 0xA0,
            80, 0xFF, 0x2F, 0,
        )))
        assertEquals(66_733L, result.durationUs)
        assertEquals(0L, recordTime(result.payload, 24))
    }

    @Test
    fun unwrapsBoundedRmidWithUnknownOddLengthChunks() {
        val inner = smf(0, 480, bytes(0, 0x90, 60, 100, 0, 0xFF, 0x2F, 0))
        val wrapped = riff("RMID", riffChunk("INFO", bytes(1, 2, 3)) + riffChunk("data", inner))
        assertArrayEquals(SmfParser.parse(inner).payload, SmfParser.parse(wrapped).payload)
    }

    @Test
    fun rejectsMalformedAndAmbiguousRmidChunks() {
        val inner = smf(0, 480, bytes(0, 0xFF, 0x2F, 0))
        assertFails("multiple data") {
            SmfParser.parse(riff("RMID", riffChunk("data", inner) + riffChunk("data", inner)))
        }
        assertFails("RIFF/RMID length") {
            val malformed = riff("RMID", riffChunk("data", inner)).copyOf()
            malformed[4] = (malformed[4] + 1).toByte()
            SmfParser.parse(malformed)
        }
        assertFails("declared bounds") {
            val malformed = riff("RMID", riffChunk("data", inner)).copyOf()
            val sizeOffset = 16
            malformed[sizeOffset] = 0x7f
            SmfParser.parse(malformed)
        }
    }

    @Test
    fun ignoresWellFormedAlienSmfChunksAroundTheDeclaredTracks() {
        val first = bytes(0, 0x90, 60, 100, 0, 0xFF, 0x2F, 0)
        val second = bytes(0, 0x90, 67, 100, 0, 0xFF, 0x2F, 0)
        val file = smfChunks(1, 480, listOf(
            smfAlienChunk("Xtra", bytes(1, 2, 3)), smfTrackChunk(first),
            smfAlienChunk("ANNO", bytes(9)), smfTrackChunk(second), smfAlienChunk("TAIL", bytes(4, 5)),
        ))
        assertEquals(2, SmfParser.parse(file).eventCount)
        val truncatedAlien = file + bytes(1, 2)
        assertFails("chunk header") { SmfParser.parse(truncatedAlien) }
        assertFails("input bounds") {
            SmfParser.parse(smfChunks(0, 480, listOf(smfTrackChunk(first), smfAlienChunk("JUNK", bytes(1, 2, 3)).copyOf(9))))
        }
    }

    @Test
    fun selectsIndependentSmf2SequencesAndKeepsTheirMetadataSeparate() {
        fun namedPattern(name: String, tempo: Int, pitch: Int): ByteArray = concat(
            bytes(0, 0xFF, 0x03), vlq(name.toByteArray(Charsets.UTF_8).size), name.toByteArray(Charsets.UTF_8),
            bytes(0, 0xFF, 0x51, 3, (tempo ushr 16) and 0xff, (tempo ushr 8) and 0xff, tempo and 0xff),
            bytes(0, 0x90, pitch, 100, 0x83, 0x60, 0x80, pitch, 0, 0, 0xFF, 0x2F, 0),
        )
        val first = namedPattern("Alpha", 500_000, 60)
        val second = namedPattern("Beta", 1_000_000, 67)
        val input = smf(2, 480, first, second)
        val parsedFirst = SmfParser.parseDetailed(input)
        val parsedSecond = SmfParser.parseDetailed(input, sequenceIndex = 1)

        assertEquals(2, parsedFirst.format)
        assertEquals(listOf("Alpha", "Beta"), parsedFirst.sequenceNames)
        assertEquals(0, parsedFirst.selectedSequence)
        assertEquals(1, parsedSecond.selectedSequence)
        assertEquals(500_000L, parsedFirst.music.durationUs)
        assertEquals(1_000_000L, parsedSecond.music.durationUs)
        assertEquals(2, parsedFirst.music.eventCount)
        assertEquals(2, parsedSecond.music.eventCount)
        assertTrue(parsedFirst.metaEvents.all { it.trackIndex == 0 })
        assertTrue(parsedSecond.metaEvents.all { it.trackIndex == 1 })
        assertEquals(setOf(0x03, 0x51, 0x2F), parsedSecond.metaEvents.map { it.type }.toSet())
        assertFails("out of range") { SmfParser.parseDetailed(input, sequenceIndex = 2) }
        assertFails("out of range") { SmfParser.parseDetailed(smf(0, 480, first), sequenceIndex = 1) }
    }

    @Test
    fun smf2ChooserAndOtherPatternSizesAreIndependent() {
        val tooLargeForUpload = ByteArrayOutputStream().apply {
            repeat(174_761) { write(bytes(0, 0xC0, it and 0x7f)) }
            write(bytes(0, 0xFF, 0x2F, 0))
        }.toByteArray()
        val playable = bytes(0, 0x90, 72, 100, 0x83, 0x60, 0x80, 72, 0, 0, 0xFF, 0x2F, 0)
        val input = smf(2, 480, tooLargeForUpload, playable)

        assertEquals(listOf("1", "2"), SmfParser.inspectSequenceNames(input).map { it.takeLast(1) })
        val second = SmfParser.parseDetailed(input, sequenceIndex = 1)
        assertEquals(2, second.trackCount)
        assertEquals(1, second.selectedSequence)
        assertEquals(2, second.music.eventCount)
        assertFails("的上限") { SmfParser.parseDetailed(input, sequenceIndex = 0) }
    }

    @Test
    fun acceptsFilesUpToTenMibAndRejectsLargerByteArraysBeforeParsing() {
        assertFails("10 MiB") { SmfParser.parse(ByteArray(SmfParser.MAX_INPUT_BYTES + 1)) }
    }

    @Test
    fun capsCollectedMetadataEventsBeforeAllocatingUnboundedObjects() {
        val track = ByteArrayOutputStream().apply {
            repeat(SmfParser.MAX_METADATA_EVENTS) { write(bytes(0, 0xFF, 0x01, 0)) }
            write(bytes(0, 0xFF, 0x2F, 0))
        }.toByteArray()
        assertFails("metadata event limit") { SmfParser.parse(smf(0, 480, track)) }
    }

    @Test
    fun rejectsInvalidFormatDivisionTempoAndMetaBounds() {
        assertFails("formats 0, 1, and 2") { SmfParser.parse(smf(3, 480, bytes(0, 0xFF, 0x2F, 0))) }
        assertFails("Invalid SMPTE") { SmfParser.parse(smf(0, 0xE128, bytes(0, 0xFF, 0x2F, 0))) }
        assertFails("PPQN") { SmfParser.parse(smf(0, 0, bytes(0, 0xFF, 0x2F, 0))) }
        assertFails("exactly 3 bytes") {
            SmfParser.parse(smf(0, 480, bytes(0, 0xFF, 0x51, 2, 1, 2, 0, 0xFF, 0x2F, 0)))
        }
        assertFails("exceeds its track bounds") {
            SmfParser.parse(smf(0, 480, bytes(0, 0xFF, 1, 6, 1, 2, 0xFF, 0x2F, 0)))
        }
        assertFails("greater than zero") {
            SmfParser.parse(smf(0, 480, bytes(0, 0xFF, 0x51, 3, 0, 0, 0, 0, 0xFF, 0x2F, 0)))
        }
    }

    @Test
    fun rejectsDurationAndPayloadOverLimits() {
        assertFails("six-hour limit") {
            SmfParser.parse(smf(0, 1, bytes(0xFF, 0xFF, 0x7F, 0xFF, 0x2F, 0)))
        }
        val manyEvents = ByteArrayOutputStream().apply {
            repeat(174_761) { write(bytes(0, 0x90, 60, 1)) }
            write(bytes(0, 0xFF, 0x2F, 0))
        }.toByteArray()
        assertFails("的上限") { SmfParser.parse(smf(0, 480, manyEvents)) }
    }

    @Test
    fun acceptsSixHourDurationAndRejectsTheFirstTickBeyondIt() {
        fun trackWithEndTick(ticks: Int): ByteArray =
            bytes(0, 0xFF, 0x51, 3, 0x0F, 0x42, 0x40) + vlq(ticks) + bytes(0xFF, 0x2F, 0)

        val exactlySixHours = SmfParser.parse(smf(0, 12_000, trackWithEndTick(259_200_000)))
        assertEquals(21_600_000_000L, exactlySixHours.durationUs)
        assertFails("six-hour limit") {
            SmfParser.parse(smf(0, 12_000, trackWithEndTick(259_200_001)))
        }
    }

    @Test
    fun rejectsUnexpectedTrailingBytesAndBadChunkLengths() {
        val valid = smf(0, 480, bytes(0, 0xFF, 0x2F, 0))
        assertFails("Truncated MIDI chunk header") { SmfParser.parse(valid + byteArrayOf(0)) }
        assertFails("header length must be at least 6") {
            val malformed = valid.copyOf()
            malformed[7] = 5
            SmfParser.parse(malformed)
        }
        assertFails("header extension exceeds input bounds") {
            val malformed = valid.copyOf()
            malformed[7] = 100
            SmfParser.parse(malformed)
        }
        val extendedHeader = valid.copyOfRange(0, 14) + bytes(0x12, 0x34) + valid.copyOfRange(14, valid.size)
        extendedHeader[7] = 8
        assertEquals(0, SmfParser.parse(extendedHeader).eventCount)
        val end = bytes(0, 0xFF, 0x2F, 0)
        assertFails("format 0") { SmfParser.parse(smf(0, 480, listOf(end, end))) }
    }

    @Test
    fun emitsMaximumAllowedPayloadWithoutExceedingCap() {
        val track = ByteArrayOutputStream().apply {
            repeat(42_664) { write(bytes(0, 0xC0, it and 0x7F)) }
            write(bytes(0, 0xFF, 0x2F, 0))
        }.toByteArray()
        val result = SmfParser.parse(smf(0, 480, track))
        assertEquals(42_664, result.eventCount)
        assertEquals(511_992, result.payload.size)
        assertFalse(result.payload.size > SmfParser.MAX_PAYLOAD_BYTES)
    }

    private fun assertFails(fragment: String, block: () -> Unit) {
        try {
            block()
            throw AssertionError("Expected MidiParseException containing: $fragment")
        } catch (e: MidiParseException) {
            assertTrue("${e.message} should contain '$fragment'", e.message.orEmpty().contains(fragment, ignoreCase = true))
        }
    }

    private fun smf(format: Int, ppqn: Int, vararg tracks: ByteArray): ByteArray =
        smf(format, ppqn, tracks.toList())

    private fun smfChunks(format: Int, ppqn: Int, chunks: List<ByteArray>): ByteArray {
        val trackCount = chunks.sumOf { chunk ->
            if (chunk.size >= 4 && chunk.copyOfRange(0, 4).toString(Charsets.US_ASCII) == "MTrk") 1 else 0
        }
        return concat(
            "MThd".toByteArray(Charsets.US_ASCII), be32(6), be16(format), be16(trackCount), be16(ppqn),
            *chunks.toTypedArray(),
        )
    }

    private fun smfTrackChunk(track: ByteArray): ByteArray = concat(
        "MTrk".toByteArray(Charsets.US_ASCII), be32(track.size), track,
    )

    private fun smfAlienChunk(id: String, data: ByteArray): ByteArray = concat(
        id.toByteArray(Charsets.US_ASCII), be32(data.size), data,
    )

    private fun riffChunk(id: String, data: ByteArray): ByteArray = concat(
        id.toByteArray(Charsets.US_ASCII), le32Bytes(data.size), data,
        if (data.size and 1 == 1) byteArrayOf(0) else byteArrayOf(),
    )

    private fun riff(form: String, chunks: ByteArray): ByteArray {
        val body = concat(form.toByteArray(Charsets.US_ASCII), chunks)
        return concat("RIFF".toByteArray(Charsets.US_ASCII), le32Bytes(body.size), body)
    }

    private fun smf(format: Int, ppqn: Int, tracks: List<ByteArray>): ByteArray = ByteArrayOutputStream().apply {
        write("MThd".toByteArray(Charsets.US_ASCII))
        write(be32(6))
        write(be16(format))
        write(be16(tracks.size))
        write(be16(ppqn))
        tracks.forEach { track ->
            write("MTrk".toByteArray(Charsets.US_ASCII))
            write(be32(track.size))
            write(track)
        }
    }.toByteArray()

    private fun smfWithRawTrackLength(format: Int, ppqn: Int, track: ByteArray): ByteArray {
        val valid = smf(format, ppqn, track)
        val lengthOffset = 18
        valid[lengthOffset + 3] = (track.size + 3).toByte()
        return valid
    }

    private fun fpm3Message(payload: ByteArray, index: Int): ByteArray {
        val record = SmfParser.HEADER_SIZE + index * SmfParser.FPM3_RECORD_SIZE
        val offset = u32le(payload, record + 8).toInt()
        val length = u32le(payload, record + 12).toInt()
        return payload.copyOfRange(offset, offset + length)
    }

    private fun fpm2Message(payload: ByteArray, index: Int): ByteArray {
        val record = SmfParser.HEADER_SIZE + index * SmfParser.RECORD_SIZE
        val length = payload[record + 8].toInt() and 0xff
        return payload.copyOfRange(record + 9, record + 9 + length)
    }

    private fun assertRecord(payload: ByteArray, offset: Int, time: Long, midi: ByteArray, length: Int) {
        assertEquals(time, u64le(payload, offset))
        assertEquals(length, payload[offset + 8].toInt() and 0xFF)
        for (i in 0..2) assertEquals(midi.getOrElse(i) { 0 }.toInt() and 0xFF, payload[offset + 9 + i].toInt() and 0xFF)
    }

    private fun recordTime(payload: ByteArray, offset: Int): Long = u64le(payload, offset)
    private fun u16le(bytes: ByteArray, offset: Int): Int = (bytes[offset].toInt() and 0xFF) or ((bytes[offset + 1].toInt() and 0xFF) shl 8)
    private fun u32le(bytes: ByteArray, offset: Int): Long = (0 until 4).fold(0L) { acc, i -> acc or ((bytes[offset + i].toLong() and 0xFF) shl (8 * i)) }
    private fun u64le(bytes: ByteArray, offset: Int): Long = (0 until 8).fold(0L) { acc, i -> acc or ((bytes[offset + i].toLong() and 0xFF) shl (8 * i)) }
    private fun be16(value: Int): ByteArray = byteArrayOf((value ushr 8).toByte(), value.toByte())
    private fun be32(value: Int): ByteArray = byteArrayOf((value ushr 24).toByte(), (value ushr 16).toByte(), (value ushr 8).toByte(), value.toByte())
    private fun le32Bytes(value: Int): ByteArray = byteArrayOf(value.toByte(), (value ushr 8).toByte(), (value ushr 16).toByte(), (value ushr 24).toByte())
    /** Raw-track form of [MidiTestFiles.pcmFillers]: occupies every melodic PCM channel. */
    private fun fillerTrack(pitches: List<Int>): ByteArray = concat(
        *MidiTestFiles.pcmFillers(pitches).map { (delta, message) -> concat(vlq(delta), bytes(*message)) }.toTypedArray(),
        bytes(0, 0xff, 0x2f, 0))

    private fun bytes(vararg values: Int): ByteArray = ByteArray(values.size) { values[it].toByte() }
    private fun concat(vararg arrays: ByteArray): ByteArray = ByteArrayOutputStream().apply {
        arrays.forEach { write(it) }
    }.toByteArray()
    private fun vlq(value: Int): ByteArray {
        var remaining = value
        val encoded = ArrayList<Int>()
        encoded += remaining and 0x7F
        remaining = remaining ushr 7
        while (remaining > 0) {
            encoded += (remaining and 0x7F) or 0x80
            remaining = remaining ushr 7
        }
        return encoded.asReversed().map(Int::toByte).toByteArray()
    }
}

