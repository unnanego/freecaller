import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/data/contact_discovery.dart';
import 'package:freecaller/data/models.dart';
import 'package:freecaller/l10n/app_localizations.dart';
import 'package:freecaller/services/intents/intents.dart';

void main() {
  final loc = lookupAppLocalizations(const Locale('ru'));
  RecentCallEntry entry(CallState state, {required bool outgoing}) => RecentCallEntry.of(
        CallDoc(
          callId: 'c',
          callerId: outgoing ? 'me' : 'peer',
          calleeId: outgoing ? 'peer' : 'me',
          callerName: 'Peer',
          callerPhone: '',
          isVideo: false,
          state: state,
          createdAt: null,
        ),
        myUid: 'me',
        names: ContactNames.empty,
        loc: loc,
      );

  test('incoming: missed if time ran out or the caller gave up', () {
    for (final state in CallState.values) {
      final missed = state == CallState.missed || state == CallState.cancelled;
      final e = entry(state, outgoing: false);
      expect(e.missed, missed, reason: '$state');
      expect(e.detail, missed ? loc.dirMissed : loc.dirIncoming, reason: '$state');
    }
  });

  test('outgoing: never missed; "no answer" only when time ran out', () {
    for (final state in CallState.values) {
      final e = entry(state, outgoing: true);
      expect(e.missed, isFalse, reason: '$state');
      expect(e.detail, state == CallState.missed ? loc.dirNoAnswer : loc.dirOutgoing,
          reason: '$state');
    }
  });
}
