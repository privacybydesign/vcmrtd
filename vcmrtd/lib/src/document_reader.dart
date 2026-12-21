import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:vcmrtd/extensions.dart';
import 'package:vcmrtd/src/parsers/document_parser.dart';
import 'package:vcmrtd/vcmrtd.dart';

import '../internal.dart';
import 'proto/pace.dart' show PACEKeyRejectedError;

typedef IosNfcMessageMapper = String Function(DocumentReaderState);

class DocumentError implements Exception {
  final String message;
  final StatusWord? code;
  DocumentError(this.message, {this.code});
  @override
  String toString() => message;
}

enum _AuthMethod { none, bac, pace }

class DocumentReaderConfig {
  final Set<DataGroups> readIfAvailable;

  /// iOS: when iOS ends the NFC session during a read, wait in
  /// [DocumentReaderSessionEnded] until the app calls
  /// [DocumentReader.resumeAfterSessionEnded] (for a "continue" button),
  /// instead of opening a new session right away. Off by default, so an app
  /// without that button never waits.
  final bool askToResumeAfterSessionEnded;

  const DocumentReaderConfig({required this.readIfAvailable, this.askToResumeAfterSessionEnded = false});

  bool shouldRead(DataGroups g) => readIfAvailable.contains(g);
}

class DocumentReader<DocType extends DocumentData> extends Notifier<DocumentReaderState> {
  final DocumentReaderConfig config;
  final DocumentParser<DocType> documentParser;
  final DataGroupReader dataGroupReader;
  final NfcProvider nfc;

  bool _isCancelled = false;

  /// Furthest byte reached in the data group being read, and a counter that
  /// goes up whenever a read gets past it. A retry that read new bytes does
  /// not count against the retry budget: the read resumes where it stopped,
  /// so a document can be finished across several dropped connections.
  int _furthestBytesRead = 0;
  int _progressMarker = 0;
  List<String> _log = [];
  List<String> _sensitiveLog = [];
  IosNfcMessageMapper? _iosNfcMessageMapper;

  /// The iOS alert message last sent, so chunk progress only updates the
  /// alert when its text changes.
  String? _lastIosAlertMessage;

  // Files already successfully read on a prior *failed* attempt at this
  // document (map key is the data group name, e.g. "DG2"). If readDocument()
  // previously exhausted its retries on, say, DG14 after DG1-DG13 had already
  // been read, retrying should not pay for re-reading DG1-DG13 again.
  // reset() intentionally leaves these caches alone - it is only ever called
  // to retry the same, still-incomplete document. They are cleared as soon
  // as a read completes successfully (see the end of readDocument()), since
  // at that point there is nothing left to resume and the next
  // readDocument() call - on the same reader instance, whether for the same
  // document scanned again or a different one - must start fresh.
  final Map<String, String> _dataGroups = {};
  bool _efComRead = false;
  bool _efSodRead = false;

  DocumentReader({
    required this.documentParser,
    required this.dataGroupReader,
    required this.nfc,
    required this.config,
  });

  Future<void> checkNfcAvailability() async {
    _addLog('Checking NFC availability');
    try {
      NfcStatus status = await NfcProvider.nfcStatus;
      if (status != NfcStatus.enabled) {
        state = DocumentReaderNfcUnavailable();
      } else if (state is DocumentReaderNfcUnavailable) {
        // NFC was switched on again after we reported it unavailable.
        state = DocumentReaderPending();
      }
      _addLog('NFC status: $status');
    } catch (e) {
      _addLog('Failed to get NFC status: $e');
    }
  }

  String getLogs() {
    return '- ${_log.join('\n-')}';
  }

  String getSensitiveLogs() {
    return '- ${_sensitiveLog.join('\n-')}';
  }

  void reset() {
    _isCancelled = false;
    state = DocumentReaderPending();
  }

  /// Whether the reader takes the iOS paths. Tests run on the host and set
  /// this to cover them.
  @visibleForTesting
  static bool Function() isIOS = () => Platform.isIOS;

