import 'dart:convert';
import 'dart:io';

import 'package:flutter/painting.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:freecaller/data/saved_pictures.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

final png = base64Decode(
    'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNk+M9QDwADhgGAWjR9awAAAABJRU5ErkJggg==');
String url(String uid, String file) => 'https://x.test/api/files/users/$uid/$file?thumb=300x300';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory dir;
  late List<String> asked;
  http.Response Function() reply = () => http.Response.bytes(png, 200);

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    dir = await Directory.systemTemp.createTemp('avatars');
    asked = [];
    reply = () => http.Response.bytes(png, 200);
    SavedPictures.cacheDirectory = () async => dir;
    SavedPictures.client = MockClient((r) async {
      asked.add(r.url.pathSegments.last);
      return reply();
    });
  });
  tearDown(() => dir.delete(recursive: true));

  /// Show it as after a fresh start of the app: nothing left in memory.
  Future<bool> show(String address) async {
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    var ok = false, done = false;
    SavedPicture(address).resolve(ImageConfiguration.empty).addListener(ImageStreamListener(
        (_, _) => ok = done = true,
        onError: (_, _) => done = true));
    for (var i = 0; i < 200 && !done; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await Future<void>.delayed(const Duration(milliseconds: 30));
    return ok;
  }

  List<String> files() => [
        for (final f in Directory('${dir.path}/avatars').listSync()) f.uri.pathSegments.last,
      ];

  test('downloaded once, then from the phone, even offline', () async {
    expect(await show(url('u1', 'a.png')), isTrue);
    reply = () => throw const SocketException('offline');
    expect(await show(url('u1', 'a.png')), isTrue);
    expect(asked, ['a.png']);
  });

  test('a new picture is downloaded and replaces only that person\'s old one', () async {
    await show(url('u1', 'a.png'));
    await show(url('u10', 'b.png'));
    expect(await show(url('u1', 'c.png')), isTrue);
    expect(asked, ['a.png', 'b.png', 'c.png']);
    expect(files().length, 2);
    expect(files().where((f) => f.endsWith('a.png')), isEmpty);
  });

  test('a failed download is not kept and is tried again', () async {
    reply = () => http.Response('no', 500);
    expect(await show(url('u1', 'a.png')), isFalse);
    reply = () => http.Response('<html>not a picture</html>', 200);
    expect(await show(url('u1', 'a.png')), isFalse);
    reply = () => http.Response.bytes(png, 200);
    expect(await show(url('u1', 'a.png')), isTrue);
    expect(asked.length, 3);
  });

  test('a damaged file is downloaded again', () async {
    await show(url('u1', 'a.png'));
    File('${dir.path}/avatars/${files().single}').writeAsStringSync('junk');
    expect(await show(url('u1', 'a.png')), isTrue);
    expect(asked.length, 2);
  });

  test('signing out leaves nothing behind', () async {
    await show(url('u1', 'a.png'));
    await SavedPictures.saveAddresses({'u1': url('u1', 'a.png')});
    expect(await SavedPictures.addresses(), {'u1': url('u1', 'a.png')});
    await SavedPictures.forget();
    expect(await SavedPictures.addresses(), isEmpty);
    expect(Directory('${dir.path}/avatars').existsSync(), isFalse);
  });
}
