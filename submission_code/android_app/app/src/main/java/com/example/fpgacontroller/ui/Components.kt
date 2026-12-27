package com.example.fpgacontroller.ui

import android.provider.Settings
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.example.fpgacontroller.ui.theme.RecordingCompleteBackground
import com.example.fpgacontroller.ui.theme.RecordingCompleteText
import com.example.fpgacontroller.ui.theme.RecordingIncompleteBackground
import com.example.fpgacontroller.ui.theme.RecordingIncompleteText
import com.example.fpgacontroller.ui.theme.RecordingInProgressBackground
import com.example.fpgacontroller.ui.theme.RecordingInProgressText

internal enum class PillTone { NEUTRAL, ACCENT, POSITIVE, WARNING }

internal val AppUiState.connected: Boolean get() = deviceStatus == DeviceUiStatus.CONNECTED
internal val AppUiState.playbackLocked: Boolean
    get() = playback == PlaybackUiState.PLAYING || playback == PlaybackUiState.PAUSED

internal fun AppUiState.canTogglePlayback(): Boolean =
    connected && midiSupported && !isBusy && playback != PlaybackUiState.ERROR && (resourcesReady || playbackLocked)

/** Centered, width-limited, scrolling page body shared by the Music and Mixer tabs. */
@Composable
internal fun PageColumn(content: @Composable ColumnScope.() -> Unit) {
    BoxWithConstraints(Modifier.fillMaxSize()) {
        val gutter = pageGutter(maxWidth)
        Column(
            modifier = Modifier.align(Alignment.TopCenter).widthIn(max = 760.dp).fillMaxSize()
                .verticalScroll(rememberScrollState()).padding(horizontal = gutter).padding(top = 4.dp, bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp),
            content = content,
        )
    }
}

internal fun pageGutter(width: Dp): Dp = if (width >= 600.dp) 32.dp else 16.dp

@Composable
internal fun SurfaceCard(
    modifier: Modifier = Modifier,
    container: Color = MaterialTheme.colorScheme.surfaceContainer,
    content: @Composable ColumnScope.() -> Unit,
) {
    Surface(
        modifier = modifier.fillMaxWidth(),
        shape = MaterialTheme.shapes.large,
        color = container,
        border = BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant),
    ) {
        Column(Modifier.padding(18.dp), content = content)
    }
}

/** Small uppercase-style section caption above a card's main content. */
@Composable
internal fun SectionLabel(text: String, modifier: Modifier = Modifier) {
    Text(text, modifier = modifier, style = MaterialTheme.typography.labelMedium, color = MaterialTheme.colorScheme.onSurfaceVariant)
}

/** Rounded tinted square holding a glyph, used as the leading badge of rows and cards. */
@Composable
internal fun GlyphBadge(kind: GlyphKind, tint: Color = MaterialTheme.colorScheme.primary, size: Dp = 40.dp) {
    Box(
        Modifier.size(size).background(tint.copy(alpha = .14f), RoundedCornerShape(12.dp)),
        contentAlignment = Alignment.Center,
    ) { Glyph(kind, tint = tint, size = size * .55f) }
}

@Composable
internal fun RoundIconButton(
    glyph: GlyphKind,
    description: String,
    onClick: () -> Unit,
    enabled: Boolean = true,
    size: Dp = 56.dp,
    filled: Boolean = true,
) {
    val colors = MaterialTheme.colorScheme
    val container = when {
        !filled -> Color.Transparent
        enabled -> colors.primary
        else -> colors.onSurface.copy(alpha = .12f)
    }
    val content = when {
        !enabled -> colors.onSurface.copy(alpha = .38f)
        filled -> colors.onPrimary
        else -> colors.onSurface
    }
    Surface(
        onClick = onClick,
        enabled = enabled,
        shape = CircleShape,
        color = container,
        contentColor = content,
        border = if (filled) null else BorderStroke(1.dp, if (enabled) colors.outline else colors.outlineVariant),
        modifier = Modifier.size(size).semantics { contentDescription = description; role = Role.Button },
    ) {
        Box(contentAlignment = Alignment.Center) { Glyph(glyph, size = size * .42f) }
    }
}

