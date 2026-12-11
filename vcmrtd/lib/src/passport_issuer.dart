import 'dart:convert';

// foundation.dart re-exports meta's @visibleForTesting, so it replaces the
// former package:meta import outright.
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:vcmrtd/vcmrtd.dart';

/// Face verification configuration the issuer announces for one document
/// session.
///
/// The announcement's *presence* is the signal that face verification applies:
/// the issuer includes it in the start-validation response whenever its policy
/// enables face verification, and the app must skip the whole face
/// verification step when it is absent. There is deliberately no `enabled`
/// flag inside.
class FaceVerificationConfig {
  /// Browser/app-reachable origin of the Regula Face API the liveness session
  /// must run against — the same service the issuer matches against, so the
  /// liveness transaction id resolves at issuance. Always an absolute https
  /// URL; an announcement carrying anything else is treated as absent.
  final String faceApiUrl;

  const FaceVerificationConfig({required this.faceApiUrl});
}

/// Result of starting a validation session at the passport issuer:
/// the anti-replay [nonceAndSessionId] for active authentication, plus the
/// issuer's [faceVerification] announcement when face verification applies to
/// this session.
class StartValidationResult {
  final NonceAndSessionId nonceAndSessionId;

  /// Present iff the issuer requires the face verification step for this
  /// session; `null` means the app skips it entirely.
  final FaceVerificationConfig? faceVerification;

  StartValidationResult({required this.nonceAndSessionId, this.faceVerification});
}

/// The OpenID4VCI offer for age mdocs that the age verification endpoint returns.
class AgeVerificationOffer {
  final String openIdCredentialOfferUri;
  final String avVciUri;

  /// The one-time code the wallet sends with the offer; it is not in the links.
  final String txCode;

  AgeVerificationOffer({required this.openIdCredentialOfferUri, required this.avVciUri, required this.txCode});
}

/// Interface for passport issuance http requests so they can be mocked/spied in the integration tests
abstract class PassportIssuer {
  /// Starts a session at the passport issuer server, which will return a nonce and
  /// session id to be used during passport reading to prove the readout is not a replay,
  /// along with the issuer's face verification announcement (when it applies).
  Future<StartValidationResult> startSessionAtPassportIssuer();

  /// Initiates the issuance session at the irma server and returns a session pointer,
  /// which the app will use to start the normal issuance session flow.
  Future<IrmaSessionPointer> startIrmaIssuanceSession(RawDocumentData documentDataResult, DocumentType docType);

  /// Sends an ICAO 9303 document scan (passport, ID card) to the age verification endpoint
  /// and returns the offer for age mdocs with its one-time code.
  Future<AgeVerificationOffer> startAgeVerification(RawDocumentData documentDataResult);

  /// Only verifies the passport scanning result without starting an irma issuance session
  Future<VerificationResponse> verifyPassport(RawDocumentData passportDataResult);

  /// Only verifies the driving licence scanning result without starting an irma issuance session
  Future<VerificationResponse> verifyDrivingLicence(RawDocumentData drivingLicenceDataResult);
}

/// Default passport issuer implementation that is used in production and talks to actual
/// passport issuer & irma servers
class DefaultPassportIssuer implements PassportIssuer {
  final String hostName;

  /// Hosts the server-supplied `irma_server_url` is allowed to point at.
  ///
  /// The IRMA JWT posted to that URL contains the raw biometric passport scan
  /// data, so a compromised issuer (or an http/MiTM path) must not be able to
  /// redirect it to an arbitrary host. When not provided, the allowlist
  /// defaults to the host of [hostName], i.e. the biometric data may only be
  /// sent back to the configured issuer origin.
  final Set<String> allowedIrmaHosts;

  DefaultPassportIssuer({required this.hostName, Iterable<String>? allowedIrmaHosts})
    : allowedIrmaHosts = {
        ...?allowedIrmaHosts,
        if (allowedIrmaHosts == null) ...{if (Uri.tryParse(hostName)?.host case final String h when h.isNotEmpty) h},
      };