  /// iOS: after [DocumentReaderSessionEnded], carries on with a new NFC
  /// session where the read stopped. Called when the user taps to continue.
  void resumeAfterSessionEnded() {
    final resume = _resumeAfterSessionEnded;
    if (resume != null && !resume.isCompleted) resume.complete();
  }

  Completer<void>? _resumeAfterSessionEnded;

  Future<void> cancel() async {
    _isCancelled = true;
    resumeAfterSessionEnded();
    // Aborts an in-flight poll/transceive immediately instead of leaving the
    // cancel flag to be noticed only at the next _reconnectionLoop iteration
    // boundary - without this, cancelling while nfc.connect() is blocked
    // waiting for a tag has no visible effect until that poll times out on
    // its own.
    await nfc.forceCleanup();
  }

  Future<bool> tryAuthenticateWithBAC() async {
    try {
      await dataGroupReader.startSession();
      return true;
    } catch (e) {
      return false;
    }
  }

  // First to Auth method is BAC if fail set to PACE
  Future<(DocType, RawDocumentData)?> readDocument({
    required IosNfcMessageMapper iosNfcMessages,
    NonceAndSessionId? activeAuthenticationParams,
  }) async {
    await _initRead(iosNfcMessages);

    if (state is DocumentReaderNfcUnavailable) {
      return null;
    }

    _setState(DocumentReaderConnecting());
    try {
      await _reconnectionLoop(
        authMethod: _AuthMethod.none,
        whenConnected: () async {
          if (!nfc.isConnected()) {
            await nfc.connect(iosAlertMessage: iosNfcMessages(DocumentReaderConnecting()));
          }
        },
      );
      if (state is DocumentReaderCancelled) return null;
    } catch (e) {
      // Previously this initial connect() call was unwrapped, so a timeout
      // waiting for a tag (e.g. common with driving licences) threw straight
      // out of readDocument() uncaught, past every state transition below -
      // the caller's generic catch swallowed it with just a debugPrint,
      // leaving the UI frozen on "Connecting" forever with no retry option.
      await _failure('Failure connecting to document', e);
      return null;
    }

    _AuthMethod method = _AuthMethod.bac;
    _setState(DocumentReaderAuthenticating());
    final bacSuccess = await tryAuthenticateWithBAC();

    if (!bacSuccess) {
      method = _AuthMethod.pace;
      _setState(DocumentReaderReadingCardAccess());
      try {
        await _reconnectionLoop(
          authMethod: _AuthMethod.none,
          whenConnected: () async => documentParser.parseEfCardAccess(await dataGroupReader.readEfCardAccess()),
        );
        if (state is DocumentReaderCancelled) return null;
      } catch (e) {
        await _failure('Failure reading Ef.CardAccess', e);
        return null;
      }

      _setState(DocumentReaderAuthenticating());
      try {
        await _reconnectionLoop(
          authMethod: _AuthMethod.none,
          whenConnected: () async => dataGroupReader.startSessionPACE(documentParser.cardAccess),
        );
        if (state is DocumentReaderCancelled) return null;
      } catch (e) {
        await _failure('Failure authenticating with PACE', e);
        return null;
      }
    }

    if (!_efComRead) {
      _setState(DocumentReaderReadingCOM());
      try {
        await _reconnectionLoop(
          authMethod: method,
          whenConnected: () async => documentParser.parseEfCOM(await dataGroupReader.readEfCOM()),
        );
        if (state is DocumentReaderCancelled) return null;
        _efComRead = true;
      } catch (e) {
        await _failure('Failure reading Ef.COM', e);
        return null;
      }
    }

    final shares = _dataGroupShares();

    // isMandatory: DG1, DG2 are mandatory; DG15 is mandatory if provided
    for (final (dataGroup, read, parse, isMandatory) in [
      (DataGroups.dg1, dataGroupReader.readDG1, documentParser.parseDG1, true),
      (DataGroups.dg2, dataGroupReader.readDG2, documentParser.parseDG2, true),
      (DataGroups.dg3, dataGroupReader.readDG3, documentParser.parseDG3, false),
      (DataGroups.dg4, dataGroupReader.readDG4, documentParser.parseDG4, false),
      (DataGroups.dg5, dataGroupReader.readDG5, documentParser.parseDG5, false),
      (DataGroups.dg6, dataGroupReader.readDG6, documentParser.parseDG6, false),
      (DataGroups.dg7, dataGroupReader.readDG7, documentParser.parseDG7, false),
      (DataGroups.dg8, dataGroupReader.readDG8, documentParser.parseDG8, false),
      (DataGroups.dg9, dataGroupReader.readDG9, documentParser.parseDG9, false),
      (DataGroups.dg10, dataGroupReader.readDG10, documentParser.parseDG10, false),
      (DataGroups.dg11, dataGroupReader.readDG11, documentParser.parseDG11, false),
      (DataGroups.dg12, dataGroupReader.readDG12, documentParser.parseDG12, false),
      (DataGroups.dg13, dataGroupReader.readDG13, documentParser.parseDG13, false),
      (DataGroups.dg14, dataGroupReader.readDG14, documentParser.parseDG14, false),
      (DataGroups.dg15, dataGroupReader.readDG15, documentParser.parseDG15, true),
      (DataGroups.dg16, dataGroupReader.readDG16, documentParser.parseDG16, false),
    ]) {
      final share = shares[dataGroup];
      if (share == null) {
        continue;
      }

      final dgName = dataGroup.getName();
      if (_dataGroups.containsKey(dgName)) {
        // Already read (and parsed) successfully on a prior attempt; a
        // retry after a later DG failed should not pay to re-fetch this one.
        continue;
      }

      DocumentReaderReadingDataGroup stateAt(double progress) => DocumentReaderReadingDataGroup(
        dataGroup: dgName,
        progress: progress,
        shareBefore: share.before,
        share: share.size,
      );

      _setState(stateAt(0.0));
      Uint8List? bytes;

      // First, read the bytes from the chip
      try {
        _furthestBytesRead = 0;
        await _reconnectionLoop(
          authMethod: method,
          whenConnected: () async {
            bytes = await read(
              onProgress: (bytesRead, total) {
                if (bytesRead > _furthestBytesRead) {
                  _furthestBytesRead = bytesRead;
                  _progressMarker++;
                }
                _setChunkProgress(stateAt((bytesRead / total).clamp(0.0, 1.0)));
              },
            );
            final hexData = bytes!.hex();
            if (hexData.isNotEmpty) {
              _dataGroups[dgName] = hexData;
            }
          },
        );
        if (state is DocumentReaderCancelled) {
          return null;
        }
      } catch (e) {
        // _reconnectionLoop only reaches here by rethrowing after exhausting
        // its retries (a cancellation returns via _setToCancelState() above
        // instead of throwing), so this is a genuine, persistent read
        // failure. Optional DGs are already allowed to fail to parse without
        // aborting the whole document (below) - a DG that can't be read at
        // all deserves the same treatment, not a harder failure mode.
        if (isMandatory) {
          await _failure('Failure reading data group $dataGroup', e);
          return null;
        }
        _addLog('Failed to read optional data group $dataGroup: $e');
        continue;
      }

      // Then, parse the bytes (can fail for optional DGs)
      if (bytes != null) {
        try {
          parse(bytes!);
        } catch (e) {
          if (isMandatory) {
            await _failure('Failure parsing mandatory data group $dataGroup', e);
            return null;
          } else {
            _addLog('Failed to parse optional data group $dataGroup: $e');
          }
        }
      }
    }

    if (!_efSodRead) {
      _setState(DocumentReaderReadingSOD());
      try {
        await _reconnectionLoop(
          authMethod: method,
          whenConnected: () async => documentParser.parseEfSOD(await dataGroupReader.readEfSOD()),
        );
        if (state is DocumentReaderCancelled) {
          return null;
        }
        _efSodRead = true;
      } catch (e) {
        await _failure('Failure reading SOD', e);
        return null;
      }
    }

    Uint8List? aaSig;
    // Active Authentication proves the chip holds the private key matching the
    // AA public key stored on the chip (DG15 for passports/ID cards, DG13 for
    // driving licences). If the chip carries no such key there is nothing to
    // challenge, so attempting it makes the chip reply 6A88 "referenced data
    // not found" (or 6D00/6A81). This is common for documents that rely on
    // Chip Authentication (EAC) instead of AA, e.g. many UK passports. Only
    // attempt AA when the AA key is actually present; the issuer accepts a
    // missing AA signature for such documents (passive authentication of the
    // SOD still applies).
    final chipSupportsAA = documentParser.documentSupportsActiveAuthentication();
    if (activeAuthenticationParams != null && !chipSupportsAA) {
      _addLog("Skipping Active Authentication: AA public key not present on chip");
    }
    if (activeAuthenticationParams != null && chipSupportsAA) {
      _setState(DocumentReaderActiveAuthentication());
      try {
        await _reconnectionLoop(
          authMethod: method,
          whenConnected: () async {
            try {
              aaSig = await dataGroupReader.activeAuthenticate(stringToUint8List(activeAuthenticationParams.nonce));
            } on DocumentError catch (e) {
              // Some chips advertise no usable AA key and reject the command
              // outright. Treat these "not supported" status words as AA being
              // unavailable and skip, rather than failing the whole read.
              if (e.code == StatusWord.invalidInstructionCode || // 6D00
                  e.code == StatusWord.referencedDataNotFound || // 6A88
                  e.code == StatusWord.notSupported) {
                // 6A81
                _addLog("Active Authentication not supported by chip (${e.code}), skipping");
                return;
              }
              rethrow;
            }
          },
        );
        if (state is DocumentReaderCancelled) {
          return null;
        }
      } catch (e) {
        await _failure('Failure active authentication', e);
        return null;
      }
    }

    _setState(DocumentReaderSuccess());

    await nfc.disconnect();

    final document = documentParser.createDocument();
    final result = RawDocumentData(
      dataGroups: Map<String, String>.from(_dataGroups),
      efSod: documentParser.sod.toBytes().hex(),
      sessionId: activeAuthenticationParams?.sessionId,
      nonce: activeAuthenticationParams != null ? stringToUint8List(activeAuthenticationParams.nonce) : null,
      aaSignature: aaSig,
    );

    // The read completed fully: there is nothing left to resume, so the
    // cross-attempt caches above must not leak into whatever readDocument()
    // call comes next - otherwise a second read (of the same or a different
    // document, on a reused reader instance) would see these DGs/EF.COM/
    // EF.SOD as "already read" and skip reading the chip almost entirely.
    _dataGroups.clear();
    _efComRead = false;
    _efSodRead = false;

    return (document, result);
  }

