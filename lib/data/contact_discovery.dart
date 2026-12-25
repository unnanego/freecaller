import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter_contacts/flutter_contacts.dart' as fc;
import 'package:phone_numbers_parser/phone_numbers_parser.dart';
import 'package:pocketbase/pocketbase.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/config.dart';
import '../core/log.dart';
import 'models.dart';
import 'user_repo.dart';

/// What the match route knows about a registered number.
class _Match {
  const _Match({required this.uid, required this.avatarUrl});

  final String uid;
  final String avatarUrl;
}

/// That phone number or email address is already on the roster.
class InviteExistsException implements Exception {
  const InviteExistsException();
}

/// The backend could not be asked which numbers are registered.
///
/// Distinct from "nobody matched", and the distinction matters: this used to be
/// swallowed into an empty match map, which is indistinguishable from a roster
/// where none of your contacts use the app. Since discovery now re-runs on every
/// resume, one dropped request was enough to blank the Contacts list, the
/// device-name map and the Siri vocabulary — so callers must be able to tell
/// "found nothing" from "could not look".
class ContactMatchException implements Exception {
  const ContactMatchException(this.cause);

  final Object cause;

  @override
  String toString() => 'ContactMatchException: $cause';
}

/// The picked contact's fields could not be read, because contacts access was
/// refused (Android only — see [ContactDiscoveryRepo.pickContact]).
class ContactPickDeniedException implements Exception {
  const ContactPickDeniedException();
}

/// One person, as handed back by the OS contact picker.
class PickedContact {
  const PickedContact({required this.name, required this.phones, this.email});

  final String name;

  /// Their numbers, normalised to E.164 where they parse, in address-book
  /// order and deduplicated. May be empty — plenty of contacts are email-only.
  final List<String> phones;

  /// Their first email address, if they have one.
  final String? email;
}

/// Whether the app may read the address book, and if not, whether asking again
/// is even possible.
enum ContactAccess {
  granted,

  /// Not granted, but the OS will still show a prompt.
  denied,

  /// Not granted and the OS will not ask again — only the user, in Settings,
  /// can change this.
  blocked,
}

/// One entry from the device address book, annotated with whether the person
/// is a registered Freecaller user.
class DiscoveredContact {
  const DiscoveredContact({
    required this.deviceId,
    required this.name,
    this.uid,
    this.phone,
    this.avatarUrl = '',
  });

  final String deviceId;
  final String name;

  /// Registered user id, if this person uses the app; null otherwise.
  final String? uid;

  /// The matched E.164 number (for placing the call), if on the app.
  final String? phone;

  /// Their profile picture, if they use the app and have set one. The name
  /// still comes from this phone's address book — only the picture is theirs.
  final String avatarUrl;

  bool get onApp => uid != null;

  /// A callable roster contact (only valid when [onApp]).
  Contact toContact() => Contact(
        uid: uid!,
        displayName: name,
        phone: phone ?? '',
        avatarUrl: avatarUrl,
      );
}

/// Maps a registered user's uid to the name the current user has them saved
/// under in their device address book, so device names win over the
/// server-provisioned display name everywhere the person appears.
class ContactNames {
  const ContactNames(this._byUid);

  final Map<String, String> _byUid;

  static const empty = ContactNames({});

  /// The device-book name for [uid] if we have one, else [fallback].
  String resolve(String uid, String fallback) {
    final name = _byUid[uid];
    return (name != null && name.isNotEmpty) ? name : fallback;
  }

  /// Where the names are kept between launches. AppDelegate.swift reads the
  /// same entry (as `flutter.deviceNames`) — keep the two in step.
  static const _savedKey = 'deviceNames';

