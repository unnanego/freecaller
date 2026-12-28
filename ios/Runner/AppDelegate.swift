import AVFAudio
import AVFoundation
import CallKit
import CarPlay
import Flutter
import Intents
import PushKit
import UIKit
import WebRTC
import flutter_callkit_incoming
import livekit_client

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate,
  PKPushRegistryDelegate, CallkitIncomingAppDelegate, CXCallObserverDelegate
{
  static let appGroupId = "group.com.unnanego.freecaller"
  static let contactsFile = "contacts.json"

  private var intentsChannel: FlutterMethodChannel?
  private var locksChannel: FlutterMethodChannel?
  private var pushRegistry: PKPushRegistry?

  // Siri can launch the app before the Dart listener attaches; buffer the
  // request until Dart signals 'ready'.
  private var dartReady = false
  private var pendingStartCall: [String: Any]?
  private var pendingStartCallAt = Date.distantPast

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // WebRTC audio is handed over manually in the CallKit audio-session
    // callbacks below; enabling it earlier is the classic answered-from-
    // lock-screen-but-no-audio bug.
    RTCAudioSession.sharedInstance().useManualAudio = true
    // The switch above is for WebRTC's older sound code; LiveKit's engine has
    // its own, and without it the engine started as soon as the call joined its
    // room, before CallKit had set up the audio. The call then came up without
    // a microphone or without sound (2026-12-27: silent in CarPlay).
    // Only a note until the engine exists: main.dart creates it at start-up and
    // then calls `soundEngineCreated`, which is what puts this into effect.
    LiveKitPlugin.setEngineAvailability(isInputAvailable: false, isOutputAvailable: false)

    CallSoundLog.start()
    callObserver.setDelegate(self, queue: nil)  // the main one

    // Before PushKit is armed, not after: a VoIP push can launch the app in the
    // background with no Flutter engine — and so no registered plugin — and the
    // push handler below must still be able to report the call. The plugin
    // instance is only a CallManager until Flutter attaches its channels to it
    // (see ensureSharedInstance), so making it here costs nothing and removes
    // the launch on which a push was silently dropped and its completion never
    // called.
    _ = SwiftFlutterCallkitIncomingPlugin.ensureSharedInstance()

    let registry = PKPushRegistry(queue: .main)
    registry.delegate = self
    registry.desiredPushTypes = [.voIP]
    pushRegistry = registry

    // Ask once for Siri so «Позвони Аиде через Звонилку» can reach the app.
    INPreferences.requestSiriAuthorization { _ in }

    // Pass the session and contacts to the Apple Watch app, if there is one.
    WatchSync.shared.activate()

    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    setUpEngine(
      registry: engineBridge.pluginRegistry,
      messenger: engineBridge.applicationRegistrar.messenger())
  }

  /// Once per launch: by the scene, or before it by startEngineWithoutScene —
  /// and then the scene's own callback, for the same engine, has nothing to do.
  private var engineSetUp = false

  private func setUpEngine(registry: FlutterPluginRegistry, messenger: FlutterBinaryMessenger) {
    if engineSetUp { return }
    engineSetUp = true
    GeneratedPluginRegistrant.register(with: registry)

    let channel = FlutterMethodChannel(
      name: "freecaller/intents",
      binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "syncContacts":
        self?.syncContacts(call.arguments)
        CarPlaySceneDelegate.refresh()
        result(nil)
      case "syncRecents":
        CarPlayCalls.save(call.arguments)
        CarPlaySceneDelegate.refresh()
        result(nil)
      case "ready":
        self?.dartReady = true
        // Dart is ready only once the server has answered, which without a
        // connection can be minutes. Nobody expects the call by then.
        let waited = -(self?.pendingStartCallAt ?? .distantPast).timeIntervalSinceNow
        let pending = waited < 20 ? self?.pendingStartCall : nil
        self?.pendingStartCall = nil
        result(pending)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    intentsChannel = channel

    // The same channel MainActivity answers on Android. Dart's _applyRoute
    // calls it on every route change and iOS used to have no handler at all,
    // so the reply was MissingPluginException, swallowed in call_locks.dart:
    // the speaker on this platform rested entirely on what the WebRTC plugin
    // asked for, and CallKit hands out a fresh AVAudioSession whose route is
    // decided without reference to it. That is the "speaker turned on before
    // connecting is ignored" report, and why turning it on mid-call worked.
    // Only setSpeaker is handled: acquire/release are Android Wi-Fi/CPU locks
    // and Dart never sends them off Android (CallLocks._invoke gates them).
    //
    // overrideOutputAudioPort is the supported way to move a live call's audio
    // to the speaker, and it has to be applied to the session CallKit actually
    // activated — hence Dart re-applying on audioSessionActivated.
    let locks = FlutterMethodChannel(
      name: "freecaller/call_locks",
      binaryMessenger: messenger)
    locks.setMethodCallHandler { [weak self] call, result in
      switch call.method {
      case "soundEngineCreated":
        // CallKit may have handed the audio over already: a call answered on
        // the lock screen can be what started the app.
        guard let self else { return result(false) }
        self.allowSoundEngine(self.callAudioActive) { result($0) }
      case "microphoneAllowed":
        result(AppDelegate.microphoneAllowed)
      case "carConnected":
        let car = self?.isCarConnected ?? false
        CallSoundLog.add("call over, in car=\(car)")
        result(car)
      case "ringback":
        self?.setRingback((call.arguments as? [String: Any])?["on"] as? Bool ?? false)
        result(nil)
      case "setSpeaker":
        let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
        result(AppDelegate.setSpeaker(on))
      case "setKeepScreenOn":
        let on = (call.arguments as? [String: Any])?["on"] as? Bool ?? false
        // Video calls only (the Dart side decides): a phone left dimming
        // mid-video-call is the whole complaint, while a voice call blanks
        // itself against the ear and must go on doing so.
        UIApplication.shared.isIdleTimerDisabled = on
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    locksChannel = locks
  }

  /// Move call audio to the speaker (or back), returning what happened.
  ///
  /// Same contract as the Android path in MainActivity: a headset the user is
  /// wearing outranks the speaker button (blasting a call out of the
  /// loudspeaker over AirPods is worse than ignoring the toggle), and a route
  /// that is already where it was asked to be is left alone — the override
  /// rebuilds the audio session, audible as a click, and this can be called
  /// repeatedly (every session activation re-applies the desired route).
  ///
  /// The returned string is a debug-log account only. DiagnosticsRepo is
  /// deliberately Android-only (its privacy note explains why), so unlike the
  /// Android path nothing here reaches the server.
  static func setSpeaker(_ on: Bool) -> String {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs.map { $0.portType }
    let external: Set<AVAudioSession.Port> = [
      .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE, .usbAudio,
      .carAudio, .airPlay,
    ]
    let before = AppDelegate.routeDescription()
    if outputs.contains(where: { external.contains($0) }) {
      return "iOS left on external device (\(before))"
    }
    if on == outputs.contains(.builtInSpeaker) {
      return "iOS already \(on ? "on" : "off") speaker (\(before))"
    }
    let session = RTCAudioSession.sharedInstance()
    session.lockForConfiguration()
    defer { session.unlockForConfiguration() }
    do {
      try session.overrideOutputAudioPort(on ? .speaker : .none)
      return "iOS override=\(on ? "speaker" : "none") | before: \(before)"
        + " | after: \(AppDelegate.routeDescription())"
    } catch {
      return "iOS override=\(on ? "speaker" : "none") FAILED: \(error.localizedDescription)"
        + " | route: \(AppDelegate.routeDescription())"
    }
  }

  /// Where the audio actually is, by port type — "builtInSpeaker",
  /// "builtInReceiver" (the earpiece), a headset, and so on.
  static func routeDescription() -> String {
    let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
    let names = outputs.map { $0.portType.rawValue }.joined(separator: ", ")
    return names.isEmpty ? "none" : names
  }

  // MARK: - Siri (INStartCallIntent → Dart)

  /// Entry point for both delivery paths (SceneDelegate and, on non-scene
  /// setups, application(_:continue:)).
  /// `false` when the activity is not a request for a call.
  @discardableResult
  func handleStartCall(_ activity: NSUserActivity) -> Bool {
    let person: INPerson
    let video: Bool
    switch activity.interaction?.intent {
    case let intent as INStartCallIntent:
      guard let first = intent.contacts?.first else { return false }
      person = first
      video = intent.callCapability == .videoCall
    case let intent as INStartVideoCallIntent:  // the older form of the same
      guard let first = intent.contacts?.first else { return false }
      person = first
      video = true
    default:
      return false
    }
    NSLog("Freecaller: asked for a call, video=\(video) voicePosedAsVideo=\(voicePosedAsVideo)")
    if let uid = person.customIdentifier, !uid.isEmpty {
      // Siri: the extension resolved the name to one of our people.
      startCall(["contactUid": uid, "video": video])
      return true
    }
    // The Phone app's list: only the handle the call was reported with. Calls
    // recorded by older versions carry it encrypted (see normalHandle).
    guard var handle = person.personHandle?.value, !handle.isEmpty else { return false }
    if let old = handle.getDecryptHandle()["handle"] as? String, !old.isEmpty { handle = old }
    // `sure`: the user pressed a video button. See voicePosedAsVideo.
    startCall(["handle": handle, "video": video, "sure": !voicePosedAsVideo])
    return true
  }

  /// Voice calls that iOS was told are video (see the push handler). It may then
  /// ask for video by itself, and nobody's camera is to be switched on by that.
  /// By call, because pushes for other calls come in between: the late cancel of
  /// one the caller has already redialled, or a third person ringing.
  private var posedAsVideo = Set<UUID>()
  private let callObserver = CXCallObserver()

  private var voicePosedAsVideo: Bool {
    callObserver.calls.contains { !$0.hasEnded && posedAsVideo.contains($0.uuid) }
  }

  private func notePosed(_ call: UUID, _ posed: Bool) {
    let known = Set(callObserver.calls.filter { !$0.hasEnded }.map { $0.uuid })
    posedAsVideo.formIntersection(known)
    if posed { posedAsVideo.insert(call) }
  }

  /// Our own calls, and when each was first seen. See comeBackIfCovered.
  private var outgoingSeen = [UUID: Date]()

  func callObserver(_ callObserver: CXCallObserver, callChanged call: CXCall) {
    guard call.isOutgoing else { return }
    if call.hasEnded {
      outgoingSeen[call.uuid] = nil
    } else if outgoingSeen[call.uuid] == nil {
      outgoingSeen[call.uuid] = Date()
    }
  }

  /// In the car, iOS can put its own call screen over ours just as a call
  /// begins. For every outgoing call it tells that screen twice to get ready;
  /// when the second time comes late (redialling within seconds of the last
  /// call), it is taken for a tap on the call indicator, and the screen opens.
  /// That hides us, and a hidden app gets no camera: a video call from which the
  /// other side saw nobody (2026-12-28).
  ///
  /// We are still in front for about half a second then, and may ask to stay.
  /// Once per call, and only as it begins: later it is the user who leaves.
  func comeBackIfCovered() {
    guard isCarConnected,
      let call = callObserver.calls.first(where: { $0.isOutgoing && !$0.hasEnded })
    else { return }
    let age = -(outgoingSeen[call.uuid] ?? Date()).timeIntervalSinceNow
    guard age < 1, let url = URL(string: "freecaller://call") else { return }
    outgoingSeen[call.uuid] = .distantPast
    UIApplication.shared.open(url) { opened in
      CallSoundLog.add("covered \(String(format: "%.2f", age)) s into the call, back in front=\(opened)")
    }
  }

  static var microphoneAllowed: Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
  }

  func startCall(_ args: [String: Any]) {
    if dartReady {
      intentsChannel?.invokeMethod("startCall", arguments: args)
    } else {
      pendingStartCall = args
      pendingStartCallAt = Date()
    }
  }

  override func application(
    _ application: UIApplication,
    continue userActivity: NSUserActivity,
    restorationHandler: @escaping ([UIUserActivityRestoring]?) -> Void
  ) -> Bool {
    if handleStartCall(userActivity) { return true }
    return super.application(
      application, continue: userActivity, restorationHandler: restorationHandler)
  }

  /// Writes the roster snapshot into the App Group (read by the Intents
  /// extension's resolveContacts) and teaches Siri the contact names.
  private func syncContacts(_ arguments: Any?) {
    guard let args = arguments as? [String: Any],
      let contacts = args["contacts"] as? [[String: Any]]
    else { return }

    if let container = FileManager.default.containerURL(
      forSecurityApplicationGroupIdentifier: Self.appGroupId),
      let json = try? JSONSerialization.data(withJSONObject: contacts)
    {
      try? json.write(to: container.appendingPathComponent(Self.contactsFile), options: .atomic)
    }

    // Teach Siri the family names so it recognises «Позвони Аиде». Needs the
    // Siri entitlement (now present); the App Group snapshot above is what the
    // extension reads to resolve the spoken name to a uid.
    //
    // An EMPTY list is a real instruction, not a no-op: it is what sign-out
    // syncs. The contacts.json written above is then `[]`, so the extension
    // resolves nobody, and the vocabulary has to be removed explicitly —
    // setVocabularyStrings with an empty set is not documented to clear it, and
    // skipping the call (the old `if !names.isEmpty`) left the previous
    // account's family names taught to Siri on a signed-out phone.
    // The watch app calls the same people (and an empty list signs it out).
    WatchSync.shared.push(contacts: contacts)

    let names = contacts.compactMap { $0["displayName"] as? String }.filter { !$0.isEmpty }
    if names.isEmpty {
      INVocabulary.shared().removeAllVocabularyStrings()
    } else {
      INVocabulary.shared().setVocabularyStrings(NSOrderedSet(array: names), of: .contactName)
    }
  }

  /// Whether the phone is locked AND this process can run a call without being
  /// opened. (Protected data is unavailable from about ten seconds after
  /// locking; a ring in that gap just prompts to unlock, as a video call does.)
  ///
  /// Nor if the microphone has never been allowed: iOS asks for that only in an
  /// open app, and the call would come up without one.
  private var canAnswerWithoutUnlocking: Bool {
    !UIApplication.shared.isProtectedDataAvailable && engineCanRun
      && AppDelegate.microphoneAllowed
  }

  /// Whether Dart, which is what joins a call, can do so right now. It needs the
  /// stored session: that is missing when signed out, and unreadable between a
  /// restart of the phone and its first unlock. Dart must not be started then —
  /// it would take the phone for a signed-out one.
  private var engineCanRun: Bool { WatchSync.hasStoredSession }

  /// Start the Flutter engine that the scene would otherwise start. Asking for
  /// a registrar is what makes FlutterAppDelegate create and run it; when a
  /// scene does come up, its view controller adopts this same engine.
  func startEngineWithoutScene() {
    guard engineCanRun, !engineSetUp, let registrar = registrar(forPlugin: "FreecallerApp") else { return }
    setUpEngine(registry: self, messenger: registrar.messenger())
  }

  /// The name this phone's owner saved the caller under, if any; the push only
  /// carries what callers call themselves. Written by Dart (ContactNames.save),
  /// read here directly because Dart may not be running. Nil before the first
  /// unlock after a restart, when UserDefaults can't be read.
  static func savedContactName(uid: String?) -> String? {
    guard let uid, let raw = UserDefaults.standard.string(forKey: "flutter.deviceNames"),
      let names = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: String],
      let name = names[uid], !name.isEmpty
    else { return nil }
    return name
  }

  // MARK: - PushKit (VoIP push → CallKit, synchronously)

  func pushRegistry(
    _ registry: PKPushRegistry, didUpdate pushCredentials: PKPushCredentials, for type: PKPushType
  ) {
    guard type == .voIP else { return }
    let token = pushCredentials.token.map { String(format: "%02x", $0) }.joined()
    SwiftFlutterCallkitIncomingPlugin.ensureSharedInstance().setDevicePushTokenVoIP(token)
  }

  func pushRegistry(_ registry: PKPushRegistry, didInvalidatePushTokenFor type: PKPushType) {
    guard type == .voIP else { return }
    SwiftFlutterCallkitIncomingPlugin.ensureSharedInstance().setDevicePushTokenVoIP("")
  }

  func pushRegistry(
    _ registry: PKPushRegistry,
    didReceiveIncomingPushWith payload: PKPushPayload,
    for type: PKPushType,
    completion: @escaping () -> Void
  ) {
    guard type == .voIP else {
      completion()
      return
    }
    // Apple requires reporting an incoming call for EVERY VoIP push, in the
    // same run loop, before completion — the app may be terminated and Dart
    // not running. Failure = 0xbaadca11 crash and push throttling.
    let payloadDict = payload.dictionaryPayload
    // Never `sharedInstance?`: on a background launch Flutter may not have
    // registered the plugin yet, and optional chaining on nil reported nothing
    // AND never called completion. This creates the instance if need be.
    let plugin = SwiftFlutterCallkitIncomingPlugin.ensureSharedInstance()
    let appName = "Звонилка"
    let callerName =
      Self.savedContactName(uid: payloadDict["callerId"] as? String)
      ?? (payloadDict["callerName"] as? String).flatMap { $0.isEmpty ? nil : $0 }
    let isCancel = (payloadDict["cancel"] as? String) == "true"

    // The call id must be a UUID — CallKit takes nothing else. The plugin
    // answers a non-UUID by calling completion WITHOUT reporting a call, which
    // is precisely what gets the app killed, so it is never handed one: a push
    // with a missing or malformed id is reported under a fresh UUID and ended
    // as failed in the same breath. The user is never rung for garbage — for
    // someone who cannot see the screen, a ring that can only be answered into
    // nothing is worse than no ring.
    guard let callId = payloadDict["callId"] as? String,
      let uuid = UUID(uuidString: callId)
    else {
      NSLog("[Freecaller] VoIP push with invalid callId — reported and ended")
      plugin.reportAndEndCall(
        uuid: UUID(), callerName: callerName ?? appName, appName: appName,
        reason: .failed, completion: completion)
      return
    }

    // Cancel push: the caller hung up before we answered. If the ring is up,
    // this ends it as REMOTE-ended — no CXEndCallAction, so Dart is told
    // `ended`, not that the user declined. If it is not (the cancel overtook
    // its ring, or the ring was already dealt with), Apple still wants a call
    // reported for this push, so one is reported and ended inside the report's
    // completion. Either way the live provider's configuration, the plugin's
    // stored data for a call in progress and the audio session are left alone;
    // the details are on reportAndEndCall.
    if isCancel {
      plugin.reportAndEndCall(
        uuid: uuid, callerName: callerName ?? appName, appName: appName,
        reason: .remoteEnded, completion: completion)
      return
    }

    let isVideo = (payloadDict["video"] as? String) == "true"
    let inCar = engineCanRun && isCarConnected
    let reportAsVideo = isVideo || !(canAnswerWithoutUnlocking || inCar)
    CallSoundLog.add("incoming, in car=\(inCar) reported as video=\(reportAsVideo)")
    notePosed(uuid, reportAsVideo && !isVideo)
    // What the Phone app files the call under, and hands back when it is tapped
    // there. Same as _params in call_ui_callkit.dart.
    let phone = payloadDict["callerPhone"] as? String ?? ""
    let callData = flutter_callkit_incoming.Data(args: [
      // The string as the server sent it, not uuid.uuidString (which is
      // upper-case): Dart matches events to its session by this exact id.
      "id": callId,
      "nameCaller": callerName ?? appName,
      "handle": phone.isEmpty ? payloadDict["callerId"] as? String ?? "" : phone,
      "handleType": phone.isEmpty ? "generic" : "number",
      "normalHandle": 1,
      "appName": appName,
      // A call reported as video makes iOS open the app on answer — landing on
      // our in-call screen with the video button instead of the native UI — so
      // voice calls are normally reported as video too. On a locked phone that
      // costs a Face ID or passcode prompt, so there a voice call is reported
      // as what it is. So it is in the car, which has a call screen of its own
      // but did not show it for these. The real voice/video mode (and audio
      // routing below) still comes from the call doc.
      "type": reportAsVideo ? 1 : 0,
      "extra": ["video": isVideo, "callerId": payloadDict["callerId"] as? String ?? ""],
      // Longer than the caller waits (45 s, counted from a little later than
      // this ring started), so that it is their cancel push that ends the ring.
      // At 45 s here the ring was gone when the cancel came, and Apple's rule
      // that every push shows a call made it flash up as a second one.
      "duration": 55000,
      "supportsVideo": true,
      "maximumCallGroups": 1,
      "supportsDTMF": false,
      "supportsHolding": false,
      "supportsGrouping": false,
      "supportsUngrouping": false,
      "audioSessionMode": isVideo ? "videoChat" : "voiceChat",
    ])
    plugin.showCallkitIncoming(callData, fromPushKit: true, completion: completion)

    // Launched by this very push, with no scene and so no Flutter: start it, or
    // an answer on the lock screen would have nobody to join the call.
    startEngineWithoutScene()
  }

  // MARK: - CallkitIncomingAppDelegate (CXProvider forwarding)

  func onAccept(_ call: Call, _ action: CXAnswerCallAction) {
    action.fulfill()
  }

  func onDecline(_ call: Call, _ action: CXEndCallAction) {
    action.fulfill()
  }

  func onEnd(_ call: Call, _ action: CXEndCallAction) {
    action.fulfill()
  }

  func onTimeOut(_ call: Call) {}

  func didActivateAudioSession(_ audioSession: AVAudioSession) {
    // Hand the CallKit-activated session over to WebRTC — the counterpart
    // of useManualAudio in didFinishLaunching.
    let session = RTCAudioSession.sharedInstance()
    session.audioSessionDidActivate(audioSession)
    session.isAudioEnabled = true
    allowSoundEngine(true)
  }

  func didDeactivateAudioSession(_ audioSession: AVAudioSession) {
    let session = RTCAudioSession.sharedInstance()
    session.audioSessionDidDeactivate(audioSession)
    session.isAudioEnabled = false
    allowSoundEngine(false)
  }

  // MARK: - Calls placed in CarPlay

  /// The sound goes to the car only while something plays, so its microphone
  /// among the available ones and our own screen there count as well.
  private var isCarConnected: Bool {
    let session = AVAudioSession.sharedInstance()
    return session.currentRoute.outputs.contains { $0.portType == .carAudio }
      || (session.availableInputs ?? []).contains { $0.portType == .carAudio }
      || UIApplication.shared.connectedScenes.contains { $0.session.role == .carTemplateApplication }
  }

  /// Starting or stopping the engine takes a moment, so not on the main thread;
  /// one queue, so that a call ending and the next one starting stay in order.
  private let soundEngineQueue = DispatchQueue(label: "freecaller.sound-engine", qos: .userInitiated)

  /// Whether CallKit's audio is ours to use right now. Main thread only.
  private var callAudioActive = false

  // MARK: - Ringing tone of an outgoing call

  /// Played here and not by the audioplayers plugin, which cannot play anything
  /// without setting the audio session's category first. That replaced what
  /// CallKit and LiveKit had set up for the call with a session that mixes with
  /// others, under a running call; suspected of the calls placed in CarPlay
  /// whose microphone sent only silence (2026-12-27). AVAudioPlayer plays into
  /// the session as it is, and goes wherever the call goes.
  private var ringback: AVAudioPlayer?
  private var ringbackWanted = false

  private func setRingback(_ on: Bool) {
    ringbackWanted = on
    if on { CallSoundLog.add("ringback wanted, call audio active=\(callAudioActive)") }
    updateRingback()
  }

  /// Never before CallKit has handed the audio over: playing would activate it.
  private func updateRingback() {
    guard ringbackWanted, callAudioActive else {
      ringback?.stop()
      ringback = nil
      return
    }
    if ringback != nil { return }
    let key = FlutterDartProject.lookupKey(forAsset: "assets/sounds/ringback.wav")
    guard let path = Bundle.main.path(forResource: key, ofType: nil),
      let player = try? AVAudioPlayer(contentsOf: URL(fileURLWithPath: path))
    else {
      CallSoundLog.add("ringback: cannot open the tone")
      return
    }
    player.numberOfLoops = -1
    ringback = player
    let playing = player.play()
    CallSoundLog.add("ringback playing=\(playing)")
  }

  private func allowSoundEngine(_ on: Bool, done: ((Bool) -> Void)? = nil) {
    callAudioActive = on
    updateRingback()
    soundEngineQueue.async {
      let applied = LiveKitPlugin.setEngineAvailability(isInputAvailable: on, isOutputAvailable: on)
      CallSoundLog.add("sound engine allowed=\(on) applied=\(applied)")
      if let done { DispatchQueue.main.async { done(applied) } }
    }
  }

  func providerDidReset() {}
}

