import 'dart:js_interop';

@JS('blockSimBridgeRootSwipe')
external void _blockRootSwipe(JSBoolean blocked);

void blockRootSwipe(bool blocked) => _blockRootSwipe(blocked.toJS);

@JS('setSimBridgeSwipeBack')
external void _setSwipeBack(JSFunction? callback);

void setConversationSwipeBack(void Function()? callback) =>
    _setSwipeBack(callback?.toJS);

@JS('setSimBridgeForegroundPush')
external void _setForegroundPush(JSFunction? callback);

void setForegroundPushHandler(void Function(String)? callback) {
  _setForegroundPush(
    callback == null ? null : ((JSString value) => callback(value.toDart)).toJS,
  );
}

@JS('prepareSimBridgePush')
external void prepareWebPush();

@JS('subscribeSimBridgePush')
external JSPromise<JSString> _subscribe(JSString key);

@JS('setSimBridgeBadge')
external JSPromise<JSAny?> _setBadge(JSNumber count);

Future<void> setWebBadge(int count) async {
  await _setBadge(count.toJS).toDart;
}

Future<String> subscribeToWebPush(String key) async {
  try {
    return (await _subscribe(key.toJS).toDart).toDart;
  } catch (error) {
    throw FormatException(error.toString());
  }
}

@JS('startSimBridgeLive')
external JSPromise<JSAny?> _startLive(JSString config, JSFunction callback);
Future<void> startLiveSync(String config, void Function(String) onData) async {
  await _startLive(
    config.toJS,
    ((JSString value) => onData(value.toDart)).toJS,
  ).toDart;
}

@JS('stopSimBridgeLive')
external void stopLiveSync();

@JS('isSimBridgeOnline')
external JSBoolean _online();
bool isNetworkOnline() => _online().toDart;
