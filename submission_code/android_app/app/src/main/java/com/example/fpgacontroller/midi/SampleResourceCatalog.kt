package com.example.fpgacontroller.midi

import java.util.zip.CRC32

/** Resource and sparse key selection for the installed PCM catalogs. */
object SampleResourceCatalog {
    const val LEGACY_CATALOG_ID = 1
    const val EXPANDED_CATALOG_ID = 2
    const val FULL_GM_CATALOG_ID = 3
    const val SPARSE_CATALOG_ID = 4
    const val CATALOG_ID = SPARSE_CATALOG_ID
    const val PLAN_FLAG_GM_DRUMS = 1
    const val PLAN_FLAG_SOFT_LAYERS = 2
    /** CH16 bank 127: six resident pads 36–41, then Woodblock (42) and Taiko (43) from the catalog. */
    val LEGACY_PERCUSSION_PADS = 36..43
    private val LEGACY_CATALOG_PADS = mapOf(42 to 115, 43 to 116)
    /** M1 plays the C4 root of each catalog pad; keep in sync with piano.c select_percussion. */
    private const val LEGACY_CATALOG_PAD_ROOT = 60
    /** CH3 piano and its soft layer; the 138K loads them into DDR at boot (piano.c sample_boot_resident). */
    private val BOOT_RESIDENT_RESOURCES = listOf(0, 137)

    /**
     * Sample IDs the 138K loads at boot. Plans must not list them: the M1 rejects a resident
     * key in a plan, and the ESP rejects such a plan before sending it.
     */
    val bootResidentSampleIds: Set<Int> by lazy {
        BOOT_RESIDENT_RESOURCES.flatMap(Catalog4SampleIndex::allSampleIds).toSet() +
            LEGACY_CATALOG_PADS.values.mapNotNull { Catalog4SampleIndex.sampleId(it, LEGACY_CATALOG_PAD_ROOT) }
    }

    private val legacyResourceByProgram = mapOf(
        0 to 0, 40 to 1, 41 to 2, 42 to 3, 43 to 4, 71 to 5, 68 to 6,
        56 to 7, 57 to 8, 60 to 9, 58 to 10, 73 to 11, 46 to 12,
        72 to 13, 69 to 14, 70 to 15, 9 to 16, 11 to 17, 13 to 18,
        14 to 19, 45 to 20,
    )

    fun resourceForChannel(channel: MidiChannelInfo): Int? = resourcesForChannel(channel).firstOrNull()

    fun resourcesForChannel(channel: MidiChannelInfo): List<Int> {
        if (!channel.hasNotes || channel.isFm) return emptyList()
        if (channel.isPercussion) return emptyList()
        if (channel.instrumentChanges.isNotEmpty()) return channel.instrumentChanges.mapNotNull {
            resourceForProgram(it.program, it.bankMsb, it.bankLsb)
        }.distinct().sorted()
        return when (channel.channel) {
            3 -> listOf(0)
            in 4..15 -> listOf(channel.channel - 3)
            else -> emptyList()
        }
    }

    /** Bank identity is part of the patch. Do not collapse banked catalog4 timbres into GM names. */
    fun resourceForProgram(program: Int, bankMsb: Int = 0, bankLsb: Int = 0): Int? {
        if (program !in 0..127) return null
        Catalog4SampleIndex.resourceForProgram(program, bankMsb, bankLsb)?.let { return it }
        if (bankMsb != 0 || bankLsb != 0) return null // Bank extensions come only from the generated catalog.
        legacyResourceByProgram[program]?.let { return it }
        val lowerMappedPrograms = legacyResourceByProgram.keys.count { it < program }
        return 21 + program - lowerMappedPrograms
    }

    fun pitchRangeForProgram(program: Int, bankMsb: Int = 0, bankLsb: Int = 0): IntRange? {
        val resourceId = resourceForProgram(program, bankMsb, bankLsb) ?: return null
        return when (resourceId) {
            in 0..127 -> Catalog3PitchRanges.forResource(resourceId)
            else -> Catalog4SampleIndex.pitchRange(resourceId)
        }
    }

    fun bankedProgramName(program: Int, bankMsb: Int, bankLsb: Int): String? {
        if (bankMsb == 0 && bankLsb == 0) return null
        val resourceId = Catalog4SampleIndex.resourceForProgram(program, bankMsb, bankLsb) ?: return null
        return resourceId.takeIf { it >= 128 }?.let(Catalog4SampleIndex::resourceName)
    }

