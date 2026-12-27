package com.example.fpgacontroller.audio

import org.junit.Assert.assertEquals
import org.junit.Assert.fail
import org.junit.Test
import java.util.zip.CRC32

class RecordingBatchCheckpointTest {
    @Test fun validatesCombinedCrcAndAdvancesByExplicitBlockCount() {
        val bytes = ByteArray(3 * RecordingByteLimit.MAX_AUDIO_BLOCK_BYTES) { (it * 31).toByte() }
        val checkpoint = RecordingChunkCheckpointing.validateAndAdvance(
            currentSequence = 14,
            currentBytes = 64_000,
            chunkSequence = 14,
            chunkOffset = 64_000,
            blockCount = 3,
            chunkBytes = bytes,
            expectedCrc32 = CRC32().apply { update(bytes) }.value,
        )

        assertEquals(17L, checkpoint.nextSequence)
        assertEquals(bytes.size, checkpoint.acceptedBytes)
        assertEquals(64_000L + bytes.size, checkpoint.totalBytes)
    }

    @Test fun rejectsBadCrcWrongOffsetAndImplicitBlockCounts() {
        val bytes = ByteArray(16) { it.toByte() }
        val crc = CRC32().apply { update(bytes) }.value
        fun validate(offset: Long = 0, count: Int = 1, checksum: Long = crc) =
            RecordingChunkCheckpointing.validateAndAdvance(0, 0, 0, offset, count, bytes, checksum)

        for (action in listOf<() -> Unit>(
            { validate(checksum = crc xor 1L) },
            { validate(offset = 4) },
            { validate(count = 0) },
            { validate(count = RecordingByteLimit.MAX_AUDIO_BATCH_BLOCKS + 1) },
        )) {
            try {
                action()
                fail("Invalid batch checkpoint was accepted")
            } catch (_: IllegalArgumentException) {
                // The caller will mark the recording incomplete without ACKing this batch.
            }
        }
    }

    @Test fun truncatesOnlyAtTheLimitAndAdvancesPastTheConsumedBatch() {
        val limit = RecordingByteLimit.MAX_BYTES
        val remaining = ByteArray(3 * RecordingByteLimit.MAX_AUDIO_BLOCK_BYTES + 64) { it.toByte() }
        val checkpoint = RecordingChunkCheckpointing.validateAndAdvance(
            currentSequence = 50,
            currentBytes = limit - 20,
            chunkSequence = 50,
            chunkOffset = limit - 20,
            blockCount = 4,
            chunkBytes = remaining,
            expectedCrc32 = CRC32().apply { update(remaining) }.value,
        )

        assertEquals(20, checkpoint.acceptedBytes)
        assertEquals(limit, checkpoint.totalBytes)
        assertEquals(54L, checkpoint.nextSequence)
    }

    @Test fun restartTruncatesUncommittedPcmSuffixToAlignedCheckpoint() {
        val recovery = RecordingCheckpointRecovery.restore(
            checkpointedBytes = 32_000,
            actualPcmBytes = 3L * RecordingByteLimit.MAX_AUDIO_BLOCK_BYTES,
        )
        assertEquals(32_000L, recovery.bytesToKeep)
        assertEquals(true, recovery.canResume)

        val missingDurableData = RecordingCheckpointRecovery.restore(40_000, 32_000)
        assertEquals(32_000L, missingDurableData.bytesToKeep)
        assertEquals(false, missingDurableData.canResume)
        val unalignedCheckpoint = RecordingCheckpointRecovery.restore(32_003, 48_000)
        assertEquals(32_000L, unalignedCheckpoint.bytesToKeep)
        assertEquals(false, unalignedCheckpoint.canResume)
    }

    @Test fun dataSyncMustSucceedBeforeTheCheckpointCanAdvance() {
        val operations = mutableListOf<String>()
        RecordingCheckpointCommit.commit(
            syncPcm = { operations += "pcm-sync" },
            persistCheckpoint = { operations += "checkpoint" },
        )
        assertEquals(listOf("pcm-sync", "checkpoint"), operations)

        operations.clear()
        try {
            RecordingCheckpointCommit.commit(
                syncPcm = { operations += "pcm-sync"; error("disk sync failed") },
                persistCheckpoint = { operations += "checkpoint" },
            )
            fail("Checkpoint must not advance when PCM sync fails")
        } catch (_: IllegalStateException) {
            assertEquals(listOf("pcm-sync"), operations)
        }
    }
}
