// A screenshot tool, not a test: what other agents bring to a conversation with the person's
// words, what is allowed, a shared conversation and files, on both sides, as PNGs to be judged
// by eye. 360 wide, light and dark, at text sizes 1 and 1.3.
//
//   DSH_TEST_FONT_DIR=<fonts> DSH_PEER_WITH_OUT=<folder> \
//     flutter test --no-pub test/chat/peer_gallery_dump_test.dart

import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:dsh_app/plugins/native/native_state.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/handed_files.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/chat/agent_chat_list.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/harness.dart';

final _out = Platform.environment['DSH_PEER_WITH_OUT'];

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true, foldCompletedTurns: false);
}

class _Chat extends AgentChatController {
  @override
  AgentChatView build() => AgentChatView(
    backendId: 'claude',
    session: AgentAttachment.fromJson({
      'key': 'claude/one',
      'sessionId': 'one',
      'instanceId': 'proc',
      'backendId': 'claude',
      'title': 'Agent',
      'status': 'idle',
      'cwd': '/work',
    }).session,
  );
}

const _look = 'look (read only; change nothing)';
const _change = 'change (may change files; do not commit, merge or publish)';
const _publish = 'publish (may also commit, merge or publish)';
const _how = 'What you say last in this turn goes back as the answer; begin with its point in one line.';

String _file(String name, String type, int size) =>
    '- File: $name ($type, $size bytes, sha256 ${'0a' * 32}): ${jsonEncode('/root/.dsh/handoff/f1/$name')}';

String _with({String? own, String? allow, bool share = false, List<String> files = const []}) => [
  'With it:',
  if (own != null) "- The person's own words: ${jsonEncode(own)}",
  if (allow != null) '- Allowed: $allow',
  if (share) '- Conversation: read(from: "share/x1@k3f9a") shows what is said there',
  ...files,
].join('\n');

int _seq = 0;

UserChatItem _in(String text) => UserChatItem(
  seq: ++_seq,
  time: DateTime.utc(2026, 12, 16, 10, _seq),
  text: text,
  images: const [],
  files: const [],
  requestId: 'peer-$_seq-x',
);

UserChatItem _ask(String who, String text, [String? block]) => _in(
  'a$_seq from $who, another agent working for the same person:\n\n$text\n\n${block == null ? '' : '$block\n\n'}$_how',
);

AssistantChatItem _says(String text) => AssistantChatItem(id: 'a${++_seq}', seq: _seq, text: text, reasoning: '');

ToolChatItem _tool(String name, Map<String, Object?> args, [String? result]) => ToolChatItem(
  callId: 'c${++_seq}',
  name: name,
  arguments: jsonEncode(args),
  status: result == null ? ToolStatus.running : ToolStatus.succeeded,
  resultParts: [if (result != null) TextPart(result)],
);

const _long =
    '把两台电脑上的安装包都重新打一遍，Windows 和 Mac 都要，装上以后先自己点一圈：登录、建群、发文件、断网重连，'
    '每一步都截图。别动线上的版本，也不要发布，等我看过再说。\n'
    '另外上次那个图标发虚的问题顺便看一下，如果只是尺寸不对就直接换掉。';

