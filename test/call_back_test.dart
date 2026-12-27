import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/data/models.dart';
import 'package:freecaller/services/intents/intents.dart';

void main() {
  const mom = Contact(uid: 'mom', displayName: 'Мама', phone: '+7 999 123-45-67');
  CallDoc call({required bool video, String from = 'mom', String phone = '+79991234567'}) =>
      CallDoc(
        callId: 'c',
        callerId: from,
        calleeId: 'me',
        callerName: 'Кто-то',
        callerPhone: phone,
        isVideo: video,
        state: CallState.missed,
        createdAt: null,
      );

  test('a number from the Phone app finds the contact, however it is written', () {
    final r = const OutgoingCallRequest(handle: '79991234567', video: false)
        .resolve([mom], const []);
    expect(r?.contact, mom);
  });

  test('a caller without a number is found by uid', () {
    final r = const OutgoingCallRequest(handle: 'mom', video: false).resolve(
        const [Contact(uid: 'mom', displayName: 'Мама', phone: '')], const []);
    expect(r?.contact.uid, 'mom');
  });

  test('a caller who is not a contact is found in the history', () {
    final r = const OutgoingCallRequest(handle: '+100', video: false)
        .resolve([mom], [call(video: false, from: 'x', phone: '+100')]);
    expect(r?.contact.uid, 'x');
  });

  test('a stranger in the car\'s list of calls can be called, whoever called whom', () {
    const request = OutgoingCallRequest(contactUid: 'x', video: false);
    expect(request.resolve([mom], [call(video: false, from: 'x')])?.contact.uid, 'x');
    expect(
        const OutgoingCallRequest(contactUid: 'me', video: false)
            .resolve([mom], [call(video: false)])?.contact.uid,
        'me');
  });

  test('calling back a voice call never asks for video', () {
    const request = OutgoingCallRequest(handle: '+79991234567', video: true);
    expect(request.resolve([mom], [call(video: false)])?.video, false);
    expect(request.resolve([mom], const [])?.video, false);
    expect(request.resolve([mom], [call(video: true)])?.video, true);
  });

  test('the video button of the iPhone\'s call screen', () {
    bool pressed(OutgoingCallRequest r, {String phone = '+79991234567'}) =>
        r.isVideoButtonFor(uid: 'mom', phone: phone);
    expect(pressed(const OutgoingCallRequest(handle: '+7 999 1234567', video: true)), isTrue);
    expect(pressed(const OutgoingCallRequest(handle: 'mom', video: true), phone: ''), isTrue);
    // Not for a voice call, somebody else, or when only iOS thinks it is video.
    expect(pressed(const OutgoingCallRequest(handle: 'mom', video: false)), isFalse);
    expect(pressed(const OutgoingCallRequest(handle: '+100', video: true)), isFalse);
    expect(pressed(const OutgoingCallRequest(handle: 'mom', video: true, sure: false)), isFalse);
    expect(pressed(const OutgoingCallRequest(contactUid: 'dad', video: true)), isFalse);
  });

  test('Siri video calls stay video; strangers resolve to nobody', () {
    expect(
        const OutgoingCallRequest(contactUid: 'mom', video: true).resolve([mom], const [])?.video,
        true);
    expect(const OutgoingCallRequest(handle: '+1', video: false).resolve([mom], const []), null);
    expect(const OutgoingCallRequest(contactUid: 'z', video: false).resolve([mom], const []), null);
  });
}
