package com.example.fpgacontroller.midi

import java.io.ByteArrayOutputStream
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

class SetupSysExTest {
    // SysEx bodies after F0, ending in F7.
    private val gsReset = bytes(0x41, 0x10, 0x42, 0x12, 0x40, 0x00, 0x7f, 0x00, 0x41, 0xf7)
    private val gsSystemMode = bytes(0x41, 0x10, 0x42, 0x12, 0x00, 0x00, 0x7f, 0x00, 0x01, 0xf7)
    private val gsReverbMacro = bytes(0x41, 0x10, 0x42, 0x12, 0x40, 0x01, 0x30, 0x04, 0x0b, 0xf7)
    private val gsPartEqSwitch = bytes(0x41, 0x10, 0x42, 0x12, 0x40, 0x41, 0x20, 0x00, 0x7f, 0xf7)
    private val masterVolume = bytes(0x7f, 0x7f, 0x04, 0x01, 0x00, 0x7f, 0xf7)
    // GS "use for rhythm part" on part 1: changes which channel plays drums, so it must not be dropped.
    private val gsRhythmPart = bytes(0x41, 0x10, 0x42, 0x12, 0x40, 0x11, 0x15, 0x01, 0x19, 0xf7)

    @Test
    fun unsupportedGlobalSetupIsDroppedSoTheSongCanBeRearranged() {
        val song = smf(concat(
            sysex(0, gsSystemMode), sysex(10, gsReset), sysex(10, gsReverbMacro), sysex(0, gsPartEqSwitch), sysex(0, masterVolume),
            bytes(0, 0xC3, 40, 0, 0x93, 60, 100, 100, 0x83, 60, 0),
            bytes(0, 0xFF, 0x2F, 0),
        ))
        for (mode in RoutingMode.entries) {
            val parsed = SmfParser.parseForSampleChannels(song, mode = mode)
            assertTrue(parsed.channelMapping.containsKey(4))
            val notice = parsed.routingNotice.orEmpty()
            assertTrue(notice, notice.contains("已省略5条设备不支持的 GS/通用系统设置"))
            assertFalse("no system messages are sent", parsed.music.requiresFpm3)
        }
    }

    @Test
    fun gsPartParametersStillBlockRearrangement() {
        val song = smf(concat(sysex(0, gsReset), sysex(0, gsRhythmPart),
            bytes(0, 0x93, 60, 100, 100, 0x83, 60, 0), bytes(0, 0xFF, 0x2F, 0)))
        try {
            SmfParser.parseForSampleChannels(song)
            fail("a GS part parameter must not be dropped")
        } catch (e: MidiParseException) {
            assertEquals("曲目含无法识别的系统信息，无法确定它属于哪个声部，不能安全重排。", e.message)
        }
    }

    private fun sysex(delta: Int, body: ByteArray) = concat(bytes(delta, 0xF0, body.size), body)

    private fun smf(track: ByteArray): ByteArray = ByteArrayOutputStream().apply {
        write("MThd".toByteArray(Charsets.US_ASCII))
        write(be32(6)); write(be16(0)); write(be16(1)); write(be16(480))
        write("MTrk".toByteArray(Charsets.US_ASCII)); write(be32(track.size)); write(track)
    }.toByteArray()

    private fun be16(value: Int) = byteArrayOf((value ushr 8).toByte(), value.toByte())
    private fun be32(value: Int) = byteArrayOf((value ushr 24).toByte(), (value ushr 16).toByte(), (value ushr 8).toByte(), value.toByte())
    private fun bytes(vararg values: Int) = ByteArray(values.size) { values[it].toByte() }
    private fun concat(vararg arrays: ByteArray) = ByteArrayOutputStream().apply { arrays.forEach(::write) }.toByteArray()
}
