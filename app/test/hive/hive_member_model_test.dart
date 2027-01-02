// Setting up a Hive member: the model is picked from what its device lists, with every way that
// can fail said in words, the thinking levels are the model's own, and what the sheet shows is
// what it sends. Drafts, live adds and live edits.

import 'dart:async';

import 'package:dsh_app/state/agent_backend_state.dart' show agentNewChatCwdProvider;
import 'package:dsh_app/state/hive_model_menu.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/state/models_state.dart';
import 'package:dsh_app/state/risk_notice_store.dart';
import 'package:dsh_app/state/settings_state.dart';
import 'package:dsh_app/ui/common/segmented_pill.dart';
import 'package:dsh_app/ui/hive/hive_member_config_sheet.dart';
import 'package:dsh_app/ui/hive/hive_menu.dart';
import 'package:dsh_app/ui/hive/hive_page.dart' show HivePage, hiveClockProvider;
import 'package:dsh_app/ui/hive/room_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'hive_menu_fake.dart';
import 'hive_sample.dart' show hiveNow;

class _Risks implements RiskNoticeStore {
  @override
  Future<bool> silenced(String id) async => true;

  @override
  Future<void> silence(String id) async {}
}

class _Settings extends SettingsController {
  @override
  AppSettings build() => const AppSettings(loaded: true, hiveAcross: true);
}

class _Host extends ActiveHostController {
  @override
  HostRef build() => const HostRef.ssh('pc');
}

class _Watch extends HiveWatch {
  _Watch(HiveHostView initial) : super(AgentChannel(() => throw const DshClosedException('test'))) {
    view = initial;
  }

  final added = <RoomMemberSpec>[];
  final opened = <RoomMemberSpec>[];
  final saved = <({String? model, bool clearModel, String? effort, bool clearEffort, String? mode})>[];

  @override
  Future<List<RoomSeat>> addSeat(String room, List<RoomMemberSpec> members) async {
    added.addAll(members);
    return const [];
  }

  @override
  Future<String> openRoom({
    required String text,
    List<String> agents = const [],
    List<RoomMemberSpec>? members,
    String? title,
    String? cwd,
    Map<String, String> folders = const {},
    Map<String, String> modes = const {},
    bool each = false,
    List<String> first = const [],
  }) async {
    opened.addAll(members!);
    return 'r-new';
  }

  @override
  Future<HiveSeatConfigResult> configureSeat(
    String room,
    String seat, {
    String? name,
    bool clearName = false,
    String? model,
    bool clearModel = false,
    String? effort,
    bool clearEffort = false,
    String? cwd,
    bool clearCwd = false,
    String? mode,
    bool clearMode = false,
    String? agent,
    String? session,
    bool? reset,
  }) async {
    saved.add((model: model, clearModel: clearModel, effort: effort, clearEffort: clearEffort, mode: mode));
    return (seat: null, reset: false);
  }
}

typedef _Read = Future<HiveModelMenu?> Function(HiveMenuTarget target, int asked);

Finder _key(String key) => find.byKey(ValueKey(key));
Finder _card(String id) => _key('member-config-model-$id');
final _row = _key('member-config-model'), _pill = _key('member-config-effort-pill');

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.ensureVisible(target);
  await tester.pump(const Duration(milliseconds: 100));
  await tester.tap(target);
  await pumpFrames(tester);
}

List<String> _levels(WidgetTester tester) => [
  for (final segment in tester.widget<SegmentedPill<String?>>(_pill).segments) segment.label,
];

