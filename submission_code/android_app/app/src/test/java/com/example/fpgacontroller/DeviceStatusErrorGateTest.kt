package com.example.fpgacontroller

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class DeviceStatusErrorGateTest {
    @Test fun stickyCaptureFailureOnlyNotifiesOnceAcrossRepeatedPolls() {
        val gate = DeviceStatusErrorGate()
        assertEquals("RECORDING_INCOMPLETE", gate.observe("boot", "song", "clip", "RECORDING_INCOMPLETE"))
        repeat(120) { assertNull(gate.observe("boot", "song", "clip", "RECORDING_INCOMPLETE")) }
    }

    @Test fun anotherRecordingOrDeviceCanNotifyTheSameError() {
        val gate = DeviceStatusErrorGate()
        gate.observe("boot", "song", "clip1", "RECORDING_INCOMPLETE")
        assertEquals("RECORDING_INCOMPLETE", gate.observe("boot", "song", "clip2", "RECORDING_INCOMPLETE"))
        assertEquals("RECORDING_INCOMPLETE", gate.observe("reboot", "song", "clip2", "RECORDING_INCOMPLETE"))
    }

    @Test fun recoveryRearmsTheGateWithoutProducingAFailure() {
        val gate = DeviceStatusErrorGate()
        gate.observe("boot", "song", "clip", "RECORDING_INCOMPLETE")
        assertNull(gate.observe("boot", "song", "clip", ""))
        assertEquals("RECORDING_INCOMPLETE", gate.observe("boot", "song", "clip", "RECORDING_INCOMPLETE"))
    }
}
