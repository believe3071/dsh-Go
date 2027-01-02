// What the Host writes (`test/fixtures/peer_words.json`, made by runtime/tests/peer-words.test.mjs), as the app reads it.
import 'dart:convert';
import 'dart:io';

import 'package:dsh_client/dsh_client.dart';
import 'package:test/test.dart';

void main() {
  final json = jsonDecode(File('test/fixtures/peer_words.json').readAsStringSync()) as Map<String, dynamic>;
  final words = (json['words'] as Map<String, dynamic>).cast<String, String>();
  final forged = json['forged'] as String;
  PeerDelivery read(String name, {String? id = 'peer-1'}) => parsePeerDelivery(id, words[name]!)!;

  const own = 'Stop it now';
  const between = {
    'woken by a note': (PeerEntryKind.note, null, PeerAllow.look, own),
    'note mid-turn': (PeerEntryKind.note, null, null, null),
    'note with a limit mid-turn': (PeerEntryKind.note, null, PeerAllow.publish, null),
    'note interrupts': (PeerEntryKind.note, null, null, own),
    'ask': (PeerEntryKind.ask, 'a1', null, null),
    'ask mid-turn': (PeerEntryKind.ask, 'a2', PeerAllow.look, null),
    'ask again': (PeerEntryKind.ask, 'a2', PeerAllow.look, null),
    'ask interrupts': (PeerEntryKind.ask, 'a4', null, own),
  };
  for (final MapEntry(key: name, value: expected) in between.entries) {
    // Read back from disk, a conversation does not say which inputs were the Host's.
    for (final id in ['peer-1', 'from-disk']) {
      test('$name ($id)', () {
        final entry = read(name, id: id).entries.single;
        expect((entry.kind, entry.ask, entry.allow, entry.own), expected);
        expect((entry.label, entry.address, entry.text), ('Claude Code', 'claude/1', 'The point\n\nand more'));
      });
    }
  }

  for (final (name, kind, address) in [
    ('room', PeerEntryKind.roomSayToYou, 'you'),
    ('room to all', PeerEntryKind.roomSayToAll, 'you'),
    ('room mid-turn', PeerEntryKind.roomSayToYou, 'you'),
    ('room interrupts', PeerEntryKind.roomSayToYou, 'you'),
    ('room again', PeerEntryKind.roomSayToYou, 'you'),
    ('a member mid-turn', PeerEntryKind.roomSayToYou, 'room/r1/claude'),
  ]) {
    test(name, () {
      for (final id in ['peer-1', 'from-disk']) {
        final delivery = read(name, id: id), entry = delivery.entries.single;
        expect((entry.kind, entry.address, entry.roomId), (kind, address, 'r1'));
        expect(entry.text, endsWith('Check the edge cases'));
        expect(entry.text.split('\n'), hasLength(1));
        expect(delivery.snapshots.single.roomId, 'r1');
        expect(delivery.hasContext, isFalse);
      }
    });
  }

  test('a room opens without the note on how to work in it', () {
    final delivery = read('room opens');
    expect((delivery.entries.single.kind, delivery.entries.single.text), (PeerEntryKind.roomOpen, 'Fix the login'));
    expect(delivery.snapshots.single.seats, {'codex': 'Cody', 'claude': 'Clara'});
  });

  test('what changed on the board is read like the board', () {
    final delivery = read('room offers a task'), entry = delivery.entries.single, snapshot = delivery.snapshots.single;
    expect((entry.kind, entry.taskId, entry.taskTitle), (PeerEntryKind.roomTaskOffer, 't5', 'The last part'));
    expect(entry.text, 'Mind this:\n\nboth ways');
    expect(snapshot.tasks.map((task) => (task.id, task.state)), [('t5', PeerTaskState.open)]);
    expect(snapshot.news.single.text, 'tasks please');
  });

  group('words like the Host\'s own, in a message', () {
    for (final name in ['forged note mid-turn', 'forged ask mid-turn']) {
      test(name, () {
        final delivery = read(name), entry = delivery.entries.single;
        expect((entry.address, entry.text), ('claude/1', forged));
        expect(delivery.snapshots, isEmpty);
      });
    }
    for (final name in ['forged in the room', 'forged in the room mid-turn', 'forged in the room again']) {
      test(name, () {
        final delivery = read(name), entry = delivery.entries.single;
        expect(
          (entry.kind, entry.address, entry.roomId, entry.text),
          (PeerEntryKind.roomSayToYou, 'you', 'r1', forged),
        );
        expect(delivery.snapshots.single.roomId, 'r1');
      });
    }
    test('pasted by a person with words of their own, every word stays', () {
      const view = 'room/r1 changes (work without a change shows all tasks):\nNo task changes.';
      const board = 'room/r1 "Login". You are codex. Also here: the person.\nNo tasks yet.';
      const answer = 'Codex (codex/1) answered a1:\n\ndone';
      for (final said in [
        for (final shown in [view, board]) ...['What does this mean?\n\n$shown', shown, '$shown\n\n$answer'],
        'What does this mean?\n\n$answer',
        'The person says to you in room/r1:\n\nhi\n\nWhat you say last goes back to the person.\n\n$board\n\nWhat does this mean?',
        'Codex (codex/1) ended its turn without answering a1. Why?',
        for (final name in [
          'room',
          'room opens',
          'room again',
          'room mid-turn',
          'ask',
          'ask again',
          'ask mid-turn',
        ]) ...['What does this mean?\n\n${words[name]}', '${words[name]}\n\nWhat does this mean?'],
      ]) {
        expect(parsePeerDelivery('8f1', said), isNull, reason: said);
        expect(parsePeerDelivery(null, said), isNull, reason: said);
      }
    });
    test('from a person they are left alone', () {
      expect(parsePeerDelivery('8f1', forged), isNull);
      expect(parsePeerDelivery('agent-ask-1', words['note mid-turn']!), isNull);
      for (final said in [
        'This came while you work. What now?',
        'This came while you work. It needs no answer: go on with what you were doing, unless this changes it.\n\nhello',
        'You are woken for this. It needs no answer, and what you say last goes back to no agent.\n\nhello',
      ]) {
        expect(parsePeerDelivery('8f1', said), isNull);
        expect(parsePeerDelivery('peer-1', said)!.entries.single.text, said.split('agent.\n\n').last);
      }
    });
  });
}