    fun programForLegacyChannel(channel: Int): Int? =
        if (channel in 3..15 && channel - 3 <= 12) {
            legacyResourceByProgram.entries.firstOrNull { it.value == channel - 3 }?.key
        } else null

    fun catalogForResourceIds(resourceIds: List<Int>): Int = when {
        resourceIds.any { it >= 128 } -> SPARSE_CATALOG_ID
        resourceIds.any { it >= 21 } -> FULL_GM_CATALOG_ID
        resourceIds.any { it >= 13 } -> EXPANDED_CATALOG_ID
        else -> LEGACY_CATALOG_ID
    }

    /** Build from the final routed timeline so resource/key membership matches the uploaded MIDI. */
    /** Catalog1/2/3 planning API retained for old callers and compatibility checks. */
    fun plan(channels: List<MidiChannelInfo>): SampleResourcePlan {
        val ids = channels.flatMap(::resourcesForChannel).distinct().sorted()
        val catalog = catalogForResourceIds(ids)
        val hasProgramTimeline = channels.any { it.hasNotes && !it.isFm && !it.isPercussion && it.instrumentChanges.isNotEmpty() }
        return SampleResourcePlan(if (hasProgramTimeline && catalog < EXPANDED_CATALOG_ID) EXPANDED_CATALOG_ID else catalog, ids)
    }

    fun plan(channels: List<MidiChannelInfo>, notes: List<SampleNoteUse>, liveCh15: PcmTimbre? = null): SampleResourcePlan {
        val resourceIds = sortedSetOf<Int>()
        val sampleIds = sortedSetOf<Int>()
        var flags = 0
        // Live CH15 keyboard: every key of the timbre and of its automatic soft layer.
        liveCh15?.let { timbre ->
            for (id in listOfNotNull(timbre.resourceId, Catalog4SampleIndex.automaticLayer(timbre.resourceId, 1))) {
                require(Catalog4SampleIndex.containsResource(id)) { "Catalog4 resource $id is unavailable" }
                resourceIds += id
                sampleIds.addAll(Catalog4SampleIndex.allSampleIds(id).filterNot(bootResidentSampleIds::contains))
            }
        }
        for (note in notes) {
            if (note.channel == 16) {
                when (note.bankMsb to note.bankLsb) {
                    0 to 0 -> {
                        require(Catalog4SampleIndex.containsResource(131)) { "Catalog4 standard drum kit is unavailable" }
                        require(note.pitch in 35..81) { "GM drum note ${note.pitch} is outside the standard kit range" }
                        resourceIds += 131
                        flags = flags or PLAN_FLAG_GM_DRUMS
                    }
                    127 to 0 -> require(note.pitch in LEGACY_PERCUSSION_PADS) {
                        "Legacy percussion note ${note.pitch} is outside pads 36..43"
                    }
                    else -> throw IllegalArgumentException(
                        "Unsupported percussion bank ${note.bankMsb}/${note.bankLsb}")
                }
                // The GM kit and the 8 pads (42/43 = Woodblock/Taiko) are boot resident. During a song
                // bank 0 is the GM kit on every key; idle CH16 and bank 127 are the 8 pads.
                continue
            }
            if (note.channel in 1..2) continue
            val resolved = resolveMelodicNote(note)
            if (resolved.softLayer) flags = flags or PLAN_FLAG_SOFT_LAYERS
            resourceIds += resolved.resourceId
            sampleIds.addAll(resolved.sampleIds.filterNot(bootResidentSampleIds::contains))
        }
        // Channel summaries can contain silent instrument changes. Preserve their resources only
        // when there are actual notes; event-derived IDs above are authoritative for preload.
        if (notes.isEmpty()) for (channel in channels) resourceIds += resourcesForChannel(channel)
        require(resourceIds.size <= 32) { "This song requires more than 32 sample resources" }
        require(sampleIds.size <= 16383) { "This song exceeds catalog4 sample plan capacity" }
        return SampleResourcePlan(SPARSE_CATALOG_ID, resourceIds.toList(), sampleIds.toList(),
            sampleCrc32(sampleIds.toList()), flags)
    }

    /** True when [plan] can preload this melodic (CH3–CH15) note, including its automatic velocity layer. */
    fun isPlayable(note: SampleNoteUse): Boolean = try {
        resolveMelodicNote(note)
        true
    } catch (_: IllegalArgumentException) {
        false
    }

    private data class ResolvedNote(val resourceId: Int, val sampleIds: List<Int>, val softLayer: Boolean)

