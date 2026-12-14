// SPDX-License-Identifier: GPL-3.0-only
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'sound_files.dart';

enum ToneFileKind { capture, cabinet }

class Tone3000Entry {
  final String name;
  final ToneFileKind kind;
  final SoundFile? soundFile;
  final String? error;

  const Tone3000Entry({
    required this.name,
    required this.kind,
    this.soundFile,
    this.error,
  });

  bool get supported => soundFile != null;
}

const tone3000MaxDownloadBytes = 16 * 1024 * 1024;
const tone3000MaxZipExtractedBytes = 32 * 1024 * 1024;
const tone3000MaxZipEntries = 200;

const _captureExtensions = ['.nam', '.namb', '.wave', '.am3', '.am4'];
const _cabinetExtensions = ['.wav', '.cab', '.q18', '.ir'];
const _downloadExtensions = [
  ..._captureExtensions,
  ..._cabinetExtensions,
  '.zip',
];

bool isTone3000DownloadUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl);
  if (uri == null || (uri.scheme != 'http' && uri.scheme != 'https')) {
    return false;
  }
  final path = uri.path.toLowerCase();
  if (_downloadExtensions.any(path.endsWith)) return true;

  for (final key in [
    'response-content-disposition',
    'filename',
    'file',
    'download',
  ]) {
    final value = uri.queryParameters[key]?.toLowerCase();
    if (value == null || value.isEmpty) continue;
    if (value.contains('attachment') ||
        _downloadExtensions.any(value.contains)) {
      return true;
    }
  }

  final host = uri.host.toLowerCase();
  if ((host == 'tone3000.com' || host.endsWith('.tone3000.com')) &&
      path.contains('/download')) {
    return true;
  }
  return false;
}

String _sanitizeBasename(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  final slash = trimmed.lastIndexOf('/');
  final backslash = trimmed.lastIndexOf('\\');
  final cut = slash > backslash ? slash : backslash;
  final base = cut >= 0 ? trimmed.substring(cut + 1) : trimmed;
  final cleaned = base.replaceAll(RegExp(r'[\x00-\x1f:*?"<>|]'), '_').trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return '';
  return cleaned;
}

String? _filenameFromDisposition(String? header) {
  if (header == null || header.isEmpty) return null;
  final utf8Match = RegExp(
    r"filename\*\s*=\s*(?:UTF-8''|utf-8'')([^;\r\n]+)",
    caseSensitive: false,
  ).firstMatch(header);
  if (utf8Match != null) {
    final raw = utf8Match.group(1)!.trim().replaceAll('"', '');
    try {
      final decoded = _sanitizeBasename(Uri.decodeComponent(raw));
      if (decoded.isNotEmpty) return decoded;
    } catch (_) {
      final fallback = _sanitizeBasename(raw);
      if (fallback.isNotEmpty) return fallback;
    }
  }
  final quotedMatch = RegExp(
    r'filename\s*=\s*"([^"]+)"',
    caseSensitive: false,
  ).firstMatch(header);
  if (quotedMatch != null) {
    final cleaned = _sanitizeBasename(quotedMatch.group(1)!);
    if (cleaned.isNotEmpty) return cleaned;
  }
  final bareMatch = RegExp(
    r'filename\s*=\s*([^;\r\n]+)',
    caseSensitive: false,
  ).firstMatch(header);
  if (bareMatch != null) {
    final cleaned = _sanitizeBasename(bareMatch.group(1)!);
    if (cleaned.isNotEmpty) return cleaned;
  }
  return null;
}

String _magicFallbackFilename(Uint8List? bytes) {
  if (bytes != null && bytes.length >= 4) {
    if (bytes[0] == 0x50 &&
        bytes[1] == 0x4b &&
        bytes[2] == 0x03 &&
        bytes[3] == 0x04) {
      return 'tone3000.zip';
    }
    final magic = String.fromCharCodes(bytes.take(4));
    if (magic == 'RIFF') return 'tone3000.wav';
    if (magic == 'WAVE') return 'tone3000.wave';
  }
  if (bytes != null && _looksLikeJsonObject(bytes)) {
    return 'tone3000.nam';
  }
  return 'tone3000.nam';
}

bool _looksLikeJsonObject(Uint8List bytes) {
  var start = 0;
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    start = 3;
  }
  while (start < bytes.length &&
      (bytes[start] == 9 ||
          bytes[start] == 10 ||
          bytes[start] == 13 ||
          bytes[start] == 32)) {
    start++;
  }
  return start < bytes.length && bytes[start] == 123;
}

