package com.example.fpgacontroller.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Slider
import androidx.compose.material3.Surface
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
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import com.example.fpgacontroller.VolumeSetting
import com.example.fpgacontroller.network.FmVoice

@Composable
internal fun DashboardPage(state: AppUiState, actions: AppActions) {
    PageColumn {
        if (!state.connected) DisconnectedBanner(actions)
        MasterCard(state, actions)
        VoicesCard(state, actions)
        RecordingToggleCard(state, actions)
    }
}

@Composable
private fun DisconnectedBanner(actions: AppActions) {
    SurfaceCard(container = MaterialTheme.colorScheme.primaryContainer) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Column(Modifier.weight(1f)) {
                Text("音乐设备未连接", style = MaterialTheme.typography.titleMedium, color = MaterialTheme.colorScheme.onPrimaryContainer)
                Text("连接后可以调节音量、混响和音色。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onPrimaryContainer)
            }
            TextButton(onClick = { actions.selectTab(AppTab.MUSIC) }, modifier = Modifier.heightInMin48()) { Text("连接设备") }
        }
    }
}

@Composable
private fun MasterCard(state: AppUiState, actions: AppActions) {
    val sliderVolume = VolumeSetting(state.volume.toInt(), state.muted).sliderLevel.toFloat()
    var volumeDraft by remember { mutableFloatStateOf(sliderVolume) }
    var reverbDraft by remember { mutableFloatStateOf(state.reverb) }
    var draggingVolume by remember { mutableStateOf(false) }
    var draggingReverb by remember { mutableStateOf(false) }
    LaunchedEffect(sliderVolume, draggingVolume) { if (!draggingVolume) volumeDraft = sliderVolume }
    LaunchedEffect(state.reverb, draggingReverb) { if (!draggingReverb) reverbDraft = state.reverb }
    val volumeEnabled = state.connected && state.volumeSupported && !state.isBusy

    SurfaceCard {
        SectionLabel("总控")
        Spacer(Modifier.height(10.dp))
        LevelHeader(
            glyph = if (state.muted) GlyphKind.MUTED else GlyphKind.SPEAKER,
            title = "音量",
            readout = if (state.muted) "静音" else "${volumeDraft.toInt()}%",
            caption = "按各通道原有比例整体调整",
        ) {
            RoundIconButton(
                glyph = if (state.muted) GlyphKind.MUTED else GlyphKind.SPEAKER,
                description = if (state.muted) "取消静音" else "静音",
                onClick = { actions.setMuted(!state.muted) },
                enabled = volumeEnabled,
                size = 44.dp,
                filled = state.muted,
            )
        }
        Slider(
            value = volumeDraft.coerceIn(0f, 100f),
            onValueChange = { volumeDraft = it; draggingVolume = true; actions.previewVolume(it) },
            onValueChangeFinished = { actions.finishVolume(volumeDraft); draggingVolume = false },
            valueRange = 0f..100f,
            enabled = volumeEnabled,
            modifier = Modifier.semantics { contentDescription = "播放音量 ${volumeDraft.toInt()}%" },
        )
        Spacer(Modifier.height(8.dp))
        HorizontalDivider(color = MaterialTheme.colorScheme.outlineVariant)
        Spacer(Modifier.height(14.dp))
        LevelHeader(glyph = GlyphKind.REVERB, title = "混响", readout = "${reverbDraft.toInt()}%",
            caption = "35% 保持曲谱原有混响，0% 全部关闭")
        Slider(
            value = reverbDraft.coerceIn(0f, 100f),
            onValueChange = { reverbDraft = it; draggingReverb = true; actions.previewReverb(it) },
            onValueChangeFinished = { actions.finishReverb(reverbDraft); draggingReverb = false },
            valueRange = 0f..100f,
            enabled = state.connected && state.reverbSupported && !state.isBusy,
            modifier = Modifier.semantics { contentDescription = "所有通道混响 ${reverbDraft.toInt()}%" },
        )
    }
}

@Composable
private fun LevelHeader(glyph: GlyphKind, title: String, readout: String, caption: String, trailing: (@Composable () -> Unit)? = null) {
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth()) {
        GlyphBadge(glyph)
        Spacer(Modifier.width(12.dp))
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            Text(caption, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
        Text(readout, style = MaterialTheme.typography.labelLarge.copy(fontSize = MaterialTheme.typography.titleLarge.fontSize),
            color = MaterialTheme.colorScheme.primary)
        if (trailing != null) {
            Spacer(Modifier.width(12.dp))
            trailing()
        }
    }
}