  /// The part of all the data groups' bytes that each data group to read is
  /// expected to take up, as where it starts ([before]) and how much it
  /// spans ([size]), both as a fraction of the total.
  Map<DataGroups, ({double before, double size})> _dataGroupShares() {
    final toRead = DataGroups.values.where(
      (dataGroup) => config.shouldRead(dataGroup) && documentParser.documentContainsDataGroup(dataGroup),
    );
    final totalBytes = toRead.fold(0, (sum, dataGroup) => sum + _typicalDataGroupBytes[dataGroup]!);

    var bytesBefore = 0;
    final shares = <DataGroups, ({double before, double size})>{};
    for (final dataGroup in toRead) {
      final bytes = _typicalDataGroupBytes[dataGroup]!;
      shares[dataGroup] = (before: bytesBefore / totalBytes, size: bytes / totalBytes);
      bytesBefore += bytes;
    }
    return shares;
  }

  Future<void> _setToCancelState() async {
    await _setState(DocumentReaderCancelling());
    await nfc.disconnect();
    if (!ref.mounted) {
      return;
    }
    await _setState(DocumentReaderCancelled());
  }

  /// Only the user closing the NFC sheet is a cancel. iOS ending the session
  /// itself ("Session invalidated unexpectedly", e.g. after the chip stopped
  /// answering) is a lost connection that a new session can recover from.
  bool _isCancelException(Exception e) {
    final text = e.toString().toLowerCase();
    return text.contains('sessioncanceled') || text.contains('invalidated by user');
  }

