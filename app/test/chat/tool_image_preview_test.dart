import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/chat_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/image_snapshots.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/chat_list.dart';
import 'package:dsh_app/ui/chat/chat_rows.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/chat/widgets/stream_row.dart';
import 'package:dsh_app/ui/chat/widgets/tool_images.dart';
import 'package:dsh_app/ui/chat/widgets/tool_row.dart';
import 'package:dsh_app/ui/chat/widgets/turn_process.dart';
import 'package:dsh_app/ui/common/tool_glyph.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';
import 'support/sample_chat.dart';
import 'tool_images_test.dart' show RemoteImages, imageAt, png, portrait;

ToolChatItem _imageTool(
  String callId, {
  String name = 'read_image',
  Map<String, Object?> args = const {'file_path': '/workspace/dev3-run-4.png'},
  List<ImageAttachment> attachments = const [],
  Map<String, Object?>? meta,
  ToolStatus status = ToolStatus.succeeded,
}) => ToolChatItem(
  callId: callId,
  name: name,
  arguments: jsonEncode(args),
  status: status,
  meta: meta,
  resultParts: [for (final a in attachments) ImagePart(a)],
);

Future<void> _decodeAllImages(WidgetTester tester) async {
  await tester.pumpAndSettle();
  await tester.runAsync(() async {
    for (final element in find.byType(Image).evaluate()) {
      await precacheImage((element.widget as Image).image, element, onError: (_, _) {});
    }
  });
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(loadTestFonts);

  group('ToolView.hasInlineImagePreview and collectToolImageRefs', () {
    test('pictures of any call show inline, generated media only in its own card', () {
      final readImg = _imageTool('r1', name: 'read_image', attachments: [imageAt(0)]);
      final readPathOnly = _imageTool('r2', name: 'read_image');
      final readWithPart = _imageTool('r3', name: 'read', attachments: [imageAt(0)]);
      final readTextOnly = _imageTool('r4', name: 'read');
      final phoneShot = _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]);
      final generated = _imageTool(
        'm1',
        name: 'read_image',
        attachments: [imageAt(0)],
        meta: {
          mediaMetaKey: {
            'kind': 'image',
            'status': 'ready',
            'items': [
              {'path': '/workspace/gen.png', 'mime': 'image/png'},
            ],
          },
        },
      );

      expect(ToolView.of(readImg).hasInlineImagePreview, isTrue);
      expect(ToolView.of(readPathOnly).hasInlineImagePreview, isTrue);
      expect(ToolView.of(readWithPart).hasInlineImagePreview, isTrue);
      expect(ToolView.of(readTextOnly).hasInlineImagePreview, isFalse);
      expect(ToolView.of(phoneShot).hasInlineImagePreview, isTrue);
      expect(ToolView.of(generated).hasInlineImagePreview, isFalse);
    });

    test('collectToolImageRefs keeps call order, skips generated media and failed calls, and deduplicates', () {
      final tools = [
        tool('b1', 'bash', {'command': 'ls'}),
        _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]),
        _imageTool('p2', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]), // duplicate attachmentId
        _imageTool('p3', name: 'read_image', attachments: [imageAt(1)], status: ToolStatus.failed),
        _imageTool('r1', name: 'read_image', args: {'file_path': '/workspace/a.png'}),
        _imageTool('r2', name: 'read_image', args: {'file_path': '/workspace/a.png'}), // duplicate path
        _imageTool(
          'm1',
          name: 'generate_image',
          attachments: [imageAt(2)],
          meta: {
            mediaMetaKey: {
              'kind': 'image',
              'status': 'ready',
              'items': [
                {'path': '/workspace/gen.png', 'mime': 'image/png'},
              ],
            },
          },
        ),
        _imageTool('p4', name: 'read', attachments: [imageAt(3)]),
      ];

      final refs = collectToolImageRefs(tools);
      expect(refs.map((r) => r.dedupeKey).toList(), ['a:image-0', 'p:/workspace/a.png', 'a:image-3']);
    });
  });

  group('standalone ToolRow inline image preview', () {
    testWidgets('read_image previews inline without expanding raw ToolDetail and opens viewer on tap', (tester) async {
      usePhoneView(tester);
      final attachment = ImageAttachment(
        attachmentId: 'shot-1',
        mediaType: 'image/png',
        bytes: portrait.length,
        width: 180,
        height: 400,
        name: 'dev3-run-4.png',
      );
      final item = _imageTool('r1', name: 'read_image', attachments: [attachment]);

      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MarkdownImageScope(
              sessionId: 's1',
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: ToolRow(item: item, onRespond: (_, _) async {}),
              ),
            ),
          ),
          overrides: [sessionImageProvider(('s1', attachment)).overrideWith((ref) async => portrait)],
        ),
      );
      await _decodeAllImages(tester);

      // Preview is visible immediately without opening ToolDetail.
      expect(find.byType(ToolDetail), findsNothing);
      expect(find.byType(ToolImages), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);

      // Portrait image keeps natural portrait aspect ratio within the 280dp cap.
      final imageRect = tester.getRect(find.byType(Image));
      expect(imageRect.height, lessThanOrEqualTo(280.01));
      expect(imageRect.width, lessThan(imageRect.height));

      // Expanding the row header shows file details without duplicating the image.
      await tester.tap(find.textContaining('dev3-run-4.png'));
      await tester.pumpAndSettle();
      expect(find.byType(ToolDetail), findsOneWidget);
      expect(find.byType(ToolImages), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);

      // Tapping the preview opens the full-screen image viewer.
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byType(ImageViewerPage), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a capture tool shows its screenshot under the row too', (tester) async {
      usePhoneView(tester);
      final item = _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]);
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MarkdownImageScope(
              sessionId: 's1',
              child: ToolRow(item: item, onRespond: (_, _) async {}),
            ),
          ),
          overrides: [sessionImageProvider(('s1', imageAt(0))).overrideWith((ref) async => png)],
        ),
      );
      await _decodeAllImages(tester);
      expect(find.byType(ToolDetail), findsNothing);
      expect(find.byType(Image), findsOneWidget);
    });
  });

  group('ToolGroup thumbnail strip', () {
    testWidgets('folded steps show every picture in one row; opened, each goes under its own step', (tester) async {
      usePhoneView(tester);
      final requested = <int>{};
      final tools = [
        tool('c1', 'bash', {'command': 'flutter test'}),
        for (var i = 0; i < 20; i++)
          _imageTool('p$i', name: 'mcp__phone__screenshot', args: {'step': i}, attachments: [imageAt(i)]),
      ];
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MarkdownImageScope(
              sessionId: 's1',
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: ToolGroup(tools: tools, onRespond: (_, _) async {}),
              ),
            ),
          ),
          overrides: [
            for (var i = 0; i < 20; i++)
              sessionImageProvider(('s1', imageAt(i))).overrideWith((ref) async {
                requested.add(i);
                return png;
              }),
          ],
        ),
      );
      await _decodeAllImages(tester);

      // The 32 header, then the 150 strip between 6 and 4.
      expect(tester.getSize(find.byType(ToolGroup)).height, 192);
      expect(find.byType(ToolImageCount), findsOneWidget);
      expect(find.text('20'), findsOneWidget);
      // Only what is near the screen is read.
      expect(requested.length, lessThan(8));

      // The second picture runs past the edge: what shows of it opens it.
      await tester.tapAt(tester.getTopLeft(find.byType(Image).at(1)) + const Offset(20, 20));
      await tester.pumpAndSettle();
      final page = tester.widget<ImageViewerPage>(find.byType(ImageViewerPage));
      expect(page.images, hasLength(20));
      expect(page.initial, 1);
      expect(find.text('2 / 20'), findsOneWidget);
      Navigator.of(tester.element(find.byType(ImageViewerPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(StreamThread), findsNothing);

      await tester.tap(find.textContaining('执行'));
      await tester.pumpAndSettle();
      expect(find.byType(ToolImageStrip), findsNWidgets(20));
      // All the steps are built, but the pictures far below still wait.
      expect(requested.length, lessThan(16));
      expect(find.descendant(of: find.byType(StreamThread), matching: find.byType(ToolImageStrip)), findsNWidgets(20));
      expect(tester.takeException(), isNull);
    });
  });

  group('TurnProcess thumbnail strip', () {
    testWidgets('a completed phone turn with 41 screenshots only reads the pictures near the screen', (tester) async {
      usePhoneView(tester);
      final requested = <int>[];
      final tools = [
        for (var i = 0; i < 41; i++)
          _imageTool('s$i', name: 'mcp__phone__screen', args: {'image': true}, attachments: [imageAt(i)]),
        for (var i = 0; i < 93; i++) tool('t$i', 'mcp__phone__tap', {'id': 1}),
        for (var i = 0; i < 29; i++) tool('w$i', 'mcp__phone__type', {'text': 'example'}),
      ];
      final start = DateTime(2026, 12, 3);
      final trace = TurnTrace(
        turn: 2,
        startSeq: 1,
        start: start,
        spans: const [],
        endSeq: tools.length + 2,
        end: start.add(const Duration(minutes: 4)),
        endReason: const TurnEndReason('completed'),
      );
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MarkdownImageScope(
              sessionId: 's1',
              turn: 2,
              child: TurnProcess(
                row: TurnProcessRow(trace, [ToolGroupRow(tools)], toolCalls: tools.length, messages: 0),
                buildRow: (_) => fail('folded phone turn built its hidden tool rows'),
                gapBefore: (_, _) => 4,
              ),
            ),
          ),
          overrides: [
            for (var i = 0; i < 41; i++)
              sessionImageProvider(('s1', imageAt(i))).overrideWith((ref) async {
                requested.add(i);
                return portrait;
              }),
          ],
        ),
      );
      await _decodeAllImages(tester);

      expect(requested.length, inInclusiveRange(3, 12));
      expect(find.text('41'), findsOneWidget);
    });

    testWidgets('a folded turn shows its pictures, opens them in place, and keeps them when opened', (tester) async {
      usePhoneView(tester);
      final now = DateTime(2026, 12, 3);
      final trace = TurnTrace(
        turn: 2,
        startSeq: 1,
        start: now,
        spans: const [],
        endSeq: 6,
        end: now.add(const Duration(seconds: 12)),
        endReason: const TurnEndReason('completed'),
      );
      final carrier = RemoteImages(png);
      final cache = Directory.systemTemp.createTempSync('turn-process-strip-');
      addTearDown(() {
        ImageSnapshots.forgetHeldIndexes();
        cache.deleteSync(recursive: true);
      });
      final files = ArtifactFiles(
        connection: HostConnection(client: DshClient.withCarrier(carrier), isLocal: false, hostId: 'remote'),
        channel: const FilesChannel(),
        cacheRoot: () async => cache,
      );
      final readTool = _imageTool('r1', name: 'read_image', args: {'file_path': '/remote/screen.png'});
      final shotTool = _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]);
      final processRow = TurnProcessRow(
        trace,
        [
          ToolGroupRow([
            tool('b1', 'bash', {'command': 'echo ok'}),
            shotTool,
            readTool,
          ]),
        ],
        toolCalls: 3,
        messages: 0,
      );

      await tester.runAsync(() async {
        await tester.pumpWidget(
          testApp(
            Scaffold(
              body: MarkdownImageScope(
                sessionId: 's1',
                turn: 2,
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: TurnProcess(
                    row: processRow,
                    buildRow: (r) => switch (r) {
                      ToolGroupRow(:final tools) => ToolGroup(tools: tools, onRespond: (_, _) async {}),
                      _ => const SizedBox.shrink(),
                    },
                    gapBefore: (_, _) => 4,
                  ),
                ),
              ),
            ),
            overrides: [
              artifactFilesProvider.overrideWithValue(files),
              sessionImageProvider(('s1', imageAt(0))).overrideWith((ref) async => portrait),
            ],
          ),
        );
        await tester.pump();
        final container = ProviderScope.containerOf(tester.element(find.byType(ToolImageStrip)));
        await container.read(turnArtifactThumbnailProvider(('s1', '/remote/screen.png', 2)).future);
        await tester.pump();
        for (final element in find.byType(Image).evaluate()) {
          await precacheImage((element.widget as Image).image, element, onError: (_, _) {});
        }
      });
      await tester.pumpAndSettle();

      expect(tester.getSize(find.byType(TurnProcess)).height, 192);
      expect(find.byType(ToolImageStrip), findsOneWidget);
      expect(find.byType(Image), findsNWidgets(2));
      expect(carrier.calls.any((c) => c.$1 == 'workspaceFiles/readBytes'), isTrue);

      // Tapping first thumbnail opens gallery directly while TurnProcess remains collapsed.
      await tester.tap(find.byType(Image).first);
      // The page beside it still reads its file.
      await pumpFrames(tester, 40);
      expect(find.byType(ImageViewerPage), findsOneWidget);
      Navigator.of(tester.element(find.byType(ImageViewerPage))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(ToolImageStrip), findsOneWidget);

      // Opened, the folded steps inside hold the pictures instead: once, never gone.
      await tester.tap(find.textContaining('已完成'));
      await tester.pumpAndSettle();
      expect(find.byType(ToolImageStrip), findsOneWidget);
      expect(find.descendant(of: find.byType(ToolGroup), matching: find.byType(ToolImageStrip)), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('ChatList scopes folded TurnProcessRow to its turn and keeps header geometry aligned', (tester) async {
      usePhoneView(tester);
      final now = DateTime(2026, 12, 3);
      final watchedKeys = <(String, String, int)>[];
      final readTool = ToolChatItem(
        seq: 3,
        callId: 'r1',
        name: 'read_image',
        arguments: '{"file_path":"/workspace/shot.png"}',
        status: ToolStatus.succeeded,
      );
      final harness = ChatHarness(
        session: 's1',
        states: {
          's1': ChatState(
            loading: false,
            running: false,
            items: [
              user(1, '看看页面'),
              tool('b1', 'bash', {'command': 'flutter test'}, result: 'ok'),
              readTool,
              assistant(5, '已经验收好了。', rowKey: 'm7.1'),
            ],
            turns: [
              TurnTrace(
                turn: 7,
                startSeq: 1,
                start: now,
                spans: const [],
                endSeq: 6,
                end: now.add(const Duration(seconds: 8)),
                endReason: const TurnEndReason('completed'),
              ),
            ],
          ),
        },
      );

      await tester.pumpWidget(
        testApp(
          const Scaffold(body: ChatList(sessionId: 's1', topInset: 0, bottomInset: 0)),
          overrides: [
            ...harness.overrides,
            turnArtifactThumbnailProvider.overrideWith((ref, key) async {
              watchedKeys.add(key);
              return MemoryImage(portrait);
            }),
          ],
        ),
      );
      await _decodeAllImages(tester);

      expect(find.byType(TurnProcess), findsOneWidget);
      expect(find.byType(ToolImageStrip), findsOneWidget);
      expect(watchedKeys, [('s1', '/workspace/shot.png', 7)]);

      // The header keeps its line; the pictures start at the text's left edge below it.
      final rowRect = tester.getRect(find.byType(TurnProcess));
      final chevronRect = tester.getRect(
        find.descendant(of: find.byType(TurnProcess), matching: find.byIcon(AppIcons.expand)),
      );
      final stripRect = tester.getRect(find.byType(ToolImageStrip));
      expect(chevronRect.right, moreOrLessEquals(rowRect.right, epsilon: 0.01));
      expect(stripRect.top, greaterThanOrEqualTo(rowRect.top + 32));
      expect(stripRect.left, moreOrLessEquals(rowRect.left, epsilon: 0.01));
      expect(tester.takeException(), isNull);
    });

    testWidgets('ToolGroup with ToolImageStrip preserves StreamRow left/right alignment', (tester) async {
      usePhoneView(tester);
      final tools = [
        tool('b1', 'bash', {'command': 'echo 1'}),
        tool('b2', 'bash', {'command': 'echo 2'}),
        _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [imageAt(0)]),
        _imageTool('p2', name: 'mcp__phone__screenshot', attachments: [imageAt(1)]),
        _imageTool('p3', name: 'mcp__phone__screenshot', attachments: [imageAt(2)]),
        _imageTool('p4', name: 'mcp__phone__screenshot', attachments: [imageAt(3)]),
      ];
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: MarkdownImageScope(
              sessionId: 's1',
              child: Padding(
                padding: const EdgeInsets.all(16),
                child: Column(
                  key: const ValueKey('col'),
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [ToolGroup(tools: tools, onRespond: (_, _) async {})],
                ),
              ),
            ),
          ),
          overrides: [
            for (var i = 0; i < 4; i++) sessionImageProvider(('s1', imageAt(i))).overrideWith((ref) async => png),
          ],
        ),
      );
      await _decodeAllImages(tester);

      final col = tester.getRect(find.byKey(const ValueKey('col')));
      final glyph = tester.getRect(find.byType(ToolGlyph));
      final chevron = tester.getRect(find.byIcon(AppIcons.expand));
      final strip = tester.getRect(find.byType(ToolImageStrip));
      expect(glyph.left, moreOrLessEquals(col.left, epsilon: 0.01));
      expect(chevron.right, moreOrLessEquals(col.right, epsilon: 0.01));
      expect(strip.left, moreOrLessEquals(col.left, epsilon: 0.01));
      expect(strip.right, moreOrLessEquals(col.right, epsilon: 0.01));
      expect(tester.takeException(), isNull);
    });

    testWidgets('oversized image placeholder stays tappable and strip exposes independent semantics actions', (
      tester,
    ) async {
      usePhoneView(tester);
      final handle = tester.ensureSemantics();
      try {
        var lazyLoads = 0;
        final large = ImageAttachment(
          attachmentId: 'large-1',
          mediaType: 'image/png',
          bytes: maxThumbnailBytes + 1024,
          name: 'huge-shot.png',
        );
        final tools = [
          tool('b1', 'bash', {'command': 'echo 1'}),
          tool('b2', 'bash', {'command': 'echo 2'}),
          _imageTool('p1', name: 'mcp__phone__screenshot', attachments: [large]),
        ];

        await tester.pumpWidget(
          testApp(
            Scaffold(
              body: MarkdownImageScope(
                sessionId: 's1',
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: ToolGroup(tools: tools, onRespond: (_, _) async {}),
                ),
              ),
            ),
            overrides: [
              sessionImageProvider(('s1', large)).overrideWith((ref) async {
                lazyLoads++;
                return png;
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();

        // Thumbnail skipped due to > maxThumbnailBytes, yet exposed as a labeled semantics button.
        expect(lazyLoads, 0);
        final thumbNode = tester.getSemantics(find.bySemanticsLabel('huge-shot.png'));
        expect(thumbNode.flagsCollection.isImage, isTrue);
        expect(thumbNode.flagsCollection.isButton, isTrue);
        expect(thumbNode.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);

        // Tapping the placeholder still opens the viewer and loads the full image on demand.
        await tester.tap(find.bySemanticsLabel('huge-shot.png'));
        await tester.pumpAndSettle();
        expect(find.byType(ImageViewerPage), findsOneWidget);
        expect(lazyLoads, 1);
        expect(tester.takeException(), isNull);
      } finally {
        handle.dispose();
      }
    });
  });
}
