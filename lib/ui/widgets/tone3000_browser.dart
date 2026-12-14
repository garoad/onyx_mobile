import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';
import '../../core/tone3000_bundle.dart';
import '../../onyx_controller.dart';
import '../../services/tone3000_service.dart';
import '../theme.dart';
import '../widgets.dart';

const tone3000HomeUrl = 'https://www.tone3000.com/';

const String tone3000InterceptScript = r'''
(() => {
  if (window.__onyxTone3000Hooked) return;
  window.__onyxTone3000Hooked = true;

  const blobMap = new Map();
  const origCreateObjectURL = URL.createObjectURL.bind(URL);
  const origRevokeObjectURL = URL.revokeObjectURL.bind(URL);

  URL.createObjectURL = function(obj) {
    const url = origCreateObjectURL(obj);
    if (obj instanceof Blob) {
      blobMap.set(url, obj);
    }
    return url;
  };

  URL.revokeObjectURL = function(url) {
    setTimeout(() => blobMap.delete(url), 15000);
    return origRevokeObjectURL(url);
  };

  function post(payload) {
    if (window.OnyxTone3000 && typeof window.OnyxTone3000.postMessage === 'function') {
      window.OnyxTone3000.postMessage(JSON.stringify(payload));
    }
  }

  function sendBlob(blob, filename) {
    const reader = new FileReader();
    reader.onloadend = () => {
      if (typeof reader.result === 'string') {
        post({ type: 'file', name: filename || '', dataUrl: reader.result });
      }
    };
    reader.readAsDataURL(blob);
  }

  function isDownloadHref(href, hasDownloadAttr) {
    if (!href) return false;
    if (hasDownloadAttr) return true;
    const lower = href.toLowerCase();
    if (lower.startsWith('blob:') || lower.startsWith('data:')) return true;
    if (/\.(nam|namb|wav|zip|wave|cab|q18|ir|am3|am4)(\?|#|$)/i.test(lower)) return true;
    if (lower.includes('response-content-disposition')) return true;
    if (/\/api\/v1\/tones\/[^/]+\/download/i.test(lower)) return true;
    return false;
  }

  function handleDownload(href, filename) {
    if (!href) return;
    if (href.startsWith('blob:')) {
      const stored = blobMap.get(href);
      if (stored) {
        sendBlob(stored, filename);
        return;
      }
      fetch(href)
        .then((res) => res.blob())
        .then((blob) => sendBlob(blob, filename))
        .catch(() => post({ type: 'error', message: '브라우저 Blob 파일을 읽을 수 없습니다.' }));
      return;
    }
    if (href.startsWith('data:')) {
      post({ type: 'file', name: filename || '', dataUrl: href });
      return;
    }
    post({
      type: 'url',
      url: href,
      name: filename || '',
      cookie: document.cookie || ''
    });
  }

  const origAnchorClick = HTMLAnchorElement.prototype.click;
  HTMLAnchorElement.prototype.click = function() {
    const href = this.href || this.getAttribute('href') || '';
    if (isDownloadHref(href, this.hasAttribute('download'))) {
      handleDownload(href, this.download || '');
      return;
    }
    return origAnchorClick.apply(this, arguments);
  };

  document.addEventListener('click', (event) => {
    const target = event.target;
    if (!target || typeof target.closest !== 'function') return;
    const anchor = target.closest('a');
    if (!anchor) return;
    const href = anchor.href || anchor.getAttribute('href') || '';
    if (isDownloadHref(href, anchor.hasAttribute('download'))) {
      event.preventDefault();
      event.stopPropagation();
      handleDownload(href, anchor.download || '');
    }
  }, true);

  const origOpen = window.open;
  window.open = function(url) {
    if (typeof url === 'string' && url.length > 0) {
      let resolved = url;
      try { resolved = new URL(url, window.location.href).href; } catch (_) {}
      if (isDownloadHref(resolved, false)) {
        handleDownload(resolved, '');
        return null;
      }
      window.location.href = resolved;
      return null;
    }
    return origOpen ? origOpen.apply(window, arguments) : null;
  };
})();
''';