  /// iOS refuses a new reader session for a moment after the previous one
  /// ended ("System resource unavailable", NFCError 203).
  static bool _isNfcBusy(Object e) => e.toString().toLowerCase().contains('system resource unavailable');

  /// While iOS turns down new sessions: how often to try again, and for how
  /// long before asking the user again. iOS gives no way to know when NFC is
  /// free again; a refused attempt shows nothing on screen.
  static const _iosNfcBusyRetryInterval = Duration(seconds: 1);
  static const _iosNfcBusyMaxWait = Duration(seconds: 30);

  /// How long the open session keeps looking for the document after the
  /// connection dropped, with the NFC sheet still on screen. Long enough to
  /// lift the phone and put it back.
  static const _iosRestartPollingTimeout = Duration(seconds: 10);

  Future<void> _retryConnection(Object cause) async {
    dataGroupReader.reset();
    if (isIOS()) {
      if (nfc.isConnected()) {
        try {
          // The session is still there, only the tag is gone: look for it
          // again in the same session, so the NFC sheet stays on screen. If
          // iOS ended the session, this fails right away instead.
          await nfc.reconnect().timeout(_iosRestartPollingTimeout);
          return;
        } catch (e) {
          // The user closed the sheet: a cancel, not a reason to ask again.
          if (e is Exception && _isCancelException(e)) rethrow;
          // The session ended under us, or polling did not find the tag in
          // time. Do not restart polling again on top of a pending one.
          _addLog('Restart polling failed: $e');
        }
      }
      await nfc.forceCleanup();
      // iOS ended the session, so its sheet is gone. If the app wants to, ask
      // the user to carry on rather than opening a new sheet out of the blue -
      // except when iOS only turned down the last attempt: then the user
      // already asked for it.
      if (config.askToResumeAfterSessionEnded && !_isNfcBusy(cause)) {
        await _waitForUserToResume();
        if (_isCancelled) return;
      }
      await _startNewIosSession();
    } else {
      // On Android, always force-finish the plugin session before re-polling.
      // After a TagLostException the Dart timeout may cancel poll() while the
      // plugin still holds a stale IsoDep; calling forceCleanup() prevents
      // subsequent connect/transceive calls from failing with IOException.
      await nfc.forceCleanup();
      await nfc.connect().timeout(Duration(seconds: 10));
    }
  }

