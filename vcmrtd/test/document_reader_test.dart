// Unit tests for DocumentReader (lib/src/document_reader.dart).
//
// DocumentReader is a Riverpod Notifier whose collaborators (DocumentParser,
// DataGroupReader, NfcProvider, config) are all injected via the constructor.
// Every method in Dart is virtual, so we drive the reader deterministically by
// subclassing each collaborator and overriding its methods with configurable
// fakes/queues. No real NFC hardware or plugin is required.
//
// NfcProvider.nfcStatus throws a MissingPluginException under `flutter test`;
// checkNfcAvailability() swallows it, so state stays DocumentReaderPending.
import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:vcmrtd/extensions.dart';
import 'package:vcmrtd/vcmrtd.dart';
import 'package:vcmrtd/internal.dart';
import 'package:vcmrtd/src/parsers/document_parser.dart';
import 'package:vcmrtd/src/proto/pace.dart';

import 'fake_com_provider.dart';

// --------------------------------------------------------------------------
// Fakes
// --------------------------------------------------------------------------

/// NfcProvider with all hardware-touching methods overridden to no-ops that
/// track call counts and connection state.
class FakeNfcProvider extends NfcProvider {
  bool _connected;
  int connectCount = 0;
  int disconnectCount = 0;
  int reconnectCount = 0;
  int forceCleanupCount = 0;
  final List<String> iosMessages = [];

  /// Ordered log of lifecycle calls ('forceCleanup' / 'connect' / 'disconnect').
  /// Lets tests assert the plugin session is cleaned up *before* polling.
  final List<String> events = [];

  FakeNfcProvider({bool connected = false}) : _connected = connected;

  @override
  Future<void> connect({Duration? timeout, String iosAlertMessage = ""}) async {
    connectCount++;
    events.add('connect');
    _connected = true;
  }

  @override
  Future<void> disconnect({String? iosAlertMessage, String? iosErrorMessage}) async {
    disconnectCount++;
    events.add('disconnect');
    _connected = false;
  }

  @override
  Future<void> reconnect() async {
    reconnectCount++;
  }

  @override
  Future<void> forceCleanup() async {
    forceCleanupCount++;
    events.add('forceCleanup');
  }

  @override
  bool isConnected() => _connected;

  @override
  Future<void> setIosAlertMessage(String message) async {
    iosMessages.add(message);
  }
}

/// Throws an OS-level "session invalidated" error on every connect() call
/// after the first, simulating the user (or the OS) cancelling the NFC
/// prompt that _retryConnection() re-shows when recovering from a transient
/// read error - i.e. a cancellation on the "second scan".
class _CancelsOnRetryNfcProvider extends FakeNfcProvider {
  @override
  Future<void> connect({Duration? timeout, String iosAlertMessage = ""}) async {
    connectCount++;
    if (connectCount > 1) {
      throw NfcProviderError('Session invalidated by user');
    }
    _connected = true;
  }
}

/// Never manages to connect, on the initial attempt or any retry - simulates
/// a document that's never actually presented to the reader.
class _NeverConnectsNfcProvider extends FakeNfcProvider {
  @override
  Future<void> connect({Duration? timeout, String iosAlertMessage = ""}) async {
    connectCount++;
    throw SensitiveException(nonSensitive: 'no tag found', sensitive: 'raw platform error detail');
  }
}

/// NfcProvider whose connect() and reconnect() follow scripted outcomes: each
/// call takes the next entry, null succeeds and anything else is thrown;
/// past the end of a script every call succeeds. forceCleanup() ends the
/// session, as the real one does.
class _ScriptedNfcProvider extends FakeNfcProvider {
  _ScriptedNfcProvider({List<Object?>? connect, List<Object?>? reconnect})
    : _connectScript = connect ?? [],
      _reconnectScript = reconnect ?? [];

  final List<Object?> _connectScript;
  final List<Object?> _reconnectScript;

  @override
  Future<void> connect({Duration? timeout, String iosAlertMessage = ""}) async {
    connectCount++;
    events.add('connect');
    final error = _connectScript.isEmpty ? null : _connectScript.removeAt(0);
    if (error != null) throw error;
    _connected = true;
  }

  @override
  Future<void> reconnect() async {
    reconnectCount++;
    final error = _reconnectScript.isEmpty ? null : _reconnectScript.removeAt(0);
    if (error != null) throw error;
  }

  @override
  Future<void> forceCleanup() async {
    await super.forceCleanup();
    _connected = false;
  }
}

/// A queued action: either return canned bytes or throw a supplied error.
class _Step {
  final Uint8List? bytes;
  final Object? error;
  _Step.fail(this.error) : bytes = null;
}

/// DataGroupReader whose every chip-touching method is driven by per-method
/// queues. If a queue is empty for a method, it returns 8 canned bytes.
class FakeDataGroupReader extends DataGroupReader {
  final Map<String, List<_Step>> steps;
  final List<String> calls = [];
  int resetCount = 0;

  /// Optional per-method hook invoked at the start of a read. Lets a test flip
  /// cancellation deterministically mid-flow.
  final Map<String, void Function()> onRead = {};

  // startSession / startSessionPACE behaviour
  Object? startSessionError;
  Object? startSessionPaceError;
  int startSessionCount = 0;
  int startSessionPaceCount = 0;

  /// Optional per-call override for startSessionPACE: index 0 is the first
  /// call, index 1 the second, etc. A null entry (or running past the end of
  /// the list) succeeds; a non-null entry is thrown. Lets a test make the
  /// initial PACE auth succeed but a later retry re-auth fail (or vice versa)
  /// - something the single fixed [startSessionPaceError] can't express.
  List<Object?>? startSessionPaceErrorSequence;
  int _startSessionPaceCallIndex = 0;

  FakeDataGroupReader(ComProvider com, {Map<String, List<_Step>>? steps})
    : steps = steps ?? {},
      super(com, "A0000002471001".parseHex());

  /// (bytesRead, total) pairs a data group read reports through its
  /// onProgress callback, before it returns (or throws) its queued result.
  final Map<String, List<(int, int)>> progressReports = {};

