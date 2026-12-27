package com.example.fpgacontroller

/** A sticky device status is one failure, even after the user dismisses its message. */
internal class DeviceStatusErrorGate {
    private data class Failure(val bootId: String, val musicId: String, val recordingId: String, val code: String)
    private var previous: Failure? = null

    fun observe(bootId: String, musicId: String, recordingId: String, code: String?): String? {
        val next = code?.takeIf { it.isNotBlank() }?.let { Failure(bootId, musicId, recordingId, it) }
        if (next == previous) return null
        previous = next
        return next?.code
    }
}
