import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'contacts_plus_api.dart';
import 'contacts_plus_config.dart';
import 'renewal_lock.dart';

/// The Contacts++ member signed in to Messages++.
@immutable
class ContactsPlusAccount {
  const ContactsPlusAccount({required this.userId, required this.displayName, this.username});
  final String userId;
  final String displayName;
  final String? username;

  Map<String, dynamic> toJson() => {'id': userId, 'display_name': displayName, 'username': username};

  static ContactsPlusAccount fromJson(Map<dynamic, dynamic> json) => ContactsPlusAccount(
        userId: '${json['id']}',
        displayName: '${json['display_name'] ?? json['username'] ?? 'You'}',
        username: json['username'] as String?,
      );
}

/// Sign-in with Contacts++ (PKCE connected-app flow).
///
/// Messages++ never sees the Contacts++ password or the Contacts++ app's own
/// session: Contacts++ (app or website) approves the request and returns a
/// one-time code to `messagesplus://auth/callback`, which is exchanged here,
/// with the PKCE verifier, for a separate, scoped session. Tokens live in the
/// Keychain/Keystore under Messages++'s own keys.
class ContactsPlusAuth {
  ContactsPlusAuth({
    FlutterSecureStorage? storage,
    ContactsPlusApi? api,
    RenewalLock? lock,
    Duration settle = const Duration(seconds: 1),
  })  : _storage = storage ?? const FlutterSecureStorage(),
        _lock = lock ?? RenewalLock(),
        _settle = settle,
        api = api ?? ContactsPlusApi() {
    this.api.tokenRefresher = refresh;
  }

  static const _accessKey = 'cpp_access_token';
  static const _refreshKey = 'cpp_refresh_token';
  static const _accountKey = 'cpp_account';
  static const _pendingStateKey = 'cpp_pending_state';
  static const _pendingVerifierKey = 'cpp_pending_verifier';
  static const _scopesKey = 'cpp_scopes';
  static const _signInKey = 'cpp_sign_in_id';
  static const _endedKey = 'cpp_sign_in_ended';
  static const _pendingNumberTextsKey = 'cpp_pending_number_texts';

  final FlutterSecureStorage _storage;
  final ContactsPlusApi api;
  final RenewalLock _lock;

  /// How long another part of the app gets to save the tokens it just got.
  final Duration _settle;
  final _changes = StreamController<ContactsPlusAccount?>.broadcast();
  Completer<String?>? _refreshing;

  /// Emits the account after sign-in and null after sign-out.
  Stream<ContactsPlusAccount?> get changes => _changes.stream;

  Future<String?> accessToken() => _read(_accessKey);

  /// Secure storage, or null where it isn't available (tests, a locked keychain).
  Future<String?> _read(String key) async {
    try {
      return await _storage.read(key: key);
    } catch (_) {
      return null;
    }
  }

  Future<ContactsPlusAccount?> account() async {
    final raw = await _read(_accountKey);
    if (raw == null || await accessToken() == null) return null;
    try {
      return ContactsPlusAccount.fromJson(jsonDecode(raw) as Map);
    } catch (_) {
      return null;
    }
  }

  /// The permissions this session has; null for sessions from before
  /// Messages++ kept them (the server says when one is missing).
  Future<Set<String>?> grantedScopes() async {
    final raw = await _read(_scopesKey);
    if (raw == null) return null;
    try {
      return {for (final s in jsonDecode(raw) as List) '$s'};
    } catch (_) {
      return null;
    }
  }

  /// Whether this session may text from the member's Contacts++ number;
  /// null when it isn't known (older sessions).
  Future<bool?> canTextFromNumber() async {
    final scopes = await grantedScopes();
    return scopes == null ? null : ContactsPlusConfig.numberTextScopes.every(scopes.contains);
  }

  /// Whether the last sign-in added texting from the Contacts++ number.
  bool lastSignInAddedNumberTexts = false;

  /// The Contacts++ address to open. With Contacts++ installed the phone opens
  /// the app's approval screen; otherwise the website signs the person in.
  /// [numberTexts] also asks to text from their Contacts++ number.
  Future<Uri> beginSignIn({bool numberTexts = false}) async {
    final state = randomToken(32);
    final verifier = randomToken(64);
    await _storage.write(key: _pendingStateKey, value: state);
    await _storage.write(key: _pendingVerifierKey, value: verifier);
    if (numberTexts) {
      await _storage.write(key: _pendingNumberTextsKey, value: '1');
    } else {
      await _storage.delete(key: _pendingNumberTextsKey);
    }
    return Uri.parse(ContactsPlusConfig.contactsWeb).replace(
      path: '/app-authorize',
      queryParameters: {
        'client_id': ContactsPlusConfig.clientId,
        'redirect_uri': ContactsPlusConfig.redirectUri,
        'code_challenge': pkceChallenge(verifier),
        'state': state,
        'scopes': [...ContactsPlusConfig.scopes, if (numberTexts) ...ContactsPlusConfig.numberTextScopes].join(' '),
      },
    );
  }

