import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart' hide EnginePhase;
import 'package:freecaller/data/contact_discovery.dart';
import 'package:freecaller/data/models.dart';
import 'package:freecaller/l10n/app_localizations.dart';
import 'package:freecaller/services/call_engine.dart';
import 'package:freecaller/services/livekit_service.dart';
import 'package:freecaller/ui/in_call_screen.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:livekit_client/livekit_client.dart' show VideoTrack;

class _Engine extends ChangeNotifier implements CallEngine {
  _Engine(this.video);
  final bool video;
  @override
  EnginePhase get phase => EnginePhase.dialing;
  @override
  CallSession? get session => CallSession(
      callId: 'c', peerUid: 'p', peerName: 'Peer', peerPhone: '', outgoing: true, isVideo: video);
  @override
  bool get answering => false;
  @override
  bool get muted => false;
  @override
  bool get reconnecting => false;
  @override
  bool get cameraOff => false;
  @override
  DateTime? get connectedAt => null;
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

class _LiveKit implements LiveKitService {
  @override
  final remoteVideo = ValueNotifier<VideoTrack?>(null);
  @override
  final localVideo = ValueNotifier<VideoTrack?>(null);
  @override
  final speakerOn = ValueNotifier<bool>(false);
  @override
  dynamic noSuchMethod(Invocation i) => Future<void>.value();
}

void main() {
  GoogleFonts.config.allowRuntimeFetching = false;

  /// Every orientation request made while a call is on screen and then closed.
  Future<List<List<Object?>>> requests(WidgetTester tester, Size size, bool video) async {
    final asked = <List<Object?>>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async {
      if (call.method == 'SystemChrome.setPreferredOrientations') {
        asked.add(List.of(call.arguments as List));
      }
      return null;
    });
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: InCallScreen(
          engine: _Engine(video),
          livekit: _LiveKit(),
          names: ContactNames.empty,
          avatars: PeerAvatars.empty),
    ));
    await tester.pump();
    await tester.pumpWidget(const SizedBox());
    while (tester.takeException() != null) {} // fonts are not bundled in tests
    return asked;
  }

  testWidgets('a voice call holds a phone upright, and lets go after', (tester) async {
    expect(await requests(tester, const Size(440, 956), false), [
      ['DeviceOrientation.portraitUp'],
      [],
    ]);
  });
  testWidgets('a video call may turn', (tester) async {
    expect(await requests(tester, const Size(440, 956), true), isEmpty);
  });
  testWidgets('a folded iPhone Duo is a phone, even on its side', (tester) async {
    expect(await requests(tester, const Size(678, 466), false), [
      ['DeviceOrientation.portraitUp'],
      [],
    ]);
  });
  testWidgets('an unfolded iPhone Duo is left alone', (tester) async {
    expect(await requests(tester, const Size(959, 674), false), isEmpty);
  });
}
