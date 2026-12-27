import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:freecaller/l10n/app_localizations.dart';
import 'package:livekit_client/livekit_client.dart';
import 'package:proximity_sensor/proximity_sensor.dart';

import '../data/contact_discovery.dart';
import '../data/models.dart';
import '../data/saved_pictures.dart';
import '../services/call_engine.dart';
import '../services/call_locks.dart';
import '../services/livekit_service.dart';
import 'theme/modernist.dart';

/// On-dark palette for the immersive call surface. The rest of the app is the
/// light Modernist system, but the call screen goes full-dark like the native
/// Telegram/WhatsApp call UI — reusing Archivo + the red accent so it still
/// reads as the same app.
abstract final class _Call {
  static const bgTop = Color(0xFF2C2523);
  static const bgBottom = Color(0xFF141110);
  static const onDark = Color(0xFFF5F4F3);
  static const onDarkMuted = Color(0xFFB4AFAD);
  static Color get glass => Colors.white.withValues(alpha: 0.14);
  static Color get glassBorder => Colors.white.withValues(alpha: 0.22);
}

/// Shown while dialing or in a call. Dark, immersive, native-feeling.
///
/// Voice: a large circular avatar over a warm-charcoal gradient with a faint
/// accent glow, name + timer, and a floating tray of glass controls above a big
/// round End button. Video: the active feed fills the screen with a rounded
/// self-view floating bottom-right (tap to swap); controls float over a scrim.
class InCallScreen extends StatefulWidget {
  const InCallScreen({
    super.key,
    required this.engine,
    required this.livekit,
    required this.names,
    required this.avatars,
  });

  final CallEngine engine;
  final LiveKitService livekit;
  final ContactNames names;

  /// Peers' profile pictures, for the voice screen's big avatar.
  final PeerAvatars avatars;

  @override
  State<InCallScreen> createState() => _InCallScreenState();
}

class _InCallScreenState extends State<InCallScreen> {
  bool _localFullscreen = false;
  // Where the floating self-view rests, and where it is while a finger drags
  // it (null when not dragging). It snaps to a corner on release.
  Alignment _selfCorner = Alignment.bottomRight;
  Offset? _selfDrag;
  Timer? _timer;
  StreamSubscription<int>? _proximitySub;
  bool _proximityOn = false; // what has been applied
  bool _proximityWanted = false; // what the latest build asked for
  Future<void> _proximityWork = Future.value();
  final CallLocks _locks = CallLocks();
  bool _keepAwake = false;
  bool _upright = false;
  // Video chrome (name/timer + controls) auto-hides a few seconds after it
  // appears and comes back on tap, like the native call apps.
  bool _controlsVisible = true;
  bool _hideScheduled = false;
  Timer? _hideTimer;
  // A screen reader (or switch access) is driving the phone. Refreshed on every
  // build from MediaQuery; see [_pinControlsForScreenReader].
  bool _screenReader = false;

  CallEngine get engine => widget.engine;
  LiveKitService get livekit => widget.livekit;

  @override
  void dispose() {
    _timer?.cancel();
    _hideTimer?.cancel();
    // Any proximity step still queued must find nothing left to do.
    _proximityWanted = false;
    _proximitySub?.cancel();
    ProximitySensor.setProximityScreenOff(false).catchError((Object _) {});
    // Leaving the call screen with the flag still set would keep the phone
    // awake for good.
    _syncKeepAwake(false);
    _syncUpright(false);
    super.dispose();
  }

  /// Fade the video chrome out after a spell of no interaction.
  void _armHide() {
    _hideTimer?.cancel();
    _hideTimer = null;
    if (_screenReader) return;
    _hideTimer = Timer(const Duration(seconds: 10), () {
      // Checked again when it fires: VoiceOver can be switched on during the
      // ten seconds this was pending.
      if (mounted && !_screenReader) setState(() => _controlsVisible = false);
    });
  }