@Composable
internal fun StatusPill(text: String, tone: PillTone = PillTone.NEUTRAL, status: RecordingUiStatus? = null) {
    val colors = MaterialTheme.colorScheme
    val (container, content) = status?.let(::recordingStatusColors) ?: when (tone) {
        PillTone.NEUTRAL -> colors.surfaceContainerHighest to colors.onSurfaceVariant
        PillTone.ACCENT -> colors.primaryContainer to colors.onPrimaryContainer
        PillTone.POSITIVE -> colors.secondaryContainer to colors.onSecondaryContainer
        PillTone.WARNING -> colors.errorContainer to colors.onErrorContainer
    }
    Text(
        text,
        color = content,
        style = MaterialTheme.typography.labelMedium,
        maxLines = 1,
        overflow = TextOverflow.Ellipsis,
        modifier = Modifier.blinkWhen(status == RecordingUiStatus.IN_PROGRESS)
            .background(container, CircleShape).padding(horizontal = 10.dp, vertical = 5.dp),
    )
}

/** Title/subtitle row with a trailing switch; the whole row keeps a 48 dp touch height. */
@Composable
internal fun SwitchRow(
    title: String,
    subtitle: String?,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
    enabled: Boolean,
    description: String,
    leading: (@Composable () -> Unit)? = null,
) {
    Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp)) {
        if (leading != null) {
            leading()
            Spacer(Modifier.width(12.dp))
        }
        Column(Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.titleMedium)
            if (subtitle != null) {
                Text(subtitle, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.onSurfaceVariant)
            }
        }
        Switch(checked = checked, onCheckedChange = onCheckedChange, enabled = enabled,
            modifier = Modifier.semantics { contentDescription = description })
    }
}

@Composable
internal fun RecordingToggleCard(state: AppUiState, actions: AppActions) {
    SurfaceCard {
        SwitchRow(
            title = "录制设备音频",
            subtitle = state.recordingStatus,
            checked = state.recordingEnabled,
            onCheckedChange = actions::setRecording,
            enabled = state.connected && state.recordingSupported && !state.isBusy,
            description = if (state.recordingEnabled) "停止录音" else "开始录音",
            leading = { GlyphBadge(GlyphKind.RECORD, tint = MaterialTheme.colorScheme.error) },
        )
    }
}

/**
 * Pulses the opacity while [active]. The animated value is read in the graphics layer,
 * so the pulse redraws without recomposing; it is disabled when system animations are off.
 */
@Composable
internal fun Modifier.blinkWhen(active: Boolean): Modifier {
    if (!active) return this
    val context = LocalContext.current
    val animationsEnabled = remember(context) {
        runCatching {
            Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) > 0f
        }.getOrDefault(true)
    }
    if (!animationsEnabled) return this
    val alpha = rememberInfiniteTransition(label = "blink").animateFloat(
        initialValue = .42f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(tween(900), RepeatMode.Reverse),
        label = "blink-alpha",
    )
    return graphicsLayer { this.alpha = alpha.value }
}

internal fun recordingStatusColors(status: RecordingUiStatus): Pair<Color, Color> = when (status) {
    RecordingUiStatus.INCOMPLETE -> RecordingIncompleteBackground to RecordingIncompleteText
    RecordingUiStatus.COMPLETE -> RecordingCompleteBackground to RecordingCompleteText
    RecordingUiStatus.IN_PROGRESS -> RecordingInProgressBackground to RecordingInProgressText
}

internal fun safeUiMessage(message: String): String {
    val lower = message.lowercase()
    return when {
        "android.permission." in lower || "com.example." in lower || "not granted" in lower -> "连接请求未获系统授权，请检查 Wi-Fi 权限后重试。"
        message.length > 180 -> "操作暂时未完成，请检查设备连接后重试。"
        message.none { it in '一'..'鿿' } -> "操作暂时未完成，请检查设备连接后重试。"
        else -> message
    }
}

internal fun playbackLabel(value: PlaybackUiState): String = when (value) {
    PlaybackUiState.EMPTY -> "未选择曲目"
    PlaybackUiState.READY -> "已上传 · 可以播放"
    PlaybackUiState.PLAYING -> "正在播放"
    PlaybackUiState.PAUSED -> "已暂停"
    PlaybackUiState.COMPLETED -> "播放完成"
    PlaybackUiState.STOPPED -> "已重置"
    PlaybackUiState.ERROR -> "播放状态异常"
}

internal fun friendlyDeviceName(id: String): String = "音乐设备 ${id.filter(Char::isLetterOrDigit).takeLast(4).uppercase()}"

internal fun formatTime(milliseconds: Long): String {
    val seconds = (milliseconds.coerceAtLeast(0) / 1000)
    return "%02d:%02d".format(seconds / 60, seconds % 60)
}

internal fun Modifier.heightInMin48(): Modifier = this.heightIn(min = 48.dp)