  Future<void> _waitForUserToResume() async {
    final resume = _resumeAfterSessionEnded = Completer<void>();
    await _setState(DocumentReaderSessionEnded(_stepOf(state)));
    _addLog('NFC session ended by iOS; waiting for the user to continue');
    await resume.future;
    _resumeAfterSessionEnded = null;
  }

  /// Opens a new NFC session. While iOS turns it down ("System resource
  /// unavailable"), shows that the reader waits for NFC and tries again every
  /// second, for at most [_iosNfcBusyMaxWait].
  Future<void> _startNewIosSession() async {
    final giveUpAt = DateTime.now().add(_iosNfcBusyMaxWait);
    await _setReconnecting();
    while (true) {
      if (_isCancelled) return;
      try {
        final message = _iosNfcMessageMapper?.call(state);
        if (message != null) {
          await nfc.connect(iosAlertMessage: message).timeout(const Duration(seconds: 15));
        } else {
          await nfc.connect().timeout(const Duration(seconds: 15));
        }
        await _setReconnecting();
        return;
      } catch (e) {
        if (!_isNfcBusy(e) || DateTime.now().isAfter(giveUpAt)) rethrow;
        final current = state;
        if (current is! DocumentReaderReconnecting || !current.waitingForNfc) {
          await _setReconnecting(waitingForNfc: true);
        }
        await Future.delayed(_iosNfcBusyRetryInterval);
      }
    }
  }

  /// The step the read is on, through any reconnecting or session-ended state.
  static DocumentReaderState _stepOf(DocumentReaderState s) => switch (s) {
    DocumentReaderReconnecting(:final previousState) => previousState,
    DocumentReaderSessionEnded(:final previousState) => previousState,
    _ => s,
  };

