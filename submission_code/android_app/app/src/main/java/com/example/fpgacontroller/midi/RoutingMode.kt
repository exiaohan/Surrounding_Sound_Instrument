package com.example.fpgacontroller.midi

/** How imported parts are arranged onto the 138K's FM (CH1/CH2) and PCM (CH3–CH15) channels. */
enum class RoutingMode(val label: String, val description: String) {
    /** Parts use PCM samples first; FM takes only parts no PCM channel can host. */
    PCM_LEAD("PCM主导", "声部优先使用采样音色，FM 仅用于采样声道排不下的声部。"),

    /**
     * Parts are packed onto the two FM channels until neither can take another part (simultaneous
     * notes with different voices, or over 32 voices); the rest use PCM. Parts with their own DX7
     * voice go first, then category approximations, each ordered by note count.
     */
    FM_LEAD("FM主导", "声部尽量放入 CH1/CH2 FM 声道，有对应 FM 音色的声部优先；FM 放不下时再使用采样音色。");

    companion object {
        fun fromName(name: String?): RoutingMode = entries.firstOrNull { it.name == name } ?: PCM_LEAD
    }
}