  Uint8List _next(String name, [ReadProgressCallback? onProgress]) {
    calls.add(name);
    onRead[name]?.call();
    for (final (bytesRead, total) in progressReports[name] ?? const <(int, int)>[]) {
      onProgress?.call(bytesRead, total);
    }
    final q = steps[name];
    if (q != null && q.isNotEmpty) {
      final s = q.removeAt(0);
      if (s.error != null) throw s.error!;
      return s.bytes ?? Uint8List.fromList(const [1, 2, 3, 4, 5, 6, 7, 8]);
    }
    return Uint8List.fromList(const [1, 2, 3, 4, 5, 6, 7, 8]);
  }

  @override
  void reset() {
    resetCount++;
  }

  @override
  Future<void> startSession() async {
    startSessionCount++;
    calls.add('startSession');
    if (startSessionError != null) throw startSessionError!;
  }

  @override
  Future<void> startSessionPACE(EfCardAccess efCardAccess) async {
    startSessionPaceCount++;
    calls.add('startSessionPACE');
    final seq = startSessionPaceErrorSequence;
    if (seq != null) {
      final idx = _startSessionPaceCallIndex++;
      final err = idx < seq.length ? seq[idx] : null;
      if (err != null) throw err;
      return;
    }
    if (startSessionPaceError != null) throw startSessionPaceError!;
  }

  @override
  Future<Uint8List> readEfCardAccess() async => _next('CardAccess');
  @override
  Future<Uint8List> readEfCOM() async => _next('COM');
  @override
  Future<Uint8List> readEfSOD() async => _next('SOD');
  @override
  Future<Uint8List> activeAuthenticate(Uint8List challenge) async => _next('AA');

  @override
  Future<Uint8List> readDG1({ReadProgressCallback? onProgress}) async => _next('DG1', onProgress);
  @override
  Future<Uint8List> readDG2({ReadProgressCallback? onProgress}) async => _next('DG2', onProgress);
  @override
  Future<Uint8List> readDG3({ReadProgressCallback? onProgress}) async => _next('DG3', onProgress);
  @override
  Future<Uint8List> readDG4({ReadProgressCallback? onProgress}) async => _next('DG4', onProgress);
  @override
  Future<Uint8List> readDG5({ReadProgressCallback? onProgress}) async => _next('DG5', onProgress);
  @override
  Future<Uint8List> readDG6({ReadProgressCallback? onProgress}) async => _next('DG6', onProgress);
  @override
  Future<Uint8List> readDG7({ReadProgressCallback? onProgress}) async => _next('DG7', onProgress);
  @override
  Future<Uint8List> readDG8({ReadProgressCallback? onProgress}) async => _next('DG8', onProgress);
  @override
  Future<Uint8List> readDG9({ReadProgressCallback? onProgress}) async => _next('DG9', onProgress);
  @override
  Future<Uint8List> readDG10({ReadProgressCallback? onProgress}) async => _next('DG10', onProgress);
  @override
  Future<Uint8List> readDG11({ReadProgressCallback? onProgress}) async => _next('DG11', onProgress);
  @override
  Future<Uint8List> readDG12({ReadProgressCallback? onProgress}) async => _next('DG12', onProgress);
  @override
  Future<Uint8List> readDG13({ReadProgressCallback? onProgress}) async => _next('DG13', onProgress);
  @override
  Future<Uint8List> readDG14({ReadProgressCallback? onProgress}) async => _next('DG14', onProgress);
  @override
  Future<Uint8List> readDG15({ReadProgressCallback? onProgress}) async => _next('DG15', onProgress);
  @override
  Future<Uint8List> readDG16({ReadProgressCallback? onProgress}) async => _next('DG16', onProgress);
}

/// DocumentParser stub. Records parse calls, lets tests control which data
/// groups are "present", and can be told to throw on specific parse* calls.
class FakeDocumentParser extends DocumentParser<DocumentData> {
  final Set<DataGroups> present;
  final Set<DataGroups> throwOnParse;
  final List<String> parsed = [];
  bool throwOnEfCom = false;

  /// When true, advertises Active Authentication via DG13 (as driving licences
  /// do) instead of the DG15 default, exercising the
  /// documentSupportsActiveAuthentication override path.
  bool aaViaDg13 = false;

  @override
  bool documentSupportsActiveAuthentication() =>
      aaViaDg13 ? present.contains(DataGroups.dg13) : super.documentSupportsActiveAuthentication();

  FakeDocumentParser({Set<DataGroups>? present, Set<DataGroups>? throwOnParse})
    : present = present ?? const {},
      throwOnParse = throwOnParse ?? const {};

  @override
  bool documentContainsDataGroup(DataGroups dg) => present.contains(dg);

  @override
  void parseEfCardAccess(Uint8List bytes) {
    parsed.add('CardAccess');
    // store a real (trivially-valid) EfCardAccess so the cardAccess getter works
    super.parseEfCardAccess("31143012060A04007F0007020204020202010202010D".parseHex());
  }

  @override
  void parseEfCOM(Uint8List bytes) {
    parsed.add('COM');
    if (throwOnEfCom) throw Exception('COM parse boom');
  }

  @override
  void parseEfSOD(Uint8List bytes) {
    parsed.add('SOD');
    super.parseEfSOD("7700".parseHex());
  }

  void _dg(DataGroups dg) {
    parsed.add(dg.getName());
    if (throwOnParse.contains(dg)) throw Exception('parse ${dg.getName()} boom');
  }

