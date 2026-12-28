import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:pocketbase/pocketbase.dart';

import '../core/config.dart';
import '../core/log.dart';
import '../data/diagnostics_repo.dart';
import 'call_locks.dart';
import 'join_mic.dart';

/// Wraps a single LiveKit room connection (the app is one-call-at-a-time).
/// Room name == callId; the server mints a token per participant. Voice
/// calls default to the earpiece, video calls to the speaker + front camera.
class LiveKitService {
  LiveKitService(this._pb, {CallLocks? locks, DiagnosticsRepo? diagnostics})
      : _locks = locks ?? CallLocks(),
        _diagnostics = diagnostics ?? DiagnosticsRepo(_pb);

  final PocketBase _pb;

  /// The Android bridge — used here only for its native audio route.
  final CallLocks _locks;

  /// Where the audio-route report goes on a phone whose logs we can't read.
  final DiagnosticsRepo _diagnostics;

  Room? _room;
  String? _roomCallId;
  EventsListener<RoomEvent>? _listener;

  final _peerJoined = StreamController<void>.broadcast();
  final _disconnected = StreamController<void>.broadcast();
  final _micFailed = StreamController<String>.broadcast();

  /// Fires when the remote participant joins the room (call is truly live).
  Stream<void> get onPeerJoined => _peerJoined.stream;

  /// Fires when the room connection drops for any reason.
  Stream<void> get onDisconnected => _disconnected.stream;

  /// Fires with the call id when the microphone could not be opened: the join
  /// publishes it on its own, so that failure does not reach [connect].
  Stream<String> get onMicFailed => _micFailed.stream;

  /// True while the call has no working media path: the SDK is resuming or
  /// rebuilding its connection, or the peer we were talking to has dropped out
  /// of the room and not come back.
  ///
  /// Neither is a disconnect. The SDK keeps retrying on a schedule that runs
  /// past a minute, and says nothing meanwhile — so a path that died mid-call
  /// was a silent call with a running timer until somebody hung up. The engine
  /// bounds that wait; this is what it watches.
  final interrupted = ValueNotifier<bool>(false);
  bool _reconnecting = false;
  bool _peerSeen = false;

  void _updateInterrupted() {
    final room = _room;
    interrupted.value = room != null &&
        (_reconnecting || (_peerSeen && room.remoteParticipants.isEmpty));
  }

  /// Remote participant's camera feed, for the in-call screen.
  final remoteVideo = ValueNotifier<VideoTrack?>(null);

  /// Our own camera feed (small self-view for sighted family members).
  final localVideo = ValueNotifier<VideoTrack?>(null);

  /// The audio route we WANT, as last chosen for this call — not necessarily
  /// what the OS is doing this instant.
  ///
  /// Both platforms rebuild the audio session more than once per call (at
  /// connect, and again when tracks appear), and every rebuild re-decides the
  /// route from scratch. So the choice is kept here and re-asserted at each of
  /// those moments; treating the OS as the source of truth is how a toggle
  /// pressed before the call connects silently disappears.
  final speakerOn = ValueNotifier<bool>(false);

  CameraPosition _cameraPosition = CameraPosition.front;

  bool get isConnected => _room?.connectionState == ConnectionState.connected;
  bool get hasPeer => (_room?.remoteParticipants.isNotEmpty) ?? false;

  /// Bumped by every [connect] and [disconnect]. A connect that finds it moved
  /// while it was awaiting has been overtaken and must not install its room.
  int _generation = 0;

  /// Ask the server for this call's room token.
  ///
  /// Public so a caller can start it EARLY, alongside work it would otherwise
  /// wait behind: the callee fetches it while the accept write is on the wire
  /// (the server mints for a `ringing` call as well as an `accepted` one), and
  /// hands the future to [connect]. Each step of setting up a call is a round
  /// trip to Moscow, and server logs showed them strictly in a row.
  ///
  /// Bounded: on a network that drops packets the request otherwise hangs for
  /// as long as the OS keeps the socket, and the caller sat on «Соединение…»
  /// for all of it.
  Future<LiveKitGrant> fetchGrant(String callId) async {
    // The server checks we are a participant of a call that is still live
    // before it mints anything (pb_hooks/livekit.pb.js).
    final result = await _pb
        .send<Map<String, dynamic>>(
          Config.pbLiveKitTokenPath,
          method: 'POST',
          body: {'callId': callId},
        )
        .timeout(Config.roomTokenTimeout);
    final data = Map<String, dynamic>.from(result);
    return LiveKitGrant(
      token: data['token'] as String,
      url: data['url'] as String,
      iceServers: _parseIceServers(data['iceServers']),
    );
  }

