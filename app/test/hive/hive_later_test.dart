// What is settled on for later, and what a device is, on the hive page.
import 'package:dsh_app/state/hive_later.dart';
import 'package:dsh_app/state/hive_state.dart';
import 'package:dsh_app/ui/hive/hive_comb.dart';
import 'package:dsh_app/ui/hive/hive_later.dart';
import 'package:dsh_app/ui/hive/hive_page.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import 'hive_sample.dart';

class _Watch extends HiveWatch {
  _Watch() : super(AgentChannel(() => throw const DshClosedException('a test')));

  final cancelled = <String>[];
  Object? refuse;

  @override
  Future<void> cancelLater(String id) async {
    cancelled.add(id);
    if (refuse case final error?) throw error;
  }
}

class _Told extends Notifier<List<HiveLater>> {
  @override
  List<HiveLater> build() => hiveSampleLaters;

  void tell(List<HiveLater> next) => state = next;
}

final _told = NotifierProvider<_Told, List<HiveLater>>(_Told.new);

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  List<HiveSource> sources(List<HiveLater> later, {HiveWatch? watch, HiveDeviceCard? card, bool direct = true}) => [
    for (final source in hiveSampleWith(
      hiveSampleAcross(watch: watch),
      later: later,
      card: card,
    ))
      source.phone || direct
          ? source
          : HiveSource(
              host: source.host,
              name: source.name,
              phone: false,
              direct: false,
              watch: source.watch,
              view: source.view,
            ),
  ];

  List<(String, HiveLaterState)> listed(List<HiveLater> later, {double ago = 0}) {
    final at = hiveNow - (ago * 60000).round();
    final model = HiveModel.of(sources(later), until: ago == 0 ? null : at);
    return [for (final item in hiveLaterListed(model.later, at)) (item.later.id, item.state)];
  }

  Future<void> open(
    WidgetTester tester, {
    HiveWatch? watch,
    HiveDeviceCard? card,
    List<HiveLater>? later,
    bool direct = true,
    Size size = const Size(390, 1600),
    double scale = 1,
    Locale locale = const Locale('zh', 'CN'),
  }) async {
    usePhoneView(tester);
    tester.view.physicalSize = size * tester.view.devicePixelRatio;
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          hiveSourcesProvider.overrideWith(
            (ref) => sources(later ?? ref.watch(_told), watch: watch, card: card, direct: direct),
          ),
          hiveClockProvider.overrideWithValue(() => hiveNow),
        ],
        child: MaterialApp(
          theme: testTheme(Brightness.light),
          locale: locale,
          supportedLocales: const [Locale('zh', 'CN'), Locale('en')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(scale), disableAnimations: true),
            child: child!,
          ),
          home: const HivePage(),
        ),
      ),
    );
    await pumpFrames(tester, 20);
  }

  test('what went wrong, what goes on, then by its time; a thing done or taken back soon goes', () {
    expect(listed(hiveSampleLaters), [
      ('l6', HiveLaterState.failed),
      ('l5', HiveLaterState.sent),
      ('l1', HiveLaterState.waiting),
      ('l2', HiveLaterState.waiting),
      ('l3', HiveLaterState.waiting),
      ('l4', HiveLaterState.waiting),
      ('l7', HiveLaterState.done),
    ]);
    expect(
      listed([
        hiveLaterOf('done', 'a', state: HiveLaterState.done, changed: 10),
        hiveLaterOf('back', 'b', state: HiveLaterState.cancelled, changed: 0),
        hiveLaterOf('broken', 'c', state: HiveLaterState.interrupted, set: 90, changed: 59),
        hiveLaterOf('long ago', 'd', state: HiveLaterState.failed, set: 90, changed: 60),
      ]),
      [('broken', HiveLaterState.interrupted)],
    );
  });

  test('an earlier moment has what was settled on by then, as it stood then', () {
    // Seven minutes ago: the failure of nine minutes ago was known, what was done later was not.
    expect(listed(hiveSampleLaters, ago: 7).first, ('l6', HiveLaterState.failed));
    expect(listed(hiveSampleLaters, ago: 7), contains(('l7', HiveLaterState.waiting)));
    expect([for (final (id, _) in listed(hiveSampleLaters, ago: 19)) id], isNot(contains('l3')));
    expect(listed(hiveSampleLaters, ago: 59), isEmpty);
  });

  test('who it is for: a member of a room by its name, one elsewhere with its device', () {
    final items = {
      for (final item in HiveModel.of(
        sources([
          hiveLaterOf('seat', 'a', to: 'room/r9/codex', toLabel: 'x'),
          hiveLaterOf('seat there', 'b', to: 'room/r9/dsh', toLabel: 'x'),
          hiveLaterOf('there', 'b', to: 'dsh/1@phone'),
          hiveLaterOf('gone', 'c', to: 'claude/1@nowhere'),
        ]),
      ).later)
        item.later.id: (item.agent, item.name, item.elsewhere, item.place),
    };
    expect(items['seat'], ('codex', 'Codex', false, '书房电脑'));
    expect(items['seat there'], ('dsh', 'DSH', true, '这台手机'));
    expect(items['there'], ('dsh', 'DSH', true, '这台手机'));
    expect(items['gone'], ('claude', 'Claude', true, null));
  });

  testWidgets('nothing for later and no card take no room', (tester) async {
    await open(tester, later: const []);
    expect(find.text('稍后'), findsNothing);
    expect(find.byType(HiveLaterList), findsNothing);
    await tester.tap(find.text('书房电脑').first);
    await pumpFrames(tester, 20);
    expect(find.byKey(const ValueKey('hive-device-spec')), findsNothing);
  });

  testWidgets('taken back: asked of its Host once, and the line goes when the Host tells', (tester) async {
    final watch = _Watch();
    await open(tester, watch: watch);
    expect(find.text('明天 09:00'), findsOneWidget);
    expect(find.text('取消'), findsNothing);
    await tester.tap(find.text('跑一遍回归测试，有问题就修'));
    await pumpFrames(tester, 5);
    await tester.tap(find.text('取消'));
    await pumpFrames(tester, 5);
    await tester.tap(find.text('取消'), warnIfMissed: false);
    await pumpFrames(tester, 5);
    expect(watch.cancelled, ['l1']);
    expect(find.text('跑一遍回归测试，有问题就修'), findsOneWidget);
    ProviderScope.containerOf(tester.element(find.byType(HivePage))).read(_told.notifier).tell([
      hiveLaterOf('l1', '跑一遍回归测试，有问题就修', at: 35, state: HiveLaterState.cancelled, changed: 0),
      ...hiveSampleLaters.skip(1),
    ]);
    await pumpFrames(tester, 20);
    expect(find.text('跑一遍回归测试，有问题就修'), findsNothing);
  });

  testWidgets('the keyboard opens one, takes it back and shows the rest', (tester) async {
    final watch = _Watch();
    await open(tester, watch: watch);
    Future<void> press(Finder inside) async {
      Focus.of(tester.element(inside)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await pumpFrames(tester, 20);
    }

    await press(find.text('跑一遍回归测试，有问题就修'));
    await press(find.text('取消'));
    expect(watch.cancelled, hasLength(1));
    final rows = tester.widgetList(find.byType(HiveComb)).length;
    await press(find.descendant(of: find.byKey(const ValueKey('hive-later-more')), matching: find.byType(Text)));
    expect(tester.widgetList(find.byType(HiveComb)).length, greaterThan(rows));
  });

  testWidgets('a refusal is told, and it can be tried again', (tester) async {
    final watch = _Watch()..refuse = const DshRemoteException('not-found', 'no such thing');
    await open(tester, watch: watch);
    await tester.tap(find.text('跑一遍回归测试，有问题就修'));
    await pumpFrames(tester, 5);
    await tester.tap(find.text('取消'));
    await pumpFrames(tester, 20);
    expect(find.textContaining('没有送到'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await pumpFrames(tester, 5);
    expect(watch.cancelled, ['l1', 'l1']);
  });

  testWidgets('a device out of this App\'s own reach: its things are read, not taken back', (tester) async {
    await open(tester, watch: _Watch(), direct: false);
    await tester.tap(find.text('跑一遍回归测试，有问题就修'));
    await pumpFrames(tester, 5);
    expect(find.text('取消'), findsNothing);
  });

  testWidgets('a device says what it is in a line, and what it has once asked', (tester) async {
    await open(tester, card: hiveSampleCard);
    await tester.tap(find.text('书房电脑').first);
    await pumpFrames(tester, 20);
    expect(find.text('macOS 27 · 8 核 · 24 GB'), findsOneWidget);
    expect(find.text('Flutter 3.47'), findsNothing);
    final name = find.text('书房电脑').last, spec = find.text('macOS 27 · 8 核 · 24 GB');
    expect(tester.getTopLeft(spec).dx, tester.getTopLeft(name).dx);
    await tester.tap(spec);
    await pumpFrames(tester, 20);
    expect(find.text('Flutter 3.47'), findsOneWidget);
    expect(find.text('iOS'), findsOneWidget);
  });

  for (final (name, size) in [('phone', const Size(320, 640)), ('wide', const Size(1000, 640))]) {
    testWidgets('$name: in English and at a large text size everything still fits', (tester) async {
      await open(
        tester,
        card: hiveSampleCard,
        later: [
          hiveLaterOf('e', 'x' * 300, event: 'a-very-long-event-name.' * 2),
          ...hiveSampleLaters,
        ],
        size: size,
        scale: 1.6,
        locale: const Locale('en'),
      );
      await tester.tap(find.text('书房电脑').first);
      await pumpFrames(tester, 20);
      await tester.tap(find.byKey(const ValueKey('hive-device-spec')));
      await pumpFrames(tester, 20);
      expect(tester.takeException(), isNull);
    });
  }
}