  /// Validates a server-supplied session URL before biometric data is posted
  /// to it. The URL must be absolute, use https and target a host on
  /// [allowedIrmaHosts]. Throws [Exception] otherwise.
  @visibleForTesting
  Uri validateSessionUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isAbsolute || uri.host.isEmpty) {
      throw Exception('Invalid session URL supplied by the issuer');
    }
    if (uri.scheme != 'https') {
      throw Exception('Refusing to post biometric data over non-https session URL');
    }
    if (!allowedIrmaHosts.contains(uri.host)) {
      throw Exception('Session URL host "${uri.host}" is not in the allowed host list');
    }
    return uri;
  }

  // Start a passport issuer session (so not irma session yet)
  @override
  Future<StartValidationResult> startSessionAtPassportIssuer() async {
    final storeResp = await http.post(
      Uri.parse('$hostName/api/start-validation'),
      headers: {'Content-Type': 'application/json'},
    );
    if (storeResp.statusCode != 200) {
      throw Exception('Store failed: ${storeResp.statusCode} ${storeResp.body}');
    }

    return parseStartValidationResponse(json.decode(storeResp.body));
  }

  /// Whether a server-supplied `face_api_url` may be used as the destination
  /// of the liveness session.
  ///
  /// The user's liveness selfie is uploaded to this URL, so it is held to the
  /// same absolute-https rule as [validateSessionUrl]. There is no host
  /// allowlist here: the Face API legitimately runs on a different host from
  /// the issuer, so allowlisting it needs its own configured list, the way
  /// [allowedIrmaHosts] is plumbed.
  @visibleForTesting
  static bool isValidFaceApiUrl(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !uri.isAbsolute || uri.scheme != 'https' || uri.host.isEmpty) return false;
    // A host containing whitespace (percent-encoded by Uri, so it survives the
    // checks above) is never a real Face API host.
    return !RegExp(r'\s').hasMatch(url);
  }

  /// Parses a start-validation response body.
  ///
  /// The `face_verification` announcement is optional: issuers with face
  /// verification disabled (and issuer versions that predate it) omit the
  /// field. A malformed announcement — not an object, or without a
  /// `face_api_url` that passes [isValidFaceApiUrl] — is treated as absent
  /// rather than rejected: the issuer guarantees a well-formed one, and the
  /// fallback (skipping the step) can never produce an unverified issuance
  /// because the issuer rejects issuance without a liveness transaction
  /// whenever it requires one.
  @visibleForTesting
  static StartValidationResult parseStartValidationResponse(dynamic response) {
    FaceVerificationConfig? faceVerification;
    if (response['face_verification'] case {
      'face_api_url': final String faceApiUrl,
    } when isValidFaceApiUrl(faceApiUrl)) {
      faceVerification = FaceVerificationConfig(faceApiUrl: faceApiUrl);
    } else if (response['face_verification'] != null) {
      // Absence is routine, but a rejected announcement means the issuer sent a
      // shape this parser does not recognise — without a log the app just looks
      // like face verification never applied.
      debugPrint('vcmrtd: ignoring malformed face_verification announcement: ${response['face_verification']}');
    }
    return StartValidationResult(
      nonceAndSessionId: NonceAndSessionId(
        sessionId: response['session_id'].toString(),
        nonce: response['nonce'].toString(),
      ),
      faceVerification: faceVerification,
    );
  }

  /// The passport issuer endpoint that issues the credential for [docType].
  @visibleForTesting
  static String issuanceEndpoint(DocumentType docType) {
    return switch (docType) {
      DocumentType.drivingLicence => "issue-driving-licence",
      DocumentType.passport => "issue-passport",
      DocumentType.identityCard => "issue-id-card",
      DocumentType.residencePermit => "issue-residence-permit",
    };
  }

  // Starts the issuance session with the irma server with passport scan result
  @override
  Future<IrmaSessionPointer> startIrmaIssuanceSession(RawDocumentData documentDataResult, DocumentType docType) async {
    final endpoint = issuanceEndpoint(docType);
    // Create secure data payload
    final payload = documentDataResult.toJson();
    // Get the signed IRMA JWT from the passport issuer
    final responseBody = await _getIrmaSessionJwt(hostName, endpoint, payload);
    final irmaServerUrlParam = responseBody['irma_server_url'];
    final jwtUrlParam = responseBody['jwt'];

    // Start the session
    final sessionResponseBody = await _startIrmaSession(jwtUrlParam, irmaServerUrlParam);
    final sessionPtr = sessionResponseBody['sessionPtr'];

    return IrmaSessionPointer.fromJson(sessionPtr);
  }

  @override
  Future<AgeVerificationOffer> startAgeVerification(RawDocumentData documentDataResult) async {
    final response = await http.post(
      Uri.parse('$hostName/api/age-verification'),
      headers: {'Content-Type': 'application/json'},
      body: json.encode(documentDataResult.toJson()),
    );
    if (response.statusCode != 200) {
      throw Exception('Age verification failed: ${response.statusCode} ${response.body}');
    }

    final body = json.decode(response.body);
    if (body case {
      'openid_credential_offer_uri': final String openIdUri,
      'av_vci_uri': final String avVciUri,
      'tx_code': final String txCode,
    } when openIdUri.isNotEmpty && Uri.tryParse(avVciUri)?.scheme == 'av-vci' && txCode.isNotEmpty) {
      return AgeVerificationOffer(openIdCredentialOfferUri: openIdUri, avVciUri: avVciUri, txCode: txCode);
    }
    throw Exception('Age verification returned no valid offer');
  }

  @override
  Future<VerificationResponse> verifyPassport(RawDocumentData passportDataResult) async {
    final payload = passportDataResult.toJson();

    final String jsonPayload = json.encode(payload);

    final response = await http.post(
      Uri.parse('$hostName/api/verify-passport'),
      headers: {'Content-Type': 'application/json'},
      body: jsonPayload,
    );

    if (response.statusCode != 200) {
      throw Exception('Verification request failed: ${response.statusCode} ${response.body}');
    }

    final responseBody = jsonDecode(response.body);
    return VerificationResponse.fromJson(responseBody);
  }

  @override
  Future<VerificationResponse> verifyDrivingLicence(RawDocumentData passportDataResult) async {
    final payload = passportDataResult.toJson();

    final String jsonPayload = json.encode(payload);

    final response = await http.post(
      Uri.parse('$hostName/api/verify-driving-licence'),
      headers: {'Content-Type': 'application/json'},
      body: jsonPayload,
    );

    if (response.statusCode != 200) {
      throw Exception('Verification request failed: ${response.statusCode} ${response.body}');
    }

    final responseBody = jsonDecode(response.body);
    return VerificationResponse.fromJson(responseBody);
  }

  Future<dynamic> _getIrmaSessionJwt(String hostName, String endpoint, Map<String, dynamic> payload) async {
    final String jsonPayload = json.encode(payload);
    final storeResp = await http.post(
      Uri.parse('$hostName/api/$endpoint'),
      headers: {'Content-Type': 'application/json'},
      body: jsonPayload,
    );
    if (storeResp.statusCode != 200) {
      throw Exception('Store failed: ${storeResp.statusCode} ${storeResp.body}');
    }

    return json.decode(storeResp.body);
  }

  Future<dynamic> _startIrmaSession(String jwt, String irmaServerUrl) async {
    // Validate the server-supplied URL (https + allowed host) before posting
    // the IRMA JWT, which carries the raw biometric passport scan data.
    validateSessionUrl(irmaServerUrl);
    // Start the IRMA session
    final response = await http.post(Uri.parse('$irmaServerUrl/session'), body: jwt);
    if (response.statusCode != 200) {
      throw Exception('Store failed: ${response.statusCode} ${response.body}');
    }

    return json.decode(response.body);
  }
}
