package com.example.fpgacontroller.network

import java.util.zip.CRC32
import org.junit.Assert.assertEquals
import org.junit.Assert.assertThrows
import org.junit.Test

class AudioBatchValidationTest {
    private fun crc(bytes: ByteArray) = CRC32().apply { update(bytes) }.value

    @Test fun acceptsAnEntireMaximumBatchAndLegacySingleBlock() {
        val batch = ByteArray(16 * 16384) { it.toByte() }
        AudioBatchValidation.validate(9, 16, 9, 16384L * 9, crc(batch), 16, batch)
        val legacy = ByteArray(4096)
        AudioBatchValidation.validate(0, 1, 0, 0, crc(legacy), 1, legacy)
    }

    @Test fun acceptsShortBlocksUsingExplicitSequenceCount() {
        val short = ByteArray(12)
        AudioBatchValidation.validate(8, 16, 8, 16384L * 8, crc(short), 1, short)
        val lastShort = ByteArray(16384 + 12)
        AudioBatchValidation.validate(8, 16, 8, 16384L * 8, crc(lastShort), 2, lastShort)
    }

    @Test fun rejectsImpossibleBlockCountsAndOversizedBodies() {
        val bytes = ByteArray(16384)
        for (count in listOf(0, -1, 17)) {
            val error = assertThrows(ProtocolException::class.java) {
                AudioBatchValidation.validate(0, 16, 0, 0, crc(bytes), count, bytes)
            }
            assertEquals("AUDIO_HEADER_INVALID", error.code)
        }
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 1, 0, 0, crc(bytes), 2, bytes)
        }
        val tooLarge = ByteArray(16388)
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, 0, crc(tooLarge), 1, tooLarge)
        }
        val forgedCount = ByteArray(64)
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, 0, crc(forgedCount), 16, forgedCount)
        }
    }

    @Test fun rejectsCorruptionWrongSequenceAndMisalignedFrames() {
        val bytes = ByteArray(16384)
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, 0, crc(bytes) xor 1, 1, bytes)
        }
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 1, 0, crc(bytes), 1, bytes)
        }
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, 2, crc(bytes), 1, bytes)
        }
        val unaligned = ByteArray(5)
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, 0, crc(unaligned), 1, unaligned)
        }
    }

    @Test fun rejectsCounterOverflowBeforeCheckpointUpdates() {
        val bytes = ByteArray(16)
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(Long.MAX_VALUE, 16, Long.MAX_VALUE, 0, crc(bytes), 1, bytes)
        }
        assertThrows(ProtocolException::class.java) {
            AudioBatchValidation.validate(0, 16, 0, Long.MAX_VALUE - 3, crc(bytes), 1, bytes)
        }
    }
}
