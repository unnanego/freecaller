import 'dart:async';
import 'dart:io';

import 'package:flutter_callkit_incoming/entities/entities.dart';
import 'package:flutter_callkit_incoming/flutter_callkit_incoming.dart';
import 'package:permission_handler/permission_handler.dart';

import '../../core/config.dart';
import '../../core/log.dart';
import '../../data/contact_discovery.dart';
import '../../data/diagnostics_repo.dart';
import 'call_ui.dart';

/// CallUi backed by flutter_callkit_incoming — covers both iOS (CallKit)
/// and Android (CallStyle full-screen notification + ConnectionService).
class CallKitCallUi implements CallUi {
  // A named parameter cannot be an initializing formal for a private field
  // (`this._diagnostics` is not a legal named parameter), and `diagnostics:` is
  // worth keeping at the call site.
  // ignore: prefer_initializing_formals
  CallKitCallUi({DiagnosticsRepo? diagnostics}) : _diagnostics = diagnostics {
    FlutterCallkitIncoming.onEvent.listen(_onEvent, onError: (Object e) {
      log('callkit event error', error: e);
    });
  }

  /// Null in the FCM background isolate, which has no PocketBase client — it
  /// only ever shows or dismisses a ring, so there is nothing there worth
  /// reporting anyway.
  final DiagnosticsRepo? _diagnostics;

  final _events = StreamController<CallUiEvent>.broadcast();

  /// Events raised before anything subscribed. The native ring can be answered
  /// while the Flutter engine is still booting — on a phone that kills the app
  /// between the push and the answer, that is the *normal* case, not an edge
  /// one — and a broadcast controller drops whatever it emits with no listener
  /// attached. Hold those until [replayBuffered].
  final _buffered = <CallUiEvent>[];

  /// Set once [replayBuffered] has run: from then on the engine is listening
  /// and every event goes straight out.
  var _replayed = false;

  @override
  Stream<CallUiEvent> get events => _events.stream;

  @override
  void replayBuffered() {
    _replayed = true;
    if (_buffered.isEmpty) return;
    final queued = List<CallUiEvent>.of(_buffered);
    _buffered.clear();
    for (final event in queued) {
      log('callkit: replaying buffered ${event.type} (call=${event.callId})');
      _emit(event);
    }
  }

  void _emit(CallUiEvent event) {
    if (!_replayed) {
      // Only the last few matter (a ring produces at most an accept/decline
      // pair) and this must never grow without bound if nothing ever listens.
      if (_buffered.length >= 16) _buffered.removeAt(0);
      _buffered.add(event);
      return;
    }
    if (!_events.isClosed) _events.add(event);
  }

  void _onEvent(CallEvent? event) {
    switch (event) {
      case CallEventActionCallAccept(:final callKitParams):
        // Android: the ring this accept belongs to was almost certainly raised
        // by the FCM background isolate, whose CallKitCallUi is a different
        // object from this one — so this is where we learn the call exists.
        // Without it [end] has nothing to end (see [_pluginCalls]).
        if (Platform.isAndroid) _pluginCalls.add(callKitParams.id);
        _emit(CallUiEvent(CallUiEventType.accept,
            callId: callKitParams.id, call: _display(callKitParams)));
      case CallEventActionCallDecline(:final callKitParams):
        _pluginCalls.remove(callKitParams.id);
        if (_swallowEcho(callKitParams.id)) return;
        _emit(CallUiEvent(CallUiEventType.decline, callId: callKitParams.id));
      case CallEventActionCallEnded(:final callKitParams):
        // The native side has already torn this one down — forget it, or the
        // teardown that follows would broadcast another end and be told about
        // it again, round and round.
        _pluginCalls.remove(callKitParams.id);
        if (_swallowEcho(callKitParams.id)) return;
        // iOS: AppDelegate ends a cancelled ring with
        // reportCall(endedAt:reason:.remoteEnded) and the plugin marks the
        // event, so it can be told apart from the user pressing the red button.
        final remote = callKitParams.extra?['remoteEnded'] == true;
        _emit(CallUiEvent(
          remote ? CallUiEventType.remoteEnded : CallUiEventType.ended,
          callId: callKitParams.id,
        ));
      case CallEventActionCallTimeout(:final id):
        _pluginCalls.remove(id);
        _emit(CallUiEvent(CallUiEventType.timeout, callId: id));
      case CallEventActionCallToggleAudioSession(:final isActive):
        _emit(CallUiEvent(
          isActive
              ? CallUiEventType.audioSessionActivated
              : CallUiEventType.audioSessionDeactivated,
        ));
      case CallEventActionDidUpdateDevicePushTokenVoip():
        _refreshVoipToken();
      default:
        break;
    }
  }

  Future<void> _refreshVoipToken() async {
    final token = await voipToken();
    if (token != null) {
      _emit(CallUiEvent(
        CallUiEventType.voipTokenUpdated,
        extra: {'token': token},
      ));
    }
  }

