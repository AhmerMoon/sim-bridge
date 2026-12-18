import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'firebase_session.dart';
import 'bridge_cache.dart';

import 'push_stub.dart' if (dart.library.js_interop) 'push_web.dart';
import 'call_history.dart';
import 'auth_form.dart';
import 'sms_inbox.dart';

void main() {
  LicenseRegistry.addLicense(() async* {
    final license = await rootBundle.loadString('assets/fonts/OFL-DMSans.txt');
    yield LicenseEntryWithLineBreaks(['DM Sans'], license);
  });
  runApp(const SimBridgeApp());
}

class SimBridgeApp extends StatelessWidget {
  const SimBridgeApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Sim Bridge',
      theme: _bridgeTheme(Brightness.light),
      darkTheme: _bridgeTheme(Brightness.dark),
      themeMode: ThemeMode.dark,
      home: const BridgeScreen(),
    );
  }
}

ThemeData _bridgeTheme(Brightness brightness) {
  final light = brightness == Brightness.light;
  final colors =
      ColorScheme.fromSeed(
        seedColor: const Color(0xFF829BFF),
        brightness: brightness,
      ).copyWith(
        surface: light ? const Color(0xFFF9FAFF) : const Color(0xFF171C27),
        onSurface: light ? const Color(0xFF182F31) : const Color(0xFFF2F3FA),
        outlineVariant: light
            ? const Color(0xFFDCE6DF)
            : const Color(0xFF2A3040),
      );
  return ThemeData(
    colorScheme: colors,
    fontFamily: 'DM Sans',
    scaffoldBackgroundColor: light
        ? const Color(0xFFF4F7F2)
        : const Color(0xFF0D1119),
    appBarTheme: AppBarTheme(
      backgroundColor: light
          ? const Color(0xFFF4F7F2)
          : const Color(0xFF0D1119),
      foregroundColor: colors.onSurface,
      centerTitle: false,
      scrolledUnderElevation: 0,
    ),
    navigationBarTheme: NavigationBarThemeData(
      backgroundColor: colors.surface,
      indicatorColor: colors.primaryContainer,
      elevation: 0,
      labelTextStyle: const WidgetStatePropertyAll(
        TextStyle(
          fontWeight: FontWeight.w700,
          fontSize: 12,
          letterSpacing: 0.3,
        ),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: colors.surface,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(14),
        borderSide: BorderSide(color: colors.outlineVariant),
      ),
    ),
  );
}

class BridgeScreen extends StatefulWidget {
  const BridgeScreen({super.key});

  @override
  State<BridgeScreen> createState() => _BridgeScreenState();
}

