package com.example.fpgacontroller.midi

/**
 * What the converter did on one device output channel, for the per-channel display.
 * Channel numbers are 1-based; [sources] are the score's source channels routed here.
 */
data class DeviceChannelSummary(
    val channel: Int,
    val sources: List<Int>,
    /** True when two or more source parts share this channel through [PcmMerge]. */
    val merged: Boolean = false,
    /** FM channel playing a DX7 category approximation of a GM program. */
    val fmApproximation: Boolean = false,
    val octaveShiftedNotes: Int = 0,
    val removedNotes: Int = 0,
    /** Merged parts' controllers other than volume, expression and sustain that were dropped. */
    val droppedControls: Int = 0,
    /** Substitutions such as an uninstalled bank or drum kit replaced by its GM equivalent. */
    val fallbacks: List<String> = emptyList(),
)

/** A source part left out because the song has more parts than the device channels hold. */
data class OmittedPart(val sourceChannel: Int, val notes: Int)

internal object DeviceChannels {
    /** Adds [OctaveFit] and CH15 override results to the router's per-channel summaries. */
    fun withNoteChanges(
        summaries: Map<Int, DeviceChannelSummary>,
        fit: OctaveFit.Result,
        ch15RemovedNotes: Int,
    ): Map<Int, DeviceChannelSummary> = summaries.mapValues { (index, summary) ->
        summary.copy(
            octaveShiftedNotes = summary.octaveShiftedNotes + (fit.shifted[index] ?: 0),
            removedNotes = summary.removedNotes + (fit.removed[index] ?: 0) +
                if (index == Channel15Override.OUTPUT_CHANNEL) ch15RemovedNotes else 0,
        )
    }
}
