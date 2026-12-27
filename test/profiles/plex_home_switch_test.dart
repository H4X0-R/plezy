import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:plezy/i18n/strings.g.dart';
import 'package:plezy/profiles/plex_home_switch.dart';
import 'package:plezy/profiles/remembered_pins.dart';
import 'package:plezy/services/plex_auth_service.dart';
import 'package:plezy/utils/media_server_http_client.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../test_helpers/prefs.dart';

/// Regression for #1488: Plex started returning profile language lists as CSV
/// strings ("en,sv") instead of arrays; the parse crash on the 201 /switch
/// response made the flow report failure and drop the freshly minted token,
/// leaving the app permanently offline.
void main() {
  setUpAll(() {
    LocaleSettings.setLocaleSync(AppLocale.en);
  });

  // Custom fork: the switch first looks for a PIN remembered on this device.
  setUp(resetSharedPreferencesForTest);

  PlexAuthService authReturning(MockClient mock) {
    final client = MediaServerHttpClient(client: mock);
    addTearDown(client.close);
    return PlexAuthService.forTesting(http: client);
  }

  group('switchPlexHomeUserWithPin', () {
    test('succeeds and keeps the token when the 201 body has drifted field shapes', () async {
      final auth = authReturning(
        MockClient((request) async {
          expect(request.method, 'POST');
          expect(request.url.path, '/api/v2/home/users/uuid-1/switch');
          return http.Response(jsonEncode(_driftedSwitchBody()), 201, headers: {'content-type': 'application/json'});
        }),
      );

      final result = await switchPlexHomeUserWithPin(
        auth: auth,
        accountToken: 'account-token',
        homeUserUuid: 'uuid-1',
        requiresPin: false,
        promptForPin: ({String? errorMessage}) async => fail('should not prompt'),
      );

      expect(result.status, PlexHomeSwitchStatus.success);
      expect(result.userToken, 'minted-user-token');
    });

    test('re-prompts on Plex error 1041 and succeeds with the corrected PIN', () async {
      var attempts = 0;
      final auth = authReturning(
        MockClient((request) async {
          attempts++;
          if (attempts == 1) {
            return http.Response(
              jsonEncode({
                'errors': [
                  {'code': 1041, 'message': 'Invalid PIN', 'status': 403},
                ],
              }),
              403,
              headers: {'content-type': 'application/json'},
            );
          }
          expect(request.url.queryParameters['pin'], '1234');
          return http.Response(jsonEncode(_driftedSwitchBody()), 201, headers: {'content-type': 'application/json'});
        }),
      );

      final promptErrors = <String?>[];
      final result = await switchPlexHomeUserWithPin(
        auth: auth,
        accountToken: 'account-token',
        homeUserUuid: 'uuid-1',
        requiresPin: false,
        promptForPin: ({String? errorMessage}) async {
          promptErrors.add(errorMessage);
          return '1234';
        },
      );

      expect(result.status, PlexHomeSwitchStatus.success);
      expect(result.userToken, 'minted-user-token');
      expect(attempts, 2);
      expect(promptErrors, hasLength(1));
      expect(promptErrors.single, isNotNull);
    });

    // Custom fork: the first attempt goes without a PIN when none is expected.
    // Its rejection says nothing about the PIN remembered on this device.
    test('answers an unexpected PIN demand with the remembered PIN and drops it only once Plex rejects it', () async {
      SharedPreferences.setMockInitialValues({'custom_remembered_pin_plex_uuid-1': '1234'});
      var valid = '1234';
      final sent = <String?>[];
      final auth = authReturning(
        MockClient((request) async {
          final pin = request.url.queryParameters['pin'];
          sent.add(pin);
          if (pin == valid) {
            return http.Response(jsonEncode(_driftedSwitchBody()), 201, headers: {'content-type': 'application/json'});
          }
          return http.Response(
            jsonEncode({
              'errors': [
                {'code': 1041, 'message': 'Invalid PIN', 'status': 403},
              ],
            }),
            403,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      var prompts = 0;
      Future<PlexHomeSwitchResult> run() => switchPlexHomeUserWithPin(
        auth: auth,
        accountToken: 'account-token',
        homeUserUuid: 'uuid-1',
        requiresPin: false,
        promptForPin: ({String? errorMessage}) async {
          prompts++;
          return null;
        },
      );

      expect((await run()).status, PlexHomeSwitchStatus.success);
      expect(sent, [null, '1234']);
      expect(prompts, 0);
      expect(await RememberedPins.pinFor('plex_uuid-1'), '1234');

      valid = '9999';
      expect((await run()).status, PlexHomeSwitchStatus.cancelled);
      expect(prompts, 1);
      expect(await RememberedPins.pinFor('plex_uuid-1'), isNull);
    });

    test('reports cancelled when the user dismisses the PIN prompt', () async {
      final auth = authReturning(
        MockClient((request) async {
          return http.Response(
            jsonEncode({
              'errors': [
                {'code': 1041, 'message': 'Invalid PIN', 'status': 403},
              ],
            }),
            403,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final result = await switchPlexHomeUserWithPin(
        auth: auth,
        accountToken: 'account-token',
        homeUserUuid: 'uuid-1',
        requiresPin: false,
        promptForPin: ({String? errorMessage}) async => null,
      );

      expect(result.status, PlexHomeSwitchStatus.cancelled);
      expect(result.userToken, isNull);
    });

    test('reports failed when the response has no token', () async {
      final auth = authReturning(
        MockClient((request) async {
          return http.Response(
            jsonEncode({'id': 1, 'uuid': 'uuid-1'}),
            201,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final result = await switchPlexHomeUserWithPin(
        auth: auth,
        accountToken: 'account-token',
        homeUserUuid: 'uuid-1',
        requiresPin: false,
        promptForPin: ({String? errorMessage}) async => fail('should not prompt'),
      );

      expect(result.status, PlexHomeSwitchStatus.failed);
      expect(result.userToken, isNull);
    });
  });
}

Map<String, dynamic> _driftedSwitchBody() => {
  'id': 312174832,
  'uuid': 'uuid-1',
  'title': 'hi_phi',
  'authToken': 'minted-user-token',
  'protected': true,
  'home': true,
  'profile': {
    'defaultAudioLanguage': 'en',
    'defaultAudioLanguages': 'en,sv',
    'defaultSubtitleLanguage': 'en',
    'defaultSubtitleLanguages': 'en,sv',
    'mediaReviewsLanguages': null,
    'mediaPostsVisibility': true,
  },
};
