// 「空闲多久后结束」 offers 「永不」; a Host from before that choice refuses the number, and the page says to update it.
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/agent_backend_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/ui/remote/agent_live_card.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';

import '../chat/support/harness.dart';

class _Carrier extends DshCarrier {
  _Carrier({required this.old});
  final bool old;
  int idle = 30;

  @override
  String get kind => 'fake';
  @override
  DshTracer? get tracer => null;
  @override
  bool allowsEndpoint(String endpoint) => true;

  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final asked = (args['request']! as Map)['idleMinutes'] as int?;
    if (old && asked == AgentHostSettings.neverIdle) {
      return const RpcOk({
        'ok': false,
        'error': {'code': 'bad-request', 'message': 'idleMinutes must be 0, 5, 10, 30 or 60'},
      });
    }
    idle = asked ?? idle;
    return RpcOk({
      'ok': true,
      'result': {'idleMinutes': idle, 'maxLive': 4},
    });
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => throw UnimplementedError();
  @override
  Future<void> close() async {}
}

void main() {
  for (final old in [false, true]) {
    testWidgets('an idle conversation can be kept for good (older Host: $old)', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(280, 800);
      addTearDown(tester.view.reset);
      final carrier = _Carrier(old: old), client = DshClient.withCarrier(carrier);
      const live = AgentLiveSession(key: 'codex/one', backendId: 'codex', sessionId: 'one', cwd: '/w', status: 'idle');
      await tester.pumpWidget(
        testApp(
          Scaffold(
            body: ListView(
              children: [
                AgentLiveCard(live: const [live], labelOf: (id) => id),
                const AgentHostLimitsCard(),
              ],
            ),
          ),
          overrides: [
            agentBackendsConnectionProvider.overrideWithValue(HostConnection(client: client, isLocal: false)),
          ],
        ),
      );
      await pumpFrames(tester);
      expect(find.text(appL10n.agentLiveNote), findsOneWidget);

      await tester.tap(find.text(appL10n.agentLimitsIdle));
      await pumpFrames(tester, 24);
      // The catch in 「永不」 is read whole on a narrow phone.
      final hint = find.text(appL10n.agentLimitsIdleNeverHint);
      await tester.ensureVisible(hint);
      await pumpFrames(tester);
      expect(tester.renderObject<RenderParagraph>(hint).didExceedMaxLines, isFalse);
      await tester.tap(find.text(appL10n.agentLimitsIdleNever));
      await pumpFrames(tester, 24);

      expect(carrier.idle, old ? 30 : AgentHostSettings.neverIdle);
      expect(find.text(appL10n.agentLimitsIdleNever), old ? findsNothing : findsOneWidget);
      // 「空闲一阵会自动结束」 is no longer true once it is never.
      expect(find.text(appL10n.agentLiveNote), old ? findsOneWidget : findsNothing);
      expect(find.textContaining(appL10n.agentLimitsIdleNeverUnsupported), old ? findsOneWidget : findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(seconds: 5));
      await client.close();
    });
  }
}