    private fun resolveMelodicNote(note: SampleNoteUse): ResolvedNote {
        val baseResourceId = resourceForProgram(note.program, note.bankMsb, note.bankLsb)
            ?: throw IllegalArgumentException("Unsupported bank/program ${note.bankMsb}/${note.bankLsb}/${note.program}")
        val softLayerId = Catalog4SampleIndex.automaticLayer(baseResourceId, note.velocity)
        val resourceId = softLayerId ?: baseResourceId
        val pitchRange = Catalog4SampleIndex.pitchRange(resourceId)
            ?: throw IllegalArgumentException("${Catalog4SampleIndex.resourceName(resourceId)} is absent from the installed catalog4 index")
        require(note.pitch in pitchRange) {
            "${Catalog4SampleIndex.resourceName(resourceId)} pitch ${note.pitch} is outside ${pitchRange.first}..${pitchRange.last}"
        }
        val keyRoots = if (Catalog4SampleIndex.hasPedalRoots(resourceId)) {
            val root = Catalog4SampleIndex.rootFor(resourceId, note.pitch)
                ?: throw IllegalArgumentException("Piano pitch ${note.pitch} is outside catalog4 root coverage")
            val pu = Catalog4SampleIndex.sampleId(resourceId, root, "PU")
                ?: throw IllegalArgumentException("Piano PU root $root is absent from catalog4 index")
            val pd = Catalog4SampleIndex.sampleId(resourceId, root, "PD")
                ?: throw IllegalArgumentException("Piano PD root $root is absent from catalog4 index")
            listOf(pu, pd)
        } else {
            val root = Catalog4SampleIndex.rootFor(resourceId, note.pitch)
                ?: throw IllegalArgumentException("${Catalog4SampleIndex.resourceName(resourceId)} has no usable root for pitch ${note.pitch}")
            listOf(Catalog4SampleIndex.sampleId(resourceId, root)
                ?: throw IllegalArgumentException("${Catalog4SampleIndex.resourceName(resourceId)} root $root is absent from catalog4 index"))
        }
        require(keyRoots.isNotEmpty() && keyRoots.all { it in 0..16383 }) {
            "Catalog4 sample index is missing a required root"
        }
        return ResolvedNote(resourceId, keyRoots, softLayerId != null)
    }

    /**
     * PCM timbres a user may assign to CH15: every catalog4 resource that a Program Change with
     * its own bank can select, excluding velocity-layer-only entries, the GM drum kit (its patch
     * aliases the piano) and pedal-rooted pianos, which need CH3's dedicated piano path.
     */
    fun pcmTimbreOptions(): List<PcmTimbreOption> = timbreOptions

    fun pcmTimbreOption(resourceId: Int): PcmTimbreOption? = timbreOptionsById[resourceId]

    private val timbreOptions: List<PcmTimbreOption> by lazy {
        Catalog4SampleIndex.patches().asSequence()
            .filter { !it.layerOnly && it.program in 0..127 }
            .filter { Catalog4SampleIndex.resourceForProgram(it.program, it.bankMsb, it.bankLsb) == it.resourceId }
            .filter { !Catalog4SampleIndex.hasPedalRoots(it.resourceId) }
            .filter { Catalog4SampleIndex.allSampleIds(it.resourceId).isNotEmpty() }
            .mapNotNull { patch ->
                val range = Catalog4SampleIndex.pitchRange(patch.resourceId) ?: return@mapNotNull null
                PcmTimbreOption(PcmTimbre(patch.resourceId, patch.program, patch.bankMsb, patch.bankLsb),
                    timbreName(patch), range)
            }
            .sortedWith(compareBy({ it.timbre.program }, { it.timbre.bankMsb }, { it.timbre.bankLsb }))
            .toList()
    }

    private val timbreOptionsById: Map<Int, PcmTimbreOption> by lazy {
        timbreOptions.associateBy { it.timbre.resourceId }
    }

    private fun timbreName(patch: Catalog4SampleIndex.Patch): String =
        if (patch.bankMsb == 0 && patch.bankLsb == 0) SmfParser.gmProgramDisplayName(patch.program)
        else "${patch.program + 1}. ${Catalog4SampleIndex.resourceName(patch.resourceId)}"

