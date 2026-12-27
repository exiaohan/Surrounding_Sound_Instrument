package com.example.fpgacontroller.midi

/** A user-displayable parse/validation error for an unsupported or malformed Standard MIDI File. */
class MidiParseException(message: String, cause: Throwable? = null) : IllegalArgumentException(message, cause)

/** Serialized MIDI upload file. Extended/system MIDI events use the indexed FPM3 container. */
data class Fpm2Music(
    val payload: ByteArray,
    val eventCount: Int,
    val durationUs: Long,
    val requiresFpm3: Boolean = false,
)

/** One instrument selection on a channel. Program numbers use MIDI's 0-based encoding. */
data class MidiInstrumentChange(
    val timeUs: Long,
    val program: Int,
    val bankMsb: Int,
    val bankLsb: Int,
    val name: String,
    val displayName: String,
    /** True for the baseline instrument, including a first Program Change before any notes. */
    val isInitial: Boolean,
)

/** Instrument summary for a MIDI channel. Channel numbers are 1–16; channel 10 is percussion. */
data class MidiChannelInfo(
    val channel: Int,
    val isPercussion: Boolean,
    val hasNotes: Boolean,
    val instrumentChanges: List<MidiInstrumentChange>,
    /** Actual fixed sample voice or DX7 preset used after hardware routing. */
    val routedVoiceName: String? = null,
    val isFm: Boolean = false,
) {
    val instrument: MidiInstrumentChange get() = instrumentChanges.last()
}

data class MidiMetaEvent(val trackIndex: Int, val type: Int, val tick: Long, val data: ByteArray)

data class ParsedSmf(
    val music: Fpm2Music,
    val channels: List<MidiChannelInfo>,
    val format: Int = 0,
    val trackCount: Int = 1,
    val sequenceNames: List<String> = emptyList(),
    val selectedSequence: Int = 0,
    val metaEvents: List<MidiMetaEvent> = emptyList(),
    /** Actual 1-based source channel to destination channel mapping for hardware routing. */
    val channelMapping: Map<Int, Int> = emptyMap(),
    val routingNotice: String? = null,
    /** Note Ons on the routed hardware channels, used for exact catalog4 preload planning. */
    val sampleNoteUses: List<SampleNoteUse> = emptyList(),
    /** True when a source routed to output CH15 selects its timbre with a Program Change. */
    val ch15ScoreProgram: Boolean = false,
    /** Every used device channel in order, with its sources and conversion changes. */
    val deviceChannels: List<DeviceChannelSummary> = emptyList(),
    /** Source parts omitted because they exceed the device channels. */
    val omittedParts: List<OmittedPart> = emptyList(),
    /** CH15 timbre selected for live keyboard play because the score has no CH15 part. */
    val liveCh15: PcmTimbre? = null,
    /** Sounding windows per 1-based output channel, for highlighting during playback. */
    val channelActivity: Map<Int, LongArray> = emptyMap(),
)

data class SampleNoteUse(val channel: Int, val program: Int, val bankMsb: Int, val bankLsb: Int,
                         val pitch: Int, val velocity: Int)

/** Parses SMF format 0/1/2 with PPQN or SMPTE timing and serializes MIDI 1.0 messages. */
object SmfParser {
    /** Current device limit (2 MiB); devices report theirs in /api/info, older firmware less. */
    const val MAX_PAYLOAD_BYTES: Int = 2_097_152
    const val HEADER_SIZE: Int = 24
    const val RECORD_SIZE: Int = 12
    const val FPM3_RECORD_SIZE: Int = 16
    const val MAX_DURATION_US: Long = 21_600_000_000L
    const val MAX_INPUT_BYTES: Int = 10 * 1024 * 1024
    const val MAX_METADATA_EVENTS: Int = 100_000
    private const val MAX_FPM2_EVENTS = (MAX_PAYLOAD_BYTES - HEADER_SIZE) / RECORD_SIZE
    private const val MAX_FPM3_EVENTS = (MAX_PAYLOAD_BYTES - HEADER_SIZE) / (FPM3_RECORD_SIZE + 1)
    // Parsing accepts more events than fit on the device: conversion and PayloadFit reduce
    // controllers first, and the final container size is checked afterwards.
    private const val MAX_PARSE_EVENTS = 400_000
    private const val MAX_TRACK_NAME_CHARACTERS = 128
    private val STATEFUL_PARAMETER_CONTROLLERS = setOf(6, 38, 96, 97, 98, 99, 100, 101)

    private const val DEFAULT_TEMPO_US_PER_QUARTER = 500_000L
    /** Voices per FM output channel (CH1 and CH2 each have 32 on the 138K). */
    private const val FM_CHANNEL_POLYPHONY = 32

    /**
     * Parses a complete Standard MIDI File. Channel messages use the compact FPM2 container.
     * SysEx, system-common and realtime messages are preserved byte-for-byte in FPM3 events.
     * File metadata affects scheduling where appropriate and is never sent to the MIDI device.
     */
    @JvmStatic
    fun parse(smfBytes: ByteArray): Fpm2Music {
        return parseDetailed(smfBytes).music
    }

    /** Parses the upload payload and summarizes instruments in the merged playback timeline. */
    @JvmStatic
    fun parseDetailed(smfBytes: ByteArray, sequenceIndex: Int = 0): ParsedSmf {
        try {
            if (smfBytes.size > MAX_INPUT_BYTES) fail("MIDI file exceeds the 10 MiB input limit")
            return parseInternal(unwrapRmid(smfBytes), sequenceIndex, inspectionOnly = false)
        } catch (e: MidiParseException) {
            throw e
        } catch (e: ArithmeticException) {
            throw MidiParseException("MIDI timing exceeds supported bounds", e)
        } catch (e: IndexOutOfBoundsException) {
            throw MidiParseException("Truncated or malformed MIDI file", e)
        }
    }

    /**
     * Parses and routes musical channels to the 138K sample engine (MIDI channels 3–16).
     * [ch15Override] replaces the score-assigned PCM timbre on output CH15; null keeps the score's.
     * [mode] chooses whether PCM samples or the two FM channels are filled first.
     */
    @JvmStatic
    @JvmOverloads
    fun parseForSampleChannels(
        smfBytes: ByteArray,
        sequenceIndex: Int = 0,
        ch15Override: PcmTimbre? = null,
        mode: RoutingMode = RoutingMode.PCM_LEAD,
    ): ParsedSmf {
        try {
            if (smfBytes.size > MAX_INPUT_BYTES) fail("MIDI file exceeds the 10 MiB input limit")
            return parseInternal(unwrapRmid(smfBytes), sequenceIndex, inspectionOnly = false,
                routeSampleChannels = true, ch15Override = ch15Override, mode = mode)
        } catch (e: MidiParseException) {
            throw e
        } catch (e: ArithmeticException) {
            throw MidiParseException("MIDI timing exceeds supported bounds", e)
        } catch (e: IndexOutOfBoundsException) {
            throw MidiParseException("Truncated or malformed MIDI file", e)
        }
    }

    /** Human-readable GM program label for routing notices and UI selection. */
    @JvmStatic
    fun gmProgramDisplayName(program: Int): String =
        if (program in GM_PROGRAM_NAMES_ZH.indices) "${program + 1}. ${GM_PROGRAM_NAMES_ZH[program]}" else ""

    /** Reads names for an SMF2 chooser without applying upload-size limits to every pattern. */
    @JvmStatic
    fun inspectSequenceNames(smfBytes: ByteArray): List<String> {
        try {
            if (smfBytes.size > MAX_INPUT_BYTES) fail("MIDI file exceeds the 10 MiB input limit")
            val inspected = parseInternal(unwrapRmid(smfBytes), sequenceIndex = 0, inspectionOnly = true)
            return inspected.sequenceNames
        } catch (e: MidiParseException) {
            throw e
        } catch (e: ArithmeticException) {
            throw MidiParseException("MIDI timing exceeds supported bounds", e)
        } catch (e: IndexOutOfBoundsException) {
            throw MidiParseException("Truncated or malformed MIDI file", e)
        }
    }

