package com.example.fpgacontroller.audio

import org.junit.Assert.assertEquals
import org.junit.Test

class RecordingByteLimitTest {
    @Test fun acceptsOnlyFrameAlignedBytesAtTheLimit() {
        assertEquals(8L, RecordingByteLimit.acceptedBytes(RecordingByteLimit.MAX_BYTES - 8, 12, 4))
        assertEquals(4L, RecordingByteLimit.acceptedBytes(RecordingByteLimit.MAX_BYTES - 5, 8, 4))
        assertEquals(0L, RecordingByteLimit.acceptedBytes(RecordingByteLimit.MAX_BYTES, 8, 4))
        assertEquals(0L, RecordingByteLimit.acceptedBytes(RecordingByteLimit.MAX_BYTES + 1, 8, 4))
    }

    @Test fun allowsSmallerChunksAndNeverExceedsOneHundredMib() {
        assertEquals(4096L, RecordingByteLimit.acceptedBytes(0, 4096, 4))
        assertEquals(RecordingByteLimit.MAX_BYTES, RecordingByteLimit.MAX_BYTES / 4 * 4)
        assertEquals(0L, RecordingByteLimit.acceptedBytes(RecordingByteLimit.MAX_BYTES - 2, 1, 4))
    }

    @Test fun recoversWhenEitherDurableMarkerOrPcmLengthReachedTheLimit() {
        assertEquals(true, RecordingByteLimit.needsRecovery("limit_reached", 0, 0))
        assertEquals(true, RecordingByteLimit.needsRecovery("receiving", RecordingByteLimit.MAX_BYTES, 0))
        assertEquals(true, RecordingByteLimit.needsRecovery("receiving", 0, RecordingByteLimit.MAX_BYTES))
        assertEquals(false, RecordingByteLimit.needsRecovery("receiving", 4096, 4096))
    }
}