  Future<void> _reconnectionLoop({
    required _AuthMethod authMethod,
    required Function whenConnected,
    int numAttempts = 5,
  }) async {
    // Upper bound on all attempts, including those that made progress, so a
    // chip that keeps dropping out still ends in a failure eventually.
    const maxAttemptsWithProgress = 25;
    var total = 0;
    for (int i = 1; i <= numAttempts; ++i) {
      if (!ref.mounted) {
        return;
      }
      if (_isCancelled) {
        return await _setToCancelState();
      }
      total++;
      final progressBefore = _progressMarker;
      try {
        await whenConnected();
        if (state case DocumentReaderReconnecting(:final previousState)) {
          await _setState(previousState);
        }
        return;
      } on Exception catch (e) {
        // Check for cancellation before giving up on attempt count, so a
        // cancel on the very last attempt is still reported as Cancelled
        // rather than as a generic failure.
        if (_isCancelled || _isCancelException(e)) {
          return await _setToCancelState();
        }
        if (e is PACEKeyRejectedError) {
          // The chip refuses this key again on every retry, and it may answer
          // slower after each refusal. Only another key can help.
          _addLog('Not retrying: the chip rejected the access key');
          rethrow;
        }
        if (_progressMarker > progressBefore && total < maxAttemptsWithProgress) {
          // This attempt read new data before it failed: it does not use up
          // the budget.
          _addLog('Attempt $i read up to byte $_furthestBytesRead before failing; not counted');
          i--;
        } else if (i >= numAttempts) {
          _addLog('Rethrow on attempt $i');
          rethrow;
        }
        // Surface the connection loss to the UI immediately, rather than only
        // after every retry has been exhausted - a silent retry loop looks
        // identical to a healthy read in progress, so the user has no signal
        // to reposition the document until it's too late to matter. When iOS
        // turned the session down, say that it waits for NFC instead.
        await _setReconnecting(waitingForNfc: _isNfcBusy(e));
        // iOS turns down new sessions for a moment after one ended; retrying
        // at once only uses up the attempts (all five within about a second).
        await Future.delayed(_isNfcBusy(e) ? _iosNfcBusyRetryInterval : const Duration(milliseconds: 300));
        _addLog('Retry $total (Reason: $e)');
        try {
          await _retryConnection(e);
        } catch (e2) {
          // _retryConnection() re-polls for the tag, which on iOS/Android
          // shows the NFC prompt again. If the user (or the OS) cancels
          // *that* prompt, the resulting exception must not be silently
          // discarded here - it needs the same cancellation check as the
          // original error above.
          _addLog('Retry connection failed: $e2');
          if (_isCancelled || (e2 is Exception && _isCancelException(e2))) {
            return await _setToCancelState();
          }
          if (_isNfcBusy(e2) && total < maxAttemptsWithProgress) {
            // iOS has not released NFC yet: not the document's fault, so it
            // does not use up the budget. The cap still ends it eventually.
            i--;
          }
          // Reconnect didn't succeed for a non-cancel reason; there is no
          // live connection to re-authenticate against yet, so move on to
          // the next attempt instead of calling startSession/startSessionPACE.
          continue;
        }

        if (authMethod != _AuthMethod.none) {
          try {
            authMethod == _AuthMethod.bac
                ? await dataGroupReader.startSession()
                : await dataGroupReader.startSessionPACE(documentParser.cardAccess);
          } catch (e3) {
            _addLog('Retry authenticate failed: $e3');
            if (_isCancelled || (e3 is Exception && _isCancelException(e3))) {
              return await _setToCancelState();
            }
            if (e3 is PACEKeyRejectedError) rethrow;
          }
        }
      }
    }
  }

  /// Marks the read as transiently reconnecting after a retryable error
  /// (e.g. tag lost), without losing track of the step the read was actually
  /// on - unwraps an already-reconnecting state instead of nesting, so
  /// repeated retries within the same step don't pile up wrapper layers.
  Future<void> _setReconnecting({bool waitingForNfc = false}) async {
    await _setState(DocumentReaderReconnecting(_stepOf(state), waitingForNfc: waitingForNfc));
  }

  Future<void> _setState(DocumentReaderState s) async {
    if (!ref.mounted) {
      return;
    }
    _addLog('Setting state to $s');
    state = s;
    final message = _iosNfcMessageMapper?.call(state);
    if (message != null && nfc.isConnected()) {
      _lastIosAlertMessage = message;
      await nfc.setIosAlertMessage(message);
    }
  }

