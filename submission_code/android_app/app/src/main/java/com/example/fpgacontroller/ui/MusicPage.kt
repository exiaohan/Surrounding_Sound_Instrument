package com.example.fpgacontroller.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.Button
import androidx.compose.material3.FilterChip
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Slider
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.example.fpgacontroller.midi.RoutingMode

@Composable
internal fun MusicPage(state: AppUiState, actions: AppActions) {
    PageColumn {
        DevicePickerCard(state, actions)
        NowPlayingCard(state, actions)
        RoutingModeCard(state, actions)
        state.track?.takeIf { it.channels.isNotEmpty() }?.let { ChannelsCard(it, state) }
        RecordingToggleCard(state, actions)
    }
}

@Composable
private fun NowPlayingCard(state: AppUiState, actions: AppActions) {
    val track = state.track
    SurfaceCard {
        Row(verticalAlignment = Alignment.CenterVertically) {
            GlyphBadge(GlyphKind.MUSIC, size = 48.dp)
            Spacer(Modifier.width(14.dp))
            Column(Modifier.weight(1f)) {
                SectionLabel(if (track == null) "曲目" else "当前曲目")
                Text(track?.name ?: "选择音乐文件", style = MaterialTheme.typography.titleLarge, maxLines = 2, overflow = TextOverflow.Ellipsis)
                if (track != null) {
                    Text(buildList {
                        add(formatTime(track.durationMs))
                        if (track.tracks > 0) add("${track.tracks} 音轨")
                        if (track.channels.isNotEmpty()) add("${track.channels.size} 通道")
                    }.joinToString("  ·  "), style = MaterialTheme.typography.bodyMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
            }
        }
        Spacer(Modifier.height(16.dp))
        TrackActions(state, actions)
        if (track?.uploaded == true) {
            Spacer(Modifier.height(18.dp))
            HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
            Spacer(Modifier.height(14.dp))
            Transport(track, state, actions)
        }
    }
}

/** User choice between PCM-led (original) and FM-led arrangement; changing it re-converts the track. */
@Composable
private fun RoutingModeCard(state: AppUiState, actions: AppActions) {
    val editable = !state.isBusy && !state.playbackLocked
    SurfaceCard {
        SectionLabel("编排模式")
        Spacer(Modifier.height(8.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
            RoutingMode.entries.forEach { mode ->
                FilterChip(
                    selected = state.routingMode == mode,
                    onClick = { actions.setRoutingMode(mode) },
                    label = { Text(mode.label) },
                    enabled = editable,
                    modifier = Modifier.weight(1f).heightInMin48(),
                )
            }
        }
        Spacer(Modifier.height(6.dp))
        Text(
            when {
                state.playbackLocked -> "重置曲目后可切换编排模式。"
                state.track != null -> "${state.routingMode.description}切换后需重新发送曲目。"
                else -> state.routingMode.description
            },
            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun TrackActions(state: AppUiState, actions: AppActions) {
    val track = state.track
    Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        OutlinedButton(
            onClick = actions::importMidi,
            enabled = !state.isBusy && !state.playbackLocked,
            modifier = Modifier.weight(1f).heightInMin48(),
        ) {
            Glyph(GlyphKind.FOLDER, size = 18.dp)
            Spacer(Modifier.width(8.dp))
            Text(if (state.playbackLocked) "先重置曲目" else if (track == null) "选择音乐" else "更换音乐")
        }
        if (track != null && !track.uploaded) {
            Button(
                onClick = actions::upload,
                enabled = state.connected && state.midiSupported && (!track.requiresExtendedMidi || state.extendedMidiSupported) && !state.isBusy,
                modifier = Modifier.weight(1f).heightInMin48(),
            ) {
                Glyph(GlyphKind.UPLOAD, size = 18.dp)
                Spacer(Modifier.width(8.dp))
                Text("发送到设备")
            }
        }
    }
    if (track?.requiresExtendedMidi == true && state.connected && !state.extendedMidiSupported) {
        Spacer(Modifier.height(8.dp))
        Text("这首曲目需要更新设备软件后才能发送。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
    }
    if (track?.uploaded == true && state.resourcesFailed) {
        Spacer(Modifier.height(8.dp))
        FilledTonalButton(onClick = actions::retryResourcePreparation, enabled = !state.isBusy && state.connected,
            modifier = Modifier.fillMaxWidth().heightInMin48()) { Text("重试准备音色") }
    }
}

@Composable
private fun Transport(track: TrackUi, state: AppUiState, actions: AppActions) {
    var seekDraft by remember { mutableFloatStateOf(state.positionMs.toFloat()) }
    var draggingSeek by remember { mutableStateOf(false) }
    LaunchedEffect(state.positionMs, draggingSeek) { if (!draggingSeek) seekDraft = state.positionMs.toFloat() }
    val ready = state.resourcesReady || state.playbackLocked
    Row(verticalAlignment = Alignment.CenterVertically) {
        StatusPill(if (ready) playbackLabel(state.playback) else "音色未就绪",
            tone = when {
                state.playback == PlaybackUiState.PLAYING -> PillTone.ACCENT
                !ready -> PillTone.WARNING
                else -> PillTone.NEUTRAL
            })
        Spacer(Modifier.weight(1f))
        if (state.recordingEnabled) StatusPill("参与录制", tone = PillTone.POSITIVE)
    }
    Spacer(Modifier.height(10.dp))
    Row(verticalAlignment = Alignment.Bottom) {
        Text(formatTime(if (draggingSeek) seekDraft.toLong() else state.positionMs), style = MaterialTheme.typography.displaySmall)
        Spacer(Modifier.width(8.dp))
        Text("/ ${formatTime(track.durationMs)}", style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.padding(bottom = 6.dp))
    }
    val duration = track.durationMs.coerceAtLeast(1).toFloat()
    Slider(
        value = seekDraft.coerceIn(0f, duration),
        onValueChange = { value ->
            val target = value.toLong()
            if (target >= state.positionMs || (state.canSeekBackward && !state.recordingEnabled)) {
                draggingSeek = true
                seekDraft = value
            }
        },
        onValueChangeFinished = {
            actions.seekTo(seekDraft.toLong())
            draggingSeek = false
        },
        valueRange = 0f..duration,
        enabled = state.playback in listOf(PlaybackUiState.PLAYING, PlaybackUiState.PAUSED, PlaybackUiState.READY) &&
            state.connected && state.seekSupported && state.resourcesReady && !state.isBusy,
        modifier = Modifier.semantics { contentDescription = "曲目进度 ${formatTime(seekDraft.toLong())} / ${formatTime(track.durationMs)}" },
    )
    Spacer(Modifier.height(6.dp))
    Row(horizontalArrangement = Arrangement.spacedBy(20.dp, Alignment.CenterHorizontally), verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.fillMaxWidth()) {
        RoundIconButton(
            glyph = GlyphKind.RESET,
            description = "重置",
            onClick = actions::resetPlayback,
            enabled = state.playback in listOf(PlaybackUiState.PLAYING, PlaybackUiState.PAUSED, PlaybackUiState.COMPLETED, PlaybackUiState.READY) && !state.isBusy,
            size = 52.dp,
            filled = false,
        )
        val playing = state.playback == PlaybackUiState.PLAYING
        RoundIconButton(
            glyph = if (playing) GlyphKind.PAUSE else GlyphKind.PLAY,
            description = if (playing) "暂停" else if (state.playback == PlaybackUiState.PAUSED) "继续" else "播放",
            onClick = actions::playbackToggle,
            enabled = state.canTogglePlayback(),
            size = 72.dp,
        )
        Spacer(Modifier.size(52.dp))
    }
}

@Composable
private fun DevicePickerCard(state: AppUiState, actions: AppActions) {
    var expanded by remember { mutableStateOf(!state.connected) }
    val colors = MaterialTheme.colorScheme
    SurfaceCard(container = if (state.connected) colors.surfaceContainer else colors.surfaceContainerHigh) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(10.dp).background(if (state.connected) colors.secondary else colors.outline, CircleShape))
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(if (state.connected) state.deviceName ?: "音乐设备" else "音乐设备未连接", style = MaterialTheme.typography.titleMedium,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text(when (state.deviceStatus) {
                    DeviceUiStatus.CONNECTED -> "已连接 · 可以使用"
                    DeviceUiStatus.SCANNING -> "正在搜索附近设备"
                    DeviceUiStatus.CONNECTING -> "等待系统完成连接"
                    DeviceUiStatus.LOST -> "连接中断"
                    DeviceUiStatus.ERROR -> "连接失败"
                    DeviceUiStatus.PERMISSION -> "需要系统权限"
                    DeviceUiStatus.DISCONNECTED -> "连接设备以播放音乐"
                }, style = MaterialTheme.typography.bodySmall, color = colors.onSurfaceVariant)
            }
            TextButton(onClick = { expanded = !expanded }, modifier = Modifier.heightInMin48()) { Text(if (expanded) "收起" else "连接") }
        }
        if (expanded) DeviceChooser(state, actions)
    }
}

@Composable
private fun DeviceChooser(state: AppUiState, actions: AppActions) {
    Spacer(Modifier.height(10.dp))
    Row(horizontalArrangement = Arrangement.spacedBy(8.dp), modifier = Modifier.fillMaxWidth()) {
        Button(onClick = actions::connectNearby, enabled = state.deviceStatus != DeviceUiStatus.CONNECTING, modifier = Modifier.weight(1f).heightInMin48()) {
            Text(if (state.connected) "切换设备" else "寻找并连接")
        }
        if (state.deviceStatus == DeviceUiStatus.CONNECTING) {
            OutlinedButton(onClick = actions::cancelConnection, modifier = Modifier.heightInMin48()) { Text("取消") }
        }
    }
    if (state.deviceStatus == DeviceUiStatus.PERMISSION) {
        Spacer(Modifier.height(8.dp))
        Text("系统需要 Wi-Fi 附近设备授权才能继续。", color = MaterialTheme.colorScheme.onSurfaceVariant)
        TextButton(onClick = actions::requestPermissions, modifier = Modifier.heightInMin48()) { Text("继续") }
    }
    if (state.candidates.isEmpty()) return
    Spacer(Modifier.height(8.dp))
    Row(verticalAlignment = Alignment.CenterVertically) {
        SectionLabel("可用设备", Modifier.weight(1f))
        TextButton(onClick = actions::scanDevices, enabled = !state.isBusy, modifier = Modifier.heightInMin48()) { Text("重新扫描") }
    }
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        state.candidates.forEach { device ->
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surfaceContainerHighest, RoundedCornerShape(14.dp))
                    .padding(start = 14.dp, end = 6.dp, top = 4.dp, bottom = 4.dp),
            ) {
                Column(Modifier.weight(1f)) {
                    Text(friendlyDeviceName(device.id), fontWeight = FontWeight.SemiBold, maxLines = 1, overflow = TextOverflow.Ellipsis)
                    Text("信号 ${device.signalDbm ?: "—"} dBm", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
                }
                TextButton(onClick = { actions.connect(device) }, enabled = state.deviceStatus != DeviceUiStatus.CONNECTING,
                    modifier = Modifier.heightInMin48()) { Text("连接") }
            }
        }
    }
}
