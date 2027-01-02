/// The files another agent handed over with its words ([PeerFileItem.ref]), read from the
/// Host that keeps them.
library;

import 'dart:convert';
import 'dart:typed_data';

import 'agent_backends_api.dart';
import 'errors.dart';
import 'json.dart';

/// Bytes asked for at a time.
const _windowBytes = 512 * 1024;

extension HandedFiles on AgentChannel {
  /// Up to [length] bytes (0 only describes the file) from [offset] of the file kept as [ref].
  Future<HiveMadeWindow> readHanded(String ref, {int offset = 0, required int length}) async {
    final reply = asMapOrEmpty(await request('hand-read', {'ref': ref, 'offset': offset, 'length': length}));
    final data = asString(reply['data']), size = asInt(reply['size']), version = asString(reply['version']);
    if (data == null || size == null || version == null) {
      throw const DshProtocolException('hand-read: the reply has no window');
    }
    return (
      data: base64Decode(data),
      offset: asInt(reply['offset']) ?? offset,
      size: size,
      mtimeMs: asInt(reply['mtimeMs']),
      version: version,
      changed: false,
    );
  }

  /// All of the file kept as [ref].
  Future<Uint8List> handedFile(String ref) async {
    final bytes = BytesBuilder(copy: false);
    String? version;
    for (;;) {
      final window = await readHanded(ref, offset: bytes.length, length: _windowBytes);
      // An agent there may write over it meanwhile.
      if ((version ??= window.version) != window.version) {
        throw const DshProtocolException('hand-read: the file changed while it was read');
      }
      bytes.add(window.data);
      if (bytes.length >= window.size) return bytes.takeBytes();
      if (window.data.isEmpty) throw const DshProtocolException('hand-read: the file ended early');
    }
  }
}
