package com.example.fpgacontroller.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class PcmWavHeaderTest {
    @Test
    fun emitsCanonicalPcm16StereoHeader() {
        val header = PcmWavHeader.create(dataBytes = 16, sampleRate = 44_100, channels = 2)
        assertEquals("RIFF", String(header, 0, 4, Charsets.US_ASCII))
        assertEquals(52L, le32(header, 4))
        assertEquals("WAVEfmt ", String(header, 8, 8, Charsets.US_ASCII))
        assertEquals(16L, le32(header, 16))
        assertEquals(1, le16(header, 20))
        assertEquals(2, le16(header, 22))
        assertEquals(44_100L, le32(header, 24))
        assertEquals(176_400L, le32(header, 28))
        assertEquals(4, le16(header, 32))
        assertEquals(16, le16(header, 34))
        assertEquals("data", String(header, 36, 4, Charsets.US_ASCII))
        assertEquals(16L, le32(header, 40))
    }

    @Test
    fun rejectsLengthsThatCannotFitRiffChunkFields() {
        assertThrows(IllegalArgumentException::class.java) {
            PcmWavHeader.create(dataBytes = 0xFFFFFFFFL, sampleRate = 44_100, channels = 2)
        }
    }

    private fun le16(bytes: ByteArray, offset: Int): Int =
        (bytes[offset].toInt() and 0xff) or ((bytes[offset + 1].toInt() and 0xff) shl 8)

    private fun le32(bytes: ByteArray, offset: Int): Long =
        (0..3).fold(0L) { acc, i -> acc or ((bytes[offset + i].toLong() and 0xff) shl (8 * i)) }
}
