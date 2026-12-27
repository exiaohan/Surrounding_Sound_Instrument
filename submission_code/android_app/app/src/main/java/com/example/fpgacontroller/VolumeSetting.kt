package com.example.fpgacontroller

/** Keep the pre-mute level on the device; only the slider displays zero while muted. */
internal data class VolumeSetting(val level: Int, val muted: Boolean) {
    val sliderLevel: Int get() = if (muted) 0 else level.coerceIn(0, 100)

    fun drag(value: Float): VolumeSetting = VolumeSetting(value.toInt().coerceIn(0, 100), false)
    fun mute(enabled: Boolean): VolumeSetting = copy(muted = enabled)
}