/// The room's host with Codex in the room, and the sheet [open] brings up over it.
Future<({_Watch watch, Future<Object?> result})> _sheet(
  WidgetTester tester,
  _Read read, {
  _How how = _How.liveEdit,
  List<({String id, String label})> agents = const [(id: 'codex', label: 'Codex'), (id: 'claude', label: 'Claude')],
  String agent = 'codex',
  String? model,
  String? effort,
  Map<String, String> modes = const {},
  bool away = false,
}) async {
  final log = RoomLog();
  for (final (index, body) in [
    {
      'by': 'you',
      'open': {'title': '群', 'cwd': '/work/app'},
    },
    {
      'by': 'you',
      'seat': {
        'id': 's',
        'agent': agent,
        'node': 'pc',
        'label': agent,
        'name': '雪松',
        'model': ?model,
        'effort': ?effort,
      },
    },
  ].indexed) {
    log.know(
      RoomRecord.fromJson({
        'id': '${index + 1}.pc.${index + 1}',
        'at': [index + 1, 'pc'],
        'time': hiveNow,
        ...body,
      }, host: () => 'pc')!,
    );
  }
  final view = HiveHostView(
    id: 'pc',
    name: '书房电脑',
    agents: agents,
    sessions: const [],
    rooms: {'r1': log},
    talk: const [],
  );
  final watch = _Watch(view);
  final source = HiveSource(
    host: const HostRef.ssh('pc'),
    name: '书房电脑',
    phone: false,
    view: view,
    watch: watch,
    defaultModes: modes,
  );
  final hive = HiveModel.of([source]), room = hive.room('r1')!;
  await tester.pumpWidget(
    testApp(
      overrides: [
        activeHostProvider.overrideWith(_Host.new),
        settingsProvider.overrideWith(_Settings.new),
        riskNoticeStoreProvider.overrideWithValue(_Risks()),
        modelCatalogProvider.overrideWith((ref) async => testCatalog),
        fakeHiveMenus(read),
        hiveSourcesProvider.overrideWith((ref) => [if (!away) source]),
      ],
      const Scaffold(),
    ),
  );
  final context = tester.element(find.byType(Scaffold));
  final result = switch (how) {
    _How.liveAdd => showAddHiveMemberSheet(context, room: room, model: hive),
    _How.liveEdit => showConfigureHiveMemberSheet(
      context,
      room: room,
      model: hive,
      seat: room.view.seats['s']!,
      cell: hive.who(room.cells['s'])!,
    ),
    _How.draft => showDraftHiveMemberSheet(context, devices: [source], across: true),
  };
  await pumpFrames(tester);
  return (watch: watch, result: result);
}

enum _How { liveAdd, liveEdit, draft }