List<Tone3000Entry> _extractBundle((Uint8List, String) input) =>
    extractTone3000Bundle(input.$1, input.$2);

class Tone3000Browser extends StatefulWidget {
  final OnyxController controller;
  final void Function(ToneFileKind kind) onOpenInFiles;
  final Tone3000Service? service;
  final Widget Function(
    BuildContext context,
    Future<void> Function(Uint8List bytes, String filename) onFileReceived,
  )?
  webViewOverride;

  const Tone3000Browser({
    super.key,
    required this.controller,
    required this.onOpenInFiles,
    this.service,
    this.webViewOverride,
  });

  @override
  State<Tone3000Browser> createState() => _Tone3000BrowserState();
}

class _Tone3000BrowserState extends State<Tone3000Browser> {
  late final Tone3000Service _service;
  WebViewController? _webController;
  bool _webSupported = true;
  bool _canGoBack = false;
  bool _canGoForward = false;
  bool _showHint = true;
  bool _downloading = false;
  double _loadingProgress = 0;
  String _currentUrl = tone3000HomeUrl;
  String? _userAgent;
  String? _pageError;

  @override
  void initState() {
    super.initState();
    _service = widget.service ?? Tone3000Service();
    if (widget.webViewOverride == null) {
      _initWebView();
    }
  }

  void _initWebView() {
    try {
      final controller = WebViewController()
        ..setJavaScriptMode(JavaScriptMode.unrestricted)
        ..addJavaScriptChannel(
          'OnyxTone3000',
          onMessageReceived: (message) {
            unawaited(_handleJsMessage(message.message));
          },
        )
        ..setNavigationDelegate(
          NavigationDelegate(
            onProgress: (progress) {
              if (!mounted) return;
              setState(() {
                _loadingProgress = progress / 100.0;
              });
            },
            onPageStarted: (url) {
              if (!mounted) return;
              setState(() {
                _currentUrl = url;
                _pageError = null;
              });
              unawaited(_syncNavState());
            },
            onPageFinished: (url) {
              if (!mounted) return;
              setState(() {
                _currentUrl = url;
                _loadingProgress = 1.0;
              });
              unawaited(_injectHook());
              unawaited(_syncNavState());
            },
            onWebResourceError: (error) {
              if (!mounted || error.isForMainFrame != true) return;
              setState(() {
                _pageError = error.description.isEmpty
                    ? '페이지를 불러올 수 없습니다.'
                    : error.description;
                _loadingProgress = 1.0;
              });
            },
            onNavigationRequest: (request) {
              if (isTone3000DownloadUrl(request.url)) {
                unawaited(_downloadFromUrl(request.url));
                return NavigationDecision.prevent;
              }
              return NavigationDecision.navigate;
            },
          ),
        )
        ..loadRequest(Uri.parse(tone3000HomeUrl));
      _webController = controller;
    } catch (_) {
      _webController = null;
      _webSupported = false;
    }
  }

  String? _unquoteJsString(Object? value) {
    if (value is! String || value.isEmpty || value == 'null') return null;
    if (value.startsWith('"') && value.endsWith('"')) {
      try {
        final decoded = jsonDecode(value);
        if (decoded is String && decoded.isNotEmpty) return decoded;
      } catch (_) {}
    }
    return value;
  }

  Future<void> _injectHook() async {
    final web = _webController;
    if (web == null) return;
    try {
      await web.runJavaScript(tone3000InterceptScript);
      if (_userAgent == null) {
        final result = await web.runJavaScriptReturningResult(
          'window.navigator.userAgent',
        );
        _userAgent = _unquoteJsString(result);
      }
    } catch (_) {
      // Ignore transient JS errors during navigation.
    }
  }

  Future<void> _syncNavState() async {
    final web = _webController;
    if (web == null) return;
    try {
      final back = await web.canGoBack();
      final forward = await web.canGoForward();
      if (!mounted) return;
      setState(() {
        _canGoBack = back;
        _canGoForward = forward;
      });
    } catch (_) {}
  }