String inferFilenameFromDownload({
  String? suggested,
  String? contentDisposition,
  required String url,
  Uint8List? bytes,
}) {
  final fromDisposition = _filenameFromDisposition(contentDisposition);
  if (fromDisposition != null) return fromDisposition;

  if (suggested != null) {
    final cleaned = _sanitizeBasename(suggested);
    if (cleaned.isNotEmpty) return cleaned;
  }

  final uri = Uri.tryParse(url);
  if (uri != null && uri.pathSegments.isNotEmpty) {
    final last = _sanitizeBasename(uri.pathSegments.last);
    if (last.contains('.') && !last.endsWith('.')) {
      return last;
    }
  }

  return _magicFallbackFilename(bytes);
}

ToneFileKind? classifyToneFile(String filename, Uint8List bytes) {
  final lower = filename.toLowerCase();
  if (_captureExtensions.any(lower.endsWith)) return ToneFileKind.capture;
  if (_cabinetExtensions.any(lower.endsWith)) return ToneFileKind.cabinet;

  if (bytes.length >= 4) {
    final magic = String.fromCharCodes(bytes.take(4));
    if (magic == 'RIFF') return ToneFileKind.cabinet;
    if (magic == 'WAVE' || magic.startsWith('@M') || magic == 'NAM\u0000') {
      return ToneFileKind.capture;
    }
  }
  if (_looksLikeJsonObject(bytes) && (lower.endsWith('.json') || !lower.contains('.'))) {
    return ToneFileKind.capture;
  }
  return null;
}

bool _isZipBytes(Uint8List bytes, String filename) {
  if (filename.toLowerCase().endsWith('.zip')) return true;
  return bytes.length >= 4 &&
      bytes[0] == 0x50 &&
      bytes[1] == 0x4b &&
      bytes[2] == 0x03 &&
      bytes[3] == 0x04;
}

Tone3000Entry _parseEntry(String name, ToneFileKind kind, Uint8List bytes) {
  try {
    final soundFile = kind == ToneFileKind.capture
        ? readCapture(bytes, name)
        : readCabinet(bytes, name);
    return Tone3000Entry(name: name, kind: kind, soundFile: soundFile);
  } on FormatException catch (error) {
    return Tone3000Entry(name: name, kind: kind, error: error.message);
  }
}

List<Tone3000Entry> extractTone3000Bundle(Uint8List bytes, String filename) {
  if (bytes.isEmpty) {
    throw const FormatException('다운로드한 파일이 비어 있습니다.');
  }
  if (bytes.length > tone3000MaxDownloadBytes) {
    throw const FormatException('16 MB 이하의 파일만 가져올 수 있습니다.');
  }

  if (_isZipBytes(bytes, filename)) {
    final Archive archive;
    try {
      archive = ZipDecoder().decodeBytes(bytes);
    } catch (_) {
      throw const FormatException('ZIP 압축 파일을 읽을 수 없습니다.');
    }

    final entries = <Tone3000Entry>[];
    var fileCount = 0;
    var totalExtracted = 0;

    for (final item in archive) {
      if (!item.isFile) continue;
      final normalized = item.name.replaceAll('\\', '/');
      if (normalized.startsWith('__MACOSX/') ||
          normalized.contains('/__MACOSX/')) {
        continue;
      }
      final base = _sanitizeBasename(normalized);
      if (base.isEmpty || base.startsWith('.')) continue;

      fileCount++;
      if (fileCount > tone3000MaxZipEntries) {
        throw const FormatException('압축 파일에 포함된 항목이 너무 많습니다.');
      }

      final raw = item.content;
      final content = raw is Uint8List
          ? raw
          : Uint8List.fromList(List<int>.from(raw as List));
      if (content.length > tone3000MaxDownloadBytes) {
        throw const FormatException('압축 파일 내 16 MB를 초과하는 파일이 있습니다.');
      }
      totalExtracted += content.length;
      if (totalExtracted > tone3000MaxZipExtractedBytes) {
        throw const FormatException('압축 해제 크기가 32 MB 제한을 초과했습니다.');
      }
      if (content.isEmpty) continue;

      final kind = classifyToneFile(base, content);
      if (kind == null) continue;
      entries.add(_parseEntry(base, kind, content));
    }

    if (entries.isEmpty) {
      throw const FormatException('압축 파일에 지원하는 NAM 또는 IR 파일이 없습니다.');
    }

    entries.sort((a, b) {
      if (a.supported != b.supported) return a.supported ? -1 : 1;
      if (a.kind != b.kind) {
        return a.kind == ToneFileKind.capture ? -1 : 1;
      }
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return entries;
  }

  final cleanName = _sanitizeBasename(filename).isEmpty
      ? _magicFallbackFilename(bytes)
      : _sanitizeBasename(filename);
  final kind = classifyToneFile(cleanName, bytes);
  if (kind == null) {
    throw FormatException('지원하지 않는 파일 형식입니다: $cleanName');
  }
  return [_parseEntry(cleanName, kind, bytes)];
}
