void prepareWebPush() {}
void blockRootSwipe(bool blocked) {}
void setConversationSwipeBack(void Function()? callback) {}
void setForegroundPushHandler(void Function(String)? callback) {}

Future<void> setWebBadge(int count) async {}

Future<String> subscribeToWebPush(String key) =>
    throw UnsupportedError('Web Push requires the iPhone PWA.');

Future<void> startLiveSync(String config, void Function(String) onData) async {}
void stopLiveSync() {}

bool isNetworkOnline() => true;