  /// The video chrome never hides while a screen reader is on.
  ///
  /// Hidden chrome is `opacity: 0` behind an IgnorePointer, which takes Mute,
  /// Flip and — the one that matters — Hang up out of the semantics tree. For
  /// someone who cannot see the screen that is not "tucked away", it is gone:
  /// ten seconds into a video call there was no way left to end it. Fading the
  /// buttons is a nicety for people watching the picture, so whoever is not
  /// watching it simply does not get the fade. Called from build, so it follows
  /// VoiceOver being switched on mid-call too.
  void _pinControlsForScreenReader(bool screenReader) {
    _screenReader = screenReader;
    if (!screenReader) return;
    _controlsVisible = true;
    _hideTimer?.cancel();
    _hideTimer = null;
  }

  /// Tap anywhere on the video toggles the chrome; showing it re-arms the fade.
  void _toggleControls() {
    if (_screenReader) return; // pinned on — see above
    setState(() => _controlsVisible = !_controlsVisible);
    if (_controlsVisible) {
      _armHide();
    } else {
      _hideTimer?.cancel();
    }
  }

  /// Blank the screen when held to the ear during a voice call (like a normal
  /// call); keep it on for video. Android only holds the screen-off wake lock
  /// while the events stream is listened — subscribing is what arms it there.
  ///
  /// Called from build, so calls overlap: each records what is wanted and joins
  /// one queue, and each queued step acts on what is wanted *by the time it
  /// runs*, not on what its caller asked for. Unserialised, an "off" (or
  /// dispose) landing while "on" was still awaiting the platform found no
  /// subscription to cancel, and then "on" resumed and created one nobody would
  /// ever cancel — on Android, a held screen-off wake lock after the call.
  void _syncProximity(bool wantOn) {
    if (wantOn == _proximityWanted) return;
    _proximityWanted = wantOn;
    _proximityWork = _proximityWork.then((_) => _applyProximity());
  }

  Future<void> _applyProximity() async {
    final wantOn = _proximityWanted;
    if (!mounted || wantOn == _proximityOn) return;
    _proximityOn = wantOn;
    try {
      if (wantOn) {
        await ProximitySensor.setProximityScreenOff(true);
        // dispose() can land during that await; it cancels the subscription it
        // can see, which is not this one yet.
        if (!mounted) return;
        _proximitySub = ProximitySensor.events.listen((_) {});
      } else {
        await _proximitySub?.cancel();
        _proximitySub = null;
        await ProximitySensor.setProximityScreenOff(false);
      }
    } catch (_) {}
  }

  /// Hold the screen awake for a video call, and let it go afterwards.
  ///
  /// Nothing was doing this: the locks a call takes are for the CPU and the
  /// Wi-Fi radio, so a video call dimmed and then slept in the user's hand like
  /// any idle screen. Voice is deliberately excluded — there the screen is
  /// supposed to blank against the ear (see [_syncProximity]).
  void _syncKeepAwake(bool wantOn) {
    if (wantOn == _keepAwake) return;
    _keepAwake = wantOn;
    _locks.setKeepScreenOn(wantOn);
  }

  /// Hold a voice call upright: there is nothing to turn the phone for, and on
  /// its side the buttons had no room and covered the avatar. Video turns.
  void _syncUpright(bool wantOn) {
    if (wantOn == _upright) return;
    _upright = wantOn;
    // An empty list hands the choice back to the app's own settings.
    SystemChrome.setPreferredOrientations(
        wantOn ? const [DeviceOrientation.portraitUp] : const []);
  }

