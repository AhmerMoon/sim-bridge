Future<String?> readLocalHistory(String account) async => null;
Future<void> writeLocalHistory(String account, String value) async {}
Future<void> deleteLocalHistory(String account) async {}

Future<String> readPendingLocalEvents() async => '[]';
Future<void> clearPendingLocalEvents(String entries) async {}
