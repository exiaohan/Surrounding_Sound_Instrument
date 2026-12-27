package com.example.fpgacontroller.ui

import com.example.fpgacontroller.midi.DeviceChannelSummary
import com.example.fpgacontroller.midi.OmittedPart
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.safeDrawing
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsPadding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.NavigationBar
import androidx.compose.material3.NavigationBarItem
import androidx.compose.material3.NavigationBarItemDefaults
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Snackbar
import androidx.compose.material3.SnackbarHost
import androidx.compose.material3.SnackbarHostState
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.tooling.preview.Preview
import androidx.compose.ui.unit.dp
import com.example.fpgacontroller.midi.MidiChannelInfo
import com.example.fpgacontroller.midi.MidiInstrumentChange
import com.example.fpgacontroller.midi.RoutingMode
import com.example.fpgacontroller.network.FmVoice
import com.example.fpgacontroller.ui.theme.FPGAControllerTheme

enum class AppTab { MUSIC, DASHBOARD, RECORDINGS }
enum class PlaybackUiState { EMPTY, READY, PLAYING, PAUSED, COMPLETED, STOPPED, ERROR }
enum class DeviceUiStatus { DISCONNECTED, SCANNING, CONNECTING, CONNECTED, LOST, ERROR, PERMISSION }
enum class RecordingUiStatus { INCOMPLETE, COMPLETE, IN_PROGRESS }

data class TrackUi(
    val name: String,
    val durationMs: Long,
    val tracks: Int,
    val events: Int,
    val uploaded: Boolean = false,
    val channels: List<MidiChannelInfo> = emptyList(),
    val requiresExtendedMidi: Boolean = false,
    val compatibilityNote: String? = null,
    /** Per device channel: sources, merges and other conversion changes. */
    val deviceChannels: List<DeviceChannelSummary> = emptyList(),
    val omittedParts: List<OmittedPart> = emptyList(),
    /** Sounding windows per device channel (ms), from the converted song. */
    val channelActivity: Map<Int, LongArray> = emptyMap(),
)

data class DeviceUi(val id: String, val name: String, val ssid: String, val signalDbm: Int? = null)
data class RecordingUi(
    val id: String,
    val name: String,
    val detail: String,
    val complete: Boolean,
    val durationMs: Long = 0,
    val isPlaying: Boolean = false,
    val isPaused: Boolean = false,
    val statusKind: RecordingUiStatus = if (complete) RecordingUiStatus.COMPLETE else RecordingUiStatus.INCOMPLETE,
    val canDelete: Boolean = true,
    val canPlay: Boolean = complete,
)

data class AppUiState(
    val tab: AppTab = AppTab.MUSIC,
    val deviceStatus: DeviceUiStatus = DeviceUiStatus.DISCONNECTED,
    val deviceName: String? = null,
    val candidates: List<DeviceUi> = emptyList(),
    val track: TrackUi? = null,
    val midiSequences: List<String> = emptyList(),
    val playback: PlaybackUiState = PlaybackUiState.EMPTY,
    val positionMs: Long = 0,
    val recordingEnabled: Boolean = true,
    val recordingStatus: String = "默认录制",
    val recordings: List<RecordingUi> = emptyList(),
    val recordingsLoaded: Boolean = false,
    val localPositionMs: Long = 0,
    val localDurationMs: Long = 0,
    val volume: Float = 70f,
    val muted: Boolean = false,
    val reverb: Float = 35f,
    val isBusy: Boolean = false,
    val busyLabel: String? = null,
    val error: String? = null,
    val notice: String? = null,
    val permissionNames: List<String> = emptyList(),
    val canSeekBackward: Boolean = true,
    val seekSupported: Boolean = true,
    val extendedMidiSupported: Boolean = false,
    val capabilityError: String? = null,
    val midiSupported: Boolean = false,
    val volumeSupported: Boolean = false,
    val reverbSupported: Boolean = false,
    val fmVoiceSupported: Boolean = false,
    val fmVoices: List<FmVoice> = emptyList(),
    val resourcePrepareSupported: Boolean = false,
    val resourcesReady: Boolean = false,
    val resourcesFailed: Boolean = false,
    val recordingSupported: Boolean = false,
    /** Non-FM PCM timbres selectable for CH15; loaded at startup so the default can be set without a track. */
    val ch15Options: List<PcmTimbreOptionUi> = emptyList(),
    /** User-selected CH15 resource id; null means the score's own assignment. */
    val ch15Selection: Int? = null,
    /** Timbre the score routing chose for CH15, or null when the song plays no notes there. */
    val ch15ScoreTimbre: String? = null,
    /** Saved CH15 default, applied to songs whose CH15 part has no Program Change; null = score/harp. */
    val ch15Default: Int? = null,
    /** True from a CH15 change until its conversion and DDR load finish. */
    val ch15Applying: Boolean = false,
    /** CH15 timbre currently loaded in the 138K for a MIDI keyboard; null when a song plan replaced it. */
    val ch15LiveLoaded: Int? = null,
    /** User-chosen arrangement for imported songs; PCM-led is the original behaviour. */
    val routingMode: RoutingMode = RoutingMode.PCM_LEAD,
)

