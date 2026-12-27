package com.example.fpgacontroller.ui

import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableLongStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.example.fpgacontroller.midi.ChannelActivity
import com.example.fpgacontroller.midi.DeviceChannelSummary
import com.example.fpgacontroller.midi.MidiChannelInfo
import com.example.fpgacontroller.network.FmVoice
import kotlinx.coroutines.delay

private const val DEVICE_CHANNELS = 16
private const val PIANO_CHANNEL = 3
private const val DRUM_CHANNEL = 16
private const val VISIBLE_SWITCHES = 3
private const val HIGHLIGHT_TICK_MS = 80L

private enum class ChannelKind(val label: String) { FM("FM"), PIANO("钢琴"), PCM("采样"), DRUM("鼓") }

private fun kindOf(channel: Int, info: MidiChannelInfo?): ChannelKind = when {
    info?.isFm == true || (info == null && channel <= 2) -> ChannelKind.FM
    channel == PIANO_CHANNEL -> ChannelKind.PIANO
    channel == DRUM_CHANNEL -> ChannelKind.DRUM
    else -> ChannelKind.PCM
}

/** Song channels laid out by device channel CH1–CH16, with sources and conversion tags. */
@Composable
internal fun ChannelsCard(track: TrackUi, state: AppUiState) {
    var expanded by remember(track.name) { mutableStateOf(false) }
    var showDetails by remember(track.name) { mutableStateOf(false) }
    val used = track.channels.filter { it.hasNotes }
    val positionMs = livePositionMs(state)
    val active = positionMs?.let { now ->
        used.map { it.channel }.filter { ChannelActivity.isActive(track.channelActivity[it], now) }.toSet()
    }.orEmpty()
    SurfaceCard {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
            Column(Modifier.weight(1f)) {
                Text("通道", style = MaterialTheme.typography.titleMedium)
                val omitted = track.omittedParts.size.takeIf { it > 0 }?.let { " · 省略 $it 个声部" }.orEmpty()
                Text("${used.size}/$DEVICE_CHANNELS 使用 · ${used.count { it.isFm }} FM$omitted",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            TextButton(onClick = { expanded = !expanded }) { Text(if (expanded) "收起" else "查看") }
        }
        if (positionMs != null && !expanded) {
            Spacer(Modifier.height(6.dp))
            ActiveStrip(used, active)
        }
        if (!expanded) return@SurfaceCard
        Spacer(Modifier.height(6.dp))
        Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
            for (channel in 1..DEVICE_CHANNELS) {
                val info = track.channels.firstOrNull { it.channel == channel }
                val summary = track.deviceChannels.firstOrNull { it.channel == channel }
                val fmVoice = if (track.uploaded && info?.isFm == true) state.fmVoices.firstOrNull { it.channel == channel } else null
                if (info == null || !info.hasNotes) UnusedChannelRow(channel)
                else ChannelRow(channel, info, summary, fmVoice, channel in active, positionMs)
            }
        }
        Spacer(Modifier.height(8.dp))
        Text(
            if (track.omittedParts.isEmpty()) "已省略：无"
            else "已省略：" + track.omittedParts.joinToString("、") { "源CH${it.sourceChannel}（${it.notes}个音符）" },
            style = MaterialTheme.typography.bodySmall,
            color = if (track.omittedParts.isEmpty()) MaterialTheme.colorScheme.onSurfaceVariant else MaterialTheme.colorScheme.error,
        )
        track.compatibilityNote?.let { note ->
            TextButton(onClick = { showDetails = !showDetails }, modifier = Modifier.heightIn(min = 48.dp)) {
                Text(if (showDetails) "收起转换详情" else "转换详情")
            }
            if (showDetails) Text(note, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
}

/**
 * Playback position for highlighting, or null when not playing or paused. The device reports
 * the position every 500 ms; while playing it advances locally between reports.
 */
@Composable
private fun livePositionMs(state: AppUiState): Long? {
    val playing = state.playback == PlaybackUiState.PLAYING
    if (!playing && state.playback != PlaybackUiState.PAUSED) return null
    var position by remember { mutableLongStateOf(state.positionMs) }
    LaunchedEffect(state.positionMs, playing) {
        val reported = state.positionMs
        val since = System.nanoTime()
        position = reported
        while (playing) {
            delay(HIGHLIGHT_TICK_MS)
            position = reported + (System.nanoTime() - since) / 1_000_000L
        }
    }
    return position
}

/** Compact row of the used channels; the sounding ones are lit. */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ActiveStrip(used: List<MidiChannelInfo>, active: Set<Int>) {
    val colors = MaterialTheme.colorScheme
    FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(6.dp)) {
        used.forEach { info ->
            val lit = info.channel in active
            val accent = accentOf(kindOf(info.channel, info))
            val fill by animateColorAsState(if (lit) accent else accent.copy(alpha = .12f), label = "channel-fill")
            Box(Modifier.size(width = 44.dp, height = 26.dp).background(fill, RoundedCornerShape(13.dp)),
                contentAlignment = Alignment.Center) {
                Text("${info.channel}", style = MaterialTheme.typography.labelLarge,
                    color = if (lit) colors.surface else accent, maxLines = 1)
            }
        }
    }
}

@Composable
private fun accentOf(kind: ChannelKind): Color {
    val colors = MaterialTheme.colorScheme
    return when (kind) {
        ChannelKind.FM -> colors.secondary
        ChannelKind.DRUM -> colors.tertiary
        else -> colors.primary
    }
}

@Composable
private fun UnusedChannelRow(channel: Int) {
    val colors = MaterialTheme.colorScheme
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 4.dp)) {
        ChannelBadge(channel, colors.outline)
        Spacer(Modifier.width(12.dp))
        Text("未使用", style = MaterialTheme.typography.bodySmall, color = colors.outline)
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun ChannelRow(
    channel: Int,
    info: MidiChannelInfo,
    summary: DeviceChannelSummary?,
    fmVoice: FmVoice?,
    sounding: Boolean,
    positionMs: Long?,
) {
    val colors = MaterialTheme.colorScheme
    val kind = kindOf(channel, info)
    val accent = accentOf(kind)
    val fill by animateColorAsState(if (sounding) accent.copy(alpha = .16f) else colors.surfaceContainerHigh, label = "row-fill")
    val edge by animateColorAsState(if (sounding) accent else Color.Transparent, label = "row-edge")
    // The instrument in effect at the playback position (the score may switch instruments).
    val current = positionMs?.let { now -> info.instrumentChanges.lastOrNull { it.timeUs / 1000L <= now } }
    Row(
        modifier = Modifier.fillMaxWidth().background(fill, RoundedCornerShape(14.dp))
            .border(1.5.dp, edge, RoundedCornerShape(14.dp))
            .padding(horizontal = 12.dp, vertical = 10.dp),
        verticalAlignment = Alignment.Top,
    ) {
        // Highlighting only changes colours, never sizes, so rows do not jump while playing.
        ChannelBadge(channel, accent, filled = sounding)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(kind.label, style = MaterialTheme.typography.labelMedium, color = accent)
                Spacer(Modifier.width(8.dp))
                Text(voiceName(info, fmVoice), style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium,
                    color = if (sounding) accent else colors.onSurface,
                    maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
            // Shown whether or not the song is playing (the first instrument when stopped).
            if (info.instrumentChanges.size > 1 && !info.isFm) {
                val shown = current ?: info.instrumentChanges.first()
                Text("${if (current != null) "当前乐器" else "起始乐器"}：${shown.displayName}", style = MaterialTheme.typography.bodySmall,
                    color = if (sounding) accent else colors.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            summary?.sources?.takeIf { it.isNotEmpty() }?.let { sources ->
                Text(sources.joinToString(" + ") { "源CH$it" }, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
            val tags = tagsOf(summary)
            if (tags.isNotEmpty()) {
                Spacer(Modifier.height(4.dp))
                FlowRow(horizontalArrangement = Arrangement.spacedBy(6.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    tags.forEach { (text, tone) -> StatusPill(text, tone = tone) }
                }
            }
            val switches = info.instrumentChanges.filterNot { it.isInitial }
            if (switches.isNotEmpty()) {
                Text("${switches.size} 次音色切换：" + switches.takeLast(VISIBLE_SWITCHES).joinToString("、") { it.displayName } +
                    if (switches.size > VISIBLE_SWITCHES) "…" else "",
                    style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant, maxLines = 2, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

@Composable
private fun ChannelBadge(channel: Int, accent: Color, filled: Boolean = false) {
    val fill by animateColorAsState(if (filled) accent else accent.copy(alpha = .16f), label = "badge-fill")
    val text by animateColorAsState(if (filled) MaterialTheme.colorScheme.surface else accent, label = "badge-text")
    Box(Modifier.size(width = 52.dp, height = 28.dp).background(fill, RoundedCornerShape(14.dp)),
        contentAlignment = Alignment.Center) {
        Text("CH$channel", style = MaterialTheme.typography.labelLarge, color = text, maxLines = 1)
    }
}

private fun voiceName(info: MidiChannelInfo, fmVoice: FmVoice?): String = when {
    fmVoice != null -> "${FmVoiceCatalog.banks[fmVoice.bank]} · ${FmVoiceCatalog.voices[fmVoice.bank][fmVoice.program]}"
    !info.routedVoiceName.isNullOrBlank() -> info.routedVoiceName
    else -> info.instrumentChanges.map { it.displayName }.distinct().take(3).joinToString(" / ")
        .ifEmpty { if (info.isPercussion) "打击乐" else "未指定乐器" }
}

private fun tagsOf(summary: DeviceChannelSummary?): List<Pair<String, PillTone>> {
    if (summary == null) return emptyList()
    return buildList {
        if (summary.merged) add("合并" to PillTone.ACCENT)
        if (summary.fmApproximation) add("GM近似" to PillTone.POSITIVE)
        if (summary.octaveShiftedNotes > 0) add("移八度 ${summary.octaveShiftedNotes}" to PillTone.NEUTRAL)
        if (summary.removedNotes > 0) add("省略 ${summary.removedNotes} 音符" to PillTone.WARNING)
        if (summary.droppedControls > 0) add("省略 ${summary.droppedControls} 控制器" to PillTone.NEUTRAL)
        summary.fallbacks.forEach { add(it to PillTone.NEUTRAL) }
    }
}
