package com.example.fpgacontroller.ui

import androidx.compose.foundation.Canvas
import androidx.compose.foundation.layout.size
import androidx.compose.material3.LocalContentColor
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.StrokeJoin
import androidx.compose.ui.graphics.drawscope.DrawScope
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/** Line icons drawn in code; the offline build has no icon library. */
internal enum class GlyphKind {
    MUSIC, MIXER, RECORDINGS, PLAY, PAUSE, RESET, UPLOAD, FOLDER,
    SPEAKER, MUTED, REVERB, RECORD, DELETE, EXPORT, CHEVRON,
}

/** Decorative glyph; the surrounding control supplies the accessible description. */
@Composable
internal fun Glyph(
    kind: GlyphKind,
    modifier: Modifier = Modifier,
    tint: Color = LocalContentColor.current,
    size: Dp = 24.dp,
) {
    Canvas(modifier.size(size).clearAndSetSemantics { }) { drawGlyph(kind, tint) }
}

private fun DrawScope.drawGlyph(kind: GlyphKind, tint: Color) {
    val width = (1.8.dp.toPx() * size.minDimension / 24.dp.toPx()).coerceAtLeast(1.2.dp.toPx())
    val stroke = Stroke(width, cap = StrokeCap.Round, join = StrokeJoin.Round)
    fun p(x: Float, y: Float) = Offset(size.width * x, size.height * y)
    fun sz(w: Float, h: Float) = Size(size.width * w, size.height * h)
    fun line(a: Offset, b: Offset) = drawLine(tint, a, b, width, StrokeCap.Round)
    fun shape(points: List<Offset>, close: Boolean = false, fill: Boolean = false) {
        val path = Path().apply {
            moveTo(points[0].x, points[0].y)
            points.drop(1).forEach { lineTo(it.x, it.y) }
            if (close) close()
        }
        if (fill) drawPath(path, tint) else drawPath(path, tint, style = stroke)
    }
    fun arc(start: Float, sweep: Float, topLeft: Offset, box: Size) =
        drawArc(tint, start, sweep, false, topLeft = topLeft, size = box, style = stroke)
    fun speakerBody() = shape(listOf(p(.14f, .40f), p(.30f, .40f), p(.50f, .22f), p(.50f, .78f), p(.30f, .60f), p(.14f, .60f)), close = true)

    when (kind) {
        GlyphKind.MUSIC -> {
            line(p(.40f, .69f), p(.40f, .20f)); line(p(.40f, .20f), p(.78f, .31f)); line(p(.78f, .31f), p(.78f, .55f))
            drawOval(tint, topLeft = p(.19f, .66f), size = sz(.40f, .21f), style = stroke)
            drawOval(tint, topLeft = p(.57f, .54f), size = sz(.40f, .21f), style = stroke)
        }
        GlyphKind.MIXER -> listOf(.25f to .62f, .50f to .34f, .75f to .52f).forEach { (x, knob) ->
            line(p(x, .16f), p(x, .84f))
            drawCircle(tint, radius = width * 1.9f, center = p(x, knob))
        }
        GlyphKind.RECORDINGS -> {
            drawRoundRect(tint, topLeft = p(.18f, .12f), size = sz(.64f, .76f),
                cornerRadius = androidx.compose.ui.geometry.CornerRadius(3.dp.toPx()), style = stroke)
            listOf(.38f, .53f, .68f).forEach { y -> line(p(.32f, y), p(.68f, y)) }
        }
        GlyphKind.PLAY -> shape(listOf(p(.30f, .18f), p(.82f, .50f), p(.30f, .82f)), close = true, fill = true)
        GlyphKind.PAUSE -> listOf(.26f, .58f).forEach { x ->
            drawRoundRect(tint, topLeft = p(x, .18f), size = sz(.16f, .64f),
                cornerRadius = androidx.compose.ui.geometry.CornerRadius(2.dp.toPx()))
        }
        GlyphKind.RESET -> {
            arc(-40f, 290f, p(.20f, .20f), sz(.60f, .60f))
            shape(listOf(p(.80f, .14f), p(.77f, .36f), p(.56f, .30f)))
        }
        GlyphKind.UPLOAD -> {
            line(p(.50f, .70f), p(.50f, .16f)); line(p(.50f, .16f), p(.30f, .36f)); line(p(.50f, .16f), p(.70f, .36f))
            line(p(.20f, .84f), p(.80f, .84f))
        }
        GlyphKind.EXPORT -> {
            shape(listOf(p(.18f, .56f), p(.18f, .84f), p(.82f, .84f), p(.82f, .56f)))
            line(p(.50f, .14f), p(.50f, .62f)); line(p(.50f, .62f), p(.32f, .44f)); line(p(.50f, .62f), p(.68f, .44f))
        }
        GlyphKind.FOLDER -> shape(listOf(p(.12f, .26f), p(.40f, .26f), p(.48f, .36f), p(.88f, .36f), p(.88f, .80f), p(.12f, .80f)), close = true)
        GlyphKind.SPEAKER -> {
            speakerBody()
            arc(-45f, 90f, p(.42f, .32f), sz(.26f, .36f))
            arc(-50f, 100f, p(.40f, .16f), sz(.46f, .68f))
        }
        GlyphKind.MUTED -> {
            speakerBody()
            line(p(.62f, .38f), p(.86f, .62f)); line(p(.86f, .38f), p(.62f, .62f))
        }
        GlyphKind.REVERB -> {
            drawCircle(tint, radius = width * 1.6f, center = p(.26f, .50f))
            listOf(.22f, .40f, .58f).forEach { r -> arc(-50f, 100f, p(.26f - r, .50f - r), sz(2 * r, 2 * r)) }
        }
        GlyphKind.RECORD -> {
            drawCircle(tint, radius = size.minDimension * .38f, center = p(.5f, .5f), style = stroke)
            drawCircle(tint, radius = size.minDimension * .18f, center = p(.5f, .5f))
        }
        GlyphKind.DELETE -> {
            line(p(.18f, .26f), p(.82f, .26f))
            shape(listOf(p(.40f, .26f), p(.42f, .15f), p(.58f, .15f), p(.60f, .26f)))
            shape(listOf(p(.27f, .26f), p(.32f, .85f), p(.68f, .85f), p(.73f, .26f)))
            line(p(.44f, .42f), p(.44f, .70f)); line(p(.56f, .42f), p(.56f, .70f))
        }
        GlyphKind.CHEVRON -> shape(listOf(p(.38f, .22f), p(.66f, .50f), p(.38f, .78f)))
    }
}
