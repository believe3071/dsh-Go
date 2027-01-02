// What an agent can be set up with, read from the Host that runs it: over that device's own connection, or
// through the Host that reaches it.
import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart' show agentBackendsRefreshProvider;
import 'package:dsh_app/state/hive_model_menu.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'hive_sample.dart' show hiveSession;

typedef _Answer = Future<Object?> Function(Map<String, Object?> request);

/// A Host's side of `model-menu`, answering as [answer] does now.
class _Host extends DshCarrier {
  final asked = <Map<String, Object?>>[];
  _Answer answer = (_) async => _menu('gpt-x');

  @override
  String get kind => 'remote-test';
  @override
  DshTracer? get tracer => null;
  @override
  Future<RpcResult> call(String endpoint, Map<String, Object?> args, {Duration? timeout}) async {
    final request = (args['request']! as Map).cast<String, Object?>();
    asked.add(request);
    try {
      return RpcOk({'ok': true, 'result': await answer(request)});
    } on DshRemoteException catch (error) {
      return RpcOk({
        'ok': false,
        'error': {'code': error.code, 'message': error.message},
      });
    }
  }

  @override
  Future<DshMuxLink> openLink(MuxOptions options) => Future.error(const DshTransportException('no mux'));
  @override
  Future<void> close() async {}
}

/// The real request path on a channel to [host]; only the link's state is set by hand.
class _Watch implements HiveWatch {
  _Watch(this.client);

