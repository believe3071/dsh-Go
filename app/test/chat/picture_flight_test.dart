// A picture opens from its place in the conversation and closes back into it, whatever kind
// of picture it is: measured halfway, both ways.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/artifact_files.dart';
import 'package:dsh_app/state/artifacts.dart';
import 'package:dsh_app/state/attachments.dart';
import 'package:dsh_app/state/workspace_state.dart' show workspaceSourceProvider;
import 'package:dsh_app/ui/chat/media/media_card.dart';
import 'package:dsh_app/ui/chat/render/markdown_body.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/widgets/artifact_card.dart';
import 'package:dsh_app/ui/chat/widgets/attachments.dart';
import 'package:dsh_app/ui/chat/widgets/picture_flight.dart';
import 'package:dsh_app/ui/chat/widgets/tool_images.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../files/support/files_harness.dart';
import '../media/support.dart' show drawPicture, mediaMeta;
import 'support/harness.dart';

class _Files extends ArtifactFiles {
  _Files(this.file) : super(connection: fakeConnection, channel: const FilesChannel());

  final File file;

  @override
  bool get isLocal => true;

  @override
  Future<File> materialize(
    String sessionId,
    Artifact artifact, {
    void Function(double? progress)? onProgress,
    int maxBytes = maxRemoteArtifactBytes,
    bool asked = false,
  }) async => file;
}

const _path = '/root/work/shot.png';
const _shot = ImageAttachment(attachmentId: 'shot', mediaType: 'image/png', name: 'shot.png', width: 400, height: 300);

void main() {
  setUpAll(loadTestFonts);

  Future<void> check(WidgetTester tester, Widget Function(Uint8List bytes) body) async {
    usePhoneView(tester);
    final bytes = (await tester.runAsync(() => drawPicture(400, 300)))!;
    final dir = Directory.systemTemp.createTempSync('picture-flight-');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/shot.png')..writeAsBytesSync(bytes);
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: MarkdownImageScope(
            sessionId: 's1',
            child: ListView(padding: const EdgeInsets.fromLTRB(16, 420, 16, 16), children: [body(bytes)]),
          ),
        ),
        overrides: [
          artifactFilesProvider.overrideWithValue(_Files(file)),
          workspaceSourceProvider.overrideWith((ref, _) => MemoryWorkspace(files: {'shot.png': 'x'})),
          artifactThumbnailProvider.overrideWith((ref, key) async => MemoryImage(bytes)),
          turnArtifactThumbnailProvider.overrideWith((ref, key) async => MemoryImage(bytes)),
          workspaceImageReaderProvider.overrideWithValue(CachedImageReader(_Reader(bytes))),
          sessionImageProvider.overrideWith((ref, key) async => bytes),
        ],
      ),
    );
    Future<void> settle() async {
      for (var round = 0; round < 3; round++) {
        await pumpFrames(tester, 20);
        await tester.runAsync(() async {
          await Future<void>.delayed(const Duration(milliseconds: 60));
          for (final element in find.byType(Image).evaluate().toList()) {
            await precacheImage(
              (element.widget as Image).image,
              element,
              onError: (_, _) {},
            ).timeout(const Duration(seconds: 3), onTimeout: () {});
          }
        });
      }
      await pumpFrames(tester, 20);
    }

    await settle();
    final place = tester.getRect(find.byType(PictureSpot).first);
    // The flying copy alone fills its frame with the picture, whole or cut.
    Rect flying() => tester.getRect(
      find.byWidgetPredicate((w) => w is Image && w.excludeFromSemantics && w.fit == BoxFit.cover).last,
    );
    void between(Rect at, Rect from, Rect to) {
      expect(at.width, greaterThan(from.width));
      expect(at.width, lessThan(to.width));
      // On the straight line between the two centres.
      final part = (at.center.dy - from.center.dy) / (to.center.dy - from.center.dy);
      expect(part, inExclusiveRange(0, 1));
      expect(at.center.dx, moreOrLessEquals(from.center.dx + (to.center.dx - from.center.dx) * part, epsilon: 1));
    }

    await tester.tap(find.byType(PictureSpot).first);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    final opening = flying();
    await settle();
    final shown = tester.getRect(find.byType(PictureFlight).first);
    expect(shown.width, greaterThan(place.width));
    between(opening, place, shown);

    Navigator.of(tester.element(find.byType(PictureFlight).first)).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 60));
    between(flying(), place, shown);
    await settle();
    expect(find.byType(PictureFlight), findsNothing);
    expect(tester.getRect(find.byType(PictureSpot).first), place);
    expect(tester.takeException(), isNull);
  }

  testWidgets('a tool\'s screenshot', (tester) async {
    await check(
      tester,
      (_) => const ToolImageStrip(images: [ToolImageRef.attachment(_shot), ToolImageRef.workspacePath(_path)]),
    );
  });

  testWidgets('a tool picture known only by its path', (tester) async {
    await check(tester, (_) => const ToolImageStrip(images: [ToolImageRef.workspacePath(_path)]));
  });

  testWidgets('a workspace picture in a reply', (tester) async {
    await check(
      tester,
      (_) => const SizedBox(width: 200, child: MarkdownBody(text: '![shot]($_path)', selectable: false)),
    );
  });

  testWidgets('a data picture in a reply', (tester) async {
    await check(
      tester,
      (bytes) => SizedBox(
        width: 200,
        child: MarkdownBody(text: '![shot](data:image/png;base64,${base64Encode(bytes)})', selectable: false),
      ),
    );
  });

  testWidgets('a file card', (tester) async {
    const artifact = Artifact(path: _path, origin: ArtifactOrigin.delivered, turn: 0);
    await check(
      tester,
      (_) => const ArtifactCard(
        sessionId: 's1',
        group: TurnArtifacts(endSeq: 1, turn: 0, files: [artifact]),
      ),
    );
  });

  testWidgets('a sent picture', (tester) async {
    await check(tester, (_) => const SentAttachments.echoed(sessionId: 's1', images: [_shot], files: []));
  });

  testWidgets('a picture waiting in the composer', (tester) async {
    await check(tester, (bytes) => ComposerTray(items: [DraftAttachment.sniff('shot.png', bytes)], onRemove: (_) {}));
  });

  testWidgets('a generated picture', (tester) async {
    await check(tester, (_) => MediaCard(meta: mediaMeta(), sessionId: 's1'));
  });

  testWidgets('without animations it opens and closes at once', (tester) async {
    tester.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.platformDispatcher.clearAccessibilityFeaturesTestValue);
    usePhoneView(tester);
    final bytes = (await tester.runAsync(() => drawPicture(400, 300)))!;
    await tester.pumpWidget(
      testApp(
        Scaffold(
          body: ComposerTray(items: [DraftAttachment.sniff('shot.png', bytes)], onRemove: (_) {}),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.bySemanticsLabel(appL10n.chatImage));
    await tester.pump();
    await tester.pump();
    expect(find.byType(PictureFlight), findsOneWidget);
    expect(tester.hasRunningAnimations, isFalse);
    Navigator.of(tester.element(find.byType(PictureFlight))).pop();
    await tester.pump();
    await tester.pump();
    expect(find.byType(PictureFlight), findsNothing);
    expect(tester.hasRunningAnimations, isFalse);
    expect(tester.takeException(), isNull);
  });
}

class _Reader implements WorkspaceImageReader {
  _Reader(this.bytes);

  final Uint8List bytes;

  @override
  Future<LoadedImage> read(String sessionId, String path) async => RasterImage(MemoryImage(bytes));
}