  static bool isCallback(Uri uri) =>
      (uri.scheme == 'https' && uri.host == 'contacts.comeriver.com' && uri.path == '/messages/auth/callback') ||
      (uri.scheme == ContactsPlusConfig.callbackScheme && uri.host == 'auth' && uri.path == '/callback');

  /// [installationId] tells Contacts++ it is the same phone as before (Installation).
  Future<ContactsPlusAccount> completeSignIn(Uri callback, {required String platform, String? installationId}) async {
    if (!isCallback(callback)) {
      throw const ContactsPlusException('This sign-in link is not for Messages++.');
    }
    if (callback.queryParameters['error'] == 'access_denied') {
      await _clearPending();
      throw const ContactsPlusException('Sign-in was cancelled. Messages++ works without an account too.');
    }
    final code = callback.queryParameters['code'];
    final state = callback.queryParameters['state'];
    final expectedState = await _storage.read(key: _pendingStateKey);
    final verifier = await _storage.read(key: _pendingVerifierKey);
    if (code == null ||
        state == null ||
        expectedState == null ||
        verifier == null ||
        !constantTimeEquals(state, expectedState)) {
      throw const ContactsPlusException('This sign-in request is invalid or has expired. Try again.');
    }
    final response = await api.post('/auth/connected-app/token', {
      'grant_type': 'authorization_code',
      'client_id': ContactsPlusConfig.clientId,
      'redirect_uri': ContactsPlusConfig.redirectUri,
      'code': code,
      'code_verifier': verifier,
      'device_name': 'Messages++ on ${platform == 'ios' ? 'iPhone' : 'Android'}',
      'platform': platform,
      if (installationId != null) 'installation_id': installationId,
    });
    final data = response['data'] as Map;
    final previous = await accessToken();
    final tokens = data['tokens'] as Map;
    // In turn with renewals, so one still running can't put the old session back.
    await _lock.run(() => _storeTokens(tokens));
    await _storage.write(key: _signInKey, value: '${tokens['session_id'] ?? randomToken(16)}');
    await _storage.delete(key: _endedKey);
    final scopes = data['scopes'];
    if (scopes is List) {
      await _storage.write(key: _scopesKey, value: jsonEncode(scopes));
    } else {
      await _storage.delete(key: _scopesKey);
    }
    final account = ContactsPlusAccount.fromJson(data['user'] as Map);
    await _storage.write(key: _accountKey, value: jsonEncode(account.toJson()));
    lastSignInAddedNumberTexts = await _read(_pendingNumberTextsKey) == '1' && await canTextFromNumber() == true;
    await _clearPending();
    // Asking again (to text from the number) replaces the session: the old
    // one ends, so the web doesn't list this phone twice.
    if (previous != null) unawaited(_endSession(previous));
    _changes.add(account);
    return account;
  }

  /// A fresh access token after [failedToken] was refused, or null when the
  /// server ended the session (it answered 401). Anything else (no signal,
  /// a timeout, the server down for a moment, the keystore not readable
  /// yet) throws a [ContactsPlusException] and keeps the session, so the
  /// next request renews it. Concurrent callers share one refresh, and the
  /// app's other isolates wait their turn ([RenewalLock]) and use its result.
  Future<String?> refresh(String failedToken) async {
    final current = await accessToken();
    if (current != null && current != failedToken) return current;
    if (_refreshing != null) return _refreshing!.future;
    final completer = Completer<String?>();
    // Callers that never waited on it mustn't make a failure unhandled.
    completer.future.ignore();
    _refreshing = completer;
    try {
      final renewed = await _lock.run(() => _renew(failedToken));
      completer.complete(renewed);
      return renewed;
    } catch (e, stack) {
      completer.completeError(e, stack);
      rethrow;
    } finally {
      _refreshing = null;
    }
  }

