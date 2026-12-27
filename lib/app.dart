import 'dart:async';
import 'dart:io';

import 'package:firebase_messaging/firebase_messaging.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:freecaller/l10n/app_localizations.dart';

import 'core/log.dart';
import 'data/call_repo.dart';
import 'data/contact_discovery.dart';
import 'data/models.dart';
import 'data/saved_pictures.dart';
import 'data/user_repo.dart';
import 'services/auth_service.dart';
import 'services/call_engine.dart';
import 'services/call_ui/call_ui.dart';
import 'services/intents/intents.dart';
import 'services/livekit_service.dart';
import 'services/push_registrar.dart';
import 'ui/activation_screen.dart';
import 'ui/in_call_screen.dart';
import 'ui/shell/main_shell.dart';
import 'ui/theme/modernist.dart';

/// Composition root: everything long-lived, created once in main().
class AppServices {
  AppServices({
    required this.auth,
    required this.users,
    required this.calls,
    required this.livekit,
    required this.callUi,
    required this.intents,
    required this.pushRegistrar,
    required this.discovery,
  });

  final AuthService auth;
  final UserRepo users;
  final CallRepo calls;
  final LiveKitService livekit;
  final CallUi callUi;
  final IntentsBridge intents;
  final PushRegistrar pushRegistrar;
  final ContactDiscoveryRepo discovery;
}

class FreecallerApp extends StatelessWidget {
  const FreecallerApp({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      onGenerateTitle: (context) => AppLocalizations.of(context)!.appTitle,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      theme: Mod.theme(),
      builder: (_, child) => darkStatusBar(child!),
      home: StreamBuilder(
        stream: services.auth.authState,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Scaffold(body: Center(child: CircularProgressIndicator()));
          }
          final uid = snapshot.data;
          if (uid == null) return ActivationScreenHost(services: services);
          return SignedInShell(services: services, uid: uid);
        },
      ),
    );
  }
}

/// A dark clock and battery on the app's light screens. It has to be said:
/// without it they would stay light after a call (InCallScreen).
Widget darkStatusBar(Widget child) => AnnotatedRegion<SystemUiOverlayStyle>(
      value: const SystemUiOverlayStyle(
        statusBarBrightness: Brightness.light,
        statusBarIconBrightness: Brightness.dark,
      ),
      child: child,
    );

class ActivationScreenHost extends StatelessWidget {
  const ActivationScreenHost({super.key, required this.services});

  final AppServices services;

  @override
  Widget build(BuildContext context) => ActivationScreen(auth: services.auth);
}

/// Signed-in world: loads the profile, owns the CallEngine, routes between
/// home and in-call, wires Siri/push/roster sync.
class SignedInShell extends StatefulWidget {
  const SignedInShell({super.key, required this.services, required this.uid});

  final AppServices services;
  final String uid;

  @override
  State<SignedInShell> createState() => _SignedInShellState();
}

class _SignedInShellState extends State<SignedInShell> with WidgetsBindingObserver {
  CallEngine? _engine;

  /// The engine while it starts, which is when a call answered before the app
  /// was running is picked up. Kept so that call has its screen meanwhile.
  CallEngine? _startingEngine;
  UserProfile? _profile;
  /// Roster relation: who the admin/invites linked this account to.
  List<Contact> _contacts = const [];

  /// Address-book discovery: who this phone has saved AND is on the app.
  List<Contact> _discovered = const [];
  List<CallDoc> _recents = const [];
  final _recentsLoaded = Completer<void>();

  /// The address book has been gone through once, whatever came of it.
  final _namesTried = Completer<void>();
  ContactNames _names = ContactNames.empty;

  /// Whose picture is where, as of the last launch: shown until the server has
  /// answered.
  Map<String, String> _savedAvatars = const {};
  String? _signInEmail;
  bool _bootstrapFailed = false;
  CallOutcome _announcedOutcome = CallOutcome.none;
  bool _announcedReconnecting = false;
  bool _bootstrapping = false;