  /// Desired mic state while the mic is being published as part of the join
  /// (see [connect]); null when no such publish is pending.
  ///
  /// The join publishes the mic itself, on a task of its own inside the SDK.
  /// A [setMicEnabled] landing while that is still in flight — and the engine
  /// makes one right after connecting, iOS another when CallKit hands over the
  /// audio session — would find no mic publication yet and publish a SECOND
  /// one. So until the join's publish lands, [setMicEnabled] only records what
  /// it wants, and it is applied to the publication once it exists.
  final _joinMic = JoinMic();

  Future<void> connect(
    String callId, {
    required bool video,
    bool micEnabled = true,
    Future<LiveKitGrant>? grant,
  }) async {
    // Never open a second room for the SAME call — a duplicate identity would
    // kick the first. A room left over from a DIFFERENT call is a different
    // problem: returning early there would hand the new call a connection to
    // the old room, i.e. a call with no audio at all. Close it and go on.
    if (_room != null) {
      if (_roomCallId == callId) return;
      log('livekit: closing leftover room $_roomCallId before joining $callId');
      await disconnect();
    }
    // Connecting takes a second or two, and the call can end inside it: the
    // user hangs up on «Соединение…», or the caller gives up just as we answer.
    // The teardown for that runs disconnect(), which finds no room yet — and
    // then this method used to finish and install one, mic about to be
    // published, with nobody left to close it until the next call. So note the
    // generation here and refuse to go on if it moved.
    final generation = ++_generation;
    final joinMic = _joinMic.begin(enabled: micEnabled);
    final LiveKitGrant granted;
    final bool micAllowed;
    try {
      final allowed = _locks.microphoneAllowed();
      granted = await (grant ?? fetchGrant(callId));
      micAllowed = await allowed;
      if (generation != _generation) {
        throw StateError('livekit connect for $callId overtaken before joining');
      }
    } catch (_) {
      _joinMic.finish(joinMic);
      rethrow;
    }
    final token = granted.token;
    final url = granted.url;
    // Optional TURN relay advertised by the backend (coturn over TLS/443) for
    // clients whose network throttles the direct media path to the SFU — the
    // callee on such a network otherwise can't bring media up in time and the
    // call drops right after answer. The server sends short-lived credentials;
    // we hand them to the peer connection. `iceTransportPolicy` stays default
    // ('all'), so healthy clients still go direct and only fall back to relay.
    final iceServers = granted.iceServers;

    _cameraPosition = CameraPosition.front;
    final room = Room(
      roomOptions: RoomOptions(
        // Graceful degradation for constrained networks (e.g. Russian ISPs that
        // throttle the direct media flow to our foreign server — audio fits but
        // an un-adaptive 720p stream doesn't, so video used to fail outright).
        // Simulcast publishes low fallback layers so a throttled uplink keeps
        // sending 180p/360p instead of stalling on 720p, and the SFU forwards a
        // low layer to a throttled receiver; healthy networks still pull 720p.
        // adaptiveStream stays OFF: on a 1:1 fullscreen call it only risks
        // pausing the remote feed when the render view can't be measured.
        adaptiveStream: false,
        dynacast: false,
        defaultAudioPublishOptions: const AudioPublishOptions(dtx: true),
        defaultCameraCaptureOptions: const CameraCaptureOptions(
          cameraPosition: CameraPosition.front,
          params: VideoParametersPresets.h720_169,
        ),
        defaultVideoPublishOptions: const VideoPublishOptions(
          simulcast: true,
          videoSimulcastLayers: [
            VideoParametersPresets.h180_169,
            VideoParametersPresets.h360_169,
          ],
          // Under bandwidth pressure, shed both resolution and framerate rather
          // than freezing — keeps a usable low-res feed alive on a throttled link.
          degradationPreference: DegradationPreference.balanced,
        ),
        // The user's choice, not the call mode: they may have hit the
        // speaker button while this was still connecting.
        defaultAudioOutputOptions: AudioOutputOptions(speakerOn: speakerOn.value),
      ),
    );
    final listener = room.createListener();
    _listener = listener
      ..on<ParticipantConnectedEvent>((_) {
        _peerSeen = true;
        _updateInterrupted();
        _peerJoined.add(null);
        // The peer's audio track is about to arrive and the session gets
        // reconfigured with it; put the route back afterwards.
        _reassertRoute();
      })
      ..on<TrackSubscribedEvent>((event) {
        if (event.track is VideoTrack) {
          // A camera that is off stays published, only muted: it has no picture
          // to show until TrackUnmutedEvent.
          if (!event.publication.muted) remoteVideo.value = event.track as VideoTrack;
        } else {
          // Remote audio just arrived, which is exactly when the platform
          // re-decides the output device.
          _reassertRoute();
        }
      })
      ..on<TrackUnsubscribedEvent>((event) {
        if (event.track == remoteVideo.value) remoteVideo.value = null;
      })
      // The peer switching their camera off and on. The track stays subscribed
      // throughout, and its renderer goes on showing the last frame it got.
      ..on<TrackMutedEvent>((event) {
        if (event.participant is RemoteParticipant &&
            event.publication.track == remoteVideo.value) {
          remoteVideo.value = null;
        }
      })
      ..on<TrackUnmutedEvent>((event) {
        final track = event.publication.track;
        if (event.participant is RemoteParticipant && track is VideoTrack) {
          remoteVideo.value = track;
        }
      })
      // A full reconnect reports every remote participant as gone before it
      // reports them back, so this and the reconnect events below describe the
      // same outage as often as not — hence one flag, not two.
      ..on<ParticipantDisconnectedEvent>((_) => _updateInterrupted())
      ..on<RoomResumingEvent>((_) {
        log('livekit resuming (media path or signal lost)');
        _reconnecting = true;
        _updateInterrupted();
      })
      ..on<RoomReconnectingEvent>((_) {
        log('livekit full reconnect');
        _reconnecting = true;
        _updateInterrupted();
      })
      ..on<RoomReconnectedEvent>((_) {
        log('livekit reconnected');
        _reconnecting = false;
        _updateInterrupted();
      })
      ..on<LocalTrackPublishedEvent>((event) {
        if (event.publication.source == TrackSource.microphone) {
          _settleJoinMic(room, joinMic, callId);
        }
      })
      ..on<RoomDisconnectedEvent>((event) {
        log('livekit disconnected: ${event.reason}');
        _disconnected.add(null);
      });

    // Publish the mic as part of the join rather than after it. Published
    // afterwards, it waited for the join to finish and then set up a second
    // connection to the SFU from scratch (the publisher side), which the SFU
    // logs showed costing 0.6–1.2 s on every call. Asked for here, the SDK
    // starts it the moment the server answers the join, alongside the rest.
    // The mic still stays silent on iOS until CallKit activates the audio
    // session (manual audio, AppDelegate), exactly as before.
    // A user who muted while «Соединение…» was up gets it too, only silent (see
    // [_silentMic]), so that every call opens its mic at the same point.
    //
    // Not on a phone that has not allowed the microphone yet: the ordinary way
    // asks for it, and its failure ends the call instead of leaving it up in
    // silence.
    if (!micAllowed) {
      _joinMic.finish(joinMic);
    } else {
      // A publish that never lands must not hold every later mic change
      // hostage: after this long, mic changes go straight to the SDK again.
      Future.delayed(Config.joinMicPublishTimeout, () {
        _settleJoinMic(room, joinMic, callId);
      });
    }

    LocalAudioTrack? silentMic;
    try {
      if (_joinMic.wanted(joinMic) == false) silentMic = await _silentMic();
      await room.connect(
        url,
        token,
        connectOptions: iceServers.isEmpty
            ? const ConnectOptions()
            : ConnectOptions(
                rtcConfiguration: RTCConfiguration(iceServers: iceServers),
              ),
        fastConnectOptions: micAllowed
            ? FastConnectOptions(
                microphone: silentMic == null
                    ? const TrackOption(enabled: true)
                    : TrackOption(track: silentMic))
            : null,
      );
      if (generation != _generation) {
        throw StateError('livekit connect for $callId overtaken while joining');
      }
    } catch (_) {
      // Failed or overtaken: either way this room is nobody's. Close it here —
      // disconnect() only knows about a room that was installed.
      if (identical(_listener, listener)) _listener = null;
      _joinMic.finish(joinMic);
      try {
        await silentMic?.stop();
        await listener.dispose();
        await room.disconnect();
        await room.dispose();
      } catch (e) {
        log('livekit: closing abandoned room failed', error: e);
      }
      rethrow;
    }
    _room = room;
    _roomCallId = callId;
    // Connecting brings the audio session up and applies its own routing; the
    // choice above has to be re-asserted on the far side of that. The delayed
    // repeat is for Android: the device list is populated asynchronously once
    // the session starts, and a speaker that was not enumerated yet cannot be
    // selected — some OEM builds only expose it a beat later.
    await _applyRoute();
    Future.delayed(const Duration(milliseconds: 800), _reassertRoute);
    if (room.remoteParticipants.isNotEmpty) {
      _peerSeen = true;
      _peerJoined.add(null);
    }
  }