  @override
  void parseDG1(Uint8List b) => _dg(DataGroups.dg1);
  @override
  void parseDG2(Uint8List b) => _dg(DataGroups.dg2);
  @override
  void parseDG3(Uint8List b) => _dg(DataGroups.dg3);
  @override
  void parseDG4(Uint8List b) => _dg(DataGroups.dg4);
  @override
  void parseDG5(Uint8List b) => _dg(DataGroups.dg5);
  @override
  void parseDG6(Uint8List b) => _dg(DataGroups.dg6);
  @override
  void parseDG7(Uint8List b) => _dg(DataGroups.dg7);
  @override
  void parseDG8(Uint8List b) => _dg(DataGroups.dg8);
  @override
  void parseDG9(Uint8List b) => _dg(DataGroups.dg9);
  @override
  void parseDG10(Uint8List b) => _dg(DataGroups.dg10);
  @override
  void parseDG11(Uint8List b) => _dg(DataGroups.dg11);
  @override
  void parseDG12(Uint8List b) => _dg(DataGroups.dg12);
  @override
  void parseDG13(Uint8List b) => _dg(DataGroups.dg13);
  @override
  void parseDG14(Uint8List b) => _dg(DataGroups.dg14);
  @override
  void parseDG15(Uint8List b) => _dg(DataGroups.dg15);
  @override
  void parseDG16(Uint8List b) => _dg(DataGroups.dg16);

  @override
  DocumentData createDocument() => _StubDocument();
}

class _StubDocument implements DocumentData {}

// --------------------------------------------------------------------------
// Harness
// --------------------------------------------------------------------------

String _msg(DocumentReaderState s) => 'state:${s.runtimeType}';

/// The message PACE gives a key the chip refused in step 4.
const _keyRejected =
    'PACE(4); The chip rejected the access key: '
    'ICC Error: General authentication template (step 4) failed sw=6300';

/// Bundles a configured DocumentReader + its container.
class Harness {
  final ProviderContainer container;
  final NotifierProvider<DocumentReader<DocumentData>, DocumentReaderState> provider;
  final FakeNfcProvider nfc;
  final FakeDataGroupReader dgr;
  final FakeDocumentParser parser;

  Harness(this.container, this.provider, this.nfc, this.dgr, this.parser);

  DocumentReader<DocumentData> get reader => container.read(provider.notifier);
  DocumentReaderState get state => container.read(provider);
}

