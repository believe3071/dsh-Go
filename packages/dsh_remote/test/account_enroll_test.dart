// Signing in through a Host that is signed in already (RemoteAccount.enroll), as the desktop app does.
import 'dart:convert';
import 'dart:io';

import 'package:dsh_remote/dsh_remote.dart';
import 'package:test/test.dart';

import 'support/fake_remote.dart';

class _FailingStore extends MemorySecretStore {
  bool fails = false;

  @override
  Future<void> write(String key, String value) {
    if (fails && key.endsWith('.credentials')) throw const FileSystemException('full');
    return super.write(key, value);
  }
}

Future<void> _until(bool Function() done) async {
  for (var i = 0; !done(); i++) {
    if (i > 200) fail('it did not happen');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  late FakeRemoteServer server;
  late String hostToken;
  final sent = <Map<String, Object?>>[];

  setUp(() async {
    sent.clear();
    server = await FakeRemoteServer.start();
    final api = RemoteServerApi(server.url);
    final tokens = await api.registerDevice(
      DeviceDescriptor(
        deviceId: '0198c5f0-0000-7000-8000-000000000001',
        name: 'This computer',
        role: 'host',
        platform: 'darwin',
        identityKey: X25519KeyPair.generate().publicKeyBase64Url,
        clientVersion: '1.0.0',
      ),
      server.mintWebToken(),
    );
    hostToken = tokens.accessToken;
  });
  tearDown(() => server.close());

  /// What the Host does with the app's descriptor.
  Future<Map<String, Object?>> viaHost(Map<String, Object?> device) async {
    sent.add(device);
    final client = HttpClient();
    try {
      final request = await client.postUrl(server.url.resolve('/api/v1/devices/register-owned-role'));
      request.headers
        ..contentType = ContentType.json
        ..set(HttpHeaders.authorizationHeader, 'Bearer $hostToken');
      request.write(jsonEncode({'v': 1, 'device': device}));
      final response = await request.close();
      final tokens = jsonDecode(await utf8.decodeStream(response));
      return {'serverUrl': server.url.origin, 'account': FakeRemoteServer.account, 'tokens': tokens};
    } finally {
      client.close();
    }
  }

  RemoteAccount open(SecretStore store) {
    final account = RemoteAccount(secrets: store, serverUrl: server.url, platform: 'dsh-app-macos');
    addTearDown(account.close);
    return account;
  }

  test('enrols with its own identity, keeps the private key, and restores without enrolling again', () async {
    final store = MemorySecretStore();
    final account = open(store);
    final user = await account.enroll(viaHost);
    expect((user.account, user.provider), (FakeRemoteServer.account, RemoteUser.hostProvider));

    final identity = jsonDecode(store.values.entries.singleWhere((e) => e.key.endsWith('.identity')).value) as Map;
    expect(sent.single['identityKey'], identity['publicKey']);
    expect((sent.single['role'], sent.single['platform']), ('client', 'dsh-app-macos'));
    expect(jsonEncode(sent.single), isNot(contains(identity['privateKey'] as String)));

    final again = open(MemorySecretStore(store.values));
    expect((await again.currentUser())?.deviceId, user.deviceId);
    await again.refresh();
    expect((await again.listHosts()).single.name, 'This computer');
    expect(sent, hasLength(1));
  });

  test('the next enrolment is another device, and sign-out revokes only the app', () async {
    final account = open(MemorySecretStore());
    final first = await account.enroll(viaHost);
    await account.logout();
    expect(server.devices[first.deviceId]!.revoked, isTrue);
    expect(await account.currentUser(), isNull);
    final second = await account.enroll(viaHost);
    expect(second.deviceId, isNot(first.deviceId));
    expect(sent.first['identityKey'], isNot(sent.last['identityKey']));
  });

  test('the sign-in there is outlives a failed enrolment, also one that cannot be stored', () async {
    final store = _FailingStore();
    final account = open(store);
    final first = await account.loginWithPassword(FakeRemoteServer.account, FakeRemoteServer.password);
    await expectLater(account.enroll((_) async => throw StateError('away')), throwsA(isA<RemoteConnectException>()));
    final kept = {...store.values};
    store.fails = true;
    await expectLater(account.enroll(viaHost), throwsA(isA<RemoteConnectException>()));
    store.fails = false;
    expect(store.values, kept);
    expect((await account.currentUser())?.deviceId, first.deviceId);
    await account.refresh();
    await _until(() => server.devices[sent.single['deviceId']]!.revoked);

    final second = await account.enroll(viaHost);
    await _until(() => server.devices[first.deviceId]!.revoked);
    expect((await open(MemorySecretStore(store.values)).currentUser())?.deviceId, second.deviceId);
  });

  test('a failed enrolment keeps a sign-in made through another account object on the same store', () async {
    final store = _FailingStore();
    final account = open(store);
    expect(await account.currentUser(), isNull);
    final other = await open(store).enroll(viaHost);
    store.fails = true;
    await expectLater(account.enroll(viaHost), throwsA(isA<RemoteConnectException>()));
    store.fails = false;
    expect((await open(MemorySecretStore(store.values)).currentUser())?.deviceId, other.deviceId);
  });

  test('tokens of another server, or none, leave it signed out', () async {
    final account = open(MemorySecretStore());
    await expectLater(
      account.enroll((device) async => {...await viaHost(device), 'serverUrl': 'https://elsewhere.example'}),
      throwsA(isA<RemoteConnectException>()),
    );
    await expectLater(
      account.enroll((device) async => {'serverUrl': server.url.origin, 'account': 'a'}),
      throwsA(isA<RemoteConnectException>()),
    );
    expect(await account.currentUser(), isNull);
  });
}