  final DshClient client;
  @override
  bool connectionLost = false;
  @override
  Future<AgentSessionCapabilities?> discoverModelMenu(String agent, {bool refresh = false, String lang = 'zh'}) =>
      client.openAgentChannel().discoverModelMenu(agent, refresh: refresh, lang: lang);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Sources extends Notifier<List<HiveSource>> {
  @override
  List<HiveSource> build() => const [];
  void set(List<HiveSource> next) => state = next;
}

Map<String, Object?> _menu(String model) => {
  'models': {
    'options': [
      {
        'id': model,
        'label': model.toUpperCase(),
        'efforts': [
          {'id': 'low', 'label': 'Low'},
        ],
      },
      {'id': 'plain', 'label': 'Plain', 'efforts': <Object?>[]},
      {'id': 'silent', 'label': 'Silent'},
    ],
  },
  'modes': {
    'options': [
      {'id': 'auto', 'label': 'Auto'},
    ],
  },
  'effort': {
    'levels': [
      {'id': 'high', 'label': 'High'},
    ],
  },
};

const _pc = HostRef.computer('pc');
const _far = HostRef.computer('far');

void main() {
  late _Host host;
  late DshClient client;
  late _Watch watch;
  late ProviderContainer container;
  final sources = NotifierProvider<_Sources, List<HiveSource>>(_Sources.new);

  /// The computer, and a device only that computer reaches.
  List<HiveSource> here({bool far = true, bool busy = false}) => [
    HiveSource(
      host: _pc,
      name: 'PC',
      phone: false,
      client: client,
      watch: watch,
      view: HiveHostView(
        id: 'pc-id',
        name: 'PC',
        agents: const [(id: 'codex', label: 'Codex')],
        sessions: [hiveSession('codex/1', busy: busy)],
        rooms: const {},
        talk: const [],
      ),
    ),
    if (far)
      HiveSource(
        host: _far,
        name: 'Far',
        phone: false,
        direct: false,
        watch: watch,
        view: const HiveHostView(
          id: 'far-id',
          name: 'Far',
          agents: [(id: 'claude', label: 'Claude')],
          sessions: [],
          rooms: {},
          talk: [],
        ),
      ),
  ];

  setUp(() {
    host = _Host();
    client = DshClient.withCarrier(host);
    watch = _Watch(client);
    container = ProviderContainer(overrides: [hiveSourcesProvider.overrideWith((ref) => ref.watch(sources))]);
    container.read(sources.notifier).set(here());
    addTearDown(client.close);
    addTearDown(container.dispose);
  });

  ProviderSubscription<AsyncValue<HiveModelMenu?>> open(HiveMenuTarget target) =>
      container.listen(hiveModelMenuProvider(target), (_, _) {});
  const codex = (host: _pc, agent: 'codex'), claude = (host: _far, agent: 'claude');

  test('a device of its own is asked directly, one behind a Host through that Host', () async {
    open(codex);
    open(claude);
    final menu = (await container.read(hiveModelMenuProvider(codex).future))!;
    expect(
      [for (final m in menu.models) (m.id, m.label)],
      [('gpt-x', 'GPT-X'), ('plain', 'Plain'), ('silent', 'Silent')],
    );
    expect([for (final m in menu.models) m.efforts?.length], [1, 0, null]);
    expect((menu.efforts.single.id, menu.modes.single.id), ('high', 'auto'));
    expect(await container.read(hiveModelMenuProvider(claude).future), isNotNull);
    expect(
      [for (final each in host.asked) (each['op'], each['backend'], each['discover'], each['refresh'])],
      [('model-menu', 'codex', true, null), ('model-menu', 'claude@far-id', true, null)],
    );
  });

  for (final code in ['login-required', 'not-installed', 'model-list-timeout', 'model-list-failed']) {
    test('$code is an error the page can word, and is not tried again by itself', () async {
      host.answer = (_) async => throw DshRemoteException(code, 'why');
      final menu = open(claude);
      await expectLater(
        container.read(hiveModelMenuProvider(claude).future),
        throwsA(isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-backends/$code')),
      );
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(menu.read().hasError, isTrue);
      expect(host.asked, hasLength(1));
    });
  }

  test('a Host or device too old to list, or away, is no error', () async {
    final answers = <_Answer>[
      (_) async => <String, Object?>{},
      for (final code in ['unsupported', 'device-away', 'unknown-op']) (_) async => throw DshRemoteException(code, ''),
    ];
    final menu = open(claude);
    for (final answer in answers) {
      host.answer = answer;
      await container.read(hiveModelMenuProvider(claude).notifier).refresh();
      expect(menu.read(), isA<AsyncData<HiveModelMenu?>>().having((d) => d.value, 'value', null));
    }
  });

  test('news of the hive does not ask again', () async {
    final menu = open(codex);
    await container.read(hiveModelMenuProvider(codex).future);
    for (final busy in [true, false, true]) {
      container.read(sources.notifier).set(here(busy: busy));
      await container.pump();
      expect(menu.read().isLoading, isFalse);
    }
    expect(host.asked, hasLength(1));
  });

  test('another account on the same connection asks again', () async {
    open(codex);
    await container.read(hiveModelMenuProvider(codex).future);
    host.answer = (_) async => _menu('other-account');
    // What a change of credentials does: a new watch over the client there was.
    watch = _Watch(client);
    container.read(sources.notifier).set(here());
    expect((await container.read(hiveModelMenuProvider(codex).future))!.models.first.id, 'other-account');
    expect(host.asked, hasLength(2));
  });

  test('a refresh keeps the list until the answer, and through a failure', () async {
    final menu = open(codex);
    await container.read(hiveModelMenuProvider(codex).future);
    final reply = Completer<Object?>();
    host.answer = (_) => reply.future;
    final asking = container.read(hiveModelMenuProvider(codex).notifier).refresh();
    await container.pump();
    expect((menu.read().isLoading, menu.read().value?.models.first.id), (true, 'gpt-x'));
    expect(host.asked.last['refresh'], isTrue);
    reply.complete(_menu('gpt-y'));
    await asking;
    expect((menu.read().isLoading, menu.read().value?.models.first.id), (false, 'gpt-y'));

    for (final failure in const [DshRemoteException('model-list-failed', ''), DshTransportException('dropped')]) {
      host.answer = (_) async => throw failure;
      await container.read(hiveModelMenuProvider(codex).notifier).refresh();
      expect(
        menu.read().error,
        isA<DshRemoteException>().having((e) => e.code, 'code', 'agent-backends/model-list-failed'),
      );
      expect(menu.read().value?.models.first.id, 'gpt-y');
    }
  });

  test('a device that goes away while asked ends the wait, and is asked when it is back', () async {
    host.answer = (_) => Completer<Object?>().future;
    final menu = open(claude);
    await container.pump();
    expect(menu.read().isLoading, isTrue);
    container.read(sources.notifier).set(here(far: false));
    expect(await container.read(hiveModelMenuProvider(claude).future), isNull);

    host.answer = (_) async => _menu('opus');
    container.read(sources.notifier).set(here());
    expect((await container.read(hiveModelMenuProvider(claude).future))!.models.first.id, 'opus');

    // The link to the Host in between dropped: what the hive shows is its last snapshot.
    watch.connectionLost = true;
    container.read(sources.notifier).set(here());
    expect(await container.read(hiveModelMenuProvider(claude).future), isNull);
    expect(host.asked, hasLength(2));
  });

  test('a channel switch asks again without forcing it: the Host remembers by channel', () async {
    open(codex);
    await container.read(hiveModelMenuProvider(codex).future);
    host.answer = (_) async => _menu('relay-model');
    container.read(agentBackendsRefreshProvider.notifier).refresh();
    expect((await container.read(hiveModelMenuProvider(codex).future))!.models.first.id, 'relay-model');
    expect(host.asked.last.containsKey('refresh'), isFalse);
  });
}
