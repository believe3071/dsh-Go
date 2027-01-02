part of 'agent_backends_api.dart';

/// What a device is and what it can build, as its Host found out. Only what the Host told is set.
typedef HiveDeviceCard = ({
  String? os,
  String? arch,
  int? cores,
  int? memoryGb,

  /// Versions by the tool's own name (`node`).
  Map<String, String> tools,

  /// `web`, `android`, `ios`, `macos`, `windows`, `linux`, `docker`.
  List<String> builds,
});

enum HiveLaterState { waiting, sent, done, failed, interrupted, cancelled }

/// Something an agent settled on for later. Addresses are `<agent>[/<session>][@<host>]`.
typedef HiveLater = ({
  String id,

  /// What it waits for, one of these: a moment in milliseconds, an agent's turn to end, an event.
  int? at,
  String? after,
  String afterLabel,
  String? event,

  /// Who is to do it, and who settled on it.
  String to,
  String toLabel,
  String by,
  String byLabel,
  String text,
  HiveLaterState state,

  /// Why it failed or was broken off, in the Host's own words.
  String? why,

  /// When it was settled on, and when [state] last changed, in milliseconds.
  int time,
  int? changed,
});

// Another device's words: nothing in them may break a line or turn the text around it.
final _unseen = RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f\u200b\u200e\u200f\u202a-\u202e\u2028\u2029\u2060-\u2069\ufeff]');

String? _toldText(Object? value, int most) {
  if (value is! String) return null;
  final text = value.replaceAll(_unseen, '').trim();
  if (text.isEmpty) return null;
  return text.length <= most ? text : String.fromCharCodes(text.runes.take(most));
}

String? _toldLine(Object? value, int most) =>
    _toldText(value is String ? value.replaceAll(RegExp(r'\s+'), ' ') : null, most);

int? _toldCount(Object? value, int most) =>
    value is num && value.isFinite && value >= 1 && value <= most ? value.round() : null;

HiveDeviceCard? _cardOf(Object? json) {
  final map = asMap(json);
  if (map == null) return null;
  final card = (
    os: _toldLine(map['os'], 40),
    arch: _toldLine(map['arch'], 16),
    cores: _toldCount(map['cores'], 4096),
    memoryGb: _toldCount(map['memoryGb'], 1 << 20),
    tools: Map.fromEntries(
      asMapOrEmpty(map['tools']).entries
          .map((tool) => (_toldLine(tool.key, 20), _toldLine(tool.value, 20)))
          .where((tool) => tool.$1 != null && tool.$2 != null)
          .take(16)
          .map((tool) => MapEntry(tool.$1!, tool.$2!)),
    ),
    builds: {for (final build in asListOrEmpty(map['builds'])) ?_toldLine(build, 20)}.take(12).toList(),
  );
  final empty =
      card.os == null && card.cores == null && card.memoryGb == null && card.tools.isEmpty && card.builds.isEmpty;
  return empty ? null : card;
}

HiveLater? _laterOf(JsonMap map, String id) {
  final state = HiveLaterState.values.asNameMap()[map['state']];
  final to = _toldLine(map['to'], 200), text = _toldText(map['text'], 2000);
  if (state == null || to == null || text == null) return null;
  final when = asMapOrEmpty(map['when']), at = when['at'];
  return (
    id: id,
    at: at is String ? DateTime.tryParse(at)?.millisecondsSinceEpoch : null,
    after: _toldLine(when['after'], 200),
    afterLabel: _toldLine(when['label'], 60) ?? '',
    event: _toldLine(when['event'], 64),
    to: to,
    toLabel: _toldLine(map['toLabel'], 60) ?? '',
    by: _toldLine(map['by'], 200) ?? '',
    byLabel: _toldLine(map['byLabel'], 60) ?? '',
    text: text,
    state: state,
    why: _toldLine(map['why'], 300),
    time: asInt(map['time']) ?? 0,
    changed: asInt(map['changed']),
  );
}

const _mostLater = 200;

/// Takes in one `{later: …}` of a Host's directory. One that came to nothing readable
/// (`gone`, a day after it ended) is dropped.
void _hearLater(Map<String, HiveLater> kept, Object? json) {
  final map = asMap(json), id = asString(map?['id']);
  if (map == null || id == null || id.isEmpty || id.length > 64) return;
  final later = _laterOf(map, id);
  if (later == null) {
    kept.remove(id);
    return;
  }
  kept[id] = later;
  if (kept.length > _mostLater) {
    bool over(HiveLater each) => each.state != HiveLaterState.waiting && each.state != HiveLaterState.sent;
    // One still to come stays: it runs all the same, and here is where it can be taken back.
    kept.remove(kept.values.where(over).firstOrNull?.id);
  }
}
