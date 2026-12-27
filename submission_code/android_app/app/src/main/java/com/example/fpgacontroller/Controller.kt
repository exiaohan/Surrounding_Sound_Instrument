package com.example.fpgacontroller

import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.SystemClock
import android.provider.OpenableColumns
import android.util.Log
import androidx.core.content.ContextCompat
import com.example.fpgacontroller.audio.AudioRecordingRepository
import com.example.fpgacontroller.audio.AudioReceiveForegroundService
import com.example.fpgacontroller.audio.LocalPlaybackState
import com.example.fpgacontroller.audio.LocalRecordingState
import com.example.fpgacontroller.audio.RecordingItem
import com.example.fpgacontroller.device.DeviceCandidate
import com.example.fpgacontroller.device.DeviceConnectResult
import com.example.fpgacontroller.device.DeviceState
import com.example.fpgacontroller.device.WifiDeviceRepository
import com.example.fpgacontroller.midi.Fpm2Music
import com.example.fpgacontroller.midi.MidiParseException
import com.example.fpgacontroller.midi.ParsedSmf
import com.example.fpgacontroller.midi.PcmTimbre
import com.example.fpgacontroller.midi.PcmTimbreOption
import com.example.fpgacontroller.midi.RoutingMode
import com.example.fpgacontroller.midi.SmfParser
import com.example.fpgacontroller.midi.SampleResourceCatalog
import com.example.fpgacontroller.midi.SampleResourcePlan
import com.example.fpgacontroller.midi.resourceStatusMatches
import com.example.fpgacontroller.network.DeviceInfo
import com.example.fpgacontroller.network.EspApiClient
import com.example.fpgacontroller.network.PlaybackAction
import com.example.fpgacontroller.network.PlaybackStatus
import com.example.fpgacontroller.network.ProtocolException
import com.example.fpgacontroller.ui.AppActions
import com.example.fpgacontroller.ui.AppTab
import com.example.fpgacontroller.ui.AppUiState
import com.example.fpgacontroller.ui.DeviceUi
import com.example.fpgacontroller.ui.DeviceUiStatus
import com.example.fpgacontroller.ui.PcmTimbreOptionUi
import com.example.fpgacontroller.ui.PlaybackUiState
import com.example.fpgacontroller.ui.RecordingUi
import com.example.fpgacontroller.ui.RecordingUiStatus
import com.example.fpgacontroller.ui.TrackUi
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withTimeoutOrNull
import kotlinx.coroutines.withContext
import java.io.ByteArrayOutputStream
import java.io.IOException
import java.io.InputStream
import java.net.SocketTimeoutException
import java.net.UnknownHostException

