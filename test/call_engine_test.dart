import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:freecaller/core/config.dart';
import 'package:freecaller/data/call_repo.dart';
import 'package:freecaller/data/models.dart';
import 'package:freecaller/services/call_engine.dart';
import 'package:freecaller/services/call_ui/call_ui.dart';
import 'package:freecaller/services/livekit_service.dart';

CallDoc doc({required bool video, CallState state = CallState.accepted}) => CallDoc(
      callId: 'c1',
      callerId: 'peer',
      calleeId: 'me',
      callerName: 'Паша',
      callerPhone: '',
      isVideo: video,
      state: state,
      createdAt: DateTime(2026),
    );

class _Calls implements CallRepo {
  _Calls(this.current);
  CallDoc current;
  final watch = StreamController<CallDoc?>.broadcast();
  final videoWrites = <bool>[];

  @override
  Future<CallDoc?> getCall(String callId) async => current;
  @override
  Stream<CallDoc?> watchCall(String callId) => watch.stream;
  @override
  Future<CallDoc?> findRingingFor(String uid) async => null;
  @override
  Future<void> setVideo(String callId, bool video) async => videoWrites.add(video);
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

class _LiveKit implements LiveKitService {
  bool camera = false;
  @override
  final interrupted = ValueNotifier<bool>(false);
  @override
  final speakerOn = ValueNotifier<bool>(false);
  @override
  Stream<void> get onDisconnected => const Stream.empty();
  @override
  void prepareRoute({required bool video}) {}
  @override
  Future<void> setCameraEnabled(bool enabled) async => camera = enabled;
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

class _Ui implements CallUi {
  _Ui({required this.answeredAsVideo, this.accepted = true});
  final bool answeredAsVideo;
  final bool accepted;
  bool up = true;
  final ended = <String>[];
  @override
  Future<void> end(String callId, EndReason reason) async => ended.add(callId);
  @override
  Future<void> endStaleCalls(String keepCallId) async {}
  @override
  Stream<CallUiEvent> get events => const Stream.empty();
  @override
  void replayBuffered() {}
  @override
  Future<List<CallDisplay>> activeCalls() async => [
        if (up) CallDisplay(
          callId: 'c1',
          peerName: '',
          peerPhone: '',
          isVideo: answeredAsVideo,
          accepted: accepted,
        ),
      ];
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global']) {
      binding.defaultBinaryMessenger
          .setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
  });

  /// An engine already in a call answered on this phone.
  Future<(CallEngine, _Calls, _LiveKit)> inCall(
      {required bool answeredAsVideo, required bool nowVideo}) async {
    final calls = _Calls(doc(video: nowVideo));
    final livekit = _LiveKit();
    final engine = CallEngine(
      calls: calls,
      livekit: livekit,
      callUi: _Ui(answeredAsVideo: answeredAsVideo),
      myUid: 'me',
      myName: '',
      myPhone: '',
    );
    await engine.init();
    expect(engine.phase, EnginePhase.inCall);
    return (engine, calls, livekit);
  }

  Future<void> peerSets(_Calls calls, bool video) async {
    calls.watch.add(doc(video: video));
    await pumpEventQueue();
  }

  test('the peer turning video on does not turn our camera on', () async {
    final (engine, calls, livekit) = await inCall(answeredAsVideo: false, nowVideo: false);
    await peerSets(calls, true);
    expect(engine.session!.isVideo, isTrue, reason: 'we should see them');
    expect(engine.cameraOff, isTrue);
    expect(livekit.camera, isFalse);

    // Coming back to the app re-asserts the camera; not one nobody asked for.
    await engine.ensureCameraOn();
    expect(livekit.camera, isFalse);

    // …and the user can still join in.
    await engine.toggleCamera();
    expect(engine.cameraOff, isFalse);
    expect(livekit.camera, isTrue);
  });

  test('turning video on ourselves starts our camera', () async {
    final (engine, calls, livekit) = await inCall(answeredAsVideo: false, nowVideo: false);
    await engine.setVideo(true);
    expect(livekit.camera, isTrue);
    expect(calls.videoWrites, [true]);
    await peerSets(calls, true); // our own change coming back
    expect(livekit.camera, isTrue);
  });

  test('back to voice and video again by the peer: camera stays off', () async {
    final (engine, calls, livekit) = await inCall(answeredAsVideo: false, nowVideo: false);
    await engine.setVideo(true);
    await peerSets(calls, false);
    expect(livekit.camera, isFalse);
    await peerSets(calls, true);
    expect(livekit.camera, isFalse);
  });

  test('a video call answered as one starts with the camera on', () async {
    final (_, _, livekit) = await inCall(answeredAsVideo: true, nowVideo: true);
    expect(livekit.camera, isTrue);
  });

  test('voice call that became video while the app was starting', () async {
    final (engine, _, livekit) = await inCall(answeredAsVideo: false, nowVideo: true);
    expect(engine.cameraOff, isTrue);
    expect(livekit.camera, isFalse);
  });

  group('a ring closed elsewhere', () {
    /// A ringing engine whose caller has just given up.
    Future<_Ui> cancelled(TargetPlatform platform) async {
      debugDefaultTargetPlatformOverride = platform;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      final calls = _Calls(doc(video: false, state: CallState.ringing));
      final ui = _Ui(answeredAsVideo: false, accepted: false);
      final engine = CallEngine(
        calls: calls,
        livekit: _LiveKit(),
        callUi: ui,
        myUid: 'me',
        myName: '',
        myPhone: '',
      );
      await engine.init();
      expect(engine.phase, EnginePhase.incoming);
      calls.watch.add(doc(video: false, state: CallState.cancelled));
      // Real time: tearing down stops a real audio player, on real timers.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(engine.phase, EnginePhase.idle);
      return ui;
    }

    test('iPhone: left for the cancel push, which ends it', () async {
      final ui = await cancelled(TargetPlatform.iOS);
      expect(ui.ended, isEmpty);
      ui.up = false; // the push arrived
      await Future<void>.delayed(Config.cancelPushGrace);
      expect(ui.ended, isEmpty);
    });

    test('iPhone: ended by us if no push comes', () async {
      final ui = await cancelled(TargetPlatform.iOS);
      await Future<void>.delayed(Config.cancelPushGrace);
      expect(ui.ended, ['c1']);
    });

    test('Android: ended at once', () async {
      final ui = await cancelled(TargetPlatform.android);
      expect(ui.ended, ['c1']);
    });
  });
}
