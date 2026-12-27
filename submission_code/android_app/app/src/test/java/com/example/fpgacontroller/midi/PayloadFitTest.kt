package com.example.fpgacontroller.midi

import com.example.fpgacontroller.midi.SmfParser.TimedChannelEvent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class PayloadFitTest {
    private fun ev(timeUs: Long, vararg bytes: Int) = TimedChannelEvent(timeUs, ByteArray(bytes.size) { bytes[it].toByte() })
    private fun List<TimedChannelEvent>.notes() = filter { (it.bytes[0].toInt() and 0xe0) == 0x80 }

    @Test
    fun aSongThatFitsIsReturnedUnchanged() {
        val events = listOf(ev(0, 0xb3, 11, 100), ev(0, 0xb3, 11, 100), ev(0, 0x93, 60, 90))
        val result = PayloadFit.fit(events) { true }
        assertSame(events, result.events)
        assertNull(PayloadFit.notice(result))
    }

    @Test
    fun repeatedControllerValuesGoFirstAndNotesAreNeverTouched() {
        val events = listOf(
            ev(0, 0xb3, 11, 100), ev(1_000, 0xb3, 11, 100), ev(2_000, 0xb3, 11, 90),
            ev(3_000, 0xb3, 64, 127), ev(3_000, 0xb3, 64, 127), // pedal repeats stay
            ev(4_000, 0x93, 60, 90), ev(5_000, 0x83, 60, 0),
        )
        val result = PayloadFit.fit(events) { it.size <= 6 }
        assertEquals(1, result.removedRedundant)
        assertEquals(0, result.thinned)
        assertEquals(events.notes(), result.events.notes())
        assertEquals(listOf(100, 90), result.events.filter { it.bytes[1].toInt() == 11 }.map { it.bytes[2].toInt() })
    }

    @Test
    fun denseRampsKeepTheirLastValue() {
        // A 1 ms expression ramp 0..99 and a note; thinning keeps the ramp's final value 99.
        val ramp = (0 until 100).map { ev(it * 1_000L, 0xb4, 11, it) }
        val events = ramp + listOf(ev(0, 0x94, 64, 100), ev(200_000, 0x84, 64, 0))
        val result = PayloadFit.fit(events) { it.size <= 40 }
        assertTrue(result.thinned > 0 && result.events.size <= 40)
        assertEquals(99, result.events.last { it.bytes[1].toInt() == 11 && (it.bytes[0].toInt() and 0xf0) == 0xb0 }.bytes[2].toInt())
        assertEquals(events.notes(), result.events.notes())
        assertTrue(PayloadFit.notice(result).orEmpty().contains("毫秒精简"))
    }
}
