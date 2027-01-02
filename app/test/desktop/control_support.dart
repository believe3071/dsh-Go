// Other computers to control, over faked providers: a DSH Remote account with three, one of them
// paired here too, one more paired, an SSH host; and how the link to the one in use is doing.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_app/desktop/this_computer.dart';
import 'package:dsh_app/desktop/ui/desktop_layout_state.dart';
import 'package:dsh_app/state/computers_state.dart';
import 'package:dsh_app/state/connection_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;

import '../remote/support/fake_relay.dart';
import 'support.dart';

String _key(int byte) => base64Url.encode(List.filled(32, byte)).replaceAll('=', '');

final server = RelayHost(id: 'server', name: '家里的服务器', online: true, platform: 'linux', identityKey: _key(1));
final studio = RelayHost(id: 'studio', name: '工作室 Mac Studio', online: true, platform: 'darwin', identityKey: _key(2));
final nas = RelayHost(id: 'nas', name: '书房 NAS', online: false, platform: 'linux', identityKey: _key(3));

/// The same machine as [studio].
final pairedStudio = PairedComputer(id: 'pc-studio', name: '工作室 Mac Studio', key: _key(2), addresses: const ['192.168.1.20:47120']);
final pairedLaptop = PairedComputer(id: 'pc-laptop', name: '旧笔记本', key: _key(4), addresses: const ['192.168.1.31:47120']);

const gpu = SshHostConfig(
  id: 'gpu',
  name: 'GPU 训练机',
  host: '10.0.0.5',
  user: 'root',
  auth: SshAuthMethod.password,
  hostKeyType: 'ssh-ed25519',
  hostKeyFingerprint: 'SHA256:pinned-gpu',
);

RelayAccountState onAccount(List<RelayHost> hosts, {bool failed = false}) => RelayAccountState(
  available: true,
  user: const RelayUser(id: 'u', displayName: 'chimney'),
  hosts: hosts,
  hostsFailed: failed,
);

class FakeAccount extends RelayAccountController {
  FakeAccount(this.initial, [this.hold]);

  /// A directory read takes until this.
  final Future<void>? hold;

  /// Null: still loading.
  final RelayAccountState? initial;
  int refreshes = 0;
  int builds = 0;

  @override
  Future<RelayAccountState> build() {
    builds++;
    return initial == null ? Completer<RelayAccountState>().future : Future.value(initial);
  }

  void set(RelayAccountState next) => state = AsyncData(next);

  @override
  Future<void> refresh() async {
    refreshes++;
    await hold;
  }
}

class _Computers extends ComputersController {
  _Computers(this.items);

  final List<PairedComputer> items;

  @override
  ComputersState build() => ComputersState(computers: items, loaded: true);
}

class _Hosts extends HostsController {
  _Hosts(this.items);

  final List<SshHostConfig> items;

  @override
  HostsState build() => HostsState(ssh: items, loaded: true);

  @override
  Future<void> get ready async {}
}

class FakeActive extends ActiveHostController {
  FakeActive(this.initial);

  final HostRef initial;

  @override
  HostRef build() => initial;

  @override
  void select(HostRef host) => state = host;
}

class _Connection extends RemoteConnectionController {
  _Connection(super.host, this.retries);

  final List<HostRef> retries;

  @override
  Future<HostConnection?> build() async => null;

  @override
  void retry() => retries.add(host);
}

RemoteAccountState hostAccount({
  bool signedIn = true,
  bool hostOnly = false,
  List<RelayHost>? hosts,
  List<String> inHive = const [],
}) => RemoteAccountState(
  serverUrl: 'https://dsh.r2049.cn',
  signedIn: signedIn,
  hostOnly: hostOnly,
  account: signedIn ? 'chimney' : null,
  status: signedIn ? RemoteAccountStatus.connected : RemoteAccountStatus.off,
  connectedHostIds: inHive,
  hosts: [
    for (final h in hosts ?? [server, studio, nas])
      RemoteAccountHost(
        id: h.id,
        name: h.name,
        platform: h.platform ?? '',
        online: h.online,
        identityKey: h.identityKey,
        harnessVersion: h.id == 'server' ? '0.4.1' : null,
        connected: inHive.contains(h.id),
      ),
  ],
);

class ControlFakes {
  ControlFakes({
    this.active = HostRef.thisComputer,
    this.link = const HostLinkStatus(HostLinkPhase.connected),
    RelayAccountState? app,
    bool loading = false,
    RemoteAccountState? account,
    this.computers = const [],
    this.ssh = const [],
    FakeComputer? computer,
    Future<void>? hold,
  }) : account = FakeAccount(loading ? null : app ?? onAccount([server, studio, nas]), hold),
       backend = FakeRelayBackend(hosts: [server, studio, nas]),
       computer =
           computer ??
           FakeComputer(
             ThisComputer(
               phase: ThisComputerPhase.ready,
               gateway: sampleGateway(pairing: samplePairing()),
               remoteAccount: account ?? hostAccount(),
             ),
           );

  final HostRef active;
  final HostLinkStatus link;
  final FakeAccount account;
  final FakeRelayBackend backend;
  final FakeComputer computer;
  final List<PairedComputer> computers;
  final List<SshHostConfig> ssh;
  final retries = <HostRef>[];

  List<Override> overrides({DesktopLayout layout = const DesktopLayout(loaded: true)}) => [
    ...desktopOverrides(fake: computer, layout: layout),
    defaultHostProvider.overrideWithValue(HostRef.thisComputer),
    activeHostProvider.overrideWith(() => FakeActive(active)),
    relayBackendProvider.overrideWithValue(backend),
    relayAccountProvider.overrideWith(() => account),
    computersProvider.overrideWith(() => _Computers(computers)),
    hostsProvider.overrideWith(() => _Hosts(ssh)),
    hostLinkStatusProvider.overrideWith((ref, host) => Stream.value(link)),
    remoteConnectionProvider.overrideWith2((host) => _Connection(host, retries)),
  ];
}

const linkFailed = HostLinkStatus(
  HostLinkPhase.failed,
  error: HostLinkError(HostLinkErrorKind.hostOffline, '对方电脑不在线，可能关机或断网了', retryable: true),
);