  /// The value last handed to the SDK, so an unchanged one need not be pushed
  /// again on iOS. Cleared with the room: a new call gets a new session, and
  /// the preference has to be asserted onto it from scratch.
  bool? _sdkSpeakerPreference;

  /// Push [speakerOn] onto the platform. Safe to call repeatedly — it is meant
  /// to be, since each call is a correction of whatever the audio session just
  /// decided on its own.
  Future<void> _applyRoute() async {
    if (_room == null) return;
    try {
      // First the SDK, so its own device switcher agrees with us and does not
      // undo the choice on the next device-change event…
      //
      // AudioManager rather than the older Hardware.setSpeakerphoneOn, which as
      // of livekit_client 2.10 forwards here anyway. `force` stays off: forcing
      // the speaker over a connected headset at the SDK level would contradict
      // the native path below, which deliberately leaves the audio on a headset
      // the call is actually going through.
      //
      // Skipped on iOS when the preference has not changed. There this call is
      // a full session rebuild (setConfiguration + setActive + its own port
      // override) and it runs BEFORE the native step below, so the "already on
      // that route" / "left on external device" guards there can never prevent
      // it — a re-apply for an unchanged value is exactly the click
      // [_reassertRoute] says iOS must not pay. Android has to repeat it: the
      // output devices are enumerated late, so the same value must be pushed
      // again once the speaker actually exists.
      if (defaultTargetPlatform == TargetPlatform.android ||
          _sdkSpeakerPreference != speakerOn.value) {
        _sdkSpeakerPreference = speakerOn.value;
        await AudioManager.instance.setSpeakerOutputPreferred(speakerOn.value);
      }
      // …then the platform API directly, which is what actually moves the audio
      // on OEM builds that ignore what the SDK asked for.
      final native = await _locks.setSpeaker(speakerOn.value, callId: _roomCallId);
      final outputs = await Hardware.instance.audioOutputs();
      final report = 'speaker=${speakerOn.value}'
          '${native == null ? '' : ' | native: $native'}'
          ' | outputs=[${outputs.map((d) => d.label).join(', ')}]';
      log('audio route -> $report');
      // And to the server, because on the phone this is for, the line above goes
      // nowhere: release builds compile log() out and the device is never on a
      // cable. Sends only when the report CHANGES, so the several re-asserts a
      // call makes cost one write, not five. Never awaited.
      if (native != null) {
        _diagnostics.record('audioRoute', detail: report, callId: _roomCallId);
      }
    } catch (e) {
      log('applying audio route (speaker=${speakerOn.value}) failed', error: e);
    }
  }

