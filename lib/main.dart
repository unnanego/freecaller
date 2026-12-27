import 'dart:async';
import 'dart:io';

import 'package:firebase_core/firebase_core.dart';
import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:livekit_client/livekit_client.dart';

import 'app.dart';
import 'core/log.dart';
import 'data/call_repo.dart';
import 'data/contact_discovery.dart';
import 'data/device_repo.dart';
import 'data/diagnostics_repo.dart';
import 'data/pb_client.dart';
import 'data/user_repo.dart';
import 'firebase_options.dart';
import 'services/auth_service.dart';
import 'services/call_ui/call_ui.dart';
import 'services/call_ui/call_ui_callkit.dart';
import 'services/intents/intents.dart';
import 'services/intents/intents_ios.dart';
import 'services/livekit_service.dart';
import 'services/push_registrar.dart';

/// Android only: an incoming-call FCM data message arriving while the app
/// is backgrounded/terminated lands here, in a fresh isolate. Show the
/// full-screen ring immediately. (iOS incoming calls never pass through
/// here — the native PushKit handler reports to CallKit directly.)
@pragma('vm:entry-point')
Future<void> firebaseMessagingBackgroundHandler(RemoteMessage message) async {
  final data = message.data;
  if (data['callId'] is! String) return;
  final callId = data['callId'] as String;
  // The caller hung up before we answered — dismiss the full-screen ring.
  if (data['type'] == 'cancel_call') {
    await CallKitCallUi().dismiss(callId);
    return;
  }
  if (data['type'] != 'incoming_call') return;
  await CallKitCallUi().showIncoming(CallDisplay(
    callId: callId,
    peerUid: data['callerId'] as String? ?? '',
    peerName: data['callerName'] as String? ?? '',
    peerPhone: data['callerPhone'] as String? ?? '',
    isVideo: data['video'] == 'true',
  ));
}

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();

  // Firebase is here for ONE thing: FCM, which is how an Android phone gets
  // woken for an incoming call. Everything else — auth, the roster, call
  // signaling, room tokens — is our own PocketBase. (iOS is woken by PushKit
  // and never touches FCM.)
  await Firebase.initializeApp(options: DefaultFirebaseOptions.currentPlatform);

  if (Platform.isAndroid) {
    FirebaseMessaging.onBackgroundMessage(firebaseMessagingBackgroundHandler);
  }

  // CallKit owns the audio session on iOS, not LiveKit.
  //
  // This is a promise the app has always kept — AppDelegate sets
  // RTCAudioSession.useManualAudio and hands the session over in
  // provider(didActivate:) — but livekit_client 2.9 introduced an audio engine
  // that activates and deactivates AVAudioSession itself from track lifecycle,
  // and `automatic` is its default. Two owners of one session is how a call
  // answered from the lock screen ends up silent. `externalCallSystem` keeps the
  // SDK configuring category/mode as before while leaving activation to CallKit,
  // which is the arrangement that was working before the upgrade.
  //
  // Apple-only inside the SDK, and set before any room is connected. Android
  // routing is left alone: only ANSWERED calls are Telecom-managed there (an
  // outgoing call has no telecom session at all), so handing the SDK's Android
  // session management away wholesale would be wrong.
  // The mode API is @experimental upstream. Taken knowingly: the alternative is
  // letting the SDK contend with CallKit for the audio session, and a warning
  // about a future API change is the cheaper of the two problems.
  if (Platform.isIOS) {
    try {
      // ignore: experimental_member_use
      await AudioManager.instance.setAudioSessionManagementMode(
        // ignore: experimental_member_use
        AudioSessionManagementMode.externalCallSystem,
      );
    } catch (e) {
      log('setting external audio session mode failed', error: e);
    }
    // Create the sound engine now rather than with the first call, so that
    // AppDelegate can hold it still until CallKit hands over the audio. An
    // engine that starts before that is a call without microphone or sound.
    try {
      // Both are on by default since 2.15. Without playout delay every frame is
      // shown as it arrives, uneven on the weak networks our calls run on; and
      // WARP is a new way to connect that nobody has tried on those networks.
      await LiveKitClient.initialize(zeroPlayoutDelay: false, enableWARP: false);
      final held = await const MethodChannel('freecaller/call_locks')
          .invokeMethod<bool>('soundEngineCreated');
      if (held != true) log('sound engine is not under CallKit control');
    } catch (e) {
      log('handing the sound engine to CallKit failed', error: e);
    }
  }

  final pb = await createPocketBase();
  // The audio-route reports from a phone whose logs nobody can read.
  final diagnostics = DiagnosticsRepo(pb);
  final callUi = CallKitCallUi(diagnostics: diagnostics);
  final auth = AuthService(pb);

  final services = AppServices(
    auth: auth,
    users: UserRepo(pb),
    calls: CallRepo(pb, deviceId: auth.deviceId),
    livekit: LiveKitService(pb, diagnostics: diagnostics),
    callUi: callUi,
    intents: Platform.isIOS ? IosIntentsBridge() : NoopIntentsBridge(),
    pushRegistrar: PushRegistrar(auth, DeviceRepo(pb), callUi),
    discovery: ContactDiscoveryRepo(pb),
  );

  runApp(FreecallerApp(services: services));
  if (Platform.isIOS) _buildWithoutScreen();
}

/// Build the widget tree when there is no screen to draw it on.
///
/// A push can start the app with the iPhone locked (AppDelegate,
/// startEngineWithoutScene). The call engine is created by SignedInShell, so it
/// needs that widget built — and with no display there are no frames, so nothing
/// after the first build would ever happen and an answered call would stay
/// silent. Push frames through by hand for the first seconds, which is all the
/// start-up needs; a visible app gets its frames from the display.
void _buildWithoutScreen() {
  var left = 100;
  Timer.periodic(const Duration(milliseconds: 200), (timer) {
    final state = WidgetsBinding.instance.lifecycleState;
    if (--left == 0 || state == AppLifecycleState.resumed) {
      timer.cancel();
    } else if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.idle) {
      SchedulerBinding.instance.scheduleWarmUpFrame();
    }
  });
}
