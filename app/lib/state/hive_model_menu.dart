// What an agent on one Hive device can be set up with: its models, thinking levels and
// permission modes, read from the host that runs it (docs/design/agent-hive.md).

import 'dart:async';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../l10n/l10n.dart';
import 'agent_backend_state.dart' show agentBackendsRefreshProvider;
import 'hive_state.dart';
import 'hosts_state.dart' show HostRef;

/// An agent on a device of `hiveSourcesProvider`, by that source's `host` and the agent's id there.
typedef HiveMenuTarget = ({HostRef host, String agent});

@immutable
class HiveModelMenu {
  const HiveModelMenu({this.models = const [], this.efforts = const [], this.modes = const []});

  final List<AgentOption> models;

  /// Levels for a model that lists none of its own ([AgentOption.efforts] null). Empty: no such control.
  final List<AgentOption> efforts;
  final List<AgentOption> modes;
}

/// Null data: the device is away, or its version cannot list models. An error: it tried and failed.
class HiveModelMenuController extends AsyncNotifier<HiveModelMenu?> {
  HiveModelMenuController(this.target);

  final HiveMenuTarget target;

  var _again = false;

  @override
  Future<HiveModelMenu?> build() async {
    final again = _again;
    _again = false;
    // A channel switch, a sign-in or an install changes what the agent can offer.
    ref.watch(agentBackendsRefreshProvider);
    // The sources change with every word said in the hive: only another way to the agent asks again.
    final way = ref.watch(hiveSourcesProvider.select(_way));
    if (way == null) return null;
    final lang = appL10n.localeName.startsWith('zh') ? 'zh' : 'en';
    final channel = way.client?.openAgentChannel();
    try {
      final caps = channel != null
          ? await channel.discoverModelMenu(way.agent, refresh: again, lang: lang)
          : await way.watch!.discoverModelMenu(way.agent, refresh: again, lang: lang);
      return caps == null ? null : HiveModelMenu(models: caps.models, efforts: caps.efforts, modes: caps.modes);
    } on DshRemoteException {
      rethrow;
    } on DshException catch (error) {
      // The connection broke under the question. Once the hive notices, [_way] says the device is away.
      throw DshRemoteException('agent-backends/model-list-failed', error.message);
    } finally {
      unawaited(channel?.dispose());
    }
  }

  /// Its own connection, or only the watch of the Host that reaches it. Null while it is away.
  ({DshClient? client, HiveWatch? watch, String agent})? _way(List<HiveSource> sources) {
    final source = sources.where((source) => source.host == target.host).firstOrNull;
    final watch = source?.watch;
    if (source == null || watch == null || watch.connectionLost) return null;
    return source.direct
        // Another account on the same connection brings another watch: its models differ.
        ? (client: source.client, watch: watch, agent: target.agent)
        : (client: null, watch: watch, agent: '${target.agent}@${source.view.id}');
  }

  /// Asks the agent again instead of taking the remembered list; what is shown stays until it answers.
  /// Never throws: a failure is in the state.
  Future<void> refresh() async {
    _again = true;
    ref.invalidateSelf();
    await future.then((_) {}, onError: (Object _) {});
  }
}

final hiveModelMenuProvider = AsyncNotifierProvider.autoDispose
    .family<HiveModelMenuController, HiveModelMenu?, HiveMenuTarget>(
      HiveModelMenuController.new,
      // A wrong account or a missing program does not mend itself; the page offers another try.
      retry: (_, _) => null,
    );
