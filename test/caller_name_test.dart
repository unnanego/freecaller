import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/data/contact_discovery.dart';
import 'package:freecaller/services/call_ui/call_ui.dart';
import 'package:freecaller/services/call_ui/call_ui_callkit.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The name the native ringing screen is given for a call from [uid].
Future<String?> ringName(String uid) async {
  String? shown;
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('flutter_callkit_incoming'), (call) async {
    if (call.method == 'showCallkitIncoming') {
      shown = (call.arguments as Map)['nameCaller'] as String?;
    }
    return null;
  });
  await CallKitCallUi().showIncoming(CallDisplay(
    callId: '7c61c3d1-9ba9-4445-85dc-7b46f366dc66',
    peerUid: uid,
    peerName: 'Паша',
    peerPhone: '+79150000001',
    isVideo: false,
  ));
  return shown;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('a call rings under the name saved in the address book', () async {
    await const ContactNames({'u1': 'Pavel Abdurakhimov'}).save();
    expect(await ringName('u1'), 'Pavel Abdurakhimov');
  });

  test('a caller who is not saved rings under their own name', () async {
    await const ContactNames({'u1': 'Pavel Abdurakhimov'}).save();
    expect(await ringName('u2'), 'Паша');
  });

  test('forgotten names (sign-out) are not used', () async {
    await const ContactNames({'u1': 'Pavel Abdurakhimov'}).save();
    await ContactNames.forgetSaved();
    expect(await ringName('u1'), 'Паша');
  });

  test('unreadable saved names never stop a ring', () async {
    SharedPreferences.setMockInitialValues({'deviceNames': 'not json'});
    expect(await ringName('u1'), 'Паша');
  });
}
