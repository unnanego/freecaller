/// Platform seam for the native call UI (CallKit on iOS, CallStyle
/// full-screen notification + ConnectionService on Android). Stage 2 adds a
/// web implementation with an in-page ringing overlay; `CallEngine` depends
/// only on this interface.
library;

class CallDisplay {
  const CallDisplay({
    required this.callId,
    required this.peerName,
    required this.peerPhone,
    required this.isVideo,
    this.peerUid = '',
    this.accepted = false,
  });

  final String callId;

  /// Who is calling, so the ring can show the name this phone's owner saved
  /// them under instead of [peerName]. Empty when not known.
  final String peerUid;

  /// The name the caller gave themselves (or, outgoing, the one to show).
  final String peerName;
  final String peerPhone;
  final bool isVideo;

  /// Only meaningful on a call from [CallUi.activeCalls]: the user has already
  /// ANSWERED this one natively, before the engine existed to hear about it.
  ///
  /// Without this the answer is simply lost. The accept is broadcast once, and
  /// on Android a ring that arrives while the app is dead is handled by the FCM
  /// background isolate — so when the tap on Answer launches the app, the accept
  /// has already been and gone, and the isolate that could have acted on it is
  /// not the one that starts. The engine would then find a call still `ringing`,
  /// sit in the incoming phase waiting for an event that can never arrive, and
  /// leave the caller ringing to the timeout while Telecom shows an active call.
  final bool accepted;
}

enum CallUiEventType {
  accept,
  decline,
  ended,

  /// The native layer closed the ring because the CALLER gave up (the cancel
  /// push). Not [ended]: on iOS that one also stands for the user declining,
  /// and the engine answers it by writing `declined` — which for a call the
  /// caller already cancelled is a rejected write and a false line in history.
  remoteEnded,
  timeout,
  audioSessionActivated,
  audioSessionDeactivated,
  voipTokenUpdated,
}

class CallUiEvent {
  const CallUiEvent(this.type, {this.callId, this.call, this.extra});

  final CallUiEventType type;
  final String? callId;

  /// On [CallUiEventType.accept]: the call as the ring showed it, so the call
  /// screen can come up before the server has been asked about it.
  final CallDisplay? call;
  final Map<String, dynamic>? extra;
}

enum EndReason { local, remote, declined, missed, failed }

abstract class CallUi {
  Stream<CallUiEvent> get events;

  /// Re-delivers events the native side raised before anything subscribed to
  /// [events]. On a cold start the user can tap Answer seconds before the
  /// Flutter engine finishes booting, and that accept would otherwise land on a
  /// stream with no listener and be dropped. Call once, right after
  /// subscribing.
  void replayBuffered();

  /// Shows the native incoming-call UI. On iOS this is normally done by the
  /// native PushKit handler before Dart is even running; this method exists
  /// for the Android FCM background isolate (and web later).
  Future<void> showIncoming(CallDisplay call);

  /// Registers an outgoing call with the OS (CXStartCallAction /
  /// self-managed ConnectionService) so the system in-call UI shows.
  Future<void> startOutgoing(CallDisplay call);

  /// Marks the call answered/connected in the native UI.
  Future<void> reportConnected(String callId);

  Future<void> end(String callId, EndReason reason);

  /// Dismiss a ringing/active native call by id even when this instance never
  /// registered it (e.g. the Android FCM background isolate) — used to cancel a
  /// stale ring when the caller hangs up before we answered.
  Future<void> dismiss(String callId);

  /// Calls the OS still considers active (used on cold start to pick up an
  /// accept that happened before the Flutter engine booted).
  Future<List<CallDisplay>> activeCalls();

  /// Ends anything the OS still counts as a live call other than [keepCallId],
  /// called as a new call is starting. A leftover is not cosmetic where the
  /// native call is a real OS-level one: it can hold the audio route and keep
  /// the whole phone "in a call".
  Future<void> endStaleCalls(String keepCallId);

  /// iOS PushKit VoIP token (null on other platforms).
  Future<String?> voipToken();

  /// One-time permission prompts (Android 13+/14+): notifications and
  /// full-screen intent. No-op on iOS.
  Future<void> requestPermissions();
}