void main() {
  setUpAll(loadTestFonts);
  setUp(() => SharedPreferences.setMockInitialValues({}));

  testWidgets('a slow list says so and turns into cards; nothing to type stands open', (tester) async {
    usePhoneView(tester);
    final answer = Completer<HiveModelMenu?>();
    final s = await _sheet(tester, (_, _) => answer.future);
    expect(find.text('由它自己决定'), findsOneWidget);
    expect(_pill, findsNothing);
    await _tap(tester, _row);
    expect(find.text('正在读取模型，第一次可能要等一会儿'), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    answer.complete(codexMenu);
    await pumpFrames(tester);
    expect(find.textContaining('正在读取模型'), findsNothing);
    await _tap(tester, _card('gpt-5.4'));
    expect(_levels(tester), ['默认', '低', '高', '超高']);
    await _tap(tester, find.descendant(of: _pill, matching: find.text('超高')));
    await _tap(tester, _key('member-config-submit'));
    expect((s.watch.saved.single.model, s.watch.saved.single.effort), ('gpt-5.4', 'xhigh'));
    expect(s.watch.saved.single.mode, isNull);
  });

  for (final (code, text) in [
    ('agent-backends/model-list-timeout', '没能读到模型清单'),
    ('agent-backends/login-required', 'Codex 在这台设备上还没登录，登录后再试'),
    ('agent-backends/not-installed', '这台设备上没找到 Codex，装好后再试'),
  ]) {
    testWidgets('$code is told in words and can be tried again', (tester) async {
      usePhoneView(tester);
      var works = false;
      await _sheet(tester, (_, _) async => works ? codexMenu : throw DshRemoteException(code, 'no'));
      await _tap(tester, _row);
      expect(find.text(text), findsOneWidget);
      works = true;
      await _tap(tester, _key('hive-model-retry'));
      expect(find.text(text), findsNothing);
      expect(_card('gpt-5.4-mini'), findsOneWidget);
    });
  }

  testWidgets('a device that cannot list them says so, and another model can still be written', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => null, how: _How.liveAdd);
    await _tap(tester, _row);
    expect(find.text('这台设备版本太旧，更新后才能选模型'), findsOneWidget);
    expect(_key('hive-model-retry'), findsNothing);
    expect(find.byTooltip('刷新可用模型'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await _tap(tester, find.text('填写其他模型'));
    await tester.enterText(find.byType(TextField), 'my-model');
    await _tap(tester, find.widgetWithText(FilledButton, '保存'));
    expect(find.descendant(of: _row, matching: find.text('my-model')), findsOneWidget);
    expect(_pill, findsNothing, reason: 'nobody knows its levels');
    await _tap(tester, _key('member-config-submit'));
    expect((s.watch.added.single.agent, s.watch.added.single.model), ('codex', 'my-model'));
  });

  testWidgets('a device that left says so', (tester) async {
    usePhoneView(tester);
    await _sheet(tester, (_, _) async => null, how: _How.liveAdd, away: true);
    await _tap(tester, _row);
    expect(find.text('这台设备没连上，连上后才能选模型'), findsOneWidget);
  });

  testWidgets('a saved model that is not listed stays the pick', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => codexMenu, model: 'gpt-4.9-old', effort: 'high');
    expect(find.descendant(of: _row, matching: find.text('gpt-4.9-old')), findsOneWidget);
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, 'high');
    await _tap(tester, _row);
    expect(tester.getSemantics(_card('current')), isSemantics(isSelected: true, label: 'gpt-4.9-old，不在现在的清单里'));
    await _tap(tester, _card('current'));
    await _tap(tester, _key('member-config-submit'));
    expect(s.watch.saved, isEmpty);
  });

  testWidgets('a model nobody knows the levels of keeps the one chosen, in sight', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => codexMenu, model: 'gpt-5.4', effort: 'xhigh');
    await _tap(tester, _row);
    await _tap(tester, _key('hive-model-other'));
    await tester.enterText(find.byType(TextField), 'my-model');
    await _tap(tester, find.widgetWithText(FilledButton, '保存').last);
    expect(_levels(tester), ['默认', '超高']);
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, 'xhigh');
    // The default is not named here either.
    await _tap(tester, _row);
    await _tap(tester, _card('default'));
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, 'xhigh');
    await _tap(tester, _key('member-config-submit'));
    final saved = s.watch.saved.single;
    expect((saved.clearModel, saved.effort, saved.clearEffort), (true, null, false));
  });

  testWidgets('a list that arrives while a model is being written still drops a level it lacks', (tester) async {
    usePhoneView(tester);
    final answer = Completer<HiveModelMenu?>();
    final s = await _sheet(tester, (_, _) => answer.future, model: 'gpt-5.4', effort: 'high');
    await _tap(tester, _row);
    await _tap(tester, _key('hive-model-other'));
    await tester.enterText(find.byType(TextField), 'gpt-5.4-image');
    answer.complete(codexMenu);
    await pumpFrames(tester);
    await _tap(tester, find.widgetWithText(FilledButton, '保存').last);
    expect(_pill, findsNothing);
    await _tap(tester, _key('member-config-submit'));
    expect((s.watch.saved.single.model, s.watch.saved.single.clearEffort), ('gpt-5.4-image', true));
  });

  testWidgets('an agent that answers it has no models is not given the ones of an earlier chat', (tester) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({
      'agent_defaults.ssh.pc.codex': '{"learned":true,"models":[{"id":"old-account","label":"Old Account"}]}',
    });
    await _sheet(tester, (_, _) async => const HiveModelMenu());
    await _tap(tester, _row);
    expect(find.text('Codex 没有可选模型，用它自己的设置'), findsOneWidget);
    expect(_card('old-account'), findsNothing);
  });

  testWidgets('a model and its level are picked with the keyboard alone', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => codexMenu);
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await pumpFrames(tester);
    }

    Future<void> tabTo(Finder target) async {
      for (var i = 0; i < 20; i++) {
        final at = FocusManager.instance.primaryFocus!.context!;
        final here = find.descendant(of: target, matching: find.byElementPredicate((e) => e == at));
        if (here.evaluate().isNotEmpty) return;
        await press(LogicalKeyboardKey.tab);
      }
      fail('Tab does not reach $target');
    }

    await tabTo(_row);
    await press(LogicalKeyboardKey.enter);
    await tabTo(_card('gpt-5.4'));
    await press(LogicalKeyboardKey.enter);
    expect(find.descendant(of: _row, matching: find.text('GPT-5.4')), findsOneWidget);
    await tabTo(_pill);
    await press(LogicalKeyboardKey.arrowRight);
    await press(LogicalKeyboardKey.space);
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, 'low');
    await _tap(tester, _key('member-config-submit'));
    expect((s.watch.saved.single.model, s.watch.saved.single.effort), ('gpt-5.4', 'low'));
  });

  testWidgets('another model drops a level it does not have; one without levels has no such control', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => codexMenu, model: 'gpt-5.4', effort: 'xhigh');
    await _tap(tester, _row);
    await _tap(tester, _card('gpt-5.4-mini'));
    expect(_levels(tester), ['默认', '低', '高']);
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, isNull);
    await _tap(tester, find.descendant(of: _pill, matching: find.text('低')));
    await _tap(tester, _row);
    await _tap(tester, _card('gpt-5.4'));
    expect(tester.widget<SegmentedPill<String?>>(_pill).selected, 'low', reason: 'it has that one too');
    await _tap(tester, _row);
    await _tap(tester, _card('gpt-5.4-image'));
    expect(_pill, findsNothing);
    await _tap(tester, _key('member-config-submit'));
    final saved = s.watch.saved.single;
    expect((saved.model, saved.effort, saved.clearEffort), ('gpt-5.4-image', null, true));
  });

  testWidgets('a long list has groups, a search and its pick on top, and is asked for again in place', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(
      tester,
      (_, asked) async =>
          asked == 0 ? manyModels : throw const DshRemoteException('agent-backends/model-list-failed', ''),
      model: 'zhipu/glm-4.7',
    );
    expect(find.descendant(of: _row, matching: find.text('GLM-4.7')), findsOneWidget);
    expect(find.descendant(of: _row, matching: find.text('智谱')), findsOneWidget);
    await _tap(tester, _row);
    expect(find.text('DeepSeek'), findsOneWidget);
    expect(find.descendant(of: _card('current'), matching: find.text('GLM-4.7')), findsOneWidget);
    final search = find.byType(TextField);
    await tester.enterText(search, 'kimi 月之');
    await pumpFrames(tester);
    expect(find.text('Kimi K3 Turbo'), findsOneWidget);
    expect(find.textContaining('GPT'), findsNothing);
    await tester.enterText(search, 'nothing like it');
    await pumpFrames(tester);
    expect(find.text('没有匹配的模型'), findsOneWidget);
    await tester.enterText(search, '');
    await pumpFrames(tester);
    await _tap(tester, find.byTooltip('刷新可用模型'));
    expect(find.text('未能刷新模型，已保留原列表'), findsOneWidget);
    await tester.enterText(search, 'openai nano');
    await pumpFrames(tester);
    await _tap(tester, _card('openai/gpt-5.4-nano'));
    expect(_levels(tester), ['默认', '低', '中', '高'], reason: 'the levels for a model without its own');
    await _tap(tester, _key('member-config-submit'));
    expect(s.watch.saved.single.model, 'openai/gpt-5.4-nano');
  });

  testWidgets('DSH over ACP is read by its own ids, never offered the ones of the catalog', (tester) async {
    usePhoneView(tester);
    const id = '["deepseek-official","deepseek-v4-flash"]';
    await _sheet(
      tester,
      (_, _) async => null,
      agent: 'acp:dsh',
      agents: const [(id: 'acp:dsh', label: 'DSH')],
      model: id,
    );
    expect(find.descendant(of: _row, matching: find.text('V4 Flash')), findsOneWidget);
    await _tap(tester, _row);
    expect(_card('deepseek-official/deepseek-v4-pro'), findsNothing);
  });

  for (final how in [_How.liveAdd, _How.draft]) {
    for (final (picked, usual) in [
      // Codex has no such mode: it used to show one and send the other.
      ('bypassPermissions', null),
      ('plan', 'read-only'),
    ]) {
      testWidgets('the permission shown is the one sent after another agent is picked: $how $picked', (tester) async {
        usePhoneView(tester);
        final s = await _sheet(
          tester,
          (_, _) async => codexMenu,
          how: how,
          agents: const [(id: 'claude', label: 'Claude'), (id: 'codex', label: 'Codex')],
          modes: {'codex': ?usual},
        );
        await _tap(tester, _key('member-config-mode-$picked'));
        if (picked == 'bypassPermissions') await _tap(tester, _key('risk-confirm'));
        await _tap(tester, _key('member-config-agent-pc/codex'));
        final expected = usual ?? 'auto';
        for (final mode in ['read-only', 'auto', 'full-access']) {
          expect(
            tester.getSemantics(_key('member-config-mode-$mode')),
            isSemantics(isSelected: mode == expected),
            reason: mode,
          );
        }
        expect(_key('member-config-mode-$picked'), findsNothing);
        await _tap(tester, _key('member-config-submit'));
        final sent = how == _How.draft
            ? (await s.result as HiveDraftMemberSaved).draft.mode
            : s.watch.added.single.mode;
        expect(sent, expected);
      });
    }
  }

  testWidgets('going back to the default says the open conversation keeps its model', (tester) async {
    usePhoneView(tester);
    final s = await _sheet(tester, (_, _) async => codexMenu, model: 'gpt-5.4');
    await _tap(tester, _row);
    await _tap(tester, _card('default'));
    // This seat sleeps: the next conversation is the new one.
    expect(find.textContaining('换新对话后才用默认模型'), findsNothing);
    await _tap(tester, _key('member-config-submit'));
    expect((s.watch.saved.single.model, s.watch.saved.single.clearModel), (null, true));
  });

  testWidgets('the model of a picked member is seen and changed on its line in the new room', (tester) async {
    usePhoneView(tester);
    SharedPreferences.setMockInitialValues({
      'agent_defaults.ssh.pc.claude': '{"model":"claude-opus-4-5-20250929","learned":true}',
    });
    const view = HiveHostView(
      id: 'pc',
      name: '书房电脑',
      agents: [(id: 'codex', label: 'Codex'), (id: 'claude', label: 'Claude')],
      sessions: [],
      rooms: {},
      talk: [],
    );
    final watch = _Watch(view), asked = <String>[];
    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(_Host.new),
          settingsProvider.overrideWith(_Settings.new),
          hiveClockProvider.overrideWithValue(() => hiveNow),
          agentNewChatCwdProvider.overrideWithValue('/work/app'),
          hiveSourcesProvider.overrideWith(
            (ref) => [HiveSource(host: const HostRef.ssh('pc'), name: '书房电脑', phone: false, view: view, watch: watch)],
          ),
          fakeHiveMenus((target, _) async {
            asked.add(target.agent);
            return codexMenu;
          }),
        ],
        const HivePage(),
      ),
    );
    await pumpFrames(tester);
    await tester.tap(find.byTooltip('拉一个群'));
    await pumpFrames(tester);
    await tester.enterText(find.byType(TextField).first, '一起做');
    await pumpFrames(tester);
    expect(asked, isEmpty, reason: 'looking at the list starts nobody');
    final codex = _key('new-room-model-pc/codex');
    expect(find.bySemanticsLabel('Codex的模型：默认模型'), findsOneWidget);
    expect(find.bySemanticsLabel('Claude的模型：claude-opus-4-5'), findsOneWidget, reason: 'what the default is');
    // Beside the words, and at every edge, it is still the model: a near miss takes nobody off.
    for (final edge in [Alignment.topLeft, Alignment.topRight, Alignment.bottomLeft, Alignment.bottomRight]) {
      await tester.ensureVisible(codex);
      await pumpFrames(tester);
      final line = tester.getRect(codex);
      expect(line.height, greaterThanOrEqualTo(40));
      asked.clear();
      await tester.tapAt(edge.withinRect(line.deflate(1)));
      await pumpFrames(tester);
      expect(find.text('Codex 的模型'), findsOneWidget, reason: '$edge');
      // Moving about in it and building it anew ask nothing more: each ask may start the agent.
      for (var i = 0; i < 4; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        tester.element(find.text('Codex 的模型')).markNeedsBuild();
        await pumpFrames(tester);
      }
      expect(asked, ['codex'], reason: 'one opening, one question');
      await tester.binding.handlePopRoute();
      await pumpFrames(tester);
      expect(codex, findsOneWidget);
    }
    asked.clear();
    await _tap(tester, codex);
    expect(find.text('Codex 的模型'), findsOneWidget);
    await _tap(tester, _card('gpt-5.4'));
    expect(asked, ['codex']);
    expect(find.descendant(of: codex, matching: find.text('gpt-5.4')), findsOneWidget);
    // The rest of its set-up starts from there.
    await _tap(tester, find.byWidgetPredicate((widget) => widget is HiveMenu && widget.label == 'Codex 更多'));
    await tester.tap(find.text('配置成员'));
    await pumpFrames(tester);
    expect(find.descendant(of: _row, matching: find.text('GPT-5.4')), findsOneWidget);
    await _tap(tester, find.descendant(of: _pill, matching: find.text('超高')));
    await _tap(tester, _key('member-config-submit'));
    expect(find.descendant(of: codex, matching: find.text('gpt-5.4 · 超高')), findsOneWidget);
    await _tap(tester, codex);
    await _tap(tester, _card('gpt-5.4-mini'));
    expect(
      find.descendant(of: codex, matching: find.text('gpt-5.4-mini')),
      findsOneWidget,
      reason: 'no such level',
    );
    await _tap(tester, find.widgetWithText(FilledButton, '开始'));
    final sent = watch.opened.singleWhere((member) => member.agent == 'codex');
    expect((sent.model, sent.effort, sent.mode), ('gpt-5.4-mini', null, 'auto'));
    expect(watch.opened.singleWhere((member) => member.agent == 'claude').model, isNull);
  });

  for (final (size, scale) in [
    (const Size(320, 640), 1.0),
    (const Size(360, 740), 2.0),
    (const Size(1180, 760), 1.0),
  ]) {
    testWidgets('fits ${size.width.round()} wide at text size $scale', (tester) async {
      usePhoneView(tester);
      tester.view.physicalSize = size * 2;
      tester.platformDispatcher.textScaleFactorTestValue = scale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await _sheet(tester, (_, _) async => manyModels, model: 'moonshot/kimi-k3-turbo', effort: 'high');
      expect(tester.getSemantics(_row).label, startsWith('模型'));
      await _tap(tester, _key('member-config-more'));
      await _tap(tester, _row);
      expect(_card('current'), findsOneWidget);
      await _tap(tester, _card('default'));
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('a refused model is named in the room with what to do, whole even with long names and large text', (
    tester,
  ) async {
    usePhoneView(tester);
    tester.view.physicalSize = const Size(720, 1480);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final log = RoomLog();
    for (final (index, body) in <Map<String, Object?>>[
      {
        'by': 'you',
        'open': {'title': '群'},
      },
      {
        'by': 'you',
        'seat': {'id': 's', 'agent': 'codex', 'node': 'pc', 'label': 'Codex'},
      },
      {
        'by': 's',
        'trouble': 'The model was not accepted',
        'refusedModel': {'model': 'claude-opus-4-5-20250929', 'current': 'claude-sonnet-4-5-20250929'},
      },
    ].indexed) {
      log.know(
        RoomRecord.fromJson({
          'id': '${index + 1}.pc.${index + 1}',
          'at': [index + 1, 'pc'],
          'time': hiveNow,
          ...body,
        }, host: () => 'pc')!,
      );
    }
    final view = HiveHostView(
      id: 'pc',
      name: '书房电脑',
      agents: const [(id: 'codex', label: 'Codex')],
      sessions: const [],
      rooms: {'r1': log},
      talk: const [],
    );
    await tester.pumpWidget(
      testApp(
        overrides: [
          activeHostProvider.overrideWith(_Host.new),
          settingsProvider.overrideWith(_Settings.new),
          hiveClockProvider.overrideWithValue(() => hiveNow),
          hiveSourcesProvider.overrideWith(
            (ref) => [
              HiveSource(host: const HostRef.ssh('pc'), name: '书房电脑', phone: false, view: view, watch: _Watch(view)),
            ],
          ),
        ],
        const RoomPage(room: 'r1'),
      ),
    );
    await pumpFrames(tester);
    final line = find.textContaining('没用上 claude-opus-4-5-20250929，这段对话还在用 claude-sonnet-4-5-20250929。换个模型再试');
    expect(line, findsOneWidget);
    final words = find.descendant(of: line, matching: find.byType(RichText));
    expect(tester.renderObject<RenderParagraph>(words.evaluate().isEmpty ? line : words).didExceedMaxLines, isFalse);
  });
}
