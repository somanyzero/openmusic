import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:easy_localization/easy_localization.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/soundcloud_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/spotify_account_connector.dart';
import 'package:owlsonic/core/services/connected_accounts/connectors/yandex_music_account_connector.dart';
import 'package:owlsonic/core/themes/app_theme.dart';
import 'package:owlsonic/layers/domain/entities/connected_accounts/connected_account_models.dart';
import 'package:owlsonic/layers/presentation/features/settings/ui/connected_accounts/connected_service_scope_sheet.dart'
    show connFigtreeStyle, connOutfitStyle;
import 'package:webview_flutter/webview_flutter.dart';

/// Authenticates the user with Spotify, Yandex Music, or SoundCloud locally on
/// the device:
/// - **macOS**: opens a real native AppKit `NSWindow` + `WKWebView` via
///   `owlsonic/native_web_auth` so keyboard input, email/Google/Apple buttons,
///   `window.open` OAuth popups, `Cmd+V`, and `HttpOnly` cookies work 100%
///   natively like Safari (avoiding Flutter macOS PlatformView focus bugs).
/// - **iOS / Android**: uses native mobile `WebViewWidget`.
class ConnectedAccountAuthSheet extends StatefulWidget {
  const ConnectedAccountAuthSheet({
    super.key,
    required this.provider,
  });

  final ConnectedMusicProvider provider;

  static const _macNativeAuthChannel = MethodChannel(
    'owlsonic/native_web_auth',
  );

  static bool get _usesMacNativeAuthWindow => !kIsWeb && Platform.isMacOS;

  static bool get supportsEmbeddedWebView =>
      !kIsWeb && (Platform.isIOS || Platform.isAndroid);

  static String initialAuthUrlFor(ConnectedMusicProvider provider) =>
      switch (provider) {
        ConnectedMusicProvider.spotify => SpotifyAccountConnector.webLoginUrl,
        ConnectedMusicProvider.yandexMusic =>
          YandexMusicAccountConnector.oauthAuthorizeUrl,
        ConnectedMusicProvider.soundcloud => 'https://soundcloud.com/signin',
      };

  static String dialogTitleFor(
    BuildContext context,
    ConnectedMusicProvider provider,
  ) => switch (provider) {
    ConnectedMusicProvider.spotify => context.tr(
      'connectedServices.connectSpotify',
    ),
    ConnectedMusicProvider.yandexMusic => context.tr(
      'connectedServices.connectYandex',
    ),
    ConnectedMusicProvider.soundcloud => context.tr(
      'connectedServices.connectSoundcloud',
    ),
  };

  /// Entry point called by `ConnectedServicesView`:
  /// - On macOS, Spotify & Yandex Music immediately open the native `NSWindow`
  ///   browser login (zero broken Flutter PlatformView!).
  /// - SoundCloud opens the lightweight choice sheet (profile `@handle` / URL
  ///   without password OR 1-click native browser sign-in).
  static Future<StoredServiceCredentials?> present(
    BuildContext context,
    ConnectedMusicProvider provider,
  ) async {
    if (_usesMacNativeAuthWindow &&
        provider != ConnectedMusicProvider.soundcloud) {
      return openMacNativeAuthWindow(
        provider: provider,
        title: dialogTitleFor(context, provider),
      );
    }
    return showDialog<StoredServiceCredentials>(
      context: context,
      builder: (_) => ConnectedAccountAuthSheet(provider: provider),
    );
  }

  static Future<StoredServiceCredentials?> openMacNativeAuthWindow({
    required ConnectedMusicProvider provider,
    required String title,
  }) async {
    try {
      final result = await _macNativeAuthChannel
          .invokeMapMethod<String, dynamic>('authenticate', {
            'provider': provider.apiKey,
            'url': initialAuthUrlFor(provider),
            'title': title,
          });
      if (result == null) return null;
      final secret = (result['secret'] as String?)?.trim();
      if (secret == null || secret.isEmpty) return null;
      final secondary = (result['secondarySecret'] as String?)?.trim();
      return StoredServiceCredentials(
        provider: provider,
        secret: secret,
        secondarySecret: secondary?.isEmpty == true ? null : secondary,
      );
    } catch (_) {
      return null;
    }
  }