    private fun parseInternal(
        bytes: ByteArray,
        sequenceIndex: Int,
        inspectionOnly: Boolean,
        routeSampleChannels: Boolean = false,
        ch15Override: PcmTimbre? = null,
        mode: RoutingMode = RoutingMode.PCM_LEAD,
    ): ParsedSmf {
        val reader = Reader(bytes, 0, bytes.size)
        reader.expectAscii("MThd", "Missing SMF header")
        val headerLength = reader.u32("Truncated SMF header length")
        if (headerLength < 6L) fail("SMF header length must be at least 6 bytes")
        if (headerLength - 6L > reader.remaining.toLong()) fail("SMF header extension exceeds input bounds")

        val format = reader.u16("Truncated SMF format")
        val trackCount = reader.u16("Truncated SMF track count")
        val division = reader.u16("Truncated SMF time division")
        if (format !in 0..2) fail("Only SMF formats 0, 1, and 2 are supported")
        if (trackCount == 0 || (format == 0 && trackCount != 1)) {
            fail("SMF format 0 must have one track; other formats need at least one")
        }
        if (division and 0x8000 != 0) {
            val frameCode = (division ushr 8).toByte().toInt()
            if (frameCode !in setOf(-24, -25, -29, -30) || division and 0xff == 0) {
                fail("Invalid SMPTE time division")
            }
        } else if (division == 0) fail("PPQN division must be greater than zero")
        reader.skip((headerLength - 6L).toInt())

        if ((format == 2 && sequenceIndex !in 0 until trackCount) ||
            (format != 2 && sequenceIndex != 0)
        ) fail("Selected MIDI sequence is out of range")

        val tracks = ArrayList<Track>(trackCount)
        var remainingEventCapacity = MAX_PARSE_EVENTS
        var remainingMetadataCapacity = MAX_METADATA_EVENTS
        while (reader.remaining > 0) {
            if (reader.remaining < 8) fail("Truncated MIDI chunk header")
            val chunkId = reader.ascii(4, "Truncated MIDI chunk ID")
            val length = reader.u32("Truncated MTrk length")
            if (length > Int.MAX_VALUE || length > reader.remaining.toLong()) {
                fail("MIDI chunk exceeds the input bounds")
            }
            if (chunkId == "MTrk") {
                if (tracks.size >= trackCount) fail("More MTrk chunks than declared in the SMF header")
                val collectTrack = !inspectionOnly && (format != 2 || tracks.size == sequenceIndex)
                val trackCapacity = when {
                    !collectTrack -> Int.MAX_VALUE
                    format == 2 -> MAX_PARSE_EVENTS
                    else -> remainingEventCapacity
                }
                val metadataCapacity = if (collectTrack) {
                    if (format == 2) MAX_METADATA_EVENTS else remainingMetadataCapacity
                } else Int.MAX_VALUE
                val track = parseTrack(bytes, reader.position, length.toInt(), tracks.size, trackCapacity, metadataCapacity, collectTrack)
                if (format != 2) remainingEventCapacity -= track.midiEventCount
                if (collectTrack && format != 2) remainingMetadataCapacity -= track.metadataEventCount
                tracks += track
            }
            reader.skip(length.toInt())
        }
        if (tracks.size != trackCount) fail("SMF track count does not match its declared chunks")

        val names = if (format == 2) tracks.mapIndexed { index, track ->
            track.name?.takeIf(String::isNotBlank) ?: "序列 ${index + 1}"
        } else emptyList()
        if (inspectionOnly) {
            return ParsedSmf(Fpm2Music(ByteArray(0), 0, 0), emptyList(), format, trackCount, names, sequenceIndex)
        }

        val selectedTracks = if (format == 2) listOf(tracks[sequenceIndex]) else tracks
        val merged = selectedTracks.flatMap { it.events }.sortedWith(
            compareBy<TimedEvent>({ it.tick }, { it.trackIndex }, { it.sequence }),
        )
        // Track names such as "FM Bass" or "DX7 E.Piano" ask for the FM engine on that track's channels.
        val fmRequested = selectedTracks.filter { track -> track.name?.let(FM_TRACK_NAME::containsMatchIn) == true }
            .flatMap { track -> track.events.mapNotNull { (it.marker as? LongArrayMarker.Channel)?.let { m -> m.bytes[0].toInt() and 0x0f } } }
            .toSet()
        val converted = convertTimeline(merged, division, routeSampleChannels, ch15Override, fmRequested, mode)
        val durationUs = converted.durationUs
        if (durationUs > MAX_DURATION_US) fail("MIDI duration exceeds the six-hour limit")

        fun payloadSize(events: List<TimedChannelEvent>): Long = if (converted.requiresFpm3) {
            HEADER_SIZE.toLong() + events.size.toLong() * FPM3_RECORD_SIZE + events.sumOf { it.bytes.size.toLong() }
        } else {
            HEADER_SIZE.toLong() + events.size.toLong() * RECORD_SIZE
        }
        // A song over the single-song size keeps every note; only repeated or dense controller
        // values are reduced until it fits.
        val fitted = PayloadFit.fit(converted.midiEvents) { events ->
            payloadSize(events) <= MAX_PAYLOAD_BYTES && (!converted.requiresFpm3 || events.size <= MAX_FPM3_EVENTS)
        }
        val timed = if (fitted.events === converted.midiEvents) converted else converted.copy(
            midiEvents = fitted.events,
            routingNotice = listOfNotNull(converted.routingNotice, PayloadFit.notice(fitted)).joinToString(" ").ifEmpty { null },
        )
        val eventCount = timed.midiEvents.size
        val outputSize = payloadSize(timed.midiEvents)
        if ((timed.requiresFpm3 && eventCount > MAX_FPM3_EVENTS) || outputSize > MAX_PAYLOAD_BYTES) {
            fail("曲目转换后有 $eventCount 条演奏指令（约 ${(outputSize + 1023) / 1024} KB），" +
                "超过设备单曲 ${MAX_PAYLOAD_BYTES / 1024} KB 的上限。")
        }

        val payload = ByteArray(outputSize.toInt())
        val out = Writer(payload)
        out.ascii(if (timed.requiresFpm3) "FPM3" else "FPM2")
        out.u16(if (timed.requiresFpm3) 3 else 2)
        out.u16(HEADER_SIZE)
        out.u32(eventCount.toLong())
        out.u64(durationUs)
        out.u32(0)
        if (timed.requiresFpm3) {
            val dataOffset = HEADER_SIZE + eventCount * FPM3_RECORD_SIZE
            var nextOffset = dataOffset
            for (event in timed.midiEvents) {
                out.u64(event.timeUs)
                out.u32(nextOffset.toLong())
                out.u32(event.bytes.size.toLong())
                nextOffset += event.bytes.size
            }
            for (event in timed.midiEvents) out.bytes(event.bytes)
        } else {
            for (event in timed.midiEvents) {
                out.u64(event.timeUs)
                out.u8(event.bytes.size)
                out.u8(event.bytes[0].toInt() and 0xFF)
                out.u8(event.bytes.getOrElse(1) { 0 }.toInt() and 0xFF)
                out.u8(event.bytes.getOrElse(2) { 0 }.toInt() and 0xFF)
            }
        }
        val music = Fpm2Music(payload, eventCount, durationUs, timed.requiresFpm3)
        return ParsedSmf(
            music, timed.channels, format, trackCount, names, sequenceIndex,
            selectedTracks.flatMap { it.metaEvents }, timed.channelMapping,
            listOfNotNull(
                selectedTracks.sumOf { it.clampedDataBytes }.takeIf { it > 0 }?.let { "已按最大值 127 读取 ${it} 个超出范围的数值。" },
                timed.routingNotice,
            ).joinToString(" ").ifEmpty { null },
            timed.sampleNoteUses, timed.ch15ScoreProgram,
            timed.deviceChannels.toSortedMap().values.toList(), timed.omittedParts, timed.liveCh15,
            ChannelActivity.windows(timed.midiEvents),
        )
    }

    private fun parseTrack(
        bytes: ByteArray,
        offset: Int,
        length: Int,
        trackIndex: Int,
        maxMidiEvents: Int,
        maxMetadataEvents: Int,
        collectEvents: Boolean,
    ): Track {
        val r = Reader(bytes, offset, offset + length)
        val events = ArrayList<TimedEvent>()
        var tick = 0L
        var sequence = 0
        var runningStatus = 0
        var clampedDataBytes = 0
        var sawEot = false
        var midiEventCount = 0
        var metadataEventCount = 0
        var trackName: String? = null
        val metaEvents = ArrayList<MidiMetaEvent>()

        while (r.remaining > 0) {
            val delta = r.vlq("delta time")
            tick = checkedAdd(tick, delta.toLong(), "Track tick position overflows")
            if (r.remaining == 0) fail("Track ends after a delta time without an event")

            var first = r.peekU8()
            var status: Int
            if (first < 0x80) {
                if (runningStatus !in 0x80..0xEF) fail("Running status used without a channel status")
                status = runningStatus
            } else {
                status = r.u8("Truncated MIDI event")
                first = -1
            }

            when {
                status in 0x80..0xEF -> {
                    runningStatus = status
                    val dataLength = if (status in 0xC0..0xDF) 1 else 2
                    val data = if (collectEvents) IntArray(dataLength) else null
                    for (i in 0 until dataLength) {
                        val value = if (i == 0 && first >= 0) r.u8("Truncated running-status event")
                        else r.u8("Truncated channel event")
                        // Some editors write 0xFF for "maximum" (e.g. CC7 FF). The byte still
                        // occupies its data slot, so keep the stream aligned and read it as 127.
                        // A truly misaligned track still fails at its end-of-track check.
                        if (value >= 0x80) clampedDataBytes++
                        if (data != null) data[i] = minOf(value, 0x7F)
                    }
                    if (collectEvents && midiEventCount + 1 > maxMidiEvents) {
                        fail("MIDI 指令过多，超出可处理的范围。")
                    }
                    if (collectEvents) {
                        val channelData = data ?: error("Channel data was not captured")
                        val message = ByteArray(dataLength + 1)
                        message[0] = status.toByte()
                        for (i in channelData.indices) message[i + 1] = channelData[i].toByte()
                        events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.Channel(message))
                        midiEventCount++
                    }
                }

                status == 0xFF -> {
                    // Meta events cancel running status in SMF. Their payload is never emitted.
                    runningStatus = 0
                    val type = r.u8("Truncated meta event type")
                    val metaLength = r.vlq("meta event length")
                    if (metaLength > r.remaining) fail("Meta event exceeds its track bounds")
                    if (collectEvents) {
                        if (metadataEventCount >= maxMetadataEvents) fail("MIDI metadata event limit exceeded")
                        metadataEventCount++
                    }
                    when (type) {
                        0x2F -> {
                            if (metaLength != 0) fail("End-of-track meta event must have zero length")
                            sawEot = true
                            if (collectEvents) events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.EndOfTrack)
                            if (r.remaining != 0) fail("End-of-track must be the last event in its track")
                        }
                        0x51 -> {
                            if (metaLength != 3) fail("Set-tempo meta event must contain exactly 3 bytes")
                            val tempo = (r.u8("Truncated tempo") shl 16) or
                                (r.u8("Truncated tempo") shl 8) or r.u8("Truncated tempo")
                            if (tempo == 0) fail("Tempo must be greater than zero")
                            val data = byteArrayOf((tempo ushr 16).toByte(), (tempo ushr 8).toByte(), tempo.toByte())
                            if (collectEvents) {
                                metaEvents += MidiMetaEvent(trackIndex, type, tick, data)
                                events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.Tempo(tempo.toLong()))
                            }
                        }
                        else -> {
                            val keepName = type == 0x03 && trackName == null
                            val keepData = collectEvents || keepName
                            val data = if (keepData) ByteArray(metaLength) else null
                            if (data != null) repeat(metaLength) { data[it] = r.u8("Truncated meta event payload").toByte() }
                            else r.skip(metaLength)
                            if (collectEvents) metaEvents += MidiMetaEvent(trackIndex, type, tick, data ?: ByteArray(0))
                            if (keepName && data != null) {
                                trackName = data.toString(Charsets.UTF_8)
                                    .filterNot { it.isISOControl() }
                                    .trim()
                                    .take(MAX_TRACK_NAME_CHARACTERS)
                            }
                        }
                    }
                    if (collectEvents && type == 0x2F) metaEvents += MidiMetaEvent(trackIndex, type, tick, ByteArray(0))
                    if (type == 0x2F) break
                }