  /// Progress within a data group, reported after every chunk the chip sends.
  /// The state follows every chunk, but the log line and the iOS alert only
  /// follow when the alert text changes: the photo comes in many chunks, and a
  /// line per chunk would bury the useful lines in the logs a failure carries,
  /// while the alert text changes far less often. The data group itself is
  /// logged once, when its read starts.
  void _setChunkProgress(DocumentReaderReadingDataGroup s) {
    if (!ref.mounted) {
      return;
    }
    state = s;
    final message = _iosNfcMessageMapper?.call(s);
    if (message == null || message == _lastIosAlertMessage || !nfc.isConnected()) {
      return;
    }
    _lastIosAlertMessage = message;
    unawaited(
      nfc.setIosAlertMessage(message).catchError((Object e) {
        _addLog('Failed to update the iOS NFC message: $e');
      }),
    );
  }

  void _addLog(String log) {
    _addNonSensitiveLog(log);
    _addSensitiveLog(log);
  }

  void _addNonSensitiveLog(String log) {
    _log.add(log);
    debugPrint(log);
  }

  void _addSensitiveLog(String log) {
    _sensitiveLog.add(log);
  }

  Future<void> _initRead(IosNfcMessageMapper mapper) async {
    _log = [];
    _sensitiveLog = [];
    _iosNfcMessageMapper = mapper;
    _lastIosAlertMessage = null;
    _isCancelled = false;
    await checkNfcAvailability();
    if (state is! DocumentReaderNfcUnavailable) {
      if (nfc.isConnected()) {
        await nfc.disconnect();
      } else if (!isIOS()) {
        // Android: start every readout from a known reader-mode state.
        // disconnect() only calls FlutterNfcKit.finish() when a tag was actually
        // acquired, so a poll cancelled or abandoned before that leaves the
        // plugin's reader mode enabled until its own poll timeout fires.
        // forceCleanup() finishes any such session; the delay gives NFC
        // discovery time to settle before we re-enable reader mode.
        await nfc.forceCleanup();
        await Future.delayed(const Duration(milliseconds: 300));
      }
    }
  }

  Future<void> _failure(String context, Object latestError) async {
    _addNonSensitiveLog("$context: $latestError");

    if (latestError is SensitiveException) {
      _addSensitiveLog("$context: ${latestError.logWithSensitiveData()}");
    } else {
      _addSensitiveLog("$context: $latestError");
    }

    final logs = getLogs();
    final sensitiveLogs = getSensitiveLogs();

    state = DocumentReaderFailed(error: _readingErrorFor(latestError), logs: logs, sensitiveLogs: sensitiveLogs);
    await nfc.disconnect();
  }

  DocumentReadingError _readingErrorFor(Object error) {
    if (error is PACEKeyRejectedError) {
      return DocumentReadingError.accessKeyRejected;
    }
    if (NfcProviderError.isTagLost(error)) {
      return DocumentReadingError.tagLost;
    }
    return DocumentReadingError.unknown;
  }

  @override
  DocumentReaderState build() {
    checkNfcAvailability();
    ref.onDispose(cancel);
    return DocumentReaderPending();
  }
}

class DocumentReaderState {}

class DocumentReaderNfcUnavailable extends DocumentReaderState {}

class DocumentReaderPending extends DocumentReaderState {}

class DocumentReaderCancelled extends DocumentReaderState {}

class DocumentReaderCancelling extends DocumentReaderState {}

class DocumentReaderFailed extends DocumentReaderState {
  DocumentReaderFailed({required this.error, required this.logs, required this.sensitiveLogs});

  final String logs;
  final String sensitiveLogs;
  final DocumentReadingError error;
}

class DocumentReaderConnecting extends DocumentReaderState {}

class DocumentReaderReadingCardAccess extends DocumentReaderState {}

class DocumentReaderReadingSOD extends DocumentReaderState {}

class DocumentReaderReadingCOM extends DocumentReaderState {}

class DocumentReaderAuthenticating extends DocumentReaderState {}

