/// One entry of Google's `address_components`.
typedef AddressComponent = ({
  String longName,
  String shortName,
  List<String> types,
});

/// The few pieces of an address the Create Event form needs.
class AddressParts {
  final String city;
  final String adminArea1; // State (India) / Emirate (UAE)
  final String countryIso; // "IN", "AE", ...
  final String venue; // premise / point_of_interest / establishment name
  final String additional; // route / sublocality
  const AddressParts({
    this.city = '',
    this.adminArea1 = '',
    this.countryIso = '',
    this.venue = '',
    this.additional = '',
  });
}

/// Same city priority the reverse-geocode code already used:
/// locality > postal_town > admin level 3 > admin level 2.
AddressParts parseAddressComponents(Iterable<AddressComponent> components) {
  String pick(String type) {
    for (final c in components) {
      if (c.types.contains(type)) return c.longName;
    }
    return '';
  }

  var country = '';
  for (final c in components) {
    if (c.types.contains('country')) {
      country = c.shortName;
      break;
    }
  }

  var city = pick('locality');
  if (city.isEmpty) city = pick('postal_town');
  if (city.isEmpty) city = pick('administrative_area_level_3');
  if (city.isEmpty) city = pick('administrative_area_level_2');

  String firstOf(List<String> wanted) {
    for (final c in components) {
      if (c.types.any(wanted.contains)) return c.longName;
    }
    return '';
  }

  return AddressParts(
    city: city,
    adminArea1: pick('administrative_area_level_1'),
    countryIso: country,
    venue: firstOf(['premise', 'point_of_interest', 'establishment']),
    additional: firstOf(['route', 'sublocality', 'sublocality_level_1']),
  );
}