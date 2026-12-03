import 'location_constants.dart';

/// Per-country configuration used by the maps / places / event-location flow.
///
/// To add another country later: add one [CountryConfig] to [CountryConstants.all].
/// Nothing else in the maps code needs to change.
class CountryConfig {
  /// Display name stored in Firestore `events.country` (e.g. "India").
  final String name;

  /// ISO 3166-1 alpha-2, lower case — what Google Places expects (e.g. "in").
  final String isoCode;

  /// Label for the first-level division: "State" (India) / "Emirate" (UAE).
  final String stateLabel;

  /// Default map camera when nothing else is known.
  final double centerLat;
  final double centerLng;
  final double defaultZoom;

  final List<String> states;
  final Map<String, List<String>> stateCities;

  const CountryConfig({
    required this.name,
    required this.isoCode,
    required this.stateLabel,
    required this.centerLat,
    required this.centerLng,
    required this.defaultZoom,
    required this.states,
    required this.stateCities,
  });

  /// India / UAE have curated State + City dropdowns. Every other country
  /// has empty lists, so the form uses free-text State / City instead
  /// (auto-filled from Google's address data).
  bool get hasLists => states.isNotEmpty;

  String? stateForCity(String city) {
    for (final e in stateCities.entries) {
      if (e.value.contains(city)) return e.key;
    }
    return null;
  }

  List<String> get allCities =>
      stateCities.values.expand((c) => c).toList(growable: false);
}

class CountryConstants {
  CountryConstants._();

  static final CountryConfig india = CountryConfig(
    name: 'India',
    isoCode: 'in',
    stateLabel: 'State',
    centerLat: 20.5937,
    centerLng: 78.9629,
    defaultZoom: 5,
    states: LocationConstants.states,
    stateCities: LocationConstants.stateCities,
  );

  static const CountryConfig uae = CountryConfig(
    name: 'United Arab Emirates',
    isoCode: 'ae',
    stateLabel: 'Emirate',
    centerLat: 24.4539,
    centerLng: 54.3773,
    defaultZoom: 7,
    states: [
      'Abu Dhabi',
      'Dubai',
      'Sharjah',
      'Ajman',
      'Umm Al Quwain',
      'Ras Al Khaimah',
      'Fujairah',
    ],
    stateCities: {
      'Abu Dhabi': [
        'Abu Dhabi',
        'Al Ain',
        'Madinat Zayed',
        'Ruwais',
        'Liwa Oasis',
      ],
      'Dubai': [
        'Dubai',
        'Hatta',
        'Jebel Ali',
      ],
      'Sharjah': [
        'Sharjah',
        'Khor Fakkan',
        'Kalba',
        'Dibba Al-Hisn',
      ],
      'Ajman': [
        'Ajman',
        'Masfout',
      ],
      'Umm Al Quwain': [
        'Umm Al Quwain',
      ],
      'Ras Al Khaimah': [
        'Ras Al Khaimah',
        'Al Jazirah Al Hamra',
      ],
      'Fujairah': [
        'Fujairah',
        'Dibba Al-Fujairah',
      ],
    },
  );