Harness makeHarness({
  Set<DataGroups> present = const {},
  Set<DataGroups> throwOnParse = const {},
  Map<String, List<_Step>>? steps,
  Object? startSessionError,
  Object? startSessionPaceError,
  bool throwOnEfCom = false,
  bool nfcConnected = false,
  bool aaViaDg13 = false,
  DocumentReaderConfig? config,
  FakeNfcProvider? nfc,
}) {
  final nfcProvider = nfc ?? FakeNfcProvider(connected: nfcConnected);
  final dgr = FakeDataGroupReader(FakeComProvider([], throwWhenEmpty: false), steps: steps);
  dgr.startSessionError = startSessionError;
  dgr.startSessionPaceError = startSessionPaceError;
  final parser = FakeDocumentParser(present: present, throwOnParse: throwOnParse);
  parser.throwOnEfCom = throwOnEfCom;
  parser.aaViaDg13 = aaViaDg13;

  final cfg = config ?? DocumentReaderConfig(readIfAvailable: DataGroups.values.toSet());

  final provider = NotifierProvider<DocumentReader<DocumentData>, DocumentReaderState>(
    () => DocumentReader<DocumentData>(documentParser: parser, dataGroupReader: dgr, nfc: nfcProvider, config: cfg),
  );
  final container = ProviderContainer();
  addTearDown(container.dispose);
  return Harness(container, provider, nfcProvider, dgr, parser);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  // --- Pure / simple methods ------------------------------------------------

  group('DocumentError', () {
    test('toString returns the message', () {
      expect(DocumentError('boom').toString(), 'boom');
      expect(DocumentError('x', code: StatusWord.invalidInstructionCode).code, StatusWord.invalidInstructionCode);
    });
  });

  group('DocumentReaderConfig.shouldRead', () {
    test('honours the configured set', () {
      final c = DocumentReaderConfig(readIfAvailable: {DataGroups.dg1, DataGroups.dg2});
      expect(c.shouldRead(DataGroups.dg1), true);
      expect(c.shouldRead(DataGroups.dg3), false);
    });
  });

  group('progressForState', () {
    test('covers every state arm', () {
      expect(progressForState(DocumentReaderPending()), 0.0);
      expect(progressForState(DocumentReaderCancelled()), 0.0);
      expect(progressForState(DocumentReaderCancelling()), 0.0);
      expect(
        progressForState(DocumentReaderFailed(error: DocumentReadingError.unknown, logs: '', sensitiveLogs: '')),
        0.0,
      );
      expect(progressForState(DocumentReaderConnecting()), 0.0);
      expect(progressForState(DocumentReaderReadingCardAccess()), 0.1);
      expect(progressForState(DocumentReaderAuthenticating()), 0.15);
      expect(progressForState(DocumentReaderReadingCOM()), 0.2);
      expect(progressForState(DocumentReaderReadingDataGroup(dataGroup: 'DG1', progress: 0.5)), closeTo(0.55, 1e-9));
      expect(progressForState(DocumentReaderReadingSOD()), 0.9);
      expect(progressForState(DocumentReaderActiveAuthentication()), 0.95);
      expect(progressForState(DocumentReaderSuccess()), 1.0);
    });

    test('places a data group by the share of the bytes it and the data groups before it take', () {
      final start = progressForState(DocumentReaderReadingDataGroup(dataGroup: 'DG2', progress: 0.0, shareBefore: 0.1));
      final end = progressForState(
        DocumentReaderReadingDataGroup(dataGroup: 'DG2', progress: 1.0, shareBefore: 0.1, share: 0.8),
      );
      final middle = progressForState(
        DocumentReaderReadingDataGroup(dataGroup: 'DG2', progress: 0.5, shareBefore: 0.1, share: 0.8),
      );

      expect(start, closeTo(0.25 + 0.6 * 0.1, 1e-9));
      expect(end, closeTo(0.25 + 0.6 * 0.9, 1e-9));
      expect(middle, closeTo((start + end) / 2, 1e-9));
    });

    test('throws on an unknown state', () {
      expect(() => progressForState(DocumentReaderNfcUnavailable()), throwsA(isA<Exception>()));
    });
  });

  group('build / reset / cancel / logs / checkNfcAvailability', () {
    test('build returns Pending and checkNfcAvailability swallows plugin error', () async {
      final h = makeHarness();
      expect(h.state, isA<DocumentReaderPending>());
      // checkNfcAvailability ran during build; its log line is present.
      expect(h.reader.getLogs(), contains('Checking NFC availability'));
    });

    test('reset sets state back to Pending', () async {
      final h = makeHarness();
      // mutate state then reset
      await h.reader.checkNfcAvailability();
      h.reader.reset();
      expect(h.state, isA<DocumentReaderPending>());
    });

    test('cancel sets the cancelled flag (observable via read flow)', () async {
      final h = makeHarness();
      await h.reader.cancel();
      // cancel only flips a private flag; exercised end-to-end in cancellation test.
      expect(h.state, isA<DocumentReaderPending>());
    });

    test('getLogs and getSensitiveLogs format with leading dash', () async {
      final h = makeHarness();
      await h.reader.checkNfcAvailability();
      expect(h.reader.getLogs().startsWith('- '), true);
      expect(h.reader.getSensitiveLogs().startsWith('- '), true);
    });

    // NfcProvider.nfcStatus normally throws a MissingPluginException under
    // `flutter test` (no real flutter_nfc_kit platform side), which is why
    // the test above only exercises the catch branch. Mocking the plugin's
    // MethodChannel directly lets us drive the real success path instead.
    group('with a mocked flutter_nfc_kit platform channel', () {
      const channel = MethodChannel('flutter_nfc_kit/method');

      void mockAvailability(String availability) {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (
          call,
        ) async {
          if (call.method == 'getNFCAvailability') return availability;
          return null;
        });
      }

      tearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, null);
      });

      test('sets DocumentReaderNfcUnavailable when NFC is disabled', () async {
        mockAvailability('disabled');
        final h = makeHarness();
        await h.reader.checkNfcAvailability();
        expect(h.state, isA<DocumentReaderNfcUnavailable>());
        expect(h.reader.getLogs(), contains('NFC status: NfcStatus.disabled'));
      });

      test('leaves state untouched when NFC is available', () async {
        mockAvailability('available');
        final h = makeHarness();
        await h.reader.checkNfcAvailability();
        expect(h.state, isA<DocumentReaderPending>());
        expect(h.reader.getLogs(), contains('NFC status: NfcStatus.enabled'));
      });

      test('returns to Pending once NFC is switched on again', () async {
        mockAvailability('disabled');
        final h = makeHarness();
        await h.reader.checkNfcAvailability();
        expect(h.state, isA<DocumentReaderNfcUnavailable>());

        mockAvailability('available');
        await h.reader.checkNfcAvailability();
        expect(h.state, isA<DocumentReaderPending>());
      });

      test('leaves a finished read state alone when NFC is available', () async {
        mockAvailability('available');
        final h = makeHarness();
        await h.reader.readDocument(iosNfcMessages: _msg);
        expect(h.state, isA<DocumentReaderSuccess>());

        await h.reader.checkNfcAvailability();
        expect(h.state, isA<DocumentReaderSuccess>());
      });

      test('readDocument proceeds after NFC was switched on following an unavailable read', () async {
        mockAvailability('disabled');
        final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});
        expect(await h.reader.readDocument(iosNfcMessages: _msg), isNull);
        expect(h.state, isA<DocumentReaderNfcUnavailable>());

        mockAvailability('available');
        final result = await h.reader.readDocument(iosNfcMessages: _msg);
        expect(result, isNotNull);
        expect(h.state, isA<DocumentReaderSuccess>());
      });
    });
  });

  group('tryAuthenticateWithBAC', () {
    test('returns true when startSession succeeds', () async {
      final h = makeHarness();
      expect(await h.reader.tryAuthenticateWithBAC(), true);
      expect(h.dgr.startSessionCount, 1);
    });

    test('returns false when startSession throws', () async {
      final h = makeHarness(startSessionError: Exception('no bac'));
      expect(await h.reader.tryAuthenticateWithBAC(), false);
    });
  });

  // --- readDocument: happy paths -------------------------------------------

  group('readDocument BAC happy path', () {
    test('reads COM, mandatory + present optional DGs, SOD; returns document (no AA)', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg11, DataGroups.dg15});
      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(result!.$1, isA<DocumentData>());
      final raw = result.$2;
      // DG1, DG2, DG11, DG15 should all be present in the collected map.
      expect(raw.dataGroups.keys, containsAll(['DG1', 'DG2', 'DG11', 'DG15']));
      expect(raw.efSod, isNotEmpty);
      expect(raw.nonce, isNull);
      expect(raw.aaSignature, isNull);

      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.parser.parsed, containsAll(['COM', 'DG1', 'DG2', 'DG11', 'DG15', 'SOD']));
      // A DG that is not "present" must be skipped.
      expect(h.parser.parsed.contains('DG3'), false);
      // BAC used: startSession called once, no PACE.
      expect(h.dgr.startSessionCount, 1);
      expect(h.dgr.startSessionPaceCount, 0);
      expect(h.nfc.disconnectCount, greaterThanOrEqualTo(1));
    });

    test('disconnects a still-connected NFC session before starting a fresh read', () async {
      // With the tag already connected at the start of readDocument(), _initRead
      // must disconnect it first (a stale connection from a previous session)
      // in addition to the normal end-of-read disconnect - two disconnects
      // total instead of the usual one.
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2}, nfcConnected: true);
      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.nfc.disconnectCount, 2);
    });

    test('with activeAuthenticationParams produces an AA signature (DG15 present)', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg15});
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 'sess-1');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);

      expect(result, isNotNull);
      final raw = result!.$2;
      expect(raw.sessionId, 'sess-1');
      expect(raw.nonce, isNotNull);
      expect(raw.aaSignature, isNotNull);
      expect(h.dgr.calls.contains('AA'), true);
    });

    test('with activeAuthenticationParams produces an AA signature for an eDL (DG13, no DG15)', () async {
      // Driving licences carry the AA public key in DG13 and have no DG15;
      // the reader must still perform AA via documentSupportsActiveAuthentication.
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg13}, aaViaDg13: true);
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 'sess-edl');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);

      expect(result, isNotNull);
      final raw = result!.$2;
      expect(raw.sessionId, 'sess-edl');
      expect(raw.aaSignature, isNotNull);
      expect(h.dgr.calls.contains('AA'), true);
    });

    test('AA skipped entirely when DG15 absent (no AA command sent), read succeeds', () async {
      // A UK passport that relies on Chip Authentication carries no DG15; AA must
      // not be attempted at all, so the chip is never sent an INTERNAL AUTHENTICATE
      // (which would answer 6A88 and abort the read).
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 'sess-no-dg15');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.dgr.calls.contains('AA'), false);
      expect(result!.$2.aaSignature, isNull);
      expect(h.reader.getLogs(), contains('Skipping Active Authentication'));
    });

    test('AA invalidInstructionCode (6D00) is skipped, read still succeeds', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg15},
        steps: {
          'AA': [_Step.fail(DocumentError('unsupported', code: StatusWord.invalidInstructionCode))],
        },
      );
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 'sess-2');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      // signature stays null because AA was skipped
      expect(result!.$2.aaSignature, isNull);
    });

    test('AA referencedDataNotFound (6A88) is skipped, read still succeeds', () async {
      // The chip reports DG15 but rejects INTERNAL AUTHENTICATE with 6A88; treat
      // it as "AA unavailable" and skip rather than aborting the whole read.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg15},
        steps: {
          'AA': [_Step.fail(DocumentError('Referenced data not found', code: StatusWord.referencedDataNotFound))],
        },
      );
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 'sess-6a88');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(result!.$2.aaSignature, isNull);
    });
  });

  group('readDocument data group progress', () {
    test('reports the bytes read of a data group and lets the photo take most of the progress', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg11});
      h.dgr.progressReports['DG2'] = [(2000, 20000), (10000, 20000), (20000, 20000)];
      final states = <DocumentReaderState>[];
      h.container.listen(h.provider, (_, next) => states.add(next));

      await h.reader.readDocument(iosNfcMessages: _msg);

      final dg2 = states.whereType<DocumentReaderReadingDataGroup>().where((s) => s.dataGroup == 'DG2').toList();
      expect(dg2.map((s) => s.progress), [0.0, 0.1, 0.5, 1.0]);
      final progress = dg2.map(progressForState).toList();
      expect(progress, orderedEquals([...progress]..sort()));
      expect(progress.toSet().length, progress.length);
      expect(progress.last - progress.first, greaterThan(0.5));
    });

    test('never moves backwards between data groups', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg11, DataGroups.dg15});
      h.dgr.progressReports['DG1'] = [(50, 100), (100, 100)];
      h.dgr.progressReports['DG2'] = [(10000, 20000), (20000, 20000)];
      final progress = <double>[];
      h.container.listen(h.provider, (_, next) => progress.add(progressForState(next)));

      await h.reader.readDocument(iosNfcMessages: _msg);

      expect(progress, orderedEquals([...progress]..sort()));
      expect(progress.last, 1.0);
    });

    test('logs a data group once and updates the iOS alert only when its text changes, however many chunks', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});
      h.dgr.progressReports['DG2'] = [for (var i = 1; i <= 80; i++) (i * 250, 20000)];
      String coarse(DocumentReaderState s) =>
          s is DocumentReaderReadingDataGroup ? '${s.dataGroup} ${(s.progress * 10).floor() * 10}%' : _msg(s);

      await h.reader.readDocument(iosNfcMessages: coarse);

      final logs = h.reader.getLogs();
      expect(RegExp('DocumentReaderReadingDataGroup').allMatches(logs).length, lessThanOrEqualTo(2));
      final dg2Messages = h.nfc.iosMessages.where((m) => m.startsWith('DG2 ')).toList();
      expect(dg2Messages, [
        'DG2 0%',
        'DG2 10%',
        'DG2 20%',
        'DG2 30%',
        'DG2 40%',
        'DG2 50%',
        'DG2 60%',
        'DG2 70%',
        'DG2 80%',
        'DG2 90%',
        'DG2 100%',
      ]);
    });

    test('keeps the progress of a data group within 0 and 1 when more bytes than the total are reported', () async {
      final h = makeHarness(present: {DataGroups.dg1});
      h.dgr.progressReports['DG1'] = [(120, 100)];
      final states = <DocumentReaderState>[];
      h.container.listen(h.provider, (_, next) => states.add(next));

      await h.reader.readDocument(iosNfcMessages: _msg);

      final dg1 = states.whereType<DocumentReaderReadingDataGroup>().toList();
      expect(dg1.map((s) => s.progress), [0.0, 1.0]);
    });
  });

  group('readDocument PACE fallback path', () {
    test('falls back to PACE when BAC fails (reads CardAccess + startSessionPACE)', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2}, startSessionError: Exception('bac disabled'));
      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.parser.parsed.contains('CardAccess'), true);
      expect(h.dgr.startSessionPaceCount, greaterThanOrEqualTo(1));
      expect(h.dgr.calls.contains('CardAccess'), true);
    });

    test('retries PACE re-authentication after a transient failure, and tolerates the retry itself failing', () async {
      // COM fails once (transient tag loss). _reconnectionLoop retries: the
      // re-poll (_retryConnection) succeeds, then - because auth used PACE -
      // it calls startSessionPACE() again to re-establish SM. That second
      // call is scripted to fail too; the loop must log it and move on to
      // the next attempt rather than aborting, and that next attempt (COM
      // read, with its one-shot failure already consumed) succeeds.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        steps: {
          'COM': [_Step.fail(Exception('transient'))],
        },
      );
      h.dgr.startSessionPaceErrorSequence = [null, Exception('pace re-auth failed')];

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      // Initial auth + one retry re-auth.
      expect(h.dgr.startSessionPaceCount, 2);
    });

    test('leaves DocumentReaderReconnecting once the retried step succeeds', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        steps: {
          'COM': [_Step.fail(Exception('transient'))],
        },
      );
      final history = <DocumentReaderState>[];
      h.container.listen(h.provider, (_, next) => history.add(next));

      await h.reader.readDocument(iosNfcMessages: _msg);

      final reconnectingIndex = history.indexWhere((s) => s is DocumentReaderReconnecting);
      expect(reconnectingIndex, greaterThanOrEqualTo(0));
      expect(history[reconnectingIndex + 1], isA<DocumentReaderReadingCOM>());
    });

    test('a cancellation surfaced through the PACE retry re-authentication itself is honoured', () async {
      // Same shape as above, but this time the retry re-auth fails with a
      // "session invalidated" error (the OS/user cancelling the re-shown NFC
      // prompt) rather than a generic one - that must abort straight to
      // Cancelled instead of quietly moving on to the next attempt.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        steps: {
          'COM': [_Step.fail(Exception('transient'))],
        },
      );
      h.dgr.startSessionPaceErrorSequence = [null, Exception('session invalidated by user')];

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
    });

    test('a key the chip rejects when re-authenticating after a reconnect ends the read', () async {
      // COM keeps failing, so the loop reconnects and authenticates again. The
      // chip refuses the key that time: the loop must stop there instead of
      // offering the chip the same key on every further attempt.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        steps: {'COM': List.generate(5, (_) => _Step.fail(Exception('transient')))},
      );
      h.dgr.startSessionPaceErrorSequence = [null, PACEKeyRejectedError(_keyRejected)];

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.accessKeyRejected);
      // The first authentication and the one refused re-authentication.
      expect(h.dgr.startSessionPaceCount, 2);
    });
  });

  // --- readDocument: failure branches --------------------------------------

  group('readDocument failure branches', () {
    test(
      'exhausting retries on the initial connect fails with the SensitiveException non-sensitive log preserved',
      () async {
        final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2}, nfc: _NeverConnectsNfcProvider());
        final result = await h.reader.readDocument(iosNfcMessages: _msg);

        expect(result, isNull);
        expect(h.state, isA<DocumentReaderFailed>());
        // Non-sensitive log: generic message only.
        expect(h.reader.getLogs(), contains('Failure connecting to document'));
        expect(h.reader.getLogs(), isNot(contains('raw platform error detail')));
        // Sensitive log: carries the sensitive detail too.
        expect(h.reader.getSensitiveLogs(), contains('raw platform error detail'));
      },
    );

    test('mandatory DG parse failure aborts with Failed state', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2}, throwOnParse: {DataGroups.dg1});
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('optional DG parse failure is logged and read continues to success', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg3},
        throwOnParse: {DataGroups.dg3}, // dg3 is optional
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.reader.getLogs(), contains('Failed to parse optional data group'));
    });

    test('COM read failure -> Failed (rethrow after retries)', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'COM': List.generate(5, (_) => _Step.fail(Exception('com lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('mandatory DG read failure -> Failed', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'DG1': List.generate(5, (_) => _Step.fail(Exception('dg lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('a final tag-lost failure is reported as DocumentReadingError.tagLost', () async {
      final tagLost = NfcProviderError('PlatformException(500, Communication error, Tag was lost., null)');
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'DG1': List.generate(5, (_) => _Step.fail(tagLost))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.tagLost);
    });

    test('a final failure that is not a lost tag stays DocumentReadingError.unknown', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'DG1': List.generate(5, (_) => _Step.fail(Exception('dg lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.unknown);
    });

    test('optional DG read failure is logged and skipped, read still succeeds', () async {
      // DG7 (optional) never manages to be read; unlike a mandatory DG this
      // must not abort the whole document, mirroring how an optional DG's
      // parse failure is already tolerated.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg7},
        steps: {'DG7': List.generate(5, (_) => _Step.fail(Exception('dg7 lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(result!.$2.dataGroups.keys, containsAll(['DG1', 'DG2']));
      expect(result.$2.dataGroups.containsKey('DG7'), false);
      // DG7 is never parsed since it was never successfully read.
      expect(h.parser.parsed.contains('DG7'), false);
      expect(h.reader.getLogs(), contains('Failed to read optional data group'));
    });

    test('SOD read failure -> Failed', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'SOD': List.generate(5, (_) => _Step.fail(Exception('sod lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('AA hard failure with DG15 present (non-"unsupported" status) -> Failed', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg15},
        steps: {'AA': List.generate(5, (_) => _Step.fail(DocumentError('aa hard fail')))},
      );
      final params = NonceAndSessionId(nonce: '0102030405060708', sessionId: 's');
      final result = await h.reader.readDocument(iosNfcMessages: _msg, activeAuthenticationParams: params);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('CardAccess read failure during PACE -> Failed', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        steps: {'CardAccess': List.generate(5, (_) => _Step.fail(Exception('ca lost')))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('PACE authentication failure -> Failed', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        startSessionPaceError: Exception('pace fail'),
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderFailed>());
    });

    test('a tag lost during PACE, wrapped in a PACEError, is reported as tagLost', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        startSessionPaceError: PACEError(
          'PACE key establishment failed: PACE(0); Failed: '
          'NfcProviderError: PlatformException(500, Communication error, Tag was lost., null)',
        ),
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.tagLost);
    });

    test('a key the chip rejects during PACE is not tried again', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        startSessionError: Exception('bac disabled'),
        startSessionPaceError: PACEKeyRejectedError(_keyRejected),
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.accessKeyRejected);
      // Every further attempt is one more refusal the chip counts.
      expect(h.dgr.startSessionPaceCount, 1);
    });
  });

  // --- cancellation ---------------------------------------------------------

  group('cancellation', () {
    test('cancel during a read drives to Cancelled state and returns null', () async {
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          // COM read throws once; combined with the cancel hook below the
          // _reconnectionLoop takes the _isCancelled -> _setToCancelState path.
          'COM': [_Step.fail(Exception('transient'))],
        },
      );
      // When COM is read, flip cancellation BEFORE the step throws.
      h.dgr.onRead['COM'] = () => h.reader.cancel();

      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
      // disconnect happened inside _setToCancelState
      expect(h.nfc.disconnectCount, greaterThanOrEqualTo(1));
    });

    test('cancellation during retry-connection is recognised, not swallowed as a generic failure', () async {
      // COM fails once with a transient (non-cancel) error. That triggers
      // _reconnectionLoop's retry path, whose _retryConnection() re-polls -
      // and this NfcProvider throws a "session invalidated" error on that
      // second connect() call, simulating the user cancelling the re-shown
      // NFC prompt.
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'COM': [_Step.fail(Exception('transient'))],
        },
        nfc: _CancelsOnRetryNfcProvider(),
      );

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
    });

    test('a cancellation flagged during one step is honoured at the very start of the next step\'s loop', () async {
      // COM succeeds (no failing step) but its onRead hook flips cancellation
      // as a side effect. _reconnectionLoop for COM never itself observes it
      // (whenConnected didn't throw), so the flag only takes effect at the
      // top of the *next* stage's loop (DG1) - before it ever calls
      // whenConnected - rather than via the exception-path cancel check.
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});
      h.dgr.onRead['COM'] = () => h.reader.cancel();

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
      // DG1 was never actually read - cancellation was caught before that.
      expect(h.dgr.calls.contains('DG1'), false);
    });
  });

  // --- retry preserves already-read progress --------------------------------

  group('retry after a failure preserves already-read data groups', () {
    test(
      'a later mandatory DG exhausting retries does not lose earlier successfully-read DGs on the next attempt',
      () async {
        final h = makeHarness(
          present: {DataGroups.dg1, DataGroups.dg2, DataGroups.dg15},
          steps: {
            // DG15 (mandatory-if-present) fails every attempt on the first
            // readDocument() call, so the whole read aborts.
            'DG15': List.generate(5, (_) => _Step.fail(Exception('dg15 lost'))),
          },
        );

        final first = await h.reader.readDocument(iosNfcMessages: _msg);
        expect(first, isNull);
        expect(h.state, isA<DocumentReaderFailed>());
        // DG1 and DG2 were read successfully before DG15 gave up.
        expect(h.dgr.calls.where((c) => c == 'DG1').length, 1);
        expect(h.dgr.calls.where((c) => c == 'DG2').length, 1);
        expect(h.dgr.calls.where((c) => c == 'COM').length, 1);

        h.reader.reset();
        final second = await h.reader.readDocument(iosNfcMessages: _msg);

        expect(second, isNotNull);
        expect(h.state, isA<DocumentReaderSuccess>());
        expect(second!.$2.dataGroups.keys, containsAll(['DG1', 'DG2', 'DG15']));
        // DG1, DG2 and COM were not re-read on the second attempt.
        expect(h.dgr.calls.where((c) => c == 'DG1').length, 1);
        expect(h.dgr.calls.where((c) => c == 'DG2').length, 1);
        expect(h.dgr.calls.where((c) => c == 'COM').length, 1);
        // DG15 was attempted again (5 failed + 1 succeeding = 6 total calls).
        expect(h.dgr.calls.where((c) => c == 'DG15').length, 6);
      },
    );

    test('a second full readDocument() call after a success starts fresh, not skipping everything', () async {
      // Regression test: on a reader instance reused for a second read (e.g.
      // scanning the same document again, or a different one), the caches
      // that make a *retry after failure* skip already-read DGs must not
      // also make an entirely new, successful read skip everything.
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});

      final first = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(first, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(h.dgr.calls.where((c) => c == 'DG1').length, 1);
      expect(h.dgr.calls.where((c) => c == 'COM').length, 1);
      expect(h.dgr.calls.where((c) => c == 'SOD').length, 1);

      final second = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(second, isNotNull);
      expect(h.state, isA<DocumentReaderSuccess>());
      expect(second!.$2.dataGroups.keys, containsAll(['DG1', 'DG2']));
      // The chip was actually read again on the second call, not skipped.
      expect(h.dgr.calls.where((c) => c == 'DG1').length, 2);
      expect(h.dgr.calls.where((c) => c == 'DG2').length, 2);
      expect(h.dgr.calls.where((c) => c == 'COM').length, 2);
      expect(h.dgr.calls.where((c) => c == 'SOD').length, 2);
    });
  });

  // --- fresh-poll cleanup (regression) --------------------------------------
  //
  // disconnect() only finishes the plugin session when a tag was acquired, so a
  // poll cancelled or abandoned before that leaves Android's reader mode enabled
  // until the plugin's own poll timeout fires. _initRead now forceCleanup()s
  // before the first connect on Android so every readout starts from a known
  // reader-mode state, whatever the previous one did.
  //
  // These tests run the Android branch: under `flutter test` the host is never
  // iOS, so Platform.isIOS is false.
  group('readDocument fresh-poll cleanup', () {
    test('a fresh readout force-cleans the plugin session before polling', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(h.nfc.forceCleanupCount, 1);
      // The cleanup must happen before the first poll, otherwise the still
      // present chip is not re-dispatched and connect times out.
      expect(h.nfc.events.first, 'forceCleanup');
      expect(h.nfc.events.indexOf('forceCleanup'), lessThan(h.nfc.events.indexOf('connect')));
    });

    test('a second consecutive readout also force-cleans before polling', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2});

      // First readout: succeeds and disconnects (leaves the chip in the field).
      final first = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(first, isNotNull);
      expect(h.nfc.isConnected(), false);
      final cleanupsAfterFirst = h.nfc.forceCleanupCount;

      // Second readout (the one that used to time out) must clean up again.
      h.reader.reset();
      final second = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(second, isNotNull);
      expect(h.nfc.forceCleanupCount, cleanupsAfterFirst + 1);
      expect(h.state, isA<DocumentReaderSuccess>());
    });

    test('when already connected at start, it disconnects instead of forceCleanup', () async {
      final h = makeHarness(present: {DataGroups.dg1, DataGroups.dg2}, nfcConnected: true);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      // A stale connection is torn down, not force-cleaned.
      expect(h.nfc.forceCleanupCount, 0);
      expect(h.nfc.events.first, 'disconnect');
      expect(h.nfc.events.indexOf('disconnect'), lessThan(h.nfc.events.indexOf('connect')));
    });
  });

  // The iOS paths: DocumentReader.isIOS is faked, as the tests run on the host.
  group('iOS recovery', () {
    // The platform's texts, as flutter_nfc_kit passes them on.
    final chipSilent = NfcProviderError(
      'PlatformException(500, Communication error with iso7816 tag, Tag response error / no response, null)',
    );
    final sessionEndedByIos = NfcProviderError(
      'PlatformException(500, Generic NFC Error, Session invalidated unexpectedly, null)',
    );
    final sheetClosed = NfcProviderError('PlatformException(409, SessionCanceled, Session invalidated by user, null)');
    final nfcBusy = NfcProviderError('PlatformException(500, Generic NFC Error, System resource unavailable, null)');

    setUp(() => DocumentReader.isIOS = () => true);
    tearDown(() => DocumentReader.isIOS = () => Platform.isIOS);

    /// Asks the user to carry on after iOS ended the session, as irmamobile does.
    final askToResume = DocumentReaderConfig(
      readIfAvailable: DataGroups.values.toSet(),
      askToResumeAfterSessionEnded: true,
    );

    /// Records every state, and continues as the user would once the reader
    /// asks to.
    List<DocumentReaderState> recordAndResume(Harness h) {
      final history = <DocumentReaderState>[];
      h.container.listen(h.provider, (_, next) {
        history.add(next);
        if (next is DocumentReaderSessionEnded) {
          scheduleMicrotask(h.reader.resumeAfterSessionEnded);
        }
      });
      return history;
    }

    test('a dropped chip found again in the same session carries on without a new session', () async {
      final nfc = _ScriptedNfcProvider();
      final h = makeHarness(
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      final history = recordAndResume(h);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(nfc.reconnectCount, 1);
      expect(nfc.connectCount, 1);
      expect(history.whereType<DocumentReaderSessionEnded>(), isEmpty);
    });

    test('iOS ending the session waits for the user, then carries on in a new session', () async {
      final nfc = _ScriptedNfcProvider(reconnect: [sessionEndedByIos]);
      final h = makeHarness(
        config: askToResume,
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      final history = recordAndResume(h);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      final ended = history.whereType<DocumentReaderSessionEnded>().single;
      // It keeps the step it was on, so the progress stays.
      expect(ended.previousState, isA<DocumentReaderReadingDataGroup>());
      expect(history.whereType<DocumentReaderCancelled>(), isEmpty);
      expect(nfc.connectCount, 2);
      // The data group goes on from the new session.
      expect(h.dgr.calls.where((c) => c == 'DG2'), hasLength(2));
    });

    test('without asking the user, iOS ending the session opens a new one at once', () async {
      final nfc = _ScriptedNfcProvider(reconnect: [sessionEndedByIos]);
      final h = makeHarness(
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      final history = <DocumentReaderState>[];
      h.container.listen(h.provider, (_, next) => history.add(next));

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(history.whereType<DocumentReaderSessionEnded>(), isEmpty);
      expect(nfc.connectCount, 2);
    });

    test('closing the sheet while it looks for the chip again is still a cancel', () async {
      final nfc = _ScriptedNfcProvider(reconnect: [sheetClosed]);
      final h = makeHarness(
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      final history = recordAndResume(h);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
      expect(history.whereType<DocumentReaderSessionEnded>(), isEmpty);
    });

    test('cancelling while it waits for the user ends the read', () async {
      final nfc = _ScriptedNfcProvider(reconnect: [sessionEndedByIos]);
      final h = makeHarness(
        config: askToResume,
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      h.container.listen(h.provider, (_, next) {
        if (next is DocumentReaderSessionEnded) scheduleMicrotask(h.reader.cancel);
      });

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNull);
      expect(h.state, isA<DocumentReaderCancelled>());
    });

    test('while iOS turns the new session down it waits for NFC and tries again', () async {
      final nfc = _ScriptedNfcProvider(connect: [null, nfcBusy, nfcBusy], reconnect: [sessionEndedByIos]);
      final h = makeHarness(
        config: askToResume,
        nfc: nfc,
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {
          'DG2': [_Step.fail(chipSilent)],
        },
      );
      final history = recordAndResume(h);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(history.whereType<DocumentReaderReconnecting>().where((s) => s.waitingForNfc), isNotEmpty);
      // Asked the user once; the refused attempts did not ask again.
      expect(history.whereType<DocumentReaderSessionEnded>(), hasLength(1));
      expect(nfc.connectCount, 4);
    });

    test('iOS turning the first session down waits for NFC without asking the user', () async {
      final nfc = _ScriptedNfcProvider(connect: [nfcBusy]);
      final h = makeHarness(nfc: nfc, present: {DataGroups.dg1, DataGroups.dg2});
      final history = recordAndResume(h);

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(history.whereType<DocumentReaderSessionEnded>(), isEmpty);
      expect(history.whereType<DocumentReaderReconnecting>().where((s) => s.waitingForNfc), isNotEmpty);
    });
  });

  group('retry budget', () {
    test('a failed attempt that read new bytes does not use up the budget', () async {
      final tagLost = NfcProviderError('PlatformException(500, Communication error, Tag was lost., null)');
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        // More failures than the five attempts, each a bit further in.
        steps: {'DG2': List.generate(7, (_) => _Step.fail(tagLost))},
      );
      var furthest = 0;
      h.dgr.onRead['DG2'] = () {
        furthest += 1000;
        h.dgr.progressReports['DG2'] = [(furthest, 10000)];
      };

      final result = await h.reader.readDocument(iosNfcMessages: _msg);

      expect(result, isNotNull);
      expect(h.dgr.calls.where((c) => c == 'DG2'), hasLength(8));
    });

    test('a chip that stops answering on iOS counts as a lost tag when it fails', () async {
      final chipSilent = NfcProviderError(
        'PlatformException(500, Communication error with iso7816 tag, Tag response error / no response, null)',
      );
      final h = makeHarness(
        present: {DataGroups.dg1, DataGroups.dg2},
        steps: {'DG1': List.generate(5, (_) => _Step.fail(chipSilent))},
      );
      final result = await h.reader.readDocument(iosNfcMessages: _msg);
      expect(result, isNull);
      expect((h.state as DocumentReaderFailed).error, DocumentReadingError.tagLost);
    });
  });
}
