// From a screenshot in the conversation to a marked copy of it in the composer.

import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/widgets/image_ask.dart';
import 'package:dsh_app/ui/chat/widgets/image_markup.dart';
import 'package:dsh_app/ui/chat/widgets/image_shelf.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../media/support.dart' show drawPicture;
import 'support/harness.dart';
import 'support/sample_chat.dart';

ToolChatItem _shot(int seq, String id) => ToolChatItem(
  seq: seq,
  callId: id,
  name: 'mcp__phone__screenshot',
  arguments: '{}',
  status: ToolStatus.succeeded,
  resultParts: [
    ImagePart(ImageAttachment(attachmentId: id, mediaType: 'image/png', name: '$id.png', width: 400, height: 300)),
  ],
);

Future<ui.Image> _decode(WidgetTester tester, Uint8List bytes) async =>
    (await tester.runAsync(() async => (await (await ui.instantiateImageCodec(bytes)).getNextFrame()).image))!;

Future<Color> _pixel(WidgetTester tester, Uint8List bytes, int x, int y) async {
  final image = await _decode(tester, bytes);
  final data = (await tester.runAsync(() => image.toByteData()))!;
  final at = (y * image.width + x) * 4;
  return Color.fromARGB(data.getUint8(at + 3), data.getUint8(at), data.getUint8(at + 1), data.getUint8(at + 2));
}