                status == 0xF0 || status == 0xF7 -> {
                    // SysEx bytes are opaque: retain vendor/manufacturer payload, split-packet
                    // termination, and escaped messages exactly as stored in this SMF event.
                    runningStatus = 0
                    val sysexLength = r.vlq("SysEx event length")
                    if (sysexLength > r.remaining) fail("SysEx event exceeds its track bounds")
                    if (collectEvents) {
                        val wire = ByteArray(sysexLength + if (status == 0xF0) 1 else 0)
                        var offset = 0
                        if (status == 0xF0) wire[offset++] = status.toByte()
                        repeat(sysexLength) { wire[offset + it] = r.u8("Truncated SysEx event").toByte() }
                        if (wire.isNotEmpty()) {
                            events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.System(wire, opaqueStatus = status))
                            midiEventCount++
                        }
                    } else {
                        r.skip(sysexLength)
                    }
                }
                status in 0xF1..0xF6 -> {
                    runningStatus = 0
                    val dataLength = when (status) {
                        0xF1, 0xF3 -> 1
                        0xF2 -> 2
                        else -> 0 // F4/F5 are reserved; preserve the single status byte.
                    }
                    val wire = if (collectEvents) ByteArray(dataLength + 1) else null
                    if (wire != null) wire[0] = status.toByte()
                    for (index in 0 until dataLength) {
                        val value = r.u8("Truncated system-common message")
                        if (value >= 0x80) fail("System-common data bytes must be below 128")
                        if (wire != null) wire[index + 1] = value.toByte()
                    }
                    if (wire != null) {
                        events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.System(wire))
                        midiEventCount++
                    }
                }
                status in 0xF8..0xFE -> {
                    // Realtime status bytes may occur between messages that use running status.
                    if (collectEvents) {
                        events += TimedEvent(tick, trackIndex, sequence++, LongArrayMarker.System(byteArrayOf(status.toByte())))
                        midiEventCount++
                    }
                }
                else -> fail("Unsupported system MIDI status 0x${status.toString(16)}")
            }
            if (collectEvents && midiEventCount > maxMidiEvents) fail("MIDI 指令过多，超出可处理的范围。")
        }
        if (!sawEot) fail("Track ${trackIndex + 1} is missing its end-of-track event")
        return Track(events, midiEventCount, trackName, metaEvents, metadataEventCount, clampedDataBytes)
    }

    private fun convertTimeline(
        events: List<TimedEvent>,
        division: Int,
        routeSampleChannels: Boolean,
        ch15Override: PcmTimbre?,
        fmRequested: Set<Int> = emptySet(),
        mode: RoutingMode = RoutingMode.PCM_LEAD,
    ): ConvertedTimeline {
        var currentTick = 0L
        var tempo = DEFAULT_TEMPO_US_PER_QUARTER
        var remainder = 0L
        var timeUs = 0L
        var durationUs = 0L
        val midiEvents = ArrayList<TimedChannelEvent>()
        val channelStates = Array(16) { ChannelState() }
        val smpte = division and 0x8000 != 0
        val ticksPerBeat = division and 0x7fff
        val frameCode = (division ushr 8).toByte().toInt()
        val (fpsNumerator, fpsDenominator) = when (frameCode) {
            -24 -> 24L to 1L
            -25 -> 25L to 1L
            -29 -> 30_000L to 1_001L
            -30 -> 30L to 1L
            else -> 30L to 1L // The header validator rejects other frame codes.
        }
        val smpteTickNumerator = 1_000_000L * fpsDenominator
        val smpteTickDenominator = fpsNumerator * (division and 0xff)
        var requiresFpm3 = false

        for (event in events) {
            val deltaTicks = event.tick - currentTick
            if (deltaTicks < 0) fail("Merged MIDI event times are not monotonic")
            val numerator = checkedAdd(
                checkedMultiply(deltaTicks, if (smpte) smpteTickNumerator else tempo, "MIDI time conversion overflows"),
                remainder,
                "MIDI time conversion overflows",
            )
            val denominator = if (smpte) smpteTickDenominator else ticksPerBeat.toLong()
            val deltaUs = numerator / denominator
            remainder = numerator % denominator
            timeUs = checkedAdd(timeUs, deltaUs, "MIDI duration overflows")
            if (timeUs > MAX_DURATION_US) fail("MIDI duration exceeds the six-hour limit")
            currentTick = event.tick

            when (val marker = event.marker) {
                is LongArrayMarker.Tempo -> if (!smpte) tempo = marker.microsecondsPerQuarter
                is LongArrayMarker.Channel -> {
                    midiEvents += TimedChannelEvent(timeUs, marker.bytes)
                    updateChannelSummary(channelStates, timeUs, marker.bytes)
                    if (marker.bytes.size == 3 && marker.bytes[0].toInt() and 0xF0 == 0xB0 &&
                        (marker.bytes[1].toInt() and 0x7f) in STATEFUL_PARAMETER_CONTROLLERS
                    ) requiresFpm3 = true
                }
                is LongArrayMarker.System -> {
                    midiEvents += TimedChannelEvent(timeUs, marker.bytes, marker.opaqueStatus)
                    requiresFpm3 = true
                }
                LongArrayMarker.EndOfTrack -> durationUs = maxOf(durationUs, timeUs)
            }
        }
        val routing = if (routeSampleChannels) {
            // Global GS/universal setup the device ignores would otherwise block re-routing.
            val setup = SetupSysEx.removeUnsupported(midiEvents)
            midiEvents.clear()
            midiEvents.addAll(setup.events)
            val routed = routeWithinCapacity(midiEvents, channelStates, fmRequested, mode)
            val withSetupNotice = SetupSysEx.notice(setup)?.let { setup ->
                routed.copy(notice = listOfNotNull(routed.notice, setup).joinToString(" "))
            } ?: routed
            finishSampleRouting(midiEvents, channelStates, withSetupNotice, ch15Override)
        } else ChannelRouting(emptyMap(), null, emptySet(), emptyMap(), false, emptyMap(), emptyList())
        val percussionSummaryChannel = if (routeSampleChannels) 15 else 9
        val channels = channelStates.mapIndexedNotNull { index, state ->
            if (!state.touched) null else {
                if (state.changes.isEmpty()) state.addChange(0L, index == percussionSummaryChannel, index in routing.fmTargets)
                MidiChannelInfo(index + 1, index == percussionSummaryChannel, state.hasNotes, state.changes.toList(),
                    if (index in routing.fmTargets) state.changes.lastOrNull()?.displayName ?: routing.voiceNames[index]
                    else routing.voiceNames[index], index in routing.fmTargets)
            }
        }
        val sampleNoteUses = if (routeSampleChannels) collectSampleNoteUses(midiEvents) else emptyList()
        // After routing, only what is actually sent decides the container. Conversion reduces
        // RPN/NRPN to self-contained RPN 0 blocks that the seekable FPM2 container replays safely,
        // so only system messages still need FPM3 (which disables seeking).
        val needsFpm3 = if (!routeSampleChannels) requiresFpm3 else midiEvents.any { event ->
            event.opaqueSystem || (event.bytes[0].toInt() and 0xff) >= 0xf0
        }
        return ConvertedTimeline(midiEvents, durationUs, channels, needsFpm3, routing.mapping, routing.notice, sampleNoteUses,
            routing.ch15ScoreProgram, routing.channels, routing.omitted, routing.liveCh15)
    }

    private fun collectSampleNoteUses(events: List<TimedChannelEvent>): List<SampleNoteUse> {
        val programs = IntArray(16)
        val msb = IntArray(16)
        val lsb = IntArray(16)
        val result = ArrayList<SampleNoteUse>()
        for (event in events) {
            val bytes = event.bytes
            val status = bytes.firstOrNull()?.toInt()?.and(0xff) ?: continue
            if (status !in 0x80..0xef) continue
            val channel = status and 0x0f
            val command = status and 0xf0
            val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            val data2 = bytes.getOrElse(2) { 0 }.toInt() and 0x7f
            when {
                command == 0xb0 && data1 == 0 -> msb[channel] = data2
                command == 0xb0 && data1 == 32 -> lsb[channel] = data2
                command == 0xc0 -> programs[channel] = data1
                isNoteOn(bytes) && channel !in 0..1 && channel != 15 -> result += SampleNoteUse(
                    channel + 1, programs[channel], msb[channel], lsb[channel], data1, data2)
                isNoteOn(bytes) && channel == 15 -> result += SampleNoteUse(
                    channel + 1, 0, msb[channel], lsb[channel], data1, data2)
            }
        }
        return result
    }

    /**
     * Steps after channel routing: controller conversion first (soft pedal changes velocities,
     * which select automatic layers), then the user's CH15 timbre, so note uses match the upload.
     */
    private fun finishSampleRouting(
        events: MutableList<TimedChannelEvent>,
        states: Array<ChannelState>,
        routing: ChannelRouting,
        ch15Override: PcmTimbre?,
    ): ChannelRouting {
        val conversion = CcConversion.convert(events)
        // Out-of-range PCM notes move by octaves into the routed timbre's sampled range.
        val fitted = OctaveFit.apply(conversion.events)
        events.clear()
        events.addAll(fitted.events)
        val option = ch15Override?.let { requested ->
            SampleResourceCatalog.pcmTimbreOption(requested.resourceId)?.takeIf { it.timbre == requested }
                ?: fail("所选 CH15 音色不在已安装的音色目录中。")
        }
        var ch15Removed = 0
        // A CH15 part means notes on CH15; setup messages alone leave it free for a live keyboard.
        val overrideNotice = option?.takeIf { events.any { channelOf(it) == Channel15Override.OUTPUT_CHANNEL && isNoteOn(it.bytes) } }?.let {
            val rewritten = Channel15Override.apply(events, it.timbre)
            ch15Removed = rewritten.removedNotes
            events.clear()
            events.addAll(rewritten.events)
            states[Channel15Override.OUTPUT_CHANNEL] = channelSummary(events, Channel15Override.OUTPUT_CHANNEL)
            Channel15Override.notice(it.name, rewritten.removedNotes, rewritten.shiftedNotes)
        }
        val voiceNames = if (overrideNotice != null && option != null) {
            routing.voiceNames + (Channel15Override.OUTPUT_CHANNEL to option.name)
        } else routing.voiceNames
        // No CH15 part: select the timbre at the song start so an external keyboard on CH15
        // plays it; the planner preloads its full range.
        val live = option?.takeIf { overrideNotice == null }
        val liveNotice = live?.let {
            events.addAll(0, Channel15Override.selection(0L, it.timbre))
            "曲谱未使用CH15：已预载${it.name}，播放开始后可用外接键盘在CH15演奏。"
        }
        val notice = listOfNotNull(routing.notice, conversion.stats.notice, OctaveFit.notice(fitted), overrideNotice, liveNotice)
            .joinToString(" ")
        return routing.copy(notice = notice.ifEmpty { null }, voiceNames = voiceNames,
            channels = DeviceChannels.withNoteChanges(routing.channels, fitted, ch15Removed), liveCh15 = live?.timbre)
    }

    private fun channelSummary(events: List<TimedChannelEvent>, channel: Int): ChannelState {
        val states = Array(16) { ChannelState() }
        for (event in events) {
            if (channelOf(event) == channel) updateChannelSummary(states, event.timeUs, event.bytes, percussionChannel = 15)
        }
        return states[channel]
    }

    private class PartCapacityException : RuntimeException()

    /**
     * Routes the song; when its melodic parts exceed the device channels, omits the source part
     * with the fewest notes and retries until the rest fit. When two or more parts were omitted,
     * each is then tried again (fewest notes first) and kept if the song still fits, because an
     * earlier omission may have become unnecessary. Omitted parts are reported.
     */
    private fun routeWithinCapacity(
        events: MutableList<TimedChannelEvent>,
        states: Array<ChannelState>,
        fmRequested: Set<Int>,
        mode: RoutingMode,
    ): ChannelRouting {
        val original = events.toList()
        val noteCounts = original.filter { !it.opaqueSystem && isNoteOn(it.bytes) && channelOf(it) != 9 }
            .groupingBy { channelOf(it)!! }.eachCount()
        fun without(excluded: Set<Int>) = original.filter { channelOf(it) == null || channelOf(it) !in excluded }
        fun fits(excluded: Set<Int>): Boolean = try {
            routeForSampleEngine(without(excluded).toMutableList(), Array(16) { ChannelState() }, fmRequested, mode)
            true
        } catch (_: PartCapacityException) {
            false
        }
        val excluded = sortedSetOf<Int>()
        while (!fits(excluded)) {
            val smallest = noteCounts.entries.filter { it.key !in excluded }
                .minWithOrNull(compareBy({ it.value }, { -it.key }))
                ?: fail("MIDI 超过可用音色声道，且没有声部可以安全共用；请减少或整理曲目声部。")
            excluded += smallest.key
        }
        if (excluded.size >= 2) {
            for (channel in excluded.sortedWith(compareBy({ noteCounts.getValue(it) }, { -it }))) {
                if (fits(excluded - channel)) excluded -= channel
            }
        }
        events.clear()
        events.addAll(without(excluded))
        val routing = routeForSampleEngine(events, states, fmRequested, mode)
        if (excluded.isEmpty()) return routing
        val notice = "声部多于可用声道，已省略：" +
            excluded.joinToString("、") { "源CH${it + 1}（${noteCounts.getValue(it)}个音符）" } + "。"
        return routing.copy(notice = listOfNotNull(routing.notice, notice).joinToString(" "),
            omitted = excluded.map { OmittedPart(it + 1, noteCounts.getValue(it)) })
    }

    /**
     * CH1/2 are dynamic DX7 voices, CH3–15 fixed samples, CH16 is percussion. [RoutingMode.PCM_LEAD]
     * fills PCM first and uses FM as the last resort; [RoutingMode.FM_LEAD] first offers the FM
     * channels to the parts with the most notes, then routes the rest exactly as PCM_LEAD does.
     */
    private fun routeForSampleEngine(
        events: MutableList<TimedChannelEvent>,
        states: Array<ChannelState>,
        fmRequested: Set<Int> = emptySet(),
        mode: RoutingMode = RoutingMode.PCM_LEAD,
    ): ChannelRouting {
        val firstChannelEvent = events.indexOfFirst { channelOf(it) != null }.let { if (it < 0) events.size else it }
        events.forEachIndexed { index, event ->
            if (event.opaqueSystem && (!isKnownGlobalReset(event) || index >= firstChannelEvent)) {
                fail("曲目含无法识别的系统信息，无法确定它属于哪个声部，不能安全重排。")
            }
        }
        val present = events.mapNotNull(::channelOf).toSortedSet()
        if (present.isEmpty()) return ChannelRouting(emptyMap(), null, emptySet(), emptyMap(), false, emptyMap(), emptyList())
        val info = present.associateWith { source -> sourceProgramInfo(events, source) }
        val mapping = IntArray(16) { -1 }
        val fixedGroups = LinkedHashMap<Int, MutableList<Int>>()
        val fmGroups = LinkedHashMap<Int, MutableList<Int>>()
        val fmSourcePrograms = mutableMapOf<Int, FmProgram>()
        val substitutions = ArrayList<String>()

        // GM drums are on CH10 and go to the device's percussion CH16; a source CH16 stays melodic.
        val drumSources = setOf(9).intersect(present)
        for (drum in drumSources) mapping[drum] = 15

        fun assignFm(source: Int) {
            val fmTargets = info.getValue(source).programs.map(::fmPresetForGm).distinct()
            val target = (0..1).firstOrNull { candidate ->
                val occupants = fmGroups[candidate].orEmpty()
                occupants.isEmpty() || occupants.all { existing ->
                    info.getValue(existing).programs.map(::fmPresetForGm).distinct() == fmTargets &&
                        canShareFmChannel(events, existing, source)
                }
            } ?: return
            mapping[source] = target
            fmGroups.getOrPut(target) { ArrayList() }.add(source)
            fmSourcePrograms[source] = fmPresetForGm(info.getValue(source).programs.first())
        }
        // A part whose track name asks for FM (for example "FM Bass" or "DX7 Piano") gets an FM
        // channel first; only when both FM channels are taken does it fall back to samples.
        for (source in present.filter { it in fmRequested && it !in drumSources }) {
            assignFm(source)
            if (mapping[source] < 0) substitutions += "源CH${source + 1}音轨指定 FM，但 FM 声道已满，改用采样音色"
        }
        // Parts merged into a channel another part already uses (PCM or packed FM).
        val mergedSources = mutableSetOf<Int>()
        // FM channels hosting parts packed in FM-led mode: each Note On re-selects its own part's
        // preset there, and the parts' Program Changes are not passed through.
        val packedFmTargets = mutableSetOf<Int>()
        // FM-led arrangement packs parts onto the two FM channels until no FM channel can take a
        // part; those fall through to the PCM steps below. Parts whose every GM program has its own
        // DX7 voice go first, then category approximations; within each, the most Note Ons first.
        if (mode == RoutingMode.FM_LEAD) {
            val noteCounts = events.filter { !it.opaqueSystem && isNoteOn(it.bytes) }.groupingBy { channelOf(it)!! }.eachCount()
            val byNotes = present.filter { it !in drumSources && mapping[it] < 0 && (noteCounts[it] ?: 0) > 0 }
                .sortedWith(compareBy({ if (hasDirectFmVoice(info.getValue(it))) 0 else 1 }, { -(noteCounts[it] ?: 0) }, { it }))
            val baked = PcmMerge.bakeSustain(events, byNotes.toSet() + fmGroups.values.flatten())
            for (source in byNotes) {
                val target = (0..1).firstOrNull { fmGroups[it].isNullOrEmpty() }
                    ?: (0..1).firstOrNull { canPackFm(baked, info, fmGroups[it].orEmpty(), source) }
                    ?: continue
                if (!fmGroups[target].isNullOrEmpty()) {
                    mergedSources += source
                    packedFmTargets += target
                }
                mapping[source] = target
                fmGroups.getOrPut(target) { ArrayList() }.add(source)
                fmSourcePrograms[source] = fmPresetForGm(info.getValue(source).programs.first())
            }
        }

        // Preserve the current preferred channel for legacy, single-program PCM voices.
        for (source in present.filter { it !in drumSources && mapping[it] < 0 }) {
            val sourceInfo = info.getValue(source)
            val resource = sourceInfo.pcmResources.singleOrNull()
            val pcmTarget = resource?.takeIf { it in 0..12 }?.plus(2)
            if (sourceInfo.pcmCompatible && pcmTarget != null) {
                val occupants = fixedGroups[pcmTarget].orEmpty()
                if (occupants.isEmpty() || occupants.all { canShareSampleChannel(events, it, source) }) {
                    mapping[source] = pcmTarget
                    fixedGroups.getOrPut(pcmTarget) { ArrayList() }.add(source)
                }
            }
        }

        val pcmSources = mutableSetOf<Int>()
        for (source in present.filter { it !in drumSources && mapping[it] < 0 && info.getValue(it).pcmCompatible }) {
            val pianoOnly = info.getValue(source).pcmResources.all { it == 0 }
            val allowedTargets = if (pianoOnly) listOf(2) else (3..14).toList()
            val preferred = source.takeIf { it in allowedTargets }
            val target = preferred?.takeIf { fixedGroups[it].isNullOrEmpty() }
                ?: allowedTargets.firstOrNull { fixedGroups[it].isNullOrEmpty() }
                ?: allowedTargets.firstOrNull { candidate ->
                    fixedGroups[candidate].orEmpty().all { canShareSampleChannel(events, it, source) }
                }
                ?: continue
            mapping[source] = target
            fixedGroups.getOrPut(target) { ArrayList() }.add(source)
            pcmSources += source
        }

        // PCM sounds better than the FM approximations, so a part that found no free or freely
        // shareable PCM channel merges into the PCM channel where it overlaps least in time.
        // Only parts with the same pitch sounding at once cannot share; FM is the last resort.
        val unisonSources = mutableSetOf<Int>()
        for (source in present.filter { it !in drumSources && mapping[it] < 0 && info.getValue(it).pcmCompatible }) {
            val pianoOnly = info.getValue(source).pcmResources.all { it == 0 }
            val baked = PcmMerge.bakeSustain(events, setOf(source))
            val candidates = if (pianoOnly) listOf(2) else (3..14).toList()
            val target = candidates
                .filter { candidate -> fixedGroups[candidate].orEmpty().all { canShareNotes(baked, it, source) } }
                .minByOrNull { candidate -> fixedGroups[candidate].orEmpty().sumOf { PcmMerge.overlapCost(events, it, source) } }
                // A part doubling another part's timbre (for example two string sections) shares
                // that channel; where both strike the same pitch only one note is kept.
                ?: candidates.filter { candidate -> isSameTimbre(info, fixedGroups[candidate].orEmpty(), source) }
                    .minByOrNull { candidate -> fixedGroups[candidate].orEmpty().sumOf { PcmMerge.overlapCost(events, it, source) } }
                    ?.also { unisonSources += source }
                ?: continue
            mapping[source] = target
            fixedGroups.getOrPut(target) { ArrayList() }.add(source)
            pcmSources += source
            if (fixedGroups.getValue(target).size > 1) mergedSources += source
        }

        // Dynamic or unsupported GM programs are translated through the curated DX7 category
        // map. A source channel keeps one FM output channel while each GM Program Change selects
        // the mapped DX7 bank/program on that output.
        for (source in present.filter { it !in drumSources && mapping[it] < 0 }) assignFm(source)

        // One FM part that switches voices while the other FM channel is idle: each voice gets its
        // own FM channel (the most-used voice keeps the first), so neither channel reloads patches.
        val fmSplit = mutableMapOf<Int, Map<FmProgram, Int>>()
        fmGroups.entries.singleOrNull()?.takeIf { it.value.size == 1 }?.let { (first, group) ->
            val source = group.single()
            val notesByPreset = fmNotesByPreset(events, source)
            if (notesByPreset.size >= 2) {
                val main = notesByPreset.maxBy { it.value }.key
                fmSplit[source] = notesByPreset.keys.associateWith { if (it == main) first else 1 - first }
                fmGroups[1 - first] = mutableListOf(source)
            }
        }

        // At most 13 ordinary channels remain for fixed PCM voices. Retain otherwise-unmatched
        // sources with an explicit substitution notice instead of silently dropping them.
        val pcmTargets = (3..14).toList()
        for (source in present.filter { it !in drumSources && mapping[it] < 0 }) {
            val sourceInfo = info.getValue(source)
            if (sourceInfo.pcmResources.contains(0)) {
                fail("MIDI contains overlapping piano parts; CH3 has a dedicated piano path and cannot host them safely")
            }
            val free = pcmTargets.filter { fixedGroups[it].isNullOrEmpty() }
                .maxByOrNull { target -> sampleRangeCoverage(events, source, target) }
            val destination = free ?: pcmTargets.firstOrNull { target ->
                fixedGroups[target].orEmpty().all { canShareSampleChannel(events, it, source) }
            } ?: throw PartCapacityException()
            mapping[source] = destination
            fixedGroups.getOrPut(destination) { ArrayList() }.add(source)
            substitutions += "源CH${source + 1} ${gmProgramDisplayName(sourceInfo.programs.first())}→CH${destination + 1} ${fixedToneName(destination)}（固定音色替代）"
        }

        val remapped = present.any { mapping[it] != it }
        val fmSources = fmGroups.values.flatten().toSet()
        pcmSources += present.filter { source -> source !in drumSources && mapping[source] in 2..14 &&
            info.getValue(source).pcmCompatible }
        val pcmAllocatedSources = present.filter { source ->
            source !in drumSources && source !in fmSources && mapping[source] in 2..14
        }.toSet()
        if (remapped && events.any { it.opaqueSystem && !isKnownGlobalReset(it) }) {
            fail("曲目含无法识别的系统信息，无法确定它属于哪个声部，不能安全重排。")
        }

        val routed = ArrayList<TimedChannelEvent>(events.size + fmSources.size * 2)
        val sourceEvents = events.toList()
        // A merged part's own CC7/CC11 ride on its velocities; the first part on the channel hosts it.
        val hostOf = mergedSources.associateWith { source ->
            (if (mapping[source] in 0..1) fmGroups else fixedGroups).getValue(mapping[source]).first { it !in mergedSources }
        }
        val level = Array(16) { intArrayOf(PcmMerge.DEFAULT_LEVEL, PcmMerge.DEFAULT_LEVEL) } // CC7, CC11 per source
        val droppedMergeControls = IntArray(16)
        // Every part on a packed FM channel has its pedal baked so no part sustains another's notes.
        val routingEvents = PcmMerge.bakeSustain(events,
            mergedSources + packedFmTargets.flatMap { fmGroups.getValue(it) })
        val programmedFm = BooleanArray(16)
        val programState = Array(16) { 0 }
        val bankMsbState = Array(16) { 0 }
        val bankLsbState = Array(16) { 0 }
        val bankSelectionSeen = BooleanArray(16)
        val warnedBank = BooleanArray(16)
        val fmTargetPreset = arrayOfNulls<FmProgram>(2)
        val splitHeld = Array(16) { Array(128) { ArrayDeque<Int>() } }
        val drumBankSubstitutions = sortedSetOf<String>()
        val bankFallbacks = sortedSetOf<String>()
        val channelFallbacks = mutableMapOf<Int, MutableSet<String>>()
        var droppedDrumNotes = 0
        var substitutedDrumNotes = 0
        val drumHeld = Array(128) { ArrayDeque<Int>() } // Source drum key -> struck kit keys.
        // Sounding notes per output channel and pitch; counts unison overlaps of doubled parts.
        val outputHeld = Array(16) { IntArray(128) }
        val unisonOverlaps = IntArray(16)
        // Selection last sent on each output channel; setup is re-sent only when it changes.
        // Bank 0/0 is the ESP's restored default; a null program has not been sent yet.
        val sentBank = Array(16) { 0 to 0 }
        val sentProgram = arrayOfNulls<Int>(16)
        var sentDrumBank: Int? = null
        fun selectPcm(timeUs: Long, target: Int, bank: Pair<Int, Int>, program: Int) {
            if (sentBank[target] != bank) {
                routed += timedShortMessage(timeUs, 0xb0 or target, 0, bank.first)
                routed += timedShortMessage(timeUs, 0xb0 or target, 32, bank.second)
                sentBank[target] = bank
                sentProgram[target] = null // A new bank applies at the next Program Change.
            }
            if (sentProgram[target] != program) {
                routed += timedShortMessage(timeUs, 0xc0 or target, program)
                sentProgram[target] = program
            }
        }
        for (event in routingEvents) {
            val bytes = event.bytes
            val status = bytes.first().toInt() and 0xff
            if (status !in 0x80..0xef) {
                routed += event
                continue
            }
            val source = status and 0x0f
            val target = mapping[source]
            val command = status and 0xf0
            val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            val data2 = bytes.getOrElse(2) { 0 }.toInt() and 0x7f
            if (command == 0xb0 && data1 == 7) level[source][0] = data2
            if (command == 0xb0 && data1 == 11) level[source][1] = data2
            if (source in mergedSources && command in setOf(0xa0, 0xb0, 0xd0, 0xe0) &&
                !(command == 0xb0 && data1 in setOf(0, 32))) {
                if (!(command == 0xb0 && data1 in setOf(7, 11))) droppedMergeControls[source]++
                continue
            }
            val split = fmSplit[source]
            if (split != null) {
                when {
                    command == 0xb0 && data1 == 0 -> bankMsbState[source] = data2
                    command == 0xb0 && data1 == 32 -> bankLsbState[source] = data2
                    command == 0xc0 -> programState[source] = data1
                    isNoteOn(bytes) -> {
                        val preset = fmPresetForGm(programState[source])
                        val fmTarget = split[preset] ?: target
                        if (fmTargetPreset[fmTarget] != preset) {
                            routed += timedShortMessage(event.timeUs, 0xb0 or fmTarget, 0, preset.bank)
                            routed += timedShortMessage(event.timeUs, 0xc0 or fmTarget, preset.program)
                            fmTargetPreset[fmTarget] = preset
                        }
                        splitHeld[source][data1].addLast(fmTarget)
                        routed += remapEvent(event, fmTarget)
                    }
                    isNoteOff(bytes) -> routed += remapEvent(event, splitHeld[source][data1].removeFirstOrNull() ?: target)
                    // Channel controllers apply to the part on both FM channels.
                    else -> split.values.toSortedSet().forEach { routed += remapEvent(event, it) }
                }
            } else if (source in fmSources && target in packedFmTargets) {
                when {
                    command == 0xb0 && data1 == 0 -> bankMsbState[source] = data2
                    command == 0xb0 && data1 == 32 -> bankLsbState[source] = data2
                    command == 0xc0 -> programState[source] = data1
                    isNoteOn(bytes) -> {
                        val preset = fmPresetForGm(programState[source])
                        if (fmTargetPreset[target] != preset) {
                            routed += timedShortMessage(event.timeUs, 0xb0 or target, 0, preset.bank)
                            routed += timedShortMessage(event.timeUs, 0xc0 or target, preset.program)
                            fmTargetPreset[target] = preset
                        }
                        val host = hostOf[source]
                        routed += if (host == null) remapEvent(event, target) else {
                            val velocity = PcmMerge.scaledVelocity(data2, level[source][0], level[source][1],
                                level[host][0], level[host][1])
                            timedShortMessage(event.timeUs, 0x90 or target, data1, velocity)
                        }
                    }
                    else -> routed += remapEvent(event, target)
                }
            } else if (source in fmSources) {
                when {
                    command == 0xb0 && data1 == 0 -> bankMsbState[source] = data2
                    command == 0xb0 && data1 == 32 -> bankLsbState[source] = data2
                    command == 0xc0 -> {
                        programState[source] = data1
                        val preset = fmPresetForGm(data1)
                        val duplicateSharedSetup = fmGroups[target].orEmpty().size > 1 && fmTargetPreset[target] == preset
                        if (!duplicateSharedSetup) {
                            routed += timedShortMessage(event.timeUs, 0xb0 or target, 0, preset.bank)
                            routed += timedShortMessage(event.timeUs, 0xc0 or target, preset.program)
                            fmTargetPreset[target] = preset
                        }
                        programmedFm[source] = true
                        if (bankMsbState[source] != 0 || bankLsbState[source] != 0) {
                            substitutions += "源CH${source + 1}的音色库不受支持，按同类乐器选用 FM 音色"
                        }
                    }
                    isNoteOn(bytes) -> {
                        if (!programmedFm[source]) {
                            val preset = fmPresetForGm(programState[source])
                            if (fmTargetPreset[target] != preset) {
                                routed += timedShortMessage(event.timeUs, 0xb0 or target, 0, preset.bank)
                                routed += timedShortMessage(event.timeUs, 0xc0 or target, preset.program)
                                fmTargetPreset[target] = preset
                            }
                            programmedFm[source] = true
                            if ((bankMsbState[source] != 0 || bankLsbState[source] != 0) && !warnedBank[source]) {
                                substitutions += "源CH${source + 1}的音色库不受支持，按同类乐器选用 FM 音色"
                                warnedBank[source] = true
                            }
                        }
                        routed += remapEvent(event, target)
                    }
                    else -> routed += remapEvent(event, target)
                }
            } else {
                when {
                    command == 0xc0 && source in pcmSources -> {
                        programState[source] = data1
                        val bank = if (bankSelectionSeen[source]) pcmBank(data1, bankMsbState[source], bankLsbState[source]) else 0 to 0
                        if (bankSelectionSeen[source] && bank != bankMsbState[source] to bankLsbState[source]) {
                            bankFallbacks += "源CH${source + 1} Bank ${bankMsbState[source]}/${bankLsbState[source]}"
                            channelFallbacks.getOrPut(target) { sortedSetOf() } +=
                                "Bank ${bankMsbState[source]}/${bankLsbState[source]}→GM"
                        }
                        selectPcm(event.timeUs, target, bank, data1)
                    }
                    command == 0xc0 || (command == 0xb0 && data1 in setOf(0, 32)) -> {
                        if (data1 == 0) bankMsbState[source] = data2.also { bankSelectionSeen[source] = true }
                        if (data1 == 32) bankLsbState[source] = data2.also { bankSelectionSeen[source] = true }
                    }
                    isNoteOn(bytes) && source in pcmAllocatedSources -> {
                        // A different source channel may share this output channel after its notes
                        // release. Restore the per-source program before every Note On; the FPGA
                        // latches the selected sample in each voice descriptor.
                        val selectedProgram = if (source in pcmSources) programState[source] else {
                            SampleResourceCatalog.programForLegacyChannel(target + 1) ?: 0
                        }
                        val bank = if (source in pcmSources && bankSelectionSeen[source])
                            pcmBank(selectedProgram, bankMsbState[source], bankLsbState[source]) else 0 to 0
                        // Both parts keep every note: doubled unison sounds as on two channels.
                        if (source in unisonSources && outputHeld[target][data1] > 0) unisonOverlaps[target]++
                        outputHeld[target][data1]++
                        selectPcm(event.timeUs, target, bank, selectedProgram)
                        val host = hostOf[source]
                        routed += if (host == null) remapEvent(event, target) else {
                            val velocity = PcmMerge.scaledVelocity(data2, level[source][0], level[source][1],
                                level[host][0], level[host][1])
                            timedShortMessage(event.timeUs, 0x90 or target, data1, velocity)
                        }
                    }
                    isNoteOff(bytes) && source in pcmAllocatedSources -> {
                        if (outputHeld[target][data1] > 0) outputHeld[target][data1]--
                        routed += remapEvent(event, target)
                    }
                    source in drumSources && isNoteOn(bytes) -> {
                        val requestedMsb = if (bankSelectionSeen[source]) bankMsbState[source] else 0
                        val requestedLsb = if (bankSelectionSeen[source]) bankLsbState[source] else 0
                        // Installed kits: 0/0 GM standard kit and 127/0 the 8 fixed pads. Other GS/XG
                        // kits (for example 0/1 or 6/33) fall back to the GM standard kit.
                        val drumBank = if (requestedMsb == 127 && requestedLsb == 0) 127 else 0
                        if (drumBank == 0 && (requestedMsb != 0 || requestedLsb != 0)) {
                            drumBankSubstitutions += "$requestedMsb/$requestedLsb"
                        }
                        val kit = if (drumBank == 127) SampleResourceCatalog.LEGACY_PERCUSSION_PADS else GM_DRUM_KIT_KEYS
                        val key = if (data1 in kit) data1 else if (drumBank == 0) EXTENDED_DRUM_SUBSTITUTES[data1] else null
                        if (key == null) {
                            droppedDrumNotes++ // The Note Off passes through; the M1 ignores it.
                        } else {
                            if (key != data1) substitutedDrumNotes++
                            drumHeld[data1].addLast(key)
                            // CC0 marks CH16 as song-controlled on the M1; resend after a CC120.
                            if (sentDrumBank != drumBank) {
                                routed += timedShortMessage(event.timeUs, 0xb0 or target, 0, drumBank)
                                sentDrumBank = drumBank
                            }
                            routed += timedShortMessage(event.timeUs, 0x90 or target, key, data2)
                        }
                    }
                    source in drumSources && isNoteOff(bytes) -> {
                        // A substituted drum key releases the key it actually struck.
                        val struck = drumHeld[data1].removeFirstOrNull() ?: data1
                        routed += if (struck == data1) remapEvent(event, target) else timedShortMessage(event.timeUs, 0x80 or target, struck, 0)
                    }
                    else -> {
                        if (source in drumSources && command == 0xb0 && data1 == 120) sentDrumBank = null
                        routed += remapEvent(event, target)
                    }
                }
            }
        }
        events.clear()
        events.addAll(routed)

        val rebuiltStates = Array(16) { ChannelState() }
        for (event in events) {
            val bytes = event.bytes
            if (channelOf(event) != null) updateChannelSummary(rebuiltStates, event.timeUs, bytes, percussionChannel = 15,
                fmChannels = fmGroups.keys)
        }
        for (i in states.indices) states[i] = rebuiltStates[i]
        val actualMapping = present.associate { source -> (source + 1) to (mapping[source] + 1) }
        val voiceNames = (2..15).associateWith { destination ->
            val selectedSource = fixedGroups[destination]?.lastOrNull()
            val selectedProgram = selectedSource?.let { info.getValue(it).programs.lastOrNull() }
            selectedProgram?.takeIf { it in GM_PROGRAM_NAMES_ZH.indices }?.let { GM_PROGRAM_NAMES_ZH[it] }
                ?: fixedToneName(destination)
        } +
            fmGroups.keys.associateWith { target ->
                val source = fmGroups.getValue(target).first()
                if (target in packedFmTargets) {
                    fmGroups.getValue(target).flatMap { part -> info.getValue(part).programs.map { fmPresetForGm(it).name } }
                        .distinct().joinToString(" / ")
                } else fmSplit[source]?.entries?.filter { it.value == target }?.joinToString(" / ") { it.key.name }
                    ?: fmSourcePrograms[source]?.name.orEmpty()
            }
        val fmNotice = fmGroups.entries.filter { (destination, sources) -> sources.none { fmSplit[it]?.containsValue(destination) == true && mapping[it] != destination } }
            .flatMap { (destination, sources) ->
            sources.map { source ->
                val match = if (hasDirectFmVoice(info.getValue(source))) "对应音色" else "GM类别近似"
                "源CH${source + 1}→FM CH${destination + 1}（${fmSourcePrograms[source]?.name ?: "DX7音色"}，$match）"
            }
        }
        val remapNotice = actualMapping.filter { it.key != it.value }.entries
            .joinToString("，") { "CH${it.key}→CH${it.value}" }
            .takeIf(String::isNotEmpty)?.let { "MIDI通道已重排：$it。" }
        for (source in mergedSources.sorted()) {
            val dropped = droppedMergeControls[source].takeIf { it > 0 }?.let { "，省略${it}个其他控制器" }.orEmpty()
            val unison = if (source in unisonSources) "，与同音色声部齐奏" +
                (unisonOverlaps[mapping[source]].takeIf { it > 0 }?.let { "，${it}处同音重叠均保留" } ?: "") else ""
            substitutions += "源CH${source + 1}并入CH${mapping[source] + 1}（音量/表情折算进力度，延音改为延长音符$unison$dropped）"
        }
        if (substitutedDrumNotes > 0) substitutions += "${substitutedDrumNotes}个扩展鼓键位改用相近的标准鼓音色"
        if (bankFallbacks.isNotEmpty()) substitutions += bankFallbacks.joinToString("、") + "未安装，改用同号GM音色"
        if (drumBankSubstitutions.isNotEmpty()) {
            substitutions += "鼓组Bank ${drumBankSubstitutions.joinToString("、")}未安装，改用GM标准鼓组"
        }
        if (droppedDrumNotes > 0) substitutions += "${droppedDrumNotes}个鼓音符不在鼓组键位内，已省略"
        val notices = listOfNotNull(remapNotice, fmNotice.takeIf(List<String>::isNotEmpty)?.joinToString("；")?.plus("。"),
            substitutions.takeIf(List<String>::isNotEmpty)?.joinToString("；")?.plus("。"))
        val ch15ScoreProgram = present.any { source ->
            mapping[source] == Channel15Override.OUTPUT_CHANNEL && sourceEvents.any { event ->
                channelOf(event) == source && (event.bytes[0].toInt() and 0xf0) == 0xc0
            }
        }
        if (drumBankSubstitutions.isNotEmpty()) channelFallbacks.getOrPut(15) { sortedSetOf() } +=
            drumBankSubstitutions.map { "鼓组 $it→GM" }
        for ((source, split) in fmSplit) {
            val names = split.entries.groupBy({ it.value }, { it.key.name })
            substitutions += "源CH${source + 1}的FM音色分到两个FM声道：" +
                names.entries.sortedBy { it.key }.joinToString("，") { (t, n) -> "CH${t + 1} ${n.joinToString("/")}" }
        }
        val summaries = (present.filter { mapping[it] >= 0 }.map { it to mapping[it] } +
            fmSplit.flatMap { (source, split) -> split.values.distinct().filter { it != mapping[source] }.map { source to it } })
            .groupBy({ it.second }, { it.first }).mapValues { (target, sources) ->
            DeviceChannelSummary(
                channel = target + 1,
                sources = sources.sorted().map { it + 1 },
                merged = sources.any { it in mergedSources },
                fmApproximation = target in fmGroups,
                removedNotes = if (target == 15) droppedDrumNotes else 0,
                droppedControls = sources.sumOf { droppedMergeControls[it] },
                fallbacks = channelFallbacks[target].orEmpty().toList(),
            )
        }
        return ChannelRouting(actualMapping, notices.takeIf(List<String>::isNotEmpty)?.joinToString(" "), fmGroups.keys, voiceNames,
            ch15ScoreProgram, summaries, emptyList())
    }

    /** Installed bank for a PCM patch: the requested one, else bank 0 of the same GM program. */
    private fun pcmBank(program: Int, msb: Int, lsb: Int): Pair<Int, Int> =
        if (SampleResourceCatalog.resourceForProgram(program, msb, lsb) != null) msb to lsb else 0 to 0

    private fun pcmResource(program: Int, msb: Int, lsb: Int): Int? =
        pcmBank(program, msb, lsb).let { (m, l) -> SampleResourceCatalog.resourceForProgram(program, m, l) }

    private fun sourceProgramInfo(events: List<TimedChannelEvent>, source: Int): SourceProgramInfo {
        var program = 0
        var bankMsb = 0
        var bankLsb = 0
        val programs = linkedSetOf<Int>()
        val pcmResources = linkedSetOf<Int>()
        var sawNote = false
        var pcmCompatible = true
        for (event in events) {
            if (channelOf(event) != source) continue
            val bytes = event.bytes
            val status = bytes[0].toInt() and 0xff
            val command = status and 0xf0
            when {
                command == 0xb0 && bytes.size == 3 && (bytes[1].toInt() and 0x7f) == 0 -> bankMsb = bytes[2].toInt() and 0x7f
                command == 0xb0 && bytes.size == 3 && (bytes[1].toInt() and 0x7f) == 32 -> bankLsb = bytes[2].toInt() and 0x7f
                command == 0xc0 -> {
                    program = bytes[1].toInt() and 0x7f
                    programs += program
                    if (pcmResource(program, bankMsb, bankLsb) == null) pcmCompatible = false
                }
                isNoteOn(bytes) -> {
                    if (!sawNote && programs.isEmpty()) programs += program
                    sawNote = true
                    val resource = pcmResource(program, bankMsb, bankLsb)
                    if (resource == null) pcmCompatible = false else pcmResources += resource
                }
            }
        }
        if (programs.isEmpty()) programs += program
        if (!sawNote) {
            val resource = pcmResource(program, bankMsb, bankLsb)
            if (resource == null) pcmCompatible = false else pcmResources += resource
        }
        // CH3 has a dedicated piano envelope, velocity curve and release path in the mixer.
        // A channel that switches between piano and another PCM resource cannot keep both sounds.
        if (pcmResources.contains(0) && pcmResources.any { it != 0 }) pcmCompatible = false
        return SourceProgramInfo(programs.toList(), pcmResources, pcmCompatible)
    }

    /** Note On count per DX7 preset for one source part, in first-use order. */
    private fun fmNotesByPreset(events: List<TimedChannelEvent>, source: Int): Map<FmProgram, Int> {
        var program = 0
        val counts = LinkedHashMap<FmProgram, Int>()
        for (event in events) {
            if (channelOf(event) != source) continue
            val command = event.bytes[0].toInt() and 0xf0
            if (command == 0xc0) program = event.bytes[1].toInt() and 0x7f
            else if (isNoteOn(event.bytes)) counts.merge(fmPresetForGm(program), 1, Int::plus)
        }
        return counts
    }

    private fun canShareFmChannel(events: List<TimedChannelEvent>, first: Int, second: Int): Boolean {
        fun setupSignature(source: Int): List<Pair<Long, List<Int>>>? {
            val result = ArrayList<Pair<Long, List<Int>>>()
            var sawNote = false
            var programChanges = 0
            for (event in events) {
                if (channelOf(event) != source) continue
                val bytes = event.bytes
                val command = bytes[0].toInt() and 0xf0
                val data1 = bytes.getOrElse(1) { 0 }.toInt() and 0x7f
                when {
                    isNoteOn(bytes) || isNoteOff(bytes) -> sawNote = true
                    command == 0xc0 -> {
                        if (sawNote || ++programChanges > 1) return null
                        result += event.timeUs to listOf(command, data1)
                    }
                    command == 0xb0 && bytes.size == 3 && data1 in setOf(0, 32) -> {
                        if (sawNote) return null
                        result += event.timeUs to listOf(command, data1, bytes[2].toInt() and 0x7f)
                    }
                    else -> return null
                }
            }
            return result
        }
        val a = setupSignature(first) ?: return false
        val b = setupSignature(second) ?: return false
        return a == b && canShareNotes(events, first, second)
    }

    /**
     * FM-led packing: [source] may join the FM channel of [occupants] if the channel stays within
     * its polyphony and, against each occupant, either no notes sound at the same time (the
     * preset is re-selected per note) or both use one and the same preset without striking the
     * same pitch at once. [baked] has every candidate's sustain pedal turned into note lengths.
     */
    private fun canPackFm(baked: List<TimedChannelEvent>, info: Map<Int, SourceProgramInfo>,
                          occupants: List<Int>, source: Int): Boolean {
        if (occupants.isEmpty()) return true
        if (peakPolyphony(baked, (occupants + source).toSet()) > FM_CHANNEL_POLYPHONY) return false
        fun presets(part: Int) = info.getValue(part).programs.map(::fmPresetForGm).toSet()
        val own = presets(source)
        return occupants.all { other ->
            PcmMerge.overlapCost(baked, other, source) == 0 ||
                (own.size == 1 && presets(other) == own && canShareNotes(baked, other, source))
        }
    }

    /** Most notes of [sources] sounding at the same time. */
    private fun peakPolyphony(events: List<TimedChannelEvent>, sources: Set<Int>): Int {
        val held = Array(16) { IntArray(128) }
        var sounding = 0
        var peak = 0
        for (event in events) {
            val channel = channelOf(event)?.takeIf { it in sources } ?: continue
            val pitch = event.bytes.getOrElse(1) { 0 }.toInt() and 0x7f
            if (isNoteOn(event.bytes)) {
                held[channel][pitch]++
                peak = maxOf(peak, ++sounding)
            } else if (isNoteOff(event.bytes) && held[channel][pitch] > 0) {
                held[channel][pitch]--
                sounding--
            }
        }
        return peak
    }

    private fun canShareSampleChannel(events: List<TimedChannelEvent>, first: Int, second: Int): Boolean =
        events.asSequence().filter { channelOf(it) == first || channelOf(it) == second }
            .all { event -> isNoteOn(event.bytes) || isNoteOff(event.bytes) || isProgramSetup(event.bytes) } &&
            canShareNotes(events, first, second)

    private fun canShareNotes(events: List<TimedChannelEvent>, first: Int, second: Int): Boolean {
        val a = events.filter { channelOf(it) == first }
        val b = events.filter { channelOf(it) == second }
        if (a.isEmpty() || b.isEmpty()) return false

        data class NoteInterval(val pitch: Int, val start: Long, val end: Long)
        fun intervals(stream: List<TimedChannelEvent>): List<NoteInterval>? {
            val active = Array(128) { ArrayDeque<Long>() }
            val result = ArrayList<NoteInterval>()
            for (event in stream) {
                val bytes = event.bytes
                val status = bytes[0].toInt() and 0xf0
                if (status == 0x90 && (bytes[2].toInt() and 0xff) > 0) {
                    active[bytes[1].toInt() and 0x7f].addLast(event.timeUs)
                } else if (status == 0x80 || status == 0x90) {
                    val starts = active[bytes[1].toInt() and 0x7f]
                    if (starts.isEmpty()) return null
                    result += NoteInterval(bytes[1].toInt() and 0x7f, starts.removeFirst(), event.timeUs)
                }
            }
            if (active.any { it.isNotEmpty() }) return null
            return result
        }
        val ai = intervals(a) ?: return false
        val bi = intervals(b) ?: return false
        val secondByPitch = bi.groupBy { it.pitch }
        for ((pitch, left) in ai.groupBy { it.pitch }) {
            val right = secondByPitch[pitch] ?: continue
            val firstSorted = left.sortedBy { it.start }
            val secondSorted = right.sortedBy { it.start }
            var i = 0
            var j = 0
            while (i < firstSorted.size && j < secondSorted.size) {
                val x = firstSorted[i]
                val y = secondSorted[j]
                if (x.start <= y.end && y.start <= x.end) return false
                if (x.end < y.end) i++ else j++
            }
        }
        return true
    }

    private fun channelOf(bytes: ByteArray): Int? {
        val status = bytes.firstOrNull()?.toInt()?.and(0xff) ?: return null
        return if (status in 0x80..0xef) status and 0x0f else null
    }

    private fun channelOf(event: TimedChannelEvent): Int? =
        if (event.opaqueSystem) null else channelOf(event.bytes)

    private fun isNoteOn(bytes: ByteArray): Boolean = bytes.size >= 3 &&
        (bytes[0].toInt() and 0xf0) == 0x90 && (bytes[2].toInt() and 0x7f) > 0

    private fun isNoteOff(bytes: ByteArray): Boolean = bytes.size >= 3 &&
        ((bytes[0].toInt() and 0xf0) == 0x80 ||
            ((bytes[0].toInt() and 0xf0) == 0x90 && (bytes[2].toInt() and 0x7f) == 0))

    private fun isProgramSetup(bytes: ByteArray): Boolean {
        val command = bytes.firstOrNull()?.toInt()?.and(0xf0) ?: return false
        if (command == 0xc0) return true
        return command == 0xb0 && bytes.size >= 3 && (bytes[1].toInt() and 0x7f) in setOf(0, 32)
    }

    private fun isKnownGlobalReset(event: TimedChannelEvent): Boolean {
        val bytes = event.bytes
        return event.opaqueStatus == 0xf0 && bytes.size == 6 && (bytes[0].toInt() and 0xff) == 0xf0 &&
            (bytes[1].toInt() and 0xff) == 0x7e && (bytes[2].toInt() and 0x80) == 0 &&
            (bytes[3].toInt() and 0xff) == 0x09 && (bytes[4].toInt() and 0xff) in setOf(0x01, 0x03) &&
            (bytes[5].toInt() and 0xff) == 0xf7
    }

    private fun remapEvent(event: TimedChannelEvent, target: Int): TimedChannelEvent {
        val bytes = event.bytes.copyOf()
        bytes[0] = ((bytes[0].toInt() and 0xf0) or target).toByte()
        return TimedChannelEvent(event.timeUs, bytes)
    }

    private fun timedShortMessage(timeUs: Long, status: Int, data1: Int, data2: Int? = null): TimedChannelEvent {
        val bytes = if (data2 == null) byteArrayOf(status.toByte(), data1.toByte())
            else byteArrayOf(status.toByte(), data1.toByte(), data2.toByte())
        return TimedChannelEvent(timeUs, bytes)
    }

    /** Keys of the installed GM standard drum kit (catalog4 resource 131). */
    private val GM_DRUM_KIT_KEYS = 35..81
    private val FM_TRACK_NAME = Regex("""(?i)\bFM\b|\bDX-?7""")

    /**
     * GS/XG standard-kit keys outside GM 35..81, mapped to the GM kit key that sounds closest.
     * Scratch push/pull (29/30) have no close GM sound and stay omitted.
     */
    private val EXTENDED_DRUM_SUBSTITUTES = mapOf(
        27 to 37, // High Q -> Side Stick
        28 to 39, // Slap -> Hand Clap
        31 to 37, // Sticks -> Side Stick
        32 to 75, // Square Click -> Claves
        33 to 76, // Metronome Click -> Hi Wood Block
        34 to 53, // Metronome Bell -> Ride Bell
        82 to 70, // Shaker -> Maracas
        83 to 54, // Jingle Bell -> Tambourine
        84 to 81, // Bell Tree -> Open Triangle
        85 to 75, // Castanets -> Claves
        86 to 41, // Mute Surdo -> Low Floor Tom
        87 to 35, // Open Surdo -> Acoustic Bass Drum
    )

    /** True when [source] and every part already on a channel play one and the same sampled timbre. */
    private fun isSameTimbre(info: Map<Int, SourceProgramInfo>, occupants: List<Int>, source: Int): Boolean {
        val timbre = info.getValue(source).pcmResources.singleOrNull() ?: return false
        return occupants.isNotEmpty() && occupants.all { info.getValue(it).pcmResources.singleOrNull() == timbre }
    }

    private fun fixedToneName(destination: Int): String = when (destination + 1) {
        3 -> "钢琴"; 4 -> "小提琴"; 5 -> "中提琴"; 6 -> "大提琴"; 7 -> "低音提琴"
        8 -> "单簧管"; 9 -> "双簧管"; 10 -> "小号"; 11 -> "长号"; 12 -> "圆号"
        13 -> "大号"; 14 -> "长笛"; 15 -> "竖琴"; 16 -> "打击乐"
        else -> "固定音色"
    }

    private fun fixedToneRange(destination: Int): IntRange? = when (destination + 1) {
        3 -> 21..108; 4 -> 55..96; 5 -> 48..84; 6 -> 36..81; 7 -> 24..55
        8 -> 50..91; 9 -> 58..89; 10 -> 51..88; 11 -> 41..70; 12 -> 36..77
        13 -> 24..60; 14 -> 59..94; 15 -> 24..103; 16 -> SampleResourceCatalog.LEGACY_PERCUSSION_PADS
        else -> null
    }

    private fun sampleRangeCoverage(events: List<TimedChannelEvent>, source: Int, destination: Int): Int {
        val range = fixedToneRange(destination) ?: return 0
        return events.count { event ->
            channelOf(event) == source && isNoteOn(event.bytes) &&
                (event.bytes[1].toInt() and 0x7f) in range
        }
    }

    private fun updateChannelSummary(
        states: Array<ChannelState>,
        timeUs: Long,
        bytes: ByteArray,
        percussionChannel: Int = 9,
        fmChannels: Set<Int> = emptySet(),
    ) {
        val status = bytes[0].toInt() and 0xFF
        val command = status and 0xF0
        val channel = status and 0x0F
        val state = states[channel]
        state.touched = true
        when {
            command == 0xB0 && bytes.size >= 3 -> {
                val controller = bytes[1].toInt() and 0xFF
                val value = bytes[2].toInt() and 0xFF
                when (controller) {
                    0 -> state.pendingBankMsb = value
                    32 -> state.pendingBankLsb = value
                }
            }
            command == 0xC0 && bytes.size >= 2 -> {
                state.program = bytes[1].toInt() and 0xFF
                state.bankMsb = state.pendingBankMsb
                state.bankLsb = state.pendingBankLsb
                state.addChange(timeUs, channel == percussionChannel, channel in fmChannels)
            }
            command == 0x90 && bytes.size >= 3 && (bytes[2].toInt() and 0xFF) > 0 -> {
                state.hasNotes = true
                if (state.changes.isEmpty()) state.addChange(timeUs, channel == percussionChannel, channel in fmChannels)
            }
        }
    }

    private class ChannelState {
        var program: Int = 0
        var pendingBankMsb: Int = 0
        var pendingBankLsb: Int = 0
        var bankMsb: Int = 0
        var bankLsb: Int = 0
        var hasNotes: Boolean = false
        var touched: Boolean = false
        val changes = ArrayList<MidiInstrumentChange>()

        fun addChange(timeUs: Long, isPercussion: Boolean, isFm: Boolean = false) {
            val fmPreset = fmPresetFromBankProgram(bankMsb, program)
            val next = MidiInstrumentChange(
                timeUs = timeUs,
                program = program,
                bankMsb = bankMsb,
                bankLsb = bankLsb,
                name = when {
                    isFm -> fmPreset?.let { "DX7 ${it.bankName} ${it.name}" } ?: "DX7 preset ${program + 1}"
                    isPercussion && bankMsb == 0 && bankLsb == 0 -> "Percussion kit (program $program)"
                    !isPercussion && bankMsb == 0 && bankLsb == 0 && program in GM_PROGRAM_NAMES.indices ->
                    GM_PROGRAM_NAMES[program]
                    else -> "Program $program (bank $bankMsb/$bankLsb)"
                },
                displayName = when {
                    !isPercussion && SampleResourceCatalog.bankedProgramName(program, bankMsb, bankLsb) != null ->
                        SampleResourceCatalog.bankedProgramName(program, bankMsb, bankLsb)!!
                    isFm -> fmPreset?.let { "FM ${it.bankName} · ${it.name}" } ?: "FM音色（${program + 1}）"
                    isPercussion && bankMsb == 0 && bankLsb == 0 && program == 0 -> "打击乐"
                    isPercussion && bankMsb == 0 && bankLsb == 0 -> "打击乐音色（程序 ${program + 1}）"
                    !isPercussion && bankMsb == 0 && bankLsb == 0 && program in GM_PROGRAM_NAMES.indices ->
                    GM_PROGRAM_NAMES_ZH[program]
                    isPercussion -> "打击乐音色（程序 ${program + 1}，音色库 $bankMsb/$bankLsb）"
                    else -> "自定义音色（程序 ${program + 1}，音色库 $bankMsb/$bankLsb）"
                },
                isInitial = changes.isEmpty(),
            )
            if (changes.lastOrNull()?.let {
                    it.program == next.program && it.bankMsb == next.bankMsb && it.bankLsb == next.bankLsb
                } != true
            ) changes += next
        }
    }

    private fun checkedAdd(a: Long, b: Long, message: String): Long =
        try { Math.addExact(a, b) } catch (_: ArithmeticException) { fail(message) }

    private fun checkedMultiply(a: Long, b: Long, message: String): Long =
        try { Math.multiplyExact(a, b) } catch (_: ArithmeticException) { fail(message) }

    private fun fail(message: String): Nothing = throw MidiParseException(message)

    private fun unwrapRmid(bytes: ByteArray): ByteArray {
        if (bytes.size < 4 || !bytes.copyOfRange(0, 4).contentEquals("RIFF".toByteArray(Charsets.US_ASCII))) return bytes
        if (bytes.size < 12 || !bytes.copyOfRange(8, 12).contentEquals("RMID".toByteArray(Charsets.US_ASCII))) {
            fail("RIFF input is not a valid RMID MIDI file")
        }
        val riffSize = readU32Le(bytes, 4)
        val riffEnd = riffSize + 8L
        if (riffSize < 4L || riffEnd != bytes.size.toLong()) fail("Invalid RIFF/RMID length")
        var position = 12
        var midiData: ByteArray? = null
        while (position < riffEnd) {
            if (riffEnd - position < 8L) fail("Truncated RIFF chunk header")
            val id = String(bytes, position, 4, Charsets.US_ASCII)
            val size = readU32Le(bytes, position + 4)
            val dataStart = position + 8L
            val dataEnd = dataStart + size
            val next = dataEnd + (size and 1L)
            if (size > Int.MAX_VALUE || next > riffEnd) fail("RIFF chunk exceeds its declared bounds")
            if (id == "data") {
                if (midiData != null) fail("RMID contains multiple data chunks")
                midiData = bytes.copyOfRange(dataStart.toInt(), dataEnd.toInt())
            }
            position = next.toInt()
        }
        return midiData ?: fail("RMID does not contain a MIDI data chunk")
    }

    private fun readU32Le(bytes: ByteArray, offset: Int): Long =
        (bytes[offset].toLong() and 0xff) or
            ((bytes[offset + 1].toLong() and 0xff) shl 8) or
            ((bytes[offset + 2].toLong() and 0xff) shl 16) or
            ((bytes[offset + 3].toLong() and 0xff) shl 24)

    private data class Track(
        val events: List<TimedEvent>,
        val midiEventCount: Int,
        val name: String?,
        val metaEvents: List<MidiMetaEvent>,
        val metadataEventCount: Int,
        val clampedDataBytes: Int = 0,
    )
    private data class TimedEvent(val tick: Long, val trackIndex: Int, val sequence: Int, val marker: LongArrayMarker)
    private sealed interface LongArrayMarker {
        data class Channel(val bytes: ByteArray) : LongArrayMarker
        data class System(val bytes: ByteArray, val opaqueStatus: Int? = null) : LongArrayMarker
        data class Tempo(val microsecondsPerQuarter: Long) : LongArrayMarker
        data object EndOfTrack : LongArrayMarker
    }
    internal data class TimedChannelEvent(val timeUs: Long, val bytes: ByteArray, val opaqueStatus: Int? = null) {
        val opaqueSystem: Boolean get() = opaqueStatus != null
    }
    private data class ConvertedTimeline(
        val midiEvents: List<TimedChannelEvent>,
        val durationUs: Long,
        val channels: List<MidiChannelInfo>,
        val requiresFpm3: Boolean,
        val channelMapping: Map<Int, Int>,
        val routingNotice: String?,
        val sampleNoteUses: List<SampleNoteUse>,
        val ch15ScoreProgram: Boolean,
        val deviceChannels: Map<Int, DeviceChannelSummary>,
        val omittedParts: List<OmittedPart>,
        val liveCh15: PcmTimbre?,
    )

    private data class FmProgram(val bank: Int, val program: Int, val name: String) {
        val bankName: String get() = listOf("ROM1A", "ROM1B", "ROM2A", "ROM2B")[bank]
    }

    private data class SourceProgramInfo(
        val programs: List<Int>,
        val pcmResources: Set<Int>,
        val pcmCompatible: Boolean,
    )
    private data class ChannelRouting(
        val mapping: Map<Int, Int>,
        val notice: String?,
        val fmTargets: Set<Int>,
        val voiceNames: Map<Int, String>,
        val ch15ScoreProgram: Boolean,
        /** Keyed by 0-based output channel. */
        val channels: Map<Int, DeviceChannelSummary>,
        val omitted: List<OmittedPart>,
        val liveCh15: PcmTimbre? = null,
    )

    // DX7 category substitutions are intentionally labeled approximate. The hardware has no
    // General MIDI soundfont; these are 128 explicit GM entries grouped by instrument family.
    private val DX7_FAMILY_PRESETS = arrayOf(
        FmProgram(0, 7, "PIANO 1"), FmProgram(2, 21, "GLOKENSPL"),
        FmProgram(0, 16, "E.ORGAN 1"), FmProgram(0, 11, "GUITAR 1"),
        FmProgram(0, 14, "BASS 1"), FmProgram(0, 3, "STRINGS 1"),
        FmProgram(0, 6, "ORCHESTRA"), FmProgram(0, 0, "BRASS 1"),
        FmProgram(2, 3, "CLARINET"), FmProgram(2, 1, "FLUTE 2"),
        FmProgram(3, 0, "SYN-LEAD 2"), FmProgram(3, 12, "SYN-VOX"),
        FmProgram(3, 24, "WATER GDN"), FmProgram(1, 21, "SITAR"),
        FmProgram(2, 25, "GONG 1"), FmProgram(3, 26, "LASER GUN"),
    )

    /** GM programs with their own DX7 factory voice; others use [DX7_FAMILY_PRESETS]. */
    private val DX7_GM_OVERRIDES = mapOf(
        0 to FmProgram(0, 7, "PIANO 1"),
        4 to FmProgram(0, 10, "E.PIANO 1"),
        5 to FmProgram(1, 2, "E.PIANO 2"),
        6 to FmProgram(0, 18, "HARPSICH 1"),
        7 to FmProgram(0, 19, "CLAV 1"),
        11 to FmProgram(0, 20, "VIBE 1"),
        12 to FmProgram(0, 21, "MARIMBA"),
        16 to FmProgram(0, 16, "E.ORGAN 1"),
        24 to FmProgram(0, 11, "GUITAR 1"),
        25 to FmProgram(1, 22, "GUITAR 3"),
        40 to FmProgram(0, 3, "STRINGS 1"),
        46 to FmProgram(1, 28, "HARP 1"),
        56 to FmProgram(0, 0, "BRASS 1"),
        68 to FmProgram(2, 2, "OBOE"),
        71 to FmProgram(2, 3, "CLARINET"),
        73 to FmProgram(2, 1, "FLUTE 2"),
        104 to FmProgram(1, 21, "SITAR"),
        105 to FmProgram(1, 26, "LUTE"),
        107 to FmProgram(1, 27, "BANJO"),
    )

    /** True when every program of the part has its own DX7 voice rather than a category stand-in. */
    private fun hasDirectFmVoice(info: SourceProgramInfo): Boolean = info.programs.all { it in DX7_GM_OVERRIDES }

    private fun fmPresetForGm(program: Int): FmProgram =
        DX7_GM_OVERRIDES[program] ?: DX7_FAMILY_PRESETS[program.coerceIn(0, 127) / 8]

    private fun fmPresetFromBankProgram(bank: Int, program: Int): FmProgram? =
        (DX7_FAMILY_PRESETS.asSequence() + DX7_GM_OVERRIDES.values.asSequence())
            .firstOrNull { it.bank == bank && it.program == program }

    private val GM_PROGRAM_NAMES = arrayOf(
        "Acoustic Grand Piano", "Bright Acoustic Piano", "Electric Grand Piano", "Honky-tonk Piano",
        "Electric Piano 1", "Electric Piano 2", "Harpsichord", "Clavinet",
        "Celesta", "Glockenspiel", "Music Box", "Vibraphone", "Marimba", "Xylophone",
        "Tubular Bells", "Dulcimer", "Drawbar Organ", "Percussive Organ", "Rock Organ",
        "Church Organ", "Reed Organ", "Accordion", "Harmonica", "Tango Accordion",
        "Acoustic Guitar (nylon)", "Acoustic Guitar (steel)", "Electric Guitar (jazz)",
        "Electric Guitar (clean)", "Electric Guitar (muted)", "Overdriven Guitar",
        "Distortion Guitar", "Guitar harmonics", "Acoustic Bass", "Electric Bass (finger)",
        "Electric Bass (pick)", "Fretless Bass", "Slap Bass 1", "Slap Bass 2", "Synth Bass 1",
        "Synth Bass 2", "Violin", "Viola", "Cello", "Contrabass", "Tremolo Strings",
        "Pizzicato Strings", "Orchestral Harp", "Timpani", "String Ensemble 1",
        "String Ensemble 2", "SynthStrings 1", "SynthStrings 2", "Choir Aahs", "Voice Oohs",
        "Synth Voice", "Orchestra Hit", "Trumpet", "Trombone", "Tuba", "Muted Trumpet",
        "French Horn", "Brass Section", "SynthBrass 1", "SynthBrass 2", "Soprano Sax",
        "Alto Sax", "Tenor Sax", "Baritone Sax", "Oboe", "English Horn", "Bassoon",
        "Clarinet", "Piccolo", "Flute", "Recorder", "Pan Flute", "Blown Bottle", "Shakuhachi",
        "Whistle", "Ocarina", "Lead 1 (square)", "Lead 2 (sawtooth)", "Lead 3 (calliope)",
        "Lead 4 (chiff)", "Lead 5 (charang)", "Lead 6 (voice)", "Lead 7 (fifths)",
        "Lead 8 (bass + lead)", "Pad 1 (new age)", "Pad 2 (warm)", "Pad 3 (polysynth)",
        "Pad 4 (choir)", "Pad 5 (bowed)", "Pad 6 (metallic)", "Pad 7 (halo)", "Pad 8 (sweep)",
        "FX 1 (rain)", "FX 2 (soundtrack)", "FX 3 (crystal)", "FX 4 (atmosphere)",
        "FX 5 (brightness)", "FX 6 (goblins)", "FX 7 (echoes)", "FX 8 (sci-fi)", "Sitar",
        "Banjo", "Shamisen", "Koto", "Kalimba", "Bag pipe", "Fiddle", "Shanai",
        "Tinkle Bell", "Agogo", "Steel Drums", "Woodblock", "Taiko Drum", "Melodic Tom",
        "Synth Drum", "Reverse Cymbal", "Guitar Fret Noise", "Breath Noise", "Seashore",
        "Bird Tweet", "Telephone Ring", "Helicopter", "Applause", "Gunshot",
    )

    private val GM_PROGRAM_NAMES_ZH = arrayOf(
        "大钢琴", "明亮钢琴", "电钢琴", "酒吧钢琴", "电钢琴 1", "电钢琴 2", "羽管键琴", "古钢琴",
        "钢片琴", "钟琴", "音乐盒", "颤音琴", "马林巴", "木琴", "管钟", "扬琴",
        "音栓风琴", "打击风琴", "摇滚风琴", "教堂风琴", "簧风琴", "手风琴", "口琴", "探戈手风琴",
        "尼龙弦吉他", "钢弦吉他", "爵士电吉他", "清音电吉他", "闷音电吉他", "过载吉他", "失真吉他", "泛音吉他",
        "原声贝斯", "指弹电贝斯", "拨片电贝斯", "无品贝斯", "击弦贝斯 1", "击弦贝斯 2", "合成贝斯 1", "合成贝斯 2",
        "小提琴", "中提琴", "大提琴", "低音提琴", "颤音弦乐", "拨奏弦乐", "竖琴", "定音鼓",
        "弦乐合奏 1", "弦乐合奏 2", "合成弦乐 1", "合成弦乐 2", "合唱 Aahs", "人声 Oohs", "合成人声", "交响打击",
        "小号", "长号", "大号", "弱音小号", "圆号", "铜管组", "合成铜管 1", "合成铜管 2",
        "高音萨克斯", "中音萨克斯", "次中音萨克斯", "上低音萨克斯", "双簧管", "英国管", "巴松管", "单簧管",
        "短笛", "长笛", "竖笛", "排箫", "瓶笛", "尺八", "口哨", "陶笛",
        "方波主音", "锯齿波主音", "风琴主音", "Chiff 主音", "Charang 主音", "人声主音", "五度主音", "贝斯主音",
        "新时代铺底", "温暖铺底", "合成铺底", "合唱铺底", "弓弦铺底", "金属铺底", "光环铺底", "扫频铺底",
        "雨声效果", "电影配乐效果", "水晶效果", "氛围效果", "明亮效果", "小妖精效果", "回声效果", "科幻效果",
        "西塔尔", "班卓琴", "三味线", "古筝", "拇指琴", "风笛", "民间小提琴", "唢呐",
        "叮当铃", "阿哥哥铃", "钢鼓", "木鱼", "太鼓", "旋律通鼓", "合成鼓", "反向钹",
        "吉他品格噪声", "呼吸声", "海浪", "鸟鸣", "电话铃", "直升机", "掌声", "枪声",
    )

    private class Reader(private val bytes: ByteArray, start: Int, private val end: Int) {
        var position: Int = start
            private set
        val remaining: Int get() = end - position

        fun expectAscii(value: String, message: String) {
            for (ch in value) if (u8(message) != ch.code) fail(message)
        }

        fun ascii(count: Int, message: String): String {
            if (count < 0 || count > remaining) fail(message)
            val result = String(bytes, position, count, Charsets.US_ASCII)
            position += count
            return result
        }

        fun peekU8(): Int {
            if (position >= end) fail("Unexpected end of MIDI data")
            return bytes[position].toInt() and 0xFF
        }

        fun u8(message: String): Int {
            if (position >= end) fail(message)
            return bytes[position++].toInt() and 0xFF
        }

        fun u16(message: String): Int = (u8(message) shl 8) or u8(message)

        fun u32(message: String): Long =
            (u8(message).toLong() shl 24) or
                (u8(message).toLong() shl 16) or
                (u8(message).toLong() shl 8) or u8(message).toLong()

        fun vlq(label: String): Int {
            var value = 0
            repeat(4) { index ->
                val byte = u8("Truncated VLQ for $label")
                value = (value shl 7) or (byte and 0x7F)
                if (byte and 0x80 == 0) return value
                if (index == 3) fail("VLQ for $label exceeds four bytes")
            }
            fail("Invalid VLQ for $label")
        }

        fun skip(count: Int) {
            if (count < 0 || count > remaining) fail("Chunk data exceeds its bounds")
            position += count
        }
    }

    private class Writer(private val bytes: ByteArray) {
        private var position = 0
        fun ascii(value: String) { value.forEach { u8(it.code) } }
        fun u8(value: Int) { bytes[position++] = value.toByte() }
        fun u16(value: Int) { u8(value); u8(value ushr 8) }
        fun u32(value: Long) { repeat(4) { u8((value ushr (it * 8)).toInt()) } }
        fun u64(value: Long) { repeat(8) { u8((value ushr (it * 8)).toInt()) } }
        fun bytes(value: ByteArray) { value.copyInto(bytes, position); position += value.size }
    }
}
