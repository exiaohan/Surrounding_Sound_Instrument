package com.example.fpgacontroller.ui.theme

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.ui.unit.dp

private val DarkColorScheme = darkColorScheme(
    primary = Amber,
    onPrimary = OnAmber,
    primaryContainer = AmberDeep,
    onPrimaryContainer = Amber,
    secondary = Teal,
    onSecondary = OnTeal,
    secondaryContainer = TealDeep,
    onSecondaryContainer = Teal,
    tertiary = Teal,
    onTertiary = OnTeal,
    background = NightBackground,
    onBackground = NightInk,
    surface = NightSurface,
    onSurface = NightInk,
    surfaceVariant = NightSurfaceHigh,
    onSurfaceVariant = NightMutedInk,
    surfaceContainerLowest = NightBackground,
    surfaceContainerLow = NightSurface,
    surfaceContainer = NightSurface,
    surfaceContainerHigh = NightSurfaceHigh,
    surfaceContainerHighest = NightSurfaceHighest,
    outline = NightOutlineStrong,
    outlineVariant = NightOutline,
    error = Coral,
    onError = OnAmber,
    errorContainer = CoralDeep,
    onErrorContainer = Coral,
)

private val LightColorScheme = lightColorScheme(
    primary = AmberInk,
    onPrimary = DaySurface,
    primaryContainer = AmberSoft,
    onPrimaryContainer = OnAmber,
    secondary = TealInk,
    onSecondary = DaySurface,
    secondaryContainer = TealSoft,
    onSecondaryContainer = OnTeal,
    tertiary = TealInk,
    onTertiary = DaySurface,
    background = DayBackground,
    onBackground = DayInk,
    surface = DaySurface,
    onSurface = DayInk,
    surfaceVariant = DaySurfaceHigh,
    onSurfaceVariant = DayMutedInk,
    surfaceContainerLowest = DaySurface,
    surfaceContainerLow = DaySurface,
    surfaceContainer = DaySurface,
    surfaceContainerHigh = DaySurfaceHigh,
    surfaceContainerHighest = DaySurfaceHighest,
    outline = DayOutlineStrong,
    outlineVariant = DayOutline,
    error = Crimson,
    onError = DaySurface,
    errorContainer = CrimsonSoft,
    onErrorContainer = Crimson,
)

private val AppShapes = Shapes(
    extraSmall = RoundedCornerShape(8.dp),
    small = RoundedCornerShape(12.dp),
    medium = RoundedCornerShape(16.dp),
    large = RoundedCornerShape(24.dp),
    extraLarge = RoundedCornerShape(32.dp),
)

@Composable
fun FPGAControllerTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit
) {
    MaterialTheme(
        colorScheme = if (darkTheme) DarkColorScheme else LightColorScheme,
        typography = Typography,
        shapes = AppShapes,
        content = content
    )
}