  /// Keep these names on the phone, for the ringing screen.
  ///
  /// A call rings before the app is running: on Android from the FCM background
  /// isolate, on iOS from the PushKit handler with no Dart at all. Neither can
  /// read the address book and ask the server who is who in time, and the push
  /// itself only knows what the caller calls themselves.
  Future<void> save() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_savedKey, jsonEncode(_byUid));
  }

  static Future<void> forgetSaved() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_savedKey);
  }

  /// The names from the last [save], or [empty]. Never throws: a ring must not
  /// fail over a name.
  static Future<ContactNames> saved() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload(); // written by another isolate
      final raw = prefs.getString(_savedKey);
      if (raw == null) return empty;
      return ContactNames(Map<String, String>.from(jsonDecode(raw) as Map));
    } catch (e) {
      log('reading saved contact names failed', error: e);
      return empty;
    }
  }
}

/// WhatsApp/Telegram-style discovery: reads the device address book and asks
/// the backend which of those numbers belong to registered users. A local
/// allow-list (the in-app "contact access" sheet) further narrows which of
/// them surface — mirroring the design's granular permission model.
///
/// This is a sighted-family convenience — the blind primary user only answers
/// calls and uses Siri, so it never drives their call flow.
class ContactDiscoveryRepo {
  ContactDiscoveryRepo(this._pb);

  final PocketBase _pb;

  // Persist the set of BLOCKED device ids, so a brand-new contact defaults to
  // allowed (like WhatsApp) without us having to enumerate everyone up front.
  static const _blockedKey = 'contactAccessBlocked';

  /// Bumped whenever the allow-list changes. The access sheet and the Contacts
  /// screen are siblings in an [IndexedStack], so the screen is never rebuilt
  /// (let alone re-run initState) when the sheet closes — without this, a
  /// contact switched off in the sheet stayed on the Contacts list until the
  /// app was restarted, which read as "removing access does nothing".
  final revision = ValueNotifier<int>(0);

  // Whether the user has explicitly agreed to send their address-book numbers
  // to our server for matching. Discovery uploads NOTHING until this is set —
  // required by App Store Guideline 5.1.2 (inform + consent before uploading
  // Contacts). The OS contacts permission alone is not this consent.
  static const _uploadConsentKey = 'contactUploadConsent';