  CallDisplay _display(CallKitParams call) => CallDisplay(
        callId: call.id,
        peerUid: call.extra?['callerId'] as String? ?? '',
        peerName: call.nameCaller ?? '',
        peerPhone: call.handle ?? '',
        // iOS rings voice calls as video too (AppDelegate), and says which it
        // really is on the side.
        isVideo: call.extra?['video'] as bool? ?? call.type == 1,
        // The plugin records this when the user answers (Android:
        // addCall(..., isAccepted = true)). It is how a cold-started engine
        // learns that an answer it never saw has already happened.
        accepted: call.isAccepted,
      );

  CallKitParams _params(CallDisplay call, String name) => CallKitParams(
        id: call.callId,
        nameCaller: name,
        appName: 'Звонилка',
        // What the iPhone's Phone app files the call under and hands back when
        // it is tapped there (OutgoingCallRequest.handle). AppDelegate builds
        // the same for calls that arrive by push.
        handle: call.peerPhone.isEmpty ? call.peerUid : call.peerPhone,
        type: call.isVideo ? 1 : 0,
        extra: {'callerId': call.peerUid},
        duration: Config.ringTimeout.inMilliseconds,
        android: const AndroidParams(
          isCustomNotification: false,
          isShowLogo: false,
          ringtonePath: 'system_ringtone_default',
          isShowCallID: false,
          incomingCallNotificationChannelName: 'Входящие звонки',
          missedCallNotificationChannelName: 'Пропущенные звонки',
          isShowFullLockedScreen: true,
        ),
        ios: IOSParams(
          handleType: call.peerPhone.isEmpty ? 'generic' : 'number',
          // As it is. By default the plugin encrypts it, and the Phone app
          // showed that as a "social profile" nobody could call.
          normalHandle: 1,
          supportsVideo: call.isVideo,
          maximumCallGroups: 1,
          maximumCallsPerCallGroup: 1,
          supportsDTMF: false,
          supportsHolding: false,
          supportsGrouping: false,
          supportsUngrouping: false,
          // videoChat routes audio to the speaker, voiceChat to the earpiece.
          audioSessionMode: call.isVideo ? 'videoChat' : 'voiceChat',
          audioSessionActive: true,
        ),
      );

  // Native calls we believe are still live. Android outgoing calls are NOT
  // registered with the plugin (see startOutgoing), so later plugin calls must
  // be skipped for them.
  //
  // Filling this from showIncoming alone was wrong on Android, and wrong in the
  // ordinary case rather than an exotic one: a ring that arrives while the app
  // is backgrounded or dead is raised from the FCM background isolate, which
  // has its own CallKitCallUi instance and its own copy of this set. Every call
  // answered that way was therefore unknown to the instance the engine holds,
  // so [end] skipped FlutterCallkitIncoming.endCall — and the self-managed
  // Telecom call stayed ACTIVE after hang-up. The phone went on believing it
  // was in a call: other apps refused to place one, the ongoing-call foreground
  // service never stopped, and Telecom kept ownership of the audio route. So it
  // is also filled from the native accept event and the plugin's own
  // active-call list, and emptied as soon as the native side says a call is
  // gone.
  final _pluginCalls = <String>{};

  /// Calls this side retired via [end], whose CXEndCallAction will echo back as
  /// an `ended`/`decline` event. Those echoes must not reach the engine: it
  /// treats an ended event for a foreign id as a decline to write and a native
  /// call to clear, and during an answer that chain used to hang up the live
  /// call. Lowercased, because CallKit reports UUIDs in whatever case it likes.
  ///
  /// [dismiss] deliberately does NOT register here — see the note there.
  final _endedByUs = <String>{};

  /// Expect one echo for [callId] and swallow it when it arrives.
  void _expectEcho(String callId) {
    // Bounded on INSERT, not while consuming: clearing inside [_swallowEcho]
    // could throw away the entry for an end whose own echo was still in flight,
    // and that echo then reached the engine as a real one.
    if (_endedByUs.length >= 8) _endedByUs.clear();
    _endedByUs.add(callId.toLowerCase());
  }

  bool _swallowEcho(String id) => _endedByUs.remove(id.toLowerCase());

  @override
  Future<void> showIncoming(CallDisplay call) async {
    _pluginCalls.add(call.callId);
    final name = (await ContactNames.saved()).resolve(call.peerUid, call.peerName);
    await FlutterCallkitIncoming.showCallkitIncoming(_params(call, name));
  }

  @override
  Future<void> startOutgoing(CallDisplay call) {
    // Android: don't register the outgoing call with telecom/ConnectionService
    // — it competes with flutter_webrtc for audio focus, oscillating the route
    // (speaker↔earpiece) and breaking echo cancellation. The app shows its own
    // in-call UI. iOS still needs CallKit here (CXStartCallAction).
    if (Platform.isAndroid) return Future.value();
    _pluginCalls.add(call.callId);
    return FlutterCallkitIncoming.startCall(_params(call, call.peerName));
  }

  @override
  Future<void> reportConnected(String callId) {
    if (!_pluginCalls.contains(callId)) return Future.value();
    return FlutterCallkitIncoming.setCallConnected(callId);
  }

