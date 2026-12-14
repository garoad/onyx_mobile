import 'dart:convert';
import 'dart:typed_data';
import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:onyx_mobile/core/tone3000_bundle.dart';

void main() {
  test('isTone3000DownloadUrl detects tone files, archives and API links', () {
    expect(
      isTone3000DownloadUrl('https://cdn.tone3000.com/files/amp.nam'),
      isTrue,
    );
    expect(
      isTone3000DownloadUrl('https://cdn.tone3000.com/files/pack.ZIP?v=1'),
      isTrue,
    );
    expect(
      isTone3000DownloadUrl(
        'https://r2.example.com/obj?response-content-disposition=attachment%3Bfilename%3D%22cab.wav%22',
      ),
      isTrue,
    );
    expect(
      isTone3000DownloadUrl('https://www.tone3000.com/api/v1/tones/42/download'),
      isTrue,
    );
    expect(isTone3000DownloadUrl('https://www.tone3000.com/tones/42'), isFalse);
    expect(isTone3000DownloadUrl('blob:https://www.tone3000.com/123'), isFalse);
  });

  test('inferFilenameFromDownload resolves disposition, URL and magic bytes', () {
    expect(
      inferFilenameFromDownload(
        contentDisposition: "attachment; filename*=UTF-8''Twin%20Reverb.nam",
        url: 'https://www.tone3000.com/api/v1/tones/1/download',
      ),
      'Twin Reverb.nam',
    );
    expect(
      inferFilenameFromDownload(
        contentDisposition: 'attachment; filename="../evil/path/JCM800.nam"',
        url: 'https://www.tone3000.com/download',
      ),
      'JCM800.nam',
    );
    expect(
      inferFilenameFromDownload(
        suggested: 'pack.zip',
        url: 'https://cdn.example.com/blob',
      ),
      'pack.zip',
    );
    expect(
      inferFilenameFromDownload(
        url: 'https://cdn.example.com/download',
        bytes: Uint8List.fromList([0x50, 0x4b, 0x03, 0x04, 0, 0]),
      ),
      'tone3000.zip',
    );
  });

  test('extractTone3000Bundle converts A2 Lite .nam, Full .nam and .wav IR', () {
    final liteEntries = extractTone3000Bundle(
      makeA2LiteNam('Deluxe Clean'),
      'deluxe.nam',
    );
    expect(liteEntries, hasLength(1));
    expect(liteEntries.single.supported, isTrue);
    expect(liteEntries.single.kind, ToneFileKind.capture);
    expect(liteEntries.single.soundFile!.bytes.length, 7504);

    final fullEntries = extractTone3000Bundle(
      makeFullNam('Heavy Full'),
      'heavy.nam',
    );
    expect(fullEntries, hasLength(1));
    expect(fullEntries.single.supported, isFalse);
    expect(fullEntries.single.kind, ToneFileKind.capture);
    expect(fullEntries.single.error, isNotEmpty);

    final cabEntries = extractTone3000Bundle(makeSimpleWav(), 'v30.wav');
    expect(cabEntries, hasLength(1));
    expect(cabEntries.single.supported, isTrue);
    expect(cabEntries.single.kind, ToneFileKind.cabinet);
    expect(cabEntries.single.soundFile!.taps, 1024);
  });

  test('extractTone3000Bundle unpacks zip, ignores __MACOSX and sorts entries', () {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('__MACOSX/._ghost.nam', [1, 2, 3]))
      ..addFile(ArchiveFile.bytes('readme.txt', utf8.encode('notes')))
      ..addFile(ArchiveFile.bytes('pack/full_only.nam', makeFullNam('Full')))
      ..addFile(ArchiveFile.bytes('pack/cab_ir.wav', makeSimpleWav()))
      ..addFile(ArchiveFile.bytes('pack/a2_lite.nam', makeA2LiteNam('Lite')));
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));

    final entries = extractTone3000Bundle(zipBytes, 'tone3000-pack.zip');
    expect(entries.map((entry) => entry.name).toList(), [
      'a2_lite.nam',
      'cab_ir.wav',
      'full_only.nam',
    ]);
    expect(entries[0].supported, isTrue);
    expect(entries[0].kind, ToneFileKind.capture);
    expect(entries[1].supported, isTrue);
    expect(entries[1].kind, ToneFileKind.cabinet);
    expect(entries[2].supported, isFalse);
    expect(entries[2].kind, ToneFileKind.capture);
  });

  test('extractTone3000Bundle rejects zip with no supported tone files', () {
    final archive = Archive()
      ..addFile(ArchiveFile.bytes('readme.txt', utf8.encode('only text')));
    final zipBytes = Uint8List.fromList(ZipEncoder().encode(archive));

    expect(
      () => extractTone3000Bundle(zipBytes, 'empty.zip'),
      throwsFormatException,
    );
  });
}

Uint8List makeA2LiteNam(String name) {
  final doc = {
    'architecture': 'SlimmableContainer',
    'metadata': {'name': name},
    'config': {
      'submodels': [
        {
          'model': {
            'architecture': 'WaveNet',
            'config': {'head_scale': 1.0},
            'weights': List.filled(1870, 0.001),
          },
        },
      ],
    },
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(doc)));
}

Uint8List makeFullNam(String name) {
  final doc = {
    'architecture': 'WaveNet',
    'metadata': {'name': name},
    'config': {'head_scale': 1.0},
    'weights': List.filled(10000, 0.001),
  };
  return Uint8List.fromList(utf8.encode(jsonEncode(doc)));
}

Uint8List makeSimpleWav() {
  const frames = 1200;
  final bytes = Uint8List(44 + frames * 2);
  final view = ByteData.sublistView(bytes);
  bytes.setRange(0, 4, ascii.encode('RIFF'));
  view.setUint32(4, bytes.length - 8, Endian.little);
  bytes.setRange(8, 12, ascii.encode('WAVE'));
  bytes.setRange(12, 16, ascii.encode('fmt '));
  view.setUint32(16, 16, Endian.little);
  view.setUint16(20, 1, Endian.little);
  view.setUint16(22, 1, Endian.little);
  view.setUint32(24, 44100, Endian.little);
  view.setUint32(28, 88200, Endian.little);
  view.setUint16(32, 2, Endian.little);
  view.setUint16(34, 16, Endian.little);
  bytes.setRange(36, 40, ascii.encode('data'));
  view.setUint32(40, frames * 2, Endian.little);
  view.setInt16(44 + 32, 32767, Endian.little);
  return bytes;
}