/** One CH15 timbre choice. [id] is the catalog4 resource id passed to [AppActions.setChannel15Timbre]. */
data class PcmTimbreOptionUi(val id: Int, val name: String, val rangeLabel: String)

interface AppActions {
    fun selectTab(tab: AppTab)
    fun importMidi()
    fun selectMidiSequence(index: Int)
    fun cancelMidiSequenceSelection()
    fun upload()
    fun retryResourcePreparation()
    fun playbackToggle()
    fun resetPlayback()
    fun seekTo(positionMs: Long)
    fun setRecording(enabled: Boolean)
    fun previewVolume(value: Float)
    fun finishVolume(value: Float)
    fun setMuted(muted: Boolean)
    fun previewReverb(value: Float)
    fun finishReverb(value: Float)
    fun setFmVoice(channel: Int, bank: Int, program: Int)
    /**
     * Re-converts the current track with this CH15 timbre; null restores the score assignment.
     * A non-null choice is also saved as the default; without a track only the default changes.
     */
    fun setChannel15Timbre(resourceId: Int?)
    /** Saves the arrangement mode and re-converts the current track with it. */
    fun setRoutingMode(mode: RoutingMode)
    fun scanDevices()
    fun connectNearby()
    fun cancelConnection()
    fun connect(device: DeviceUi)
    fun requestPermissions()
    fun playRecording(id: String)
    fun pauseRecordingPlayback()
    fun resumeRecordingPlayback()
    fun stopRecordingPlayback()
    fun seekRecording(positionMs: Long)
    fun exportRecording(id: String)
    fun deleteRecording(id: String)
    fun dismissMessages()
}

private val TABS = listOf(
    Triple(AppTab.MUSIC, "音乐", GlyphKind.MUSIC),
    Triple(AppTab.DASHBOARD, "仪表盘", GlyphKind.MIXER),
    Triple(AppTab.RECORDINGS, "录音", GlyphKind.RECORDINGS),
)

@Composable
fun ControllerScreen(state: AppUiState, actions: AppActions) {
    if (state.midiSequences.isNotEmpty()) SequenceDialog(state.midiSequences, actions)
    val snackbar = remember { SnackbarHostState() }
    val message = state.error ?: state.notice
    LaunchedEffect(message) {
        if (message != null) {
            snackbar.showSnackbar(safeUiMessage(message))
            actions.dismissMessages()
        }
    }
    Scaffold(
        modifier = Modifier.fillMaxSize().windowInsetsPadding(WindowInsets.safeDrawing),
        containerColor = MaterialTheme.colorScheme.background,
        snackbarHost = {
            SnackbarHost(hostState = snackbar) { data ->
                Snackbar(snackbarData = data, shape = MaterialTheme.shapes.medium,
                    containerColor = MaterialTheme.colorScheme.inverseSurface, contentColor = MaterialTheme.colorScheme.inverseOnSurface)
            }
        },
        topBar = { Header(state) },
        bottomBar = {
            Column {
                if (state.tab != AppTab.MUSIC) MiniPlayer(state, actions)
                BottomTabs(state, actions)
            }
        },
    ) { insets ->
        Box(Modifier.fillMaxSize().padding(insets)) {
            when (state.tab) {
                AppTab.DASHBOARD -> DashboardPage(state, actions)
                AppTab.MUSIC -> MusicPage(state, actions)
                AppTab.RECORDINGS -> RecordingsPage(state, actions)
            }
        }
    }
}

@Composable
private fun Header(state: AppUiState) {
    Column(Modifier.fillMaxWidth()) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp).padding(top = 10.dp, bottom = 8.dp),
        ) {
            Text(TABS.first { it.first == state.tab }.second, style = MaterialTheme.typography.headlineSmall, modifier = Modifier.weight(1f))
            ConnectionChip(state)
        }
        if (state.isBusy) {
            Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp)) {
                LinearProgressIndicator(Modifier.weight(1f).height(3.dp), color = MaterialTheme.colorScheme.primary,
                    trackColor = MaterialTheme.colorScheme.surfaceContainerHighest)
                Spacer(Modifier.width(10.dp))
                Text(state.busyLabel ?: "处理中", modifier = Modifier.widthIn(max = 180.dp), style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant, maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
            Spacer(Modifier.height(6.dp))
        }
    }
}

