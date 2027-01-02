// What a device is and what its agents settled on for later, as another device's Host tells it.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:dsh_client/src/hive/node.dart';
import 'package:test/test.dart';

class _Socket extends StreamView<dynamic> implements WebSocket {
  _Socket(HiveNode node, List<Object?> asked) : this._(node, asked, StreamController<dynamic>());
  _Socket._(this.node, this.asked, this.incoming) : super(incoming.stream);

  final HiveNode node;
  final List<Object?> asked;
  final StreamController<dynamic> incoming;
  HiveLink? link;

  void send(Object? message) => incoming.isClosed ? null : incoming.add(jsonEncode(message));

  @override
  void add(dynamic data) {
    final message = jsonDecode(data as String);
    if (message is List<Object?>) return link!.receive(message);
    final request = message as Map<String, Object?>, op = request['op'];
    send({
      'id': request['id'],
      'ok': true,
      'result': op == 'link' ? {'v': 1, 'node': node.id} : <String, Object?>{},
    });
    if (op == 'link') {
      link = node.link(request['node']! as String, send);
    } else {
      asked.add({...request}..remove('id'));
    }
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    link?.down();
    unawaited(incoming.close());
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late HiveNode node;
  late HiveWatch watch;
  final asked = <Object?>[];
  setUp(() {
    asked.clear();
    node = HiveNode('host-1');
    watch = HiveWatch(AgentChannel(() async => _Socket(node, asked)));
  });
  tearDown(() => watch.dispose());

  var said = 0;
  void here([Object? card]) => node.append(
    'hive',
    {
      'here': {'id': 'pc', 'name': 'study ${++said}', 'card': ?card},
    },
    {'k': 'here', 'x': 'here'},
  );
  void later(Map<String, Object?> body) =>
      node.append('hive', {'later': body}, {'k': 'l/${body['id']}', 'x': 'l/${body['id']}'});

  /// The view once all told so far is in.
  Future<HiveHostView> seen() async {
    final name = 'study $said';
    return watch.view.name == name
        ? watch.view
        : await watch.changes.firstWhere((view) => view.name == name).timeout(const Duration(seconds: 5));
  }

  Map<String, Object?> plain(String id, [Map<String, Object?> more = const {}]) => {
    'id': id,
    'when': {'at': '2026-08-02T01:00:00.000Z'},
    'to': 'codex@k3',
    'toLabel': 'Codex',
    'text': 'look at the build',
    'state': 'waiting',
    'by': 'claude/1',
    'byLabel': 'Claude',
    'time': 5,
    'changed': 6,
    ...more,
  };

  test('an older Host tells of neither', () async {
    here();
    await watch.start();
    final view = await seen();
    expect(view.card, isNull);
    expect(view.later, isEmpty);
  });

  test('a card, and one where nothing is as it should be', () async {
    here({
      'os': 'macOS 27.0',
      'arch': 'arm64',
      'cores': 8,
      'memoryGb': 24,
      'tools': {'node': '26.15.1'},
      'builds': ['web', 'ios'],
    });
    await watch.start();
    final card = (await seen()).card!;
    expect((card.os, card.arch, card.cores, card.memoryGb), ('macOS 27.0', 'arm64', 8, 24));
    expect(card.tools, {'node': '26.15.1'});
    expect(card.builds, ['web', 'ios']);

    here({
      'os': 'mac\u202eOS\n${'x' * 90}',
      'arch': 7,
      'cores': -1,
      'memoryGb': 'lots',
      'tools': {'node': 26, for (var i = 0; i < 99; i++) 't$i': '1'},
      'builds': ['web', 3, 'web', for (var i = 0; i < 99; i++) 'b$i'],
    });
    final odd = (await seen()).card!;
    expect(odd.os, startsWith('macOS x'));
    expect(odd.os, hasLength(40));
    expect((odd.arch, odd.cores, odd.memoryGb), (null, null, null));
    expect(odd.tools, hasLength(16));
    expect(odd.tools, isNot(contains('node')));
    expect(odd.builds.take(2), ['web', 'b0']);
    expect(odd.builds, hasLength(12));

    here(['not a card']);
    expect((await seen()).card, isNull);
    here({'os': 4});
    expect((await seen()).card, isNull);
  });

  test('what is for later: each kind of when, its latest state, and gone', () async {
    later(plain('a'));
    later(
      plain('b', {
        'when': {'after': 'codex/x@k3', 'label': 'Codex'},
      }),
    );
    later(
      plain('c', {
        'when': {'event': 'ci.green'},
      }),
    );
    later(plain('a', {'state': 'failed', 'changed': 9, 'why': 'gone'}));
    here();
    await watch.start();
    final kept = {for (final each in (await seen()).later) each.id: each};
    final a = kept['a']!, b = kept['b']!, c = kept['c']!;
    expect(a.at, DateTime.utc(2026, 8, 2, 1).millisecondsSinceEpoch);
    expect((a.to, a.toLabel, a.by, a.byLabel), ('codex@k3', 'Codex', 'claude/1', 'Claude'));
    expect((a.state, a.why, a.time, a.changed), (HiveLaterState.failed, 'gone', 5, 9));
    expect((b.after, b.afterLabel, b.at, b.event), ('codex/x@k3', 'Codex', null, null));
    expect((c.event, c.after), ('ci.green', null));
    later({'id': 'a', 'gone': true});
    here();
    expect((await seen()).later.map((each) => each.id), unorderedEquals(['b', 'c']));
  });

  test('one that cannot be read is left out; long words and long lists are cut', () async {
    later(plain('no text', {'text': 4}));
    later(plain('no state', {'state': 'dreaming'}));
    later(plain('no one', {'to': null}));
    later(
      plain('odd when', {
        'when': 'soon',
        'text': 'y' * 9000,
        'toLabel': ['x'],
      }),
    );
    for (var i = 0; i < 250; i++) {
      later(plain('done$i', {'state': 'done'}));
    }
    here();
    await watch.start();
    final kept = (await seen()).later;
    expect(kept, hasLength(200));
    // What still waits is not what gives way.
    final odd = kept.singleWhere((each) => each.id == 'odd when');
    expect((odd.at, odd.after, odd.event, odd.toLabel), (null, null, null, ''));
    expect(odd.text, hasLength(2000));
    expect(kept.where((each) => each.id.startsWith('no ')), isEmpty);
  });

  test('however many are still to come, all of them stay', () async {
    for (var i = 0; i < 230; i++) {
      later(plain('wait$i', {}));
    }
    later(plain('over', {'state': 'done'}));
    here();
    await watch.start();
    expect((await seen()).later.map((each) => each.id), [for (var i = 0; i < 230; i++) 'wait$i']);
  });

  test('taken back under its own name: a request has an id already', () async {
    here();
    await watch.start();
    await watch.cancelLater('l7');
    expect(asked, [
      {'op': 'later-cancel', 'later': 'l7'},
    ]);
  });
}