@Composable
private fun VoicesCard(state: AppUiState, actions: AppActions) {
    var editingFm by remember { mutableStateOf<FmVoice?>(null) }
    var pickingCh15 by remember { mutableStateOf(false) }
    val fmEditable = state.connected && state.fmVoiceSupported && !state.isBusy
    val ch15Editable = state.ch15Options.isNotEmpty() && !state.playbackLocked && !state.isBusy
    SurfaceCard {
        SectionLabel("音色")
        Spacer(Modifier.height(8.dp))
        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
            for (channel in 1..2) {
                val voice = state.fmVoices.firstOrNull { it.channel == channel }
                VoiceRow(
                    channelLabel = "CH$channel",
                    tag = "FM",
                    accent = MaterialTheme.colorScheme.secondary,
                    title = voice?.let { "${it.program + 1}. ${FmVoiceCatalog.voices[it.bank][it.program]}" } ?: "等待设备音色状态",
                    subtitle = voice?.let { FmVoiceCatalog.banks[it.bank] } ?: "DX7 工厂音色",
                    enabled = fmEditable && voice != null,
                    onClick = { editingFm = voice },
                )
            }
            val chosen = state.ch15Options.firstOrNull { it.id == state.ch15Selection }
            val default = state.ch15Options.firstOrNull { it.id == state.ch15Default }
            val defaultLabel = default?.let { "默认：${it.name}" } ?: "默认：按曲谱分配"
            VoiceRow(
                channelLabel = "CH15",
                tag = "PCM",
                accent = MaterialTheme.colorScheme.primary,
                title = when {
                    state.track == null -> default?.name ?: "按曲谱分配"
                    chosen != null -> chosen.name
                    state.ch15ScoreTimbre == null -> "曲目未使用 CH15"
                    else -> state.ch15ScoreTimbre
                },
                subtitle = when {
                    state.playbackLocked -> "重置曲目后可更换音色"
                    state.connected && state.ch15LiveLoaded != null && state.ch15LiveLoaded == (state.ch15Selection ?: state.ch15Default) ->
                        "已就绪 · MIDI 键盘可在 CH15 演奏"
                    state.track == null -> if (state.connected) "选择后立即载入，MIDI 键盘可在 CH15 演奏" else "连接设备后选择即载入键盘演奏"
                    state.ch15ScoreTimbre == null && chosen != null -> "外接键盘 CH15 · 随曲目预载 · ${chosen.rangeLabel}"
                    state.ch15ScoreTimbre == null -> "选择音色后可用外接键盘在 CH15 演奏"
                    chosen != null -> "自选 · ${chosen.rangeLabel}"
                    else -> "曲谱分配 · $defaultLabel"
                },
                enabled = ch15Editable,
                progress = state.busyLabel?.takeIf { state.ch15Applying && state.isBusy },
                onClick = { pickingCh15 = true },
            )
        }
        if (state.connected && !state.fmVoiceSupported) {
            Spacer(Modifier.height(8.dp))
            Text("更新设备软件后可配置 FM 音色。", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
        }
    }
    editingFm?.let { draft -> FmVoiceDialog(draft, fmEditable, onDraft = { editingFm = it }, onDismiss = { editingFm = null }, actions) }
    if (pickingCh15) Ch15Dialog(state, onDismiss = { pickingCh15 = false }, actions)
}

