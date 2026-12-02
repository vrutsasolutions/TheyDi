import 'dart:convert';
import 'package:http/http.dart' as http;
import 'package:flutter_dotenv/flutter_dotenv.dart';
import '../constants/country_constants.dart';
import 'address_parts.dart';

class WebPlacePrediction {
  final String placeId;
  final String description;
  const WebPlacePrediction({required this.placeId, required this.description});
}

class WebPlaceResult {
  final double lat;
  final double lng;
  final String formattedAddress;
  final AddressParts address;
  const WebPlaceResult({
    required this.lat,
    required this.lng,
    required this.formattedAddress,
    this.address = const AddressParts(),
  });
}

class PlacesWebService {
  static bool get isAvailable => true;

  static String? _sessionToken;

  static String _newSessionToken() {
    final token = DateTime.now().microsecondsSinceEpoch.toString();
    _sessionToken = token;
    return token;
  }

  static Future<List<WebPlacePrediction>> getPredictions(
    String input, {
    String? city,
    List<String>? countries,
  }) async {
    var apiKey = const String.fromEnvironment('GOOGLE_MAPS_API_KEY');
    if (apiKey.isEmpty) {
      apiKey = dotenv.env['GOOGLE_MAPS_API_KEY'] ?? '';
    }
    if (apiKey.isEmpty || input.trim().length < 3) return [];

    _sessionToken ??= _newSessionToken();
    final fullQuery = city != null ? '$input, $city' : input;
    // Restrict to the given countries (default: every supported country).
    // Google accepts up to 5, joined as country:in|country:ae
    final components = (countries ?? CountryConstants.curatedIsoCodes)
        .map((c) => 'country:${c.toLowerCase()}')
        .join('|');

    try {
      final encoded = Uri.encodeComponent(fullQuery);
      final url = Uri.parse(
        'https://maps.googleapis.com/maps/api/place/autocomplete/json'
        '?input=$encoded'
        '&components=${Uri.encodeComponent(components)}'
        '&sessiontoken=$_sessionToken'
        '&key=$apiKey',
      );

      final response = await http.get(url);
      if (response.statusCode != 200) return [];

      final data = jsonDecode(response.body);
      if (data['status'] != 'OK') return [];

      final predictions = (data['predictions'] as List)
          .map((p) => WebPlacePrediction(
                placeId: p['place_id'],
                description: p['description'],
              ))
          .toList();

      return predictions;
    } catch (_) {
      return [];
    }
  }

  static Future<WebPlaceResult?> getPlaceDetails(String placeId) async {
    var apiKey = const String.fromEnvironment('GOOGLE_MAPS_API_KEY');
    if (apiKey.isEmpty) {
      apiKey = dotenv.env['GOOGLE_MAPS_API_KEY'] ?? '';
    }
    if (apiKey.isEmpty) return null;

    try {
      final url = Uri.parse(
        'https://maps.googleapis.com/maps/api/place/details/json'
        '?place_id=$placeId'
        '&fields=geometry,formatted_address,address_components'
        '&sessiontoken=$_sessionToken'
        '&key=$apiKey',
      );

      final response = await http.get(url);
      if (response.statusCode != 200) return null;

      final data = jsonDecode(response.body);
      if (data['status'] != 'OK') return null;

      final result = data['result'];
      final location = result['geometry']['location'];

      final comps = <AddressComponent>[];
      for (final c in (result['address_components'] as List? ?? const [])) {
        comps.add((
          longName: (c['long_name'] ?? '').toString(),
          shortName: (c['short_name'] ?? '').toString(),
          types: List<String>.from(c['types'] ?? const []),
        ));
      }

      return WebPlaceResult(
        lat: (location['lat'] as num).toDouble(),
        lng: (location['lng'] as num).toDouble(),
        formattedAddress: result['formatted_address'] ?? '',
        address: parseAddressComponents(comps),
      );
    } catch (_) {
      return null;
    } finally {
      _newSessionToken();
    }
  }

  static Future<WebPlaceResult?> reverseGeocode(double lat, double lng) async {
    var apiKey = const String.fromEnvironment('GOOGLE_MAPS_API_KEY');
    if (apiKey.isEmpty) {
      apiKey = dotenv.env['GOOGLE_MAPS_API_KEY'] ?? '';
    }
    if (apiKey.isEmpty) return null;

    try {
      final url = Uri.parse(
        'https://maps.googleapis.com/maps/api/geocode/json'
        '?latlng=$lat,$lng'
        '&key=$apiKey',
      );
      final response = await http.get(url);
      if (response.statusCode != 200) return null;

      final data = jsonDecode(response.body);
      if (data['status'] != 'OK' ||
          data['results'] == null ||
          data['results'].isEmpty) {
        return null;
      }

      final r = data['results'][0];
      final comps = <AddressComponent>[];
      for (final c in (r['address_components'] as List? ?? const [])) {
        comps.add((
          longName: (c['long_name'] ?? '').toString(),
          shortName: (c['short_name'] ?? '').toString(),
          types: List<String>.from(c['types'] ?? const []),
        ));
      }

      return WebPlaceResult(
        lat: lat,
        lng: lng,
        formattedAddress: (r['formatted_address'] ?? '').toString(),
        address: parseAddressComponents(comps),
      );
    } catch (_) {
      return null;
    }
  }
}