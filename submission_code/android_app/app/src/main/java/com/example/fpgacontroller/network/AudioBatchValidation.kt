package com.example.fpgacontroller.network

import java.util.zip.CRC32

/** Validate the whole response before any PCM or sequence checkpoint is advanced. */
internal object AudioBatchValidation {
    fun validate(requestedSequence: Long, requestedBlocks: Int, sequence: Long, offset: Long,
                 checksum: Long, blockCount: Int, bytes: ByteArray) {
        if (sequence < 0 || offset < 0 || offset % 4L != 0L || checksum !in 0..0xFFFFFFFFL ||
            blockCount !in 1..requestedBlocks || requestedBlocks !in 1..16 ||
            sequence > Long.MAX_VALUE - blockCount || offset > Long.MAX_VALUE - bytes.size) {
            throw ProtocolException("AUDIO_HEADER_INVALID", "音频批量序号、偏移或块数无效")
        }
        if (sequence != requestedSequence || bytes.size < (blockCount - 1) * 16384 + 4 ||
            bytes.size > blockCount * 16384 || bytes.size % 4 != 0 ||
            CRC32().apply { update(bytes) }.value != checksum) {
            throw ProtocolException("AUDIO_CHUNK_INVALID", "收到的音频数据校验失败")
        }
    }
}
