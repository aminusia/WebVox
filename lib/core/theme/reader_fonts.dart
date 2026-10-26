import 'package:flutter/material.dart';
import 'package:google_fonts/google_fonts.dart';

/// A font the reader text can be rendered in.
class ReaderFontOption {
  /// Google Fonts family key. Empty string = the app's default font.
  final String family;

  /// Name shown in the font picker.
  final String label;

  const ReaderFontOption(this.family, this.label);
}

/// Fonts offered in the reader's "Font type" control.
const List<ReaderFontOption> readerFontOptions = [
  ReaderFontOption('', 'Default'),
  ReaderFontOption('Lora', 'Lora'),
  ReaderFontOption('Literata', 'Literata'),
  ReaderFontOption('Merriweather', 'Merriweather'),
  ReaderFontOption('SourceSerif4', 'Source Serif'),
  ReaderFontOption('Inter', 'Inter'),
  ReaderFontOption('RobotoMono', 'Roboto Mono'),
];

String readerFontLabel(String family) {
  for (final option in readerFontOptions) {
    if (option.family == family) return option.label;
  }
  return family;
}

/// Applies [family] on top of [base]. Empty or unknown families keep [base].
TextStyle applyReaderFont(TextStyle? base, String family) {
  final style = base ?? const TextStyle();
  if (family.isEmpty) return style;
  try {
    return GoogleFonts.getFont(family, textStyle: style);
  } catch (_) {
    return style;
  }
}
