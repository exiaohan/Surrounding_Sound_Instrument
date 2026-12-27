package com.example.fpgacontroller.audio

/** Keeps locally stored PCM frame-aligned and within the per-recording disk budget. */
internal object RecordingByteLimit {
    const val MAX_BYTES = 100L * 1024L * 1024L
    const val MAX_AUDIO_BATCH_BLOCKS = 16
    const val MAX_AUDIO_BLOCK_BYTES = 16 * 1024
    const val FRAME_BYTES = 4

    fun acceptedBytes(currentBytes: Long, incomingBytes: Int, frameBytes: Int): Long {
        require(currentBytes >= 0L && incomingBytes >= 0 && frameBytes > 0)
        val available = (MAX_BYTES - currentBytes).coerceAtLeast(0L)
        val accepted = minOf(available, incomingBytes.toLong())
        return accepted - accepted % frameBytes
    }

    fun needsRecovery(sidecarState: String?, sidecarBytes: Long, pcmBytes: Long): Boolean =
        sidecarState == "limit_reached" || sidecarBytes >= MAX_BYTES || pcmBytes >= MAX_BYTES
}

internal data class RecordingChunkCheckpoint(
    val nextSequence: Long,
    val acceptedBytes: Int,
    val totalBytes: Long,
)

internal data class RecordingLocalRecovery(val bytesToKeep: Long, val canResume: Boolean)

/** Discards data written after the last committed sidecar checkpoint on restart. */
internal object RecordingCheckpointRecovery {
    fun restore(checkpointedBytes: Long, actualPcmBytes: Long): RecordingLocalRecovery {
        require(checkpointedBytes >= 0L && actualPcmBytes >= 0L)
        val bounded = minOf(checkpointedBytes, actualPcmBytes, RecordingByteLimit.MAX_BYTES)
        val aligned = bounded - bounded % RecordingByteLimit.FRAME_BYTES
        return RecordingLocalRecovery(aligned, checkpointedBytes <= actualPcmBytes &&
            checkpointedBytes <= RecordingByteLimit.MAX_BYTES && checkpointedBytes % RecordingByteLimit.FRAME_BYTES == 0L)
    }
}

/** Validate the network batch and calculate the checkpoint to commit after PCM sync. */
internal object RecordingChunkCheckpointing {
    fun validateAndAdvance(
        currentSequence: Long,
        currentBytes: Long,
        chunkSequence: Long,
        chunkOffset: Long,
        blockCount: Int,
        chunkBytes: ByteArray,
        expectedCrc32: Long,
    ): RecordingChunkCheckpoint {
        require(currentSequence >= 0 && currentBytes in 0..RecordingByteLimit.MAX_BYTES)
        require(currentBytes % RecordingByteLimit.FRAME_BYTES == 0L) { "Local PCM checkpoint is not frame aligned" }
        require(chunkSequence == currentSequence && chunkOffset == currentBytes) { "Audio sequence or offset is discontinuous" }
        require(blockCount in 1..RecordingByteLimit.MAX_AUDIO_BATCH_BLOCKS) { "Audio block count is out of range" }
        require(chunkBytes.isNotEmpty() && chunkBytes.size % RecordingByteLimit.FRAME_BYTES == 0) { "Audio batch is not frame aligned" }
        require(chunkBytes.size <= blockCount * RecordingByteLimit.MAX_AUDIO_BLOCK_BYTES &&
            chunkBytes.size > (blockCount - 1) * RecordingByteLimit.MAX_AUDIO_BLOCK_BYTES) {
            "Audio batch length does not match its explicit block count"
        }
        require(expectedCrc32 in 0..0xFFFFFFFFL) { "Audio CRC is out of range" }
        val crc32 = java.util.zip.CRC32().apply { update(chunkBytes) }.value
        require(crc32 == expectedCrc32) { "Audio CRC does not match" }
        val acceptedBytes = RecordingByteLimit.acceptedBytes(
            currentBytes,
            chunkBytes.size,
            RecordingByteLimit.FRAME_BYTES,
        ).toInt()
        return RecordingChunkCheckpoint(
            nextSequence = Math.addExact(currentSequence, blockCount.toLong()),
            acceptedBytes = acceptedBytes,
            totalBytes = currentBytes + acceptedBytes,
        )
    }
}

/** Keeps the durable write ahead of the sequence checkpoint used to ACK the device. */
internal object RecordingCheckpointCommit {
    fun commit(syncPcm: () -> Unit, persistCheckpoint: () -> Unit) {
        syncPcm()
        persistCheckpoint()
    }
}