  Future<void> _handleJsMessage(String raw) async {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      final type = decoded['type'];
      if (type == 'url') {
        final url = decoded['url'];
        if (url is String && url.isNotEmpty) {
          await _downloadFromUrl(
            url,
            suggestedName: decoded['name'] as String?,
            cookie: decoded['cookie'] as String?,
          );
        }
      } else if (type == 'file') {
        final dataUrl = decoded['dataUrl'];
        final name = (decoded['name'] as String?) ?? '';
        if (dataUrl is String && dataUrl.isNotEmpty) {
          final result = _service.decodeDataUrlOrBase64(
            payload: dataUrl,
            filename: name,
          );
          await _handleDownloadedBytes(result.bytes, result.filename);
        }
      } else if (type == 'error') {
        final message = decoded['message'] as String? ?? '다운로드에 실패했습니다.';
        _showError(message);
      }
    } catch (error) {
      _showError(friendlyError(error));
    }
  }

  Future<void> _downloadFromUrl(
    String url, {
    String? suggestedName,
    String? cookie,
  }) async {
    if (_downloading) {
      _showError('다른 파일을 내려받는 중입니다. 잠시 후 다시 시도해 주세요.');
      return;
    }
    setState(() => _downloading = true);
    try {
      String? resolvedCookie = cookie;
      if ((resolvedCookie == null || resolvedCookie.isEmpty) &&
          _webController != null) {
        try {
          final rawCookie = await _webController!.runJavaScriptReturningResult(
            'document.cookie',
          );
          resolvedCookie = _unquoteJsString(rawCookie);
        } catch (_) {}
      }
      final result = await _service.downloadUrl(
        url,
        suggestedName: suggestedName,
        cookie: resolvedCookie,
        userAgent: _userAgent,
      );
      if (!mounted) return;
      await _handleDownloadedBytes(result.bytes, result.filename);
    } catch (error) {
      _showError(friendlyError(error));
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
  }

  Future<void> _handleDownloadedBytes(Uint8List bytes, String filename) async {
    setState(() => _downloading = true);
    final List<Tone3000Entry> entries;
    try {
      entries = await compute(_extractBundle, (bytes, filename));
    } catch (error) {
      _showError(friendlyError(error));
      return;
    } finally {
      if (mounted) setState(() => _downloading = false);
    }
    if (!mounted) return;
    await _showImportSheet(entries);
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 5)),
    );
  }

  Future<void> _showImportSheet(List<Tone3000Entry> entries) async {
    final supportedCount = entries.where((entry) => entry.supported).length;
    final unsupportedCount = entries.length - supportedCount;

    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (sheetContext) => AnimatedBuilder(
        animation: widget.controller,
        builder: (sheetContext, _) {
          final controller = widget.controller;
          final maxHeight = MediaQuery.sizeOf(sheetContext).height * 0.78;
          return SafeArea(
            top: false,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxHeight: maxHeight),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Text(
                      'Tone3000 가져오기',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Text(
                      '총 ${entries.length}개 항목 · 호환 $supportedCount개'
                      '${unsupportedCount > 0 ? ' · 미지원 $unsupportedCount개' : ''}',
                      style: const TextStyle(
                        color: OnyxColors.muted,
                        fontSize: 12,
                      ),
                    ),
                    const SizedBox(height: 14),
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: entries.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 10),
                        itemBuilder: (context, index) => _EntryCard(
                          entry: entries[index],
                          controller: controller,
                          onSelect: (entry) {
                            _loadIntoController(entry);
                            Navigator.pop(sheetContext);
                            widget.onOpenInFiles(entry.kind);
                          },
                          onSaveToAmp: (entry) {
                            _loadIntoController(entry);
                            Navigator.pop(sheetContext);
                            widget.onOpenInFiles(entry.kind);
                            unawaited(
                              runAction(
                                this.context,
                                () => entry.kind == ToneFileKind.capture
                                    ? controller.uploadCapture(
                                        file: entry.soundFile,
                                      )
                                    : controller.uploadCabinet(
                                        file: entry.soundFile,
                                      ),
                              ),
                            );
                          },
                          onTryLiveCabinet: (entry) {
                            _loadIntoController(entry);
                            Navigator.pop(sheetContext);
                            widget.onOpenInFiles(entry.kind);
                            unawaited(
                              runAction(
                                this.context,
                                () => controller.uploadCabinet(
                                  temporary: true,
                                  file: entry.soundFile,
                                ),
                              ),
                            );
                          },
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      ),
    );
  }

  void _loadIntoController(Tone3000Entry entry) {
    final file = entry.soundFile;
    if (file == null) return;
    if (entry.kind == ToneFileKind.capture) {
      widget.controller.loadCaptureFile(file);
    } else {
      widget.controller.loadCabinetFile(file);
    }
  }

  String _hostLabel(String url) {
    final host = Uri.tryParse(url)?.host ?? '';
    return host.isEmpty ? 'tone3000.com' : host;
  }

  Future<void> _openExternal() async {
    final target = Uri.tryParse(_currentUrl) ?? Uri.parse(tone3000HomeUrl);
    if (!await launchUrl(target, mode: LaunchMode.externalApplication)) {
      _showError('외부 브라우저를 열 수 없습니다.');
    }
  }

  @override
  Widget build(BuildContext context) {
    final web = _webController;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
          decoration: const BoxDecoration(
            color: OnyxColors.surface,
            border: Border(
              top: BorderSide(color: OnyxColors.border),
              bottom: BorderSide(color: OnyxColors.border),
            ),
          ),
          child: Row(
            children: [
              _NavButton(
                tooltip: '뒤로',
                icon: Icons.arrow_back,
                onPressed: _canGoBack && web != null
                    ? () => unawaited(web.goBack())
                    : null,
              ),
              _NavButton(
                tooltip: '앞으로',
                icon: Icons.arrow_forward,
                onPressed: _canGoForward && web != null
                    ? () => unawaited(web.goForward())
                    : null,
              ),
              _NavButton(
                tooltip: '새로고침',
                icon: Icons.refresh,
                onPressed: web != null ? () => unawaited(web.reload()) : null,
              ),
              _NavButton(
                tooltip: 'Tone3000 홈',
                icon: Icons.home_outlined,
                onPressed: web != null
                    ? () => unawaited(web.loadRequest(Uri.parse(tone3000HomeUrl)))
                    : null,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  _hostLabel(_currentUrl),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: OnyxColors.muted, fontSize: 11),
                ),
              ),
              _NavButton(
                tooltip: '외부 브라우저로 열기',
                icon: Icons.open_in_new,
                onPressed: () => unawaited(_openExternal()),
              ),
            ],
          ),
        ),
        if (_loadingProgress > 0 && _loadingProgress < 1.0)
          LinearProgressIndicator(value: _loadingProgress, minHeight: 2),
        if (_downloading)
          const LinearProgressIndicator(minHeight: 3),
        if (_showHint)
          Container(
            padding: const EdgeInsets.fromLTRB(14, 6, 6, 6),
            color: OnyxColors.elevated,
            child: Row(
              children: [
                const Icon(
                  Icons.info_outline,
                  size: 16,
                  color: OnyxColors.accent,
                ),
                const SizedBox(width: 8),
                const Expanded(
                  child: Text(
                    'A2 Lite .nam 또는 IR(.wav)을 다운로드하면 앱에서 바로 변환·전송할 수 있습니다.',
                    style: TextStyle(
                      color: OnyxColors.muted,
                      fontSize: 11,
                      height: 1.4,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '안내 닫기',
                  icon: const Icon(Icons.close, size: 16),
                  constraints: const BoxConstraints(
                    minWidth: 32,
                    minHeight: 32,
                  ),
                  padding: EdgeInsets.zero,
                  onPressed: () => setState(() => _showHint = false),
                ),
              ],
            ),
          ),
        Expanded(
          child: widget.webViewOverride != null
              ? widget.webViewOverride!(context, _handleDownloadedBytes)
              : !_webSupported || web == null
              ? Center(
                  child: Padding(
                    padding: const EdgeInsets.all(24),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.public,
                          size: 36,
                          color: OnyxColors.muted,
                        ),
                        const SizedBox(height: 12),
                        const Text(
                          '이 환경에서는 인앱 WebView를 사용할 수 없습니다.',
                          textAlign: TextAlign.center,
                          style: TextStyle(fontSize: 13),
                        ),
                        const SizedBox(height: 12),
                        OutlinedButton.icon(
                          onPressed: () => unawaited(_openExternal()),
                          icon: const Icon(Icons.open_in_new, size: 16),
                          label: const Text('외부 브라우저로 열기'),
                        ),
                      ],
                    ),
                  ),
                )
              : Stack(
                  children: [
                    WebViewWidget(controller: web),
                    if (_pageError != null)
                      Container(
                        color: OnyxColors.bg,
                        alignment: Alignment.center,
                        padding: const EdgeInsets.all(24),
                        child: Panel(
                          title: 'Tone3000 연결 오류',
                          icon: Icons.wifi_off,
                          children: [
                            Text(
                              _pageError!,
                              style: const TextStyle(
                                color: OnyxColors.muted,
                                fontSize: 12,
                                height: 1.5,
                              ),
                            ),
                            const SizedBox(height: 16),
                            Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              children: [
                                FilledButton.icon(
                                  onPressed: () {
                                    setState(() => _pageError = null);
                                    unawaited(web.reload());
                                  },
                                  icon: const Icon(Icons.refresh, size: 18),
                                  label: const Text('다시 시도'),
                                ),
                                OutlinedButton.icon(
                                  onPressed: () => unawaited(_openExternal()),
                                  icon: const Icon(Icons.open_in_new, size: 16),
                                  label: const Text('외부 브라우저'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}

class _NavButton extends StatelessWidget {
  final String tooltip;
  final IconData icon;
  final VoidCallback? onPressed;

  const _NavButton({
    required this.tooltip,
    required this.icon,
    required this.onPressed,
  });

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: tooltip,
    icon: Icon(icon, size: 19),
    constraints: const BoxConstraints(minWidth: 34, minHeight: 34),
    padding: EdgeInsets.zero,
    onPressed: onPressed,
  );
}

class _EntryCard extends StatelessWidget {
  final Tone3000Entry entry;
  final OnyxController controller;
  final void Function(Tone3000Entry) onSelect;
  final void Function(Tone3000Entry) onSaveToAmp;
  final void Function(Tone3000Entry) onTryLiveCabinet;

  const _EntryCard({
    required this.entry,
    required this.controller,
    required this.onSelect,
    required this.onSaveToAmp,
    required this.onTryLiveCabinet,
  });

  @override
  Widget build(BuildContext context) {
    final isCapture = entry.kind == ToneFileKind.capture;
    final free = isCapture
        ? controller.state?.freeCaptures
        : controller.state?.freeCabinets;
    final canSave =
        entry.supported &&
        controller.canEdit &&
        !controller.isDemo &&
        (free ?? 0) > 0;
    final canTryLive =
        entry.supported &&
        !isCapture &&
        controller.canEdit &&
        !controller.isDemo;

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: OnyxColors.elevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: entry.supported ? OnyxColors.border : OnyxColors.danger.withValues(alpha: .45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: (entry.supported ? OnyxColors.accent : OnyxColors.danger)
                      .withValues(alpha: .15),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Text(
                  isCapture ? 'NAM 캡처' : '캐비닛 IR',
                  style: TextStyle(
                    color: entry.supported ? OnyxColors.accent : OnyxColors.danger,
                    fontSize: 10,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  entry.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    fontWeight: FontWeight.w700,
                    fontSize: 13,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            entry.supported
                ? entry.soundFile!.description
                : (entry.error ?? '지원하지 않는 파일입니다.'),
            style: TextStyle(
              color: entry.supported ? OnyxColors.muted : OnyxColors.danger,
              fontSize: 11,
              height: 1.5,
            ),
          ),
          if (entry.supported) ...[
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                OutlinedButton(
                  onPressed: () => onSelect(entry),
                  child: const Text('선택해서 보기'),
                ),
                FilledButton(
                  onPressed: canSave ? () => onSaveToAmp(entry) : null,
                  child: const Text('기기에 저장'),
                ),
                if (!isCapture)
                  OutlinedButton(
                    onPressed: canTryLive ? () => onTryLiveCabinet(entry) : null,
                    child: const Text('임시 적용'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}
