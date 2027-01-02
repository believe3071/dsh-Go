// A touch keyboard's "next" passes by what Tab stops at.
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

void main() {
  setUpAll(loadTestFonts);

  testWidgets('"next" goes from field to field, Tab also to the pill between them', (tester) async {
    final last = FocusNode();
    addTearDown(last.dispose);
    var picked = 1;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                const TextField(key: ValueKey('first'), textInputAction: TextInputAction.next),
                SegmentedPill<int>(
                  segments: const [PillSegment(1, 'A'), PillSegment(2, 'B')],
                  selected: picked,
                  onChanged: (next) => setState(() => picked = next),
                ),
                TextField(focusNode: last),
              ],
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('first')));
    await tester.pump();
    await tester.testTextInput.receiveAction(TextInputAction.next);
    await tester.pump();
    expect(last.hasPrimaryFocus, isTrue);

    await tester.tap(find.byKey(const ValueKey('first')));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(picked, 2);
  });
}
