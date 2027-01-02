// What comes with another agent's words, as it shows in the conversation, and its files opened.

import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/handed_files.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/ui/chat/artifact_preview.dart';
import 'package:dsh_app/ui/chat/chat_rows.dart';
import 'package:dsh_app/ui/chat/render/markdown_image.dart';
import 'package:dsh_app/ui/chat/tool_view.dart';
import 'package:dsh_app/ui/chat/widgets/peer_message.dart';
import 'package:dsh_app/ui/theme/app_icons.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/harness.dart';

const _paths = MethodChannel('plugins.flutter.io/path_provider');
final _hive = HiveModel.of(const []);

const _said = '两台电脑的安装包今天都打出来，先别发布';
final _block = [
  'With it:',
  "- The person's own words: ${jsonEncode(_said)}",
  '- Allowed: change (may change files; do not commit, merge or publish)',
  '- Conversation: read(from: "share/x1@k3f9a") shows what is said there',
  '- File: notes.txt (text/plain, 16 bytes, sha256 ${'0a' * 32}): "/d/handoff/f00d/notes.txt"',
].join('\n');

Widget _received() => PeerMessages(
  delivery: parsePeerDelivery(
    'peer-1-x',
    'a7 from Codex (codex/1@k3f9a), another agent working for the same person:\n\n只剩 Mac 的包。\n\n$_block\n\n'
        'What you say last in this turn goes back as the answer; begin with its point in one line.',
  )!,
  items: const [],
  hive: _hive,
);

Widget _sent() => PeerTalk(
  self: 'claude',
  hive: _hive,
  row: PeerTalkRow([
    ToolChatItem(
      callId: 'c',
      name: 'peers_send',
      arguments: jsonEncode({
        'to': 'codex@k3f9a',
        'message': '只剩 Mac 的包。',
        'quote': _said,
        'allow': 'change',
        'share': true,
        'files': ['out/notes.txt'],
      }),
      status: ToolStatus.succeeded,
      resultParts: const [TextPart('a1 is with Codex (codex/1@k3f9a).')],
    ),
  ], live: true),
);

/// A remote Host that keeps one file, or is too old to.
class _Host extends DshCarrier {
  _Host({this.old = false});

  final bool old;
  final asked = <Map<String, Object?>>[];
  static final _bytes = utf8.encode('handed over here');

  @override
  String get kind => 'fake';
  @override
  Null get tracer => null;
  @override
  bool allowsEndpoint(String endpoint) => endpoint.startsWith('agentBackends/');

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = args['request']! as Map<String, Object?>;
    asked.add(request);
    if (old) {
      return const RpcOk({
        'ok': false,
        'error': {'code': 'unknown-op', 'message': ''},
      });
    }
    final offset = request['offset']! as int, end = (offset + (request['length']! as int)).clamp(0, _bytes.length);
    return RpcOk({
      'ok': true,
      'result': {
        'name': 'notes.txt',
        'mediaType': 'text/plain',
        'size': _bytes.length,
        'version': 'v1',
        'offset': offset,
        'data': base64Encode(Uint8List.sublistView(_bytes, offset, end)),
      },
    });
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnimplementedError();
  @override
  Future<void> close() async {}
}

Override _on(_Host host) => agentBackendsConnectionProvider.overrideWithValue(
  HostConnection(client: DshClient.withCarrier(host), isLocal: false),
);

