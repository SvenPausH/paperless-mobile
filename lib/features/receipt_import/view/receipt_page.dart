import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:paperless_mobile/features/receipt_import/model/receipt_document.dart';
import 'package:paperless_mobile/features/receipt_import/service/receipt_downloader.dart';
import 'package:paperless_mobile/features/receipt_import/service/receipt_page_scripts.dart';
import 'package:paperless_mobile/features/receipt_import/service/receipt_url.dart';
import 'package:paperless_mobile/generated/l10n/app_localizations.dart';
import 'package:paperless_mobile/helpers/message_helpers.dart';
import 'package:pdf/pdf.dart';
import 'package:printing/printing.dart';
import 'package:uuid/uuid.dart';
import 'package:webview_flutter/webview_flutter.dart';

/// Opens the website of a digital receipt and pops with a [ReceiptDocument].
///
/// There is no common format for the pages behind the QR codes: Some point
/// directly to a PDF, some offer it as a download and some only show the
/// receipt. Downloads are therefore intercepted, everything else can be saved
/// as a PDF by the user.
class ReceiptPage extends StatefulWidget {
  final Uri url;

  const ReceiptPage({super.key, required this.url});

  @override
  State<ReceiptPage> createState() => _ReceiptPageState();
}

class _ReceiptPageState extends State<ReceiptPage> {
  static const _requestTimeout = Duration(seconds: 30);

  /// Maximum time between a navigation and the download it results in.
  static const _downloadDetectionWindow = Duration(seconds: 15);

  final _controller = WebViewController();
  final _downloader = ReceiptDownloader();

  /// Pending requests to the page, see [receiptChannelName].
  final Map<String, Completer<String>> _pageRequests = {};

  /// Addresses which turned out to be regular web pages.
  final Set<Uri> _webPages = {};

  Uri? _lastNavigation;
  DateTime _lastNavigationAt = DateTime.now();