  static String? extractYandexTokenFromUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null) return null;
    if (uri.fragment.contains('access_token=')) {
      final params = Uri.splitQueryString(uri.fragment);
      final token = params['access_token'];
      if (token != null && token.isNotEmpty) return token;
    }
    final qToken = uri.queryParameters['access_token'];
    if (qToken != null && qToken.isNotEmpty) return qToken;
    return null;
  }

  @override
  State<ConnectedAccountAuthSheet> createState() =>
      _ConnectedAccountAuthSheetState();
}

class _ConnectedAccountAuthSheetState extends State<ConnectedAccountAuthSheet> {
  WebViewController? _webController;
  final _manualController = TextEditingController();
  Timer? _pollTimer;
  bool _useManualTab = false;
  bool _pageLoading = true;
  bool _launchingNativeWindow = false;
  bool _completed = false;
  String? _errorText;

  @override
  void initState() {
    super.initState();
    if (widget.provider == ConnectedMusicProvider.soundcloud ||
        !ConnectedAccountAuthSheet.supportsEmbeddedWebView) {
      _useManualTab = true;
    } else {
      _initMobileWebView();
    }
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _manualController.dispose();
    super.dispose();
  }

  Future<void> _initMobileWebView() async {
    if (!ConnectedAccountAuthSheet.supportsEmbeddedWebView) return;
    final cookieManager = WebViewCookieManager();
    await cookieManager.clearCookies();

    final initialUrl = ConnectedAccountAuthSheet.initialAuthUrlFor(
      widget.provider,
    );

    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setUserAgent(
        'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) '
        'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 Mobile/15E148 Safari/604.1',
      )
      ..setNavigationDelegate(
        NavigationDelegate(
          onPageStarted: (url) {
            if (mounted) setState(() => _pageLoading = true);
            _inspectUrl(url);
          },
          onUrlChange: (change) {
            if (change.url != null) _inspectUrl(change.url!);
          },
          onNavigationRequest: (request) {
            if (_inspectUrl(request.url)) {
              return NavigationDecision.prevent;
            }
            return NavigationDecision.navigate;
          },
          onPageFinished: (url) {
            if (mounted) setState(() => _pageLoading = false);
            _inspectUrl(url);
            unawaited(_probeSessionInMobileWebView(url));
          },
        ),
      );

    await controller.loadRequest(Uri.parse(initialUrl));
    if (!mounted) return;
    setState(() => _webController = controller);

    _pollTimer?.cancel();
    _pollTimer = Timer.periodic(const Duration(milliseconds: 1400), (_) async {
      if (_completed || !mounted || _useManualTab) return;
      final currentUrl = await controller.currentUrl();
      if (currentUrl != null) {
        if (_inspectUrl(currentUrl)) return;
        await _probeSessionInMobileWebView(currentUrl);
      }
    });
  }

  bool _inspectUrl(String url) {
    if (_completed) return true;
    if (widget.provider == ConnectedMusicProvider.yandexMusic) {
      final token = ConnectedAccountAuthSheet.extractYandexTokenFromUrl(url);
      if (token != null && token.isNotEmpty) {
        _finish(
          StoredServiceCredentials(
            provider: ConnectedMusicProvider.yandexMusic,
            secret: token,
          ),
        );
        return true;
      }
    }
    return false;
  }

  Future<void> _probeSessionInMobileWebView(String url) async {
    if (_completed || _webController == null) return;
    final uri = Uri.tryParse(url);
    if (uri == null) return;

    try {
      if (widget.provider == ConnectedMusicProvider.spotify &&
          uri.host.contains('open.spotify.com')) {
        final raw = await _webController!.runJavaScriptReturningResult('''
          (function() {
            const el = document.getElementById('session');
            if (el && el.textContent) {
              try {
                const s = JSON.parse(el.textContent);
                if (s && s.accessToken && s.isAnonymous === false) {
                  return JSON.stringify({t: s.accessToken});
                }
              } catch (_) {}
            }
            return '';
          })()
        ''');
        final parsed = _unwrapJsString(raw);
        if (parsed.isNotEmpty) {
          final decoded = jsonDecode(parsed);
          if (decoded is Map && decoded['t'] is String) {
            final accessToken = (decoded['t'] as String).trim();
            if (accessToken.isNotEmpty) {
              _finish(
                StoredServiceCredentials(
                  provider: ConnectedMusicProvider.spotify,
                  secret: accessToken,
                ),
              );
              return;
            }
          }
        }
      } else if (widget.provider == ConnectedMusicProvider.soundcloud &&
          uri.host.contains('soundcloud.com') &&
          !uri.path.startsWith('/signin')) {
        final rawCookies = await _webController!.runJavaScriptReturningResult(
          'document.cookie',
        );
        final cookieStr = _unwrapJsString(rawCookies);
        for (final part in cookieStr.split(';')) {
          final trimmed = part.trim();
          if (trimmed.startsWith('oauth_token=')) {
            final token = Uri.decodeComponent(
              trimmed.substring('oauth_token='.length),
            ).trim();
            if (token.isNotEmpty) {
              _finish(
                StoredServiceCredentials(
                  provider: ConnectedMusicProvider.soundcloud,
                  secret: token,
                ),
              );
              return;
            }
          }
        }
      }
    } catch (_) {}
  }

