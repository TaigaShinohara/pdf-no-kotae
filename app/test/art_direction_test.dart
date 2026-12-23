import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdf_no_kotae/desk_parts.dart';
import 'package:pdf_no_kotae/theme.dart';

/// docs/ART_DIRECTION.md のうち、コードから確かめられる決まり。
/// PDFの中身を描くファイルは、画面ではないので見ない
void main() {
  const screens = [
    'about', 'desk_parts', 'device_scan', 'main', 'office_viewer', //
    'page_ops', 'reader', 'shelf', 'tool_sheet',
  ];
  void none(String rule, RegExp banned) {
    test(rule, () {
      final found = <String>[];
      for (final name in screens) {
        final lines = File('lib/$name.dart').readAsLinesSync();
        for (final (i, line) in lines.indexed) {
          if (banned.hasMatch(line)) found.add('$name:${i + 1} ${line.trim()}');
        }
      }
      expect(found, isEmpty);
    });
  }

  none('色は theme.dart から使う', RegExp(r'\bColors\.(?!transparent)'));
  none('文字は24・16・14・12だけ',
      RegExp(r'fontSize: (?!(24|16|14|12)\b)\d|dense: true'));
  none('塗りの絵は「付いている」状態だけ',
      RegExp(r'Icons\.(error|check_circle|picture_as_pdf|print|brush|stop)\b'));
  none('選択肢は触りやすいシートで出す', RegExp('SimpleDialog'));

  test('影は紙だけ、選んだ状態は色だけで示さない', () {
    for (final theme in [lightTheme, darkTheme]) {
      expect(theme.snackBarTheme.elevation, 0);
      expect(theme.chipTheme.showCheckmark, isTrue);
    }
  });

  test('起動した瞬間の色は、机と同じ', () {
    final hex = AppColors.desk.toARGB32().toRadixString(16).substring(2);
    final xml = File('android/app/src/main/res/values/colors.xml')
        .readAsStringSync()
        .toLowerCase();
    expect(xml, contains('#$hex'));
  });

  testWidgets('文字を大きくしても、並んだボタンの字の大きさはそろう', (tester) async {
    await tester.pumpWidget(MaterialApp(
      theme: lightTheme,
      home: MediaQuery(
        data: const MediaQueryData(textScaler: TextScaler.linear(1.6)),
        child: Center(
          child: SizedBox(
            width: 320,
            child: Row(children: [
              for (final label in ['開く', 'スキャン', 'サイン'])
                Expanded(
                  child: CapsuleButton(
                      icon: Icons.add, label: label, onPressed: () {}),
                ),
            ]),
          ),
        ),
      ),
    ));
    final heights = {
      for (final label in ['開く', 'スキャン', 'サイン'])
        tester.getRect(find.text(label)).height.round(),
    };
    expect(heights, hasLength(1));
  });
}