class DocumentReaderReadingDataGroup extends DocumentReaderState {
  DocumentReaderReadingDataGroup({
    required this.dataGroup,
    required this.progress,
    this.shareBefore = 0.0,
    this.share = 1.0,
  });
  final String dataGroup;

  /// Fraction (0 to 1) of this data group that has been read.
  final double progress;

  /// Fraction of the bytes of all data groups to read that come before this
  /// data group, and that this data group takes up itself.
  final double shareBefore;
  final double share;
}

class DocumentReaderActiveAuthentication extends DocumentReaderState {}

class DocumentReaderSuccess extends DocumentReaderState {}

/// Set while a retryable error (e.g. tag lost, connection drop) is being
/// retried internally, before the retry budget is exhausted. [previousState]
/// is the step the read was on when the connection dropped, so UI progress
/// indicators can keep showing it - only the tip/message shown to the user
/// needs to change, e.g. to ask them to reposition the document.
class DocumentReaderReconnecting extends DocumentReaderState {
  DocumentReaderReconnecting(this.previousState, {this.waitingForNfc = false});
  final DocumentReaderState previousState;

  /// iOS only: the reader wants a new NFC session, but iOS keeps turning it
  /// down for now ("System resource unavailable"). The reader tries again in
  /// the background; no NFC sheet is on screen meanwhile.
  final bool waitingForNfc;
}

/// iOS only: iOS ended the NFC session during the read, so its sheet is gone.
/// The read keeps its progress ([previousState] is the step it was on) and
/// waits for [DocumentReader.resumeAfterSessionEnded] to open a new session.
class DocumentReaderSessionEnded extends DocumentReaderState {
  DocumentReaderSessionEnded(this.previousState);
  final DocumentReaderState previousState;
}

enum DocumentReadingError {
  unknown,
  timeoutWaitingForTag,
  tagLost,
  failedToInitiateSession,
  invalidatedByUser,

  /// The chip refused the access key during PACE: the MRZ or CAN the key was
  /// derived from does not belong to this document. Reading again with the
  /// same data fails the same way, so ask for the data again first.
  accessKeyRejected,
}

// Typical size in bytes of each data group. The real size is only known once
// a data group is being read, so these decide how big a part of the progress
// each data group gets. The photos are by far the largest.
const _typicalDataGroupBytes = <DataGroups, int>{
  DataGroups.dg1: 100,
  DataGroups.dg2: 20000,
  DataGroups.dg3: 10000,
  DataGroups.dg4: 10000,
  DataGroups.dg5: 10000,
  DataGroups.dg6: 20000,
  DataGroups.dg7: 5000,
  DataGroups.dg8: 500,
  DataGroups.dg9: 500,
  DataGroups.dg10: 500,
  DataGroups.dg11: 200,
  DataGroups.dg12: 200,
  DataGroups.dg13: 500,
  DataGroups.dg14: 1000,
  DataGroups.dg15: 300,
  DataGroups.dg16: 100,
};

// The data groups take most of the progress, as they are by far the largest
// transfer. The steps before and after them are quick.
const _dataGroupsStart = 0.25;
const _dataGroupsEnd = 0.85;

double progressForState(DocumentReaderState state) {
  return switch (state) {
    DocumentReaderPending() => 0.0,
    DocumentReaderCancelled() => 0.0,
    DocumentReaderCancelling() => 0.0,
    DocumentReaderFailed() => 0.0,
    DocumentReaderConnecting() => 0.0,
    DocumentReaderReadingCardAccess() => 0.1,
    DocumentReaderAuthenticating() => 0.15,
    DocumentReaderReadingCOM() => 0.2,
    DocumentReaderReadingDataGroup(:final progress, :final shareBefore, :final share) =>
      _dataGroupsStart + (_dataGroupsEnd - _dataGroupsStart) * (shareBefore + progress * share),
    DocumentReaderReadingSOD() => 0.9,
    DocumentReaderReconnecting(:final previousState) => progressForState(previousState),
    DocumentReaderSessionEnded(:final previousState) => progressForState(previousState),
    DocumentReaderActiveAuthentication() => 0.95,
    DocumentReaderSuccess() => 1.0,
    _ => throw Exception('unexpected state: $state'),
  };
}