Future<void> _show(WidgetTester tester, Widget child, {List<Override> overrides = const []}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = const Size(360, 800);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    testApp(
      Scaffold(
        body: Padding(padding: const EdgeInsets.all(16), child: child),
      ),
      overrides: [
        ...ChatHarness(session: 's').overrides,
        ...overrides,
      ],
    ),
  );
  await pumpFrames(tester);
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('received and sent look the same: the words, what is allowed, and the same columns', (tester) async {
    final places = <List<Object>>[];
    for (final child in [_received(), _sent()]) {
      await _show(tester, child, overrides: [handedFileProvider.overrideWith((ref, id) => null)]);
      expect(find.text(_said), findsOneWidget);
      expect(find.textContaining('可修改', findRichText: true), findsOneWidget);
      expect(find.byTooltip('可回看对话'), findsOneWidget);
      for (final raw in ['With it', 'handoff', 'sha256', 'share/', 'out/']) {
        expect(find.textContaining(raw, findRichText: true), findsNothing);
      }
      final own = tester.getRect(find.text(_said)), file = tester.getRect(find.text('notes.txt'));
      final mark = tester.getRect(find.byIcon(AppIcons.account));
      final body = tester.getRect(find.textContaining('只剩 Mac 的包。', findRichText: true).last);
      expect(own.left, file.left);
      expect(mark.left, tester.getRect(find.byIcon(AppIcons.plainText)).left);
      expect(mark.left, body.left);
      expect(own.top, lessThan(body.top));
      places.add([own.left, file.left, body.left, own.width]);
    }
    expect(places.first, places.last);
  });

  testWidgets('the size ends where the bubble’s words end; a long name keeps its ending', (tester) async {
    const name = 'dsh-go-2.5.0-macos-arm64-developer-id-notarized-universal.dmg';
    await _show(
      tester,
      PeerMessages(
        delivery: parsePeerDelivery(
          'peer-1-x',
          'A note from Codex (codex/1):\nhere\n\nWith it:\n'
              '- File: $name (application/x-apple-diskimage, 2048 bytes, sha256 ${'0a' * 32}): "/d/handoff/f00d/$name"',
        )!,
        items: const [],
        hive: _hive,
      ),
      overrides: [handedFileProvider.overrideWith((ref, id) => null)],
    );
    // 16 of the page, 16 beside the bubble and 14 in it.
    expect(tester.getRect(find.text('2.0 KB')).right, 360 - 16 - 16 - 14);
    final shown = tester.widget<Text>(find.textContaining('dsh-go'));
    expect(shown.data, allOf(startsWith('dsh-go-2'), endsWith('…sal.dmg')));
    expect(shown.semanticsLabel, name);
    expect(tester.takeException(), isNull);
  });

  testWidgets('long words of the person fold, and a tap shows the rest', (tester) async {
    final long = '$_said。' * 8;
    await _show(
      tester,
      PeerMessages(
        delivery: parsePeerDelivery(
          'peer-1-x',
          "A note from Codex (codex/1):\nhere\n\nWith it:\n- The person's own words: ${jsonEncode(long)}",
        )!,
        items: const [],
        hive: _hive,
      ),
    );
    final folded = tester.getSize(find.text(long)).height;
    await tester.tap(find.text(long));
    await pumpFrames(tester);
    expect(tester.getSize(find.text(long)).height, greaterThan(folded * 2));
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await pumpFrames(tester);
    expect(tester.getSize(find.text(long)).height, folded, reason: 'by the keyboard');
  });

  group('files', () {
    late Directory cache;
    setUp(() {
      cache = Directory.systemTemp.createTempSync('handed-');
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger.setMockMethodCallHandler(
        _paths,
        (_) async => cache.path,
      );
    });
    tearDown(() => cache.deleteSync(recursive: true));

    testWidgets('one that came is read from the Host by its ref', (tester) async {
      final host = _Host();
      await _show(tester, _received(), overrides: [_on(host)]);
      await tester.tap(find.text('notes.txt'));
      final words = find.textContaining('handed over here', findRichText: true);
      for (var i = 0; i < 300 && words.evaluate().isEmpty; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(ArtifactPreviewPage), findsOneWidget);
      expect(words, findsOneWidget);
      expect({for (final each in host.asked) (each['op'], each['ref'])}, {('hand-read', 'f00d')});
    });

    testWidgets('an older Host: the line stays, a tap does nothing', (tester) async {
      await _show(tester, _received(), overrides: [_on(_Host(old: true))]);
      await tester.tap(find.text('notes.txt'));
      await pumpFrames(tester);
      expect(find.text('notes.txt'), findsOneWidget);
      expect(find.byType(ArtifactPreviewPage), findsNothing);
    });

    testWidgets('one this agent sent is opened where it works', (tester) async {
      final shown = <ArtifactPreviewPage>[];
      await _show(
        tester,
        PreviewHost(
          show: (page) => shown.add(page as ArtifactPreviewPage),
          child: MarkdownImageScope(sessionId: 's', baseDir: '/work', child: _sent()),
        ),
      );
      await tester.tap(find.text('notes.txt'));
      await pumpFrames(tester);
      expect((shown.single.sessionId, shown.single.artifact.path), ('s', '/work/out/notes.txt'));
    });
  });

  test('calls for later have words of their own, and a shared conversation is nobody’s', () {
    ToolView view(String name, Map<String, Object?> args) =>
        ToolView.of(ToolChatItem(callId: 'c', name: name, arguments: jsonEncode(args), status: ToolStatus.succeeded));
    for (final (args, verb, summary) in [
      (
        {
          'when': {'at': '2026-12-17T09:00:00Z'},
          'message': '跑回归',
        },
        '稍后',
        '跑回归',
      ),
      (
        {
          'when': {'after': 'codex/1'},
          'to': 'codex',
          'message': '跑回归',
        },
        '稍后问 Codex',
        '跑回归',
      ),
      ({'tell': 'build-done'}, '发出通知', 'build-done'),
      ({'cancel': 'l1'}, '取消稍后的事', ''),
      (<String, Object?>{}, '稍后', ''),
    ]) {
      final shown = view('peers_later', args);
      expect((shown.verb, shown.summary), (verb, summary));
      expect(isPeerTool(shown.item), isFalse);
    }
    final shared = view('peers_read', {'from': 'share/x1@k3f9a'});
    expect((shared.verb, shared.summary, shared.peer), ('看对话', '', null));
    expect(view('peers_read', {'from': 'codex/1'}).peer, 'codex/1');
  });
}
