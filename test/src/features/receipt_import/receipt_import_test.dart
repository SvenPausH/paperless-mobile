import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:paperless_mobile/features/receipt_import/model/receipt_document.dart';
import 'package:paperless_mobile/features/receipt_import/processing/qr_code_decoder.dart';
import 'package:paperless_mobile/features/receipt_import/service/receipt_downloader.dart';
import 'package:paperless_mobile/features/receipt_import/service/receipt_url.dart';

class _FakeHttpClientAdapter implements HttpClientAdapter {
  final List<int> body;
  final int statusCode;
  RequestOptions? lastRequest;

  _FakeHttpClientAdapter(this.body, {this.statusCode = 200});

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    lastRequest = options;
    return ResponseBody.fromBytes(body, statusCode);
  }

  @override
  void close({bool force = false}) {}
}

Uint8List _bytes(String content) => Uint8List.fromList(latin1.encode(content));

void main() {
  group('parseReceiptUrl', () {
    test('accepts web addresses', () {
      expect(
        parseReceiptUrl(' https://bon.example.com/r/42?t=a\n'),
        Uri.parse('https://bon.example.com/r/42?t=a'),
      );
      expect(parseReceiptUrl('HTTP://EXAMPLE.COM/A')?.host, 'example.com');
    });

    test('rejects everything else', () {
      expect(parseReceiptUrl(''), isNull);
      expect(parseReceiptUrl('https://'), isNull);
      expect(parseReceiptUrl('javascript:alert(1)'), isNull);
      expect(parseReceiptUrl('file:///etc/hosts'), isNull);
      expect(parseReceiptUrl('WIFI:T:WPA;S:shop;P:secret;;'), isNull);
      // Signature data printed on German paper receipts.
      expect(
        parseReceiptUrl('V0;1;Kassenbeleg-V1;Beleg^1.99_0.00^1.99:Bar;42;7'),
        isNull,
      );
    });
  });

  test('hasDocumentExtension only considers the path', () {
    expect(hasDocumentExtension(Uri.parse('https://a.de/bon.PDF?x=1')), isTrue);
    expect(hasDocumentExtension(Uri.parse('https://a.de/?f=bon.pdf')), isFalse);
    expect(hasDocumentExtension(Uri.parse('https://a.de/bon')), isFalse);
  });

  test('detectDocumentExtension uses the content', () {
    expect(detectDocumentExtension(_bytes('%PDF-1.7')), '.pdf');
    expect(
      detectDocumentExtension(_bytes('\u00EF\u00BB\u00BF%PDF-1.4')),
      '.pdf',
    );
    expect(detectDocumentExtension(_bytes('\n%PDF-1.4')), '.pdf');
    expect(detectDocumentExtension(_bytes('\u0089PNG\r\n')), '.png');
    expect(detectDocumentExtension(_bytes('\u00FF\u00D8\u00FF\u00E0')), '.jpg');
    expect(detectDocumentExtension(_bytes('<html>%PDF-1.7')), isNull);
    expect(detectDocumentExtension(Uint8List(0)), isNull);
  });

  group('ReceiptDownloader', () {
    final url = Uri.parse('https://bon.example.com/r/42');

    test('returns documents', () async {
      final adapter = _FakeHttpClientAdapter(_bytes('%PDF-1.7'));
      final downloader = ReceiptDownloader(Dio()..httpClientAdapter = adapter);

      final document = await downloader.download(url, cookies: 'a=b');

      expect(document?.extension, '.pdf');
      expect(adapter.lastRequest?.headers['cookie'], 'a=b');
    });

    test('ignores web pages and errors', () async {
      for (final adapter in [
        _FakeHttpClientAdapter(_bytes('<html></html>')),
        _FakeHttpClientAdapter(_bytes('%PDF-1.7'), statusCode: 404),
      ]) {
        final downloader = ReceiptDownloader(
          Dio()..httpClientAdapter = adapter,
        );
        expect(await downloader.download(url), isNull);
      }
    });
  });

  test('extractChannel removes padding and other channels', () {
    final padded = Uint8List.fromList([1, 2, 0, 3, 4, 0]);
    expect(
      extractChannel(padded, width: 2, height: 2, bytesPerRow: 3),
      [1, 2, 3, 4],
    );
    final bgra = Uint8List.fromList([9, 1, 9, 9, 9, 2, 9, 9]);
    expect(
      extractChannel(
        bgra,
        width: 2,
        height: 1,
        bytesPerRow: 8,
        bytesPerPixel: 4,
        offset: 1,
      ),
      [1, 2],
    );
  });
}