  StreamSubscription<UserProfile?>? _profileBootSub;
  StreamSubscription<UserProfile?>? _profileSub;
  Timer? _bootTimeout;
  StreamSubscription<String?>? _signInEmailSub;
  StreamSubscription<List<Contact>>? _contactsSub;
  StreamSubscription<OutgoingCallRequest>? _siriSub;
  StreamSubscription<RemoteMessage>? _fcmForeground;
  StreamSubscription<List<CallDoc>>? _recentSub;

  AppServices get _s => widget.services;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadAvatars();
    _bootstrap();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // iOS can't capture camera in the background (e.g. call answered from
    // the lock screen) — re-assert it once the app is visible.
    if (state == AppLifecycleState.resumed) {
      _engine?.ensureCameraOn();
      _loadNames(); // contacts may have been granted/edited while away
      _s.auth.refreshSession(); // push the session expiry forward
    }
  }

  /// Read the address book once and derive both things that depend on it: the
  /// uid -> saved-name map (device names beat server names everywhere a person
  /// is shown) and the people discovery says are on the app.
  Future<void> _loadNames() async {
    List<DiscoveredContact>? loaded;
    try {
      loaded = await _s.discovery.loadDeviceContacts();
    } on ContactMatchException {
      // The backend was unreachable. Keep the names and the Siri vocabulary we
      // already have — this runs on every resume, and rebuilding them from a
      // failed match would drop every person from Siri until the next success.
      return;
    }
    if (!mounted) return;
    final discovered = loaded;
    if (discovered == null) {
      // No consent or no permission: nothing was read, and nothing was sent.
      _keepNames(ContactNames.forgetSaved());
      _syncSiriContacts();
      return;
    }
    final blocked = await _s.discovery.blockedIds();
    if (!mounted) return;
    setState(() {
      _names = ContactNames({
        for (final c in discovered)
          if (c.onApp) c.uid!: c.name,
      });
      // The access sheet decides who this user is willing to see — and
      // therefore who Siri may place a call to.
      _discovered = [
        for (final c in discovered)
          if (c.onApp && !blocked.contains(c.deviceId)) c.toContact(),
      ];
    });
    _keepNames(_names.save()); // for calls that ring before the app is up
    _syncSiriContacts(); // re-teach Siri with the device names once we have them
  }

  void _keepAvatars(Future<void> work) => work
      .catchError((Object e) => log('keeping avatars failed', error: e));

  void _keepNames(Future<void> work) => work
      .catchError((Object e) => log('keeping contact names failed', error: e));

  Future<void> _loadAvatars() async {
    final saved = await SavedPictures.addresses();
    if (!mounted) return;
    setState(() => _savedAvatars = saved);
    for (final url in saved.values) {
      SavedPicture(url).warm();
    }
  }

  /// Everyone's picture by uid, from either source: the roster relation and
  /// address-book discovery. What the server says now wins over what was saved,
  /// also when that is "no picture any more".
  Map<String, String> _avatarUrls() {
    final urls = {..._savedAvatars};
    for (final c in [..._contacts, ..._discovered]) {
      urls[c.uid] = c.avatarUrl;
    }
    return urls..removeWhere((_, url) => url.isEmpty);
  }

  /// Hand everyone callable to Siri/the Intents extension, under the names they
  /// are saved as in the device address book, so «Позвони Mom» resolves.
  ///
  /// Both sources, deliberately. The roster relation covers people who were
  /// invited or linked by the admin — including anyone not in this phone's
  /// address book. Discovery covers everyone whose number IS in the address
  /// book and who turned out to be on the app, linked or not. Anyone the
  /// Contacts tab lets you tap must also be reachable by voice; using only the
  /// roster left discovered contacts tappable but unspeakable, which is not a
  /// distinction any user could guess at.
  void _syncSiriContacts() {
    final byUid = <String, Contact>{};
    for (final c in [..._contacts, ..._discovered]) {
      byUid[c.uid] = Contact(
        uid: c.uid,
        displayName: _names.resolve(c.uid, c.displayName),
        phone: c.phone,
      );
    }
    _s.intents.syncContacts(
      byUid.values.toList(),
      // What the Contacts tab lists. Without access to the address book there
      // is no such list, and everyone we know of is better than nobody.
      listed: {
        for (final c in _discovered.isEmpty ? _contacts : _discovered) c.uid,
      },
    );
    _syncRecents(); // the same names
    _keepAvatars(SavedPictures.saveAddresses(_avatarUrls()));
  }

  /// The call history for the car's screen, worded as on the phone's own.
  void _syncRecents() {
    // Not before it has loaded: the car would swap the history it has saved for
    // an empty one, and keep that for as long as there is no connection.
    if (!_recentsLoaded.isCompleted) return;
    final loc = AppLocalizations.of(context);
    if (loc == null) return;
    _s.intents.syncRecents([
      for (final call in _recents)
        RecentCallEntry.of(call, myUid: widget.uid, names: _names, loc: loc),
    ]);
  }

  /// Every call starts here. The history knows neither the number of someone we
  /// called nor always their name, and the iPhone's own call list needs both.
  void _startCall(Contact contact, {required bool video}) {
    final known = [..._contacts, ..._discovered]
        .where((c) => c.uid == contact.uid)
        .firstOrNull;
    _engine?.startCall(
      Contact(
        uid: contact.uid,
        displayName: _names.resolve(contact.uid, contact.displayName),
        phone: contact.phone.isEmpty ? known?.phone ?? '' : contact.phone,
      ),
      video: video,
    );
  }

  void _bootstrap() {
    _bootstrapFailed = false;
    _bootTimeout?.cancel();
    _profileBootSub?.cancel();
    // Re-issue the session token on every launch. Backends with a hard token
    // ceiling (PocketBase: 3 years) only keep a device signed in forever if the
    // client keeps pushing the expiry out; being silently logged out is the
    // worst failure this app has. Best-effort, never blocks bootstrap.
    _s.auth.refreshSession();
    // This first profile read hits the server — nothing is cached on a fresh
    // install — and a reviewer's VPN can throttle it even though sign-in got
    // through (that was the App Store 2.1 "loads indefinitely" cause). So never
    // hang on it: show a retry after a timeout, but KEEP listening so a slow
    // connection still finishes bootstrap on its own, without needing another
    // tap.
    _bootTimeout = Timer(const Duration(seconds: 15), () {
      if (mounted && _engine == null) setState(() => _bootstrapFailed = true);
    });
    _profileBootSub = _s.users.watchProfile(widget.uid).listen(
      (profile) {
        // _bootstrapping, not just _engine: the engine is only published once
        // init() has finished, and that is seconds of network on a slow link —
        // long enough for the retry screen to appear and be tapped. The second
        // profile event then built a second engine on the same call-UI stream,
        // and whichever lost the accept tore down the room the other had joined.
        if (profile == null || _engine != null || _bootstrapping) return;
        _bootstrapping = true;
        _bootTimeout?.cancel();
        _profileBootSub?.cancel();
        _profileBootSub = null;
        _completeBootstrap(profile);
      },
      onError: (Object e) => log('bootstrap: profile stream error', error: e),
    );
  }

  Future<void> _completeBootstrap(UserProfile profile) async {
    final engine = CallEngine(
      calls: _s.calls,
      livekit: _s.livekit,
      callUi: _s.callUi,
      myUid: profile.uid,
      myName: profile.displayName,
      myPhone: profile.phone,
    );
    engine.addListener(_onEngineChanged);
    _startingEngine = engine;
    try {
      await engine.init();
    } finally {
      _bootstrapping = false;
      _startingEngine = null;
    }

    // Show the home screen as soon as the engine is ready — the steps below
    // (permissions, token upload, listeners) must never block sign-in.
    if (!mounted) {
      engine.dispose();
      return;
    }
    setState(() {
      _engine = engine;
      _profile = profile;
      _bootstrapFailed = false; // clear the retry screen if it was showing
    });

    _loadNames().whenComplete(() {
      if (!_namesTried.isCompleted) _namesTried.complete();
    });
    // Keep following the profile after bootstrap.
    //
    // The bootstrap listener above unsubscribes as soon as it has a profile —
    // it exists to start the engine, once. Without this second subscription
    // the owner's own record is a snapshot taken at launch, so everything they
    // change about themselves in Settings (name, number, picture) saved to the
    // server but went on showing the old value until the app was restarted.
    // Everyone ELSE's details were always live, which made it look like their
    // own edits were the ones that hadn't worked.
    _profileSub = _s.users.watchProfile(widget.uid).listen(
      (profile) {
        if (profile == null || !mounted) return;
        setState(() => _profile = profile);
        // The name and number stamped on outgoing calls live in the engine.
        _engine?.updateIdentity(name: profile.displayName, phone: profile.phone);
      },
      onError: (Object e) => log('profile stream error', error: e),
    );
    // Surface the address a sign-in code gets mailed to, for Settings.
    _signInEmailSub = _s.users.watchSignInEmail().listen(
      (email) { if (mounted) setState(() => _signInEmail = email); },
      onError: (Object e) => log('sign-in email', error: e),
    );
    _s.callUi.requestPermissions().catchError((Object e) => log('permissions', error: e));
    _s.pushRegistrar.register().catchError((Object e) => log('register', error: e));

    var siriFlushed = false;
    _contactsSub = _s.users.watchContacts(widget.uid).listen((contacts) {
      setState(() => _contacts = contacts);
      // Keep Siri's vocabulary and the Intents extension snapshot current,
      // using the names as saved in the device address book (like everywhere).
      _syncSiriContacts();
      // Flush a Siri request that arrived before Dart was listening — only
      // once contacts exist, so the uid can resolve.
      if (!siriFlushed) {
        siriFlushed = true;
        _s.intents.ready();
      }
    });

    _siriSub = _s.intents.startCallRequests.listen((request) async {
      final current = _engine;
      final session = current?.session;
      if (current != null && session != null) {
        if (request.isVideoButtonFor(uid: session.peerUid, phone: session.peerPhone)) {
          current.turnOnVideo();
        }
        return; // one call at a time
      }
      // Tapped in the Phone app, which may have started us just now: the
      // history says who called and whether it was video, so give it a moment.
      if (request.handle.isNotEmpty) {
        await _recentsLoaded.future
            .timeout(const Duration(seconds: 3), onTimeout: () {});
        if (!mounted) return;
      }
      // Same two sources the vocabulary was built from, or Siri could match a
      // name it was taught and then fail to find the person behind it.
      var call = request.resolve([..._contacts, ..._discovered], _recents);
      if (call == null) {
        // Tapped in the car as the app was starting: it lists people from the
        // last time, who may not have loaded here yet.
        await Future.wait([_namesTried.future, _recentsLoaded.future])
            .timeout(const Duration(seconds: 6), onTimeout: () => const []);
        if (!mounted) return;
        call = request.resolve([..._contacts, ..._discovered], _recents);
      }
      // Something else may have come up while we waited.
      if (call != null && _engine?.session == null) {
        _startCall(call.contact, video: call.video);
      }
    });

    // Android foreground: VoIP-style pushes only arrive via FCM here; show
    // the native ring. iOS always rings natively via PushKit.
    if (Platform.isAndroid) {
      _fcmForeground = FirebaseMessaging.onMessage.listen((message) {
        final data = message.data;
        if (data['callId'] is! String) return;
        final callId = data['callId'] as String;
        if (data['type'] == 'cancel_call') {
          _s.callUi.dismiss(callId);
        } else if (data['type'] == 'incoming_call') {
          _s.callUi.showIncoming(CallDisplay(
            callId: callId,
            peerUid: data['callerId'] as String? ?? '',
            peerName: data['callerName'] as String? ?? '',
            peerPhone: data['callerPhone'] as String? ?? '',
            isVideo: data['video'] == 'true',
          ));
        }
      });
    }

    _recentSub = _s.calls.watchRecent(widget.uid).listen((recent) {
      setState(() => _recents = recent);
      if (!_recentsLoaded.isCompleted) _recentsLoaded.complete();
      _syncRecents();
    }, onError: (Object e) => log('recent calls', error: e));
  }

  void _retryBootstrap() {
    setState(() => _bootstrapFailed = false);
    _bootstrap();
  }

  /// Unregister this device's push token before signing out, so it stops
  /// ringing for the account it's leaving (a signed-out device must not keep
  /// receiving its calls).
  Future<void> _signOut() async {
    await _s.pushRegistrar.unregister();
    _forgetSiriContacts();
    await _s.auth.signOut();
  }

  /// Siri keeps what it was last taught. Without this the previous account's
  /// people stayed speakable after sign-out — «Позвони …» resolved to a uid the
  /// next account has never heard of.
  void _forgetSiriContacts() {
    _keepNames(ContactNames.forgetSaved());
    _savedAvatars = const {};
    _keepAvatars(SavedPictures.forget());
    try {
      _s.intents.syncContacts(const []);
      _s.intents.syncRecents(const []);
    } catch (e) {
      log('clearing Siri contacts failed', error: e);
    }
  }

  /// Permanently delete the account (Guideline 5.1.1(v)). Unregister this
  /// device's push token first (also cancels the rotation listeners), then the
  /// backend wipes all remaining data and the Auth user; the auth-state stream
  /// then returns the app to the activation screen. Rethrows so Settings can
  /// show a retry message on failure.
  Future<void> _deleteAccount() async {
    await _s.pushRegistrar.unregister();
    _forgetSiriContacts();
    await _s.auth.deleteAccount();
  }

  void _onEngineChanged() {
    if (!mounted) return;
    setState(() {});
    final engine = _engine;
    if (engine == null) return;
    if (engine.phase == EnginePhase.idle &&
        engine.lastOutcome != CallOutcome.none &&
        engine.lastOutcome != _announcedOutcome) {
      _announcedOutcome = engine.lastOutcome;
      _announceOutcome(engine.lastOutcome);
    }
    if (engine.phase != EnginePhase.idle) {
      _announcedOutcome = CallOutcome.none;
    }
    // Spoken once per outage, on the way in. The in-call screen shows it too,
    // but a screen-reader user holding the phone to their ear has no focus
    // there to be re-read.
    if (engine.reconnecting && !_announcedReconnecting) {
      final loc = AppLocalizations.of(context);
      if (loc != null) {
        SemanticsService.sendAnnouncement(
            View.of(context), loc.reconnecting, TextDirection.ltr);
      }
    }
    _announcedReconnecting = engine.reconnecting;
  }

  void _announceOutcome(CallOutcome outcome) {
    final loc = AppLocalizations.of(context);
    if (loc == null) return;
    final name = _engine?.lastPeerName ?? '';
    final text = switch (outcome) {
      CallOutcome.declined => loc.callDeclined(name),
      CallOutcome.noAnswer => loc.callNoAnswer(name),
      CallOutcome.failed => loc.callFailed,
      // A normal hangup says nothing: the end tone already marks it, and a
      // banner queued while the app was in the background stayed up until the
      // app was next seen — i.e. over the next call answered from the lock
      // screen.
      CallOutcome.ended || CallOutcome.none => null,
    };
    if (text == null) return;
    // Spoken by VoiceOver/TalkBack even with no visual focus change.
    SemanticsService.sendAnnouncement(View.of(context), text, TextDirection.ltr);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(text, style: const TextStyle(fontSize: 24))),
    );
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _bootTimeout?.cancel();
    _profileBootSub?.cancel();
    _profileSub?.cancel();
    _signInEmailSub?.cancel();
    _contactsSub?.cancel();
    _siriSub?.cancel();
    _fcmForeground?.cancel();
    _recentSub?.cancel();
    _engine?.removeListener(_onEngineChanged);
    _engine?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final engine = _engine ?? _startingEngine;
    final onCall = engine != null &&
        (engine.answering ||
            engine.phase == EnginePhase.dialing ||
            engine.phase == EnginePhase.inCall);
    if (_engine == null && !onCall) {
      if (_bootstrapFailed) {
        return _LoadError(
          onRetry: _retryBootstrap,
          onUseAnotherCode: _signOut,
        );
      }
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    // Names come from the phone's address book, but a picture is the person's
    // own — so this is keyed by uid and shared by every screen that shows one.
    final avatars = PeerAvatars(_avatarUrls());
    if (onCall) {
      return InCallScreen(
        engine: engine,
        livekit: _s.livekit,
        names: _names,
        avatars: avatars,
      );
    }
    final profile = _profile;
    if (profile == null) {
      return const Scaffold(body: Center(child: CircularProgressIndicator()));
    }
    return MainShell(
      profile: profile,
      recents: _recents,
      names: _names,
      avatars: avatars,
      signInEmail: _signInEmail,
      discovery: _s.discovery,
      onCall: _startCall,
      onSignOut: _signOut,
      onSaveName: (name) => _s.users.updateDisplayName(profile.uid, name),
      onSavePhone: (phone) => _s.users.updatePhone(profile.uid, phone),
      onSaveAvatar: (bytes, filename) =>
          _s.users.updateAvatar(profile.uid, bytes, filename),
      onRemoveAvatar: () => _s.users.removeAvatar(profile.uid),
      onRequestEmailChange: _s.users.requestEmailChange,
      onConfirmEmailChange: _s.users.confirmEmailChange,
      onReport: (message) => _s.users.submitSafetyReport(profile.uid, message),
      onDeleteAccount: _deleteAccount,
    );
  }
}

