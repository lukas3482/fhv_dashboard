import 'dart:async';
import 'dart:io' as io;

import 'package:cookie_jar/cookie_jar.dart';
import 'package:dio/dio.dart';
import 'package:dio_cookie_manager/dio_cookie_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart' as iaw;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import 'background_service.dart';
import 'grades_service.dart';
import 'profile_service.dart';

/// Authentication against a5.fhv.at.
///
/// The classic username/password form (LoginHandler) is no longer accepted by
/// the server. Login now runs through SSO: a5.fhv.at -> login.fhv.at
/// (Shibboleth, OIDC) -> Microsoft Entra ID. That flow is completed inside a
/// WebView; afterwards the a5.fhv.at session cookies are copied from the
/// WebView cookie store into the Dio cookie jar used by all services.
class AuthService {
  static const ssoStartUrl = 'https://a5.fhv.at/sso/login?id=1';
  static const _a5Origin = 'https://a5.fhv.at/';
  static const _sessionCheckUrl = 'https://a5.fhv.at/de/noten.php';
  static const _ssoFlagKey = 'sso_logged_in';
  static const _silentReloginTimeout = Duration(seconds: 20);

  static final AuthService _instance = AuthService._internal();
  factory AuthService() => _instance;
  AuthService._internal();

  late Dio _dio;
  late PersistCookieJar _cookieJar;
  final _storage = const FlutterSecureStorage();

  bool _initialized = false;
  bool _isLoggedIn = false;
  bool get isLoggedIn => _isLoggedIn;

  Future<bool>? _reloginInFlight;

  Future<void> init() async {
    if (_initialized) return;
    final dir = await getApplicationDocumentsDirectory();
    _cookieJar = PersistCookieJar(
      ignoreExpires: false,
      storage: FileStorage('${dir.path}/.cookies/'),
    );
    _dio = Dio(
      BaseOptions(
        followRedirects: false,
        validateStatus: (status) => status != null && status < 500,
      ),
    );
    _dio.interceptors.add(CookieManager(_cookieJar));
    _initialized = true;
  }

  /// Returns true if the given WebView URL means the SSO round trip has
  /// finished and we are back on a5.fhv.at outside of the /sso/ endpoints.
  static bool isSsoCompleteUrl(Uri? url) {
    if (url == null) return false;
    return url.host == 'a5.fhv.at' && !url.path.startsWith('/sso');
  }

  /// Copies the a5.fhv.at cookies from the WebView cookie store into the Dio
  /// cookie jar and verifies the session. Call after the SSO flow landed on
  /// a5.fhv.at.
  Future<bool> completeSsoLogin() async {
    await init();
    await _importWebViewCookies();
    _isLoggedIn = await checkSession();
    if (_isLoggedIn) {
      await _storage.write(key: _ssoFlagKey, value: '1');
    }
    return _isLoggedIn;
  }

  Future<void> _importWebViewCookies() async {
    final webCookies = await iaw.CookieManager.instance().getCookies(
      url: iaw.WebUri(_a5Origin),
    );
    final cookies = webCookies
        .where((c) => c.value != null)
        .map(
          (c) => io.Cookie(c.name, c.value.toString())
            ..path = '/'
            ..secure = true
            ..httpOnly = true,
        )
        .toList();
    if (cookies.isEmpty) return;
    await _cookieJar.saveFromResponse(Uri.parse(_a5Origin), cookies);
  }

  Future<bool> checkSession() async {
    await init();
    try {
      final response = await _dio.get(
        _sessionCheckUrl,
        options: Options(followRedirects: false, validateStatus: (_) => true),
      );
      final status = response.statusCode ?? 0;
      final location = response.headers.value('location') ?? '';
      _isLoggedIn =
          status == 200 ||
          ((status == 302 || status == 307) &&
              !location.toLowerCase().contains('login'));
      return _isLoggedIn;
    } catch (_) {
      _isLoggedIn = false;
      return false;
    }
  }

  Future<bool> hasCredentials() async {
    final flag = await _storage.read(key: _ssoFlagKey);
    return flag != null;
  }

  Future<bool> autoLogin() {
    return _reloginInFlight ??= _silentRelogin().whenComplete(
      () => _reloginInFlight = null,
    );
  }

  Future<bool> _silentRelogin() async {
    await init();
    if (!await hasCredentials()) return false;

    final done = Completer<bool>();
    iaw.HeadlessInAppWebView? webView;
    webView = iaw.HeadlessInAppWebView(
      initialUrlRequest: iaw.URLRequest(url: iaw.WebUri(ssoStartUrl)),
      onLoadStop: (controller, url) async {
        if (done.isCompleted || !isSsoCompleteUrl(url)) return;
        try {
          done.complete(await completeSsoLogin());
        } catch (e) {
          done.complete(false);
        }
      },
      onReceivedError: (controller, request, error) {
        if (request.isForMainFrame == true && !done.isCompleted) {
          done.complete(false);
        }
      },
    );

    try {
      await webView.run();
      return await done.future.timeout(
        _silentReloginTimeout,
        onTimeout: () => false,
      );
    } catch (e) {
      debugPrint('[AuthService] silent SSO relogin failed: $e');
      return false;
    } finally {
      await webView.dispose();
    }
  }

  Future<void> logout() async {
    _isLoggedIn = false;
    await _cookieJar.deleteAll();
    await _storage.deleteAll();
    try {
      await iaw.CookieManager.instance().deleteAllCookies();
    } catch (_) {}

    await GradesService().clearCache();
    await ProfileService().clearCache();
    await BackgroundService.cancel();
  }

  Dio get dio => _dio;

  Future<Response> authenticatedGet(String url) async {
    await init();
    var response = await _dio.get(url);
    if (response.statusCode != 200 && await hasCredentials()) {
      final reloggedIn = await autoLogin();
      if (reloggedIn) {
        response = await _dio.get(url);
      }
    }
    return response;
  }
}