  @override
  Future<void> end(String callId, EndReason reason) async {
    final wasPlugin = _pluginCalls.remove(callId);
    // iOS incoming calls are reported by the native PushKit handler, not via
    // Dart showIncoming — so their callId is never in _pluginCalls; end by id
    // unconditionally there. By id, NOT endAllCalls: with simultaneous-call
    // glare two CallKit calls exist at once, and endAllCalls here hung up the
    // live one whenever anything ended a stale id.
    if (Platform.isIOS) {
      _expectEcho(callId);
      await FlutterCallkitIncoming.endCall(callId);
      return;
    }
    if (wasPlugin) await FlutterCallkitIncoming.endCall(callId);
  }

  @override
  Future<void> dismiss(String callId) async {
    _pluginCalls.remove(callId);
    // No _expectEcho here, deliberately. Unlike [end], this retires a call the
    // engine never adopted — a ring the sweep found still up — and the native
    // decline that comes back is the ONLY thing that tells the engine to write
    // `declined` for it. Swallowing that echo left the ring `ringing` on the
    // server and its caller listening to ringback until the 45s sweep.
    //
    // Strictly by id. This used to follow up with endAllCalls() to guarantee
    // the full-screen activity and ringtone went away, but a cancel push is
    // only ordered relative to its own call: on a slow link the cancel for the
    // call the caller just gave up on routinely lands *after* the ring for
    // their redial, and endAllCalls() killed that fresh ring. Tearing down the
    // activity for a matching id is FreecallerMessagingService's job now.
    await FlutterCallkitIncoming.endCall(callId);
  }

  @override
  Future<List<CallDisplay>> activeCalls() async {
    var calls = await FlutterCallkitIncoming.activeCalls();
    // iOS reports CXCallObserver.calls — the SYSTEM's list, which includes
    // cellular and other apps' CallKit calls. Those come back as bare ids with
    // no caller name (ours always carry one); acting on them — above all the
    // stale-call sweep dismissing one — would end a call this app doesn't own.
    if (Platform.isIOS) {
      calls = calls.where((call) => call.nameCaller != null).toList();
    }
    // Cold start: these are live natively but were registered by a process (or
    // an isolate) that is gone. Adopt them so the reconciliation in
    // CallEngine.init can actually end the dead ones.
    if (Platform.isAndroid) {
      _pluginCalls.addAll(calls.map((call) => call.id));
    }
    return [for (final call in calls) _display(call)];
  }

  @override
  Future<void> endStaleCalls(String keepCallId) async {
    // Both platforms now, for the same reason from opposite directions.
    //
    // Android: an answered call is a self-managed Telecom call, and one that
    // was never disconnected leaves the whole PHONE in a call — other apps
    // refuse to dial, and Telecom keeps the audio route, so the speaker button
    // does nothing for every call that follows.
    //
    // iOS was excluded because [end] there is endAllCalls, on the assumption
    // that only one call ever exists. Two do, whenever both sides ring each
    // other at once: answering theirs leaves OUR outgoing CallKit call
    // registered (retiring it must not endAllCalls, or it hangs up the call
    // being answered), and that leftover keeps its ringtone audible under the
    // live call and eventually takes the audio session down with it.
    //
    // The id comparison is case-insensitive: CallKit reports UUIDs in a
    // different case than we registered them, which is what made a sweep here
    // risk hanging up the very call being answered.
    final keep = keepCallId.toLowerCase();
    for (final call in await activeCalls()) {
      if (call.callId.toLowerCase() == keep) continue;
      log('ending stale native call ${call.callId}');
      // Worth a line to the server: finding one here means a previous call was
      // never ended, which is the whole reason the speaker went dead — and on
      // the phone that reported it, this is the only way to learn that it
      // happened (see DiagnosticsRepo).
      _diagnostics?.record(
        'staleNativeCall',
        detail: 'left over from ${call.callId}, ended before $keepCallId',
        callId: keepCallId,
      );
      await dismiss(call.callId);
    }
  }

  @override
  Future<String?> voipToken() async {
    if (!Platform.isIOS) return null;
    final token = await FlutterCallkitIncoming.getDevicePushTokenVoIP();
    return (token != null && token.isNotEmpty) ? token : null;
  }

  @override
  Future<void> requestPermissions() async {
    if (!Platform.isAndroid) return;
    // RECORD_AUDIO is mandatory: the call's foreground service is of type
    // "microphone" and Android kills the app on start without it. Camera is
    // requested too so video calls don't prompt mid-call.
    await [Permission.microphone, Permission.camera].request();
    await FlutterCallkitIncoming.requestNotificationPermission({
      'title': 'Уведомления о звонках',
      'rationaleMessagePermission': 'Нужно, чтобы показывать входящие звонки',
    });
    final canFullScreen = await FlutterCallkitIncoming.canUseFullScreenIntent();
    if (!canFullScreen) {
      await FlutterCallkitIncoming.requestFullIntentPermission();
    }
  }
}