/// Shown when the initial profile load fails or times out, so the app can never
/// hang on a spinner (App Store rejection 2.1) — offers a retry.
class _LoadError extends StatelessWidget {
  const _LoadError({required this.onRetry, required this.onUseAnotherCode});

  final VoidCallback onRetry;
  final VoidCallback onUseAnotherCode;

  @override
  Widget build(BuildContext context) {
    final loc = AppLocalizations.of(context)!;
    return Scaffold(
      backgroundColor: Mod.bg,
      body: SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(Mod.s6),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(loc.loadError,
                    textAlign: TextAlign.center, style: Mod.body()),
                const SizedBox(height: Mod.s6),
                Semantics(
                  button: true,
                  label: loc.retry,
                  child: InkWell(
                    onTap: onRetry,
                    child: Container(
                      color: Mod.accent,
                      padding: const EdgeInsets.symmetric(
                          horizontal: Mod.s8, vertical: 16),
                      child: ExcludeSemantics(
                        child: Text(loc.retry, style: Mod.button()),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: Mod.s4),
                // Escape hatch: sign out back to the activation screen so a
                // different code can be entered if this account is stuck.
                Semantics(
                  button: true,
                  label: loc.useAnotherCode,
                  child: InkWell(
                    onTap: onUseAnotherCode,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                          horizontal: Mod.s4, vertical: 12),
                      child: ExcludeSemantics(
                        child: Text(loc.useAnotherCode,
                            style: Mod.name(color: Mod.accent)),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
