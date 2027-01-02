import 'package:dsh_app/ui/chat/widgets/image_shelf.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

void main() {
  testWidgets('tiles survive a rebuild, and revealing one brings it to the middle', (tester) async {
    usePhoneView(tester);
    final shelf = GlobalKey<ImageShelfState>();
    late StateSetter rebuild;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: StatefulBuilder(
            builder: (context, setState) {
              rebuild = setState;
              return ImageShelf(
                key: shelf,
                count: 20,
                // Unknown sizes: where a far tile stands is only a guess at first.
                sizeOf: (_) => null,
                itemBuilder: (_, index, room) =>
                    SizedBox(key: ValueKey('tile-$index'), width: 266, height: room.height, child: const _Kept()),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final kept = tester.state(find.byType(_Kept).first);
    rebuild(() {});
    await tester.pumpAndSettle();
    expect(tester.state(find.byType(_Kept).first), same(kept));

    shelf.currentState!.reveal(3);
    await tester.pumpAndSettle();
    final middle = tester.getCenter(find.byType(ImageShelf)).dx;
    expect(tester.getCenter(find.byKey(const ValueKey('tile-3'))).dx, moreOrLessEquals(middle, epsilon: 1));
    expect(tester.takeException(), isNull);
  });
}

class _Kept extends StatefulWidget {
  const _Kept();

  @override
  State<_Kept> createState() => _KeptState();
}

class _KeptState extends State<_Kept> {
  @override
  Widget build(BuildContext context) => const SizedBox.expand();
}
