import 'dart:js_interop';

@JS('readSimBridgeHistory')
external JSPromise<JSString?> _read(JSString key);
@JS('writeSimBridgeHistory')
external JSPromise<JSAny?> _write(JSString key, JSString value);
@JS('deleteSimBridgeHistory')
external JSPromise<JSAny?> _delete(JSString key);
Future<String?> readLocalHistory(String account) async =>
    (await _read(account.toJS).toDart)?.toDart;
Future<void> writeLocalHistory(String account, String value) async {
  await _write(account.toJS, value.toJS).toDart;
}

Future<void> deleteLocalHistory(String account) async {
  await _delete(account.toJS).toDart;
}

@JS('readSimBridgeEvents')
external JSPromise<JSString> _events();
@JS('clearSimBridgeEvents')
external JSPromise<JSAny?> _clearEvents(JSString entries);
Future<String> readPendingLocalEvents() async =>
    (await _events().toDart).toDart;
Future<void> clearPendingLocalEvents(String entries) async {
  await _clearEvents(entries.toJS).toDart;
}
