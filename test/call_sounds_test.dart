import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/services/call_sounds.dart';

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;

  test('on iOS the ringing tone leaves the audio settings of the call alone', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    final plugin = <String>[], native = <Object?>[];
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (call) async {
        plugin.add(call.method);
        return null;
      });
    }
    messenger.setMockMethodCallHandler(const MethodChannel('freecaller/call_locks'),
        (call) async {
      native.add((call.method, (call.arguments as Map)['on']));
      return null;
    });
    final sounds = CallSounds();
    await sounds.startRingback();
    await sounds.setSpeaker(true);
    await sounds.stopRingback();
    await pumpEventQueue();
    expect(native, [('ringback', true), ('ringback', false)]);
    expect(plugin.toSet().difference({'init', 'create'}), isEmpty);
  });
}
