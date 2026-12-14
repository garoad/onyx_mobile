// SPDX-License-Identifier: GPL-3.0-only
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import '../core/tone3000_bundle.dart';

class Tone3000DownloadResult {
  final String filename;
  final Uint8List bytes;

  const Tone3000DownloadResult({
    required this.filename,
    required this.bytes,
  });
}

class Tone3000Service {
  static bool _isTone3000Host(Uri uri) {
    final host = uri.host.toLowerCase();
    return host == 'tone3000.com' || host.endsWith('.tone3000.com');
  }

  Future<Tone3000DownloadResult> downloadUrl(
    String url, {
    String? suggestedName,
    String? cookie,
    String? userAgent,
  }) => _downloadUrlInternal(
    url,
    suggestedName: suggestedName,
    cookie: cookie,
    userAgent: userAgent,
    jsonDepth: 0,
  );

  Future<Tone3000DownloadResult> _downloadUrlInternal(
    String url, {
    String? suggestedName,
    String? cookie,
    String? userAgent,
    required int jsonDepth,
  }) async {
    var currentUri = Uri.tryParse(url);
    if (currentUri == null ||
        currentUri.scheme.toLowerCase() != 'https' ||
        currentUri.host.isEmpty) {
      throw const FormatException('HTTPS 다운로드 주소만 지원합니다.');
    }

    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 15);
    try {
      HttpClientResponse? response;
      for (var hop = 0; hop <= 5; hop++) {
        final request = await client
            .getUrl(currentUri)
            .timeout(const Duration(seconds: 15));
        request.followRedirects = false;
        if (userAgent != null && userAgent.isNotEmpty) {
          request.headers.set(HttpHeaders.userAgentHeader, userAgent);
        }
        if (cookie != null &&
            cookie.isNotEmpty &&
            _isTone3000Host(currentUri)) {
          request.headers.set(HttpHeaders.cookieHeader, cookie);
        }
        response = await request.close().timeout(const Duration(seconds: 30));

        if (const [301, 302, 303, 307, 308].contains(response.statusCode)) {
          final location = response.headers.value(HttpHeaders.locationHeader);
          await response.drain<void>();
          if (location == null || location.isEmpty || hop == 5) {
            throw StateError(
              '다운로드 리다이렉트를 따라갈 수 없습니다 (HTTP ${response.statusCode}).',
            );
          }
          final nextUri = currentUri.resolve(location);
          if (nextUri.scheme.toLowerCase() != 'https' ||
              nextUri.host.isEmpty) {
            throw const FormatException('안전하지 않은 다운로드 리다이렉트입니다.');
          }
          currentUri = nextUri;
          continue;
        }
        break;
      }

      final activeResponse = response!;
      if (activeResponse.statusCode < 200 || activeResponse.statusCode >= 300) {
        await activeResponse.drain<void>();
        throw StateError(
          '파일을 내려받을 수 없습니다 (HTTP ${activeResponse.statusCode}). Tone3000 로그인 상태를 확인해 주세요.',
        );
      }

      final contentLength = activeResponse.contentLength;
      if (contentLength > tone3000MaxDownloadBytes) {
        await activeResponse.drain<void>();
        throw const FormatException('16 MB 이하의 파일만 가져올 수 있습니다.');
      }

      final builder = BytesBuilder(copy: false);
      await for (final chunk in activeResponse.timeout(
        const Duration(seconds: 30),
      )) {
        if (builder.length + chunk.length > tone3000MaxDownloadBytes) {
          throw const FormatException('16 MB 이하의 파일만 가져올 수 있습니다.');
        }
        builder.add(chunk);
      }
      final bytes = builder.takeBytes();
      if (bytes.isEmpty) {
        throw const FormatException('다운로드한 파일이 비어 있습니다.');
      }

      final mime = activeResponse.headers.contentType?.mimeType.toLowerCase();
      if (mime == 'text/html' || mime == 'application/xhtml+xml') {
        throw StateError(
          '파일 대신 웹 페이지가 반환되었습니다. Tone3000에 로그인한 뒤 다시 시도해 주세요.',
        );
      }

      if (mime == 'application/json' && jsonDepth == 0) {
        try {
          final decoded = jsonDecode(utf8.decode(bytes));
          if (decoded is Map<String, dynamic>) {
            final nestedUrl = decoded['url'];
            if (nestedUrl is String && nestedUrl.isNotEmpty) {
              final nestedName = decoded['filename'];
              return _downloadUrlInternal(
                nestedUrl,
                suggestedName: nestedName is String && nestedName.isNotEmpty
                    ? nestedName
                    : suggestedName,
                cookie: cookie,
                userAgent: userAgent,
                jsonDepth: 1,
              );
            }
          }
        } catch (error) {
          if (error is FormatException || error is StateError) rethrow;
        }
      }

      final disposition = activeResponse.headers.value('content-disposition');
      final filename = inferFilenameFromDownload(
        suggested: suggestedName,
        contentDisposition: disposition,
        url: currentUri.toString(),
        bytes: bytes,
      );
      return Tone3000DownloadResult(filename: filename, bytes: bytes);
    } finally {
      client.close(force: true);
    }
  }

  Tone3000DownloadResult decodeDataUrlOrBase64({
    required String payload,
    required String filename,
  }) {
    var base64Text = payload.trim();
    if (base64Text.startsWith('data:')) {
      final comma = base64Text.indexOf(',');
      if (comma < 0) {
        throw const FormatException('잘못된 데이터 URL입니다.');
      }
      base64Text = base64Text.substring(comma + 1);
    }
    final Uint8List bytes;
    try {
      bytes = base64Decode(base64Text);
    } on FormatException {
      throw const FormatException('다운로드 데이터를 디코딩할 수 없습니다.');
    }
    if (bytes.isEmpty) {
      throw const FormatException('다운로드한 파일이 비어 있습니다.');
    }
    if (bytes.length > tone3000MaxDownloadBytes) {
      throw const FormatException('16 MB 이하의 파일만 가져올 수 있습니다.');
    }
    final resolved = inferFilenameFromDownload(
      suggested: filename,
      url: 'https://www.tone3000.com/',
      bytes: bytes,
    );
    return Tone3000DownloadResult(filename: resolved, bytes: bytes);
  }
}
