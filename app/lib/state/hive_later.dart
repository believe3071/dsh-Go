// What agents settled on for later, as the hive page lists it: now, or at an earlier moment.

import 'package:dsh_client/dsh_client.dart';
import 'package:flutter/foundation.dart';

@immutable
class HiveLaterItem {
  const HiveLaterItem({
    required this.id,
    required this.device,
    required this.later,
    required this.state,
    required this.agent,
    required this.name,
    this.elsewhere = false,
    this.place,
  });

  /// Its own among those of all devices.
  final String id;

  /// The device that keeps it, as its place in the model's devices.
  final int device;
  final HiveLater later;

  /// At the moment shown, which may be an earlier one than [later] tells of.
  final HiveLaterState state;

  /// Who is to do it, and on which device.
  final String agent;
  final String name;
  final String? place;

  /// To be done on another device than the one that keeps it.
  final bool elsewhere;

  bool get open => state == HiveLaterState.waiting || state == HiveLaterState.sent;
  bool get broken => state == HiveLaterState.failed || state == HiveLaterState.interrupted;
}

/// Where [later] stood at [until] (null: now); null before it was settled on. Of its past only
/// the last change is known: before that it waited.
HiveLaterState? hiveLaterStateAt(HiveLater later, int? until) {
  if (until == null) return later.state;
  if (later.time > until) return null;
  return (later.changed ?? later.time) > until ? HiveLaterState.waiting : later.state;
}

/// What came of a thing stands a little longer: a failure as long as the page looks back.
const _doneFor = 10 * 60_000, _brokenFor = 60 * 60_000;

/// Those of [items] worth a line at [moment], what went wrong first, then what comes first.
List<HiveLaterItem> hiveLaterListed(List<HiveLaterItem> items, int moment) {
  int rank(HiveLaterItem item) => switch (item.state) {
    HiveLaterState.failed || HiveLaterState.interrupted => 0,
    HiveLaterState.sent => 1,
    HiveLaterState.waiting => item.later.at != null ? 2 : 3,
    HiveLaterState.done || HiveLaterState.cancelled => 4,
  };
  int since(HiveLaterItem item) => moment - (item.later.changed ?? item.later.time);
  return [
    for (final item in items)
      if (item.open ||
          (item.broken && since(item) < _brokenFor) ||
          (item.state == HiveLaterState.done && since(item) < _doneFor))
        item,
  ]..sort((a, b) {
    final order = rank(a) - rank(b);
    if (order != 0) return order;
    return rank(a) == 2 ? a.later.at!.compareTo(b.later.at!) : a.later.time.compareTo(b.later.time);
  });
}
