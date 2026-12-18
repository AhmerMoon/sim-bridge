import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'local_store_stub.dart'
    if (dart.library.js_interop) 'local_store_web.dart';

class BridgeCache {
  static const _storage = FlutterSecureStorage();
  String _key(String account) =>
      'sim_bridge_history_v1:${account.trim().toLowerCase()}';
  Future<Map<String, dynamic>?> read(String account) async {
    final raw = kIsWeb
        ? await readLocalHistory(_key(account))
        : await _storage.read(key: _key(account));
    if (raw == null) return null;
    final result = jsonDecode(raw) as Map<String, dynamic>;
    return result['version'] == 1 ? result : null;
  }

  Future<void> write(String account, Map<String, dynamic> value) async {
    final raw = jsonEncode(value);
    if (kIsWeb) {
      await writeLocalHistory(_key(account), raw);
    } else {
      await _storage.write(key: _key(account), value: raw);
    }
  }

  Future<void> clear(String account) async {
    if (kIsWeb) {
      await deleteLocalHistory(_key(account));
    } else {
      await _storage.delete(key: _key(account));
    }
  }

  Future<List<Map<String, dynamic>>> pendingEvents() async =>
      (jsonDecode(await readPendingLocalEvents()) as List)
          .cast<Map<String, dynamic>>();
  Future<void> acknowledgeEvents(List<Map<String, dynamic>> entries) =>
      clearPendingLocalEvents(jsonEncode(entries));
}