  /// Has the user agreed to upload their contacts' numbers for matching?
  Future<bool> hasUploadConsent() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_uploadConsentKey) ?? false;
  }

  /// Record the user's explicit agreement to upload numbers for matching.
  Future<void> grantUploadConsent() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_uploadConsentKey, true);
  }

  /// Current access, without prompting. iOS "limited" access (partial contact
  /// selection) counts as granted. Uses flutter_contacts' own permission API
  /// (drives CNContactStore directly) rather than permission_handler, whose
  /// request path fails silently on iOS 26 here.
  Future<bool> hasPermission() =>
      fc.FlutterContacts.permissions.has(fc.PermissionType.read);

  /// Invites someone by name, phone and email: provisions their account (or
  /// reuses one that already exists), links the two of you as mutual contacts,
  /// and emails them which address to sign in with.
  ///
  /// Throws [InviteExistsException] when that number or address already
  /// belongs to someone. A person is one account, and quietly linking to the
  /// existing one would mean mailing the invitation to an address the inviter
  /// never typed — which cannot be explained without disclosing it.
  ///
  /// Returns whether the invitation email went out. By then the invite has
  /// already succeeded, so a send failure is reported rather than thrown: the
  /// inviter can pass the address along themselves.
  Future<bool> invite(String name, String phone, String email) async {
    try {
      final result = await _pb.send<Map<String, dynamic>>(
        Config.pbInvitePath,
        method: 'POST',
        body: {'name': name, 'phone': phone, 'email': email},
      );
      return result['emailed'] == true;
    } on ClientException catch (e) {
      if (e.statusCode == 409) throw const InviteExistsException();
      rethrow;
    }
  }

  /// Opens the system contact picker so the inviter can pick someone instead of
  /// typing their number. Returns null if they backed out.
  ///
  /// This is deliberately not the discovery path: no address book is read, no
  /// number is uploaded, so neither the upload consent nor (on iOS) the
  /// contacts permission applies — the picker runs outside the app and hands
  /// back exactly the one person tapped. Android has no such handoff: the
  /// fields come from an ordinary content-resolver read, so READ_CONTACTS is
  /// required and asked for there, and [ContactPickDeniedException] is thrown
  /// if the answer is no.
  Future<PickedContact?> pickContact() async {
    if (Platform.isAndroid && !await hasPermission()) {
      if (await requestAccess() != ContactAccess.granted) {
        throw const ContactPickDeniedException();
      }
    }
    final picked = await fc.FlutterContacts.native.showPicker(properties: {
      fc.ContactProperty.name,
      fc.ContactProperty.phone,
      fc.ContactProperty.email,
    });
    if (picked == null) return null;
    final phones = <String>[];
    for (final p in picked.phones) {
      final number = _pickerNumber(p.number);
      if (number != null && !phones.contains(number)) phones.add(number);
    }
    final emails = picked.emails
        .map((e) => e.address.trim())
        .where((a) => a.isNotEmpty)
        .toList();
    return PickedContact(
      name: picked.displayName?.trim() ?? '',
      phones: phones,
      email: emails.isEmpty ? null : emails.first,
    );
  }

  /// A picked number, as the invite field wants it.
  ///
  /// Address books hold numbers however they were typed — "8 916 …",
  /// "+7 (916) 123-45-67" — and the invite form takes E.164 only. Unparseable
  /// numbers fall back to their bare digits rather than being dropped: the
  /// field is still editable, and a number the inviter can see and fix beats a
  /// pick that silently did nothing.
  String? _pickerNumber(String raw) {
    final e164 = _toE164(raw);
    if (e164 != null) return e164;
    final digits = raw.replaceAll(RegExp(r'\D'), '');
    return digits.isEmpty ? null : '+$digits';
  }

  /// Where contacts access stands, without prompting for anything.
  Future<ContactAccess> accessStatus() async =>
      _access(await fc.FlutterContacts.permissions.check(fc.PermissionType.read));

  /// Asks the OS for contacts access, and does nothing else.
  ///
  /// Deliberately nothing else: this used to open the app's page in Settings
  /// when the OS said it wouldn't ask again, and on iOS a single "Don't Allow"
  /// IS that state — so refusing the prompt bounced the user straight into
  /// Settings, which App Store review (rightly) reads as pushing them to say
  /// yes. A no is taken as a no; [openSystemSettings] exists for when the user
  /// asks for it themselves.
  Future<ContactAccess> requestAccess() async =>
      _access(await fc.FlutterContacts.permissions.request(fc.PermissionType.read));

  /// Opens this app's page in the system Settings. Only ever call this from a
  /// control the user has just tapped for that purpose.
  Future<void> openSystemSettings() =>
      fc.FlutterContacts.permissions.openSettings();

  ContactAccess _access(fc.PermissionStatus status) => switch (status) {
        // iOS "limited" (the user picked specific contacts) is access.
        fc.PermissionStatus.granted || fc.PermissionStatus.limited =>
          ContactAccess.granted,
        fc.PermissionStatus.permanentlyDenied ||
        fc.PermissionStatus.restricted =>
          ContactAccess.blocked,
        _ => ContactAccess.denied,
      };

  /// Reads the device address book and annotates each contact with on-app
  /// status. Returns null if the user hasn't consented to uploading numbers or
  /// contacts permission isn't granted — in either case nothing is read or
  /// sent to the server (Guideline 5.1.2: no upload before consent).
  Future<List<DiscoveredContact>?> loadDeviceContacts() async {
    if (!await hasUploadConsent()) return null;
    if (!await hasPermission()) return null;

    final deviceContacts = await fc.FlutterContacts.getAll(
      properties: {fc.ContactProperty.name, fc.ContactProperty.phone},
    );

    // Flatten to (contact, E.164) and collect every number for one backend call.
    final numbersByContact = <String, List<String>>{};
    final names = <String, String>{};
    final allNumbers = <String>{};
    for (final c in deviceContacts) {
      final id = c.id;
      final name = c.displayName?.trim() ?? '';
      if (id == null || name.isEmpty) continue;
      final nums = <String>[];
      for (final p in c.phones) {
        final e164 = _toE164(p.number);
        if (e164 != null) {
          nums.add(e164);
          allNumbers.add(e164);
        }
      }
      if (nums.isNotEmpty) {
        numbersByContact[id] = nums;
        names[id] = name;
      }
    }
    if (allNumbers.isEmpty) return const [];

    final registered = await _matchRegistered(allNumbers.toList());

    final result = <DiscoveredContact>[
      for (final entry in numbersByContact.entries)
        () {
          final matched = entry.value.firstWhere(
            registered.containsKey,
            orElse: () => '',
          );
          final match = matched.isEmpty ? null : registered[matched];
          return DiscoveredContact(
            deviceId: entry.key,
            name: names[entry.key]!,
            uid: match?.uid,
            phone: matched.isEmpty ? null : matched,
            avatarUrl: match?.avatarUrl ?? '',
          );
        }(),
    ]..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return result;
  }

  /// The registered contacts to show on the Contacts screen: on-app and not
  /// blocked in the access sheet. Null if permission was denied.
  Future<List<DiscoveredContact>?> loadAllowedOnApp() async {
    final all = await loadDeviceContacts();
    if (all == null) return null;
    final blocked = await blockedIds();
    return all
        .where((c) => c.onApp && !blocked.contains(c.deviceId))
        .toList();
  }

  /// uid -> device address-book name, for every matched contact (ignores the
  /// allow-list: even a hidden contact should show their saved name if they
  /// call). Empty if permission isn't granted.
  Future<Map<String, String>> deviceNamesByUid() async {
    final all = await loadDeviceContacts();
    if (all == null) return const {};
    return {
      for (final c in all)
        if (c.onApp) c.uid!: c.name,
    };
  }

  Future<Set<String>> blockedIds() async {
    final prefs = await SharedPreferences.getInstance();
    return (prefs.getStringList(_blockedKey) ?? const []).toSet();
  }

  /// Serialises the read-modify-write below. Toggling is a tap, and the sheet
  /// does not await it: two quick taps would otherwise both read the old list
  /// and the second write would lose the first one's change.
  Future<void> _writes = Future.value();

  Future<void> setAllowed(String deviceId, bool allowed) {
    _writes = _writes.then((_) async {
      final prefs = await SharedPreferences.getInstance();
      final blocked = (prefs.getStringList(_blockedKey) ?? const []).toSet();
      if (allowed) {
        blocked.remove(deviceId);
      } else {
        blocked.add(deviceId);
      }
      await prefs.setStringList(_blockedKey, blocked.toList());
      revision.value++;
    });
    return _writes;
  }

  /// The most numbers sent in one match request.
  ///
  /// The route reads the first 2000 entries of `phones` and ignores the rest
  /// without saying so, so one request for a large address book quietly never
  /// asked about everyone past that point — they just showed as "not on the
  /// app". Kept well under the server's cap rather than equal to it, so the two
  /// numbers can drift a little without the silent truncation coming back.
  static const _matchChunkSize = 1000;

  /// Ask the backend which numbers belong to registered users → {e164: match}.
  ///
  /// Asked in chunks of [_matchChunkSize] and merged. One after another rather
  /// than in parallel: each request makes the server scan the roster, and a
  /// family address book is one or two chunks anyway.
  ///
  /// Throws [ContactMatchException] if any request failed, rather than reporting
  /// an empty — or here, a partial — roster; see that class for why.
  Future<Map<String, _Match>> _matchRegistered(List<String> phones) async {
    final merged = <String, _Match>{};
    for (var i = 0; i < phones.length; i += _matchChunkSize) {
      final end =
          i + _matchChunkSize < phones.length ? i + _matchChunkSize : phones.length;
      merged.addAll(await _matchChunk(phones.sublist(i, end)));
    }
    return merged;
  }

  Future<Map<String, _Match>> _matchChunk(List<String> phones) async {
    try {
      final result = await _pb.send<Map<String, dynamic>>(
        Config.pbMatchContactsPath,
        method: 'POST',
        body: {'phones': phones},
      );
      final matches = (result['matches'] as List)
          .map((m) => Map<String, dynamic>.from(m as Map));
      return {
        for (final m in matches)
          if (m['phone'] is String)
            m['phone'] as String: _Match(
              uid: m['uid'] as String,
              // The route hands back the stored filename; the URL is built the
              // same way as for the roster read.
              avatarUrl: UserRepo.avatarUrl(
                m['uid'] as String,
                m['avatar'] is String ? m['avatar'] as String : '',
              ),
            ),
      };
    } catch (e) {
      log('matchContacts failed', error: e);
      throw ContactMatchException(e);
    }
  }

  /// The signed-in user's own number, which tells [toE164] what country a bare
  /// national number in *their* address book most likely belongs to. Null when
  /// signed out or when the auth record carries no phone.
  String? get _ownPhone {
    try {
      final phone = _pb.authStore.record?.get<String>('phone', '') ?? '';
      return phone.isEmpty ? null : phone;
    } catch (_) {
      return null;
    }
  }

  String? _toE164(String raw) => toE164(raw, ownE164: _ownPhone);
}

