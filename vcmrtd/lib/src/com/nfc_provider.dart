// Created by Crt Vavros, copyright © 2022 ZeroPass. All rights reserved.
import 'dart:io';
import 'dart:typed_data';
import 'package:vcmrtd/vcmrtd.dart';
import 'package:vcmrtd/extensions.dart';
import 'package:logging/logging.dart';

import 'package:flutter_nfc_kit/flutter_nfc_kit.dart';

enum NfcStatus { notSupported, disabled, enabled }

class NfcProviderError extends ComProviderError {
  NfcProviderError([super.message]);
  NfcProviderError.fromException(Exception e) : super(e.toString());

  // The plugin reports a lost tag as a generic "Communication error" and
  // carries the platform's own text in the details: Android's
  // TagLostException message and the English iOS description of
  // NFCReaderError.readerTransceiveErrorTagConnectionLost. On iOS a chip that
  // stops answering also shows up as a tag response error, a tag that is no
  // longer connected, or iOS ending the session itself.
  // Android says "Transceive failed" when it does not know yet that the tag is
  // gone, which is what taking the card away gives most of the time.
  static final _tagLostPattern = RegExp(
    r'tag was lost|transceive failed|tag connection lost|tag response error|tag is not connected|session invalidated unexpectedly',
    caseSensitive: false,
  );

  // Matches on text because PACE rewraps every exception in a PACEError that
  // only keeps the original message.
  static bool isTagLost(Object error) => _tagLostPattern.hasMatch(error.toString());

  @override
  String toString() => 'NfcProviderError: $message';
}

class NfcProvider extends ComProvider {
  static final _log = Logger('nfc.provider');

  Duration timeout = const Duration(seconds: 10);

  /// [Android] Default timeout.
  NfcProvider() : super(_log);

  NFCTag? _tag;

  /// On iOS, sets NFC reader session alert message.
  Future<void> setIosAlertMessage(String message) async {
    if (Platform.isIOS) {
      return await FlutterNfcKit.setIosAlertMessage(message);
    }
  }

  static Future<NfcStatus> get nfcStatus async {
    NFCAvailability a = await FlutterNfcKit.nfcAvailability;
    switch (a) {
      case NFCAvailability.disabled:
        return NfcStatus.disabled;
      case NFCAvailability.available:
        return NfcStatus.enabled;
      default:
        return NfcStatus.notSupported;
    }
  }

  @override
  Future<void> reconnect() async {
    await FlutterNfcKit.iosRestartPolling();
  }

  @override
  Future<void> connect({
    Duration? timeout,
    String iosAlertMessage = "Hold your iPhone near the biometric Passport",
  }) async {
    if (isConnected()) {
      return;
    }

    try {
      _tag = await FlutterNfcKit.poll(
        timeout: timeout ?? this.timeout,
        iosAlertMessage: iosAlertMessage,
        readIso14443A: true,
        readIso14443B: true,
        readIso18092: false,
        readIso15693: false,
        extraReaderPresenceCheckDelay: Duration(seconds: 2),
      );
      if (_tag!.type != NFCTagType.iso7816) {
        _log.info("Ignoring non ISO-7816 tag: ${_tag!.type}");
        return await disconnect();
      }
    } on Exception catch (e) {
      throw NfcProviderError.fromException(e);
    }
  }

  @override
  Future<void> disconnect({String? iosAlertMessage, String? iosErrorMessage}) async {
    if (isConnected()) {
      _log.debug("Disconnecting");
      try {
        _tag = null;
        return await FlutterNfcKit.finish(iosAlertMessage: iosAlertMessage, iosErrorMessage: iosErrorMessage);
      } on Exception catch (e) {
        throw NfcProviderError.fromException(e);
      }
    }
  }

  /// Clears internal tag state and forces the plugin to finish any active or
  /// partially-initialised NFC session. Safe to call even when not connected
  /// (e.g. after a Dart timeout cancelled a poll future).
  Future<void> forceCleanup() async {
    _tag = null;
    try {
      await FlutterNfcKit.finish();
    } catch (_) {}
  }

  @override
  bool isConnected() {
    return _tag != null;
  }

  @override
  Future<Uint8List> transceive(final Uint8List data, {Duration? timeout}) async {
    try {
      return await FlutterNfcKit.transceive(data, timeout: timeout ?? this.timeout);
    } on Exception catch (e) {
      throw NfcProviderError.fromException(e);
    }
  }
}