  /// Other countries: name|ISO code. Generic = no curated lists.
  static const String _worldData = """
Afghanistan|AF
Albania|AL
Algeria|DZ
Andorra|AD
Angola|AO
Antigua and Barbuda|AG
Argentina|AR
Armenia|AM
Australia|AU
Austria|AT
Azerbaijan|AZ
Bahamas|BS
Bahrain|BH
Bangladesh|BD
Barbados|BB
Belarus|BY
Belgium|BE
Belize|BZ
Benin|BJ
Bhutan|BT
Bolivia|BO
Bosnia and Herzegovina|BA
Botswana|BW
Brazil|BR
Brunei|BN
Bulgaria|BG
Burkina Faso|BF
Burundi|BI
Cabo Verde|CV
Cambodia|KH
Cameroon|CM
Canada|CA
Central African Republic|CF
Chad|TD
Chile|CL
China|CN
Colombia|CO
Comoros|KM
Congo|CG
Democratic Republic of the Congo|CD
Costa Rica|CR
Cote d'Ivoire|CI
Croatia|HR
Cuba|CU
Cyprus|CY
Czechia|CZ
Denmark|DK
Djibouti|DJ
Dominica|DM
Dominican Republic|DO
Ecuador|EC
Egypt|EG
El Salvador|SV
Equatorial Guinea|GQ
Eritrea|ER
Estonia|EE
Eswatini|SZ
Ethiopia|ET
Fiji|FJ
Finland|FI
France|FR
Gabon|GA
Gambia|GM
Georgia|GE
Germany|DE
Ghana|GH
Greece|GR
Grenada|GD
Guatemala|GT
Guinea|GN
Guinea-Bissau|GW
Guyana|GY
Haiti|HT
Honduras|HN
Hong Kong|HK
Hungary|HU
Iceland|IS
Indonesia|ID
Iran|IR
Iraq|IQ
Ireland|IE
Israel|IL
Italy|IT
Jamaica|JM
Japan|JP
Jordan|JO
Kazakhstan|KZ
Kenya|KE
Kiribati|KI
Kosovo|XK
Kuwait|KW
Kyrgyzstan|KG
Laos|LA
Latvia|LV
Lebanon|LB
Lesotho|LS
Liberia|LR
Libya|LY
Liechtenstein|LI
Lithuania|LT
Luxembourg|LU
Macao|MO
Madagascar|MG
Malawi|MW
Malaysia|MY
Maldives|MV
Mali|ML
Malta|MT
Marshall Islands|MH
Mauritania|MR
Mauritius|MU
Mexico|MX
Micronesia|FM
Moldova|MD
Monaco|MC
Mongolia|MN
Montenegro|ME
Morocco|MA
Mozambique|MZ
Myanmar|MM
Namibia|NA
Nauru|NR
Nepal|NP
Netherlands|NL
New Zealand|NZ
Nicaragua|NI
Niger|NE
Nigeria|NG
North Korea|KP
North Macedonia|MK
Norway|NO
Oman|OM
Pakistan|PK
Palau|PW
Palestine|PS
Panama|PA
Papua New Guinea|PG
Paraguay|PY
Peru|PE
Philippines|PH
Poland|PL
Portugal|PT
Puerto Rico|PR
Qatar|QA
Romania|RO
Russia|RU
Rwanda|RW
Saint Kitts and Nevis|KN
Saint Lucia|LC
Saint Vincent and the Grenadines|VC
Samoa|WS
San Marino|SM
Sao Tome and Principe|ST
Saudi Arabia|SA
Senegal|SN
Serbia|RS
Seychelles|SC
Sierra Leone|SL
Singapore|SG
Slovakia|SK
Slovenia|SI
Solomon Islands|SB
Somalia|SO
South Africa|ZA
South Korea|KR
South Sudan|SS
Spain|ES
Sri Lanka|LK
Sudan|SD
Suriname|SR
Sweden|SE
Switzerland|CH
Syria|SY
Taiwan|TW
Tajikistan|TJ
Tanzania|TZ
Thailand|TH
Timor-Leste|TL
Togo|TG
Tonga|TO
Trinidad and Tobago|TT
Tunisia|TN
Turkey|TR
Turkmenistan|TM
Tuvalu|TV
Uganda|UG
Ukraine|UA
United Kingdom|GB
United States|US
Uruguay|UY
Uzbekistan|UZ
Vanuatu|VU
Vatican City|VA
Venezuela|VE
Vietnam|VN
Yemen|YE
Zambia|ZM
Zimbabwe|ZW
""";

  /// Full world list — kept for future expansion, NOT shown anywhere for now.
  static final List<CountryConfig> world = _worldData
      .split('\n')
      .map((l) => l.trim())
      .where((l) => l.contains('|'))
      .map((l) {
        final parts = l.split('|');
        return CountryConfig(
          name: parts[0],
          isoCode: parts[1].toLowerCase(),
          stateLabel: 'State / Region',
          centerLat: 0,
          centerLng: 0,
          defaultZoom: 4,
          states: const [],
          stateCities: const {},
        );
      })
      .toList()
    ..sort((a, b) => a.name.compareTo(b.name));

  /// Selectable countries. Only India and UAE for now.
  /// To open up more later, add them here (e.g. `...world`).
  static final List<CountryConfig> all = [india, uae];

  /// Cities selectable when editing a profile: all Indian cities + UAE cities.
  static List<String> get editProfileCities => <String>{
        ...LocationConstants.editProfileCities,
        ...uae.allCities,
      }.toList();

  /// Default country filter for Places search when none is given.
  /// Google allows at most 5 codes, so this is only the curated countries;
  /// the Create Event form always passes the selected country explicitly.
  static List<String> get curatedIsoCodes => [india.isoCode, uae.isoCode];

  static CountryConfig byName(String? name) => all.firstWhere(
        (c) => c.name == name,
        orElse: () => india,
      );

  /// [iso] may be "IN" / "in" / "AE" (Google `short_name` or Places code).
  static CountryConfig? byIso(String? iso) {
    if (iso == null || iso.isEmpty) return null;
    final code = iso.toLowerCase();
    for (final c in all) {
      if (c.isoCode == code) return c;
    }
    return null;
  }
}