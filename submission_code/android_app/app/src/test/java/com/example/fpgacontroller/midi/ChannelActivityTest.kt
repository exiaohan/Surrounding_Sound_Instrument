package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class ChannelActivityTest {
    private fun ev(ms: Long, vararg bytes: Int) = TimedChannelEvent(ms * 1000, ByteArray(bytes.size) { bytes[it].toByte() })

    @Test
    fun overlappingNotesFormOneWindowAndCloseGapsMerge() {
        val windows = ChannelActivity.windows(listOf(
            ev(0, 0x93, 60, 90), ev(200, 0x93, 64, 90), ev(400, 0x83, 60, 0), ev(600, 0x83, 64, 0), // 0..600
            ev(700, 0x93, 62, 90), ev(900, 0x83, 62, 0), // gap 100 ms <= 150: merged -> 0..900
            ev(2000, 0x93, 62, 90), ev(2300, 0x83, 62, 0), // separate window
        ))
        assertArrayEquals(longArrayOf(0, 900, 2000, 2300), windows.getValue(4))
        assertTrue(ChannelActivity.isActive(windows[4], 650))
        assertFalse(ChannelActivity.isActive(windows[4], 1500))
        assertTrue(ChannelActivity.isActive(windows[4], 2299))
        assertFalse(ChannelActivity.isActive(windows[4], 2300))
        assertFalse(ChannelActivity.isActive(windows[5], 0))
    }

    @Test
    fun shortDrumHitsStayVisibleAndChannelsAreOneBased() {
        val windows = ChannelActivity.windows(listOf(ev(1000, 0x9F, 36, 100), ev(1005, 0x8F, 36, 0)))
        assertEquals(setOf(16), windows.keys)
        assertArrayEquals(longArrayOf(1000, 1150), windows.getValue(16))
    }
}