  /// Run a repaint tick for as long as we're connected.
  ///
  /// The tick only asks for a rebuild — the elapsed value itself comes from the
  /// engine, per call. This State is not a reliable clock: a backgrounded app
  /// builds no frames, so it can survive the end of one call and the start of
  /// the next, and a seconds counter kept here showed the second call
  /// continuing from the first one's 45 minutes.
  void _syncTimer() {
    final running = engine.phase == EnginePhase.inCall;
    if (running == (_timer != null)) return;
    if (!running) {
      _timer?.cancel();
      _timer = null;
      return;
    }
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  String get _elapsed {
    final since = engine.connectedAt;
    final elapsed = since == null ? 0 : DateTime.now().difference(since).inSeconds;
    final seconds = elapsed < 0 ? 0 : elapsed;
    final m = (seconds ~/ 60).toString().padLeft(2, '0');
    final s = (seconds % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    _syncTimer();
    _pinControlsForScreenReader(MediaQuery.of(context).accessibleNavigation);
    final loc = AppLocalizations.of(context)!;
    final session = engine.session;
    // Prefer the name from the user's own address book over the server name.
    final name = session == null
        ? ''
        : widget.names.resolve(session.peerUid, session.peerName);
    final isVideo = session?.isVideo ?? false;
    _syncProximity(!isVideo); // voice → screen-off near ear; video → keep on
    _syncKeepAwake(isVideo); // …and video must not dim while it is being watched
    // Phones only, a folded iPhone Duo (466x678) among them. An unfolded one
    // (959x674) and tablets have the room either way up, and upright may be
    // sideways there.
    _syncUpright(!isVideo && MediaQuery.sizeOf(context).shortestSide < 600);
    final dialing = engine.phase == EnginePhase.dialing && !engine.answering;
    // Full spoken status for VoiceOver; the visual pieces are decoration.
    final reconnecting = engine.reconnecting;
    final spoken = dialing
        ? loc.dialing(name)
        : engine.answering
            ? '$name. ${loc.connecting}'
            : reconnecting
                ? loc.reconnecting
                : loc.inCallWith(name);
    final sub = dialing || engine.answering
        ? loc.connecting
        : reconnecting
            ? loc.reconnecting
            : _elapsed;

    // Voice keeps its controls always on; leaving video resets the auto-hide.
    if (!isVideo) {
      _controlsVisible = true;
      _hideScheduled = false;
      _hideTimer?.cancel();
      _hideTimer = null;
    }

    return AnnotatedRegion<SystemUiOverlayStyle>(
      // A light clock and battery: this is the one dark screen in the app.
      value: const SystemUiOverlayStyle(
        statusBarBrightness: Brightness.dark, // iOS: what is behind them
        statusBarIconBrightness: Brightness.light, // Android: the icons
      ),
      child: Scaffold(
        backgroundColor: _Call.bgBottom,
        body: isVideo
            ? _videoCall(loc, name, sub, spoken)
            : _voiceCall(loc, name, sub, spoken),
      ),
    );
  }

  // ------------------------------------------------------------- voice call

  Widget _voiceCall(AppLocalizations loc, String name, String sub, String spoken) {
    return Stack(
      fit: StackFit.expand,
      children: [
        // Warm-charcoal vertical gradient ground.
        const DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [_Call.bgTop, _Call.bgBottom],
            ),
          ),
        ),
        SafeArea(
          child: Column(
            children: [
              Expanded(
                child: Center(
                  child: Semantics(
                    label: spoken,
                    child: ExcludeSemantics(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Stack(
                            clipBehavior: Clip.none,
                            children: [
                              // Faint accent glow, around the avatar wherever
                              // the layout puts it.
                              Positioned.fill(
                                left: -110,
                                top: -110,
                                right: -110,
                                bottom: -110,
                                child: DecoratedBox(
                                  decoration: BoxDecoration(
                                    shape: BoxShape.circle,
                                    gradient: RadialGradient(
                                      colors: [
                                        Mod.accent.withValues(alpha: 0.22),
                                        Mod.accent.withValues(alpha: 0.0),
                                      ],
                                    ),
                                  ),
                                ),
                              ),
                              _Avatar(
                                name: name,
                                size: 140,
                                imageUrl: widget.avatars
                                    .urlFor(engine.session?.peerUid ?? ''),
                              ),
                            ],
                          ),
                          const SizedBox(height: Mod.s6),
                          Padding(
                            padding:
                                const EdgeInsets.symmetric(horizontal: Mod.s6),
                            child: Text(
                              name,
                              textAlign: TextAlign.center,
                              style: Mod.h1(color: _Call.onDark),
                            ),
                          ),
                          const SizedBox(height: Mod.s3),
                          Text(
                            sub,
                            style: Mod.name(color: _Call.onDarkMuted)
                                .copyWith(fontSize: 18, fontWeight: FontWeight.w400),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
              _tray([
                _muteButton(loc),
                // The route is chosen when the call comes up (prepareRoute).
                if (!engine.answering) _speakerButton(loc),
                // Mode switch only works once connected — hide it while ringing.
                if (engine.phase == EnginePhase.inCall) _videoModeButton(loc),
              ]),
            ],
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------- video call

  Widget _videoCall(AppLocalizations loc, String name, String sub, String spoken) {
    // Once connected, prime the one-shot auto-hide so the chrome fades away.
    if (engine.phase == EnginePhase.inCall &&
        _controlsVisible &&
        !_hideScheduled) {
      _hideScheduled = true;
      _armHide();
    }
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: _toggleControls,
      // The detector wraps the whole screen, buttons included, so its own tap
      // action would land on an unnamed node that merely contains everything
      // else. The feed below carries the action instead, as a leaf with a name.
      excludeFromSemantics: true,
      child: Stack(
        fit: StackFit.expand,
        children: [
          // Active (fullscreen) feed — and, for assistive tech that works from
          // labels without being a screen reader (Voice Control, "tap …"), the
          // named target for bringing the buttons back. With a screen reader on
          // the buttons never leave, so there is nothing to toggle and no node:
          // a button that does nothing is only noise to swipe past.
          Semantics(
            container: true,
            button: !_screenReader,
            label: _screenReader ? null : loc.toggleCallControls,
            onTap: _screenReader ? null : _toggleControls,
            child: ValueListenableBuilder<VideoTrack?>(
              valueListenable:
                  _localFullscreen ? livekit.localVideo : livekit.remoteVideo,
              builder: (context, track, _) => track != null
                  ? VideoTrackRenderer(track, fit: VideoViewFit.cover)
                  : const ColoredBox(color: _Call.bgBottom),
            ),
          ),
          // Our own camera's renderer has a tap detector inside it (focus),
          // which beats the screen-wide one above and swallowed the tap that
          // brings the buttons back. This layer sits in front of it and so wins
          // the tap; translucent, so a pinch still reaches the renderer's zoom.
          GestureDetector(
            behavior: HitTestBehavior.translucent,
            excludeFromSemantics: true,
            onTap: _toggleControls,
          ),
          // Name/timer + controls fade together; the feed and self-view stay.
          AnimatedOpacity(
            opacity: _controlsVisible ? 1 : 0,
            duration: const Duration(milliseconds: 250),
            child: IgnorePointer(
              ignoring: !_controlsVisible,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  // Top scrim so the name/timer stay legible over any feed.
                  const _Scrim(alignment: Alignment.topCenter, height: 160),
                  // Bottom scrim behind the controls.
                  const _Scrim(alignment: Alignment.bottomCenter, height: 260),
                  // Name + timer top-left, own-camera switch top-right.
                  SafeArea(
                    bottom: false,
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(Mod.s6, Mod.s4, Mod.s6, 0),
                      child: Align(
                        alignment: Alignment.topCenter,
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(
                              child: Semantics(
                                label: spoken,
                                child: ExcludeSemantics(
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: Mod.h2(color: _Call.onDark)
                                            .copyWith(fontSize: 24),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(sub,
                                          style:
                                              Mod.meta(color: _Call.onDarkMuted)),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: Mod.s3),
                            _cameraToggle(loc),
                          ],
                        ),
                      ),
                    ),
                  ),
                  // Controls floating over the bottom scrim.
                  SafeArea(
                    top: false,
                    child: Align(
                      alignment: Alignment.bottomCenter,
                      child: _tray([
                        _muteButton(loc),
                        _flipButton(loc),
                        // Mode switch only works once connected.
                        if (engine.phase == EnginePhase.inCall)
                          _voiceModeButton(loc),
                      ]),
                    ),
                  ),
                ],
              ),
            ),
          ),
          // Floating rounded self-view — always visible, tap to swap, drag to
          // move. It rests in a corner, keeping clear of the name and the
          // control tray while the chrome is showing and moving into the freed
          // space once it fades, like the native call apps.
          SafeArea(
            child: LayoutBuilder(
              builder: (context, box) => Stack(
                children: [_floatingSelfView(loc, box.biggest)],
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// The self-view is shaped like the screen: upright in portrait, lying down
  /// in landscape, where the camera's picture is wide too.
  static Size _selfSizeIn(Size area) =>
      area.width > area.height ? const Size(150, 104) : const Size(104, 150);

  /// Top-left position of the self-view resting in [corner] of [area].
  Offset _selfCornerOffset(Alignment corner, Size area) {
    const inset = Mod.s4;
    final top = _controlsVisible ? 96.0 : inset; // under the name/timer row
    // Above the control tray — except in landscape, where there is no height
    // for that but the tray is centred and leaves the corners free.
    final landscape = area.width > area.height;
    final bottom = _controlsVisible && !landscape ? 240.0 : inset;
    final size = _selfSizeIn(area);
    return Offset(
      corner.x < 0 ? inset : area.width - size.width - inset,
      corner.y < 0 ? top : area.height - size.height - bottom,
    );
  }

  Widget _floatingSelfView(AppLocalizations loc, Size area) {
    final size = _selfSizeIn(area);
    final dragging = _selfDrag != null;
    final pos = _selfDrag ?? _selfCornerOffset(_selfCorner, area);
    Offset clamp(Offset o) => Offset(
          o.dx.clamp(0, math.max(0, area.width - size.width)).toDouble(),
          o.dy.clamp(0, math.max(0, area.height - size.height)).toDouble(),
        );
    return AnimatedPositioned(
      // Follow the finger exactly; glide only when settling into a corner or
      // making room for the chrome.
      duration: dragging ? Duration.zero : const Duration(milliseconds: 250),
      curve: Curves.easeOut,
      left: pos.dx,
      top: pos.dy,
      child: GestureDetector(
        onPanStart: (_) => setState(() => _selfDrag = pos),
        onPanUpdate: (d) => setState(() => _selfDrag = clamp(_selfDrag! + d.delta)),
        onPanEnd: (d) {
          // Where a flick is heading, not just where the finger let go, picks
          // the corner: a short fast throw should land where it was thrown.
          final end = _selfDrag! + d.velocity.pixelsPerSecond * 0.15;
          final centre = end + size.center(Offset.zero);
          setState(() {
            _selfCorner = Alignment(
              centre.dx < area.width / 2 ? -1 : 1,
              centre.dy < area.height / 2 ? -1 : 1,
            );
            _selfDrag = null;
          });
        },
        onPanCancel: () => setState(() => _selfDrag = null),
        child: _selfView(loc, size),
      ),
    );
  }

  Widget _selfView(AppLocalizations loc, Size size) {
    return ValueListenableBuilder<VideoTrack?>(
      valueListenable: _localFullscreen ? livekit.remoteVideo : livekit.localVideo,
      builder: (context, track, _) => Semantics(
        button: true,
        label: loc.swapVideo,
        child: Container(
          width: size.width,
          height: size.height,
          decoration: BoxDecoration(
            color: _Call.bgTop,
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: _Call.glassBorder, width: 1.5),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.45),
                blurRadius: 18,
                offset: const Offset(0, 6),
              ),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(15),
            child: Stack(
              fit: StackFit.expand,
              children: [
                // Show the feed, or a camera-off placeholder so the tile never
                // just disappears (e.g. the peer has no video yet).
                if (track != null)
                  ExcludeSemantics(
                    child: VideoTrackRenderer(track, fit: VideoViewFit.cover),
                  )
                else
                  const Center(
                    child: Icon(Icons.videocam_off,
                        color: _Call.onDarkMuted, size: 28),
                  ),
                // The local camera's renderer has its own tap/pinch detector
                // (focus/zoom); an opaque overlay on top wins the swap tap.
                GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () =>
                      setState(() => _localFullscreen = !_localFullscreen),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------------------------------------------------------------- controls

  /// A centered row of glass controls with the big round End button below.
  Widget _tray(List<Widget> controls) {
    final loc = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Mod.s6, Mod.s6, Mod.s6, Mod.s6),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              for (final (i, c) in controls.indexed) ...[
                if (i > 0) const SizedBox(width: Mod.s8),
                c,
              ],
            ],
          ),
          const SizedBox(height: Mod.s6),
          _endButton(loc),
        ],
      ),
    );
  }

  Widget _muteButton(AppLocalizations loc) {
    final muted = engine.muted;
    return _RoundControl(
      label: muted ? loc.unmute : loc.mute,
      caption: loc.capMic,
      icon: muted ? Icons.mic_off : Icons.mic,
      active: muted,
      onTap: engine.toggleMute,
    );
  }

  Widget _speakerButton(AppLocalizations loc) {
    return ValueListenableBuilder<bool>(
      valueListenable: livekit.speakerOn,
      builder: (context, speaker, _) => _RoundControl(
        label: speaker ? loc.speakerOff : loc.speakerOn,
        caption: loc.capSpeaker,
        icon: speaker ? Icons.volume_up : Icons.volume_down,
        active: speaker,
        onTap: engine.toggleSpeaker,
      ),
    );
  }

  /// Stop or resume our own camera, mid-video-call. Lives in the top-right
  /// corner rather than the tray: a fourth round control does not fit one row
  /// on a phone, and this belongs with the picture rather than with the
  /// call-wide controls — it changes only what we send, not the call's mode.
  Widget _cameraToggle(AppLocalizations loc) {
    final off = engine.cameraOff;
    return Semantics(
      button: true,
      label: off ? loc.cameraOn : loc.cameraOff,
      child: InkWell(
        onTap: engine.toggleCamera,
        customBorder: const CircleBorder(),
        child: ExcludeSemantics(
          child: ClipOval(
            child: BackdropFilter(
              filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
              child: Container(
                width: 52,
                height: 52,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: off ? Mod.accent : _Call.glass,
                  border: Border.all(
                    color: off ? Mod.accent : _Call.glassBorder,
                    width: 1.5,
                  ),
                ),
                child: Icon(
                  off ? Icons.videocam_off : Icons.videocam,
                  size: 24,
                  color: _Call.onDark,
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _flipButton(AppLocalizations loc) {
    return _RoundControl(
      label: loc.switchCamera,
      caption: loc.capCamera,
      icon: Icons.cameraswitch,
      active: false,
      onTap: engine.switchCamera,
    );
  }

  /// Voice call → turn on video (publishes our camera; the peer sees us, theirs stays off).
  Widget _videoModeButton(AppLocalizations loc) {
    return _RoundControl(
      label: loc.turnOnVideo,
      caption: loc.kindVideo,
      icon: Icons.videocam,
      active: false,
      onTap: () => engine.setVideo(true),
    );
  }

  /// Video call → drop back to voice (stops the camera; peer follows).
  Widget _voiceModeButton(AppLocalizations loc) {
    return _RoundControl(
      label: loc.turnOffVideo,
      caption: loc.kindVoice,
      icon: Icons.call,
      active: false,
      onTap: () => engine.setVideo(false),
    );
  }

  Widget _endButton(AppLocalizations loc) {
    return Semantics(
      button: true,
      label: loc.hangUp,
      child: InkWell(
        onTap: engine.hangUp,
        customBorder: const CircleBorder(),
        child: ExcludeSemantics(
          child: Container(
            width: 72,
            height: 72,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: Mod.accent,
              shape: BoxShape.circle,
              boxShadow: [
                BoxShadow(
                  color: Mod.accent.withValues(alpha: 0.45),
                  blurRadius: 20,
                  offset: const Offset(0, 6),
                ),
              ],
            ),
            child: Transform.rotate(
              angle: 2.356, // ~135° — the "hang up" phone
              child: const Icon(Icons.call, color: Colors.white, size: 30),
            ),
          ),
        ),
      ),
    );
  }
}

/// A circular avatar for the dark call surface: the peer's picture if we have
/// one, their initials otherwise — and their initials again while it loads or
/// if it fails, since a voice call must not sit behind a blank circle.
class _Avatar extends StatelessWidget {
  const _Avatar({required this.name, required this.size, this.imageUrl = ''});

  final String name;
  final double size;
  final String imageUrl;

  @override
  Widget build(BuildContext context) {
    final initials =
        Initials(name: name, size: size * 0.34, color: _Call.onDark);
    return Container(
      width: size,
      height: size,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: Colors.white.withValues(alpha: 0.08),
        border: Border.all(color: _Call.glassBorder, width: 2),
      ),
      child: imageUrl.isEmpty
          ? initials
          : ClipOval(
              child: Image(
                image: SavedPicture(imageUrl),
                width: size,
                height: size,
                fit: BoxFit.cover,
                gaplessPlayback: true,
                frameBuilder: (_, child, frame, now) =>
                    now || frame != null ? child : initials,
                errorBuilder: (_, _, _) => initials,
              ),
            ),
    );
  }
}

/// A top- or bottom-anchored gradient scrim for legibility over video.
class _Scrim extends StatelessWidget {
  const _Scrim({required this.alignment, required this.height});

  final Alignment alignment;
  final double height;

  @override
  Widget build(BuildContext context) {
    final fromTop = alignment == Alignment.topCenter;
    return Align(
      alignment: alignment,
      child: IgnorePointer(
        child: Container(
          height: height,
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: fromTop ? Alignment.topCenter : Alignment.bottomCenter,
              end: fromTop ? Alignment.bottomCenter : Alignment.topCenter,
              colors: [
                Colors.black.withValues(alpha: 0.55),
                Colors.black.withValues(alpha: 0.0),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// A round frosted-glass control with a small caption: accent-filled when
/// active, translucent glass when idle.
class _RoundControl extends StatelessWidget {
  const _RoundControl({
    required this.label,
    required this.caption,
    required this.icon,
    required this.active,
    required this.onTap,
  });

  final String label;
  final String caption;
  final IconData icon;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: label,
      child: InkWell(
        onTap: onTap,
        customBorder: const CircleBorder(),
        child: ExcludeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipOval(
                child: BackdropFilter(
                  filter: ui.ImageFilter.blur(sigmaX: 12, sigmaY: 12),
                  child: Container(
                    width: 64,
                    height: 64,
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: active ? Mod.accent : _Call.glass,
                      border: Border.all(
                        color: active ? Mod.accent : _Call.glassBorder,
                        width: 1.5,
                      ),
                    ),
                    child: Icon(icon, size: 26, color: _Call.onDark),
                  ),
                ),
              ),
              const SizedBox(height: Mod.s2),
              SizedBox(
                width: 80,
                child: Text(
                  caption,
                  textAlign: TextAlign.center,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: Mod.caption(color: _Call.onDarkMuted),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
