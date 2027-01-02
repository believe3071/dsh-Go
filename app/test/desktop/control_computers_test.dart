// Controlling another computer from the desktop window: 设备 and the switcher at the sidebar's foot.

import 'dart:async';

import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/desktop/ui/desktop_bits.dart';
import 'package:dsh_app/desktop/ui/desktop_layout_state.dart';
import 'package:dsh_app/desktop/ui/devices_page.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_app/ui/remote/host_key_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../chat/support/harness.dart';
import '../shell/adaptive/support.dart';
import 'control_support.dart';
import 'support.dart';

const _switcher = ValueKey('desktop-computer-switcher');
const _popover = ValueKey('desktop-computer-popover');
Finder _row(String host) => find.byKey(ValueKey('desktop-computer-$host'));
Finder _device(String part, String id) => find.byKey(ValueKey('devices-remote-host-$part-$id'));

class _Refreshes extends FakeComputer {
  _Refreshes(super.initial);

  @override
  Future<void> remoteRefreshHosts() async => calls.add('refresh');
}

Future<void> _settle(WidgetTester tester, [int frames = 30]) async {
  for (var i = 0; i < frames; i++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

Future<ProviderContainer> _pump(
  WidgetTester tester,
  ControlFakes fakes, {
  bool folded = false,
  DesktopSection section = DesktopSection.chat,
  Size size = const Size(1280, 800),
}) async {
  useDesktop(tester, size);
  mockClipboard(tester);
  await tester.pumpWidget(
    desktopApp(overrides: fakes.overrides(layout: DesktopLayout(loaded: true, folded: folded))),
  );
  await _settle(tester);
  final container = ProviderScope.containerOf(tester.element(find.byKey(_switcher)));
  container.read(desktopSectionProvider.notifier).show(section);
  await _settle(tester);
  return container;
}

Future<void> _open(WidgetTester tester) async {
  await tester.tap(find.byKey(_switcher));
  await _settle(tester);
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.tap(finder);
  await _settle(tester);
}

void main() {
  setUpAll(loadDesktopFonts);
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    freezeClocks();
  });
  tearDown(thawClocks);

  group('设备', () {
    testWidgets('an online computer is controlled and the conversations come to the front', (tester) async {
      final container = await _pump(tester, ControlFakes(), section: DesktopSection.devices);
      expect(find.text('同账号的其他电脑'), findsOneWidget);
      expect(tester.widget<FilledButton>(_device('control', 'server')).onPressed, isNotNull);
      expect(find.text('在线 · Linux · Harness 0.4.1'), findsOneWidget);

      await _tap(tester, _device('control', 'server'));
      expect(container.read(activeHostProvider), HostRef.relay(server.id));
      expect(container.read(desktopSectionProvider), DesktopSection.chat);
      expect(tester.takeException(), isNull);
    });

    testWidgets('an offline one says so and has no button to press in vain', (tester) async {
      await _pump(tester, ControlFakes(), section: DesktopSection.devices);
      expect(find.text('离线 · Linux'), findsOneWidget);
      expect(_device('control', 'nas'), findsNothing);
      expect(_device('action', 'nas'), findsNothing);
      expect(_device('remove', 'nas'), findsOneWidget);
    });

    testWidgets('the one in use is marked, and leads back to this computer', (tester) async {
      final container = await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id)),
        section: DesktopSection.devices,
      );
      expect(find.byKey(const ValueKey('devices-remote-host-in-use')), findsOneWidget);
      expect(find.text('已连接 · Linux · Harness 0.4.1'), findsOneWidget);
      expect(_device('control', 'server'), findsNothing);
      await _tap(tester, _device('back', 'server'));
      expect(container.read(activeHostProvider), HostRef.thisComputer);
      expect(find.byKey(const ValueKey('devices-remote-host-in-use')), findsNothing);
      expect(_device('control', 'server'), findsOneWidget);
    });

    testWidgets('connecting and failed show on the one in use; failed can be tried again', (tester) async {
      await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id), link: const HostLinkStatus(HostLinkPhase.connecting)),
        section: DesktopSection.devices,
      );
      expect(find.text('正在连接 · Linux · Harness 0.4.1'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      final failed = ControlFakes(active: HostRef.relay(server.id), link: linkFailed);
      await _pump(tester, failed, section: DesktopSection.devices);
      expect(find.text('连接失败 · Linux · Harness 0.4.1'), findsOneWidget);
      await _tap(tester, _device('reconnect', 'server'));
      expect(failed.retries, [HostRef.relay(server.id)]);
    });

    testWidgets('a computer paired here too is one row, controlled by its paired route', (tester) async {
      final container = await _pump(
        tester,
        ControlFakes(computers: [pairedStudio]),
        section: DesktopSection.devices,
      );
      expect(find.text('工作室 Mac Studio'), findsOneWidget);
      await _tap(tester, _device('control', 'studio'));
      expect(container.read(activeHostProvider), HostRef.computer(pairedStudio.id));
      container.read(desktopSectionProvider.notifier).show(DesktopSection.devices);
      await _settle(tester);
      expect(_device('back', 'studio'), findsOneWidget);
    });

    testWidgets('the one in use stays marked when the app cannot list the account', (tester) async {
      final container = await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id), app: const RelayAccountState(available: true, error: '登录已失效')),
        section: DesktopSection.devices,
      );
      await _tap(tester, _device('back', 'server'));
      expect(container.read(activeHostProvider), HostRef.thisComputer);
      expect(_device('control', 'server'), findsNothing);
    });

    testWidgets('a computer only the app has listed is there, and removing reaches both lists', (tester) async {
      final fakes = ControlFakes(account: hostAccount(hosts: []));
      await _pump(tester, fakes, section: DesktopSection.devices);
      expect(find.byKey(const ValueKey('account-reach-ready')), findsNothing);
      expect(_device('control', 'server'), findsOneWidget);
      await _tap(tester, _device('remove', 'nas'));
      await _tap(tester, find.widgetWithText(FilledButton, '移除'));
      expect(fakes.backend.removedHosts, ['nas']);
      expect(_device('remove', 'nas'), findsNothing);
    });

    testWidgets('computers of an account the host has left are not put under the new one', (tester) async {
      final old = RelayAccountState(
        available: true,
        user: const RelayUser(id: 'old', displayName: 'before'),
        hosts: [server],
      );
      await _pump(tester, ControlFakes(app: old, account: hostAccount(hosts: [studio])), section: DesktopSection.devices);
      expect(find.text(studio.name), findsOneWidget);
      expect(find.text(server.name), findsNothing);
    });

    testWidgets('paired here, one the account has offline can still be tried on this network', (tester) async {
      final pairedNas = PairedComputer(id: 'pc-nas', name: nas.name, key: nas.identityKey!);
      final container = await _pump(tester, ControlFakes(computers: [pairedNas]), section: DesktopSection.devices);
      expect(find.text('仅局域网 · Linux'), findsOneWidget);
      await _tap(tester, _device('control', 'nas'));
      expect(container.read(activeHostProvider), HostRef.computer('pc-nas'));
    });

    testWidgets('the computers are read again each time the page comes to the front', (tester) async {
      final computer = _Refreshes(
        ThisComputer(phase: ThisComputerPhase.ready, gateway: sampleGateway(), remoteAccount: hostAccount()),
      );
      final fakes = ControlFakes(computer: computer);
      final container = await _pump(tester, fakes, section: DesktopSection.devices);
      expect(computer.calls.where((c) => c == 'refresh'), hasLength(1));
      expect(fakes.account.refreshes, 1);
      container.read(desktopSectionProvider.notifier).show(DesktopSection.chat);
      await _settle(tester);
      container.read(desktopSectionProvider.notifier).show(DesktopSection.devices);
      await _settle(tester);
      expect(computer.calls.where((c) => c == 'refresh'), hasLength(2));
      expect(fakes.account.refreshes, 2);
    });

    for (final (name, fakes, words) in [
      (
        'hostOnly',
        () => ControlFakes(app: const RelayAccountState(available: true), account: hostAccount(hostOnly: true, hosts: [])),
        '只能让手机来连',
      ),
      ('an older host', () => ControlFakes(app: const RelayAccountState(available: true)), '主机版本太旧'),
      ('getting ready', () => ControlFakes(loading: true), '正在准备'),
      ('enrolment failed', () => ControlFakes(app: const RelayAccountState(available: true, error: '服务器没有响应')), '服务器没有响应'),
    ]) {
      testWidgets('$name is explained, without a control button', (tester) async {
        final built = fakes();
        await _pump(tester, built, section: DesktopSection.devices);
        expect(find.textContaining(words), findsOneWidget);
        expect(find.text('控制'), findsNothing);
        final retry = find.byKey(const ValueKey('account-reach-retry'));
        if (name != 'enrolment failed') return expect(retry, findsNothing);
        await _tap(tester, retry);
        expect(built.account.builds, 2);
      });
    }

    testWidgets('signed out, the card says what signing in is for', (tester) async {
      await _pump(
        tester,
        ControlFakes(app: const RelayAccountState(available: true), account: hostAccount(signedIn: false, hosts: [])),
        section: DesktopSection.devices,
      );
      expect(find.text('几台电脑登录同一个账号，就能互相控制，手机也能连上'), findsOneWidget);
      expect(find.text('控制'), findsNothing);
    });

    testWidgets('a narrow page keeps every name and button whole', (tester) async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.5;
      addTearDown(tester.platformDispatcher.clearAllTestValues);
      await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id), link: linkFailed),
        section: DesktopSection.devices,
        size: const Size(880, 600),
      );
      await tester.ensureVisible(_device('back', 'server'));
      await _settle(tester);
      expect(tester.takeException(), isNull);
    });
  });

  group('the switcher', () {
    testWidgets('names this computer, lists the others once each, and switches', (tester) async {
      final fakes = ControlFakes(computers: [pairedStudio, pairedLaptop], ssh: const [gpu]);
      final container = await _pump(tester, fakes);
      expect(find.descendant(of: find.byKey(_switcher), matching: find.text('书房电脑')), findsOneWidget);
      expect(find.descendant(of: find.byKey(_switcher), matching: find.text('这台电脑')), findsOneWidget);
      expect(tester.widget<DesktopHover>(find.byKey(_switcher)).border, isNull);

      await _open(tester);
      for (final host in ['computer-this', 'relay-server', 'relay-nas', 'computer-pc-studio', 'computer-pc-laptop', 'ssh-gpu']) {
        expect(_row(host), findsOneWidget, reason: host);
      }
      expect(_row('relay-studio'), findsNothing);
      expect(
        tester.getTopLeft(_row('computer-pc-studio')).dy,
        lessThan(tester.getTopLeft(find.text('已配对的电脑')).dy),
        reason: 'it is on the account, paired or not',
      );
      expect(tester.widget<DesktopHover>(_row('computer-this')).selected, isTrue);
      // Offline: shown, but not to be picked.
      expect(tester.widget<DesktopHover>(_row('relay-nas')).onTap, isNull);
      expect(find.text('离线 · Linux'), findsOneWidget);

      await _tap(tester, _row('relay-server'));
      expect(find.byKey(_popover), findsNothing);
      expect(container.read(activeHostProvider), HostRef.relay(server.id));
      expect(find.text('远程 · 已连接'), findsOneWidget);
      expect(tester.widget<DesktopHover>(find.byKey(_switcher)).border, isNotNull);
      // The conversation says it too, while a turn runs.
      expect(
        find.descendant(of: find.byKey(const ValueKey('chat-title-pill')), matching: find.text('家里的服务器 · 远程')),
        findsOneWidget,
      );
    });

    testWidgets('switching from another part shows the conversations; back to this computer', (tester) async {
      final container = await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id)),
        section: DesktopSection.agents,
      );
      await _open(tester);
      await _tap(tester, _row('computer-this'));
      expect(container.read(activeHostProvider), HostRef.thisComputer);
      expect(container.read(desktopSectionProvider), DesktopSection.chat);
      expect(find.text('远程 · 已连接'), findsNothing);
    });

    testWidgets('connecting says so; failed says why and can be tried again', (tester) async {
      await _pump(
        tester,
        ControlFakes(active: HostRef.relay(server.id), link: const HostLinkStatus(HostLinkPhase.connecting)),
      );
      expect(find.text('远程 · 正在连接'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());

      final failed = ControlFakes(active: HostRef.relay(server.id), link: linkFailed);
      await _pump(tester, failed);
      expect(find.text('远程 · 连接失败'), findsOneWidget);
      await _open(tester);
      expect(find.text('对方电脑不在线，可能关机或断网了'), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('desktop-computer-retry')));
      expect(failed.retries, [HostRef.relay(server.id)]);
    });

    testWidgets('this computer not started is told and retried in the same place', (tester) async {
      final computer = FakeComputer(const ThisComputer(phase: ThisComputerPhase.failed));
      await _pump(tester, ControlFakes(computer: computer, app: const RelayAccountState(available: true)));
      expect(find.text('没有启动'), findsOneWidget);
      await _open(tester);
      await _tap(tester, find.byKey(const ValueKey('desktop-computer-retry')));
      expect(computer.calls, contains('retry'));
    });

    testWidgets('a first connection is confirmed over the popover, and refusing leaves it open', (tester) async {
      final fresh = RelayHost(
        id: server.id,
        name: server.name,
        online: true,
        fingerprint: 'ABCD EF01 2345',
        trust: RelayTrust.unpinned,
      );
      final container = await _pump(tester, ControlFakes(app: onAccount([fresh])));
      await _open(tester);
      await _tap(tester, _row('relay-server'));
      expect(find.byType(RelayTrustDialog), findsOneWidget);
      await _tap(tester, find.descendant(of: find.byType(RelayTrustDialog), matching: find.text('取消')));
      expect(container.read(activeHostProvider), HostRef.thisComputer);
      expect(find.byKey(_popover), findsOneWidget);
      await _tap(tester, _row('relay-server'));
      await _tap(tester, find.descendant(of: find.byType(RelayTrustDialog), matching: find.text('信任并连接')));
      expect(container.read(activeHostProvider), HostRef.relay(server.id));
      expect(find.byKey(_popover), findsNothing);
    });

    testWidgets('while one is being checked no other can be picked', (tester) async {
      final held = Completer<void>();
      final fresh = RelayHost(id: server.id, name: server.name, online: true, trust: RelayTrust.unpinned);
      final fakes = ControlFakes(app: onAccount([fresh, studio]), hold: held.future);
      final container = await _pump(tester, fakes);
      await _open(tester);
      await _tap(tester, _row('relay-server'));
      expect(tester.widget<DesktopHover>(_row('relay-studio')).onTap, isNull);
      expect(tester.widget<DesktopHover>(_row('computer-this')).onTap, isNull);
      held.complete();
      await _settle(tester);
      expect(find.byType(RelayTrustDialog), findsOneWidget);
      expect(container.read(activeHostProvider), HostRef.thisComputer);
    });

    testWidgets('closed while one is being checked, the computer picked after it stays', (tester) async {
      final held = Completer<void>();
      final fresh = RelayHost(id: server.id, name: server.name, online: true, trust: RelayTrust.unpinned);
      final container = await _pump(tester, ControlFakes(app: onAccount([fresh, studio]), hold: held.future));
      await _open(tester);
      await _tap(tester, _row('relay-server'));
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byKey(_popover), findsNothing);
      await _open(tester);
      await _tap(tester, _row('relay-studio'));
      held.complete();
      await _settle(tester);
      expect(find.byType(RelayTrustDialog), findsNothing);
      expect(container.read(activeHostProvider), HostRef.relay(studio.id));
    });

    for (final (place, section) in [('the switcher', DesktopSection.chat), ('设备', DesktopSection.devices)]) {
      testWidgets('a changed key that cannot be stored says so in $place, and can be tried again', (tester) async {
        final changed = RelayHost(id: server.id, name: server.name, online: true, trust: RelayTrust.keyChanged);
        final fakes = ControlFakes(app: onAccount([changed, studio]))..backend.forgetError = StateError('full');
        final container = await _pump(tester, fakes, section: section);
        final inSwitcher = section == DesktopSection.chat;
        if (inSwitcher) await _open(tester);
        final pick = inSwitcher ? _row('relay-server') : _device('control', 'server');
        final again = find.descendant(
          of: find.byType(RelayTrustDialog),
          matching: find.text(appL10n.remoteHostKeyTrustAgain),
        );
        await _tap(tester, pick);
        await _tap(tester, again);
        expect(tester.takeException(), isNull);
        expect(find.text(appL10n.desktopRemoteActionFailed), findsOneWidget);
        expect(container.read(activeHostProvider), HostRef.thisComputer);
        fakes.backend.forgetError = null;
        await _tap(tester, pick);
        expect(find.text(appL10n.desktopRemoteActionFailed), findsNothing);
        await _tap(tester, again);
        expect(container.read(activeHostProvider), HostRef.relay(server.id));
      });
    }

    testWidgets('trying again with a changed key that cannot be stored says so', (tester) async {
      final changed = RelayHost(id: server.id, name: server.name, online: true, trust: RelayTrust.keyChanged);
      final fakes = ControlFakes(active: HostRef.relay(server.id), link: linkFailed, app: onAccount([changed, studio]))
        ..backend.forgetError = StateError('full');
      await _pump(tester, fakes);
      await _open(tester);
      await _tap(tester, find.byKey(const ValueKey('desktop-computer-retry')));
      await _tap(
        tester,
        find.descendant(of: find.byType(RelayTrustDialog), matching: find.text(appL10n.remoteHostKeyTrustAgain)),
      );
      expect(tester.takeException(), isNull);
      expect(find.text(appL10n.desktopRemoteActionFailed), findsOneWidget);
      expect(fakes.retries, isEmpty);
    });

    testWidgets('a host that says nothing of an account gets no advice about one', (tester) async {
      final computer = FakeComputer(ThisComputer(phase: ThisComputerPhase.ready, gateway: sampleGateway()));
      await _pump(tester, ControlFakes(computer: computer, app: const RelayAccountState(available: true)));
      await _open(tester);
      expect(find.textContaining('DSH Remote'), findsNothing);
      expect(_row('computer-this'), findsOneWidget);
    });

    testWidgets('with nobody else, it says how to have somebody, and leads to 设备', (tester) async {
      final container = await _pump(
        tester,
        ControlFakes(app: const RelayAccountState(available: true), account: hostAccount(signedIn: false, hosts: [])),
      );
      await _open(tester);
      expect(find.textContaining('登录 DSH Remote'), findsOneWidget);
      await _tap(tester, find.byKey(const ValueKey('desktop-computer-manage')));
      expect(container.read(desktopSectionProvider), DesktopSection.devices);
      expect(find.byType(DevicesPage), findsOneWidget);
      expect(find.byKey(_popover), findsNothing);
    });

    testWidgets('folded, the icon stays tinted, names the computer and still switches', (tester) async {
      final container = await _pump(tester, ControlFakes(active: HostRef.relay(server.id)), folded: true);
      expect(find.byTooltip('家里的服务器 · 远程 · 已连接'), findsOneWidget);
      expect(tester.widget<DesktopHover>(find.byKey(_switcher)).border, isNotNull);
      await _open(tester);
      expect(tester.getRect(find.byKey(_popover)).width, greaterThan(280));
      await _tap(tester, _row('computer-this'));
      expect(container.read(activeHostProvider), HostRef.thisComputer);
      expect(tester.takeException(), isNull);
    });

    testWidgets('keys alone: Enter opens, Tab and Enter pick, Esc closes and gives the focus back', (tester) async {
      final container = await _pump(tester, ControlFakes());
      final row = find.descendant(of: find.byKey(_switcher), matching: find.byType(FocusableActionDetector));
      FocusNode node() => Focus.of(tester.element(find.descendant(of: row, matching: find.byType(GestureDetector)).first));
      node().requestFocus();
      await _settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _settle(tester);
      expect(find.byKey(_popover), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await _settle(tester);
      expect(find.byKey(_popover), findsNothing);
      expect(node().hasFocus, isTrue);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _settle(tester);
      bool on(Finder finder) {
        final at = FocusManager.instance.primaryFocus?.context;
        return at != null && find.descendant(of: finder, matching: find.byWidget(at.widget)).evaluate().isNotEmpty;
      }

      for (var i = 0; i < 4 && !on(_row('relay-server')); i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await _settle(tester, 4);
      }
      expect(on(_row('relay-server')), isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await _settle(tester);
      expect(container.read(activeHostProvider), HostRef.relay(server.id));
    });

    testWidgets('a screen reader hears whose computer it is, and its state', (tester) async {
      final semantics = tester.ensureSemantics();
      await _pump(tester, ControlFakes(active: HostRef.relay(server.id)));
      final row = find.bySemanticsLabel('正在控制远程电脑 家里的服务器，已连接。切换电脑');
      expect(tester.getSemantics(row), isSemantics(isButton: true, isFocusable: true, hasTapAction: true));
      await _open(tester);
      expect(
        tester.getSemantics(find.bySemanticsLabel('家里的服务器，已连接 · Linux')),
        isSemantics(isButton: true, isSelected: true, isInMutuallyExclusiveGroup: true),
      );
      expect(
        tester.getSemantics(find.bySemanticsLabel('书房 NAS，离线 · Linux')),
        isSemantics(hasEnabledState: true, isEnabled: false, hasTapAction: false),
      );
      semantics.dispose();
    });
  });
}