/// Parse an address-book number to E.164, or null if it is not a phone number
/// under any reading tried here.
///
/// A leading "+" carries its own country code, so it is parsed as-is. Passing
/// destinationCountry with a "+" number makes phone_numbers_parser IGNORE the
/// "+" and force RU — mangling e.g. +972… into +772… — which silently dropped
/// every non-Russian contact.
///
/// Everything without a "+" used to be read as a Russian national number and
/// nothing else, which dropped — just as silently — the other ways a foreign
/// number gets typed into a phone. In order:
///
///  1. An international dialling prefix instead of "+": `00` (most of the
///     world) or `8 10` (Russia's own). `810` cannot swallow a real Russian
///     number: after the trunk `8` comes an area or mobile code, mobiles are
///     `9xx`, and no area code starts with `10`. The rewrite is only kept if the
///     result is a valid number, so a foreign national number that merely
///     happens to start with those digits (US area code 810) falls through.
///  2. A Russian national number, as before.
///  3. A national number of the country [ownE164] belongs to. Family abroad save
///     each other's numbers the local way, and their own number is the best
///     hint there is for what "local" means on their phone.
@visibleForTesting
String? toE164(String raw, {String? ownE164}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('+')) return _validE164(trimmed);

  final digits = trimmed.replaceAll(RegExp(r'\D'), '');
  for (final prefix in const ['00', '810']) {
    // Seven more digits is shorter than any real country code + number, and
    // long enough that a short national number is left alone.
    if (digits.startsWith(prefix) && digits.length >= prefix.length + 7) {
      final rewritten = _validE164('+${digits.substring(prefix.length)}');
      if (rewritten != null) return rewritten;
    }
  }

  final russian = _validE164(trimmed, region: IsoCode.RU);
  if (russian != null) return russian;

  final home = _regionOf(ownE164);
  if (home == null || home == IsoCode.RU) return null;
  return _validE164(trimmed, region: home);
}

String? _validE164(String number, {IsoCode? region}) {
  try {
    final parsed = region == null
        ? PhoneNumber.parse(number)
        : PhoneNumber.parse(number, destinationCountry: region);
    return parsed.isValid() ? parsed.international : null;
  } catch (_) {
    return null;
  }
}

IsoCode? _regionOf(String? e164) {
  if (e164 == null || !e164.trim().startsWith('+')) return null;
  try {
    // Not checked with isValid(): only the country is wanted, and the parser's
    // idea of which number ranges exist lags the real world — a number people
    // actually sign in with is evidence enough of where it is from.
    return PhoneNumber.parse(e164.trim()).isoCode;
  } catch (_) {
    return null;
  }
}