  String _unwrapJsString(Object? raw) {
    if (raw == null) return '';
    var s = raw.toString().trim();
    if (s == 'null' || s == 'undefined') return '';
    if (s.length >= 2 && s.startsWith('"') && s.endsWith('"')) {
      try {
        final decoded = jsonDecode(s);
        if (decoded is String) return decoded;
      } catch (_) {
        s = s.substring(1, s.length - 1);
      }
    }
    return s;
  }

  void _finish(StoredServiceCredentials creds) {
    if (_completed) return;
    _completed = true;
    _pollTimer?.cancel();
    if (mounted) Navigator.of(context).pop(creds);
  }

  Future<void> _openMacBrowserLogin() async {
    if (_launchingNativeWindow) return;
    setState(() => _launchingNativeWindow = true);
    final title = ConnectedAccountAuthSheet.dialogTitleFor(
      context,
      widget.provider,
    );
    final creds = await ConnectedAccountAuthSheet.openMacNativeAuthWindow(
      provider: widget.provider,
      title: title,
    );
    if (!mounted) return;
    setState(() => _launchingNativeWindow = false);
    if (creds != null) {
      _finish(creds);
    }
  }

  void _submitManual() {
    final value = _manualController.text.trim();
    if (value.isEmpty) {
      setState(() => _errorText = context.tr('connectedServices.invalidInput'));
      return;
    }
    if (widget.provider == ConnectedMusicProvider.soundcloud) {
      try {
        final normalized = SoundcloudAccountConnector.normalizeProfileUrl(value);
        _finish(
          StoredServiceCredentials(
            provider: ConnectedMusicProvider.soundcloud,
            secret: normalized,
            isPublicLink: true,
          ),
        );
      } catch (_) {
        setState(
          () => _errorText = context.tr('connectedServices.invalidInput'),
        );
      }
      return;
    }

    if (widget.provider == ConnectedMusicProvider.yandexMusic) {
      final extracted =
          ConnectedAccountAuthSheet.extractYandexTokenFromUrl(value) ?? value;
      _finish(
        StoredServiceCredentials(
          provider: ConnectedMusicProvider.yandexMusic,
          secret: extracted,
        ),
      );
      return;
    }

    _finish(
      StoredServiceCredentials(
        provider: ConnectedMusicProvider.spotify,
        secret: value,
      ),
    );
  }

  void _switchMobileMode(bool manual) {
    if (_useManualTab == manual) return;
    setState(() {
      _useManualTab = manual;
      _errorText = null;
    });
    if (!manual && _webController == null) {
      unawaited(_initMobileWebView());
    }
  }

