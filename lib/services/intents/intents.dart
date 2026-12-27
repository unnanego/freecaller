import '../../data/contact_discovery.dart';
import '../../data/models.dart';
import '../../l10n/app_localizations.dart';

class OutgoingCallRequest {
  const OutgoingCallRequest({
    this.contactUid = '',
    this.handle = '',
    required this.video,
    this.sure = true,
  });

  /// Who to call. Empty when only [handle] is known.
  final String contactUid;

  /// From the iPhone's own call list: what the earlier call was reported to iOS
  /// under. A phone number, or a uid where we had no number.
  final String handle;
  final bool video;

  /// Whether [video] is certainly the user's own wish, rather than iOS going by
  /// a voice call we reported to it as video.
  final bool sure;

  /// The video button on the iPhone's own call screen: it arrives as a request
  /// to call the person we are talking to.
  bool isVideoButtonFor({required String uid, required String phone}) =>
      video &&
      sure &&
      (contactUid.isNotEmpty
          ? contactUid == uid
          : handle.isNotEmpty && (handle == uid || _sameNumber(phone, handle)));

  /// Who this is among the people we know, and whether to call with video.
  /// Null if it is nobody.
  ///
  /// [recents] covers someone who called but is in neither list. It also says
  /// what kind of call it was: a voice call is reported to iOS as video (so
  /// that answering opens the app), the Phone app then asks for video back, and
  /// that would switch on a camera nobody asked for.
  ({Contact contact, bool video})? resolve(
    Iterable<Contact> people,
    List<CallDoc> recents,
  ) {
    Contact? found;
    final callers = [
      for (final c in recents)
        Contact(uid: c.callerId, displayName: c.callerName, phone: c.callerPhone),
    ];
    if (contactUid.isNotEmpty) {
      // The car lists the whole history, strangers included, and by uid.
      found = [
        ...people,
        ...callers,
        for (final c in recents) Contact(uid: c.calleeId, displayName: '', phone: ''),
      ].where((c) => c.uid == contactUid).firstOrNull;
      return found == null ? null : (contact: found, video: video);
    }
    found = [...people, ...callers]
        .where((c) => c.uid == handle || _sameNumber(c.phone, handle))
        .firstOrNull;
    if (found == null) return null;
    final last = recents
        .where((c) => c.callerId == found!.uid || c.calleeId == found.uid)
        .firstOrNull;
    return (contact: found, video: video && (last?.isVideo ?? false));
  }

  /// iOS may hand a number back written differently from how we gave it.
  static bool _sameNumber(String a, String b) {
    final x = a.replaceAll(RegExp(r'\D'), '');
    return x.isNotEmpty && x == b.replaceAll(RegExp(r'\D'), '');
  }
}

/// A line of the call history as the car shows it.
class RecentCallEntry {
  const RecentCallEntry({
    required this.uid,
    required this.name,
    required this.detail,
    required this.missed,
    required this.at,
  });

  /// Worded as in RecentsScreen: only an incoming call can be missed, and an
  /// outgoing one that nobody picked up is "no answer".
  factory RecentCallEntry.of(
    CallDoc call, {
    required String myUid,
    required ContactNames names,
    required AppLocalizations loc,
  }) {
    final outgoing = call.callerId == myUid;
    final missed = call.missedBy(myUid);
    final uid = outgoing ? call.calleeId : call.callerId;
    final name = names.resolve(uid, outgoing ? '' : call.callerName).trim();
    return RecentCallEntry(
      uid: uid,
      name: name.isEmpty ? loc.recentsUnknownPeer : name,
      detail: outgoing
          ? (call.state == CallState.missed ? loc.dirNoAnswer : loc.dirOutgoing)
          : (missed ? loc.dirMissed : loc.dirIncoming),
      missed: missed,
      at: call.createdAt,
    );
  }

  final String uid;
  final String name;
  final String detail;
  final bool missed;
  final DateTime? at;
}

/// Platform seam for OS voice assistants. On iOS this bridges the SiriKit
/// Intents extension (INStartCallIntent): outgoing-call requests arrive
/// from AppDelegate over a MethodChannel, and the roster is pushed the
/// other way (App Group snapshot + INVocabulary) so Siri can resolve and
/// recognize contact names.
abstract class IntentsBridge {
  /// Call requests from the OS (e.g. «Позвони Аиде через Звонилку»; Siri's
  /// video-call phrasing sets [OutgoingCallRequest.video]).
  Stream<OutgoingCallRequest> get startCallRequests;

  /// Publishes the roster to the OS layer whenever it changes. Siri knows all
  /// of them; the car's screen shows only those [listed], by uid.
  Future<void> syncContacts(List<Contact> contacts, {Set<String> listed = const {}});

  /// Publishes the call history, for the car's screen (CarPlay).
  Future<void> syncRecents(List<RecentCallEntry> recents);

  /// Call once a listener is attached: tells the native side Dart is live
  /// and flushes any call request buffered during a Siri cold launch.
  Future<void> ready();
}

class NoopIntentsBridge implements IntentsBridge {
  @override
  Stream<OutgoingCallRequest> get startCallRequests => const Stream.empty();

  @override
  Future<void> syncContacts(List<Contact> contacts, {Set<String> listed = const {}}) async {}

  @override
  Future<void> syncRecents(List<RecentCallEntry> recents) async {}

  @override
  Future<void> ready() async {}
}
