import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/services/join_mic.dart';

void main() {
  test('muting before the join has got anywhere is remembered', () {
    final mic = JoinMic();
    final join = mic.begin(enabled: true);
    expect(mic.note(false), isTrue);
    expect(mic.wanted(join), isFalse);
    expect(mic.finish(join), isFalse);
    expect(mic.note(true), isFalse, reason: 'later changes go to the SDK');
  });

  test('an abandoned call does not undo the mute of the next one', () {
    final mic = JoinMic();
    final old = mic.begin(enabled: true);
    mic.clear(); // hung up
    final next = mic.begin(enabled: true);
    mic.note(false);
    expect(mic.finish(old), isNull);
    expect(mic.isPending(next), isTrue);
    expect(mic.finish(next), isFalse);
  });
}