  @override
  Widget build(BuildContext context) {
    final canMobileWebView = ConnectedAccountAuthSheet.supportsEmbeddedWebView;
    final canMacNativeWindow =
        ConnectedAccountAuthSheet._usesMacNativeAuthWindow;
    final isSoundcloud = widget.provider == ConnectedMusicProvider.soundcloud;
    final title = ConnectedAccountAuthSheet.dialogTitleFor(
      context,
      widget.provider,
    );

    return Dialog(
      backgroundColor: AppColors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      shape: RoundedRectangleBorder(
        borderRadius: AppRadius.cardBR,
        side: const BorderSide(color: AppColors.border),
      ),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: 540,
          maxHeight: _useManualTab ? 440 : 680,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 16, 12, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          title,
                          style: connOutfitStyle(
                            fontSize: 18,
                            fontWeight: FontWeight.w700,
                            color: AppColors.text,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          context.tr('connectedServices.privacyLocalNotice'),
                          style: AppText.bodyS.copyWith(
                            color: AppColors.textSub,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close, color: AppColors.textSub),
                  ),
                ],
              ),
            ),
            if (isSoundcloud && canMobileWebView)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 20),
                child: Row(
                  children: [
                    _ModeTabChip(
                      label: context.tr('connectedServices.scModeLink'),
                      selected: _useManualTab,
                      onTap: () => _switchMobileMode(true),
                    ),
                    const SizedBox(width: 8),
                    _ModeTabChip(
                      label: context.tr('connectedServices.scModeBrowser'),
                      selected: !_useManualTab,
                      onTap: () => _switchMobileMode(false),
                    ),
                  ],
                ),
              ),
            const SizedBox(height: 10),
            const Divider(height: 1, color: AppColors.border),
            if (_useManualTab)
              Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      isSoundcloud
                          ? context.tr('connectedServices.scLinkHint')
                          : context.tr('connectedServices.tokenFallbackHint'),
                      style: AppText.bodyM,
                    ),
                    const SizedBox(height: 14),
                    TextField(
                      controller: _manualController,
                      autofocus: true,
                      style: AppText.bodyM.copyWith(color: AppColors.text),
                      onSubmitted: (_) => _submitManual(),
                      decoration: InputDecoration(
                        hintText: isSoundcloud
                            ? 'https://soundcloud.com/username  или  @username'
                            : 'OAuth / Access Token',
                        hintStyle: AppText.bodyM.copyWith(
                          color: AppColors.textSub,
                        ),
                        errorText: _errorText,
                        filled: true,
                        fillColor: AppColors.bg,
                        border: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: AppColors.border),
                        ),
                        enabledBorder: OutlineInputBorder(
                          borderRadius: BorderRadius.circular(10),
                          borderSide: const BorderSide(color: AppColors.border),
                        ),
                      ),
                    ),
                    const SizedBox(height: 16),
                    FilledButton(
                      onPressed: _submitManual,
                      style: FilledButton.styleFrom(
                        backgroundColor: AppColors.text,
                        foregroundColor: AppColors.bg,
                        minimumSize: const Size.fromHeight(44),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                        ),
                      ),
                      child: Text(
                        context.tr('connectedServices.continueBtn'),
                        style: connFigtreeStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 14,
                        ),
                      ),
                    ),
                    if (isSoundcloud && canMacNativeWindow) ...[
                      const SizedBox(height: 10),
                      OutlinedButton.icon(
                        onPressed: _launchingNativeWindow
                            ? null
                            : _openMacBrowserLogin,
                        style: OutlinedButton.styleFrom(
                          foregroundColor: AppColors.text,
                          side: const BorderSide(color: AppColors.borderAct),
                          minimumSize: const Size.fromHeight(42),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                        ),
                        icon: _launchingNativeWindow
                            ? const SizedBox(
                                width: 15,
                                height: 15,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.open_in_new_rounded, size: 17),
                        label: Text(
                          context.tr('connectedServices.scModeBrowser'),
                          style: connFigtreeStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 13.5,
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              )
            else
              Expanded(
                child: Stack(
                  children: [
                    if (_webController != null)
                      ClipRRect(
                        borderRadius: const BorderRadius.vertical(
                          bottom: Radius.circular(14),
                        ),
                        child: WebViewWidget(controller: _webController!),
                      ),
                    if (_pageLoading || _webController == null)
                      const Positioned(
                        top: 0,
                        left: 0,
                        right: 0,
                        child: LinearProgressIndicator(minHeight: 2),
                      ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _ModeTabChip extends StatelessWidget {
  const _ModeTabChip({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(AppRadius.pill),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? AppColors.surface2 : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.pill),
          border: Border.all(
            color: selected ? AppColors.borderAct : AppColors.border,
          ),
        ),
        child: Text(
          label,
          style: connFigtreeStyle(
            fontSize: 12,
            fontWeight: FontWeight.w600,
            color: selected ? AppColors.text : AppColors.textSub,
          ),
        ),
      ),
    );
  }
}