  Future<String?> _renew(String failedToken) async {
    // Renewed by another part of the app while this one waited.
    final current = await accessToken();
    if (current != null && current != failedToken) return current;
    final used = await _readRefreshToken();
    if (used == null) {
      if (current != null) await _sessionEnded();
      return null;
    }
    try {
      final response = await api.post('/auth/refresh', {'refresh_token': used});
      final tokens = (response['data'] as Map)['tokens'] as Map;
      await _storeTokens(tokens);
      return '${tokens['access_token']}';
    } on ContactsPlusException catch (e) {
      if (e.statusCode != 401) rethrow;
      // Refused: the sign-in is over, unless these were old tokens and newer
      // ones are saved (or are being saved) by another part of the app.
      if (await _readRefreshToken() == used) await Future<void>.delayed(_settle);
      final saved = await _readRefreshToken();
      if (saved != null && saved != used) return accessToken();
      if (saved != null) await _sessionEnded();
      return null;
    }
  }

  Future<String?> _readRefreshToken() async {
    try {
      return await _storage.read(key: _refreshKey);
    } catch (_) {
      throw const ContactsPlusException('Messages++ couldn’t read its Contacts++ sign-in yet. Try again.');
    }
  }

  /// Which sign-in this is; null when signed out. It changes each time
  /// someone signs in, not when the session is renewed.
  Future<String?> signInId() async =>
      await accessToken() == null ? null : await _read(_signInKey) ?? 'before-sign-ins-were-named';

  /// Whether Contacts++ ended the sign-in and nobody signed in again since.
  Future<bool> signInEnded() async => await _read(_endedKey) != null;

  /// True once for each time the sign-in was ended, to notify about it.
  Future<bool> takeSignInEndedNotice() async {
    if (await _read(_endedKey) != 'untold') return false;
    await _storage.write(key: _endedKey, value: 'told');
    return true;
  }

  Future<void> signOut() async {
    final token = await accessToken();
    if (token != null) {
      try {
        await api.post('/auth/logout', const {}, token: token);
      } catch (_) {
        // Signing out on the phone must always work.
      }
    }
    await clearSession();
  }

  Future<void> _endSession(String token) async {
    try {
      // Never with a renewed token: that is the new session's, not this one's.
      await api.post('/auth/logout', const {}, token: token, renew: false);
    } catch (_) {
      // It expires by itself.
    }
  }

  /// Signed out on purpose: nothing to warn about.
  Future<void> clearSession() async {
    await _storage.delete(key: _endedKey);
    await _wipe();
  }

  /// The server ended the sign-in: the phone says so (SignedOutBanner, and a
  /// notification from the background sender).
  Future<void> _sessionEnded() async {
    await _storage.write(key: _endedKey, value: 'untold');
    await _wipe();
  }

  Future<void> _wipe() async {
    await _storage.delete(key: _accessKey);
    await _storage.delete(key: _refreshKey);
    await _storage.delete(key: _scopesKey);
    await _storage.delete(key: _accountKey);
    await _storage.delete(key: _signInKey);
    _changes.add(null);
  }

  Future<void> _storeTokens(Map<dynamic, dynamic> tokens) async {
    // The refresh token first: stopped in between, the phone can still renew.
    await _storage.write(key: _refreshKey, value: '${tokens['refresh_token']}');
    await _storage.write(key: _accessKey, value: '${tokens['access_token']}');
  }

  Future<void> _clearPending() async {
    await _storage.delete(key: _pendingStateKey);
    await _storage.delete(key: _pendingVerifierKey);
    await _storage.delete(key: _pendingNumberTextsKey);
  }

  @visibleForTesting
  static String randomToken(int byteLength) {
    final random = Random.secure();
    return base64Url.encode(List<int>.generate(byteLength, (_) => random.nextInt(256))).replaceAll('=', '');
  }

  @visibleForTesting
  static String pkceChallenge(String verifier) =>
      base64Url.encode(sha256.convert(utf8.encode(verifier)).bytes).replaceAll('=', '');

  @visibleForTesting
  static bool constantTimeEquals(String left, String right) {
    final a = utf8.encode(left), b = utf8.encode(right);
    var difference = a.length ^ b.length;
    for (var i = 0; i < max(a.length, b.length); i++) {
      difference |= (i < a.length ? a[i] : 0) ^ (i < b.length ? b[i] : 0);
    }
    return difference == 0;
  }
}

/// Values every campaign message can use while signed in:
/// {invite_link} is the member's Contacts++ link (their profile when they
/// have a username), so a group text can invite people to Contacts++.
Future<Map<String, String>> contactsPlusSharedValues(ContactsPlusAuth auth) async {
  final account = await auth.account();
  if (account == null) return const {};
  final username = account.username;
  return {
    'invite_link': username == null || username.isEmpty
        ? ContactsPlusConfig.contactsWeb
        : '${ContactsPlusConfig.contactsWeb}/@$username',
  };
}
