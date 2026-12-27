package com.example.fpgacontroller

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test

class VolumeSettingTest {
    @Test fun muteDisplaysZeroAndRestoresExactPreviousLevel() {
        val original = VolumeSetting(63, false)
        val muted = original.mute(true)
        assertEquals(0, muted.sliderLevel)
        assertEquals(63, muted.level)
        assertEquals(original, muted.mute(false))
        assertEquals(63, muted.mute(true).mute(false).sliderLevel)
    }

    @Test fun draggingWhileMutedReplacesPreviousLevelAndUnmutes() {
        val changed = VolumeSetting(82, true).drag(24f)
        assertFalse(changed.muted)
        assertEquals(24, changed.sliderLevel)
        assertEquals(24, changed.mute(true).mute(false).sliderLevel)
    }

    @Test fun zeroRemainsAValidRestoreAndDragLevel() {
        assertEquals(0, VolumeSetting(0, false).mute(true).mute(false).sliderLevel)
        val zero = VolumeSetting(72, true).drag(0f)
        assertFalse(zero.muted)
        assertEquals(0, zero.level)
        assertEquals(100, zero.drag(200f).sliderLevel)
        assertEquals(0, zero.drag(-2f).sliderLevel)
    }

    @Test fun changingSliderRepeatedlyKeepsLastValueThroughMuteCycles() {
        var setting = VolumeSetting(70, false).mute(true)
        for (level in listOf(15f, 0f, 99f, 37f)) setting = setting.drag(level)
        assertEquals(37, setting.level)
        assertEquals(37, setting.mute(true).mute(false).sliderLevel)
    }
}