class Controller(
    private val context: Context,
) : AppActions {
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val recordingSessionPrefs = context.applicationContext.getSharedPreferences("recording_sessions_v2", Context.MODE_PRIVATE)
    private var recordingPreference = recordingSessionPrefs.getBoolean("recording_enabled_preference", true)
    private val deletedRecordingIds = recordingSessionPrefs.getStringSet(DELETED_RECORDINGS_KEY, emptySet()).orEmpty().toMutableSet()
    private val deviceRepository = WifiDeviceRepository(context)
    private val api = EspApiClient(deviceRepository)
    private val audio = AudioRecordingRepository(context, api)
    private val routingPrefs = context.applicationContext.getSharedPreferences("routing_mode_v1", Context.MODE_PRIVATE)
    /** User-chosen arrangement (PCM-led or FM-led), saved and applied to every import. */
    private var routingMode: RoutingMode = RoutingMode.fromName(routingPrefs.getString(ROUTING_MODE_KEY, null))
    private val mutableState = MutableStateFlow(AppUiState(recordingEnabled = recordingPreference,
        recordingStatus = if (recordingPreference) "默认录制" else "未录制", routingMode = routingMode))
    val state: StateFlow<AppUiState> = mutableState.asStateFlow()

    private var currentMusic: Fpm2Music? = null
    private var currentResourcePlan = SampleResourcePlan(SampleResourceCatalog.CATALOG_ID, emptyList())
    private var preparedResourceKey: String? = null
    private var resourceJobGeneration = 0L
    private var pendingMidiImport: PendingMidiImport? = null
    /** Original bytes of the current track, re-converted when the user changes the CH15 timbre. */
    private var currentSource: MidiSource? = null
    /** User-selected CH15 catalog4 resource for [currentSource]; null keeps the score assignment. */
    private var ch15Override: Int? = null
    private val ch15Prefs = context.applicationContext.getSharedPreferences("ch15_timbre_v1", Context.MODE_PRIVATE)
    /**
     * Saved CH15 timbre, applied to imported songs whose CH15 part has no Program Change.
     * A score that selects its own CH15 program keeps it; the user may still change that song.
     */
    private var ch15Default: Int? = ch15Prefs.getInt(CH15_DEFAULT_KEY, -1)
        .takeIf { it >= 0 && SampleResourceCatalog.pcmTimbreOption(it) != null }

    init {
        // The CH15 default is selectable before any song is imported. Building the option list
        // loads the catalog index, so keep it off the main thread.
        scope.launch {
            val options = withContext(Dispatchers.Default) { ch15OptionsUi() }
            mutableState.update { it.copy(ch15Options = it.ch15Options.ifEmpty { options }, ch15Default = ch15Default) }
        }
    }
    private var musicId: String? = null
    private var activeBootId: String? = null
    private var activeDeviceId: String? = null
    private val recordingSessions = mutableMapOf<String, RecordingSession>()
    private var currentDevice: DeviceInfo? = null
    private var volumeCommandInFlight = false
    private var volumePreviewing = false
    private var volumeCommandsPaused = false
    private var volumeEpoch = 0L
    private var volumeRevision = 0L
    private var recordingSetupPending = false
    private var connectionEpoch = 0L
    private var pendingPermissionAction: (() -> Unit)? = null
    private var pendingPermissionNames: List<String> = emptyList()
    private var statusJob: Job? = null
    private var collectJob: Job? = null
    private var seekJob: Job? = null
    private val controlMutex = Mutex()
    private val volumeRequests = Channel<VolumeRequest>(Channel.CONFLATED)
    private val reverbRequests = Channel<ReverbRequest>(Channel.CONFLATED)
    private var reverbPreviewing = false
    private var reverbCommandInFlight = false
    private val receiverStarted = mutableSetOf<String>()
    private val recordingWarningsShown = mutableSetOf<String>()
    private val statusErrorGate = DeviceStatusErrorGate()
    private var started = false
    private var host: HostCallbacks? = null

    fun attachHost(
        owner: Any,
        requestMidiPicker: () -> Unit,
        requestPermissions: (List<String>) -> Unit,
        requestWavExport: (recordingId: String, fileName: String) -> Unit,
    ) {
        host = HostCallbacks(owner, requestMidiPicker, requestPermissions, requestWavExport)
    }

    fun detachHost(owner: Any) {
        if (host?.owner === owner) host = null
    }

    fun start() {
        if (started) return
        started = true
        collectJob = scope.launch {
            launch { volumeWorker() }
            launch { reverbWorker() }
            launch {
                deviceRepository.state.collect(::applyDeviceState)
            }
            launch {
                audio.recordings.collect { recordings ->
                    val limited = recordings.firstOrNull {
                        it.errorCode == "RECORDING_LIMIT_REACHED" && recordingWarningsShown.add(it.id)
                    }
                    mutableState.update {
                        it.copy(recordings = recordings.toUi(), error = limited?.error ?: it.error)
                    }
                }
            }
            launch {
                audio.receivingIds.collect {
                    mutableState.update { current -> current.copy(recordings = audio.recordings.value.toUi()) }
                }
            }
            launch {
                audio.playbackState.collect(::applyLocalPlaybackState)
            }
            launch {
                runCatching { audio.refreshList() }
                mutableState.update { it.copy(recordingsLoaded = true) }
            }
        }
    }

    fun close() {
        statusJob?.cancel()
        collectJob?.cancel()
        volumeRequests.close()
        reverbRequests.close()
        seekJob?.cancel()
        // A foreground audio receiver is owned by the service and keeps draining when the UI closes.
        if (receiverStarted.isEmpty()) deviceRepository.disconnect()
        scope.cancel()
    }

    fun importMidi(uri: Uri) {
        if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再导入 MIDI。")
        if (mutableState.value.isBusy) return
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在读取并解析 MIDI…", error = null, notice = null) }
        scope.launch {
            try {
                val (displayName, bytes) = kotlinx.coroutines.withContext(Dispatchers.IO) {
                    runCatching {
                        context.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                    val name = queryDisplayName(uri) ?: "music.mid"
                    val data = context.contentResolver.openInputStream(uri)?.use(::readBoundedMidi)
                        ?: throw IllegalArgumentException("无法读取所选文件")
                    name to data
                }
                parseImportedMidi(displayName, bytes)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                logFailure("解析 MIDI", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "MIDI 文件无法读取或解析，请选择有效文件。")) }
            }
        }
    }

    private suspend fun parseImportedMidi(displayName: String, bytes: ByteArray, sequenceIndex: Int? = null) {
        if (sequenceIndex == null) {
            val sequences = withContext(Dispatchers.Default) { SmfParser.inspectSequenceNames(bytes) }
            if (sequences.size > 1) {
                if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再导入 MIDI。")
                pendingMidiImport = PendingMidiImport(displayName, bytes)
                mutableState.update { it.copy(midiSequences = sequences, isBusy = false, busyLabel = null) }
                return
            }
        }
        // Resource planning scans every sample note; keep it off the main thread with parsing.
        val source = MidiSource(displayName, bytes, sequenceIndex ?: 0)
        val default = ch15Default
        val mode = routingMode
        val (imported, options) = withContext(Dispatchers.Default) {
            val scoreConverted = convertMidi(source, ch15Override = null, mode)
            val usesCh15 = scoreConverted.parsed.channels.any { it.channel == 15 && it.hasNotes }
            // The saved default fills in when the score does not choose a CH15 program itself; with no
            // CH15 part it is preloaded for an external keyboard on CH15.
            val withDefault = default?.takeIf { !usesCh15 || !scoreConverted.parsed.ch15ScoreProgram }?.let { id ->
                SampleResourceCatalog.pcmTimbreOption(id)?.let { option ->
                    runCatching { convertWithCh15(source, option, mode) }.getOrNull()?.let { it to id }
                }
            }
            Ch15Import(scoreConverted, withDefault?.first, withDefault?.second) to ch15OptionsUi()
        }
        if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再导入 MIDI。")
        currentSource = source
        ch15Override = imported.defaultId
        pendingMidiImport = null
        val scoreTimbre = imported.score.parsed.channels.firstOrNull { it.channel == 15 && it.hasNotes }?.routedVoiceName
        applyConvertedTrack(source, imported.withDefault ?: imported.score)
        mutableState.update { it.copy(ch15Options = options, ch15Selection = imported.defaultId, ch15ScoreTimbre = scoreTimbre,
            ch15Default = ch15Default) }
    }

    private class Ch15Import(val score: ConvertedMidi, val withDefault: ConvertedMidi?, val defaultId: Int?)

    private fun saveCh15Default(resourceId: Int?) {
        ch15Default = resourceId
        ch15Prefs.edit().apply { if (resourceId == null) remove(CH15_DEFAULT_KEY) else putInt(CH15_DEFAULT_KEY, resourceId) }.apply()
        mutableState.update { it.copy(ch15Default = resourceId) }
    }

    private fun convertMidi(source: MidiSource, ch15Override: PcmTimbre?, mode: RoutingMode): ConvertedMidi {
        val parsed = SmfParser.parseForSampleChannels(source.bytes, source.sequenceIndex, ch15Override, mode)
        return ConvertedMidi(parsed, SampleResourceCatalog.plan(parsed.channels, parsed.sampleNoteUses, parsed.liveCh15))
    }

    private fun ch15OptionsUi(): List<PcmTimbreOptionUi> = SampleResourceCatalog.pcmTimbreOptions().map { option ->
        PcmTimbreOptionUi(option.timbre.resourceId, option.name,
            "${midiNoteName(option.pitchRange.first)}–${midiNoteName(option.pitchRange.last)}")
    }

    private fun midiNoteName(pitch: Int): String =
        listOf("C", "C#", "D", "D#", "E", "F", "F#", "G", "G#", "A", "A#", "B")[pitch % 12] + (pitch / 12 - 1)

    /** Installs a freshly converted song exactly like a new import: it must be uploaded and prepared again. */
    private fun applyConvertedTrack(source: MidiSource, converted: ConvertedMidi) {
        val detailed = converted.parsed
        val parsed = detailed.music
        resourceJobGeneration++
        currentResourcePlan = converted.plan
        val ports = detailed.metaEvents.filter { it.type == 0x21 && it.data.size == 1 }.map { it.data[0] }.toSet()
        val deviceNames = detailed.metaEvents.filter { it.type == 0x09 }.map { it.data.toList() }.toSet()
        val routingWarning = if (ports.size > 1 || ports.any { it.toInt() != 0 } || deviceNames.size > 1)
            "文件按多个输出端口编排；本设备只有一路输出，所有声部将一起播放。" else null
        val title = if (detailed.format == 2) "${source.name} · ${detailed.sequenceNames[detailed.selectedSequence]}" else source.name
        currentMusic = parsed
        musicId = null
        preparedResourceKey = null
        mutableState.update {
            it.copy(
                track = TrackUi(title, parsed.durationUs / 1_000L,
                    if (detailed.format == 2) 1 else detailed.trackCount, parsed.eventCount,
                    uploaded = false, channels = detailed.channels, requiresExtendedMidi = parsed.requiresFpm3,
                    compatibilityNote = listOfNotNull(routingWarning, detailed.routingNotice).joinToString("\n").ifBlank { null },
                    deviceChannels = detailed.deviceChannels, omittedParts = detailed.omittedParts,
                    channelActivity = detailed.channelActivity),
                midiSequences = emptyList(), playback = PlaybackUiState.EMPTY, positionMs = 0L,
                seekSupported = !parsed.requiresFpm3, isBusy = false, busyLabel = null,
                resourcesReady = false, resourcesFailed = false,
                notice = null, error = null,
            )
        }
    }

    override fun setChannel15Timbre(resourceId: Int?) {
        if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再更换 CH15 音色。")
        if (mutableState.value.isBusy) return
        val option = resourceId?.let {
            SampleResourceCatalog.pcmTimbreOption(it) ?: return showError("所选 CH15 音色不可用，已保留原选择。")
        }
        val source = currentSource
        // A chosen timbre becomes the default; without a song, "none" clears it.
        if (resourceId != null || source == null) saveCh15Default(resourceId)
        val connected = mutableState.value.deviceStatus == DeviceUiStatus.CONNECTED
        val revoice = source != null && resourceId != ch15Override
        val mode = routingMode
        if (option == null && !revoice) return
        val name = option?.name ?: "曲谱分配"
        mutableState.update { it.copy(isBusy = true, busyLabel = "CH15 改为 $name…", ch15Applying = true,
            error = null, notice = null) }
        scope.launch {
            try {
                if (revoice && source != null) {
                    // The song keeps the choice for its next upload; it is not re-sent now.
                    val converted = withContext(Dispatchers.Default) { convertWithCh15(source, option, mode) }
                    if (currentSource !== source) return@launch clearBusy()
                    ch15Override = resourceId
                    applyConvertedTrack(source, converted)
                    mutableState.update { it.copy(ch15Selection = resourceId, isBusy = true, busyLabel = "CH15 改为 $name…") }
                }
                val notice = when {
                    option == null -> "CH15 已恢复曲谱分配；发送曲目后生效。"
                    !connected -> "CH15 已设为 ${option.name}；连接设备后再次选择即可载入键盘演奏。"
                    else -> {
                        mutableState.update { it.copy(busyLabel = "CH15 ${option.name}：正在载入音色…") }
                        loadLiveCh15(option)
                        "CH15 已切换为 ${option.name}，可用 MIDI 键盘在 CH15 演奏。" +
                            if (source != null) "播放曲目前请重新发送。" else ""
                    }
                }
                mutableState.update { it.copy(isBusy = false, busyLabel = null, notice = notice) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                    handleSessionChange("设备已重启，请重新连接")
                    return@launch
                }
                logFailure("更换 CH15 音色", error)
                showError(UserFacingErrors.message(error, "CH15 音色载入失败，请重试。"))
            } finally {
                mutableState.update { it.copy(ch15Applying = false) }
            }
        }
    }

    /**
     * Loads [option]'s full key range into the 138K DDR and selects it on CH15 for a MIDI
     * keyboard, then waits until the device reports it ready. This replaces whatever song
     * timbres were loaded, so the current song must be prepared again before it plays.
     */
    private suspend fun loadLiveCh15(option: PcmTimbreOption) {
        val plan = withContext(Dispatchers.Default) { SampleResourceCatalog.liveCh15Plan(option.timbre) }
        preparedResourceKey = null
        mutableState.update { it.copy(resourcesReady = false, resourcesFailed = false) }
        var status = api.setLiveCh15(plan, option.timbre)
        val deadline = SystemClock.elapsedRealtime() + RESOURCE_PREPARATION_TIMEOUT_MS
        while (true) {
            val ours = status.resourcesMusicId == LIVE_CH15_ID && status.resourceIds == plan.wireIds &&
                status.resourceSampleCount == plan.sampleIds.size && status.resourceSampleCrc32 == plan.sampleCrc32
            if (ours && status.resourcesState == "ready") {
                mutableState.update { it.copy(ch15LiveLoaded = option.timbre.resourceId) }
                return
            }
            if (ours && status.resourcesState == "error")
                throw ProtocolException("RESOURCE_PREPARATION_FAILED", status.resourcesError.ifBlank { "CH15 音色载入失败" })
            if (SystemClock.elapsedRealtime() > deadline) throw ProtocolException("RESOURCE_PREPARATION_TIMEOUT", "CH15 音色载入超时")
            delay(LIVE_CH15_POLL_MS)
            status = api.status()
        }
    }

    /** A plan over device capacity is reported as a parse error so the previous selection stays active. */
    private fun convertWithCh15(source: MidiSource, option: PcmTimbreOption?, mode: RoutingMode): ConvertedMidi = try {
        convertMidi(source, option?.timbre, mode)
    } catch (error: MidiParseException) {
        throw error
    } catch (error: IllegalArgumentException) {
        throw MidiParseException("所选 CH15 音色使曲目超出设备音色容量，已保留原选择。", error)
    }

    /**
     * Saves the arrangement mode and re-converts the current track with it, keeping its CH15
     * choice. Like a CH15 change, the track must be sent and prepared again before it plays.
     */
    override fun setRoutingMode(mode: RoutingMode) {
        if (mode == routingMode) return
        if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再切换编排模式。")
        if (mutableState.value.isBusy) return
        val previous = routingMode
        val source = currentSource
        if (source == null) return saveRoutingMode(mode)
        val ch15Option = ch15Override?.let(SampleResourceCatalog::pcmTimbreOption)
        mutableState.update { it.copy(isBusy = true, busyLabel = "改为${mode.label}…", error = null, notice = null) }
        scope.launch {
            try {
                val (score, converted) = withContext(Dispatchers.Default) {
                    val score = convertMidi(source, ch15Override = null, mode)
                    score to (ch15Option?.let { convertWithCh15(source, it, mode) } ?: score)
                }
                if (currentSource !== source || routingMode != previous) return@launch clearBusy()
                saveRoutingMode(mode)
                applyConvertedTrack(source, converted)
                val scoreTimbre = score.parsed.channels.firstOrNull { it.channel == 15 && it.hasNotes }?.routedVoiceName
                mutableState.update { it.copy(ch15ScoreTimbre = scoreTimbre,
                    notice = "已切换为${mode.label}；发送曲目后生效。") }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                logFailure("切换编排模式", error)
                showError(UserFacingErrors.message(error, "曲目无法按${mode.label}编排，已保留${previous.label}。"))
            }
        }
    }

    private fun saveRoutingMode(mode: RoutingMode) {
        routingMode = mode
        routingPrefs.edit().putString(ROUTING_MODE_KEY, mode.name).apply()
        mutableState.update { it.copy(routingMode = mode) }
    }

    override fun selectMidiSequence(index: Int) {
        val pending = pendingMidiImport ?: return
        if (mutableState.value.isBusy || index !in mutableState.value.midiSequences.indices) return
        mutableState.update { it.copy(midiSequences = emptyList(), isBusy = true, busyLabel = "正在解析所选序列…", error = null) }
        scope.launch {
            try {
                parseImportedMidi(pending.name, pending.bytes, index)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                pendingMidiImport = null
                logFailure("解析 MIDI 序列", error)
                showError(UserFacingErrors.message(error, "MIDI 序列无法解析，请选择有效文件。"))
            }
        }
    }

    override fun cancelMidiSequenceSelection() {
        pendingMidiImport = null
        mutableState.update { it.copy(midiSequences = emptyList()) }
    }

    override fun selectTab(tab: AppTab) {
        mutableState.update { it.copy(tab = tab) }
    }

    override fun importMidi() {
        if (isPlaybackLocked()) return showError("当前曲目正在播放或暂停，请先重置后再导入 MIDI。")
        host?.requestMidiPicker?.invoke()
    }

    private fun isPlaybackLocked(): Boolean = mutableState.value.playback in setOf(PlaybackUiState.PLAYING, PlaybackUiState.PAUSED)

    /** Why [parsed] cannot be sent now, or null when it can. */
    private fun uploadBlocker(parsed: Fpm2Music): String? = when {
        mutableState.value.deviceStatus != DeviceUiStatus.CONNECTED -> "请先连接设备热点"
        currentDevice?.maxFileSize?.let { parsed.payload.size > it } == true ->
            "这首曲目约 ${(parsed.payload.size + 1023) / 1024} KB，超过设备单曲上限 ${currentDevice!!.maxFileSize / 1024} KB，请更新设备软件后发送。"
        parsed.requiresFpm3 && currentDevice?.capabilities?.extendedMidi != true -> "这首曲目包含系统指令，请更新设备软件后重新发送。"
        mutableState.value.track?.channels?.any { it.isFm } == true && currentDevice?.capabilities?.fmVoice != true ->
            "请更新设备软件后发送含 FM 音色的曲目。"
        else -> null
    }

    override fun upload() {
        if (mutableState.value.isBusy) return
        val parsed = currentMusic ?: return showError("请先选择有效的 MIDI 文件")
        uploadBlocker(parsed)?.let { return showError(it) }
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在发送曲目…", error = null, notice = null) }
        scope.launch { sendAndPrepare(parsed) }
    }

    /** Uploads [parsed], syncs volume and prepares its timbres; the caller has set the busy state. */
    private suspend fun sendAndPrepare(parsed: Fpm2Music) {
            try {
                val uploaded = api.upload(parsed.payload)
                musicId = uploaded.musicId
                var volumeSyncFailed = false
                val volume = mutableState.value
                if (currentDevice?.capabilities?.volume == true) {
                    try {
                        controlMutex.withLock {
                            api.control(PlaybackAction.VOLUME, uploaded.musicId, volume = volume.volume.toInt().coerceIn(0, 100), muted = volume.muted)
                        }
                    } catch (cancelled: CancellationException) {
                        throw cancelled
                    } catch (error: Exception) {
                        if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                            handleSessionChange("设备已重启，请重新连接并发送曲目")
                            return
                        }
                        logFailure("同步设备音量", error)
                        volumeSyncFailed = true
                    }
                }
                mutableState.update { it.copy(track = it.track?.copy(uploaded = true)) }
                prepareCurrentResources(uploaded.musicId)
                mutableState.update { it.copy(playback = PlaybackUiState.READY, positionMs = 0, isBusy = false,
                    busyLabel = null, notice = null,
                    error = if (volumeSyncFailed) "曲目已发送，但音量同步失败；请确认设备连接后再播放。" else null) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                    handleSessionChange("设备已重启，请重新连接并发送曲目")
                    return
                }
                logFailure("发送曲目", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, resourcesReady = false,
                    resourcesFailed = musicId != null, error = UserFacingErrors.message(error,
                        if (musicId != null) "曲目已发送，音色准备失败；可重试准备。" else "曲目发送失败，请重试。")) }
            }
    }

    override fun retryResourcePreparation() {
        val id = musicId ?: return showError("请先发送曲目")
        if (mutableState.value.isBusy || mutableState.value.deviceStatus != DeviceUiStatus.CONNECTED) return
        mutableState.update { it.copy(isBusy = true, busyLabel = "准备音色…", error = null, notice = null) }
        scope.launch {
            try {
                prepareCurrentResources(id)
                mutableState.update { it.copy(playback = PlaybackUiState.READY, positionMs = 0, isBusy = false,
                    busyLabel = null, resourcesFailed = false) }
            } catch (cancelled: CancellationException) { throw cancelled }
            catch (error: Exception) {
                if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                    handleSessionChange("设备已重启，请重新连接并发送曲目")
                    return@launch
                }
                logFailure("准备音色", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, resourcesReady = false,
                    resourcesFailed = true, error = UserFacingErrors.message(error, "音色准备失败，可重试。")) }
            }
        }
    }

    private suspend fun prepareCurrentResources(id: String) {
        val info = currentDevice ?: throw ProtocolException("RESOURCE_PREPARATION_UNAVAILABLE", "设备未连接")
        if (!info.capabilities.resourcePrepare)
            throw ProtocolException("RESOURCE_PREPARATION_UNAVAILABLE", "当前设备软件不支持音色准备")
        val plan = currentResourcePlan
        val generation = ++resourceJobGeneration
        val deviceId = info.deviceId
        val bootId = info.bootId
        fun ensureCurrentPreparation() {
            if (generation != resourceJobGeneration || musicId != id || currentDevice?.deviceId != deviceId ||
                currentDevice?.bootId != bootId || currentResourcePlan != plan ||
                mutableState.value.deviceStatus != DeviceUiStatus.CONNECTED
            ) throw CancellationException("Resource preparation belongs to a stale device session")
        }
        val key = resourcePlanKey(id, plan)
        preparedResourceKey = null
        // A song plan replaces the live CH15 timbre in the 138K.
        mutableState.update { it.copy(resourcesReady = false, resourcesFailed = false, busyLabel = "准备音色…", ch15LiveLoaded = null) }
        val deadline = SystemClock.elapsedRealtime() + RESOURCE_PREPARATION_TIMEOUT_MS
        fun matches(status: PlaybackStatus) = status.resourcesMusicId == id &&
            status.resourcesCatalogId == plan.catalogId && status.resourceIds == plan.wireIds &&
            (plan.catalogId != SampleResourceCatalog.SPARSE_CATALOG_ID ||
                (status.resourceSampleCount == plan.sampleIds.size && status.resourceSampleCrc32 == plan.sampleCrc32 &&
                    status.resourcePlanFlags == plan.flags))
        fun isReady(status: PlaybackStatus) = matches(status) &&
            resourceStatusMatches(id, plan, status.resourcesState, status.resourcesMusicId,
                status.resourcesCatalogId, status.resourceIds, status.resourceSampleCount,
                status.resourceSampleCrc32, status.resourcePlanFlags)
        fun isPreparing(status: PlaybackStatus) = matches(status) && status.resourcesState == "preparing"
        fun isRetryable(error: Exception) = when (error) {
            is ProtocolException -> error.code in setOf("NETWORK_IO", "NETWORK_LOST", "RECEIVE_TIMEOUT") ||
                error.httpStatus == 408 || error.httpStatus == 429 ||
                (error.httpStatus != null && error.httpStatus in 500..599)
            else -> error is IOException
        }
        suspend fun readStatusUntilReachable(): PlaybackStatus {
            var lastTransient: Exception? = null
            while (SystemClock.elapsedRealtime() < deadline) {
                ensureCurrentPreparation()
                try {
                    return api.status().also { ensureCurrentPreparation() }
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    if (error is ProtocolException && error.code == "DEVICE_REBOOTED") throw error
                    if (!isRetryable(error)) throw error
                    lastTransient = error
                    val remaining = (deadline - SystemClock.elapsedRealtime()).coerceAtLeast(1L)
                    delay(minOf(1_000L, remaining))
                }
            }
            throw ProtocolException("RESOURCE_PREPARATION_TIMEOUT", lastTransient?.message ?: "音色准备超时", lastTransient)
        }
        suspend fun waitBriefly() {
            val remaining = deadline - SystemClock.elapsedRealtime()
            if (remaining > 0L) delay(minOf(1_000L, remaining))
        }
        fun adoptReady() {
            preparedResourceKey = key
            mutableState.update { it.copy(resourcesReady = true, resourcesFailed = false) }
        }

        var status = readStatusUntilReachable()
        if (isReady(status)) {
            adoptReady()
            return
        }
        var postNeeded = !isPreparing(status)
        var postAccepted = false
        var pendingPostRequestId: String? = null
        while (SystemClock.elapsedRealtime() < deadline) {
            ensureCurrentPreparation()
            if (postNeeded) {
                val requestId = pendingPostRequestId ?: java.util.UUID.randomUUID().toString().also {
                    pendingPostRequestId = it
                }
                try {
                    status = api.prepareResources(id, plan.catalogId, plan.resourceIds, requestId,
                        plan.sampleIds, plan.sampleCrc32, plan.flags)
                    ensureCurrentPreparation()
                    pendingPostRequestId = null
                    postAccepted = true
                } catch (error: CancellationException) {
                    throw error
                } catch (error: Exception) {
                    if (error is ProtocolException && error.code == "DEVICE_REBOOTED") throw error
                    if (!isRetryable(error)) throw error
                    // POST may have reached the FPGA before the connection failed. Query first.
                    postAccepted = true
                    status = readStatusUntilReachable()
                }
                if (isReady(status)) {
                    adoptReady()
                    return
                }
                if (isPreparing(status)) {
                    postNeeded = false
                    continue
                }
                if (status.resourcesState == "error" && matches(status) && postAccepted)
                    throw ProtocolException("RESOURCE_PREPARATION_FAILED", status.resourcesError.ifBlank { "设备音色准备失败" })
                if (status.resourcesState !in setOf("unprepared", "error", "preparing", "ready"))
                    throw ProtocolException("RESOURCE_STATUS_INVALID", "设备音色状态无效")
                postNeeded = true
                waitBriefly()
            } else {
                status = readStatusUntilReachable()
                if (isReady(status)) {
                    adoptReady()
                    return
                }
                if (isPreparing(status)) {
                    waitBriefly()
                } else {
                    if (status.resourcesState == "error" && matches(status))
                        throw ProtocolException("RESOURCE_PREPARATION_FAILED", status.resourcesError.ifBlank { "设备音色准备失败" })
                    if (status.resourcesState !in setOf("unprepared", "error", "preparing", "ready"))
                        throw ProtocolException("RESOURCE_STATUS_INVALID", "设备音色状态无效")
                    postNeeded = true
                    pendingPostRequestId = null
                }
            }
        }
        throw ProtocolException("RESOURCE_PREPARATION_TIMEOUT", "音色准备超时")
    }
    private fun resourcesReadyForCurrentMusic(): Boolean {
        val id = musicId ?: return false
        val plan = currentResourcePlan
        return preparedResourceKey == resourcePlanKey(id, plan) && mutableState.value.resourcesReady
    }

    private fun resourcePlanKey(id: String, plan: SampleResourcePlan): String =
        "$id|${plan.catalogId}|${plan.wireIds}|${plan.sampleIds.size}|${plan.sampleCrc32Hex}|${plan.flags}"

    override fun playbackToggle() {
        if (mutableState.value.isBusy) return
        val id = musicId ?: return showError("请先把曲目发送到设备")
        val current = mutableState.value.playback
        val action = when (current) {
            PlaybackUiState.PLAYING -> PlaybackAction.PAUSE
            PlaybackUiState.PAUSED -> PlaybackAction.RESUME
            PlaybackUiState.READY, PlaybackUiState.STOPPED, PlaybackUiState.COMPLETED -> PlaybackAction.PLAY
            else -> return
        }
        if (action in setOf(PlaybackAction.PLAY, PlaybackAction.RESUME) && !resourcesReadyForCurrentMusic()) {
            return showError("请先完成音色准备")
        }
        runControl(action, id, busyLabel = when (action) {
            PlaybackAction.PAUSE -> "正在暂停…"
            PlaybackAction.RESUME -> "正在继续…"
            else -> "正在启动播放…"
        })
    }

    override fun resetPlayback() {
        if (mutableState.value.isBusy) return
        val id = musicId ?: return
        runControl(PlaybackAction.STOP, id, busyLabel = "正在重置播放位置…")
    }

    override fun seekTo(positionMs: Long) {
        if (mutableState.value.isBusy) return
        if (!resourcesReadyForCurrentMusic()) return showError("请先完成音色准备")
        if (!mutableState.value.seekSupported || currentMusic?.requiresFpm3 == true) {
            return showError("此曲目包含系统设置指令，请顺序播放或重置后从头播放。")
        }
        val id = musicId ?: return
        val current = mutableState.value
        if (positionMs < current.positionMs && (current.recordingEnabled || !current.canSeekBackward)) {
            mutableState.update { it.copy(notice = "录制期间不能回退。", error = null) }
            return
        }
        seekJob?.cancel()
        pausePendingVolume()
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在跳转…", error = null) }
        seekJob = scope.launch {
            delay(SEEK_DEBOUNCE_MS)
            try {
                controlMutex.withLock {
                    val response = api.control(PlaybackAction.SEEK, id, targetUs = positionMs.coerceAtLeast(0L) * 1_000L)
                    applyControlResponse(response)
                }
                pollStatusOnce()
                mutableState.update { it.copy(isBusy = false, busyLabel = null) }
            } catch (error: Exception) {
                logFailure("跳转播放进度", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "无法跳转到所选进度，请重试。")) }
                pollStatusOnce()
            } finally {
                volumeCommandsPaused = false
            }
        }
    }

    override fun setRecording(enabled: Boolean) {
        if (mutableState.value.isBusy) return
        if (currentDevice?.capabilities?.recording != true) return showError("当前设备不支持录音")
        runControl(PlaybackAction.RECORDING, musicId.orEmpty(), enabled = enabled, busyLabel = if (enabled) "正在启动录音回传…" else "正在结束录音…")
    }

    override fun previewVolume(value: Float) {
        val device = currentDevice ?: return
        if (!device.capabilities.volume || volumeCommandsPaused || mutableState.value.isBusy) return
        val setting = VolumeSetting(mutableState.value.volume.toInt(), mutableState.value.muted).drag(value)
        volumePreviewing = true
        mutableState.update { it.copy(volume = setting.level.toFloat(), muted = setting.muted, error = null) }
        volumeRequests.trySend(VolumeRequest(setting.level, setting.muted, isFinal = false, epoch = volumeEpoch, revision = ++volumeRevision))
    }

    override fun finishVolume(value: Float) {
        val device = currentDevice ?: run { volumePreviewing = false; return showError("请先连接设备") }
        if (!device.capabilities.volume) { volumePreviewing = false; return showError("当前设备不支持音量控制") }
        if (volumeCommandsPaused || mutableState.value.isBusy) { volumePreviewing = false; return }
        val setting = VolumeSetting(mutableState.value.volume.toInt(), mutableState.value.muted).drag(value)
        volumePreviewing = true
        mutableState.update { it.copy(volume = setting.level.toFloat(), muted = setting.muted, error = null) }
        volumeRequests.trySend(VolumeRequest(setting.level, setting.muted, isFinal = true, epoch = volumeEpoch, revision = ++volumeRevision))
    }

    override fun setMuted(muted: Boolean) {
        if (mutableState.value.isBusy || volumeCommandsPaused) return
        val device = currentDevice ?: run { volumePreviewing = false; return showError("请先连接设备") }
        if (!device.capabilities.volume) { volumePreviewing = false; return showError("当前设备不支持音量控制") }
        val setting = VolumeSetting(mutableState.value.volume.toInt(), mutableState.value.muted).mute(muted)
        volumePreviewing = true
        mutableState.update { it.copy(muted = setting.muted, error = null) }
        volumeRequests.trySend(VolumeRequest(setting.level, setting.muted, isFinal = true, epoch = volumeEpoch, revision = ++volumeRevision))
    }

    override fun previewReverb(value: Float) {
        val device = currentDevice ?: return
        if (!device.capabilities.reverb || volumeCommandsPaused || mutableState.value.isBusy) return
        val clamped = value.toInt().coerceIn(0, 100)
        reverbPreviewing = true
        mutableState.update { it.copy(reverb = clamped.toFloat(), error = null) }
        reverbRequests.trySend(ReverbRequest(clamped, false, volumeEpoch))
    }

    override fun finishReverb(value: Float) {
        val device = currentDevice ?: run { reverbPreviewing = false; return showError("请先连接设备") }
        if (!device.capabilities.reverb) { reverbPreviewing = false; return showError("请更新设备软件以使用混响控制") }
        if (volumeCommandsPaused || mutableState.value.isBusy) { reverbPreviewing = false; return }
        val clamped = value.toInt().coerceIn(0, 100)
        reverbPreviewing = true
        mutableState.update { it.copy(reverb = clamped.toFloat(), error = null) }
        reverbRequests.trySend(ReverbRequest(clamped, true, volumeEpoch))
    }

    override fun setFmVoice(channel: Int, bank: Int, program: Int) {
        if (mutableState.value.isBusy || volumeCommandsPaused) return
        if (currentDevice?.capabilities?.fmVoice != true) return showError("请更新设备软件以配置 FM 音色。")
        if (channel !in 1..2 || bank !in 0..3 || program !in 0..31) return showError("请选择有效的 FM 音色。")
        pausePendingVolume()
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在配置 CH$channel 的 FM 音色…", error = null, notice = null) }
        scope.launch {
            try {
                controlMutex.withLock {
                    val revision = volumeRevision
                    val status = api.setFmVoice(channel, bank, program)
                    if (status.fmVoices.none { it.channel == channel && it.bank == bank && it.program == program }) {
                        throw ProtocolException("FM_VOICE_NOT_CONFIRMED", "设备尚未确认 FM 音色，请重试。")
                    }
                    applyPlaybackStatus(status, revision)
                }
                mutableState.update { it.copy(isBusy = false, busyLabel = null) }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                    handleSessionChange("设备已重启，请重新连接并发送曲目")
                    return@launch
                }
                logFailure("配置 FM 音色", error)
                showError(UserFacingErrors.message(error, "FM 音色设置失败，请重试。"))
            } finally {
                volumeCommandsPaused = false
            }
        }
    }

    override fun scanDevices() {
        if (mutableState.value.isBusy) return
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在扫描附近设备…", error = null, notice = null) }
        scope.launch {
            try {
                when (val result = deviceRepository.scan()) {
                    is com.example.fpgacontroller.device.ScanOutcome.PermissionRequired -> {
                        requestPermissionFor(result.permissionNames, "扫描附近设备") { scanDevices() }
                    }
                    is com.example.fpgacontroller.device.ScanOutcome.Failed -> {
                        Log.w(TAG, "设备scan failed: ${result.reason}")
                        mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, error = UserFacingErrors.deviceFailure(result.reason, "无法扫描附近设备，请稍后重试。")) }
                    }
                    com.example.fpgacontroller.device.ScanOutcome.LocationServicesDisabled -> {
                        mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, error = "请在系统设置中开启定位服务后，再扫描附近 Wi-Fi。") }
                        runCatching { context.startActivity(deviceRepository.openLocationSettingsIntent().addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }
                    }
                    is com.example.fpgacontroller.device.ScanOutcome.Found -> {
                        mutableState.update {
                            it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, notice = if (result.cached) "显示系统缓存的扫描结果。" else null)
                        }
                    }
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                logFailure("扫描设备", error)
                showError(UserFacingErrors.message(error, "无法扫描附近设备，请稍后重试。"))
            } finally {
                clearBusy()
            }
        }
    }

    override fun connect(device: DeviceUi) {
        if (mutableState.value.isBusy) return
        val candidate = (deviceRepository.state.value as? DeviceState.Candidates)?.items?.firstOrNull { it.id == device.id && it.ssid == device.ssid }
            ?: return showError("设备列表已过期，请重新扫描")
        val requestEpoch = ++connectionEpoch
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在连接音乐设备…", error = null, notice = null) }
        scope.launch {
            try {
                if (Build.VERSION.SDK_INT < 29) {
                    val existing = deviceRepository.verifyCurrentConnection()
                    if (requestEpoch != connectionEpoch) return@launch
                    if (existing is DeviceConnectResult.Connected) {
                        applyConnected(existing.device.info)
                        return@launch
                    }
                }
                val result = deviceRepository.connect(candidate)
                if (requestEpoch != connectionEpoch) return@launch
                when (result) {
                    is DeviceConnectResult.Connected -> applyConnected(result.device.info)
                    is DeviceConnectResult.PermissionRequired -> requestPermissionFor(result.permissionNames, "连接设备") { connect(device) }
                    is DeviceConnectResult.AwaitingSystemSettings -> {
                        mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, notice = "请在系统 Wi-Fi 设置中连接设备热点，返回后重试。") }
                        context.startActivity(Intent(android.provider.Settings.ACTION_WIFI_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                    is DeviceConnectResult.UserCancelled -> finishCancelledConnection()
                    is DeviceConnectResult.Failed -> failConnection(result.reason)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (requestEpoch != connectionEpoch) return@launch
                logFailure("连接设备", error)
                mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "无法连接设备，请确认设备热点可用后重试。")) }
            } finally {
                if (requestEpoch == connectionEpoch) clearBusy()
            }
        }
    }

    override fun connectNearby() {
        if (mutableState.value.isBusy) return
        val requestEpoch = ++connectionEpoch
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在寻找并连接设备…", error = null, notice = null) }
        scope.launch {
            try {
                val result = deviceRepository.discoverAndConnect()
                if (requestEpoch != connectionEpoch) return@launch
                when (result) {
                    is DeviceConnectResult.Connected -> applyConnected(result.device.info)
                    is DeviceConnectResult.PermissionRequired -> requestPermissionFor(result.permissionNames, "连接设备") { connectNearby() }
                    is DeviceConnectResult.AwaitingSystemSettings -> {
                        mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, notice = "请在系统 Wi-Fi 设置中连接设备热点，再返回此页面。") }
                        context.startActivity(Intent(android.provider.Settings.ACTION_WIFI_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    }
                    is DeviceConnectResult.UserCancelled -> finishCancelledConnection()
                    is DeviceConnectResult.Failed -> failConnection(result.reason)
                }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (requestEpoch != connectionEpoch) return@launch
                logFailure("寻找并连接设备", error)
                mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "无法连接设备，请检查设备热点后重试。")) }
            } finally {
                if (requestEpoch == connectionEpoch) clearBusy()
            }
        }
    }

    override fun cancelConnection() {
        connectionEpoch++
        pendingPermissionAction = null
        pendingPermissionNames = emptyList()
        try {
            deviceRepository.cancelConnection()
            finishCancelledConnection()
        } catch (error: Exception) {
            logFailure("取消设备连接", error)
            mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "无法取消连接，请稍后重试。")) }
        }
    }

    override fun requestPermissions() {
        val missing = mutableState.value.permissionNames
        if (missing.isEmpty()) return
        try {
            host?.requestPermissions?.invoke(missing)
        } catch (error: Exception) {
            logFailure("请求系统权限", error)
            showError("无法打开系统权限请求，请检查应用权限设置。")
        }
    }

    fun onPermissionResult() {
        val missing = pendingPermissionNames.filterNot { permission ->
            ContextCompat.checkSelfPermission(context, permission) == PackageManager.PERMISSION_GRANTED
        }
        if (missing.isNotEmpty()) {
            mutableState.update {
                it.copy(
                    deviceStatus = DeviceUiStatus.PERMISSION,
                    permissionNames = missing,
                    isBusy = false,
                    busyLabel = null,
                    error = "尚未授予所需权限；允许后可继续连接设备。"
                )
            }
            return
        }
        val action = pendingPermissionAction
        pendingPermissionAction = null
        pendingPermissionNames = emptyList()
        if (action != null) action() else if (mutableState.value.permissionNames.isNotEmpty()) scanDevices()
    }

    override fun playRecording(id: String) {
        scope.launch {
            try { audio.play(id) } catch (error: Exception) {
                logFailure("播放本地录音", error)
                showError(UserFacingErrors.message(error, "录音文件无法播放，请检查文件是否完整。"))
            }
        }
    }

    override fun pauseRecordingPlayback() {
        scope.launch { audio.pausePlayback() }
    }

    override fun resumeRecordingPlayback() {
        scope.launch { audio.resumePlayback() }
    }

    override fun stopRecordingPlayback() {
        scope.launch { audio.stopPlayback() }
    }

    override fun seekRecording(positionMs: Long) {
        scope.launch { audio.seekPlayback(positionMs) }
    }

    override fun exportRecording(id: String) {
        if (mutableState.value.isBusy) return
        val item = audio.recordings.value.firstOrNull { it.id == id } ?: return showError("找不到录音文件")
        if (!item.canPlay) return showError("录音尚未保存为可播放文件，暂时不能另存为")
        host?.requestWavExport?.invoke(id, item.fileName.substringBeforeLast('.').ifBlank { "recording" } + ".wav")
    }

    override fun deleteRecording(id: String) {
        if (mutableState.value.isBusy) return
        val item = mutableState.value.recordings.firstOrNull { it.id == id } ?: return showError("找不到录音文件")
        if (!item.canDelete) return showError("录音正在接收，请结束录音并等待保存后再删除。")
        deletedRecordingIds.add(id)
        mutableState.update { it.copy(isBusy = true, busyLabel = "正在删除录音…", error = null, notice = null) }
        scope.launch {
            var deletionCompleted = false
            try {
                if (!persistDeletedRecordings()) throw IOException("无法保存录音删除状态")
                withContext(NonCancellable) {
                    audio.delete(id)
                    deletionCompleted = true
                    recordingSessions.remove(id)
                    receiverStarted.remove(id)
                    recordingSessionPrefs.edit().remove(id).apply()
                    mutableState.update { it.copy(isBusy = false, busyLabel = null, notice = "录音已删除。") }
                }
            } catch (cancelled: CancellationException) {
                if (!deletionCompleted) {
                    deletedRecordingIds.remove(id)
                    withContext(NonCancellable) { persistDeletedRecordings() }
                }
                throw cancelled
            } catch (error: Exception) {
                if (!deletionCompleted) {
                    deletedRecordingIds.remove(id)
                    withContext(NonCancellable) { persistDeletedRecordings() }
                }
                logFailure("删除录音", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "录音删除失败，请稍后重试。")) }
            }
        }
    }

    private suspend fun persistDeletedRecordings(): Boolean {
        val snapshot = deletedRecordingIds.toSet()
        return withContext(Dispatchers.IO) {
            recordingSessionPrefs.edit().putStringSet(DELETED_RECORDINGS_KEY, snapshot).commit()
        }
    }

    fun exportRecordingTo(id: String, destination: Uri) {
        scope.launch {
            mutableState.update { it.copy(isBusy = true, busyLabel = "正在另存为 WAV…", error = null, notice = null) }
            try {
                audio.export(id, destination)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, notice = "WAV 已保存到所选位置。") }
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                logFailure("导出录音", error)
                mutableState.update { it.copy(isBusy = false, busyLabel = null, error = UserFacingErrors.message(error, "录音另存为失败，请检查保存位置。")) }
            }
        }
    }

    override fun dismissMessages() { mutableState.update { it.copy(error = null, notice = null) } }

    private fun applyDeviceState(deviceState: DeviceState) {
        when (deviceState) {
            DeviceState.Idle -> {
                statusJob?.cancel(); statusJob = null
                currentDevice = null
                volumePreviewing = false
                preparedResourceKey = null
                mutableState.update { it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, deviceName = null, candidates = emptyList(), isBusy = false, busyLabel = null, resourcesReady = false, resourcesFailed = false, ch15LiveLoaded = null) }
            }
            DeviceState.Scanning -> mutableState.update { it.copy(deviceStatus = DeviceUiStatus.SCANNING, isBusy = false, busyLabel = null) }
            is DeviceState.Candidates -> mutableState.update {
                it.copy(deviceStatus = DeviceUiStatus.DISCONNECTED, candidates = deviceState.items.map { candidate -> candidate.toUi() }, isBusy = false, busyLabel = null)
            }
            is DeviceState.PermissionRequired -> mutableState.update {
                it.copy(deviceStatus = DeviceUiStatus.PERMISSION, permissionNames = deviceState.permissionNames, isBusy = false, busyLabel = null)
            }
            is DeviceState.Connecting -> mutableState.update { it.copy(deviceStatus = DeviceUiStatus.CONNECTING, isBusy = true, busyLabel = "正在等待 Wi-Fi 连接…") }
            is DeviceState.Connected -> {
                applyConnected(deviceState.device.info)
                startStatusPolling()
            }
            is DeviceState.Lost -> {
                resourceJobGeneration++
                preparedResourceKey = null
                statusJob?.cancel(); statusJob = null
                pendingPermissionAction = null
                pendingPermissionNames = emptyList()
                currentDevice = null
                volumePreviewing = false
                Log.w(TAG, "设备network lost: ${deviceState.reason}")
                mutableState.update {
                    it.copy(deviceStatus = DeviceUiStatus.LOST, deviceName = null, isBusy = false, busyLabel = null,
                        resourcesReady = false, resourcesFailed = false,
                        error = UserFacingErrors.deviceFailure(deviceState.reason, "设备连接中断，请重新连接设备热点。"))
                }
            }
            is DeviceState.Failed -> {
                statusJob?.cancel(); statusJob = null
                pendingPermissionAction = null
                pendingPermissionNames = emptyList()
                currentDevice = null
                volumePreviewing = false
                Log.w(TAG, "设备connection failed: ${deviceState.message}")
                mutableState.update {
                    it.copy(deviceStatus = DeviceUiStatus.ERROR, deviceName = null, isBusy = false, busyLabel = null,
                        error = UserFacingErrors.deviceFailure(deviceState.message, "设备连接失败，请确认热点可用后重试。"))
                }
            }
        }
    }

    private fun applyConnected(info: DeviceInfo) {
        val newConnection = currentDevice == null || currentDevice?.deviceId != info.deviceId || currentDevice?.bootId != info.bootId
        val sessionChanged = activeDeviceId != null && (activeDeviceId != info.deviceId || activeBootId != info.bootId)
        if (newConnection) {
            resourceJobGeneration++
            receiverStarted.clear()
            clearPendingSoundControls()
            recordingSetupPending = info.capabilities.recording
        }
        currentDevice = info
        activeBootId = info.bootId
        activeDeviceId = info.deviceId
        api.resetSession(info.bootId, audioBatchSupported = info.capabilities.audioBatch)
        if (sessionChanged) musicId = null
        if (sessionChanged || newConnection) preparedResourceKey = null
        mutableState.update {
            it.copy(
                deviceStatus = DeviceUiStatus.CONNECTED,
                deviceName = "音乐设备 ${info.deviceId.filter(Char::isLetterOrDigit).takeLast(4).uppercase()}",
                candidates = (deviceRepository.state.value as? DeviceState.Candidates)?.items?.map { candidate -> candidate.toUi() } ?: it.candidates,
                volume = it.volume.coerceIn(0f, 100f),
                error = null,
                isBusy = false,
                busyLabel = null,
                capabilityError = if (!info.capabilities.volume || !info.capabilities.recording || !info.capabilities.midi) "设备功能信息不完整，部分操作不可用。" else null,
                midiSupported = info.capabilities.midi,
                volumeSupported = info.capabilities.volume,
                reverbSupported = info.capabilities.reverb,
                fmVoiceSupported = info.capabilities.fmVoice,
                resourcePrepareSupported = info.capabilities.resourcePrepare,
                resourcesReady = if (sessionChanged || newConnection) false else it.resourcesReady,
                resourcesFailed = if (sessionChanged) false else if (newConnection && it.track?.uploaded == true) true else it.resourcesFailed,
                fmVoices = if (sessionChanged || newConnection) emptyList() else it.fmVoices,
                recordingSupported = info.capabilities.recording,
                extendedMidiSupported = info.capabilities.extendedMidi,
                track = if (sessionChanged) it.track?.copy(uploaded = false) else it.track,
                playback = if (sessionChanged) PlaybackUiState.EMPTY else it.playback,
                positionMs = if (sessionChanged) 0L else it.positionMs,
                notice = if (sessionChanged) "连接的设备已变化，请重新发送曲目。" else it.notice
            )
        }
        if (newConnection) {
            if (info.capabilities.recording) scope.launch {
                try {
                    controlMutex.withLock {
                        if (currentDevice?.deviceId != info.deviceId || activeBootId != info.bootId) return@withLock
                        val response = api.control(PlaybackAction.RECORDING, musicId.orEmpty(), enabled = recordingPreference)
                        recordingSetupPending = false
                        applyControlResponse(response)
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    if (currentDevice?.deviceId == info.deviceId && activeBootId == info.bootId) {
                        recordingSetupPending = false
                        logFailure("同步默认录制设置", error)
                        showError(UserFacingErrors.message(error, "默认录制设置同步失败，播放前将重试。"))
                    }
                }
            }
            scope.launch {
                val incomplete = runCatching { audio.refreshList() }.getOrDefault(emptyList())
                    .filter { !it.locallyFinalized && recordingSessionFor(it.id) == RecordingSession(info.deviceId, info.bootId) }
                incomplete.forEach { item -> startRecordingReceiver(item.id) }
            }
        }
    }

    private fun startStatusPolling() {
        if (statusJob?.isActive == true) return
        statusJob = scope.launch {
            var failures = 0
            while (isActive && mutableState.value.deviceStatus == DeviceUiStatus.CONNECTED) {
                try {
                    controlMutex.withLock {
                        val revision = volumeRevision
                        applyPlaybackStatus(api.status(), revision)
                    }
                    failures = 0
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (error: Exception) {
                    if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                        handleSessionChange("设备已重启，请重新连接并发送曲目")
                        return@launch
                    }
                    failures++
                    if (failures >= STATUS_FAILURES_BEFORE_NOTICE) {
                        logFailure("读取设备状态", error)
                        mutableState.update { it.copy(error = UserFacingErrors.message(error, "无法读取设备状态，请检查热点连接。")) }
                        failures = 0
                    }
                }
                delay(STATUS_POLL_INTERVAL_MS)
            }
        }
    }

    private suspend fun volumeWorker() {
        for (first in volumeRequests) {
            var request = first
            if (!request.isFinal) {
                val deadline = SystemClock.elapsedRealtime() + VOLUME_INTERVAL_MS
                while (!request.isFinal) {
                    val remaining = deadline - SystemClock.elapsedRealtime()
                    if (remaining <= 0L) break
                    val next = withTimeoutOrNull(remaining) { volumeRequests.receive() } ?: break
                    request = next
                }
            }
            if (volumeCommandsPaused || request.epoch != volumeEpoch) {
                if (request.isFinal && request.revision == volumeRevision) volumePreviewing = false
                continue
            }
            val device = currentDevice
            if (device == null || !device.capabilities.volume) {
                if (request.isFinal) volumePreviewing = false
                showError(if (device == null) "请先连接设备" else "当前设备不支持音量控制")
                continue
            }
            volumeCommandInFlight = true
            try {
                val sent = controlMutex.withLock {
                    if (volumeCommandsPaused || request.epoch != volumeEpoch || request.revision != volumeRevision) false else {
                        api.control(
                            PlaybackAction.VOLUME,
                            musicId.orEmpty(),
                            volume = request.value,
                            muted = request.muted,
                        )
                        true
                    }
                }
                if (sent && request.epoch == volumeEpoch && request.revision == volumeRevision) {
                    mutableState.update { it.copy(error = null) }
                    if (request.isFinal) {
                        volumePreviewing = false
                        volumeRevision++
                    }
                } else if (request.isFinal && request.revision == volumeRevision) volumePreviewing = false
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (request.revision == volumeRevision) {
                    volumePreviewing = false
                    logFailure("设置设备音量", error)
                    showError(UserFacingErrors.message(error, "设备音量设置失败，请重试。"))
                }
            } finally {
                volumeCommandInFlight = false
            }
        }
    }

    private suspend fun reverbWorker() {
        for (first in reverbRequests) {
            var request = first
            if (!request.isFinal) {
                val deadline = SystemClock.elapsedRealtime() + VOLUME_INTERVAL_MS
                while (!request.isFinal) {
                    val remaining = deadline - SystemClock.elapsedRealtime()
                    if (remaining <= 0L) break
                    request = withTimeoutOrNull(remaining) { reverbRequests.receive() } ?: break
                }
            }
            if (volumeCommandsPaused || request.epoch != volumeEpoch || currentDevice?.capabilities?.reverb != true) {
                if (request.isFinal) reverbPreviewing = false
                continue
            }
            reverbCommandInFlight = true
            try {
                val sent = controlMutex.withLock {
                    if (volumeCommandsPaused || request.epoch != volumeEpoch || currentDevice?.capabilities?.reverb != true) false
                    else {
                        api.control(PlaybackAction.REVERB, reverb = request.value)
                        true
                    }
                }
                if (sent && request.epoch == volumeEpoch) mutableState.update { it.copy(reverb = request.value.toFloat(), error = null) }
                if (request.isFinal) reverbPreviewing = false
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                reverbPreviewing = false
                logFailure("设置设备混响", error)
                showError(UserFacingErrors.message(error, "混响设置失败，请重试。"))
            } finally {
                reverbCommandInFlight = false
            }
        }
    }

    private fun pausePendingVolume() {
        volumeCommandsPaused = true
        clearPendingSoundControls()
    }

    private fun clearPendingSoundControls() {
        volumeEpoch++
        volumeRevision++
        volumePreviewing = false
        while (volumeRequests.tryReceive().isSuccess) Unit
        reverbPreviewing = false
        while (reverbRequests.tryReceive().isSuccess) Unit
    }

    private suspend fun pollStatusOnce() {
        if (mutableState.value.deviceStatus != DeviceUiStatus.CONNECTED) return
        try {
            controlMutex.withLock {
                val revision = volumeRevision
                applyPlaybackStatus(api.status(), revision)
            }
        } catch (cancelled: CancellationException) {
            throw cancelled
        } catch (error: ProtocolException) {
            if (error.code == "DEVICE_REBOOTED") handleSessionChange("设备已重启，请重新连接并发送曲目")
        } catch (_: Exception) {
            // The regular status loop reports transient failures with its own retry policy.
        }
    }

    private fun applyPlaybackStatus(status: PlaybackStatus, statusVolumeRevision: Long = volumeRevision) {
        if (status.bootId.isNotBlank() && activeBootId != null && status.bootId != activeBootId) {
            handleSessionChange("设备已重启，请重新连接并发送曲目")
            return
        }
        val stateName = status.state.lowercase()
        val activeDevicePlayback = stateName in setOf("playing", "running", "paused")
        if (activeDevicePlayback && status.bootId.isNotBlank() && status.bootId == activeBootId && status.musicId.isNotBlank()) {
            val takingOver = musicId != status.musicId
            musicId = status.musicId
            if (mutableState.value.track == null || (takingOver && mutableState.value.track?.uploaded != true)) {
                currentMusic = null
                currentSource = null
                ch15Override = null
                mutableState.update {
                    it.copy(
                        ch15Selection = null, ch15ScoreTimbre = null,
                        track = TrackUi("设备上的曲目", status.durationUs.coerceAtLeast(0L) / 1_000L, 0, 0,
                            uploaded = true, requiresExtendedMidi = !status.seekSupported),
                        notice = "已接管设备当前曲目，重置后可重新选择 MIDI。"
                    )
                }
            }
        }
        val playback = when (status.state.lowercase()) {
            "ready", "idle" -> if (musicId != null) PlaybackUiState.READY else PlaybackUiState.EMPTY
            "playing", "running" -> PlaybackUiState.PLAYING
            "paused" -> PlaybackUiState.PAUSED
            "complete", "completed", "finished" -> PlaybackUiState.COMPLETED
            "stopped", "reset" -> PlaybackUiState.STOPPED
            "error", "failed", "incomplete" -> PlaybackUiState.ERROR
            else -> mutableState.value.playback
        }
        val newError = statusErrorGate.observe(status.bootId, status.musicId, status.recordingId, status.error)
        newError?.let { Log.w(TAG, "设备playback status error code: $it") }
        mutableState.update {
            it.copy(
                playback = playback,
                positionMs = status.positionUs.coerceAtLeast(0L) / 1_000L,
                recordingEnabled = if (recordingSetupPending) recordingPreference else status.recordEnabled,
                recordingStatus = recordingStatus(status),
                volume = if (volumePreviewing || volumeCommandInFlight || statusVolumeRevision != volumeRevision) it.volume else status.volume.coerceIn(0, 100).toFloat(),
                muted = if (volumePreviewing || volumeCommandInFlight || statusVolumeRevision != volumeRevision) it.muted else status.muted,
                reverb = if (reverbPreviewing || reverbCommandInFlight) it.reverb else status.reverb.coerceIn(0, 100).toFloat(),
                fmVoices = status.fmVoices,
                canSeekBackward = !status.recordEnabled && status.seekBackwardAllowed,
                seekSupported = status.seekSupported && it.track?.requiresExtendedMidi != true,
                error = newError?.let(UserFacingErrors::statusError) ?: it.error
            )
        }
        if (status.recordingId.isNotBlank() && status.recordingId !in deletedRecordingIds) {
            currentDevice?.let { device ->
                if (status.recordingId !in recordingSessions) {
                    val session = RecordingSession(device.deviceId, device.bootId)
                    recordingSessions[status.recordingId] = session
                    recordingSessionPrefs.edit().putString(
                        status.recordingId,
                        org.json.JSONObject().put("device_id", session.deviceId).put("boot_id", session.bootId).toString()
                    ).apply()
                }
            }
            val local = audio.recordings.value.firstOrNull { it.id == status.recordingId }
            if (local?.locallyFinalized == true) {
                receiverStarted.add(status.recordingId)
                return
            }
            startRecordingReceiver(status.recordingId)
        }
    }

    private fun startRecordingReceiver(id: String) {
        if (id in deletedRecordingIds) return
        val local = audio.recordings.value.firstOrNull { it.id == id }
        if (local?.locallyFinalized == true) {
            receiverStarted.add(id)
            return
        }
        if (!receiverStarted.add(id)) return
        try {
            AudioReceiveForegroundService.start(context, audio, id)
        } catch (error: Exception) {
            receiverStarted.remove(id)
            logFailure("启动录音接收", error)
            showError(UserFacingErrors.message(error, "无法启动录音接收服务，请检查系统后台运行权限。"))
        }
    }

    private fun recordingSessionFor(id: String): RecordingSession? = recordingSessions[id] ?: runCatching {
        val value = recordingSessionPrefs.getString(id, null) ?: return null
        val json = org.json.JSONObject(value)
        RecordingSession(json.getString("device_id"), json.getString("boot_id"))
    }.getOrNull()

    private fun handleSessionChange(message: String) {
        resourceJobGeneration++
        statusJob?.cancel()
        statusJob = null
        musicId = null
        preparedResourceKey = null
        currentDevice = null
        receiverStarted.clear()
        volumePreviewing = false
        mutableState.update {
            it.copy(
                deviceStatus = DeviceUiStatus.LOST,
                deviceName = null,
                ch15LiveLoaded = null,
                track = it.track?.copy(uploaded = false),
                playback = PlaybackUiState.EMPTY,
                positionMs = 0L,
                recordingEnabled = false,
                canSeekBackward = false,
                resourcesReady = false,
                resourcesFailed = false,
                isBusy = false,
                busyLabel = null,
                error = message,
                notice = "请重新连接设备后重新发送曲目。"
            )
        }
        scope.launch { runCatching { deviceRepository.disconnect() } }
    }

    private fun recordingStatus(status: PlaybackStatus): String {
        if (status.recordEnabled) {
            if (status.state.equals("paused", ignoreCase = true)) {
                return if (status.pendingAudioBytes > 0L) "曲目已暂停 · 正在接收缓存音频" else "曲目已暂停 · 继续后接到同一文件"
            }
            if (status.captureActive) {
                val device = currentDevice
                val bytesPerSecond = (device?.sampleRate ?: 44100).toLong() *
                    (device?.channels ?: 2) * (device?.sampleBits ?: 16) / 8L
                if (bytesPerSecond > 0L && status.pendingAudioBytes >= bytesPerSecond) {
                    return "录制中 · 待回传 %.1f 秒".format(status.pendingAudioBytes.toDouble() / bytesPerSecond)
                }
                return "录制中 · 音频正在保存到手机"
            }
            if (status.state.equals("playing", ignoreCase = true) || status.state.equals("running", ignoreCase = true)) {
                return "采集已停止 · 请查看录音结果"
            }
            return "录音已开启，等待播放"
        }
        val recordingId = status.recordingId
        if (recordingId.isBlank()) return "未录制"
        if (recordingId in deletedRecordingIds) return "上一段录音已删除"
        val local = audio.recordings.value.firstOrNull { it.id == recordingId }
        return when {
            local?.state == LocalRecordingState.COMPLETE -> "上一段录音已保存"
            local?.state == LocalRecordingState.INCOMPLETE -> "上一段录音不完整"
            status.pendingAudioBytes > 0L -> "正在接收剩余音频"
            else -> "录音已结束，等待文件校验"
        }
    }

    private fun applyControlResponse(response: org.json.JSONObject) {
        (response.optJSONObject("status") ?: response.takeIf { it.has("recording_id") })?.let { statusJson ->
            runCatching { PlaybackStatus.parse(statusJson) }.getOrNull()?.let(::applyPlaybackStatus)
        }
    }

    private fun applyLocalPlaybackState(local: LocalPlaybackState) {
        when (local) {
            LocalPlaybackState.Idle -> {
                mutableState.update { it.copy(localPositionMs = 0, localDurationMs = 0, recordings = it.recordings.map { item -> item.copy(isPlaying = false, isPaused = false) }) }
            }
            is LocalPlaybackState.Preparing -> mutableState.update { it.copy(recordings = it.recordings.map { item -> item.copy(isPlaying = item.id == local.recordingId, isPaused = false) }) }
            is LocalPlaybackState.Playing -> {
                mutableState.update { it.copy(localPositionMs = local.positionMs, localDurationMs = local.durationMs, recordings = it.recordings.map { item -> item.copy(isPlaying = item.id == local.recordingId, isPaused = false) }) }
            }
            is LocalPlaybackState.Paused -> {
                mutableState.update { it.copy(localPositionMs = local.positionMs, localDurationMs = local.durationMs, recordings = it.recordings.map { item -> item.copy(isPlaying = item.id == local.recordingId, isPaused = item.id == local.recordingId) }) }
            }
            is LocalPlaybackState.Failed -> {
                Log.e(TAG, "Local recording playback failed: ${local.message}")
                showError("录音文件无法播放，请检查文件是否完整。")
            }
        }
    }

    private fun runControl(
        action: PlaybackAction,
        id: String,
        enabled: Boolean? = null,
        busyLabel: String,
    ) {
        if (mutableState.value.isBusy) return
        if (action in setOf(PlaybackAction.PLAY, PlaybackAction.RESUME) && !resourcesReadyForCurrentMusic()) {
            showError("请先完成音色准备")
            return
        }
        pausePendingVolume()
        mutableState.update { it.copy(isBusy = true, busyLabel = busyLabel, error = null, notice = null) }
        scope.launch {
            try {
                controlMutex.withLock {
                    if (action == PlaybackAction.PLAY || action == PlaybackAction.RESUME) {
                        if (currentDevice?.capabilities?.recording == true) {
                            api.control(PlaybackAction.RECORDING, id, enabled = recordingPreference)
                            recordingSetupPending = false
                        }
                        val latest = mutableState.value
                        api.control(
                            PlaybackAction.VOLUME,
                            id,
                            volume = latest.volume.toInt().coerceIn(0, 100),
                            muted = latest.muted,
                        )
                        // The device owns the reverb state and restores it after MIDI resets.
                        // Do not replay the UI default here: a connected device may be at 0.
                    }
                    val response = api.control(action, id, enabled = enabled)
                    if (action == PlaybackAction.RECORDING && enabled != null) {
                        recordingPreference = enabled
                        recordingSessionPrefs.edit().putBoolean("recording_enabled_preference", enabled).apply()
                    }
                    applyControlResponse(response)
                }
                mutableState.update { it.copy(isBusy = false, busyLabel = null) }
                pollStatusOnce()
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (error: Exception) {
                if (error is ProtocolException && error.code == "DEVICE_REBOOTED") {
                    handleSessionChange("设备已重启，请重新连接并发送曲目")
                    return@launch
                }
                logFailure("控制设备", error)
                val playbackStartFailed = action == PlaybackAction.PLAY || action == PlaybackAction.RESUME
                if (playbackStartFailed) preparedResourceKey = null
                mutableState.update { it.copy(
                    isBusy = false,
                    busyLabel = null,
                    resourcesReady = if (playbackStartFailed) false else it.resourcesReady,
                    resourcesFailed = if (playbackStartFailed) true else it.resourcesFailed,
                    // Before play/resume the ESP checks the 138K still holds this song's timbres.
                    error = if (playbackStartFailed && error is ProtocolException && error.code == "CONTROL_REJECTED")
                        "设备上的音色与曲目不一致，播放未开始；请点“重试准备音色”后再播放。"
                    else UserFacingErrors.message(error, "控制请求失败，请重试。"),
                ) }
            } finally {
                volumeCommandsPaused = false
            }
        }
    }

    private fun requestPermissionFor(names: List<String>, operation: String, retry: () -> Unit) {
        pendingPermissionAction = retry
        pendingPermissionNames = names
        mutableState.update {
            it.copy(
                deviceStatus = DeviceUiStatus.PERMISSION,
                permissionNames = names,
                isBusy = false,
                busyLabel = null,
                error = null,
                notice = "${operation}需要附近 Wi-Fi 权限，正在请求系统授权。"
            )
        }
        try {
            host?.requestPermissions?.invoke(names)
                ?: mutableState.update { it.copy(error = "无法打开系统授权窗口，请在应用权限设置中允许附近 Wi-Fi。") }
        } catch (error: Exception) {
            logFailure("请求连接权限", error)
            mutableState.update { it.copy(error = "无法打开系统授权窗口，请在应用权限设置中允许附近 Wi-Fi。") }
        }
    }

    private fun failConnection(rawReason: String) {
        Log.w(TAG, "设备connection failed: $rawReason")
        statusJob?.cancel(); statusJob = null
        pendingPermissionAction = null
        pendingPermissionNames = emptyList()
        currentDevice = null
        volumePreviewing = false
        mutableState.update {
            it.copy(
                deviceStatus = DeviceUiStatus.ERROR,
                deviceName = null,
                isBusy = false,
                busyLabel = null,
                error = UserFacingErrors.deviceFailure(rawReason, "设备连接失败，请确认热点可用后重试。")
            )
        }
    }

    private fun finishCancelledConnection() {
        statusJob?.cancel(); statusJob = null
        currentDevice = null
        volumePreviewing = false
        mutableState.update {
            it.copy(
                deviceStatus = DeviceUiStatus.DISCONNECTED,
                deviceName = null,
                isBusy = false,
                busyLabel = null,
                error = null,
                notice = "已取消连接，可重新寻找设备。"
            )
        }
    }

    private fun clearBusy() {
        mutableState.update { it.copy(isBusy = false, busyLabel = null) }
    }

    private fun logFailure(operation: String, error: Throwable) {
        Log.e(TAG, "$operation failed", error)
    }

    private fun showError(message: String) { mutableState.update { it.copy(error = message, isBusy = false, busyLabel = null) } }

    private fun queryDisplayName(uri: Uri): String? = runCatching {
        context.contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { cursor ->
            if (cursor.moveToFirst()) cursor.getString(0) else null
        }
    }.getOrNull()

    private fun readBoundedMidi(input: InputStream): ByteArray {
        val output = ByteArrayOutputStream()
        val buffer = ByteArray(16 * 1024)
        while (true) {
            val count = input.read(buffer)
            if (count < 0) break
            if (output.size() + count > SmfParser.MAX_INPUT_BYTES) throw MidiParseException("MIDI 文件超过 10 MiB 限制")
            output.write(buffer, 0, count)
        }
        return output.toByteArray()
    }

    private fun DeviceCandidate.toUi() = DeviceUi(id, "音乐设备 ${id.filter(Char::isLetterOrDigit).takeLast(4).uppercase()}", ssid, rssiDbm)

    private fun List<RecordingItem>.toUi(): List<RecordingUi> = map { item ->
        val durationMs = item.durationUs?.div(1_000L) ?: 0L
        val status = when (item.state) {
            LocalRecordingState.RECEIVING -> if (audio.isReceiving(item.id)) "接收中 · ${item.bytes} 字节" else "接收已中断 · ${item.bytes} 字节"
            LocalRecordingState.PAUSED -> "接收暂停 · ${item.bytes} 字节"
            LocalRecordingState.COMPLETE -> "${formatDuration(durationMs)} · ${(item.bytes / 1024)} KiB"
            LocalRecordingState.INCOMPLETE -> if (item.errorCode == "RECORDING_LIMIT_REACHED") {
                if (item.stopConfirmed == true) "已达 100 MiB 上限 · 已停止录制 · 已保存部分可播放"
                else "已达 100 MiB 上限 · 设备停止未确认，请关闭录音 · 已保存部分可播放"
            } else if (item.canPlay) {
                val reason = when (item.errorCode) {
                    "BUFFER_OVERFLOW" -> "音频回传积压，录制提前停止"
                    "I2S_DMA_OVERFLOW" -> "音频采集溢出，录制提前停止"
                    "I2S_READ_ERROR" -> "音频采集读取失败"
                    else -> "录音不完整"
                }
                "${formatDuration(durationMs)} · $reason · 已保存部分可播放"
            } else item.error?.let { raw ->
                Log.w(TAG, "Incomplete recording ${item.id}: $raw")
                UserFacingErrors.statusError(raw.substringBefore(':').trim())
            } ?: "录音文件不完整 · ${item.bytes} 字节"
        }
        val localPlayback = audio.playbackState.value
        val playingId = when (localPlayback) {
            is LocalPlaybackState.Preparing -> localPlayback.recordingId
            is LocalPlaybackState.Playing -> localPlayback.recordingId
            is LocalPlaybackState.Paused -> localPlayback.recordingId
            else -> null
        }
        RecordingUi(
            item.id, item.fileName, status, item.state == LocalRecordingState.COMPLETE, durationMs,
            isPlaying = item.id == playingId,
            isPaused = item.id == playingId && localPlayback is LocalPlaybackState.Paused,
            statusKind = when (item.state) {
                LocalRecordingState.COMPLETE -> RecordingUiStatus.COMPLETE
                LocalRecordingState.RECEIVING -> if (audio.isReceiving(item.id)) RecordingUiStatus.IN_PROGRESS else RecordingUiStatus.INCOMPLETE
                LocalRecordingState.PAUSED, LocalRecordingState.INCOMPLETE -> RecordingUiStatus.INCOMPLETE
            },
            canDelete = !audio.isReceiving(item.id),
            canPlay = item.canPlay && !audio.isReceiving(item.id),
        )
    }

    private fun formatDuration(milliseconds: Long): String = "%02d:%02d".format(milliseconds / 60_000, milliseconds / 1_000 % 60)

    private data class HostCallbacks(
        val owner: Any,
        val requestMidiPicker: () -> Unit,
        val requestPermissions: (List<String>) -> Unit,
        val requestWavExport: (recordingId: String, fileName: String) -> Unit,
    )

    private data class VolumeRequest(val value: Int, val muted: Boolean, val isFinal: Boolean, val epoch: Long, val revision: Long)
    private data class ReverbRequest(val value: Int, val isFinal: Boolean, val epoch: Long)
    private data class RecordingSession(val deviceId: String, val bootId: String)
    private data class PendingMidiImport(val name: String, val bytes: ByteArray)
    private class MidiSource(val name: String, val bytes: ByteArray, val sequenceIndex: Int)
    private data class ConvertedMidi(val parsed: ParsedSmf, val plan: SampleResourcePlan)

    companion object {
        private const val TAG = "FpgaController"
        private const val DELETED_RECORDINGS_KEY = "__deleted_recordings"
        private const val CH15_DEFAULT_KEY = "ch15_default_resource"
        private const val ROUTING_MODE_KEY = "routing_mode"
        /** resources_music_id the ESP reports for a live CH15 keyboard timbre. */
        private const val LIVE_CH15_ID = "live-ch15"
        private const val LIVE_CH15_POLL_MS = 500L
        private const val STATUS_POLL_INTERVAL_MS = 500L
        private const val STATUS_FAILURES_BEFORE_NOTICE = 3
        private const val VOLUME_INTERVAL_MS = 60L
        private const val SEEK_DEBOUNCE_MS = 120L
        private const val RESOURCE_PREPARATION_TIMEOUT_MS = 610_000L
    }
}
