// The desktop app follows its host's DSH Remote sign-in (lib/desktop/host_sign_in.dart): over a scripted
// host and the real account code first, then over the real host, from sign-in to a connected sibling.

@Timeout(Duration(minutes: 2))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dsh_app/desktop/host_sign_in.dart';
import 'package:dsh_app/desktop/local_computer.dart';
import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/l10n/l10n.dart';
import 'package:dsh_app/remote/relay/dsh_remote_backend.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/remote/ssh/agent_host_package.dart';
import 'package:dsh_app/state/agent_host_state.dart' show agentHostPackageProvider;
import 'package:dsh_app/state/android_features.dart' show webRtcAvailableProvider;
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../../packages/dsh_remote/test/support/fake_remote.dart';
import '../remote/support/agent_host_sources.dart';
import 'support.dart' show FakeComputer;
import 'support/real_host.dart';

/// A host that registers the app with the fake server, as lib/remote/manager.js does.
class _Host extends FakeComputer {
  _Host(super.initial);

  FakeRemoteHost? as;
  Object? failure;

  /// Holds a request back before the host answers it.
  Future<void> Function()? gate;

  /// How long the sign-ins it gives last.
  Duration? lasts;
  final devices = <Map<String, Object?>>[];

  void say(RemoteAccountState account) => state = ThisComputer(
    phase: ThisComputerPhase.ready,
    gateway: state.gateway,
    remoteAccount: account,
  );

