package com.example.fpgacontroller.ui

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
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
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp

@Composable
internal fun RecordingsPage(state: AppUiState, actions: AppActions) {
    var deleteTarget by remember { mutableStateOf<RecordingUi?>(null) }
    deleteTarget?.let { recording ->
        AlertDialog(
            onDismissRequest = { deleteTarget = null },
            title = { Text("删除录音？") },
            text = { Text("“${recording.name}”将从此设备中删除。") },
            confirmButton = { TextButton(onClick = { actions.deleteRecording(recording.id); deleteTarget = null }) { Text("删除") } },
            dismissButton = { TextButton(onClick = { deleteTarget = null }) { Text("取消") } },
        )
    }
    when {
        !state.recordingsLoaded -> PageColumn {
            SurfaceCard {
                Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
                    CircularProgressIndicator(modifier = Modifier.size(22.dp), strokeWidth = 2.dp)
                    Text("正在读取录音文件…")
                }
            }
        }
        state.recordings.isEmpty() -> PageColumn {
            SurfaceCard {
                GlyphBadge(GlyphKind.RECORDINGS, size = 48.dp)
                Spacer(Modifier.height(12.dp))
                Text("还没有录音", style = MaterialTheme.typography.titleMedium)
                Spacer(Modifier.height(4.dp))
                Text("在音乐页开启录制后，设备回传的音频会保存在这里。", color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        else -> RecordingList(state, actions, onDelete = { deleteTarget = it })
    }
}

@Composable
private fun RecordingList(state: AppUiState, actions: AppActions, onDelete: (RecordingUi) -> Unit) {
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val gutter = pageGutter(maxWidth)
        LazyColumn(
            modifier = Modifier.align(Alignment.TopCenter).widthIn(max = 760.dp).fillMaxSize(),
            contentPadding = PaddingValues(start = gutter, end = gutter, top = 4.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            items(state.recordings, key = { it.id }) { recording ->
                RecordingCard(recording, state, actions, onDelete)
            }
        }
    }
}

@Composable
private fun RecordingCard(recording: RecordingUi, state: AppUiState, actions: AppActions, onDelete: (RecordingUi) -> Unit) {
    SurfaceCard {
        Row(verticalAlignment = Alignment.CenterVertically) {
            GlyphBadge(if (recording.isPlaying) GlyphKind.SPEAKER else GlyphKind.RECORD,
                tint = if (recording.isPlaying) MaterialTheme.colorScheme.primary else MaterialTheme.colorScheme.secondary)
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(recording.name, style = MaterialTheme.typography.titleMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
                Text(if (recording.complete) recording.detail else safeUiMessage(recording.detail),
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 3, overflow = TextOverflow.Ellipsis)
            }
            Spacer(Modifier.width(8.dp))
            StatusPill(when (recording.statusKind) {
                RecordingUiStatus.COMPLETE -> "已完成"
                RecordingUiStatus.IN_PROGRESS -> "进行中"
                RecordingUiStatus.INCOMPLETE -> "未完成"
            }, status = recording.statusKind)
        }
        // Only the playing card observes the 4 Hz local position.
        if (recording.isPlaying) LocalPlaybackProgress(recording.id, state, actions)
        Spacer(Modifier.height(12.dp))
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp), verticalAlignment = Alignment.CenterVertically) {
            RoundIconButton(
                glyph = if (recording.isPlaying && !recording.isPaused) GlyphKind.PAUSE else GlyphKind.PLAY,
                description = if (recording.isPlaying && recording.isPaused) "继续播放" else if (recording.isPlaying) "暂停播放" else "播放录音",
                onClick = when {
                    recording.isPlaying && recording.isPaused -> actions::resumeRecordingPlayback
                    recording.isPlaying -> actions::pauseRecordingPlayback
                    else -> ({ actions.playRecording(recording.id) })
                },
                enabled = recording.canPlay && !state.isBusy,
                size = 48.dp,
            )
            OutlinedButton(onClick = { actions.exportRecording(recording.id) }, enabled = recording.canPlay && !state.isBusy,
                modifier = Modifier.weight(1f).heightInMin48()) {
                Glyph(GlyphKind.EXPORT, size = 18.dp)
                Spacer(Modifier.width(8.dp))
                Text("另存为 WAV")
            }
            RoundIconButton(glyph = GlyphKind.DELETE, description = "删除录音", onClick = { onDelete(recording) },
                enabled = recording.canDelete && !state.isBusy, size = 48.dp, filled = false)
        }
    }
}

@Composable
private fun LocalPlaybackProgress(recordingId: String, state: AppUiState, actions: AppActions) {
    var seekDraft by remember(recordingId) { mutableFloatStateOf(state.localPositionMs.toFloat()) }
    var draggingSeek by remember(recordingId) { mutableStateOf(false) }
    LaunchedEffect(state.localPositionMs, draggingSeek) { if (!draggingSeek) seekDraft = state.localPositionMs.toFloat() }
    val duration = state.localDurationMs.coerceAtLeast(1).toFloat()
    Spacer(Modifier.height(10.dp))
    Slider(
        value = seekDraft.coerceIn(0f, duration),
        onValueChange = { seekDraft = it; draggingSeek = true },
        onValueChangeFinished = { actions.seekRecording(seekDraft.toLong()); draggingSeek = false },
        valueRange = 0f..duration,
        modifier = Modifier.semantics { contentDescription = "手机录音播放进度 ${formatTime(seekDraft.toLong())}" },
    )
    Box(Modifier.fillMaxWidth()) {
        Text(formatTime(if (draggingSeek) seekDraft.toLong() else state.localPositionMs), style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.align(Alignment.CenterStart))
        Text(formatTime(state.localDurationMs), style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant, modifier = Modifier.align(Alignment.CenterEnd))
    }
}