@Composable
private fun VoiceRow(channelLabel: String, tag: String, accent: Color, title: String, subtitle: String, enabled: Boolean,
                     progress: String? = null, onClick: () -> Unit) {
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(16.dp),
        color = MaterialTheme.colorScheme.surfaceContainerHigh,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = 64.dp).padding(horizontal = 14.dp, vertical = 10.dp)) {
            Column(horizontalAlignment = Alignment.CenterHorizontally, modifier = Modifier.width(56.dp)) {
                Text(channelLabel, style = MaterialTheme.typography.labelLarge, color = accent)
                Text(tag, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
            Spacer(Modifier.width(10.dp))
            Column(Modifier.weight(1f)) {
                Text(title, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis,
                    color = if (enabled) MaterialTheme.colorScheme.onSurface else MaterialTheme.colorScheme.onSurfaceVariant)
                Text(progress ?: subtitle, style = MaterialTheme.typography.bodySmall,
                    color = if (progress != null) accent else MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (progress != null) {
                    Spacer(Modifier.height(6.dp))
                    LinearProgressIndicator(Modifier.fillMaxWidth().height(3.dp), color = accent,
                        trackColor = MaterialTheme.colorScheme.surfaceContainerHighest)
                }
            }
            if (enabled) Glyph(GlyphKind.CHEVRON, tint = MaterialTheme.colorScheme.onSurfaceVariant, size = 20.dp)
        }
    }
}

@Composable
private fun FmVoiceDialog(draft: FmVoice, canEdit: Boolean, onDraft: (FmVoice) -> Unit, onDismiss: () -> Unit, actions: AppActions) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("CH${draft.channel} · FM 音色") },
        text = {
            Column {
                SectionLabel("音色库")
                Spacer(Modifier.height(6.dp))
                FmVoiceCatalog.banks.withIndex().toList().chunked(2).forEach { pair ->
                    Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                        pair.forEach { (bank, label) ->
                            FilterChip(
                                selected = draft.bank == bank,
                                onClick = { if (draft.bank != bank) onDraft(draft.copy(bank = bank, program = 0)) },
                                label = { Text(label) },
                                enabled = canEdit,
                                modifier = Modifier.weight(1f).heightInMin48(),
                            )
                        }
                    }
                }
                Spacer(Modifier.height(8.dp))
                SectionLabel("音色")
                Column(Modifier.heightIn(max = 260.dp).verticalScroll(rememberScrollState())) {
                    FmVoiceCatalog.voices[draft.bank].forEachIndexed { program, label ->
                        OptionRow("${program + 1}. $label", selected = draft.program == program, enabled = canEdit) {
                            onDraft(draft.copy(program = program))
                        }
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = { actions.setFmVoice(draft.channel, draft.bank, draft.program); onDismiss() }, enabled = canEdit) { Text("应用音色") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@Composable
private fun Ch15Dialog(state: AppUiState, onDismiss: () -> Unit, actions: AppActions) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("CH15 · 采样音色") },
        text = {
            // With a song the choice applies to it and is saved as the default: a CH15 part is
            // re-voiced, otherwise the timbre is preloaded for an external keyboard on CH15.
            val songMode = state.track != null
            val selectedId = if (songMode) state.ch15Selection else state.ch15Default
            val noneLabel = when {
                !songMode -> "不设默认（按曲谱分配）"
                state.ch15ScoreTimbre == null -> "不预载（曲目未使用 CH15）"
                else -> "曲谱分配：${state.ch15ScoreTimbre}"
            }
            Column(Modifier.heightIn(max = 380.dp).verticalScroll(rememberScrollState())) {
                OptionRow(noneLabel,
                    selected = selectedId == null) {
                    actions.setChannel15Timbre(null); onDismiss()
                }
                HorizontalDivider(Modifier.padding(vertical = 4.dp), color = MaterialTheme.colorScheme.outlineVariant)
                state.ch15Options.forEach { option ->
                    OptionRow(option.name, trailing = option.rangeLabel, selected = selectedId == option.id) {
                        actions.setChannel15Timbre(option.id); onDismiss()
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@Composable
private fun OptionRow(label: String, selected: Boolean, enabled: Boolean = true, trailing: String? = null, onClick: () -> Unit) {
    val colors = MaterialTheme.colorScheme
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = RoundedCornerShape(12.dp),
        color = if (selected) colors.primaryContainer else Color.Transparent,
        contentColor = if (selected) colors.onPrimaryContainer else colors.onSurface,
        modifier = Modifier.fillMaxWidth().semantics { this.selected = selected },
    ) {
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.heightIn(min = 48.dp).padding(horizontal = 12.dp)) {
            Text(label, modifier = Modifier.weight(1f), maxLines = 2, overflow = TextOverflow.Ellipsis)
            if (trailing != null) {
                Text(trailing, style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant)
            }
            if (selected) {
                Spacer(Modifier.width(8.dp))
                Text("✓", style = MaterialTheme.typography.titleSmall)
            }
        }
    }
}