Future<void> _real(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(loadTestFonts);

  Future<(Uint8List, DraftAttachment? Function())> openMarkup(
    WidgetTester tester, {
    bool Function(DraftAttachment picture)? submit,
  }) async {
    usePhoneView(tester);
    final bytes = (await tester.runAsync(() => drawPicture(400, 300)))!;
    DraftAttachment? result;
    await tester.pumpWidget(
      testApp(
        Builder(
          builder: (context) => TextButton(
            onPressed: () async => result = await Navigator.of(context).push<DraftAttachment>(
              MaterialPageRoute(
                builder: (_) =>
                    ImageMarkupPage(source: DraftAttachment.sniff('shot.jpg', bytes), submit: submit ?? (_) => true),
              ),
            ),
            child: const Text('Open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await _real(tester);
    return (bytes, () => result);
  }

  testWidgets('a circle lands on the copy at the picture\'s own size; undo takes it back', (tester) async {
    final (bytes, result) = await openMarkup(tester);
    final canvas = tester.getRect(find.byKey(const ValueKey('image-markup')));
    final scale = canvas.width / 400;
    Offset at(double x, double y) => canvas.center + Offset((x - 200) * scale, (y - 150) * scale);

    await tester.tap(find.byIcon(AppIcons.markCircle));
    await tester.pump();
    await tester.dragFrom(at(100, 100), at(300, 200) - at(100, 100));
    await tester.pump();
    await tester.dragFrom(at(20, 200), at(80, 280) - at(20, 200));
    await tester.pump();
    await tester.tap(find.byIcon(AppIcons.markUndo));
    await tester.pump();
    expect(tester.widget<IconButton>(find.widgetWithIcon(IconButton, AppIcons.markRedo)).onPressed, isNotNull);

    await tester.tap(find.text(appL10n.chatImageMarkDone));
    await _real(tester);
    final marked = result()!;
    expect(marked.name, 'shot.png');
    expect(marked.isImage, isTrue);
    final image = await _decode(tester, marked.bytes);
    expect((image.width, image.height), (400, 300));
    // On the ring, and inside it.
    expect((await _pixel(tester, marked.bytes, 300, 150)).r, closeTo(1, 0.02));
    expect(await _pixel(tester, marked.bytes, 200, 150), await _pixel(tester, bytes, 200, 150));
    // The ring taken back left nothing.
    expect(await _pixel(tester, marked.bytes, 80, 240), await _pixel(tester, bytes, 80, 240));
  });

  testWidgets('marks stay when the composer has no room', (tester) async {
    var room = false;
    final (_, result) = await openMarkup(tester, submit: (_) => room);
    await tester.drag(find.byKey(const ValueKey('image-markup')), const Offset(80, 40));
    await tester.pump();
    await tester.tap(find.text(appL10n.chatImageMarkDone));
    await _real(tester);
    expect(find.byType(ImageMarkupPage), findsOneWidget);
    expect(result(), isNull);
    room = true;
    await tester.tap(find.text(appL10n.chatImageMarkDone));
    await _real(tester);
    expect(find.byType(ImageMarkupPage), findsNothing);
    expect(result()!.name, 'shot.png');
  });

  testWidgets('asking from a document goes back to the conversation under it', (tester) async {
    usePhoneView(tester);
    final bytes = (await tester.runAsync(() => drawPicture(400, 300)))!;
    final asked = <DraftAttachment>[];
    Widget opener(String label, Widget page) => Scaffold(
      body: Center(
        child: Builder(
          builder: (context) => TextButton(onPressed: () => openPreview(context, page), child: Text(label)),
        ),
      ),
    );
    final picture = ImageViewerPage(title: 'shot.png', image: MemoryImage(bytes));
    await tester.pumpWidget(
      testApp(
        ImageAskScope(
          ask: (picture) {
            asked.add(picture);
            return true;
          },
          child: opener('document', opener('picture', picture)),
        ),
      ),
    );
    await tester.tap(find.text('document'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('picture'));
    await _real(tester);
    await tester.tap(find.text(appL10n.chatImageAsk));
    await _real(tester);
    expect(asked, hasLength(1));
    expect(find.text('document'), findsOneWidget);
    expect(find.text('picture'), findsNothing);
  });

  testWidgets('leaving with marks asks first', (tester) async {
    final (_, result) = await openMarkup(tester);
    await tester.drag(find.byKey(const ValueKey('image-markup')), const Offset(80, 40));
    await tester.pump();
    await tester.tap(find.byIcon(AppIcons.close));
    await tester.pumpAndSettle();
    expect(find.text(appL10n.botsDiscardTitle), findsOneWidget);
    await tester.tap(find.text(appL10n.botsDiscard));
    await tester.pumpAndSettle();
    expect(find.byType(ImageMarkupPage), findsNothing);
    expect(result(), isNull);
  });

  testWidgets('a picture opens with its whole turn and goes to the composer', (tester) async {
    usePhoneView(tester);
    final bytes = (await tester.runAsync(() => drawPicture(400, 300)))!;
    final start = DateTime(2026, 12, 3);
    TurnTrace turn(int number, int from, int to) => TurnTrace(
      turn: number,
      startSeq: from,
      start: start,
      spans: const [],
      endSeq: to,
      end: start.add(const Duration(seconds: 5)),
      endReason: const TurnEndReason('completed'),
    );
    final harness = ChatHarness(
      session: 's1',
      states: {
        's1': ChatState(
          loading: false,
          items: [
            user(1, 'earlier'),
            _shot(3, 'old'),
            assistant(4, 'Done.', rowKey: 'm1.1'),
            user(10, 'look'),
            _shot(12, 'first'),
            assistant(13, 'One more.', rowKey: 'm2.1'),
            _shot(14, 'second'),
            assistant(15, 'There.', rowKey: 'm2.2'),
          ],
          turns: [turn(1, 2, 5), turn(2, 11, 16)],
        ),
      },
    );
    final asked = <DraftAttachment>[];
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: ImageAskScope(
            ask: (picture) {
              asked.add(picture);
              return true;
            },
            child: const ChatList(sessionId: 's1', topInset: 0, bottomInset: 0),
          ),
        ),
        overrides: [...harness.overrides, sessionImageProvider.overrideWith((ref, key) async => bytes)],
      ),
    );
    await _real(tester);
    await tester.tap(find.byWidgetPredicate((w) => w is ImageTile && w.name == 'second.png'));
    await _real(tester);
    final viewer = tester.widget<ImageViewerPage>(find.byType(ImageViewerPage));
    expect(viewer.images!.map((image) => image.name), ['first.png', 'second.png']);
    expect(viewer.initial, 1);

    // Tapped twice in a hurry: asked once, and the conversation stays open.
    await tester.tap(find.text(appL10n.chatImageAsk));
    await tester.tap(find.text(appL10n.chatImageAsk), warnIfMissed: false);
    await _real(tester);
    expect(find.byType(ImageViewerPage), findsNothing);
    expect(find.byType(ChatList), findsOneWidget);
    expect(asked.single.name, 'second.png');
    expect(asked.single.bytes, bytes);
    expect(tester.takeException(), isNull);
  });
}