  /// Re-apply the route after something that may have changed it.
  ///
  /// Android only, deliberately. There the output device list is built
  /// asynchronously once the audio session starts, so an early request can be
  /// dropped for a device that is not enumerated yet. iOS keeps the preference
  /// across its own reconfigurations, and re-asserting there just rebuilds the
  /// audio session for nothing — audible as a click mid-call.
  void _reassertRoute() {
    if (defaultTargetPlatform == TargetPlatform.android) _applyRoute();
  }

  /// Re-apply the desired route because the platform has just handed us a NEW
  /// audio session — on iOS, CallKit activating one.
  ///
  /// Deliberately not gated to Android like [_reassertRoute]. That one fires on
  /// events that merely MIGHT have disturbed the route, which on iOS means
  /// rebuilding the session for nothing (audible as a click). This one fires
  /// only when the session the route was applied to has been replaced, so the
  /// choice genuinely is gone: the speaker turned on while "Соединение…" was up
  /// was applied to a session CallKit then swapped out from under it, which is
  /// exactly the "speaker ignored if enabled before connecting" report.
  ///
  /// No-op before the room exists — [connect] applies the route itself, so a
  /// session activated before then is already covered.
  Future<void> reapplyRoute() => _applyRoute();

  /// The default route for a call of this mode: voice to the earpiece, video to
  /// the speaker. Called before connecting, so that a toggle pressed while the
  /// call is still connecting overrides it instead of being overwritten by it.
  void prepareRoute({required bool video}) => speakerOn.value = video;

