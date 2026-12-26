import 'package:material_ui/material_ui.dart';

/// Swamp water and slime: warm olive neutrals with one loud lime.
class Slop extends ThemeExtension<Slop> {
  const Slop({required this.line, required this.dim, required this.add, required this.del, required this.addBg, required this.delBg, required this.warn, required this.lanes});
  final Color line, dim, add, del, addBg, delBg, warn;
  final List<Color> lanes;

  static const dark = Slop(
    line: Color(0xFF30352A), dim: Color(0xFFA0A693), add: Color(0xFF8FD46B), del: Color(0xFFF08A78),
    addBg: Color(0xFF1E2E19), delBg: Color(0xFF38201C), warn: Color(0xFFE9B949), //
    lanes: [Color(0xFFBBE04B), Color(0xFF5CC8D7), Color(0xFFF2A65A), Color(0xFFC792EA), Color(0xFFF07A8C), Color(0xFF6FA8FF), Color(0xFF5FD39A), Color(0xFFE6D25A)],
  );
  static const light = Slop(
    line: Color(0xFFD9DCCD), dim: Color(0xFF5F6654), add: Color(0xFF2F7A1F), del: Color(0xFFB3372A),
    addBg: Color(0xFFE2F2D6), delBg: Color(0xFFFBE3DE), warn: Color(0xFF8A6100), //
    lanes: [Color(0xFF5E8000), Color(0xFF00798A), Color(0xFFB65F00), Color(0xFF8442B5), Color(0xFFC0364C), Color(0xFF2B62C4), Color(0xFF15804F), Color(0xFF8A7500)],
  );

  @override
  Slop copyWith() => this;
  @override
  Slop lerp(Slop? other, double t) => t < .5 ? this : other ?? this;
}

extension Themed on BuildContext {
  Slop get slop => Theme.of(this).extension<Slop>()!;
  ColorScheme get colors => Theme.of(this).colorScheme;
  bool get wide => MediaQuery.sizeOf(this).width >= 860;

  /// Rows are denser where there is a mouse.
  double get row => wide ? 30 : 46;
}

const mono = TextStyle(fontFamily: 'monospace', fontFamilyFallback: ['Menlo', 'Consolas', 'Courier New'], fontSize: 12.5, height: 1.45);

ThemeData slopTheme(Brightness b) {
  final dark = b == Brightness.dark;
  final slop = dark ? Slop.dark : Slop.light;
  final scheme = dark
      ? const ColorScheme.dark(
          primary: Color(0xFFBBE04B), onPrimary: Color(0xFF1B2205), secondary: Color(0xFFBBE04B), onSecondary: Color(0xFF1B2205),
          secondaryContainer: Color(0xFF3A4520), onSecondaryContainer: Color(0xFFE3F2B4),
          surface: Color(0xFF13150F), onSurface: Color(0xFFE7EADC), onSurfaceVariant: Color(0xFFA0A693),
          surfaceContainerLow: Color(0xFF191C15), surfaceContainer: Color(0xFF1D2018), surfaceContainerHigh: Color(0xFF262A20), surfaceContainerHighest: Color(0xFF2E3327),
          outline: Color(0xFF5A614D), outlineVariant: Color(0xFF30352A), error: Color(0xFFF08A78), onError: Color(0xFF2B0B06), //
        )
      : const ColorScheme.light(
          primary: Color(0xFF4F6D00), onPrimary: Colors.white, secondary: Color(0xFF4F6D00), onSecondary: Colors.white,
          secondaryContainer: Color(0xFFDDEBB0), onSecondaryContainer: Color(0xFF2B3B00),
          surface: Color(0xFFFBFCF5), onSurface: Color(0xFF1D2116), onSurfaceVariant: Color(0xFF5F6654),
          surfaceContainerLow: Color(0xFFF4F6EB), surfaceContainer: Color(0xFFEFF1E5), surfaceContainerHigh: Color(0xFFE7EADB), surfaceContainerHighest: Color(0xFFDFE3D1),
          outline: Color(0xFF8D947F), outlineVariant: Color(0xFFD9DCCD), error: Color(0xFFB3372A), onError: Colors.white, //
        );
  final base = ThemeData(colorScheme: scheme, scaffoldBackgroundColor: scheme.surface, extensions: [slop]);
  final shape = RoundedRectangleBorder(borderRadius: BorderRadius.circular(6));
  return base.copyWith(
    dividerTheme: DividerThemeData(color: slop.line, space: 1, thickness: 1),
    textTheme: base.textTheme.copyWith(
      bodyMedium: base.textTheme.bodyMedium!.copyWith(fontSize: 13.5, letterSpacing: 0),
      bodyLarge: base.textTheme.bodyLarge!.copyWith(fontSize: 13.5, letterSpacing: 0),
      titleMedium: base.textTheme.titleMedium!.copyWith(fontSize: 15, fontWeight: FontWeight.w600, letterSpacing: 0),
    ),
    filledButtonTheme: FilledButtonThemeData(style: FilledButton.styleFrom(shape: shape)),
    outlinedButtonTheme: OutlinedButtonThemeData(style: OutlinedButton.styleFrom(shape: shape, side: BorderSide(color: scheme.outline), foregroundColor: scheme.onSurface)),
    textButtonTheme: TextButtonThemeData(style: TextButton.styleFrom(shape: shape)),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: scheme.surface,
      contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 11),
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: BorderSide(color: scheme.outline)),
      enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(6), borderSide: BorderSide(color: scheme.outline)),
    ),
    dialogTheme: DialogThemeData(backgroundColor: scheme.surfaceContainer, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10))),
    popupMenuTheme: PopupMenuThemeData(color: scheme.surfaceContainerHigh, shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: slop.line))),
    snackBarTheme: SnackBarThemeData(behavior: SnackBarBehavior.floating, backgroundColor: scheme.surfaceContainerHighest, contentTextStyle: base.textTheme.bodyMedium!.copyWith(color: scheme.onSurface)),
    tooltipTheme: const TooltipThemeData(waitDuration: Duration(milliseconds: 500)),
  );
}
