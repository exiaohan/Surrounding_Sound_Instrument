package com.example.fpgacontroller.midi

import org.junit.Assert.*
import org.junit.Test

class SampleResourceCatalogTest {
    private fun channel(number: Int, notes: Boolean = true, fm: Boolean = false, percussion: Boolean = false) =
        MidiChannelInfo(number, percussion, notes, emptyList(), isFm = fm)

    @Test fun manifestUsesOnlySoundingPcmChannelsAndDeduplicates() {
        val plan = SampleResourceCatalog.plan(listOf(
            channel(3), channel(4), channel(4), channel(15),
            channel(5, notes = false), channel(1, fm = true), channel(2, fm = true),
            channel(16, percussion = true),
        ))
        assertEquals(1, plan.catalogId)
        assertEquals(listOf(0, 1, 12), plan.resourceIds)
        assertEquals("0,1,12", plan.wireIds)
    }

    @Test fun silentOnlyChannelsProduceEmptyManifest() {
        assertEquals(emptyList<Int>(), SampleResourceCatalog.plan(listOf(channel(3, notes = false))).resourceIds)
    }

    @Test fun programInventorySelectsEveryKnownProgramAndExpandedCatalog() {
        val channel = MidiChannelInfo(
            channel = 3,
            isPercussion = false,
            hasNotes = true,
            instrumentChanges = listOf(
                MidiInstrumentChange(0, 45, 0, 0, "Pizzicato Strings", "鎷ㄥ寮︿箰", true),
                MidiInstrumentChange(1, 40, 0, 0, "Violin", "Violin", false),
            ),
        )
        val plan = SampleResourceCatalog.plan(listOf(channel))
        assertEquals(2, plan.catalogId)
        assertEquals(listOf(1, 20), plan.resourceIds)
        assertEquals("1,20", plan.wireIds)
    }

    @Test fun catalogThreeMapsAllGmProgramsWithoutRenumberingExistingResources() {
        val ids = (0..127).mapNotNull { program -> SampleResourceCatalog.resourceForProgram(program) }
        assertEquals((0..127).toList(), ids.sorted())
        assertEquals(0, SampleResourceCatalog.resourceForProgram(0))
        assertEquals(1, SampleResourceCatalog.resourceForProgram(40))
        assertEquals(20, SampleResourceCatalog.resourceForProgram(45))
        assertEquals(21, SampleResourceCatalog.resourceForProgram(1))
        assertEquals(58, SampleResourceCatalog.resourceForProgram(48))
        assertEquals(3, SampleResourceCatalog.catalogForResourceIds(listOf(57)))
        assertNull(SampleResourceCatalog.resourceForProgram(128))
        assertNull(SampleResourceCatalog.resourceForProgram(52, bankMsb = 1))
    }

    @Test fun catalogFourBankExtensionsKeepDistinctResourceIdentity() {
        assertEquals(128, SampleResourceCatalog.resourceForProgram(24, 1, 0))
        assertEquals(129, SampleResourceCatalog.resourceForProgram(114, 1, 0))
        assertEquals(130, SampleResourceCatalog.resourceForProgram(108, 1, 0))
        assertEquals(132, SampleResourceCatalog.resourceForProgram(40, 1, 0))
        assertEquals(133, SampleResourceCatalog.resourceForProgram(41, 1, 0))
        assertEquals(40, SampleResourceCatalog.resourceForProgram(24, 0, 0))
        assertNull(SampleResourceCatalog.resourceForProgram(24, 1, 1))
    }