@Composable
private fun ConnectionChip(state: AppUiState) {
    val colors = MaterialTheme.colorScheme
    val (dot, label) = when (state.deviceStatus) {
        DeviceUiStatus.CONNECTED -> colors.secondary to (state.deviceName ?: "已连接")
        DeviceUiStatus.SCANNING, DeviceUiStatus.CONNECTING -> colors.primary to "连接中"
        DeviceUiStatus.LOST, DeviceUiStatus.ERROR -> colors.error to "连接中断"
        DeviceUiStatus.PERMISSION -> colors.error to "需要授权"
        DeviceUiStatus.DISCONNECTED -> colors.outline to "未连接"
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = Modifier.widthIn(max = 200.dp).background(colors.surfaceContainerHigh, CircleShape).padding(horizontal = 12.dp, vertical = 6.dp),
    ) {
        Box(Modifier.size(8.dp).blinkWhen(state.deviceStatus == DeviceUiStatus.CONNECTING || state.deviceStatus == DeviceUiStatus.SCANNING)
            .background(dot, CircleShape))
        Spacer(Modifier.width(8.dp))
        Text(label, style = MaterialTheme.typography.labelMedium, maxLines = 1, overflow = TextOverflow.Ellipsis)
    }
}

@Composable
private fun BottomTabs(state: AppUiState, actions: AppActions) {
    NavigationBar(containerColor = MaterialTheme.colorScheme.surfaceContainer, tonalElevation = 0.dp) {
        TABS.forEach { (tab, label, glyph) ->
            NavigationBarItem(
                selected = state.tab == tab,
                onClick = { actions.selectTab(tab) },
                icon = { Glyph(glyph) },
                label = { Text(label) },
                colors = NavigationBarItemDefaults.colors(
                    selectedIconColor = MaterialTheme.colorScheme.onPrimaryContainer,
                    indicatorColor = MaterialTheme.colorScheme.primaryContainer,
                ),
            )
        }
    }
}

/** Compact transport shown on the other tabs once a track has been sent to the device. */
@Composable
private fun MiniPlayer(state: AppUiState, actions: AppActions) {
    val track = state.track?.takeIf { it.uploaded } ?: return
    val colors = MaterialTheme.colorScheme
    Column(Modifier.fillMaxWidth().background(colors.surfaceContainerHigh)) {
        val fraction = (state.positionMs.toFloat() / track.durationMs.coerceAtLeast(1)).coerceIn(0f, 1f)
        Box(Modifier.fillMaxWidth().height(2.dp).background(colors.outlineVariant)) {
            Box(Modifier.fillMaxWidth(fraction).height(2.dp).background(colors.primary))
        }
        Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().padding(horizontal = 16.dp, vertical = 8.dp)) {
            Column(Modifier.weight(1f)) {
                Text(track.name, style = MaterialTheme.typography.titleSmall, maxLines = 1, overflow = TextOverflow.Ellipsis)
                Text("${formatTime(state.positionMs)} / ${formatTime(track.durationMs)} · ${playbackLabel(state.playback)}",
                    style = MaterialTheme.typography.labelMedium, color = colors.onSurfaceVariant, maxLines = 1)
            }
            val playing = state.playback == PlaybackUiState.PLAYING
            RoundIconButton(
                glyph = if (playing) GlyphKind.PAUSE else GlyphKind.PLAY,
                description = if (playing) "暂停" else if (state.playback == PlaybackUiState.PAUSED) "继续" else "播放",
                onClick = actions::playbackToggle,
                enabled = state.canTogglePlayback(),
                size = 44.dp,
            )
        }
    }
}