  /// Parse the backend's optional `iceServers` payload into LiveKit ICE
  /// servers. Setting these replaces the server-advertised list (the SFU
  /// advertises none), so a malformed entry is skipped rather than trusted.
  List<RTCIceServer> _parseIceServers(Object? raw) {
    if (raw is! List) return const [];
    final servers = <RTCIceServer>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final m = Map<String, dynamic>.from(entry);
      final urls = (m['urls'] as List?)
          ?.map((e) => e.toString())
          .where((s) => s.isNotEmpty)
          .toList();
      if (urls == null || urls.isEmpty) continue;
      servers.add(RTCIceServer(
        urls: urls,
        username: m['username'] as String?,
        credential: m['credential'] as String?,
      ));
    }
    return servers;
  }

  Future<void> setMicEnabled(bool enabled) async {
    // While the join is still publishing the mic this only notes the wish, and
    // [_settleJoinMic] applies it to that publication when it lands.
    if (_joinMic.note(enabled)) return;
    await _room?.localParticipant?.setMicrophoneEnabled(enabled);
  }

  /// A microphone for a join that the user has already muted: it is opened as
  /// usual, but not a sound of it is sent. [_settleJoinMic] turns this into an
  /// ordinary mute, or into sound if they have unmuted in the meantime.
  Future<LocalAudioTrack> _silentMic() async {
    final track = await LocalAudioTrack.create(const AudioCaptureOptions());
    track.mediaStreamTrack.enabled = false;
    return track;
  }

  /// The mic publish started by the join has landed (or given up): apply the
  /// last mic state asked for in the meantime, and let later changes through.
  void _settleJoinMic(Room room, Object joinMic, String callId) {
    final wanted = _joinMic.finish(joinMic);
    // Already settled, or released by a disconnect / failed join. `_room` is
    // still null while connect() is finishing; any OTHER room means this one
    // has been replaced.
    if (wanted == null || !identical(_room ?? room, room)) return;
    final published =
        room.localParticipant?.getTrackPublicationBySource(TrackSource.microphone);
    final track = published?.track;
    if (track != null) track.mediaStreamTrack.enabled = wanted; // see [_silentMic]
    // Muted here with the capture left running, and not stopped as a mute during
    // the call does: it has only just been opened.
    final applied = published != null && !wanted
        ? published.mute(stopOnMute: false)
        : room.localParticipant?.setMicrophoneEnabled(wanted);
    applied?.then((_) {}, onError: (Object e) {
      log('applying mic state after join failed', error: e);
      if (wanted && identical(_room ?? room, room)) _micFailed.add(callId);
    });
  }

  /// Safe to call repeatedly: iOS can't capture camera while backgrounded
  /// (e.g. answered from the lock screen), so the engine retries this when
  /// the app foregrounds.
  Future<void> setCameraEnabled(bool enabled) async {
    final participant = _room?.localParticipant;
    if (participant == null) return;
    try {
      final publication = await participant.setCameraEnabled(enabled);
      localVideo.value =
          enabled ? publication?.track as VideoTrack? : null;
    } catch (e) {
      log('setCameraEnabled($enabled) failed', error: e);
    }
  }

  Future<void> switchCamera() async {
    final track = localVideo.value;
    if (track is! LocalVideoTrack) return;
    _cameraPosition = _cameraPosition == CameraPosition.front
        ? CameraPosition.back
        : CameraPosition.front;
    try {
      await track.setCameraPosition(_cameraPosition);
    } catch (e) {
      log('switchCamera failed', error: e);
    }
  }

  /// Record the choice first, then try to apply it. Order matters: before the
  /// room exists there is no audio session to route, and the request would be
  /// dropped — but the choice must still stick, so that connect() and every
  /// re-assert after it use it.
  Future<void> setSpeaker(bool enabled) async {
    speakerOn.value = enabled;
    await _applyRoute();
  }

  Future<void> disconnect() async {
    _generation++; // strands any connect() still in flight — see there
    _joinMic.clear();
    final room = _room;
    _room = null;
    _roomCallId = null;
    _sdkSpeakerPreference = null;
    _reconnecting = false;
    _peerSeen = false;
    interrupted.value = false;
    remoteVideo.value = null;
    localVideo.value = null;
    await _listener?.dispose();
    _listener = null;
    await room?.disconnect();
    await room?.dispose();
  }
}

/// What the server hands out for joining one call's room: the token, the SFU
/// address, and the optional TURN relay. See [LiveKitService.fetchGrant].
class LiveKitGrant {
  const LiveKitGrant({required this.token, required this.url, required this.iceServers});

  final String token;
  final String url;
  final List<RTCIceServer> iceServers;
}
