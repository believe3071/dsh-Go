import 'package:dsh_app/remote/direct/direct_host.dart';
import 'package:dsh_app/remote/secret_store.dart';
import 'package:dsh_app/state/direct_hosts_state.dart';
import 'package:dsh_app/state/hosts_state.dart';
import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

class _Prefs extends InMemorySharedPreferencesStore {
  _Prefs() : super.withData({});

  bool refuseFlag = false;
  final stored = <String, Object>{};

  @override
  Future<Map<String, Object>> getAll() async => Map<String, Object>.of(stored);

  @override
  Future<bool> setValue(String valueType, String key, Object value) async {
    if (refuseFlag && key == 'flutter.${DirectHosts.prefsKey}') return false;
    stored[key] = value;
    return true;
  }

  @override
  Future<bool> remove(String key) async {
    stored.remove(key);
    return true;
  }
}

class _Vault extends MemorySecretStore {
  bool unavailable = false;

  @override
  Future<void> write(String key, String value) async {
    if (unavailable) throw StateError('vault unavailable');
    await super.write(key, value);
  }

  @override
  Future<void> delete(String key) async {
    if (unavailable) throw StateError('vault unavailable');
    await super.delete(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final url = Uri.parse('https://fixture.invalid/dsh');
  late _Vault vault;
  late _Prefs backend;
  late SharedPreferencesStorePlatform previousStore;
  late ProviderContainer scope;
  DirectHosts hosts() => scope.read(directHostsProvider.notifier);

  Future<DirectHost> save(String name, {DirectHost? existing}) => hosts().saveSession(
    name: name,
    url: url,
    session: DshCookie(name: 'dummy', value: name, authority: url.authority),
    existing: existing,
  );

  setUp(() async {
    previousStore = SharedPreferencesStorePlatform.instance;
    SharedPreferences.resetStatic();
    backend = _Prefs();
    SharedPreferencesStorePlatform.instance = backend;
    vault = _Vault();
    scope = ProviderContainer(overrides: [secretStoreProvider.overrideWithValue(vault)]);
    await scope.read(directHostsProvider.future);
  });

  tearDown(() {
    scope.dispose();
    SharedPreferences.resetStatic();
    SharedPreferencesStorePlatform.instance = previousStore;
  });

  test('failed creation never reappears in the cached host list or on disk', () async {
    backend.refuseFlag = true;
    await expectLater(save('unlisted'), throwsStateError);
    expect(vault.values, isEmpty);
    scope.invalidate(directHostsProvider);
    expect(await scope.read(directHostsProvider.future), isEmpty);
    backend.refuseFlag = false;
    vault.unavailable = true;
    await expectLater(save('no session'), throwsStateError);
    await (await SharedPreferences.getInstance()).reload();
    scope.invalidate(directHostsProvider);
    expect(await scope.read(directHostsProvider.future), isEmpty);
  });

  for (final failure in ['preferences', 'vault']) {
    test('a $failure failure leaves the original login, active host and saved list usable', () async {
      final host = await save('original');
      final original = vault.values.values.single;
      final active = scope.read(activeHostProvider.notifier);
      await active.ready;
      active.select(HostRef.direct(host.id));
      backend.refuseFlag = failure == 'preferences';
      vault.unavailable = failure == 'vault';

      await expectLater(save('replacement', existing: host), throwsStateError);
      expect(vault.values.values.single == original, isTrue);
      await expectLater(hosts().remove(host), throwsStateError);
      expect(vault.values.values.single == original, isTrue);
      expect(scope.read(activeHostProvider), HostRef.direct(host.id));
      expect(scope.read(directHostsProvider).requireValue.single, same(host));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getStringList(DirectHosts.prefsKey), hasLength(1));
      await prefs.reload();
      scope.invalidate(directHostsProvider);
      final restored = (await scope.read(directHostsProvider.future)).single;
      expect(restored.name, host.name);
      expect(restored.id, host.id);

      backend.refuseFlag = false;
      vault.unavailable = false;
      final edited = await save('retry', existing: restored);
      expect(edited.id, host.id);
      expect(vault.values.values.single != original, isTrue);
      await hosts().remove(edited);
      expect(scope.read(activeHostProvider), HostRef.local);
      expect(vault.values, isEmpty);
    });
  }
}