class _BridgeScreenState extends State<BridgeScreen>
    with WidgetsBindingObserver {
  static const _deploymentUrl = String.fromEnvironment('BRIDGE_URL');
  static const _sms = MethodChannel('sim_bridge/sms');
  static const _inboxPageSize = 50;

  late Uri _endpoint;
  String _vapidPublicKey = '';
  static const _apiKey = 'AIzaSyA6zw1_Cwu6XZYwt_U8ZuuIepcdQNoklYI';
  FirebaseSession? _auth;
  final _cache = BridgeCache();
  bool _historyComplete = false;
  bool _savedLocally = false;
  bool _offlineShellReady = false;
  String? _syncSince;
  String? _lastCacheJson;
  String? _cacheEmail;
  Future<void> _cacheWrite = Future.value();
  Future<void>? _syncing;
  final Map<String, Map<String, dynamic>> _pendingReads = {};

  Future<void> _persistHistory() {
    final email = _auth?.email;
    if (email == null || !(_auth?.signedIn ?? false)) return Future.value();
    final value = <String, dynamic>{
      'version': 1,
      'complete': _historyComplete,
      'since': _syncSince,
      'sms': _messages.map((row) => row.toRow()).toList(),
      'calls': _calls.map((row) => row.toRow()).toList(),
      'reads': _pendingReads.values.toList(),
      'sims': _sendingSims
          .map((sim) => {'id': sim.id, 'label': sim.label})
          .toList(),
      'defaultSim': _defaultSendingSim,
      'vapidPublicKey': _vapidPublicKey,
    };
    final raw = jsonEncode(value);
    if (raw == _lastCacheJson) return _cacheWrite;
    _lastCacheJson = raw;
    _cacheWrite = _cacheWrite.catchError((_) {}).then((_) async {
      if (_auth?.email != email) return;
      try {
        await _cache.write(email, value);
        if (mounted && !_savedLocally) setState(() => _savedLocally = true);
      } catch (_) {
        _lastCacheJson = null;
      }
    });
    return _cacheWrite;
  }

  Future<void> _restoreHistory() async {
    final email = _auth?.email;
    if (email == null || _cacheEmail == email) return;
    _cacheEmail = email;
    try {
      final saved = await _cache.read(email);
      if (saved != null) {
        _messages = (saved['sms'] as List? ?? [])
            .map((row) => SmsMessage.fromRow(Map<String, dynamic>.from(row)))
            .toList();
        _calls = (saved['calls'] as List? ?? [])
            .map((row) => BridgeCall.fromRow(Map<String, dynamic>.from(row)))
            .toList();
        _historyComplete = saved['complete'] == true;
        _syncSince = saved['since'] as String?;
        for (final row in saved['reads'] as List? ?? []) {
          final entry = Map<String, dynamic>.from(row);
          _pendingReads["${entry['table']}:${entry['id']}"] = entry;
        }
        _sendingSims = (saved['sims'] as List? ?? [])
            .map(
              (row) => SmsSendingSim(
                id: row['id'] as int,
                label: row['label'] as String,
              ),
            )
            .toList();
        _sendingChoices.value = _sendingSims;
        _defaultSendingSim = saved['defaultSim'] as int?;
        _vapidPublicKey = saved['vapidPublicKey'] as String? ?? '';
        _savedLocally = true;
        _messagesLoaded = true;
        _callsLoaded = true;
        _localCounts();
      }
      await _consumePendingEvents();
    } catch (_) {
      /* An unavailable/corrupt cache must not prevent signing in. */
    }
    if (mounted) setState(() => _busy = false);
  }

  Future<void> _consumePendingEvents() async {
    if (!(_auth?.signedIn ?? false)) return;
    try {
      final events = (await _cache.pendingEvents())
          .where(
            (entry) => entry['ownerId'] == _auth?.uid && _auth?.uid != null,
          )
          .toList();
      for (final event in events) {
        final row = Map<String, dynamic>.from(event['row']);
        if (event['kind'] == 'sms') {
          _cacheMessages([SmsMessage.fromRow(row)]);
        } else {
          _cacheCalls([BridgeCall.fromRow(row)]);
        }
      }
      if (events.isNotEmpty) {
        await _persistHistory();
        await _cache.acknowledgeEvents(events);
      }
    } catch (_) {
      // The next reconnect can retrieve the same durable cloud rows.
    }
  }

  void _localCounts() {
    _unreadCount = 0;
    _unreadCalls = 0;
    _unreadBySender = {};
    for (final row in _messages.where((row) => row.unread)) {
      _unreadCount++;
      final key = smsSenderKey(row.sender);
      _unreadBySender[key] = (_unreadBySender[key] ?? 0) + 1;
    }
    _unreadCalls = _calls.where((row) => row.unread).length;
  }

  void _cacheCalls(List<BridgeCall> rows) {
    if (!mounted) return;
    final byId = {for (final call in _calls) call.id: call};
    for (final call in rows) {
      byId[call.id] = preferCallUpdate(byId[call.id], call);
    }
    setState(
      () =>
          _calls = byId.values.toList()
            ..sort((a, b) => b.started.compareTo(a.started)),
    );
    _localCounts();
    if (kIsWeb) unawaited(setWebBadge(_unreadCount + _unreadCalls));
    unawaited(_persistHistory());
  }

  Future<void> _flushReads() async {
    if (!isNetworkOnline() || _pendingReads.isEmpty) return;
    for (final entry in _pendingReads.values.toList()) {
      await _post({
        'action': 'read',
        'table': entry['table'],
        'ids': [entry['id']],
        if (entry['status'] != null) 'status': entry['status'],
      });
      final key = "${entry['table']}:${entry['id']}";
      if (_pendingReads[key]?['status'] == entry['status']) {
        _pendingReads.remove(key);
      }
    }
    unawaited(_persistHistory());
  }

  Future<void> _syncHistory() async {
    if (!(_auth?.signedIn ?? false) || !isNetworkOnline()) return;
    if (_syncing != null) return _syncing!;
    final task = _performSync();
    _syncing = task;
    try {
      await task;
    } finally {
      _syncing = null;
    }
  }

  Future<void> _performSync() async {
    await _restoreHistory();
    try {
      await _flushReads();
    } catch (_) {
      // Keep offline read acknowledgements queued without blocking new history.
    }
    final since = _historyComplete ? _syncSince : null;
    final starts = <String>[];
    Future<void> pull(String table) async {
      Map<String, dynamic>? cursor;
      while (mounted && (_auth?.signedIn ?? false)) {
        final result = await _post({
          'action': 'sync',
          'table': table,
          'since': since,
          'cursor': cursor,
        });
        final rows = (result['rows'] as List).cast<Map<String, dynamic>>();
        if (result['serverTime'] is String) {
          starts.add(result['serverTime'] as String);
        }
        if (table == 'sms_events') {
          _cacheMessages(rows.map(SmsMessage.fromRow).toList());
          _messagesLoaded = true;
        } else {
          _cacheCalls(rows.map(BridgeCall.fromRow).toList());
          _callsLoaded = true;
        }
        if (result['more'] != true) break;
        cursor = Map<String, dynamic>.from(result['cursor'] as Map);
      }
    }

    await Future.wait([
      pull('sms_events'),
      pull('call_events'),
      _loadSendingSims(),
    ]);
    if (!mounted) return;
    starts.sort();
    if (starts.isNotEmpty) _syncSince = starts.first;
    _historyComplete = true;
    _hasMoreMessages = false;
    _hasMoreCalls = false;
    _localCounts();
    await _persistHistory();
    setState(() => _status = '');
    _openNotificationMessage();
    _openPendingCall();
    unawaited(
      _silently('notification-recovery', () async {
        await _post({'action': 'retryNotifications'});
      }),
    );
    unawaited(_startLive());
  }

  bool _liveStarted = false;
  bool _liveConnected = false;
  Timer? _liveRetry;

  Future<void> _startLive() async {
    if (!kIsWeb ||
        !isNetworkOnline() ||
        _liveStarted ||
        !(_auth?.signedIn ?? false)) {
      return;
    }
    _liveStarted = true;
    try {
      final config = await _post({'action': 'liveSession'});
      config['since'] = _syncSince ?? DateTime.now().toUtc().toIso8601String();
      if (!mounted || !(_auth?.signedIn ?? false)) {
        _liveStarted = false;
        return;
      }
      await startLiveSync(jsonEncode(config), _receiveLiveData);
    } catch (_) {
      _retryLive();
    }
  }

  void _retryLive() {
    _liveStarted = false;
    _liveConnected = false;
    _liveRetry?.cancel();
    if (mounted && isNetworkOnline() && (_auth?.signedIn ?? false)) {
      _liveRetry = Timer(
        const Duration(seconds: 15),
        () => unawaited(_startLive()),
      );
    }
  }

  void _receiveLiveData(String raw) {
    if (!mounted || !(_auth?.signedIn ?? false)) return;
    try {
      final event = jsonDecode(raw) as Map<String, dynamic>;
      if (event['type'] == 'live-status') {
        if (event['connected'] == true) {
          _liveRetry?.cancel();
          setState(() => _liveConnected = true);
        } else if (event['retry'] == false) {
          setState(() => _liveConnected = false);
        } else {
          _retryLive();
        }
        return;
      }
      final rows = (event['rows'] as List).cast<Map<String, dynamic>>();
      if (event['table'] == 'sms_events') {
        _cacheMessages(rows.map(SmsMessage.fromRow).toList());
        _messagesLoaded = true;
      } else if (event['table'] == 'call_events') {
        _cacheCalls(rows.map(BridgeCall.fromRow).toList());
        _callsLoaded = true;
      }
      unawaited(_silently('live-badge', _updateBadge));
    } catch (_) {
      _retryLive();
    }
  }

  bool _busy = false;
  bool _messagesLoaded = false;
  bool _callsLoaded = false;
  final Map<String?, Map<int, List<SmsMessage>>> _threadPages = {};
  final ValueNotifier<int> _messageChanges = ValueNotifier(0);
  final ValueNotifier<List<SmsMessage>> _liveMessages = ValueNotifier([]);
  bool _conversationOpen = false;
  String? _activeConversationSender;
  int _conversationToken = 0;
  Map<String, dynamic>? _pendingPushOpen;
  final Map<String, Future<void>> _backgroundTasks = {};

  Future<void> _silently(String key, Future<void> Function() action) {
    return _backgroundTasks.putIfAbsent(key, () async {
      try {
        await action();
      } catch (_) {
        if (mounted) {
          setState(
            () => _status =
                'Sync unavailable. Your loaded messages are still available.',
          );
        }
      } finally {
        _backgroundTasks.remove(key);
        if (mounted) setState(() {});
      }
    });
  }

  Future<void> _ensureTabLoaded() => _silently('tab:$_tab', () async {
    if (_tab == 1) {
      if (!_callsLoaded) await _refreshCalls();
    } else {
      if (!_messagesLoaded) await _refreshMessages();
    }
  });

  void _cacheMessages(List<SmsMessage> rows) {
    if (!mounted) return;
    final byId = {for (final row in _messages) row.id: row};
    for (final row in rows) {
      byId[row.id] = preferSmsUpdate(byId[row.id], row);
    }
    _messages = byId.values.toList()
      ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
    for (final pages in _threadPages.values) {
      for (final offset in pages.keys.toList()) {
        pages[offset] = pages[offset]!
            .map((row) => byId[row.id] ?? row)
            .toList();
      }
    }
    for (final row in rows) {
      final first = _threadPages[smsSenderKey(row.sender)]?[0];
      if (first != null &&
          !first.any((item) => item.id == row.id) &&
          (first.isEmpty || !row.receivedAt.isBefore(first.last.receivedAt))) {
        first.insert(0, row);
        first.sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
        if (first.length > _inboxPageSize) first.removeLast();
        _threadPages[smsSenderKey(row.sender)]?.removeWhere(
          (offset, _) => offset != 0,
        );
      }
    }
    _liveMessages.value = rows.map((row) => byId[row.id]!).toList();
    _localCounts();
    if (kIsWeb) unawaited(setWebBadge(_unreadCount + _unreadCalls));
    unawaited(_persistHistory());
    if (mounted) setState(() {});
  }

  bool _smsAvailable = false;
  bool _smsEnabled = false;
  bool _callsEnabled = false;
  bool _remoteSending = false;
  bool _remoteRegistered = false;
  Map<String?, int> _unreadBySender = {};
  List<Map<String, dynamic>> _sims = [];
  List<SmsSendingSim> _sendingSims = [];
  final ValueNotifier<List<SmsSendingSim>> _sendingChoices = ValueNotifier([]);
  int? _defaultSendingSim;
  final Map<String?, int> _preferredSendingSims = {};
  bool _allSmsSims = false;
  int? _selectedSim;
  String? _selectedCallAccount;
  List<Map<String, dynamic>> _callAccounts = [];
  bool _contactsEnabled = false;
  bool _settingsOpen = false;
  bool _hasMoreMessages = false;
  bool _hasMoreCalls = false;
  int _tab = 0;
  int _messageOffset = 0;
  int _unreadCount = 0;
  int _unreadCalls = 0;
  int _callOffset = 0;
  String? _pendingSmsId;
  String? _pendingCallId;
  List<SmsMessage> _messages = [];
  List<BridgeCall> _calls = [];
  Map<String, dynamic>? _foregroundAlert;
  Timer? _alertTimer;
  String _syncSummary = 'No successful sync recorded yet';
  String _status = '';

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  @override
  void initState() {
    super.initState();
    if (kIsWeb) {
      final params = Uri.base.queryParameters;
      final validId = RegExp(r'^[0-9a-f-]{36}$');
      if (validId.hasMatch(params['sms'] ?? '')) {
        _pendingSmsId = params['sms'];
      }
      if (validId.hasMatch(params['call'] ?? '')) {
        _pendingCallId = params['call'];
        _tab = 1;
      }
    }
    WidgetsBinding.instance.addObserver(this);
    if (kIsWeb) setForegroundPushHandler(_receiveForegroundPush);
    _run(_connect);
  }

  void _receiveForegroundPush(String raw) {
    if (!mounted) return;
    try {
      final alert = jsonDecode(raw) as Map<String, dynamic>;
      if (alert['type'] == 'offline-ready') {
        setState(() => _offlineShellReady = true);
        return;
      }
      if (alert['type'] == 'connection') {
        if (alert['online'] == true) {
          unawaited(_startLive());
          unawaited(_silently('reconnect', _syncHistory));
        }
        if (mounted) setState(() {});
        return;
      }
      if (alert['kind'] != 'sms' && alert['kind'] != 'call') return;
      if (!(_auth?.signedIn ?? false)) {
        if (alert['open'] == true) _pendingPushOpen = alert;
        return;
      }
      if (alert['open'] == true) {
        _alertTimer?.cancel();
        ScaffoldMessenger.of(context).hideCurrentMaterialBanner();
        _foregroundAlert = null;
        final row = alert['row'];
        if (alert['kind'] == 'sms' && row is Map && row['id'] == alert['id']) {
          final message = SmsMessage.fromRow(Map<String, dynamic>.from(row));
          _cacheMessages([message]);
          if (_conversationOpen &&
              _activeConversationSender == smsSenderKey(message.sender)) {
            return;
          }
          Navigator.of(context).popUntil((route) => route.isFirst);
          setState(() {
            _tab = 0;
            _settingsOpen = false;
          });
          unawaited(_openConversation(message));
        } else {
          _foregroundAlert = alert;
          unawaited(_openForegroundAlert());
        }
        return;
      }
      setState(() => _foregroundAlert = alert);
      final messenger = ScaffoldMessenger.of(context);
      messenger.hideCurrentMaterialBanner();
      messenger.showMaterialBanner(
        MaterialBanner(
          backgroundColor: Theme.of(
            context,
          ).colorScheme.surfaceContainerHighest,
          leading: Icon(
            alert['kind'] == 'call'
                ? Icons.call_rounded
                : Icons.chat_bubble_rounded,
          ),
          content: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                alert['title'] as String? ?? 'Sim Bridge',
                style: const TextStyle(fontWeight: FontWeight.w700),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
              Text(
                alert['body'] as String? ?? '',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: _openForegroundAlert,
              child: const Text('View'),
            ),
            IconButton(
              tooltip: 'Dismiss',
              onPressed: () {
                messenger.hideCurrentMaterialBanner();
                _foregroundAlert = null;
              },
              icon: const Icon(Icons.close, size: 18),
            ),
          ],
        ),
      );
      _alertTimer?.cancel();
      _alertTimer = Timer(const Duration(seconds: 7), () {
        if (mounted) {
          messenger.hideCurrentMaterialBanner();
          _foregroundAlert = null;
        }
      });
      if (alert['kind'] == 'sms') {
        SmsMessage? incoming;
        try {
          final row = alert['row'];
          if (row is Map && row['id'] == alert['id']) {
            incoming = SmsMessage.fromRow(Map<String, dynamic>.from(row));
          }
        } catch (_) {
          // Older or truncated pushes use the single-message fetch below.
        }
        if (incoming != null) {
          _cacheMessages([incoming]);
          unawaited(_silently('sms-badge', _updateBadge));
        } else {
          final id = alert['id'] as String?;
          unawaited(
            _silently('sms:$id', () async {
              if (id == null) {
                await _refreshMessages();
              } else {
                final rows = await _rows('sms_events', id: id);
                _cacheMessages(rows.map(SmsMessage.fromRow).toList());
                await _updateBadge();
              }
            }),
          );
        }
      } else {
        final row = alert['row'];
        if (row is Map) {
          _cacheCalls([BridgeCall.fromRow(Map<String, dynamic>.from(row))]);
        } else {
          unawaited(_silently('push:call', _refreshCalls));
        }
      }
    } on FormatException {
      return;
    }
  }

  Future<void> _openForegroundAlert() async {
    final alert = _foregroundAlert;
    if (alert == null) return;
    _alertTimer?.cancel();
    ScaffoldMessenger.of(context).hideCurrentMaterialBanner();
    Navigator.of(context).popUntil((route) => route.isFirst);
    setState(() {
      _foregroundAlert = null;
      _settingsOpen = false;
      _tab = alert['kind'] == 'call' ? 1 : 0;
    });
    if (_tab == 1) {
      _pendingCallId = alert['id'] as String?;
    } else {
      _pendingSmsId = alert['id'] as String?;
    }
    await _silently('notification', _refreshSelectedTab);
  }

  Future<void> _connect() async {
    if (_deploymentUrl.isEmpty && !kIsWeb) {
      throw const FormatException('Build the APK with BRIDGE_URL set.');
    }
    final origin = _deploymentUrl.isEmpty
        ? Uri.base
        : Uri.parse(_deploymentUrl);
    _endpoint = origin.resolve('/api/firebase-bridge');
    _auth ??= FirebaseSession(apiKey: _apiKey);
    await _auth!.initialize();
    if (kIsWeb) prepareWebPush();
    _smsAvailable = true;
    if (_auth!.signedIn) await _restoreHistory();
    if (!mounted) return;
    setState(() => _busy = false);
    if (_isAndroid) {
      if (await _sms.invokeMethod<bool>('finalizeFirebase') != true) {
        _status = 'Open Settings to enable SMS and call forwarding.';
      }
      await _loadSims();
      await _readSyncStatus();
      _smsEnabled = await _sms.invokeMethod<bool>('status') ?? false;
      _callsEnabled = await _sms.invokeMethod<bool>('callsStatus') ?? false;
      _contactsEnabled =
          await _sms.invokeMethod<bool>('contactsStatus') ?? false;
    }
    if (!isNetworkOnline()) return;
    final response = await http
        .get(_endpoint)
        .timeout(const Duration(seconds: 10));
    final config = _readResponse(response);
    _vapidPublicKey = config['vapidPublicKey'] as String;
    _smsAvailable = config['ready'] == true;
    if (_smsAvailable && _auth!.signedIn) {
      unawaited(_startLive());
      await _syncHistory();
      final pending = _pendingPushOpen;
      _pendingPushOpen = null;
      if (pending != null && mounted) {
        _receiveForegroundPush(jsonEncode(pending));
      }
    }
  }

  Future<void> _run(Future<void> Function() action) async {
    if (_busy) return;
    setState(() {
      _busy = true;
      _status = '';
    });
    try {
      await action();
    } on FormatException catch (error) {
      _status = error.message;
    } on PlatformException catch (error) {
      _status = error.message ?? 'Android forwarding setup failed.';
    } on TimeoutException {
      _status = 'Request timed out. Check your connection and try again.';
    } catch (_) {
      _status =
          'Could not complete the request. Check your connection and try again.';
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _enableNotifications() async {
    final subscription = await subscribeToWebPush(_vapidPublicKey);
    await _post({
      'action': 'subscribe',
      'subscription': jsonDecode(subscription),
    });
    _status = 'Notifications enabled on this iPhone.';
  }

  Future<void> _sendTest() async {
    final result = await _post({'action': 'test'});
    _status = "Test ${result['id']} accepted by Apple. Check the iPhone.";
  }

  Future<void> _toggleForwarding(String feature) async {
    final calls = feature == 'calls';
    final label = calls ? 'Call' : 'SMS';
    if (calls ? _callsEnabled : _smsEnabled) {
      final retained =
          await _sms.invokeMethod<bool>('disable', {'feature': feature}) ??
          false;
      if (calls) {
        _callsEnabled = false;
      } else {
        _smsEnabled = false;
      }
      if (!retained) await _post({'action': 'disableSms'});
      _status = '$label forwarding is off.';
      return;
    }
    if (_selectedSim == null) {
      throw const FormatException(
        'Choose your forwarding SIM in Settings first.',
      );
    }
    if (await _sms.invokeMethod<bool>(
          calls ? 'requestCalls' : 'requestPermission',
        ) !=
        true) {
      throw FormatException(
        calls
            ? 'Allow Phone and Call Logs permission on Android.'
            : 'Allow SMS permission on Android.',
      );
    }
    final args = <String, dynamic>{'feature': feature};
    if (await _sms.invokeMethod<bool>('deviceStatus') != true) {
      final result = await _post({'action': 'enableSms'});
      args['endpoint'] = _endpoint.toString();
      args['token'] = result['token'];
    }
    await _sms.invokeMethod<void>('enable', args);
    if (calls) {
      _callsEnabled = true;
    } else {
      _smsEnabled = true;
    }
    _status = '$label forwarding is on.';
    await _readSyncStatus();
  }

  Future<void> _signOut() async {
    final cacheAccount = _auth?.email;
    _liveRetry?.cancel();
    if (kIsWeb) stopLiveSync();
    try {
      await _syncing;
    } catch (_) {}
    await _cacheWrite.catchError((_) {});
    if (cacheAccount != null) await _cache.clear(cacheAccount);
    _cacheEmail = null;
    _lastCacheJson = null;
    _historyComplete = false;
    _savedLocally = false;
    _syncSince = null;
    _pendingReads.clear();
    _liveRetry?.cancel();
    if (kIsWeb) stopLiveSync();
    _liveStarted = false;
    _liveConnected = false;
    final revoke =
        _isAndroid && await _sms.invokeMethod<bool>('deviceStatus') == true;
    if (_isAndroid) {
      await _sms.invokeMethod<bool>('disable');
      _smsEnabled = false;
      _callsEnabled = false;
    }
    try {
      if (revoke) await _post({'action': 'disableSms'});
    } finally {
      await _auth!.signOut();
      _messagesLoaded = false;
      _callsLoaded = false;
      _threadPages.clear();
      _liveMessages.value = [];
      _sendingSims = [];
      _sendingChoices.value = [];
      _defaultSendingSim = null;
      _preferredSendingSims.clear();
      _unreadBySender = {};
      _messages = [];
      _hasMoreMessages = false;
      _messageOffset = 0;
      _unreadCount = 0;
      _calls = [];
      _callOffset = 0;
      _hasMoreCalls = false;
      _unreadCalls = 0;
      _settingsOpen = false;
      _tab = 0;
      if (kIsWeb) await setWebBadge(0);
    }
  }

  Future<void> _enableContacts() async {
    _contactsEnabled =
        await _sms.invokeMethod<bool>('requestContacts') ?? false;
    _status = _contactsEnabled
        ? 'Messages and calls will show names saved on Android.'
        : 'Numbers will appear until Contacts permission is allowed.';
  }

  Future<void> _loadSims() async {
    final state = await _sms.invokeMapMethod<String, dynamic>('simState');
    _selectedSim = state?['selected'] as int?;
    _allSmsSims = state?['allSms'] == true;
    _selectedCallAccount = state?['callAccount'] as String?;
    _callAccounts = (state?['callAccounts'] as List? ?? [])
        .map((account) => Map<String, dynamic>.from(account as Map))
        .toList();
    _sims = (state?['sims'] as List? ?? [])
        .map((sim) => Map<String, dynamic>.from(sim as Map))
        .toList();
  }

  Future<void> _refreshSims() async {
    if (await _sms.invokeMethod<bool>('requestSim') != true) {
      throw const FormatException('Allow Phone permission to choose your SIM.');
    }
    await _loadSims();
    if (_sims.isEmpty) _status = 'No active SIM found.';
  }

  Future<void> _readSyncStatus() async {
    if (!_isAndroid) return;
    final sending = await _sms.invokeMapMethod<String, dynamic>(
      'remoteSmsStatus',
    );
    _remoteSending = sending?['enabled'] == true;
    _remoteRegistered = sending?['registered'] == true;
    final state = await _sms.invokeMapMethod<String, dynamic>('syncStatus');
    final last = state?['lastSync'] as int? ?? 0;
    final code = state?['httpStatus'] as int? ?? 0;
    _syncSummary = last == 0
        ? 'No successful sync recorded yet'
        : 'Last sync  ${DateTime.fromMillisecondsSinceEpoch(last).toLocal()}';
    if (code >= 400) _syncSummary += '\nServer response $code · retry pending';
  }

  Future<void> _setRemoteSending(bool enabled) async {
    if (enabled) {
      if (_selectedSim == null ||
          await _sms.invokeMethod<bool>('deviceStatus') != true) {
        throw const FormatException(
          'Choose your SIM and enable SMS or call forwarding first.',
        );
      }
      if (await _sms.invokeMethod<bool>('requestSendSms') != true) {
        throw const FormatException(
          'Allow Send SMS on Android to send messages from your iPhone.',
        );
      }
    }
    await _sms.invokeMethod<dynamic>('setRemoteSms', {'enabled': enabled});
    if (!enabled) await _post({'action': 'pauseSending'});
    await _readSyncStatus();
    for (
      var attempt = 0;
      enabled && !_remoteRegistered && attempt < 12 && mounted;
      attempt++
    ) {
      await Future<void>.delayed(const Duration(seconds: 1));
      if (!mounted) return;
      await _readSyncStatus();
    }
    await _loadSendingSims();
    _status = enabled
        ? (_remoteRegistered
              ? 'Ready to send SMS from your iPhone. Choose the SIM inside each chat.'
              : 'SMS sending enabled. Android is registering its connection; refresh sync status shortly.')
        : 'SMS sending from iPhone is off.';
  }

  Future<void> _selectSim(int id) async {
    await _sms.invokeMethod<dynamic>('selectSim', {'id': id});
    await _loadSims();
    _status = _allSmsSims
        ? 'SMS from all SIMs; choose a sending SIM inside each chat.'
        : 'Only the selected SIM will forward new SMS and calls.';
  }

  Future<void> _recoverHistory() async {
    if (await _sms.invokeMethod<bool>('requestHistory') != true) {
      throw const FormatException(
        'Allow SMS history access to recover messages.',
      );
    }
    final result = await _sms.invokeMapMethod<String, dynamic>(
      'recoverHistory',
    );
    await _refreshSelectedTab();
    _status =
        'Queued ${result?['sms']} SMS and ${result?['calls']} calls from yesterday onward.';
  }

  Future<void> _selectCallAccount(String id) async {
    if (await _sms.invokeMethod<bool>('selectCallAccount', {'id': id}) !=
        true) {
      throw const FormatException('Could not select the call SIM account.');
    }
    await _loadSims();
  }

  Future<void> _refreshSelectedTab() => _refreshWithStatus();

  Future<void> _refreshWithStatus() async {
    await _readSyncStatus();
    await _syncHistory();
  }

  Future<void> _loadSendingSims() async {
    try {
      final options = await _post({'action': 'senderOptions'});
      _sendingSims = (options['sims'] as List? ?? [])
          .map(
            (sim) => SmsSendingSim(
              id: sim['id'] as int,
              label: sim['label'] as String,
            ),
          )
          .toList();
      _defaultSendingSim = options['defaultSubscriptionId'] as int?;
      if (mounted) _sendingChoices.value = _sendingSims;
    } catch (_) {
      // Keep the last known SIM choices available during a temporary outage.
    }
  }

  Future<void> _refreshMessages() => _syncHistory();

  Future<void> _loadInbox({bool reset = false}) async {
    final offset = reset ? 0 : _messageOffset;
    final rows = await _rows('sms_events', offset: offset);
    final page = rows.map(SmsMessage.fromRow);
    _cacheMessages(page.toList());
    _messagesLoaded = true;
    _messageOffset = offset + rows.length;
    _hasMoreMessages = rows.length == _inboxPageSize;
  }

  Future<void> _updateBadge() async {
    if (!mounted) return;
    setState(_localCounts);
    unawaited(_persistHistory());
    if (kIsWeb) await setWebBadge(_unreadCount + _unreadCalls);
  }

  Future<void> _loadCalls({bool reset = false}) async {
    final offset = reset ? 0 : _callOffset;
    final rows = await _rows('call_events', offset: offset);
    final page = rows.map(BridgeCall.fromRow);
    _cacheCalls(page.toList());
    _callsLoaded = true;
    _callOffset = offset + rows.length;
    _hasMoreCalls = rows.length == _inboxPageSize;
  }

  Future<void> _refreshCalls() async {
    await _syncHistory();
    _openPendingCall();
  }

  void _openPendingCall() {
    final id = _pendingCallId;
    if (id == null) return;
    final cached = _calls.where((row) => row.id == id).firstOrNull;
    if (cached == null) return;
    _pendingCallId = null;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _openCall(cached);
    });
  }

  void _openCall(BridgeCall call) {
    unawaited(showCallDetails(context, call));
    if (!call.unread) return;
    _cacheCalls([call.asRead()]);
    _pendingReads['call_events:${call.id}'] = {
      'table': 'call_events',
      'id': call.id,
      'status': call.status,
    };
    unawaited(_persistHistory());
    if (isNetworkOnline()) unawaited(_silently('read-call', _flushReads));
  }

  Future<void> _markRead(List<String> ids) async {
    final wanted = ids.toSet();
    for (final id in ids) {
      _pendingReads['sms_events:$id'] = {'table': 'sms_events', 'id': id};
    }
    _cacheMessages(
      _messages
          .where((row) => wanted.contains(row.id))
          .map((row) => row.asRead())
          .toList(),
    );
    await _persistHistory();
    if (isNetworkOnline()) unawaited(_silently('read-sms', _flushReads));
  }

  Future<void> _newConversation() async {
    final form = GlobalKey<FormState>();
    var value = '';
    final number = await showDialog<String>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('New message'),
        content: Form(
          key: form,
          child: TextFormField(
            autofocus: true,
            keyboardType: TextInputType.phone,
            decoration: const InputDecoration(
              labelText: 'Phone number or short code',
            ),
            onChanged: (text) => value = text,
            validator: (text) => isSmsRecipient(text ?? '')
                ? null
                : 'Enter a phone number or short code.',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () {
              if (form.currentState!.validate()) {
                Navigator.pop(context, normalizeSmsRecipient(value));
              }
            },
            child: const Text('Open chat'),
          ),
        ],
      ),
    );
    if (number != null && mounted) {
      Navigator.of(context).popUntil((route) => route.isFirst);
      await _openConversation(
        SmsMessage(
          id: '',
          sender: number,
          body: '',
          receivedAt: DateTime.now(),
          unread: false,
        ),
        newConversation: true,
      );
    }
  }

  Future<void> _openConversation(
    SmsMessage message, {
    bool newConversation = false,
  }) async {
    final navigator = Navigator.of(context);
    final token = ++_conversationToken;
    _conversationOpen = true;
    _activeConversationSender = smsSenderKey(message.sender);
    if (kIsWeb) {
      setConversationSwipeBack(() {
        if (navigator.canPop()) navigator.pop();
      });
      blockRootSwipe(false);
    }
    try {
      await navigator.push<void>(
        MaterialPageRoute(
          builder: (context) => SmsConversation(
            preview: message,
            newConversation: newConversation,
            initialMessages: _messages
                .where(
                  (row) =>
                      smsSenderKey(row.sender) == smsSenderKey(message.sender),
                )
                .toList(),
            hasMoreHistory: !_historyComplete,
            changes: _messageChanges,
            updates: _liveMessages,
            onNewMessage: _newConversation,
            sendingSims: _sendingSims,
            sendingChoices: _sendingChoices,
            initialSendingSim:
                _preferredSendingSims[smsSenderKey(message.sender)] ??
                message.subscriptionId ??
                _defaultSendingSim,
            onSendingSimChanged: (id) =>
                _preferredSendingSims[smsSenderKey(message.sender)] = id,
            pollOutgoing: (ids) async {
              final result = await _post({
                'action': 'outgoingStatus',
                'ids': ids,
              });
              final rows = (result['rows'] as List)
                  .cast<Map<String, dynamic>>()
                  .map(SmsMessage.fromRow)
                  .toList();
              _cacheMessages(rows);
              return rows;
            },
            sendMessage: isSmsRecipient(message.sender ?? '')
                ? (text, requestId, subscriptionId) async {
                    if (!isNetworkOnline()) {
                      throw const FormatException(
                        'Connect your iPhone to the internet to send SMS.',
                      );
                    }
                    final result = await _post({
                      'action': 'sendSms',
                      'id': requestId,
                      'number': normalizeSmsRecipient(message.sender!),
                      'subscriptionId': ?subscriptionId,
                      'message': text,
                      'contactName': message.contactName,
                    });
                    final row = SmsMessage.fromRow(
                      result['row'] as Map<String, dynamic>,
                    );
                    _cacheMessages([row]);
                    return row;
                  }
                : null,
            fetchPage: (offset) async {
              if (_historyComplete || !isNetworkOnline()) {
                return _messages
                    .where(
                      (row) =>
                          smsSenderKey(row.sender) ==
                          smsSenderKey(message.sender),
                    )
                    .skip(offset)
                    .take(_inboxPageSize)
                    .toList();
              }
              final cached =
                  _threadPages[smsSenderKey(message.sender)]?[offset];
              if (cached != null) return cached;
              final rows = await _rows(
                'sms_events',
                offset: offset,
                filterSender: true,
                sender: message.sender,
              );
              var page = rows.map(SmsMessage.fromRow).toList();
              if (offset == 0) {
                final merged =
                    {
                        for (final row in _messages.where(
                          (row) =>
                              smsSenderKey(row.sender) ==
                              smsSenderKey(message.sender),
                        ))
                          row.id: row,
                        for (final row in page) row.id: row,
                      }.values.toList()
                      ..sort((a, b) => b.receivedAt.compareTo(a.receivedAt));
                page = merged.take(_inboxPageSize).toList();
              }
              _threadPages.putIfAbsent(
                smsSenderKey(message.sender),
                () => {},
              )[offset] = page;
              _cacheMessages(page);
              return page;
            },
            markSeen: _markRead,
          ),
        ),
      );
    } finally {
      if (token == _conversationToken) {
        _conversationOpen = false;
        _activeConversationSender = null;
        if (kIsWeb) {
          blockRootSwipe(true);
          setConversationSwipeBack(null);
        }
      }
    }
    if (mounted) setState(() {});
  }

  void _openNotificationMessage() {
    final id = _pendingSmsId;
    if (id == null) return;
    _pendingSmsId = null;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      try {
        final cached = _messages.where((row) => row.id == id).firstOrNull;
        if (cached != null) {
          await _openConversation(cached);
        } else {
          final rows = await _rows('sms_events', id: id);
          if (mounted && rows.isNotEmpty) {
            await _openConversation(SmsMessage.fromRow(rows.first));
          }
        }
      } on FormatException {
        if (mounted) setState(() => _status = 'Could not open that message.');
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed || !(_auth?.signedIn ?? false)) {
      return;
    }
    unawaited(_consumePendingEvents());
    if (_smsAvailable) {
      unawaited(_startLive());
      unawaited(_silently('resume', _refreshSelectedTab));
    }
  }

  Future<List<Map<String, dynamic>>> _rows(
    String table, {
    int offset = 0,
    String? id,
    bool filterSender = false,
    String? sender,
  }) async {
    final data = await _post({
      'action': 'list',
      'table': table,
      'offset': offset,
      'id': ?id,
      if (filterSender) 'sender': sender,
    });
    return (data['rows'] as List).cast<Map<String, dynamic>>();
  }

  Future<Map<String, dynamic>> _post(Map<String, dynamic> body) async {
    final account = _auth?.email;
    Future<http.Response> send(String token) => http
        .post(
          _endpoint,
          headers: {
            'Authorization': 'Bearer $token',
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 30));
    var response = await send(await _auth!.token());
    if (response.statusCode == 401) {
      response = await send(await _auth!.token(forceRefresh: true));
      if (response.statusCode == 401) await _auth!.signOut();
    }
    if (account != _auth?.email) {
      throw const FormatException('Your session changed. Sign in again.');
    }
    return _readResponse(response);
  }

  Map<String, dynamic> _readResponse(http.Response response) {
    if (!response.headers['content-type'].toString().contains(
      'application/json',
    )) {
      throw const FormatException(
        'Cannot reach the Sim Bridge API. Check the Vercel URL.',
      );
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode >= 400) {
      throw FormatException(
        data['error'] as String? ?? 'Sim Bridge API error.',
      );
    }
    return data;
  }

  @override
  void dispose() {
    _alertTimer?.cancel();
    _liveRetry?.cancel();
    if (kIsWeb) {
      setForegroundPushHandler(null);
      stopLiveSync();
    }
    WidgetsBinding.instance.removeObserver(this);
    _auth?.dispose();

    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final signedIn = (_auth?.signedIn ?? false);
    final colors = Theme.of(context).colorScheme;
    return PopScope(
      canPop: false,
      child: Scaffold(
        appBar: AppBar(
          leading: _settingsOpen
              ? BackButton(
                  onPressed: () => setState(() => _settingsOpen = false),
                )
              : null,
          title: _settingsOpen
              ? const Text('Settings')
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    ClipRRect(
                      borderRadius: BorderRadius.circular(11),
                      child: Image.asset(
                        'assets/images/logo.png',
                        width: 38,
                        height: 38,
                        cacheWidth: 128,
                        excludeFromSemantics: true,
                      ),
                    ),
                    const SizedBox(width: 9),
                    Text(
                      'Sim Bridge',
                      style: Theme.of(context).textTheme.titleLarge?.copyWith(
                        fontWeight: FontWeight.w700,
                        letterSpacing: -0.45,
                      ),
                    ),
                  ],
                ),
          actions: [
            if (signedIn && !_settingsOpen) ...[
              if (_tab == 0)
                IconButton(
                  tooltip: 'New message',
                  onPressed: _busy ? null : _newConversation,
                  icon: const Icon(Icons.edit_square),
                ),
              if (_smsAvailable)
                IconButton(
                  tooltip: _tab == 0 ? 'Refresh messages' : 'Refresh calls',
                  onPressed: () => _silently('refresh', _refreshSelectedTab),
                  icon: const Icon(Icons.refresh),
                ),
              IconButton(
                tooltip: 'Settings',
                onPressed: () => setState(() => _settingsOpen = true),
                icon: const Icon(Icons.settings_outlined),
              ),
            ],
          ],
        ),
        body: SafeArea(
          bottom: !signedIn || _settingsOpen,
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 670),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (_busy) const LinearProgressIndicator(minHeight: 2),
                  if (signedIn && !isNetworkOnline())
                    const Padding(
                      padding: EdgeInsets.all(10),
                      child: Text(
                        'Offline - saved messages and calls are available. Sending needs internet.',
                      ),
                    ),
                  if (_status.isNotEmpty)
                    Container(
                      margin: const EdgeInsets.fromLTRB(16, 12, 16, 0),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 10,
                      ),
                      decoration: BoxDecoration(
                        color: colors.secondaryContainer,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        _status,
                        style: TextStyle(color: colors.onSecondaryContainer),
                      ),
                    ),
                  Expanded(
                    child: !signedIn
                        ? _loginForm()
                        : _settingsOpen
                        ? _settings()
                        : _dashboard(),
                  ),
                ],
              ),
            ),
          ),
        ),
        bottomNavigationBar: signedIn && !_settingsOpen
            ? NavigationBar(
                selectedIndex: _tab,
                onDestinationSelected: (value) {
                  if (value == _tab) return;
                  setState(() => _tab = value);
                  unawaited(_ensureTabLoaded());
                },
                destinations: const [
                  NavigationDestination(
                    icon: Icon(Icons.forum_outlined),
                    selectedIcon: Icon(Icons.forum_rounded),
                    label: 'Messages',
                  ),
                  NavigationDestination(
                    icon: Icon(Icons.phone_outlined),
                    selectedIcon: Icon(Icons.phone),
                    label: 'Calls',
                  ),
                ],
              )
            : null,
      ),
    );
  }

  Widget _loginForm() {
    if (_auth == null) {
      return Center(
        child: _busy
            ? const CircularProgressIndicator()
            : FilledButton(
                onPressed: () => _run(_connect),
                child: const Text('Retry connection'),
              ),
      );
    }
    return BridgeAuthForm(
      busy: _busy,
      onResetPassword: (email) => _auth!.resetPassword(email),
      onSubmit: (register, name, phone, email, password) => _run(() async {
        await _auth!.authenticate(email, password, register: register);
        TextInput.finishAutofillContext(shouldSave: true);
        await _restoreHistory();
        unawaited(_startLive());
        if (register) {
          await _post({'action': 'profile', 'name': name, 'phone': phone});
          _status =
              'Account created. Forwarding access requires owner approval.';
        } else if (_smsAvailable) {
          await _refreshSelectedTab();
        }
      }),
    );
  }

  Widget _dashboard() {
    if (_tab == 1) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InboxHeader(
            title: 'Calls',
            icon: Icons.call_outlined,
            unread: _unreadCalls,
          ),
          Expanded(
            child: CallHistory(
              calls: _calls,
              onOpen: _openCall,
              onRefresh: () => _silently('calls', _refreshCalls),
              onMore: _hasMoreCalls
                  ? () => _silently('more-calls', _loadCalls)
                  : null,
            ),
          ),
        ],
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        InboxHeader(unread: _unreadCount),
        Expanded(
          child: SmsInbox(
            messages: _messages,
            unreadBySender: _unreadBySender,
            loading: !_messagesLoaded,
            hasMore: _hasMoreMessages,
            onOpen: _openConversation,
            onRefresh: () => _silently('refresh', _refreshSelectedTab),
            onMore: () => _silently('more-sms', _loadInbox),
          ),
        ),
      ],
    );
  }

  Widget _settings() {
    final colors = Theme.of(context).colorScheme;
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        ListTile(
          leading: const Icon(Icons.offline_pin_outlined),
          title: const Text('Saved on this device'),
          subtitle: Text(
            '${_messages.length} messages and ${_calls.length} calls saved. ${_savedLocally && (!kIsWeb || _offlineShellReady) ? 'Ready offline.' : 'Preparing offline storage; keep the app online briefly.'}',
          ),
        ),
        Card(
          margin: EdgeInsets.zero,
          elevation: 0,
          color: colors.surface,
          child: Column(
            children: [
              if (_isAndroid && _smsAvailable) ...[
                ListTile(
                  leading: const Icon(Icons.history),
                  title: const Text('Recover recent history'),
                  subtitle: const Text(
                    'Recover recent SMS from your enabled SIMs and calls from the selected SIM',
                  ),
                  onTap: _busy ? null : () => _run(_recoverHistory),
                ),
                if (_callAccounts.isNotEmpty) ...[
                  const ListTile(
                    title: Text('Call history SIM'),
                    subtitle: Text(
                      'Select the same Jazz SIM for call-log recovery',
                    ),
                  ),
                  for (final account in _callAccounts)
                    ListTile(
                      title: Text(account['label'] as String),
                      leading: Icon(
                        _selectedCallAccount == account['id']
                            ? Icons.radio_button_checked
                            : Icons.radio_button_unchecked,
                      ),
                      onTap: _busy
                          ? null
                          : () => _run(
                              () => _selectCallAccount(account['id'] as String),
                            ),
                    ),
                ],
                ListTile(
                  leading: const Icon(Icons.sync),
                  title: const Text('Background sync'),
                  subtitle: Text(_syncSummary),
                  trailing: IconButton(
                    tooltip: 'Refresh sync status',
                    icon: const Icon(Icons.refresh),
                    onPressed: _busy ? null : () => _run(_readSyncStatus),
                  ),
                ),
                ListTile(
                  leading: const Icon(Icons.sim_card_outlined),
                  title: const Text('Default SIM for calls and SMS'),
                  subtitle: Text(
                    _selectedSim == null
                        ? 'Choose a SIM to start forwarding'
                        : _allSmsSims
                        ? 'SMS from all SIMs; choose the sending SIM inside each chat'
                        : 'Incoming SMS, calls and sending use the selection below',
                  ),
                  trailing: IconButton(
                    tooltip: 'Refresh SIMs',
                    icon: const Icon(Icons.refresh),
                    onPressed: _busy ? null : () => _run(_refreshSims),
                  ),
                ),
                for (final sim in _sims)
                  ListTile(
                    leading: Icon(
                      _selectedSim == sim['id']
                          ? Icons.radio_button_checked
                          : Icons.radio_button_unchecked,
                    ),
                    title: Text(sim['label'] as String),
                    onTap: _busy
                        ? null
                        : () => _run(() => _selectSim(sim['id'] as int)),
                  ),
                SwitchListTile(
                  title: const Text('Receive SMS from all SIMs'),
                  subtitle: Text(
                    _allSmsSims
                        ? 'Incoming SMS from Jazz, Zong and other active SIMs'
                        : 'Incoming SMS only from the selected SIM',
                  ),
                  value: _allSmsSims,
                  onChanged: _busy
                      ? null
                      : (enabled) => _run(() async {
                          if (enabled &&
                              await _sms.invokeMethod<bool>('requestHistory') !=
                                  true) {
                            throw const FormatException(
                              'Allow SMS access to receive and recover messages from all SIMs.',
                            );
                          }
                          await _sms.invokeMethod<dynamic>('setAllSms', {
                            'enabled': enabled,
                          });
                          await _loadSims();
                          _status = enabled
                              ? 'Incoming SMS from all active SIMs enabled.'
                              : 'Incoming SMS limited to the selected SIM.';
                        }),
                ),
                SwitchListTile(
                  title: const Text('Forward incoming SMS'),
                  subtitle: const Text(
                    'Verification codes and private messages use a generic alert.',
                  ),
                  value: _smsEnabled,
                  onChanged: _busy
                      ? null
                      : (_) => _run(() => _toggleForwarding('sms')),
                ),
                SwitchListTile(
                  title: const Text('Forward incoming calls'),
                  subtitle: const Text(
                    'Incoming and missed cellular calls use Phone and Call Logs permissions.',
                  ),
                  value: _callsEnabled,
                  onChanged: _busy
                      ? null
                      : (_) => _run(() => _toggleForwarding('calls')),
                ),
                SwitchListTile(
                  title: const Text('Send SMS from iPhone'),
                  subtitle: Text(
                    _remoteSending
                        ? (_remoteRegistered
                              ? 'Ready: choose Jazz or Zong inside each chat'
                              : 'Registering Android connection — refresh sync status shortly')
                        : 'Choose any active Android SIM inside each chat',
                  ),
                  value: _remoteSending,
                  onChanged: _busy
                      ? null
                      : (value) => _run(() => _setRemoteSending(value)),
                ),
                ListTile(
                  leading: const Icon(Icons.person_outline),
                  title: const Text('Android contact names'),
                  subtitle: Text(
                    _contactsEnabled
                        ? 'Permission allowed'
                        : 'Numbers appear until permission is allowed',
                  ),
                  trailing: _contactsEnabled ? const Icon(Icons.check) : null,
                  onTap: _busy || _contactsEnabled
                      ? null
                      : () => _run(_enableContacts),
                ),
              ],
              ListTile(
                leading: Icon(
                  kIsWeb ? Icons.notifications_outlined : Icons.send_outlined,
                ),
                title: Text(
                  kIsWeb ? 'Enable notifications' : 'Send test notification',
                ),
                onTap: _busy
                    ? null
                    : () => _run(kIsWeb ? _enableNotifications : _sendTest),
              ),
              ListTile(
                leading: const Icon(Icons.cloud_done_outlined),
                title: Text(
                  kIsWeb
                      ? (_liveConnected
                            ? 'Live sync connected'
                            : 'Live sync connecting')
                      : 'Connected to Firebase',
                ),
                subtitle: Text(_auth?.email ?? ''),
              ),
              if (kIsWeb)
                ListTile(
                  leading: const Icon(Icons.notifications_active_outlined),
                  title: const Text('Focus and badge settings'),
                  subtitle: const Text(
                    'Allow Sim Bridge alerts in Do Not Disturb',
                  ),
                  onTap: () => showDialog<void>(
                    context: context,
                    builder: (context) => AlertDialog(
                      title: const Text('iPhone notification settings'),
                      content: const Text(
                        'In iPhone Settings → Notifications → Sim Bridge, enable notifications, Lock Screen, Notification Center, Banners and Badges. '
                        'Choose immediate delivery and a banner style if available.\n\n'
                        'For live alerts during Do Not Disturb, open Focus → Do Not Disturb → Apps and allow Sim Bridge.\n\n'
                        'In Focus options, enable Show On Lock Screen and turn off Hide Notification Badges if available. '
                        'Focus controls alert visibility. Turning Focus off may leave earlier alerts in Notification Center.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(context),
                          child: const Text('Done'),
                        ),
                      ],
                    ),
                  ),
                ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        TextButton.icon(
          onPressed: _busy ? null : () => _run(_signOut),
          icon: const Icon(Icons.logout),
          label: const Text('Sign out'),
        ),
      ],
    );
  }
}