final _scenes = <String, List<ChatItem> Function()>{
  'received': () => [
    _ask(
      'Codex (codex/s1@k3f9a)',
      '我这边只剩 Mac 的包没打，签名证书在你那台上。打好后把路径发我。',
      _with(own: '两台电脑的安装包今天都打出来，先别发布', allow: _change, share: true),
    ),
    _says('收到，我先看证书。'),
    _ask(
      'DSH (dsh/s2@k3f9a)',
      '图标我换过一版，麻烦核对尺寸。',
      _with(own: _long, allow: _look, share: true, files: [_file('app_icon.png', 'image/png', 48200)]),
    ),
    _ask('Antigravity (acp:agy/s3@k3f9a)', '检查通过了，可以合并。', _with(allow: _publish)),
    _ask('Codex (codex/s1@k3f9a)', '好', _with(own: '行，就这样', allow: _look)),
    _ask('Claude Agent (claude/s4)', '超时时间设成 15 秒合适吗？'),
  ],
  'files': () => [
    _in(
      'A note from Codex (codex/s1@k3f9a):\n三个包都在这里，日志一起带上。\n\n${_with(files: [_file('dsh-go-2.5.0-macos-arm64-developer-id-notarized-universal.dmg', 'application/x-apple-diskimage', 19 * 1024 * 1024), _file('登录流程回归测试记录（第三轮，含断网重连与多设备切换的全部截图）.pdf', 'application/pdf', 3 * 1024 * 1024 + 200000), _file('build.log', 'text/plain', 20480)])}',
    ),
    _in('DSH (dsh/s2@k3f9a) answered a3:\n\n改好了，差异在附件里。\n\n${_with(files: [_file('icon.diff', 'text/x-diff', 812)])}'),
    _ask(
      'Codex (codex/s1@k3f9a)',
      '按这份表格核对一下端口。',
      _with(own: '端口别写错', share: true, files: [_file('ports.xlsx', 'application/vnd.ms-excel', 9100)]),
    ),
  ],
  'sent': () => [
    _tool('peers_send', {
      'to': 'codex@k3f9a',
      'message': '你那边有 Xcode，帮我打 Mac 的包，打完装一遍。',
      'quote': '两台电脑的安装包今天都打出来，先别发布',
      'allow': 'change',
      'share': true,
      'files': ['/work/release/build-notes-for-macos-packaging-and-notarization.md'],
    }, 'a1 is with Codex (codex/s1@k3f9a). Call wait if you need the answer now.'),
    _tool(
      'peers_wait',
      {},
      'While you wait, you are asked:\n\n'
          'a2 from Codex (codex/s1@k3f9a), another agent working for the same person:\n\n'
          '证书有两张，用哪张？\n\n'
          '${_with(own: '用公司的证书', allow: _look, share: true, files: [_file('certs.txt', 'text/plain', 640)])}\n\n'
          'Answer with send(reply_to: "a2") before you go on.',
    ),
    _tool('peers_send', {'reply_to': 'a2', 'message': '用 Developer ID 那张。'}, 'a2 is answered, back to Codex.'),
    _tool('peers_send', {
      'to': 'codex/s1@k3f9a',
      'message': '包名跟上次一致。',
      'allow': 'publish',
      'expect_reply': false,
    }, 'Left for Codex (codex/s1@k3f9a); it will see it when it next works.'),
    _tool('peers_wait', {'seconds': 60}),
  ],
  'calls': () => [
    _tool('peers_later', {
      'when': {'at': '2026-12-17T09:00:00+08:00'},
      'message': '跑一遍回归，把结果发我',
    }, 'l1'),
    _says('定好了。'),
    _tool('peers_later', {'tell': 'build-done'}, 'told'),
    _says('已经通知。'),
    _tool('peers_later', {'cancel': 'l1'}, 'l1 is cancelled'),
    _says('取消了。'),
    _tool('peers_read', {'from': 'share/x1@k3f9a'}, '#1 person: hi'),
    _says('看过了。'),
  ],
};

void main() {
  group('peer with gallery', skip: _out == null ? 'set DSH_PEER_WITH_OUT=<folder> to render the PNGs' : false, () {
    setUpAll(() async {
      await loadTestFonts();
      Directory(_out!).createSync(recursive: true);
    });

    for (final brightness in Brightness.values) {
      for (final scale in [1.0, 1.3]) {
        for (final MapEntry(key: scene, value: items) in _scenes.entries) {
          final name = '$scene-${brightness.name}${scale == 1 ? '' : '-large'}';
          Future<void> shoot(WidgetTester tester, {bool open = false}) async {
            tester.view
              ..devicePixelRatio = 2
              ..physicalSize = Size(
                720,
                (scene == 'calls'
                        ? 900
                        : open
                        ? 2200
                        : 2000) *
                    (scale == 1 ? 1 : 1.4),
              );
            addTearDown(tester.view.reset);
            final key = GlobalKey();
            await tester.pumpWidget(
              RepaintBoundary(
                key: key,
                child: testApp(
                  Scaffold(
                    body: MediaQuery.withClampedTextScaling(
                      minScaleFactor: scale,
                      maxScaleFactor: scale,
                      child: AgentChatList(
                        items: items(),
                        turns: const [],
                        running: scene == 'sent',
                        scrollable: false,
                        topPadding: 12,
                        bottomPadding: 20,
                      ),
                    ),
                  ),
                  brightness: brightness,
                  overrides: [
                    nativeBridgeProvider.overrideWithValue(null),
                    settingsProvider.overrideWith(_Settings.new),
                    agentChatProvider.overrideWith(_Chat.new),
                    handedFileProvider.overrideWith((ref, id) => null),
                    hiveNearProvider.overrideWithValue(HiveModel.of(const [])),
                  ],
                ),
              ),
            );
            for (var i = 0; i < 30; i++) {
              await tester.pump(const Duration(milliseconds: 40));
            }
            if (open) {
              await tester.tap(find.textContaining('把两台电脑上的安装包'));
              for (var i = 0; i < 20; i++) {
                await tester.pump(const Duration(milliseconds: 40));
              }
            }
            final boundary = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            await tester.runAsync(() async {
              final image = await boundary.toImage(pixelRatio: 2);
              final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
              image.dispose();
              File('$_out/$name${open ? '-open' : ''}.png').writeAsBytesSync(bytes!.buffer.asUint8List());
            });
            expect(tester.takeException(), isNull);
          }

          testWidgets(name, shoot);
          if (scene == 'received' && scale == 1) testWidgets('$name open', (tester) => shoot(tester, open: true));
        }
      }
    }
  });
}