@Composable
private fun SequenceDialog(sequences: List<String>, actions: AppActions) {
    AlertDialog(
        onDismissRequest = actions::cancelMidiSequenceSelection,
        title = { Text("选择要播放的序列") },
        text = {
            Column(Modifier.heightIn(max = 360.dp).verticalScroll(rememberScrollState())) {
                Text("此文件包含多个独立序列，请选择其中一个。")
                sequences.forEachIndexed { index, name ->
                    TextButton(onClick = { actions.selectMidiSequence(index) }, modifier = Modifier.fillMaxWidth().heightInMin48()) {
                        Text("${index + 1}. $name", modifier = Modifier.fillMaxWidth())
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = { TextButton(onClick = actions::cancelMidiSequenceSelection) { Text("取消") } },
    )
}

private object PreviewActions : AppActions {
    override fun selectTab(tab: AppTab) = Unit
    override fun importMidi() = Unit
    override fun selectMidiSequence(index: Int) = Unit
    override fun cancelMidiSequenceSelection() = Unit
    override fun upload() = Unit
    override fun retryResourcePreparation() = Unit
    override fun playbackToggle() = Unit
    override fun resetPlayback() = Unit
    override fun seekTo(positionMs: Long) = Unit
    override fun setRecording(enabled: Boolean) = Unit
    override fun previewVolume(value: Float) = Unit
    override fun finishVolume(value: Float) = Unit
    override fun setMuted(muted: Boolean) = Unit
    override fun previewReverb(value: Float) = Unit
    override fun finishReverb(value: Float) = Unit
    override fun setFmVoice(channel: Int, bank: Int, program: Int) = Unit
    override fun setChannel15Timbre(resourceId: Int?) = Unit
    override fun setRoutingMode(mode: RoutingMode) = Unit
    override fun scanDevices() = Unit
    override fun connectNearby() = Unit
    override fun cancelConnection() = Unit
    override fun connect(device: DeviceUi) = Unit
    override fun requestPermissions() = Unit
    override fun playRecording(id: String) = Unit
    override fun pauseRecordingPlayback() = Unit
    override fun resumeRecordingPlayback() = Unit
    override fun stopRecordingPlayback() = Unit
    override fun seekRecording(positionMs: Long) = Unit
    override fun exportRecording(id: String) = Unit
    override fun deleteRecording(id: String) = Unit
    override fun dismissMessages() = Unit
}

private fun previewTrackState(tab: AppTab): AppUiState {
    val piano = MidiInstrumentChange(0L, 0, 0, 0, "Acoustic Grand Piano", "大钢琴", true)
    val violin = MidiInstrumentChange(7_500_000L, 40, 0, 0, "Violin", "小提琴", false)
    val strings = MidiInstrumentChange(0L, 48, 1, 0, "String Ensemble 1", "弦乐合奏 1", true)
    val channels = listOf(
        MidiChannelInfo(1, false, true, listOf(piano, violin)),
        MidiChannelInfo(2, false, true, listOf(strings)),
        MidiChannelInfo(10, true, true, listOf(MidiInstrumentChange(0L, 0, 0, 0, "Standard Kit", "标准鼓组", true))),
    )
    return AppUiState(
        tab = tab,
        deviceStatus = DeviceUiStatus.CONNECTED,
        deviceName = "音乐设备 001",
        track = TrackUi("夜曲.mid", 214_000, 3, 980, uploaded = true, channels = channels),
        playback = PlaybackUiState.PAUSED,
        positionMs = 61_000,
        midiSupported = true,
        volumeSupported = true,
        reverbSupported = true,
        resourcesReady = true,
        fmVoiceSupported = true,
        fmVoices = listOf(FmVoice(1, 0, 10), FmVoice(2, 1, 3)),
        ch15ScoreTimbre = "竖琴",
        ch15Options = listOf(PcmTimbreOptionUi(12, "Harp", "C1–G7")),
        recordingsLoaded = true,
        recordings = listOf(
            RecordingUi("a", "夜曲 · 10-30 21:04", "03:34 · 37.7 MB", complete = true, durationMs = 214_000),
            RecordingUi("b", "练习曲 · 10-30 21:20", "接收中 · 12.1 MB", complete = false, statusKind = RecordingUiStatus.IN_PROGRESS, canDelete = false),
        ),
    )
}

@Preview(showBackground = true, name = "空曲目")
@Composable
private fun EmptyControllerPreview() {
    FPGAControllerTheme { ControllerScreen(AppUiState(), PreviewActions) }
}

@Preview(showBackground = true, name = "播放中 · 深色", uiMode = android.content.res.Configuration.UI_MODE_NIGHT_YES)
@Composable
private fun MusicDarkPreview() {
    FPGAControllerTheme(darkTheme = true) { ControllerScreen(previewTrackState(AppTab.MUSIC), PreviewActions) }
}

@Preview(showBackground = true, name = "仪表盘 · 深色", uiMode = android.content.res.Configuration.UI_MODE_NIGHT_YES)
@Composable
private fun DashboardDarkPreview() {
    FPGAControllerTheme(darkTheme = true) { ControllerScreen(previewTrackState(AppTab.DASHBOARD), PreviewActions) }
}

@Preview(showBackground = true, name = "录音 · 浅色")
@Composable
private fun RecordingsLightPreview() {
    FPGAControllerTheme(darkTheme = false) { ControllerScreen(previewTrackState(AppTab.RECORDINGS), PreviewActions) }
}

@Preview(showBackground = true, fontScale = 1.4f, name = "大字体")
@Composable
private fun LargeTextControllerPreview() {
    FPGAControllerTheme {
        ControllerScreen(
            AppUiState(deviceStatus = DeviceUiStatus.CONNECTING, isBusy = true, busyLabel = "正在连接附近的音乐设备"),
            PreviewActions,
        )
    }
}
