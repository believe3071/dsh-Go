// Files another agent handed over, kept by the Host this conversation runs on.

import 'dart:async';
import 'dart:typed_data';

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'agent_backend_state.dart';
import 'artifact_files.dart';

typedef HandedFileLoader = Future<Uint8List> Function();

const _cannot = ['unknown-op', 'unsupported', 'not-found'];

/// One channel for all the files on screen.
final _channelProvider = Provider.autoDispose<AgentChannel?>((ref) {
  final client = ref.watch(agentBackendsConnectionProvider)?.client;
  if (client == null || !client.canReachAgentBackends) return null;
  final channel = client.openAgentChannel();
  ref.onDispose(() => unawaited(channel.dispose()));
  return channel;
});

/// How to get the file the Host keeps under a ref; null once it says that it cannot give it:
/// it is too old (`unknown-op`), or cleared the file away.
final handedFileProvider = FutureProvider.autoDispose.family<HandedFileLoader?, String>((ref, id) async {
  final client = ref.watch(agentBackendsConnectionProvider)?.client, channel = ref.watch(_channelProvider);
  if (client == null || channel == null) return null;
  try {
    await channel.readHanded(id, length: 0);
  } on DshException catch (error) {
    if (error is DshRemoteException && _cannot.any(error.code.endsWith)) return null;
    // Anything else may pass: the preview says so, and tries again.
  }
  // A channel of its own, so leaving the conversation does not end a download.
  return () async {
    final channel = client.openAgentChannel();
    try {
      return await channel.handedFile(id);
    } on DshRemoteException catch (error) {
      if (error.code.endsWith('not-found')) throw const ArtifactError('missing');
      rethrow;
    } finally {
      unawaited(channel.dispose());
    }
  };
}, retry: (_, _) => null);
