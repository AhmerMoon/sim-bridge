import 'dart:convert';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;

/// Firebase email/password authentication with encrypted persistent sessions.
class FirebaseSession {
  FirebaseSession({required this.apiKey});
  final String apiKey;
  final _client = http.Client();
  static const _storage = FlutterSecureStorage();
  // Retains existing sign-ins from the verified Firebase pilot.
  static const _key = 'sim_bridge_firebase_pilot';
  String? _token;
  String? _refreshToken;
  DateTime? _expiresAt;
  String? email;
  Future<void>? _refreshing;
  bool get signedIn => _token != null;
  String? get uid {
    try {
      return (jsonDecode(
                utf8.decode(
                  base64Url.decode(base64Url.normalize(_token!.split('.')[1])),
                ),
              )
              as Map)['sub']
          as String?;
    } catch (_) {
      return null;
    }
  }

  Future<void> initialize() async {
    await _storage.delete(key: 'sim_bridge_session');
    final saved = await _storage.read(key: _key);
    if (saved == null) return;
    try {
      final data = jsonDecode(saved) as Map<String, dynamic>;
      _token = data['token'] as String;
      _refreshToken = data['refreshToken'] as String?;
      _expiresAt = DateTime.parse(data['expiresAt'] as String);
      email = data['email'] as String?;
    } catch (_) {
      await signOut();
    }
  }

  Map<String, dynamic> _read(http.Response response) {
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    if (response.statusCode >= 400) {
      final code =
          (data['error'] as Map<String, dynamic>?)?['message'] as String? ?? '';
      throw FormatException(switch (code.split(' : ').first) {
        'INVALID_EMAIL' => 'Enter a valid email address.',
        'OPERATION_NOT_ALLOWED' =>
          'Email/password sign-in is unavailable. Check Firebase Authentication settings.',
        'EMAIL_EXISTS' => 'This email is already registered. Sign in instead.',
        'INVALID_LOGIN_CREDENTIALS' ||
        'EMAIL_NOT_FOUND' ||
        'INVALID_PASSWORD' => 'Check your email and password.',
        'USER_DISABLED' => 'This account is disabled.',
        'TOO_MANY_ATTEMPTS_TRY_LATER' =>
          'Too many attempts. Please try again later.',
        'WEAK_PASSWORD' =>
          'Use a stronger password with at least 8 characters.',
        _ => 'Firebase sign-in failed. Please retry.',
      });
    }
    return data;
  }

  Future<void> _save() => _storage.write(
    key: _key,
    value: jsonEncode({
      'token': _token,
      'refreshToken': _refreshToken,
      'apiKey': apiKey,
      'expiresAt': _expiresAt!.toIso8601String(),
      'email': email,
    }),
  );

  Future<void> authenticate(
    String email,
    String password, {
    bool register = false,
  }) async {
    final response = await _client
        .post(
          Uri.https(
            'identitytoolkit.googleapis.com',
            '/v1/accounts:${register ? 'signUp' : 'signInWithPassword'}',
            {'key': apiKey},
          ),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'email': email.trim().toLowerCase(),
            'password': password,
            'returnSecureToken': true,
          }),
        )
        .timeout(const Duration(seconds: 15));
    final account = _read(response);
    _token = account['idToken'] as String;
    _refreshToken = account['refreshToken'] as String;
    this.email = account['email'] as String? ?? email.trim();
    _expiresAt = DateTime.now().add(const Duration(minutes: 55));
    await _save();
  }

  Future<void> resetPassword(String email) async {
    final response = await _client
        .post(
          Uri.https(
            'identitytoolkit.googleapis.com',
            '/v1/accounts:sendOobCode',
            {'key': apiKey},
          ),
          headers: {'Content-Type': 'application/json'},
          body: jsonEncode({
            'requestType': 'PASSWORD_RESET',
            'email': email.trim().toLowerCase(),
          }),
        )
        .timeout(const Duration(seconds: 15));
    _read(response);
  }

  Future<String> token({bool forceRefresh = false}) async {
    if (!signedIn) throw const FormatException('Sign in first.');
    if (!forceRefresh && _expiresAt!.isAfter(DateTime.now())) return _token!;
    if (_refreshing == null) {
      _refreshing = _refresh();
      try {
        await _refreshing;
      } finally {
        _refreshing = null;
      }
    } else {
      await _refreshing;
    }
    return _token!;
  }

  Future<void> _refresh() async {
    if (_refreshToken == null) {
      await signOut();
      throw const FormatException('Your session expired. Sign in again.');
    }
    final response = await _client
        .post(
          Uri.https('securetoken.googleapis.com', '/v1/token', {'key': apiKey}),
          body: {
            'grant_type': 'refresh_token',
            'refresh_token': _refreshToken!,
          },
        )
        .timeout(const Duration(seconds: 15));
    if (response.statusCode >= 500 || response.statusCode == 429) {
      throw const FormatException(
        'Cannot refresh your session right now. Please retry.',
      );
    }
    if (response.statusCode != 200) {
      await signOut();
      throw const FormatException('Your session expired. Sign in again.');
    }
    final data = jsonDecode(response.body) as Map<String, dynamic>;
    _token = data['id_token'] as String;
    _refreshToken = data['refresh_token'] as String;
    _expiresAt = DateTime.now().add(const Duration(minutes: 55));
    await _save();
  }

  Future<void> signOut() async {
    _token = null;
    _refreshToken = null;
    email = null;
    await _storage.delete(key: _key);
  }

  void dispose() => _client.close();
}