/// What the audio session was doing during calls, kept on the phone only:
/// Library/Caches/call-sound.log, read over a cable. No names or numbers, just
/// kinds of microphone and speaker. For trouble that only shows in the car.
enum CallSoundLog {
  private static let queue = DispatchQueue(label: "freecaller.sound-log", qos: .utility)
  private static let file = FileManager.default
    .urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("call-sound.log")

  private static let clock: DateFormatter = {
    let clock = DateFormatter()
    clock.locale = Locale(identifier: "en_US_POSIX")
    clock.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return clock
  }()

  static func start() {
    queue.async {
      let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int
      if let size, size > 200_000 { try? FileManager.default.removeItem(at: file) }
    }
    let center = NotificationCenter.default
    center.addObserver(
      forName: AVAudioSession.routeChangeNotification, object: nil, queue: nil
    ) { note in
      add("route changed, reason \(note.userInfo?[AVAudioSessionRouteChangeReasonKey] ?? "?")")
    }
    center.addObserver(
      forName: AVAudioSession.interruptionNotification, object: nil, queue: nil
    ) { note in
      add("interruption, type \(note.userInfo?[AVAudioSessionInterruptionTypeKey] ?? "?")")
    }
    center.addObserver(
      forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: nil
    ) { _ in add("media services reset") }
    add("app started")
  }

  static func add(_ what: String) {
    let at = Date()
    queue.async {
      let session = AVAudioSession.sharedInstance()
      let inputs = session.currentRoute.inputs.map { $0.portType.rawValue }.joined(separator: "+")
      let line =
        "\(clock.string(from: at)) \(what)"
        + " | mic=\(inputs.isEmpty ? "none" : inputs) out=\(AppDelegate.routeDescription())"
        + " \(session.category.rawValue) \(session.mode.rawValue)"
        + " options=\(session.categoryOptions.rawValue) rate=\(Int(session.sampleRate))\n"
      NSLog("Freecaller: \(line)")
      if let handle = try? FileHandle(forWritingTo: file) {
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data(line.utf8))
      } else {
        try? Data(line.utf8).write(to: file)
      }
    }
  }
}
