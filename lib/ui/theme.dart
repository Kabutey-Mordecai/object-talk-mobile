import 'package:flutter/material.dart';

import '../ai/persona.dart';

/// Warm charcoal + bone Material 3 dark palette.
abstract final class Palette {
  static const ink = Color(0xFF14110F);
  static const surfaceContainer = Color(0xFF1C1815);
  static const inkRaised = Color(0xFF221D19);
  static const surfaceHigh = Color(0xFF2A2420);
  static const inkLine = Color(0xFF332C27);
  static const bone = Color(0xFFF2EDE6);
  static const muted = Color(0xFFA79F95);
  static const warn = Color(0xFFE2B56B);
  static const live = Color(0xFF56C271);

  static Color accent(ObjectCategory c) => Color(categoryColors[c]!);
}

/// The objects speak in Gambarino; people (and chrome) use the system face.
const voiceFont = 'Gambarino';

ThemeData buildTheme() {
  const colorScheme = ColorScheme.dark(
    surface: Palette.ink,
    surfaceContainerLowest: Palette.ink,
    surfaceContainerLow: Palette.surfaceContainer,
    surfaceContainer: Palette.inkRaised,
    surfaceContainerHigh: Palette.surfaceHigh,
    surfaceContainerHighest: Palette.inkLine,
    primary: Palette.bone,
    onPrimary: Palette.ink,
    secondary: Palette.muted,
    onSecondary: Palette.ink,
    outline: Palette.inkLine,
    outlineVariant: Palette.inkLine,
    error: Palette.warn,
    onError: Palette.ink,
  );
  final base = ThemeData(
    brightness: Brightness.dark,
    useMaterial3: true,
    scaffoldBackgroundColor: Palette.ink,
    colorScheme: colorScheme,
  );
  return base.copyWith(
    textTheme: base.textTheme.apply(bodyColor: Palette.bone, displayColor: Palette.bone),
    appBarTheme: const AppBarTheme(
      backgroundColor: Palette.ink,
      foregroundColor: Palette.bone,
      surfaceTintColor: Colors.transparent,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
    ),
    cardTheme: CardThemeData(
      color: Palette.inkRaised,
      elevation: 0,
      margin: EdgeInsets.zero,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(20),
        side: const BorderSide(color: Palette.inkLine),
      ),
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: Palette.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      indicatorColor: Palette.surfaceHigh,
      elevation: 0,
      height: 70,
      labelBehavior: NavigationDestinationLabelBehavior.alwaysShow,
      iconTheme: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return IconThemeData(color: selected ? Palette.bone : Palette.muted, size: 24);
      }),
      labelTextStyle: WidgetStateProperty.resolveWith((states) {
        final selected = states.contains(WidgetState.selected);
        return TextStyle(
          fontSize: 12,
          fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
          color: selected ? Palette.bone : Palette.muted,
        );
      }),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        backgroundColor: Palette.bone,
        foregroundColor: Palette.ink,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
        textStyle: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: Palette.bone,
        side: const BorderSide(color: Palette.inkLine),
        backgroundColor: Palette.inkRaised,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 14),
        textStyle: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
      ),
    ),
    bottomSheetTheme: const BottomSheetThemeData(
      backgroundColor: Palette.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      showDragHandle: true,
      dragHandleColor: Palette.muted,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(24)),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: Palette.surfaceHigh,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: const BorderSide(color: Palette.inkLine),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: Palette.surfaceContainer,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(24),
        side: const BorderSide(color: Palette.inkLine),
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      backgroundColor: Palette.surfaceHigh,
      contentTextStyle: const TextStyle(color: Palette.bone, fontSize: 14),
      behavior: SnackBarBehavior.floating,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
    ),
  );
}