    @Test fun refreshedCatalogMapsGlassAndWorldPercussionFromManifest() {
        assertEquals(134, SampleResourceCatalog.resourceForProgram(112, 1, 0))
        assertEquals(135, SampleResourceCatalog.resourceForProgram(115, 1, 0))
        assertEquals(48..71, SampleResourceCatalog.pitchRangeForProgram(115, 1, 0))
        val glass = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 112, 1, 0, 72, 95)))
        assertEquals(listOf(134), glass.resourceIds)
        assertEquals(1, glass.sampleIds.size)
        val worldPercussion = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 115, 1, 0, 60, 100)))
        assertEquals(listOf(135), worldPercussion.resourceIds)
        assertEquals(1, worldPercussion.sampleIds.size)
        for (pitch in listOf(47, 72)) {
            try {
                SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 115, 1, 0, pitch, 100)))
                throw AssertionError("World Percussion should reject key $pitch")
            } catch (expected: IllegalArgumentException) {
                assertTrue(expected.message.orEmpty().contains("outside 48..71"))
            }
        }
    }

    @Test fun catalogFourUsesSourceRootZonesAndRejectsUnsampledHangNotes() {
        val ukulele = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 24, 1, 0, 59, 90)))
        assertEquals(listOf(128), ukulele.resourceIds)
        assertEquals(listOf(7402), ukulele.sampleIds) // source zone for key 59 uses the C4 root.
        val jawHarp = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 108, 1, 0, 60, 90)))
        assertEquals(listOf(7448), jawHarp.sampleIds)
        try {
            SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 114, 1, 0, 58, 90)))
            throw AssertionError("Hang should reject a key without a captured root")
        } catch (expected: IllegalArgumentException) {
            assertTrue(expected.message.orEmpty().contains("no usable root"))
        }
    }

    @Test fun automaticVelocityLayersFollowCatalogMetadataAndStaySparse() {
        val violinSoftVelocities = (1..127).filter { Catalog4SampleIndex.automaticLayer(1, it) == 132 }
        assertTrue("Violin auto-layer metadata is missing", violinSoftVelocities.isNotEmpty())
        val softVelocity = violinSoftVelocities.last()
        val strongVelocity = (softVelocity + 1..127).firstOrNull { Catalog4SampleIndex.automaticLayer(1, it) == null }
            ?: throw AssertionError("Violin auto-layer metadata must leave a strong velocity range")

        val quietBaseViolin = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 40, 0, 0, 60, softVelocity)))
        assertEquals(listOf(132), quietBaseViolin.resourceIds)
        assertEquals(2, quietBaseViolin.flags)
        assertEquals(listOfNotNull(Catalog4SampleIndex.sampleId(132, 60)), quietBaseViolin.sampleIds)

        val strongBaseViolin = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 40, 0, 0, 60, strongVelocity)))
        assertEquals(listOf(1), strongBaseViolin.resourceIds)
        assertEquals(0, strongBaseViolin.flags)

        val mixedVelocities = SampleResourceCatalog.plan(emptyList(), listOf(
            SampleNoteUse(4, 40, 0, 0, 60, softVelocity), SampleNoteUse(4, 40, 0, 0, 60, strongVelocity)))
        assertEquals(listOf(1, 132), mixedVelocities.resourceIds)
        assertEquals(2, mixedVelocities.flags)
        assertEquals(listOfNotNull(Catalog4SampleIndex.sampleId(1, 60), Catalog4SampleIndex.sampleId(132, 60)).distinct().sorted(), mixedVelocities.sampleIds)

        val explicitSoftPatch = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 40, 1, 0, 60, 100)))
        assertEquals(listOf(132), explicitSoftPatch.resourceIds)
        assertEquals(0, explicitSoftPatch.flags)
    }

    @Test fun everyCh15OptionHasAValidLiveKeyboardPlan() {
        val options = SampleResourceCatalog.pcmTimbreOptions()
        assertTrue(options.isNotEmpty())
        for (option in options) {
            val plan = SampleResourceCatalog.liveCh15Plan(option.timbre)
            assertTrue(option.timbre.resourceId in plan.resourceIds)
            assertTrue("${option.name} loads no keys", plan.sampleIds.isNotEmpty())
            assertTrue(plan.sampleIds.none(SampleResourceCatalog.bootResidentSampleIds::contains))
            val layer = Catalog4SampleIndex.automaticLayer(option.timbre.resourceId, 1)
            assertEquals(if (layer != null) SampleResourceCatalog.PLAN_FLAG_SOFT_LAYERS else 0, plan.flags)
            if (layer != null) assertTrue(layer in plan.resourceIds)
            // Every key is loaded or already boot resident, so any keyboard note in range has a sample.
            assertTrue(Catalog4SampleIndex.allSampleIds(option.timbre.resourceId).all {
                it in plan.sampleIds || it in SampleResourceCatalog.bootResidentSampleIds })
        }
    }

    @Test fun automaticPianoLayerKeepsBothPedalRootSetsAndDoesNotReplaceBaseProgramLookup() {
        val pianoLayer = Catalog4SampleIndex.automaticLayer(0, 1)
            ?: throw AssertionError("Piano auto-layer metadata is missing")
        assertTrue(Catalog4SampleIndex.hasPedalRoots(pianoLayer))
        assertEquals(0, SampleResourceCatalog.resourceForProgram(0, 0, 0))

        val plan = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(4, 0, 0, 0, 60, 1)))
        assertEquals(listOf(pianoLayer), plan.resourceIds)
        assertEquals(2, plan.flags)
        val root = Catalog4SampleIndex.rootFor(pianoLayer, 60) ?: throw AssertionError("Piano layer root 60 is missing")
        val pedalIds = listOfNotNull(
            Catalog4SampleIndex.sampleId(pianoLayer, root, "PU"),
            Catalog4SampleIndex.sampleId(pianoLayer, root, "PD"),
        ).distinct().sorted()
        assertEquals(2, pedalIds.size)
        // Both pedal sets of the soft layer are boot resident on the 138K and never preloaded.
        assertTrue(pedalIds.all(SampleResourceCatalog.bootResidentSampleIds::contains))
        assertEquals(emptyList<Int>(), plan.sampleIds)
    }

    @Test fun automaticCatalogLayersKeepGmProgramLookupOnTheirBaseResources() {
        val layers = listOf(
            Triple(48, 58, 136), Triple(0, 0, 137), Triple(60, 9, 138), Triple(73, 11, 139),
            Triple(71, 5, 140), Triple(52, 62, 141), Triple(46, 12, 142), Triple(25, 41, 143),
        )
        layers.forEach { (program, baseResource, layerResource) ->
            assertEquals(baseResource, SampleResourceCatalog.resourceForProgram(program, 0, 0))
            assertEquals(layerResource, Catalog4SampleIndex.automaticLayer(baseResource, 1))
            assertNull(Catalog4SampleIndex.automaticLayer(baseResource, 81))
        }
    }

    @Test fun catalogThreePitchRangesComeFromGeneratedCatalogMetadata() {
        assertEquals(21..96, SampleResourceCatalog.pitchRangeForProgram(26))
        assertEquals(21..96, SampleResourceCatalog.pitchRangeForProgram(52))
        assertEquals(69..99, SampleResourceCatalog.pitchRangeForProgram(74))
        assertEquals(60..92, SampleResourceCatalog.pitchRangeForProgram(79))
        assertEquals(48..78, SampleResourceCatalog.pitchRangeForProgram(108))
        assertNull(SampleResourceCatalog.pitchRangeForProgram(0))
    }

    @Test fun fmAndPercussionChannelsNeverRequestPcmResources() {
        assertNull(SampleResourceCatalog.resourceForChannel(channel(1, fm = true)))
        assertNull(SampleResourceCatalog.resourceForChannel(channel(16, percussion = true)))
    }

    @Test fun catalogConsumesFinalChannelsWithoutApplyingRoutingTwice() {
        assertEquals(listOf(0, 1), SampleResourceCatalog.plan(listOf(channel(3), channel(4))).resourceIds)
    }

    @Test fun readinessFailsClosedForErrorsMismatchesAndMalformedIds() {
        val plan = SampleResourceCatalog.plan(listOf(channel(3), channel(4)))
        assertTrue(resourceStatusMatches("m1", plan, "ready", "m1", 1, "0,1"))
        assertFalse(resourceStatusMatches("m1", plan, "error", "m1", 1, "0,1"))
        assertFalse(resourceStatusMatches("m1", plan, "ready", "m2", 1, "0,1"))
        assertFalse(resourceStatusMatches("m1", plan, "ready", "m1", 2, "0,1"))
        assertFalse(resourceStatusMatches("m1", plan, "ready", "m1", 1, "1,0"))
        assertFalse(resourceStatusMatches("m1", plan, "ready", "m1", 1, "0,2"))
        assertNull(parseResourceIds("0,broken"))
    }

    @Test fun catalogFourReadinessRequiresCountCrcAndFlags() {
        val plan = SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(3, 0, 0, 0, 21, 100)))
        assertFalse(resourceStatusMatches("m4", plan, "ready", "m4", 4, plan.wireIds))
        assertTrue(resourceStatusMatches("m4", plan, "ready", "m4", 4, plan.wireIds,
            plan.sampleIds.size, plan.sampleCrc32, plan.flags))
        assertFalse(resourceStatusMatches("m4", plan, "ready", "m4", 4, plan.wireIds,
            plan.sampleIds.size + 1, plan.sampleCrc32, plan.flags))
        assertFalse(resourceStatusMatches("m4", plan, "ready", "m4", 4, plan.wireIds,
            plan.sampleIds.size, plan.sampleCrc32 xor 1L, plan.flags))
        assertFalse(resourceStatusMatches("m4", plan, "ready", "m4", 4, plan.wireIds,
            plan.sampleIds.size, plan.sampleCrc32, plan.flags xor 1))
    }

    @Test fun unsupportedPercussionBanksFailClosedInsteadOfSelectingTheGmKit() {
        try {
            SampleResourceCatalog.plan(emptyList(), listOf(SampleNoteUse(16, 0, 1, 0, 36, 100)))
            throw AssertionError("Unsupported percussion bank must not become GM")
        } catch (expected: IllegalArgumentException) {
            assertTrue(expected.message.orEmpty().contains("Unsupported percussion bank"))
        }
    }
}