  @override
  Future<Map<String, Object?>> remoteEnroll(Map<String, Object?> device, {required String serverUrl}) async {
    devices.add(device);
    await gate?.call();
    // As the host does, before it registers anything.
    if (serverUrl != as!.server.url.origin) throw const DshHttpException(409, 'moved', code: 'SERVER_CHANGED');
    if (failure case final error?) throw error;
    final client = HttpClient();
    try {
      final request = await client.postUrl(as!.server.url.resolve('/api/v1/devices/register-owned-role'));
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer ${as!.accessToken}');
      request.write(jsonEncode({'v': 1, 'device': device}));
      final tokens = jsonDecode(await utf8.decodeStream(await request.close())) as Map;
      if (lasts case final time?) tokens['refreshTokenExpiresAt'] = DateTime.now().add(time).millisecondsSinceEpoch;
      return {'serverUrl': as!.server.url.origin, 'account': state.remoteAccount!.account, 'tokens': tokens};
    } finally {
      client.close();
    }
  }
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; !done(); i++) {
    if (i > 600) fail('it did not happen');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  HttpOverrides.global = null;
  late FakeRemoteServer server;
  late FakeRemoteHost own, sibling;
  late MemorySecretStore secrets;
  late _Host host;

  RemoteAccountState signedIn({
    String account = FakeRemoteServer.account,
    FakeRemoteServer? at,
    bool hostOnly = false,
    bool enrolls = true,
  }) => RemoteAccountState(
    serverUrl: (at ?? server).url.origin,
    signedIn: true,
    account: account,
    hostOnly: hostOnly,
    enrollsClient: enrolls,
    hostDeviceId: own.deviceId,
    hostIdentityKey: own.keys.publicKeyBase64Url,
  );
  RemoteAccountState signedOut() => RemoteAccountState(serverUrl: server.url.origin, enrollsClient: true);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    server = await FakeRemoteServer.start();
    addTearDown(server.close);
    own = await FakeRemoteHost.start(server, name: 'This computer');
    sibling = await FakeRemoteHost.start(server, name: 'Server');
    secrets = MemorySecretStore();
    host = _Host(const ThisComputer(phase: ThisComputerPhase.ready))..as = own;
  });

  ProviderContainer app() {
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        defaultHostProvider.overrideWithValue(HostRef.thisComputer),
        thisComputerProvider.overrideWith(() => host),
        ownRelayDeviceProvider.overrideWith((ref) => ref.watch(thisRelayDeviceProvider)),
        relayFollowsHostProvider.overrideWith(
          (ref) => ref.watch(thisComputerProvider.select((c) => hostSignsAppIn(c.remoteAccount))),
        ),
        secretStoreProvider.overrideWithValue(secrets),
        webRtcAvailableProvider.overrideWithValue(false),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
      ],
    );
    addTearDown(container.dispose);
    container.listen(relayAccountProvider, (_, _) {});
    container.listen(hostSignInProvider, (_, _) {});
    return container;
  }

  RelayAccountState account(ProviderContainer app) => app.read(relayAccountProvider).value ?? const RelayAccountState();
  Iterable<FakeDevice> clients(FakeRemoteServer at) => at.devices.values.where((d) => d.role == 'client');

  test('signed in on the host is signed in here, without this computer in the list', () async {
    final container = app();
    await _until(() => container.read(relayAccountProvider).hasValue);
    final seen = <(bool, bool)>[];
    container.listen(relayAccountProvider, (_, now) {
      if (now.value case final value? when !now.isLoading) seen.add((value.signedIn, value.loggingIn));
    });
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    expect(account(container).user!.displayName, FakeRemoteServer.account);
    expect(account(container).user!.viaHost, isTrue);
    expect(account(container).hosts.map((h) => h.id), [sibling.deviceId]);
    expect(host.devices.single['identityKey'], isNot(own.keys.publicKeyBase64Url));
    // In progress until signed in: a signed-out account is never shown as settled meanwhile.
    expect(seen.skipWhile((s) => !s.$2).takeWhile((s) => !s.$1).every((s) => s.$2), isTrue);
    expect(container.read(relayFollowsHostProvider), isTrue);

    await container.read(relayAccountProvider.notifier).refresh();
    expect(account(container).hosts.map((h) => h.id), [sibling.deviceId]);
  });

  test('a restart uses what is stored, before the host is even up, and enrols nothing', () async {
    final first = app();
    host.say(signedIn());
    await _until(() => account(first).signedIn);
    first.dispose();

    final enrolled = host.devices.length;
    host = _Host(const ThisComputer())..as = own;
    final second = app();
    await _until(() => account(second).signedIn && account(second).hosts.length == 1);
    expect(account(second).hosts.single.id, sibling.deviceId, reason: 'this computer is remembered');
    host.say(signedIn());
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(host.devices, isEmpty);
    expect(enrolled, 1);
    expect(clients(server), hasLength(1));
  });

  test('a restart comes back to the computer in use, and waits for it when it is away', () async {
    final first = app();
    host.say(signedIn());
    await _until(() => account(first).signedIn);
    first.read(relayBackendProvider).approveHost(account(first).hosts.single);
    first.read(activeHostProvider.notifier).select(HostRef.relay(sibling.deviceId, name: 'Server'));
    first.listen(activeConnectionProvider, (_, _) {});
    await _until(() => first.read(activeConnectionProvider).value != null);
    await Future<void>.delayed(Duration.zero);
    first.dispose();
    await sibling.goOffline();

    host = _Host(const ThisComputer())..as = own;
    final second = app();
    await second.read(activeHostProvider.notifier).ready;
    final remote = HostRef.relay(sibling.deviceId);
    expect(second.read(activeHostProvider), remote);
    expect(second.read(activeHostProvider).name, 'Server', reason: 'named before the account is read');
    second.listen(activeConnectionProvider, (_, _) {});
    await _until(() => second.read(hostLinkProvider(remote))?.status.error != null);
    expect(second.read(activeConnectionProvider).value, isNull);
    expect(second.read(activeHostProvider), remote, reason: 'being away is no reason to work on this computer unasked');

    await sibling.goOnline();
    second.read(remoteConnectionProvider(remote).notifier).retry();
    await _until(() => second.read(activeConnectionProvider).value != null);
  });

  test('signed out on the host is signed out here, and back on this computer', () async {
    final container = app();
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    container.read(activeHostProvider.notifier).select(HostRef.relay(sibling.deviceId));
    host.say(signedOut());
    await _until(() => !account(container).signedIn);
    expect(container.read(activeHostProvider), HostRef.thisComputer);
    expect(clients(server).single.revoked, isTrue);
    expect(secrets.values.keys.where((k) => k.endsWith('.credentials')), isEmpty);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(host.devices, hasLength(1), reason: 'nothing enrols again');
  });

  test('signed out on the host, an expired sign-in from it is not shown any longer', () async {
    final container = app();
    host.lasts = const Duration(seconds: 20);
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    expect(await container.read(relayBackendProvider).currentUser(), isNull, reason: 'it counts as expired');
    container.read(activeHostProvider.notifier).select(HostRef.relay(sibling.deviceId));
    host.say(signedOut());
    await _until(() => !account(container).signedIn);
    expect(container.read(activeHostProvider), HostRef.thisComputer);
  });

  test('a failed enrolment is not told any longer once the host is signed out', () async {
    final container = app();
    host.failure = const DshHttpException(502, 'server away');
    host.say(signedIn());
    await _until(() => account(container).error != null);
    host.say(signedOut());
    await _until(() => account(container).error == null);
    expect((account(container).signedIn, account(container).loggingIn), (false, false));
  });

  test('an enrolment ends a refresh of the sign-in before it', () async {
    final container = app();
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    final controller = container.read(relayAccountProvider.notifier), at = server.url.origin;
    final refresh = controller.refresh();
    expect(account(container).refreshing, isTrue);
    expect(await controller.enroll(at, (device) => host.remoteEnroll(device, serverUrl: at)), isTrue);
    await refresh;
    expect((account(container).signedIn, account(container).refreshing), (true, false));
  });

  test('another account, then another server, each get a device of their own', () async {
    final container = app();
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    final settled = <bool>[];
    final watched = container.listen(relayAccountProvider, (_, now) {
      if (now.value case final value? when !now.isLoading) settled.add(value.signedIn || value.loggingIn);
    });
    host.say(signedIn(account: 'other@example.test'));
    await _until(() => account(container).user?.displayName == 'other@example.test');
    watched.close();
    expect(settled, everyElement(isTrue), reason: 'not shown as signed out on the way');
    expect(clients(server).where((d) => !d.revoked), hasLength(1));

    final elsewhere = await FakeRemoteServer.start();
    addTearDown(elsewhere.close);
    host.as = await FakeRemoteHost.start(elsewhere, name: 'This computer', keys: own.keys, deviceId: own.deviceId);
    host.say(signedIn(at: elsewhere));
    await _until(() => account(container).signedIn && container.read(relayServerProvider) == elsewhere.url.origin);
    await _until(() => clients(server).every((d) => d.revoked));
    expect(clients(elsewhere), hasLength(1));
  });

  /// A person who signed the app itself in, before it followed the host, and works on [sibling].
  Future<(ProviderContainer, String)> ownSignIn() async {
    final container = app();
    await _until(() => container.read(relayAccountProvider).hasValue);
    await container
        .read(relayServerProvider.notifier)
        .loginWithPassword(server: server.url.origin, email: FakeRemoteServer.account, password: FakeRemoteServer.password);
    await _until(() => account(container).signedIn);
    container.read(activeHostProvider.notifier).select(HostRef.relay(sibling.deviceId));
    return (container, account(container).user!.id);
  }

  test('a sign-in of the app\'s own is kept when the host is on the same account', () async {
    final (container, device) = await ownSignIn();
    host.say(signedIn());
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(account(container).user!.id, device);
    expect(container.read(activeHostProvider), HostRef.relay(sibling.deviceId));
    expect(host.devices, isEmpty);
    expect(server.devices[device]!.revoked, isFalse);
  });

  test('an enrolment that fails costs no working sign-in; one that succeeds replaces it', () async {
    final (container, device) = await ownSignIn();
    final stored = {...secrets.values};
    host.failure = const DshHttpException(502, 'server away');
    host.say(signedIn(account: 'other@example.test'));
    await _until(() => account(container).error != null);
    expect((account(container).signedIn, account(container).user!.id), (true, device));
    expect(secrets.values, stored);
    expect(container.read(activeHostProvider), HostRef.relay(sibling.deviceId));
    expect(server.devices[device]!.revoked, isFalse);

    host.failure = null;
    container.invalidate(relayAccountProvider);
    await container.read(hostSignInProvider).follow();
    await _until(() => account(container).user?.displayName == 'other@example.test');
    await _until(() => server.devices[device]!.revoked);
    expect(container.read(activeHostProvider), HostRef.thisComputer, reason: 'it was of the other account');
  });

  test('a host that moves to a server where the app has its own sign-in leaves one device there', () async {
    final elsewhere = await FakeRemoteServer.start();
    addTearDown(elsewhere.close);
    final container = app();
    final servers = container.read(relayServerProvider.notifier);
    await _until(() => container.read(relayAccountProvider).hasValue);
    await servers.loginWithPassword(
      server: elsewhere.url.origin,
      email: FakeRemoteServer.account,
      password: FakeRemoteServer.password,
    );
    await servers.useServer(server.url.origin);
    host.say(signedIn());
    await _until(() => account(container).signedIn);

    host.as = await FakeRemoteHost.start(elsewhere, name: 'This computer', keys: own.keys, deviceId: own.deviceId);
    host.say(signedIn(account: 'other@example.test', at: elsewhere));
    await _until(() => account(container).user?.displayName == 'other@example.test');
    expect(clients(elsewhere), hasLength(2));
    expect(clients(elsewhere).where((d) => !d.revoked), hasLength(1));
    await _until(() => clients(server).every((d) => d.revoked));
  });

  test('an account read anew while the app is being registered gives one device, signed in', () async {
    final container = app();
    await _until(() => container.read(relayAccountProvider).hasValue);
    final reached = Completer<void>(), release = Completer<void>();
    host.gate = () {
      if (!reached.isCompleted) reached.complete();
      return release.future;
    };
    host.say(signedIn());
    await reached.future;
    container.invalidate(relayAccountProvider);
    await container.read(relayAccountProvider.future);
    release.complete();
    await _until(() => account(container).signedIn);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(host.devices, hasLength(1));
    expect(clients(server).where((d) => !d.revoked), hasLength(1));
  });

  test('a host that moves to another server during the enrolment leaves one device, there', () async {
    final elsewhere = await FakeRemoteServer.start();
    addTearDown(elsewhere.close);
    final container = app();
    await _until(() => container.read(relayAccountProvider).hasValue);
    final reached = Completer<void>(), release = Completer<void>();
    host.gate = () {
      if (!reached.isCompleted) reached.complete();
      return release.future;
    };
    host.say(signedIn());
    await reached.future;
    host.as = await FakeRemoteHost.start(elsewhere, name: 'This computer', keys: own.keys, deviceId: own.deviceId);
    host.say(signedIn(at: elsewhere));
    release.complete();
    await _until(() => account(container).signedIn && container.read(relayServerProvider) == elsewhere.url.origin);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(clients(server).where((d) => !d.revoked), isEmpty);
    expect(clients(elsewhere).where((d) => !d.revoked), hasLength(1));
  });

  test('hostOnly and an older host leave the app signed out without an error', () async {
    final container = app();
    await _until(() => container.read(relayAccountProvider).hasValue);
    for (final state in [signedIn(hostOnly: true), signedIn(enrolls: false)]) {
      host.say(state);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((account(container).signedIn, account(container).loggingIn, account(container).error), (false, false, null));
      expect(container.read(relayFollowsHostProvider), isFalse, reason: 'the app offers its own sign-in');
    }
    host.say(signedOut());
    expect(container.read(relayFollowsHostProvider), isTrue);
    expect(host.devices, isEmpty);
  });

  test('a failed enrolment says so, and reading the account afresh tries again', () async {
    final container = app();
    host.failure = const DshHttpException(502, 'server away');
    host.say(signedIn());
    await _until(() => account(container).error != null);
    expect(account(container).error, appL10n.remoteEnrollFailed);
    expect((account(container).signedIn, account(container).loggingIn), (false, false));
    host.failure = null;
    container.invalidate(relayAccountProvider);
    await _until(() => account(container).signedIn);
    expect(account(container).error, isNull);
  });

  test('a device the server refuses is replaced while the host stays signed in', () async {
    final container = app();
    host.say(signedIn());
    await _until(() => account(container).signedIn);
    clients(server).single.revoked = true;
    server.expireAccessTokens(deviceId: account(container).user!.id);
    await container.read(relayAccountProvider.notifier).refresh();
    await _until(() => host.devices.length == 2 && account(container).signedIn);
    expect(account(container).hosts.single.id, sibling.deviceId);
  });

  test('the app names this system to the server', () {
    final backend = DshRemoteRelayBackend(secrets: secrets);
    addTearDown(backend.close);
    final name = {'linux': 'Linux', 'macos': 'macOS', 'windows': 'Windows'}[Platform.operatingSystem]!;
    expect(backend.account.deviceName, 'DSH App ($name)');
    expect(backend.account.platform, 'dsh-app-${Platform.operatingSystem}');
  });

  test('the real host: signed in there, the app enrols, lists the other computer and controls it', () async {
    final home = Directory.systemTemp.createTempSync('host sign in ');
    final container = ProviderContainer(
      retry: (_, _) => null,
      overrides: [
        ...thisComputerOverrides(),
        localHostPlaceProvider.overrideWithValue(RealHost.placeIn(home)),
        agentHostPackageProvider.overrideWith(
          (ref) async => AgentHostPackage(id: '2.0.0+1', files: agentHostSources()),
        ),
        secretStoreProvider.overrideWithValue(secrets),
        webRtcAvailableProvider.overrideWithValue(false),
        networkKicksProvider.overrideWithValue(const Stream.empty()),
      ],
    );
    addTearDown(() async {
      container.dispose();
      await (await RealHost.start(home: home)).stop();
    });
    container.listen(relayAccountProvider, (_, _) {});
    container.listen(hostSignInProvider, (_, _) {});
    await _until(() => container.read(thisComputerProvider).remoteAccount != null);

    final computer = container.read(thisComputerProvider.notifier);
    await computer.remoteLoginPassword(
      FakeRemoteServer.account,
      FakeRemoteServer.password,
      serverUrl: server.url.origin,
    );
    await _until(() => account(container).signedIn);
    final here = container.read(thisComputerProvider).remoteAccount!.hostDeviceId;
    expect(server.devices.keys, contains(here));
    expect(account(container).hosts.map((h) => h.id), unorderedEquals([own.deviceId, sibling.deviceId]));

    final target = account(container).hostById(sibling.deviceId)!;
    container.read(relayBackendProvider).approveHost(target);
    container.read(activeHostProvider.notifier).select(HostRef.relay(target.id, name: target.name));
    container.listen(activeConnectionProvider, (_, _) {});
    await _until(() => container.read(activeConnectionProvider).value != null);
    final connection = container.read(activeConnectionProvider).value!;
    expect((connection.hostId, connection.isThisDevice), (sibling.deviceId, false));
    expect(sibling.handshakes, hasLength(1));
    expect(server.devices[account(container).user!.id]!.descriptor['platform'], 'dsh-app-${Platform.operatingSystem}');

    await computer.remoteLogout();
    await _until(() => !account(container).signedIn);
    expect(container.read(activeHostProvider), HostRef.thisComputer);
  }, skip: missingForRealHost());
}