  late String _host = widget.url.host;
  int _progress = 0;
  bool _isBusy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_initialize());
  }

  @override
  void dispose() {
    _downloader.close();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isLoading = _isBusy || _progress < 100;
    return Scaffold(
      appBar: AppBar(
        title: Text(_host, overflow: TextOverflow.ellipsis),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(4),
          child: isLoading
              ? LinearProgressIndicator(value: _isBusy ? null : _progress / 100)
              : const SizedBox(height: 4),
        ),
      ),
      body: AbsorbPointer(
        absorbing: _isBusy,
        child: WebViewWidget(controller: _controller),
      ),
      bottomNavigationBar: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                S.of(context)!.receiptPageHint,
                style: Theme.of(context).textTheme.bodySmall,
                textAlign: TextAlign.center,
              ),
              const SizedBox(height: 8),
              FilledButton.icon(
                onPressed: isLoading ? null : () => _import(_saveCurrentPage),
                icon: const Icon(Icons.picture_as_pdf_outlined),
                label: Text(S.of(context)!.saveReceiptPageAsPdf),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _initialize() async {
    await _controller.setJavaScriptMode(JavaScriptMode.unrestricted);
    await _controller.addJavaScriptChannel(
      receiptChannelName,
      onMessageReceived: (message) => _onPageMessage(message.message),
    );
    await _controller.setNavigationDelegate(
      NavigationDelegate(
        onNavigationRequest: _onNavigationRequest,
        onPageStarted: (_) => _keepGeneratedFiles(),
        onPageFinished: (_) => _keepGeneratedFiles(),
        onProgress: (progress) {
          if (mounted) setState(() => _progress = progress);
        },
        onUrlChange: (change) {
          final host = Uri.tryParse(change.url ?? '')?.host ?? '';
          if (mounted && host.isNotEmpty) setState(() => _host = host);
        },
      ),
    );
    if (!mounted) return;
    if (hasDocumentExtension(widget.url)) {
      await _import(() => _download(widget.url));
    } else {
      await _open(widget.url);
    }
  }

  Future<void> _open(Uri url) {
    _rememberNavigation(url);
    return _controller.loadRequest(url);
  }

  void _keepGeneratedFiles() {
    unawaited(_controller.runJavaScript(keepGeneratedFilesScript));
  }

  // -----------------------------------------------------------------------
  // Download detection
  // -----------------------------------------------------------------------

  void _rememberNavigation(Uri url) {
    _lastNavigation = url;
    _lastNavigationAt = DateTime.now();
  }

  /// On Android, the web view does not tell downloads and navigations apart.
  /// If a page can not be displayed but has to be downloaded, the very same
  /// address is requested a second time.
  bool _isDownload(Uri url) {
    return defaultTargetPlatform == TargetPlatform.android &&
        _normalize(url) == _normalize(_lastNavigation) &&
        DateTime.now().difference(_lastNavigationAt) < _downloadDetectionWindow;
  }

  /// The web view adds the missing slash to addresses like `https://shop.com`.
  Uri? _normalize(Uri? url) {
    return url != null && url.path.isEmpty ? url.replace(path: '/') : url;
  }

  NavigationDecision _onNavigationRequest(NavigationRequest request) {
    if (!request.isMainFrame) return NavigationDecision.navigate;
    final url = Uri.tryParse(request.url);
    if (url == null) return NavigationDecision.prevent;

    switch (url.scheme) {
      case 'about':
        return NavigationDecision.navigate;
      case 'blob' || 'data':
        unawaited(_import(() => _readFromPage(url)));
        return NavigationDecision.prevent;
      case 'http' || 'https':
        final isKnownPage = _webPages.contains(url);
        if (_isDownload(url) || (hasDocumentExtension(url) && !isKnownPage)) {
          unawaited(_import(() => _download(url)));
          return NavigationDecision.prevent;
        }
        _rememberNavigation(url);
        return NavigationDecision.navigate;
      default:
        // Do not let the page open other apps.
        return NavigationDecision.prevent;
    }
  }

  // -----------------------------------------------------------------------
  // Import
  // -----------------------------------------------------------------------

  /// Runs [load] and closes the page with the resulting document.
  ///
  /// [load] may return `null` if there is nothing to import, but also no
  /// reason to show an error.
  Future<void> _import(Future<ReceiptDocument?> Function() load) async {
    if (_isBusy || !mounted) return;
    setState(() => _isBusy = true);
    ReceiptDocument? document;
    try {
      document = await load();
    } catch (error, stackTrace) {
      if (mounted) {
        showLocalizedError(
          context,
          S.of(context)!.receiptCouldNotBeImported,
          stackTrace,
        );
      }
    }
    if (!mounted) return;
    setState(() => _isBusy = false);
    if (document != null) Navigator.of(context).pop(document);
  }

  Future<ReceiptDocument?> _download(Uri url) async {
    final currentUrl = Uri.tryParse(await _controller.currentUrl() ?? '');
    // Cookies must only be sent to the site they belong to.
    final cookies = currentUrl != null && currentUrl.host == url.host
        ? (await _readPageInfo())?.cookies
        : null;
    final document = await _downloader.download(
      url,
      userAgent: await _controller.getUserAgent(),
      cookies: cookies,
    );
    if (document != null) return document;

    // The page may have access to cookies which are hidden from the app.
    if (currentUrl != null && currentUrl.host == url.host) {
      try {
        return await _readFromPage(url);
      } on Exception catch (_) {
        // Not accessible for the page either.
      }
    }

    if (!mounted) return null;
    if (_webPages.add(url)) {
      // Not a document, so let the user have a look at it.
      await _open(url);
      return null;
    }
    throw const FormatException('Not a supported document.');
  }

  Future<ReceiptDocument> _readFromPage(Uri url) async {
    final content = await _requestFromPage(
      (id) => readFileScript(id, url.toString()),
    );
    final document = ReceiptDocument.fromBytes(base64Decode(content));
    if (document == null) {
      throw const FormatException('Not a supported document.');
    }
    return document;
  }

  Future<ReceiptDocument?> _saveCurrentPage() async {
    final currentUrl = await _controller.currentUrl();
    final pageInfo = await _readPageInfo();
    final contentType = pageInfo?.contentType ?? 'text/html';
    if (currentUrl != null && !contentType.contains('html')) {
      // The web view of iOS displays PDFs and images on its own.
      return _download(Uri.parse(currentUrl));
    }

    final html = await _requestFromPage(pageSnapshotScript);
    // The only way to create a PDF from a web page with the existing
    // dependencies. The margins are part of the snapshot.
    // ignore: deprecated_member_use
    final bytes = await Printing.convertHtml(
      html: html,
      baseUrl: currentUrl,
      format: const PdfPageFormat(
        21.0 * PdfPageFormat.cm,
        29.7 * PdfPageFormat.cm,
      ),
    ).timeout(_requestTimeout);
    return ReceiptDocument.fromBytes(bytes);
  }

  // -----------------------------------------------------------------------
  // Communication with the page
  // -----------------------------------------------------------------------

  Future<({String contentType, String cookies})?> _readPageInfo() async {
    try {
      final info = jsonDecode(await _requestFromPage(pageInfoScript)) as Map;
      return (
        contentType: info['contentType'] as String,
        cookies: info['cookies'] as String,
      );
    } on Exception catch (_) {
      return null;
    }
  }

  Future<String> _requestFromPage(String Function(String id) script) async {
    // Not predictable, so that the page itself can not answer the request.
    final id = const Uuid().v4();
    final completer = Completer<String>();
    _pageRequests[id] = completer;
    // The page may respond with an error before the future is awaited below.
    completer.future.ignore();
    try {
      await _controller.runJavaScript(script(id));
      return await completer.future.timeout(_requestTimeout);
    } finally {
      _pageRequests.remove(id);
    }
  }

  void _onPageMessage(String message) {
    final Object? response;
    try {
      response = jsonDecode(message);
    } on FormatException {
      return;
    }
    if (response is! Map) return;
    final request = _pageRequests[response['id']];
    if (request == null || request.isCompleted) return;
    final result = response['result'];
    if (result is String) {
      request.complete(result);
    } else {
      request.completeError(Exception(response['error']));
    }
  }
}