    /** CH15 live-keyboard plan: every key of [timbre] and of its automatic soft layer. */
    fun liveCh15Plan(timbre: PcmTimbre): SampleResourcePlan {
        val layer = Catalog4SampleIndex.automaticLayer(timbre.resourceId, 1)
        val resources = listOfNotNull(timbre.resourceId, layer).distinct().sorted()
        resources.forEach { require(Catalog4SampleIndex.containsResource(it)) { "Catalog4 resource $it is unavailable" } }
        val ids = resources.flatMap(Catalog4SampleIndex::allSampleIds).filterNot(bootResidentSampleIds::contains).distinct().sorted()
        return SampleResourcePlan(SPARSE_CATALOG_ID, resources, ids, sampleCrc32(ids), if (layer != null) PLAN_FLAG_SOFT_LAYERS else 0)
    }

    /** Full-range preload for a live keyboard before any note is released to the device. */
    fun livePlan(resourceId: Int): SampleResourcePlan {
        require(Catalog4SampleIndex.containsResource(resourceId)) { "Catalog4 resource $resourceId is unavailable" }
        if (resourceId == 131) return SampleResourcePlan(SPARSE_CATALOG_ID, listOf(131), emptyList(), 0L, PLAN_FLAG_GM_DRUMS)
        val allIds = Catalog4SampleIndex.allSampleIds(resourceId)
        require(allIds.isNotEmpty()) { "Catalog4 resource $resourceId has no key roots" }
        val ids = allIds.filterNot(bootResidentSampleIds::contains)
        return SampleResourcePlan(SPARSE_CATALOG_ID, listOf(resourceId), ids, sampleCrc32(ids), 0)
    }

    fun sampleCrc32(sampleIds: List<Int>): Long {
        require(sampleIds == sampleIds.distinct().sorted() && sampleIds.all { it in 0..16383 })
        val crc = CRC32()
        sampleIds.forEach { id -> crc.update(id and 0xff); crc.update((id ushr 8) and 0xff) }
        return crc.value
    }
}

/** A catalog4 PCM resource and the bank/program that selects it. Program uses MIDI's 0-based encoding. */
data class PcmTimbre(val resourceId: Int, val program: Int, val bankMsb: Int, val bankLsb: Int)

data class PcmTimbreOption(val timbre: PcmTimbre, val name: String, val pitchRange: IntRange)

data class SampleResourcePlan(
    val catalogId: Int,
    val resourceIds: List<Int>,
    val sampleIds: List<Int> = emptyList(),
    val sampleCrc32: Long = SampleResourceCatalog.sampleCrc32(sampleIds),
    val flags: Int = 0,
) {
    val wireIds: String get() = resourceIds.joinToString(",")
    val wireSampleIds: String get() = sampleIds.joinToString(",")
    val sampleCrc32Hex: String get() = sampleCrc32.toString(16).padStart(8, '0')

    init {
        require(catalogId in 1..16383)
        require(resourceIds.size <= 32 && resourceIds.all { it in 0..159 })
        require(resourceIds == resourceIds.distinct().sorted() && resourceIds.all { it >= 0 })
        require(sampleIds.size <= 16383 && sampleIds.all { it in 0..16383 })
        require(sampleIds == sampleIds.distinct().sorted())
        require(sampleCrc32 in 0..0xffffffffL && sampleCrc32 == SampleResourceCatalog.sampleCrc32(sampleIds))
        require(flags in 0..127)
    }
}

/** Match the FPGA's full manifest identity, including the sparse sample set and plan flags. */
fun resourceStatusMatches(
    requestedMusicId: String, plan: SampleResourcePlan, state: String,
    reportedMusicId: String, reportedCatalogId: Int, reportedIds: String,
    reportedSampleCount: Int = -1, reportedSampleCrc32: Long = -1L,
    reportedPlanFlags: Int = -1,
): Boolean = state == "ready" && requestedMusicId.isNotBlank() &&
    reportedMusicId == requestedMusicId && reportedCatalogId == plan.catalogId &&
    parseResourceIds(reportedIds) == plan.resourceIds && reportedIds == plan.wireIds &&
    (plan.catalogId != SampleResourceCatalog.SPARSE_CATALOG_ID ||
        (reportedSampleCount == plan.sampleIds.size && reportedSampleCrc32 == plan.sampleCrc32 &&
            reportedPlanFlags == plan.flags))

fun parseResourceIds(value: String): List<Int>? {
    if (value.isEmpty()) return emptyList()
    val parts = value.split(',')
    if (parts.any { it.isEmpty() || (it.length > 1 && it[0] == '0') }) return null
    val parsed = parts.map { it.toIntOrNull() ?: return null }
    return parsed.takeIf { it.all { id -> id >= 0 } && it == it.distinct().sorted() }
}
