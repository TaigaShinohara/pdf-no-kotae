import 'package:flutter/material.dart';

/// 色と影の正本。使い分けの理由は docs/ART_DIRECTION.md
abstract final class AppColors {
  static const desk = Color(0xFFE4E7E9); // 机＝画面の背景
  static const paper = Color(0xFFFFFFFF); // 紙＝文書とシート
  static const ink = Color(0xFF1D2124); // 墨＝文字、主ボタン、道具バー
  static const sub = Color(0xFF50575C); // 補助の文字
  static const line = Color(0xFFC9CED2); // 区切り線
  static const seal = Color(0xFFBF3420); // 朱＝署名だけ
  static const danger = Color(0xFFA0133F); // 失敗の知らせ。必ずアイコンと文を添える

  static const deskDark = Color(0xFF111416);
  static const paperDark = Color(0xFF1F2427);
  static const inkBarDark = Color(0xFF2B3135);
  static const textDark = Color(0xFFE8EBED);
  static const subDark = Color(0xFFA9B1B6);
  static const lineDark = Color(0xFF3A4145);
}

/// 影は「紙が机に載っている」ことを示す時だけ使う
const paperShadow = [
  BoxShadow(color: Color(0x1F1D2124), offset: Offset(0, 1), blurRadius: 2),
  BoxShadow(color: Color(0x241D2124), offset: Offset(0, 10), blurRadius: 28),
];
const smallPaperShadow = [
  BoxShadow(color: Color(0x1F1D2124), offset: Offset(0, 1), blurRadius: 2),
  BoxShadow(color: Color(0x1A1D2124), offset: Offset(0, 4), blurRadius: 10),
];

final ThemeData lightTheme = _theme(Brightness.light);

/// 読む画面の「暗くする」で使う
final ThemeData darkTheme = _theme(Brightness.dark);

ThemeData _theme(Brightness brightness) {
  final dark = brightness == Brightness.dark;
  final desk = dark ? AppColors.deskDark : AppColors.desk;
  final paper = dark ? AppColors.paperDark : AppColors.paper;
  final ink = dark ? AppColors.textDark : AppColors.ink;
  final onInk = dark ? AppColors.ink : AppColors.paper;
  final sub = dark ? AppColors.subDark : AppColors.sub;
  final line = dark ? AppColors.lineDark : AppColors.line;
  final danger = dark ? const Color(0xFFFFB1C1) : AppColors.danger;

  final colors = ColorScheme(
    brightness: brightness,
    primary: ink,
    onPrimary: onInk,
    primaryContainer: line,
    onPrimaryContainer: ink,
    secondary: ink,
    onSecondary: onInk,
    secondaryContainer: line,
    onSecondaryContainer: ink,
    error: danger,
    onError: dark ? AppColors.ink : AppColors.paper,
    surface: paper,
    onSurface: ink,
    onSurfaceVariant: sub,
    surfaceContainerLowest: paper,
    surfaceContainerLow: paper,
    surfaceContainer: paper,
    surfaceContainerHigh: paper,
    surfaceContainerHighest: line,
    outline: sub,
    outlineVariant: line,
    inverseSurface: dark ? AppColors.inkBarDark : AppColors.ink,
    onInverseSurface: AppColors.paper,
    inversePrimary: AppColors.paper,
    surfaceTint: Colors.transparent,
  );

  // 部品ごとの文字にも、画面と同じ端末標準の字体を渡す
  final family = ThemeData(brightness: brightness).textTheme.bodyMedium?.fontFamily;

  // 24＝文書名、16＝見出し・本文・ボタン、14＝補助、12＝小さなラベル
  TextStyle text(double size, [FontWeight weight = FontWeight.w400, Color? c]) =>
      TextStyle(
          fontFamily: family, fontSize: size, fontWeight: weight, color: c ?? ink);
  const bold = FontWeight.w700;
  final texts = TextTheme(
    headlineSmall: text(24, bold),
    titleLarge: text(16, bold),
    titleMedium: text(16, bold),
    titleSmall: text(14, bold),
    bodyLarge: text(16),
    bodyMedium: text(14),
    bodySmall: text(12, FontWeight.w400, sub),
    labelLarge: text(16, bold),
    labelMedium: text(12),
    labelSmall: text(12),
  );

  const buttonSize = Size(64, 48);
  const buttonPadding = EdgeInsets.symmetric(horizontal: 20);
  // 色はボタン側（押せない時を含む）が決めるので、文字の形だけ渡す
  final buttonText =
      TextStyle(fontFamily: family, fontSize: 16, fontWeight: bold);
  final chipText = text(
      14,
      FontWeight.w400,
      WidgetStateColor.resolveWith(
          (s) => s.contains(WidgetState.selected) ? onInk : ink));
  const sheetShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.vertical(top: Radius.circular(20)));

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: colors,
    scaffoldBackgroundColor: desk,
    textTheme: texts,
    appBarTheme: AppBarTheme(
      backgroundColor: desk,
      foregroundColor: ink,
      elevation: 0,
      scrolledUnderElevation: 0,
      centerTitle: false,
      titleTextStyle: text(16, bold),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        minimumSize: buttonSize,
        padding: buttonPadding,
        shape: const StadiumBorder(),
        textStyle: buttonText,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        minimumSize: const Size(48, 48),
        shape: const StadiumBorder(),
        textStyle: buttonText,
      ),
    ),
    iconButtonTheme:
        IconButtonThemeData(style: IconButton.styleFrom(foregroundColor: ink)),
    // 影は紙だけなので、つまみにも付けない
    sliderTheme: const SliderThemeData(
      thumbShape: RoundSliderThumbShape(elevation: 0, pressedElevation: 0),
    ),
    chipTheme: ChipThemeData(
      shape: const StadiumBorder(),
      side: BorderSide(color: line),
      backgroundColor: paper,
      selectedColor: ink,
      // 選んだことを色だけで示さない
      showCheckmark: true,
      checkmarkColor: onInk,
      labelStyle: chipText,
      secondaryLabelStyle: chipText,
    ),
    listTileTheme: ListTileThemeData(
      iconColor: ink,
      selectedColor: ink,
      titleTextStyle: text(16),
      subtitleTextStyle: text(14, FontWeight.w400, sub),
    ),
    dividerTheme: DividerThemeData(color: line, thickness: 1, space: 1),
    bottomSheetTheme: BottomSheetThemeData(
      backgroundColor: paper,
      modalBackgroundColor: paper,
      shape: sheetShape,
      clipBehavior: Clip.antiAlias,
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: paper,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20))),
      titleTextStyle: text(16, bold),
      contentTextStyle: text(14),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      elevation: 0, // 影は紙だけ
      backgroundColor: colors.inverseSurface,
      contentTextStyle: text(14, FontWeight.w400, AppColors.paper),
      actionTextColor: AppColors.paper,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.all(Radius.circular(20))),
    ),
    progressIndicatorTheme: ProgressIndicatorThemeData(
      color: ink,
      linearTrackColor: line,
    ),
  );
}
