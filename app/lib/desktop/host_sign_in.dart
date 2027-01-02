// One DSH Remote sign-in per computer: the person signs its host in (设备), and the app follows. It has
// the host register a client device of the app's own, so the computers of the account can be controlled
// from here; it is signed out when the host is, and moves with the host to another account or server.

import 'dart:async';
import 'dart:convert';

import 'package:dsh_client/dsh_client.dart' show RemoteAccountState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../l10n/l10n.dart';
import '../remote/relay/dsh_remote_backend.dart';
import '../state/connection_state.dart';
import '../state/hosts_state.dart';
import 'this_computer.dart';

class HostSignIn {
  HostSignIn(this._ref) {
    _ref.onDispose(() => _retry?.cancel());
    _ref.listen(
      thisComputerProvider.select((c) {
        final a = c.remoteAccount;
        return (c.hostEpoch, a?.signedIn, a?.account, a?.serverUrl, a?.hostOnly, a?.enrollsClient);
      }),
      (_, _) => unawaited(follow()),
    );
    // Signed out otherwise than by [follow]: the server refused the app's device, or 重试 read the account afresh.
    _ref.listen(relayAccountProvider, weak: true, (_, now) {
      final account = now.value;
      if (now.isLoading || account == null || account.signedIn || account.loggingIn || account.error != null) return;
      unawaited(follow());
    });
    unawaited(Future.microtask(follow));
  }

  static const _firstRetry = Duration(seconds: 5), _lastRetry = Duration(minutes: 5);

  final Ref _ref;
  bool _running = false;
  bool _again = false;
  Timer? _retry;
  Duration _wait = _firstRetry;

  /// Brings the app's sign-in in line with the host's.
  Future<void> follow() async {
    _again = true;
    if (_running) return;
    _running = true;
    _retry?.cancel();
    try {
      while (_again && _ref.mounted) {
        _again = false;
        await _step();
      }
    } on Object {
      // The secret store or the preferences refused: a sign-out of the host must still reach the app.
      _later();
    } finally {
      _running = false;
    }
  }

  void _later() {
    if (!_ref.mounted) return;
    _retry = Timer(_wait, () => unawaited(follow()));
    _wait = _wait * 2 > _lastRetry ? _lastRetry : _wait * 2;
  }

  Future<void> _step() async {
    final host = _ref.read(thisComputerProvider).remoteAccount;
    // Not known yet: what the app stored keeps working meanwhile.
    if (host == null) return;
    final wanted = host.signedIn && !host.hostOnly;
    // Too old to register the app: 设备 says so.
    if (wanted && !host.enrollsClient) return;
    await _ref.read(relayServerProvider.notifier).ready;
    if (!_ref.mounted) return;
    final server = DshRemoteRelayBackend.normalizeServer(host.serverUrl);
    final sameServer = (_ref.read(relayServerProvider) ?? defaultRelayServer) == server;
    // A build still reading the account would put it back after a change here.
    await _ref.read(relayAccountProvider.future);
    if (!_ref.mounted) return;
    // What is stored, not what is shown: an account read while the app was being registered shows none.
    final user = await _ref.read(relayBackendProvider).currentUser();
    if (!_ref.mounted) return;
    if (!wanted) {
      // One that expired is no longer stored, but still shown.
      if ((user ?? _ref.read(relayAccountProvider).value?.user)?.viaHost == true) {
        await _ref.read(relayAccountProvider.notifier).logout();
        if (!_ref.mounted) return;
      }
      if (_ref.read(relayAccountProvider).value?.error == appL10n.remoteEnrollFailed) _ref.invalidate(relayAccountProvider);
      return;
    }
    // Also a sign-in of the app's own, from before it followed the host.
    if (sameServer && user?.displayName == host.account) return;
    final computer = _ref.read(thisComputerProvider.notifier);
    final signedIn = await _ref
        .read(relayAccountProvider.notifier)
        .enroll(server, (device) => computer.remoteEnroll(device, serverUrl: server));
    if (!_ref.mounted) return;
    if (!signedIn) return _later();
    _wait = _firstRetry;
    // The computer in use failed for want of a sign-in.
    final active = _ref.read(activeHostProvider);
    if (active.kind == HostKind.relay && _ref.exists(remoteConnectionProvider(active))) {
      _ref.read(remoteConnectionProvider(active).notifier).retry();
    }
  }
}

/// Whether the app's sign-in comes from this host. A host only paired with a phone has none to give: the app keeps its own.
bool hostSignsAppIn(RemoteAccountState? host) => host != null && host.enrollsClient && !(host.signedIn && host.hostOnly);

/// Kept by the desktop app (main.dart).
final hostSignInProvider = Provider<HostSignIn>(HostSignIn.new);

/// This computer as the account knows it. Remembered, so that it stays out of the list while its host starts.
class ThisRelayDevice extends Notifier<OwnRelayDevice?> {
  static const prefsKey = 'desktop_own_relay_device';

  static OwnRelayDevice? _of(ThisComputer computer) => switch (computer.remoteAccount) {
    final a? when a.hostDeviceId != null && a.hostIdentityKey != null => (
      id: a.hostDeviceId!,
      identityKey: a.hostIdentityKey!,
    ),
    _ => null,
  };

  @override
  OwnRelayDevice? build() {
    ref.listen(thisComputerProvider.select(_of), (_, now) {
      if (now == null) return;
      state = now;
      unawaited(_remember(now));
    });
    final known = _of(ref.read(thisComputerProvider));
    unawaited(known == null ? _restore() : _remember(known));
    return known;
  }

  Future<void> _remember(OwnRelayDevice device) async => (await SharedPreferences.getInstance()).setString(
    prefsKey,
    jsonEncode({'id': device.id, 'identityKey': device.identityKey}),
  );

  Future<void> _restore() async {
    final raw = (await SharedPreferences.getInstance()).getString(prefsKey);
    if (raw == null || !ref.mounted || state != null) return;
    final json = jsonDecode(raw) as Map;
    state = (id: json['id'] as String, identityKey: json['identityKey'] as String);
  }
}

final thisRelayDeviceProvider = NotifierProvider<ThisRelayDevice, OwnRelayDevice?>(ThisRelayDevice.new);
