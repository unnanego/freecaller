import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/log.dart';

/// Profile pictures kept on the phone between launches.
///
/// The server stores every upload under a new file name (UserRepo.avatarUrl),
/// so an address always means the same picture: once downloaded it is never
/// asked for again, and a new picture is simply a new address.
abstract final class SavedPictures {
  static const _savedKey = 'avatarUrls';

  @visibleForTesting
  static Future<Directory> Function() cacheDirectory = getApplicationCacheDirectory;
  @visibleForTesting
  static http.Client client = http.Client();

  static Future<Directory> _directory() async =>
      Directory('${(await cacheDirectory()).path}/avatars');

  /// Whose picture is where (uid -> address), so that pictures can be shown
  /// before the server has said who has one.
  static Future<Map<String, String>> addresses() async {
    try {
      final raw = (await SharedPreferences.getInstance()).getString(_savedKey);
      return raw == null ? const {} : Map<String, String>.from(jsonDecode(raw) as Map);
    } catch (e) {
      log('reading saved picture addresses failed', error: e);
      return const {};
    }
  }

  static Future<void> saveAddresses(Map<String, String> byUid) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_savedKey, jsonEncode(byUid));
  }

  /// Nothing of one account's people may be left for the next.
  static Future<void> forget() async {
    PaintingBinding.instance.imageCache.clear();
    await (await SharedPreferences.getInstance()).remove(_savedKey);
    final dir = await _directory();
    if (await dir.exists()) await dir.delete(recursive: true);
  }

  /// `…/api/files/users/<uid>/<file>?thumb=300x300` -> (`<uid>_`, whole name).
  static (String, String) _fileName(String url) {
    String safe(String s) => s.replaceAll(RegExp(r'[^A-Za-z0-9.-]'), '-');
    final uri = Uri.parse(url);
    final owner = '${safe(uri.pathSegments[uri.pathSegments.length - 2])}_';
    return (owner, '$owner${safe(uri.query)}_${safe(uri.pathSegments.last)}');
  }

  static Future<ui.Codec> _load(String url, ImageDecoderCallback decode) async {
    Future<ui.Codec> decoded(Uint8List bytes) async =>
        decode(await ui.ImmutableBuffer.fromUint8List(bytes));

    final (owner, name) = _fileName(url);
    File? file;
    try {
      file = File('${(await _directory()).path}/$name');
      if (await file.exists()) return await decoded(await file.readAsBytes());
    } catch (e) {
      log('saved picture unreadable, downloading it again', error: e);
    }

    final response =
        await client.get(Uri.parse(url)).timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw HttpException('picture: ${response.statusCode}');
    }
    final codec = await decoded(response.bodyBytes); // only real pictures are kept
    if (file != null) await _keep(file, owner, response.bodyBytes);
    return codec;
  }

  /// Best effort: a picture that cannot be stored is still shown.
  static Future<void> _keep(File file, String owner, Uint8List bytes) async {
    try {
      await file.parent.create(recursive: true);
      // Renamed into place, so that a half-written file is never read.
      final part = File('${file.path}.part');
      await part.writeAsBytes(bytes);
      await part.rename(file.path);
      // The same person's earlier pictures.
      await for (final old in file.parent.list()) {
        final name = old.uri.pathSegments.last;
        if (name.startsWith(owner) && old.path != file.path) await old.delete();
      }
    } catch (e) {
      log('keeping a picture failed', error: e);
    }
  }
}

/// A profile picture by address: from the phone if it is there, otherwise
/// downloaded once and kept ([SavedPictures]).
class SavedPicture extends ImageProvider<SavedPicture> {
  const SavedPicture(this.url);

  final String url;

  @override
  Future<SavedPicture> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(SavedPicture key, ImageDecoderCallback decode) {
    final codec = SavedPictures._load(url, decode);
    // Do not remember a failure: the next time it is needed, try again.
    codec.then((_) {}, onError: (Object _) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(key));
    });
    return MultiFrameImageStreamCompleter(codec: codec, scale: 1, debugLabel: url);
  }

  /// Have it decoded and in memory before anything needs to draw it.
  void warm() {
    final stream = resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (image, _) {
        image.dispose();
        stream.removeListener(listener);
      },
      onError: (_, _) => stream.removeListener(listener),
    );
    stream.addListener(listener);
  }

  @override
  bool operator ==(Object other) => other is SavedPicture && other.url == url;

  @override
  int get hashCode => url.hashCode;
}
