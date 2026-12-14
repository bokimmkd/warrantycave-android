import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:warranty_cave/data/firebase_services.dart';

void main() {
  test(
    'retained receipt and newly appended receipt keep separate paths',
    () async {
      final dir = await Directory.systemTemp.createTemp('wcPhotos-');
      addTearDown(() => dir.delete(recursive: true));
      final uploaded = <String>[];
      final storage = CloudPhotoStorage(
        MockClient((request) async {
          uploaded.add(request.url.queryParameters['name']!);
          return http.Response('{"downloadTokens":"demo"}', 200);
        }),
        'test.invalid',
        ({String? contentType}) async => {},
      );
      final local = <String>[];
      for (final label in ['A', 'B', 'C']) {
        final f = await File('${dir.path}/$label.jpg').writeAsString(label);
        local.add(f.path);
      }
      final before = await storage.syncPhotos(
        'demo',
        'item',
        'receipts',
        local.take(2).toList(),
      );
      expect(before.map(storage.storagePath).toSet().length, 2);
      final after = await storage.syncPhotos('demo', 'item', 'receipts', [
        before.last,
        local.last,
      ]);
      final keys = after.map(storage.storagePath).toList();
      expect(
        keys.toSet().length,
        2,
        reason: 'Keys $keys, upload requests $uploaded',
      );
    },
  );
  test(
    'deleting a photo targets its original object name after one URI decode',
    () async {
      const path = 'users/demo/items/item/receipts/1.jpg';
      late Uri deletion;
      final storage = CloudPhotoStorage(
        MockClient((request) async {
          deletion = request.url;
          return http.Response('', 200);
        }),
        'test.invalid',
        ({String? contentType}) async => {},
      );
      await storage.deleteObject(path);
      expect(deletion.pathSegments.last, path, reason: deletion.path);
    },
  );
}
