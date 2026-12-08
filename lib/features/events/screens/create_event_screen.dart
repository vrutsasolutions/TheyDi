import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:google_maps_flutter/google_maps_flutter.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:image_picker/image_picker.dart';
import 'package:intl/intl.dart';
import 'dart:async';
import '../../../core/services/places_autocomplete_service.dart';

import '../../../core/services/cloudflare_upload.dart';
import '../../../core/services/guest_mode_provider.dart';
import '../../../core/services/location_service.dart';
import '../../../core/services/notification_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../../shared/screens/image_cropper_screen.dart';
import '../../../shared/widgets/gradient_button.dart';
import '../../../shared/widgets/guest_screen_placeholder.dart';
import '../../../core/utils/picker_theme_helper.dart';

import '../../../core/services/face_verification_service.dart';
import '../../../core/router/app_routes.dart';
import '../../../core/constants/event_constants.dart';
import '../../../core/constants/country_constants.dart';
import '../../../core/constants/region_constants.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/services/market_service.dart';
import '../../../core/services/region_service.dart';
import '../../../features/profile/screens/personal_details_screen.dart';
import '../../inbox/circles/screens/create_circle_screen.dart';
import '../screens/qr_checkin_ready_screen.dart';

// Looks up which state a given city belongs to. Used to keep
// `_selectedState` in sync whenever `_selectedCity` changes, either from
// the dropdown or from reverse-geocoding a map tap.
String? _stateForCity(String city, CountryConfig country) =>
    country.stateForCity(city);

const _kAgeGroups = [
  'All Ages',
  'Kids (0–12)',
  'Teens (13–17)',
  'Young Adults (18–25)',
  'Adults (26–40)',
  'Middle Age (41–60)',
  'Seniors (60+)',
];

const _kDefaultAmenities = [
  {'label': 'Parking', 'icon': Icons.local_parking_outlined},
  {'label': 'Food & Drinks', 'icon': Icons.fastfood_outlined},
  {'label': 'DJ / Music', 'icon': Icons.music_note_outlined},
  {'label': 'AC', 'icon': Icons.ac_unit_outlined},
  {'label': 'Seating', 'icon': Icons.chair_outlined},
  {'label': 'Security', 'icon': Icons.security_outlined},
];

const _kImageSuggestions = {
  'Indoor': [
    'House / room setup',
    'Living room / hall interior',
    'Decorated space'
  ],
  'Outdoor': ['Park / open space', 'Outdoor area', 'Garden / rooftop'],
  'Venue': ['Club / hall interior', 'Rooftop venue', 'Stage / event space'],
};

// ── Geocoded result ────────────────────────────────────────────────────────────
class _GeoResult {
  final double lat;
  final double lng;
  final String displayAddress;
  const _GeoResult(
      {required this.lat, required this.lng, required this.displayAddress});
}

// class _PlacePrediction {
//   final String placeId;
//   final String description;
//   const _PlacePrediction({required this.placeId, required this.description});
// }

class CreateEventScreen extends ConsumerStatefulWidget {
  /// Optional title pre-filled by Darla AI content generator.
  final String? initialTitle;

  /// Optional description pre-filled by Darla AI content generator.
  final String? initialDescription;

  const CreateEventScreen({
    super.key,
    this.initialTitle,
    this.initialDescription,
  });

  @override
  ConsumerState<CreateEventScreen> createState() => _CreateEventScreenState();
}

class _CreateEventScreenState extends ConsumerState<CreateEventScreen> {
  final _formKey = GlobalKey<FormState>();
  final _titleController = TextEditingController();
  final _descController = TextEditingController();
  final _venueController = TextEditingController();
  final _maxAttendeesController = TextEditingController(text: '50');
  final _priceController = TextEditingController(text: '0');
  final _customAmenityController = TextEditingController();
  final _additionalAddressController = TextEditingController();

  // Map
  GoogleMapController? _mapController;
  bool _updatingVenueProgrammatically = false;
  double _currentZoom = 15;
  LatLng _currentCenter = const LatLng(20.5937, 78.9629);
  Timer? _geocodeDebounce;

  // Location state
  double? _pinnedLat;
  double? _pinnedLng;
  String? _pinnedAddress;
  bool _isGeocoding = false;
  bool _showMapPreview = false;
  List<_GeoResult> _geoResults = []; // multiple results
  bool _showResultPicker = false;

  List<WebPlacePrediction> _placePredictions = [];
  bool _showPredictions = false;
  bool _isFetchingPredictions = false;
  _GeoResult? _pendingGeoResult;
  // String _sessionToken = _generateSessionToken();

  static String _generateSessionToken() {
    final rand = DateTime.now().microsecondsSinceEpoch.toString();
    return rand + (1000 + (rand.hashCode % 9000)).toString();
  }

  String? _selectedCategory;
  // 'Social' or 'Professional' — required before category can be chosen
  String _eventAudience = 'Social';
  String? _selectedState;
  String? _selectedCity;
  // Bumped whenever State / City are set from code, so the free-text
  // fields (used for countries without dropdown lists) rebuild.
  int _locRev = 0;
  CountryConfig _country = CountryConstants.india;
  String get _selectedCountry => _country.name;

  /// The money/tax side of whatever country is selected above. Derived from
  /// `_country`, so the two can never drift apart — changing the dropdown
  /// changes the currency symbol, the price validator and the currencyCode
  /// written to Firestore in one move.
  RegionConfig get _region => RegionService.financialFor(_country);

  // ── Market configuration ─────────────────────────────────────────────────
  //
  // The market is the COMMERCIAL configuration this account runs under, and
  // it is a different thing from `_country` above (which is where the event
  // takes place). India is a full market; the UAE is free-only.
  //
  // Starts as null while the profile loads. Until it resolves the paid
  // controls stay hidden, because showing a price field and then taking it
  // away a moment later is worse than showing it slightly late.
  RegionConfig? _market;

  /// Countries this account may create events in: its own market, plus any
  /// ISO codes an admin has explicitly approved on the profile.
  List<CountryConfig> _allowedCountries = const [];

  /// Whether a price may be put on an event here. Both the account's market
  /// and the event's country have to permit it.
  ///
  /// Defaults to FALSE while the market is still loading — the safe
  /// direction. This only governs what is rendered; Firestore rules and the
  /// Cloud Functions enforce the same rule independently.
  bool get _paidEventsAllowed {
    final market = _market;
    if (market == null) return false;
    return MarketService.canCreatePaidEvent(
      market: market,
      eventRegion: _region,
    );
  }

  /// Whether THIS event actually carries a price: the host chose paid AND
  /// the market permits it. Every pricing field written to Firestore reads
  /// this rather than `_isFree`, so a stale toggle can never produce a priced
  /// event in a free-only market.
  bool get _chargeable => _paidEventsAllowed && !_isFree;

  DateTime? _selectedDate;
  TimeOfDay? _selectedTime;
  bool _isFree = true;
  bool _isLoading = false;
  int _userAge = 99;

  String _eventType = 'Indoor';
  int _durationHours = 2;

  String _genderBalance = 'Open';
  double _malePercent = 50;
  double _femalePercent = 25;
  double _otherPercent = 25;

  String _ageGroup = 'All Ages';
  String _approvalType = 'Host Approval';

  // ── QR Check-in ──────────────────────────────────────────────────────────────
  bool _enableQrCheckIn = false;

  final Set<String> _selectedAmenities = {};
  final List<String> _customAmenities = [];

  final List<_UploadedImage> _eventImages = [];
  bool _isUploadingImage = false;
  static const int _maxImages = 8;

  @override
  void initState() {
    super.initState();
    _loadUserAge();
    _loadMarket();
    _venueController.addListener(_onVenueChanged);

    // Pre-fill title and description if provided by Darla AI
    if (widget.initialTitle != null && widget.initialTitle!.isNotEmpty) {
      _titleController.text = widget.initialTitle!;
    }
    if (widget.initialDescription != null &&
        widget.initialDescription!.isNotEmpty) {
      _descController.text = widget.initialDescription!;
    }
  }

  @override
  void dispose() {
    _geocodeDebounce?.cancel();
    _venueController.removeListener(_onVenueChanged);
    _titleController.dispose();
    _descController.dispose();
    _venueController.dispose();
    _maxAttendeesController.dispose();
    _priceController.dispose();
    _customAmenityController.dispose();
    _additionalAddressController.dispose();
    super.dispose();
  }

  // ── Venue debounced geocoding ────────────────────────────────────────────────
  void _onVenueChanged() {
    if (_updatingVenueProgrammatically) return;

    _geocodeDebounce?.cancel();

    final text = _venueController.text.trim();

    if (text.length < 3) {
      setState(() {
        _placePredictions = [];
        _showPredictions = false;
      });
      return;
    }

    _geocodeDebounce = Timer(
      const Duration(milliseconds: 350),
      () {
        _fetchAutocomplete(text);
      },
    );
  }

  Future<void> _geocodeVenue(String query) async {
    if (query.trim().isEmpty) return;
    await _fetchAutocomplete(query);
  }

  Future<void> _fetchAutocomplete(String query) async {
    setState(() => _isFetchingPredictions = true);

    final predictions = await PlacesWebService.getPredictions(
      query,
      city: _selectedCity,
      countries: [_country.isoCode],
    );

    if (!mounted) return;

    setState(() {
      _placePredictions = predictions;
      _showPredictions = predictions.isNotEmpty;
      _isFetchingPredictions = false;
    });
  }

  Future<void> _selectPrediction(WebPlacePrediction prediction) async {
    setState(() {
      _showPredictions = false;
      _placePredictions = [];
      _isGeocoding = true;
    });

    final result = await PlacesWebService.getPlaceDetails(prediction.placeId);

    if (!mounted) return;

    setState(() => _isGeocoding = false);

    if (result == null) return;

    final geoResult = _GeoResult(
      lat: result.lat,
      lng: result.lng,
      displayAddress: result.formattedAddress,
    );

    setState(() {
      _updatingVenueProgrammatically = true;
      _venueController.text = result.formattedAddress;
      _updatingVenueProgrammatically = false;

      _matchLocationParts(
        countryIso: result.address.countryIso,
        adminArea1: result.address.adminArea1,
        city: result.address.city,
      );

      _pendingGeoResult = geoResult;
    });

    // Emirate / state now known → pin on the map straight away instead of
    // asking the user to pick it first.
    if ((_selectedState != null || !_country.hasLists) &&
        _pendingGeoResult != null) {
      final pending = _pendingGeoResult!;
      _pendingGeoResult = null;
      _applyGeoResult(pending);
    }
  }

  void _applyGeoResult(_GeoResult result) {
    setState(() {
      _pinnedLat = result.lat;
      _pinnedLng = result.lng;
      _pinnedAddress = result.displayAddress;

      _updatingVenueProgrammatically = true;
      _venueController.text = result.displayAddress;
      _updatingVenueProgrammatically = false;

      _showMapPreview = true;
      _showResultPicker = false;
      _geoResults = [];
      _isGeocoding = false;

      _showPredictions = false;
      _placePredictions = [];
    });

    // Move map
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _currentCenter = LatLng(result.lat, result.lng);
      _currentZoom = 15;

      _mapController?.animateCamera(
        CameraUpdate.newLatLngZoom(
          _currentCenter,
          _currentZoom,
        ),
      );
    });
  }

  // Match Google's country / state(emirate) / city to our dropdown lists.
  // Call inside setState. Used by both venue selection and map taps.
  void _matchLocationParts({
    required String countryIso,
    required String adminArea1,
    required String city,
  }) {
    String normalize(String v) => v
        .toLowerCase()
        .replaceAll(' division', '')
        .replaceAll(' district', '')
        .replaceAll(' municipal corporation', '')
        .replaceAll(' emirate', '')
        .trim();

    // Supported country detected → switch to it so the lists match.
    final detected = CountryConstants.byIso(countryIso);
    if (detected != null && detected.name != _country.name) {
      _country = detected;
      _selectedState = null;
      _selectedCity = null;
      _locRev++;
    }

    // No curated lists (any country except India / UAE): take State and
    // City straight from Google's address.
    if (!_country.hasLists) {
      _selectedState = adminArea1.isEmpty ? null : adminArea1;
      _selectedCity = city.isEmpty ? null : city;
      _locRev++;
      return;
    }

    final nCity = normalize(city);
    var matchedCity = '';
    if (nCity.isNotEmpty) {
      matchedCity = _country.allCities.firstWhere(
        (c) {
          final item = normalize(c);
          return item == nCity || item.contains(nCity) || nCity.contains(item);
        },
        orElse: () => '',
      );
    }

    if (matchedCity.isNotEmpty) {
      _selectedCity = matchedCity;
      _selectedState = _stateForCity(matchedCity, _country);
    } else if (adminArea1.isNotEmpty) {
      // City not in our list — at least set the state / emirate.
      final nState = normalize(adminArea1);
      for (final st in _country.states) {
        if (normalize(st) == nState) {
          if (_selectedState != st) _selectedCity = null;
          _selectedState = st;
          break;
        }
      }
    }
  }

  // ── Reverse geocode after pin drag ──────────────────────────────────────────
  Future<void> _reverseGeocode(double lat, double lng) async {
    try {
      // Web: Google's JS Geocoder (browsers block the REST endpoint).
      // Mobile: REST Geocoding API. Both live in PlacesWebService.
      final result = await PlacesWebService.reverseGeocode(lat, lng);
      if (result == null) {
        debugPrint('Reverse geocode: no result for $lat,$lng');
        return;
      }
      if (!mounted) return;

      final a = result.address;

      setState(() {
        _pinnedLat = lat;
        _pinnedLng = lng;

        _pinnedAddress = result.formattedAddress;

        _updatingVenueProgrammatically = true;
        _venueController.text =
            a.venue.isNotEmpty ? a.venue : result.formattedAddress;
        _updatingVenueProgrammatically = false;

        if (_additionalAddressController.text.trim().isEmpty) {
          _additionalAddressController.text = a.additional;
        }

        _matchLocationParts(
          countryIso: a.countryIso,
          adminArea1: a.adminArea1,
          city: a.city,
        );
      });
    } catch (e) {
      debugPrint('Reverse geocode error: $e');
    }
  }

  Future<void> _useCurrentLocation() async {
    setState(() => _isGeocoding = true);

    try {
      final position = await LocationService.getCurrentPosition();

      if (position == null) {
        if (!mounted) return;

        setState(() => _isGeocoding = false);

        _showError("Unable to get current location.");
        return;
      }

      await _reverseGeocode(
        position.latitude,
        position.longitude,
      );

      setState(() {
        _pinnedLat = position.latitude;
        _pinnedLng = position.longitude;
        _showMapPreview = true;
        _isGeocoding = false;
      });

      _currentCenter = LatLng(
        position.latitude,
        position.longitude,
      );

      _currentZoom = 15;

      _mapController?.animateCamera(
        CameraUpdate.newLatLngZoom(
          _currentCenter,
          _currentZoom,
        ),
      );
    } catch (e) {
      if (!mounted) return;

      setState(() => _isGeocoding = false);

      _showError(e.toString());
    }
  }

  void _clearLocation() {
    setState(() {
      _pinnedLat = null;
      _pinnedLng = null;
      _pinnedAddress = null;
      _showMapPreview = false;
      _showResultPicker = false;
      _geoResults = [];
    });
  }

  // ── User age ────────────────────────────────────────────────────────────────
  Future<void> _loadUserAge() async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return;
      final doc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      if (doc.exists) {
        final data = doc.data()!;
        final dob = data['dob'];
        DateTime? birthDate;
        if (dob is Timestamp) {
          birthDate = dob.toDate();
        } else if (dob is String && dob.isNotEmpty)
          birthDate = DateTime.tryParse(dob);
        if (birthDate != null && mounted) {
          final today = DateTime.now();
          int age = today.year - birthDate.year;
          if (today.month < birthDate.month ||
              (today.month == birthDate.month && today.day < birthDate.day)) {
            age--;
          }
          setState(() {
            _userAge = age;
          });
        } else if (mounted) {}
      }
    } catch (_) {}
  }

  // ── Market configuration ─────────────────────────────────────────────────

  /// Loads the account's market and the countries it may create events in,
  /// then snaps the country dropdown to a permitted value.
  ///
  /// Reads the same profile document `_loadUserAge` reads. They are kept as
  /// separate calls rather than merged because they fail independently: an
  /// unreadable date of birth must not stop the market resolving, and the
  /// market is the one that decides what the form renders.
  Future<void> _loadMarket() async {
    Map<String, dynamic>? data;
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null) {
        final doc =
            await FirebaseFirestore.instance.collection('users').doc(uid).get();
        data = doc.data();
      }
    } catch (_) {
      // Leave `data` null — MarketService falls back to India, which is
      // where every account that predates UAE support already sits.
    }
    if (!mounted) return;

    final market = MarketService.marketFromUserData(data);
    final allowedRegions = MarketService.allowedEventRegions(data);
    final allowedCountries = allowedRegions
        .map(RegionService.geographyFor)
        .toList();

    setState(() {
      _market = market;
      _allowedCountries = allowedCountries;

      // Snap the dropdown to a country this account may actually use. For
      // the overwhelming majority of accounts that is their only option.
      final currentAllowed =
          allowedCountries.any((c) => c.isoCode == _country.isoCode);
      if (!currentAllowed && allowedCountries.isNotEmpty) {
        _country = allowedCountries.first;
        // The state/city lists belong to the previous country, so clear
        // them rather than leaving a Karnataka district under Dubai.
        _selectedState = null;
        _selectedCity = null;
        _locRev++;
      }

      // A free-only market has no paid option at all, so force the event
      // free and clear any price that was typed before the market resolved.
      if (!_paidEventsAllowed) {
        _isFree = true;
        _priceController.text = '0';
      }
    });
  }

  /// Called when the country dropdown changes, so the paid controls follow
  /// the newly selected country in the same frame.
  void _onEventCountryChanged(CountryConfig next) {
    setState(() {
      _country = next;
      // The state/city lists and any in-flight place predictions belong to
      // the previous country, so clear them rather than leaving a Karnataka
      // district or a Chennai suggestion under Dubai.
      _selectedState = null;
      _selectedCity = null;
      _locRev++;
      _placePredictions = [];
      _showPredictions = false;
      if (!_paidEventsAllowed) {
        _isFree = true;
        _priceController.text = '0';
      }
    });
  }

  // ── Date picker (FIXED) ───────────────────────────────────────────────────
  Future<void> _pickDate() async {
    final picked = await showDatePicker(
      context: context,
      initialDate: DateTime.now().add(const Duration(days: 1)),
      firstDate: DateTime.now(),
      lastDate: DateTime.now().add(const Duration(days: 365)),
      builder: PickerTheme.wrap, // ← replaces the old dark Theme block
    );
    if (picked != null) setState(() => _selectedDate = picked);
  }

  // ── Time picker (FIXED) ──────────────────────────────────────────────────
Future<void> _pickTime() async {
  final picked = await showTimePicker(
    context: context,
    initialTime: _selectedTime ?? TimeOfDay.now(),
    builder: (context, child) {
      return MediaQuery(
        data: MediaQuery.of(context).copyWith(
          alwaysUse24HourFormat: false,
        ),
        child: PickerTheme.wrap(context, child),
      );
    },
  );

  if (picked != null) {
    setState(() => _selectedTime = picked);
  }
}

  // ── Images ──────────────────────────────────────────────────────────────────
  Future<void> _pickImage(ImageSource source) async {
    if (_eventImages.length >= _maxImages) {
      _showError('Maximum $_maxImages images allowed');
      return;
    }
    setState(() => _isUploadingImage = true);
    try {
      final picker = ImagePicker();
      final picked = await picker.pickImage(
          source: source, maxWidth: 1080, maxHeight: 1080, imageQuality: 85);
      if (picked == null) {
        setState(() => _isUploadingImage = false);
        return;
      }

      final initialBytes = await picked.readAsBytes();
      if (!mounted) return;
      final bytes = await Navigator.push<Uint8List>(
        context,
        MaterialPageRoute(
          builder: (context) => ImageCropperScreen(
            imageBytes: initialBytes,
            aspectRatio: 16 / 9,
            title: 'Crop Event Cover Photo',
          ),
        ),
      );

      if (bytes == null) {
        setState(() => _isUploadingImage = false);
        return;
      }

      final tempId = DateTime.now().millisecondsSinceEpoch.toString();

      setState(() => _eventImages.add(_UploadedImage(
          id: tempId, bytes: bytes, url: null, isUploading: true)));

      final imageUrl = await CloudflareUpload.uploadBytes(
        bytes,
        "event_images/temp_$tempId.jpg",
      );

      if (imageUrl == null) {
        throw Exception("Cloudflare upload failed");
      }

      if (mounted) {
        setState(() {
          final idx = _eventImages.indexWhere((img) => img.id == tempId);
          if (idx != -1) {
            _eventImages[idx] = _UploadedImage(
                id: tempId, bytes: bytes, url: imageUrl, isUploading: false);
          }
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _eventImages.removeWhere((img) => img.isUploading));
        _showError('Failed to upload image: $e');
      }
    } finally {
      if (mounted) setState(() => _isUploadingImage = false);
    }
  }

  void _removeImage(String id) =>
      setState(() => _eventImages.removeWhere((img) => img.id == id));

  void _showImageSourceSheet() {
    showModalBottomSheet(
      context: context,
      backgroundColor: TheyDiColors.card,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
                width: 40,
                height: 4,
                decoration: BoxDecoration(
                    color: TheyDiColors.divider,
                    borderRadius: BorderRadius.circular(2))),
            const SizedBox(height: 16),
            Text('Add Photo', style: TheyDiTextStyles.headlineMedium),
            const SizedBox(height: 16),
            Row(children: [
              Expanded(
                  child: GestureDetector(
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.gallery);
                },
                child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    decoration: BoxDecoration(
                        color: TheyDiColors.inputFill,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: TheyDiColors.divider)),
                    child: Column(children: [
                      const Icon(Icons.photo_library_outlined,
                          color: TheyDiColors.primary, size: 28),
                      const SizedBox(height: 8),
                      Text('Gallery', style: TheyDiTextStyles.labelMedium)
                    ])),
              )),
              const SizedBox(width: 12),
              Expanded(
                  child: GestureDetector(
                onTap: () {
                  Navigator.pop(ctx);
                  _pickImage(ImageSource.camera);
                },
                child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 16),
                    decoration: BoxDecoration(
                        color: TheyDiColors.inputFill,
                        borderRadius: BorderRadius.circular(14),
                        border: Border.all(color: TheyDiColors.divider)),
                    child: Column(children: [
                      const Icon(Icons.camera_alt_outlined,
                          color: TheyDiColors.primary, size: 28),
                      const SizedBox(height: 8),
                      Text('Camera', style: TheyDiTextStyles.labelMedium)
                    ])),
              )),
            ]),
            const SizedBox(height: 8),
          ]),
        ),
      ),
    );
  }

  void _showError(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(msg),
        backgroundColor: TheyDiColors.error,
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        margin: const EdgeInsets.all(16)));
  }

  void _onCategoryChanged(String? cat) {
    setState(() {
      _selectedCategory = cat;
      if (cat == 'Party') _eventType = 'Indoor';
    });
  }

  void _onAudienceChanged(String audience) {
    setState(() {
      _eventAudience = audience;
      // Reset category because the list changes
      _selectedCategory = null;
    });
  }

  void _updateGenderRatio() {
    _otherPercent = (100 - _malePercent - _femalePercent).clamp(0, 100);
  }

  void _addCustomAmenity() {
    final val = _customAmenityController.text.trim();
    if (val.isEmpty) return;
    if (_customAmenities.contains(val) ||
        _kDefaultAmenities.any((a) => a['label'] == val)) {
      return;
    }
    setState(() {
      _customAmenities.add(val);
      _selectedAmenities.add(val);
      _customAmenityController.clear();
    });
  }

  Future<void> _handleCreateEvent() async {
    final uid = FirebaseAuth.instance.currentUser?.uid ?? '';
    if (uid.isEmpty) return;

    final verified = await FaceVerificationService.isUserVerified(uid);

    if (!mounted) return;

    // Keep the rest of your existing code below this line...
    if (!verified) {
      final goVerify = await showDialog<bool>(
        context: context,
        barrierDismissible: true,
        builder: (dialogContext) => AlertDialog(
          backgroundColor: TheyDiColors.card,
          shape:
              RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 64,
              height: 64,
              decoration: BoxDecoration(
                color: TheyDiColors.warning.withValues(alpha: 0.1),
                shape: BoxShape.circle,
              ),
              child: const Icon(Icons.verified_user_outlined,
                  color: TheyDiColors.warning, size: 32),
            ),
            const SizedBox(height: 16),
            Text('Verification Required',
                style: TheyDiTextStyles.headlineMedium,
                textAlign: TextAlign.center),
            const SizedBox(height: 10),
            Text(
              'Only verified users can create events.\nVerify your face now — it takes less than a minute.',
              style: TheyDiTextStyles.bodySmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 24),
            Row(children: [
              Expanded(
                child: OutlinedButton(
                  onPressed: () => Navigator.of(dialogContext).pop(false),
                  style: OutlinedButton.styleFrom(
                    side: const BorderSide(color: TheyDiColors.divider),
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('Cancel'),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: ElevatedButton(
                  onPressed: () => Navigator.of(dialogContext).pop(true),
                  style: ElevatedButton.styleFrom(
                    backgroundColor: TheyDiColors.warning,
                    shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12)),
                  ),
                  child: const Text('Verify Now',
                      style: TextStyle(color: Colors.white)),
                ),
              ),
            ]),
          ]),
        ),
      );

      if (goVerify != true || !mounted) return;

      await context.push(
        AppRoutes.faceVerification,
        extra: {'userId': uid},
      );

      if (!mounted) return;
      final nowVerified = await FaceVerificationService.isUserVerified(uid);
      if (nowVerified && mounted) {
        // Payout setup is only needed when the event will actually take
        // money. In a free-only market no event ever does, so the host is
        // never asked for bank details.
        if (!_chargeable) {
          _submit();
        } else {
          final payoutReady = await _ensurePayoutSetup(uid);
          if (payoutReady && mounted) {
            _submit();
          }
        }
      }
      return;
    }

    if (!_chargeable) {
      _submit();
    } else {
      final payoutReady = await _ensurePayoutSetup(uid);
      if (!payoutReady || !mounted) return;
      _submit();
    }
  }

  Future<bool> _ensurePayoutSetup(String uid) async {
    try {
      final userDoc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      final payoutSetupCompleted =
          (userDoc.data()?['payoutSetupCompleted'] as bool?) ?? false;
      if (payoutSetupCompleted) return true;

      if (!mounted) return false;
      final completed = await context.push<bool>(
  AppRoutes.personalDetails,
  extra: {'returnOnSave': true},
);
      return completed == true;
    } catch (e) {
      _showError('Failed to check payout setup. Please try again.');
      return false;
    }
  }

  Future<void> _submit() async {
    if (!_formKey.currentState!.validate()) return;
    if (_selectedDate == null) {
      _showError('Please pick a date');
      return;
    }
    if (_selectedTime == null) {
      _showError('Please pick a time');
      return;
    }
    if (_pinnedLat == null || _pinnedLng == null) {
      _showError('Please set a location for your event');
      return;
    }

    // ── Location must match the selected country (spec §3) ────────────────
    //
    // Validated against the PINNED COORDINATES, not the typed address, which
    // is free text a host can put anything into. Firestore rules check the
    // same bounds, so this is here to fail fast with a readable message
    // rather than after a round trip with a permission error.
    //
    // The bounds are coarse: they catch a venue pinned in Mumbai but filed
    // as Dubai, and do not resolve precise borders.
    if (!MarketService.coordinatesInsideRegion(
      region: _region,
      lat: _pinnedLat,
      lng: _pinnedLng,
    )) {
      _showError(MarketService.coordinateMismatchMessage(_region));
      return;
    }

    // Belt and braces on the market itself. The dropdown only offers
    // permitted countries, but a selection made before the market resolved
    // would otherwise reach Firestore and come back as a bare permission
    // error the host cannot interpret.
    final market = _market;
    if (market != null &&
        _allowedCountries.isNotEmpty &&
        !_allowedCountries.any((c) => c.isoCode == _country.isoCode)) {
      _showError(MarketService.outsideMarketMessage(
        market: market,
        attempted: _region,
      ));
      return;
    }

    if (_eventImages.isEmpty) {
      _showError('Please add at least one event image');
      return;
    }
    if (_eventImages.any((img) => img.isUploading)) {
      _showError('Please wait for images to finish uploading');
      return;
    }

    setState(() => _isLoading = true);
    try {
      final user = FirebaseAuth.instance.currentUser!;
      final userDoc = await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .get();

      if (_chargeable) {
        final data = userDoc.data() ?? {};

        final payoutSetupCompleted =
            (data['payoutSetupCompleted'] as bool?) ?? false;

        if (!payoutSetupCompleted) {
          setState(() => _isLoading = false);

          final completed = await _ensurePayoutSetup(user.uid);

          if (!mounted) return;

          if (!completed) {
            return;
          }

          setState(() => _isLoading = true);
        }
      }

      final dateTime = DateTime(_selectedDate!.year, _selectedDate!.month,
          _selectedDate!.day, _selectedTime!.hour, _selectedTime!.minute);

      String creatorName = user.displayName ?? 'Anonymous';
      try {
        final userDoc = await FirebaseFirestore.instance
            .collection('users')
            .doc(user.uid)
            .get();
        if (userDoc.exists) {
          creatorName = userDoc.data()?['displayName'] ?? creatorName;
        }
      } catch (_) {}

      final imageUrls = _eventImages
          .where((img) => img.url != null)
          .map((img) => img.url!)
          .toList();

      final eventData = {
        'title': _titleController.text.trim(),
        'description': _descController.text.trim(),
        'category': _selectedCategory ?? 'Other',
        'state': _selectedState ?? '',
        'stateOrEmirate': _selectedState ?? '',
        'country': _selectedCountry,
        // Canonical key. Everything downstream — pricing, the gateway
        // router, the tax engine, the admin report — reads this, not the
        // display name above.
        'countryCode': _region.countryCode,
        'currencyCode': _region.currencyCode,
        'currencyExponent': _region.currencyExponent,
        'timezone': _region.timezone,
        'city': _selectedCity ?? '',
        'venue': _venueController.text.trim(),
        'additionalAddress': _additionalAddressController.text.trim(),
        'dateTime': Timestamp.fromDate(dateTime),
        'creatorUid': user.uid,
        'creatorName': creatorName,
        'imageUrl': imageUrls.isNotEmpty ? imageUrls.first : null,
        'imageUrls': imageUrls,
        'maxAttendees': int.tryParse(_maxAttendeesController.text) ?? 50,
        'attendeeUids': <String>[],
        'pendingUids': <String>[],
        // ── Pricing ─────────────────────────────────────────────────────
        //
        // `_chargeable` collapses two separate conditions into one: the host
        // asked for a paid event, AND this market has paid events at all. In
        // a free-only market the second is false, so all three fields below
        // are written as free regardless of what is in the form state.
        //
        // Firestore rules re-check exactly this (isFree == true, price == 0,
        // priceMinor == 0 for a free-only market) and reject the write
        // otherwise, so the three fields can never disagree with each other
        // or with the market.
        'isFree': !_chargeable,
        'price': _chargeable
            ? (double.tryParse(_priceController.text) ?? 0.0)
            : 0.0,
        // Integer minor units (paise / fils) — the authoritative amount.
        // `price` above stays for backward compatibility with existing
        // readers and queries.
        'priceMinor': _chargeable
            ? Money.fromMajor(
                double.tryParse(_priceController.text) ?? 0.0,
                _region.currencyCode,
              ).minor
            : 0,
        'createdAt': FieldValue.serverTimestamp(),
        'latitude': _pinnedLat!,
        'longitude': _pinnedLng!,
        
        'address': _pinnedAddress ?? '',
        'tags': <String>[],
        'eventType': _eventType,
        'durationHours': _durationHours,
        'genderBalance': _genderBalance,
        'genderRatio': _genderBalance == 'Ratio'
            ? {
                'male': _malePercent,
                'female': _femalePercent,
                'other': _otherPercent
              }
            : null,
        'ageGroup': _ageGroup,
        'minAge': 0,
        'approvalType': _approvalType,
        'amenities': _selectedAmenities.toList(),
        'endTime': Timestamp.fromDate(dateTime
            .add(Duration(hours: _durationHours > 0 ? _durationHours : 2))),
        'payoutProcessed': false,
        // B2B2C fields — audience and experience type for home feed filtering
        'eventAudience': _eventAudience,
        'experienceType': _eventAudience.toLowerCase(), // 'social' | 'professional'
        'enableQrCheckIn': _enableQrCheckIn,
      };

      final docRef =
          await FirebaseFirestore.instance.collection('events').add(eventData);
      await FirebaseFirestore.instance
          .collection('users')
          .doc(user.uid)
          .update({'eventsCreated': FieldValue.increment(1)});

      // ── Email: confirm event creation to host ──
      await NotificationService.notifyEventCreatedEmail(
        hostUid: user.uid,
        eventTitle: _titleController.text.trim(),
        eventDate: DateFormat('EEE, MMM d \u00b7 h:mm a').format(dateTime),
        eventVenue: _venueController.text.trim(),
        eventId: docRef.id,
      );

      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: const Text('Event created! 🎉'),
            backgroundColor: TheyDiColors.success,
            behavior: SnackBarBehavior.floating,
            shape:
                RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            margin: const EdgeInsets.all(16)));

        // If QR Check-in is enabled, show the host the QR Ready screen first.
        // That screen will navigate to CreateCircleScreen when the host is done.
        // Otherwise go straight to CreateCircleScreen as before.
        if (_enableQrCheckIn) {
          Navigator.of(context).pushReplacement(MaterialPageRoute(
            builder: (_) => QrCheckInReadyScreen(
              eventId: docRef.id,
              eventTitle: _titleController.text.trim(),
            ),
          ));
        } else {
          Navigator.of(context).pushReplacement(MaterialPageRoute(
            builder: (_) => CreateCircleScreen(
              linkedEventId: docRef.id,
              linkedEventTitle: _titleController.text.trim(),
            ),
          ));
        }
      }
    } catch (e) {
      _showError('Failed to create event. Please try again.');
    } finally {
      if (mounted) setState(() => _isLoading = false);
    }
  }

  // void _showBankAccountSetupDialog({Map<String, dynamic>? existingData}) {
  //   String payoutMethod = existingData?['payoutMethod'] ?? 'bank';
  //   final nameCtrl = TextEditingController(
  //     text: existingData?['bankAccountName'] as String? ??
  //         FirebaseAuth.instance.currentUser?.displayName ??
  //         '',
  //   );
  //   final ifscCtrl = TextEditingController(
  //     text: (existingData?['bankIfsc'] ?? '') as String,
  //   );
  //   final accCtrl = TextEditingController(
  //     text: (existingData?['bankAccountNumber'] ?? '') as String,
  //   );
  //   final upiCtrl = TextEditingController(
  //     text: (existingData?['upiId'] ?? '') as String,
  //   );
  //   bool isSaving = false;

  //   showModalBottomSheet(
  //     context: context,
  //     isScrollControlled: true,
  //     backgroundColor: TheyDiColors.card,
  //     shape: const RoundedRectangleBorder(
  //         borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
  //     builder: (ctx) => StatefulBuilder(
  //       builder: (context, setModalState) {
  //         return Padding(
  //           padding: EdgeInsets.only(
  //               bottom: MediaQuery.of(ctx).viewInsets.bottom,
  //               left: 24,
  //               right: 24,
  //               top: 24),
  //           child: Column(
  //             mainAxisSize: MainAxisSize.min,
  //             crossAxisAlignment: CrossAxisAlignment.start,
  //             children: [
  //               Text('Setup Host Payouts',
  //                   style: TheyDiTextStyles.headlineMedium),
  //               const SizedBox(height: 8),
  //               Text(
  //                   'You are creating a paid event. Please add your payout details to receive earnings.',
  //                   style: TheyDiTextStyles.bodySmall
  //                       .copyWith(color: TheyDiColors.textSecondary)),
  //               const SizedBox(height: 20),
  //               Container(
  //                 decoration: BoxDecoration(
  //                   color: TheyDiColors.divider.withValues(alpha: 0.3),
  //                   borderRadius: BorderRadius.circular(12),
  //                 ),
  //                 child: Row(
  //                   children: [
  //                     Expanded(
  //                       child: GestureDetector(
  //                         onTap: () =>
  //                             setModalState(() => payoutMethod = 'bank'),
  //                         child: AnimatedContainer(
  //                           duration: const Duration(milliseconds: 250),
  //                           curve: Curves.easeInOut,
  //                           padding: const EdgeInsets.symmetric(vertical: 12),
  //                           decoration: BoxDecoration(
  //                             color: payoutMethod == 'bank'
  //                                 ? TheyDiColors.primary
  //                                 : Colors.transparent,
  //                             borderRadius: BorderRadius.circular(12),
  //                           ),
  //                           child: Center(
  //                             child: Text('Bank Account',
  //                                 style: TextStyle(
  //                                   color: payoutMethod == 'bank'
  //                                       ? Colors.white
  //                                       : TheyDiColors.textPrimary,
  //                                   fontWeight: FontWeight.w600,
  //                                 )),
  //                           ),
  //                         ),
  //                       ),
  //                     ),
  //                     Expanded(
  //                       child: GestureDetector(
  //                         onTap: () =>
  //                             setModalState(() => payoutMethod = 'upi'),
  //                         child: AnimatedContainer(
  //                           duration: const Duration(milliseconds: 250),
  //                           curve: Curves.easeInOut,
  //                           padding: const EdgeInsets.symmetric(vertical: 12),
  //                           decoration: BoxDecoration(
  //                             color: payoutMethod == 'upi'
  //                                 ? TheyDiColors.primary
  //                                 : Colors.transparent,
  //                             borderRadius: BorderRadius.circular(12),
  //                           ),
  //                           child: Center(
  //                             child: Text('UPI',
  //                                 style: TextStyle(
  //                                   color: payoutMethod == 'upi'
  //                                       ? Colors.white
  //                                       : TheyDiColors.textPrimary,
  //                                   fontWeight: FontWeight.w600,
  //                                 )),
  //                           ),
  //                         ),
  //                       ),
  //                     ),
  //                   ],
  //                 ),
  //               ),
  //               const SizedBox(height: 20),
  //               AnimatedSwitcher(
  //                 duration: const Duration(milliseconds: 300),
  //                 transitionBuilder:
  //                     (Widget child, Animation<double> animation) {
  //                   return FadeTransition(
  //                       opacity: animation,
  //                       child: SizeTransition(
  //                           sizeFactor: animation, child: child));
  //                 },
  //                 child: payoutMethod == 'bank'
  //                     ? Column(
  //                         key: const ValueKey('bank'),
  //                         children: [
  //                           TextFormField(
  //                             controller: nameCtrl,
  //                             style: TheyDiTextStyles.bodyMedium,
  //                             decoration: const InputDecoration(
  //                                 labelText: 'Account Holder Name',
  //                                 prefixIcon: Icon(Icons.person_outline)),
  //                           ),
  //                           const SizedBox(height: 16),
  //                           TextFormField(
  //                             controller: ifscCtrl,
  //                             style: TheyDiTextStyles.bodyMedium,
  //                             decoration: const InputDecoration(
  //                                 labelText: 'IFSC Code',
  //                                 hintText: 'e.g. HDFC0001234',
  //                                 prefixIcon:
  //                                     Icon(Icons.account_balance_outlined)),
  //                           ),
  //                           const SizedBox(height: 16),
  //                           TextFormField(
  //                             controller: accCtrl,
  //                             style: TheyDiTextStyles.bodyMedium,
  //                             keyboardType: TextInputType.number,
  //                             decoration: const InputDecoration(
  //                                 labelText: 'Account Number',
  //                                 prefixIcon: Icon(Icons.numbers_outlined)),
  //                           ),
  //                         ],
  //                       )
  //                     : Column(
  //                         key: const ValueKey('upi'),
  //                         children: [
  //                           TextFormField(
  //                             controller: upiCtrl,
  //                             style: TheyDiTextStyles.bodyMedium,
  //                             decoration: const InputDecoration(
  //                                 labelText: 'UPI ID (VPA)',
  //                                 hintText: 'e.g. username@bank',
  //                                 prefixIcon: Icon(Icons.payment)),
  //                           ),
  //                         ],
  //                       ),
  //               ),
  //               const SizedBox(height: 24),
  //               SizedBox(
  //                 width: double.infinity,
  //                 height: 50,
  //                 child: ElevatedButton(
  //                   onPressed: isSaving
  //                       ? null
  //                       : () async {
  //                           if (payoutMethod == 'bank') {
  //                             if (nameCtrl.text.trim().isEmpty ||
  //                                 ifscCtrl.text.trim().isEmpty ||
  //                                 accCtrl.text.trim().isEmpty) {
  //                               ScaffoldMessenger.of(ctx).showSnackBar(
  //                                   const SnackBar(
  //                                       content: Text(
  //                                           'Please fill all bank fields')));
  //                               return;
  //                             }
  //                           } else {
  //                             if (upiCtrl.text.trim().isEmpty) {
  //                               ScaffoldMessenger.of(ctx).showSnackBar(
  //                                   const SnackBar(
  //                                       content:
  //                                           Text('Please enter your UPI ID')));
  //                               return;
  //                             }
  //                           }

  //                           setModalState(() => isSaving = true);
  //                           try {
  //                             final HttpsCallable callable =
  //                                 FirebaseFunctions.instanceFor(
  //                                         region: 'asia-south1')
  //                                     .httpsCallable('createRazorpayXContact');
  //                             await callable.call({
  //                               'payoutMethod': payoutMethod,
  //                               'upiId': upiCtrl.text.trim(),
  //                               'name': nameCtrl.text.trim(),
  //                               'ifsc': ifscCtrl.text.trim(),
  //                               'accountNumber': accCtrl.text.trim(),
  //                             });

  //                             final uid =
  //                                 FirebaseAuth.instance.currentUser?.uid;
  //                             if (uid != null) {
  //                               await FirebaseFirestore.instance
  //                                   .collection('users')
  //                                   .doc(uid)
  //                                   .collection('private')
  //                                   .doc('bankDetails')
  //                                   .set({
  //                                 'payoutMethod': payoutMethod,
  //                                 'upiId': upiCtrl.text.trim(),
  //                                 'bankAccountName': nameCtrl.text.trim(),
  //                                 'bankIfsc': ifscCtrl.text.trim(),
  //                                 'bankAccountNumber': accCtrl.text.trim(),
  //                               }, SetOptions(merge: true));
  //                             }
  //                             if (mounted) {
  //                               Navigator.pop(ctx);
  //                               _submit(); // Resume event creation
  //                             }
  //                           } catch (e) {
  //                             setModalState(() => isSaving = false);
  //                             if (mounted) {
  //                               ScaffoldMessenger.of(ctx).showSnackBar(
  //                                   SnackBar(content: Text('Error: $e')));
  //                             }
  //                           }
  //                         },
  //                   style: ElevatedButton.styleFrom(
  //                     backgroundColor: TheyDiColors.primary,
  //                     shape: RoundedRectangleBorder(
  //                         borderRadius: BorderRadius.circular(12)),
  //                   ),
  //                   child: isSaving
  //                       ? const SizedBox(
  //                           width: 20,
  //                           height: 20,
  //                           child: CircularProgressIndicator(
  //                               color: Colors.white, strokeWidth: 2))
  //                       : const Text('Save & Continue',
  //                           style: TextStyle(
  //                               color: Colors.white,
  //                               fontWeight: FontWeight.w600)),
  //                 ),
  //               ),
  //               const SizedBox(height: 24),
  //             ],
  //           ),
  //         );
  //       },
  //     ),
  //   );
  // }

  @override
  Widget build(BuildContext context) {
    final isGuest = kIsWeb && ref.watch(isGuestModeProvider);
    if (isGuest) {
      return const GuestScreenPlaceholder(
        icon: Icons.celebration_outlined,
        dialogTitle: 'Host your own experience',
        dialogMessage: 'Log in or create an account to start hosting '
            'experiences on TheyDi.',
        placeholderText: 'Log in to create an experience',
      );
    }

    final suggestions =
        _kImageSuggestions[_eventType] ?? _kImageSuggestions['Indoor']!;

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
            gradient: LinearGradient(
                colors: [Color(0xFFFFFFFF), Color(0xFFF3F4F6)],
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter)),
        child: SafeArea(
          child: Column(children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 8, 16, 0),
              child: Row(children: [
                IconButton(
                    icon: const Icon(Icons.arrow_back_ios_new, size: 20),
                    color: TheyDiColors.textPrimary,
                    onPressed: () => context.pop()),
                Expanded(
                    child: Text(
                  'Create Event',
                  style: TheyDiTextStyles.displayMedium,
                  textAlign: TextAlign.center,
                )),
                const SizedBox(width: 40),
              ]),
            ),
            Expanded(
                child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(24, 20, 24, 32),
              child: Form(
                key: _formKey,
                child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── Title ──
                      const _Label('Event Title *'),
                      const SizedBox(height: 8),
                      TextFormField(
                              controller: _titleController,
                              style: TheyDiTextStyles.bodyMedium,
                              textCapitalization: TextCapitalization.words,
                              decoration: const InputDecoration(
                                  hintText: 'e.g. Rooftop Mixer',
                                  prefixIcon: Icon(Icons.title_outlined)),
                              validator: (v) => (v == null || v.trim().isEmpty)
                                  ? 'Title is required'
                                  : null)
                          .animate(delay: 60.ms)
                          .fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Description ──
                      const _Label('Description *'),
                      const SizedBox(height: 8),
                      TextFormField(
                              controller: _descController,
                              style: TheyDiTextStyles.bodyMedium,
                              maxLines: 3,
                              decoration: const InputDecoration(
                                  hintText:
                                      'Tell people what this event is about...',
                                  alignLabelWithHint: true),
                              validator: (v) => (v == null || v.trim().isEmpty)
                                  ? 'Description is required'
                                  : null)
                          .animate(delay: 80.ms)
                          .fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Event Audience ──────────────────────────────────
                      const _Label('Event Audience *'),
                      const SizedBox(height: 8),
                      Container(
                        decoration: BoxDecoration(
                          color: TheyDiColors.inputFill,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(color: TheyDiColors.divider),
                        ),
                        padding: const EdgeInsets.all(4),
                        child: Row(children: [
                          Expanded(
                            child: GestureDetector(
                              onTap: () => _onAudienceChanged('Social'),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                padding: const EdgeInsets.symmetric(vertical: 11),
                                decoration: BoxDecoration(
                                  color: _eventAudience == 'Social'
                                      ? TheyDiColors.primary
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(11),
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(Icons.people_outline,
                                        size: 16,
                                        color: _eventAudience == 'Social'
                                            ? Colors.white
                                            : TheyDiColors.textSecondary),
                                    const SizedBox(width: 6),
                                    Text(
                                      'Social',
                                      style: TheyDiTextStyles.labelMedium.copyWith(
                                        color: _eventAudience == 'Social'
                                            ? Colors.white
                                            : TheyDiColors.textSecondary,
                                        fontWeight: _eventAudience == 'Social'
                                            ? FontWeight.w700
                                            : FontWeight.normal,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          Expanded(
                            child: GestureDetector(
                              onTap: () => _onAudienceChanged('Professional'),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                padding: const EdgeInsets.symmetric(vertical: 11),
                                decoration: BoxDecoration(
                                  color: _eventAudience == 'Professional'
                                      ? TheyDiColors.primary
                                      : Colors.transparent,
                                  borderRadius: BorderRadius.circular(11),
                                ),
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    Icon(Icons.work_outline,
                                        size: 16,
                                        color: _eventAudience == 'Professional'
                                            ? Colors.white
                                            : TheyDiColors.textSecondary),
                                    const SizedBox(width: 6),
                                    Text(
                                      'Professional',
                                      style: TheyDiTextStyles.labelMedium.copyWith(
                                        color: _eventAudience == 'Professional'
                                            ? Colors.white
                                            : TheyDiColors.textSecondary,
                                        fontWeight: _eventAudience == 'Professional'
                                            ? FontWeight.w700
                                            : FontWeight.normal,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ]),
                      ).animate(delay: 95.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Category (filtered by audience) ─────────────────
                      _Label(_eventAudience == 'Social'
                          ? 'Social Category'
                          : 'Professional Category'),
                      const SizedBox(height: 8),
                      _DropdownField<String>(
                        hint: _eventAudience == 'Social'
                            ? 'Select Social Category'
                            : 'Select Professional Category',
                        value: _selectedCategory,
                        items: (_eventAudience == 'Social'
                                ? EventConstants.socialCategories
                                : EventConstants.professionalCategories)
                            .map(
                              (c) => DropdownMenuItem(
                                value: c,
                                child: Text(c, style: TheyDiTextStyles.bodyMedium),
                              ),
                            )
                            .toList(),
                        onChanged: _onCategoryChanged,
                        icon: Icons.category_outlined,
                      ).animate(delay: 100.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Event Type ──
                      const _Label('Event Type'),
                      const SizedBox(height: 8),
                      Row(
                        children: [
                          _PillButton(
                            label: 'Indoor',
                            icon: Icons.home_outlined,
                            isSelected: _eventType == 'Indoor',
                            onTap: () => setState(() => _eventType = 'Indoor'),
                          ),
                          const SizedBox(width: 10),
                          _PillButton(
                            label: 'Outdoor',
                            icon: Icons.park_outlined,
                            isSelected: _eventType == 'Outdoor',
                            onTap: () => setState(() => _eventType = 'Outdoor'),
                          ),
                        ],
                      ).animate(delay: 110.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Venue (full width) ──────────────────────────────
                      const _Label('Venue *'),
                      const SizedBox(height: 8),
                      TextFormField(
                        controller: _venueController,
                        style: TheyDiTextStyles.bodyMedium,
                        decoration: InputDecoration(
                          hintText: 'e.g. Sky Lounge, MG Road',
                          prefixIcon: const Icon(Icons.place_outlined),
                          suffixIcon: (_isGeocoding || _isFetchingPredictions)
                              ? const Padding(
                                  padding: EdgeInsets.all(12),
                                  child: SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: TheyDiColors.primary,
                                    ),
                                  ),
                                )
                              : _pinnedLat != null
                                  ? const Icon(Icons.check_circle,
                                      color: Colors.green, size: 20)
                                  : null,
                        ),
                        validator: (v) => (v == null || v.trim().isEmpty)
                            ? 'Venue is required'
                            : null,
                      ).animate(delay: 120.ms).fade(duration: 300.ms),

                      // ── Multiple results picker (under Venue) ──
                      if (_showPredictions && _placePredictions.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Container(
                          decoration: BoxDecoration(
                            color: TheyDiColors.card,
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: TheyDiColors.primary
                                    .withValues(alpha: 0.4)),
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Padding(
                                padding:
                                    const EdgeInsets.fromLTRB(14, 10, 14, 4),
                                child: Row(children: [
                                  const Icon(Icons.location_on_outlined,
                                      size: 14, color: TheyDiColors.primary),
                                  const SizedBox(width: 6),
                                  Text('Select a place',
                                      style: TheyDiTextStyles.caption.copyWith(
                                          color: TheyDiColors.primary,
                                          fontWeight: FontWeight.w600)),
                                ]),
                              ),
                              const Divider(
                                  height: 1, color: TheyDiColors.divider),
                              ..._placePredictions.asMap().entries.map((entry) {
                                final i = entry.key;
                                final p = entry.value;
                                return GestureDetector(
                                  onTap: () => _selectPrediction(p),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 14, vertical: 12),
                                    decoration: BoxDecoration(
                                      border: i < _placePredictions.length - 1
                                          ? const Border(
                                              bottom: BorderSide(
                                                  color: TheyDiColors.divider))
                                          : null,
                                    ),
                                    child: Row(children: [
                                      const Icon(Icons.location_on_outlined,
                                          size: 16,
                                          color: TheyDiColors.primary),
                                      const SizedBox(width: 10),
                                      Expanded(
                                          child: Text(p.description,
                                              style: TheyDiTextStyles.bodySmall
                                                  .copyWith(
                                                      color: TheyDiColors
                                                          .textSecondary))),
                                      const Icon(Icons.chevron_right,
                                          size: 16,
                                          color: TheyDiColors.textMuted),
                                    ]),
                                  ),
                                );
                              }),
                            ],
                          ),
                        ),
                      ],

                      const SizedBox(height: 16),

                      // ── House/Room/Floor + Country ─────────────────────
                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const _Label('House/Room/Floor/Additional'),
                                const SizedBox(height: 8),
                                TextFormField(
                                  controller: _additionalAddressController,
                                  style: TheyDiTextStyles.bodyMedium,
                                  decoration: const InputDecoration(
                                    hintText: 'e.g. Room 4B, 3rd Floor',
                                    prefixIcon: Icon(Icons.info_outline),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 16),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const _Label('Country'),
                                const SizedBox(height: 8),
                                // Only the countries this account may create
                                // events in are offered (spec §3). For almost
                                // every account that is exactly one, so the
                                // dropdown shows a single, settled value
                                // rather than a choice that would be refused
                                // on save. Admin-granted exceptions add to
                                // this list. Falls back to the full list only
                                // while the market is still loading, so the
                                // field is never empty.
                                _DropdownField<String>(
                                  hint: 'Select country',
                                  value: _country.name,
                                  items: (_allowedCountries.isEmpty
                                          ? CountryConstants.all
                                          : _allowedCountries)
                                      .map((c) => DropdownMenuItem<String>(
                                            value: c.name,
                                            child: Text(
                                              c.name,
                                              style:
                                                  TheyDiTextStyles.bodyMedium,
                                              overflow: TextOverflow.ellipsis,
                                            ),
                                          ))
                                      .toList(),
                                  onChanged: (v) {
                                    if (v == null || v == _country.name) return;
                                    _onEventCountryChanged(
                                        CountryConstants.byName(v));
                                  },
                                  icon: Icons.flag_outlined,
                                ),
                              ],
                            ),
                          ),
                        ],
                      ).animate(delay: 140.ms).fade(duration: 300.ms),

                      const SizedBox(height: 12),

                      if (_pendingGeoResult != null && _pinnedLat == null) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 12, vertical: 8),
                          decoration: BoxDecoration(
                            color: TheyDiColors.primary.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                                color: TheyDiColors.primary
                                    .withValues(alpha: 0.2)),
                          ),
                          child: Row(children: [
                            const Icon(Icons.info_outline,
                                size: 14, color: TheyDiColors.primary),
                            const SizedBox(width: 8),
                            Expanded(
                              child: Text(
                                'Select ${_country.stateLabel} below to pin this venue on the map',
                                style: TheyDiTextStyles.caption.copyWith(
                                    color: TheyDiColors.primary, fontSize: 11),
                              ),
                            ),
                          ]),
                        ),
                        const SizedBox(height: 12),
                      ],

                      const SizedBox(height: 16),

                      Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                _Label(_country.stateLabel),
                                const SizedBox(height: 8),
                                _country.hasLists
                                    ? _DropdownField<String>(
                                  hint: 'Select ${_country.stateLabel.toLowerCase()}',
                                  value: _selectedState,
                                  items: _country.states.map((s) {
                                    return DropdownMenuItem<String>(
                                      value: s,
                                      child: Text(
                                        s,
                                        style: TheyDiTextStyles.bodyMedium,
                                      ),
                                    );
                                  }).toList(),
                                  onChanged: (v) {
                                    setState(() {
                                      _selectedState = v;
                                      _selectedCity = null;
                                    });

                                    if (_pendingGeoResult != null) {
                                      _applyGeoResult(_pendingGeoResult!);
                                      _pendingGeoResult = null;
                                    }
                                  },
                                  icon: Icons.map_outlined,
                                )
                                    : TextFormField(
                                        key: ValueKey('state-$_locRev'),
                                        initialValue: _selectedState ?? '',
                                        style: TheyDiTextStyles.bodyMedium,
                                        decoration: InputDecoration(
                                          hintText:
                                              'Enter ${_country.stateLabel.toLowerCase()}',
                                          prefixIcon:
                                              const Icon(Icons.map_outlined),
                                        ),
                                        onChanged: (v) {
                                          final t = v.trim();
                                          _selectedState = t.isEmpty ? null : t;
                                        },
                                      ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                const _Label('City'),
                                const SizedBox(height: 8),
                                _country.hasLists
                                    ? _DropdownField<String>(
                                  hint: 'Select city',
                                  value: _selectedCity,
                                  items: (_selectedState == null
                                          ? <String>[]
                                          : _country.stateCities[
                                                  _selectedState] ??
                                              [])
                                      .map((city) => DropdownMenuItem<String>(
                                            value: city,
                                            child: Text(
                                              city,
                                              style:
                                                  TheyDiTextStyles.bodyMedium,
                                            ),
                                          ))
                                      .toList(),
                                  onChanged: (v) {
                                    setState(() => _selectedCity = v);
                                  },
                                  icon: Icons.location_city_outlined,
                                )
                                    : TextFormField(
                                        key: ValueKey('city-$_locRev'),
                                        initialValue: _selectedCity ?? '',
                                        style: TheyDiTextStyles.bodyMedium,
                                        decoration: const InputDecoration(
                                          hintText: 'Enter city',
                                          prefixIcon: Icon(
                                              Icons.location_city_outlined),
                                        ),
                                        onChanged: (v) {
                                          final t = v.trim();
                                          _selectedCity = t.isEmpty ? null : t;
                                        },
                                      ),
                              ],
                            ),
                          ),
                        ],
                      ).animate(delay: 150.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Location Section ──
                      const _Label('Pin Location'),
                      const SizedBox(height: 8),

                      // Status bar
                      if (_pinnedLat != null) ...[
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 14, vertical: 10),
                          decoration: BoxDecoration(
                            color: Colors.green.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(12),
                            border: Border.all(
                                color: Colors.green.withValues(alpha: 0.3)),
                          ),
                          child: Row(children: [
                            const Icon(Icons.check_circle,
                                color: Colors.green, size: 16),
                            const SizedBox(width: 8),
                            Expanded(
                                child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                  Text('📍 Location detected',
                                      style: TheyDiTextStyles.caption.copyWith(
                                          color: Colors.green,
                                          fontWeight: FontWeight.w600)),
                                  if (_pinnedAddress != null)
                                    Text(_pinnedAddress!,
                                        style: TheyDiTextStyles.caption
                                            .copyWith(
                                                color:
                                                    TheyDiColors.textSecondary),
                                        maxLines: 2,
                                        overflow: TextOverflow.ellipsis),
                                  Text(
                                      '${_pinnedLat!.toStringAsFixed(5)}, ${_pinnedLng!.toStringAsFixed(5)}',
                                      style: TheyDiTextStyles.caption.copyWith(
                                          color: TheyDiColors.textMuted,
                                          fontSize: 10)),
                                ])),
                            GestureDetector(
                              onTap: _clearLocation,
                              child: Container(
                                padding: const EdgeInsets.all(4),
                                decoration: BoxDecoration(
                                    color: TheyDiColors.card,
                                    shape: BoxShape.circle,
                                    border: Border.all(
                                        color: TheyDiColors.divider)),
                                child: const Icon(Icons.close,
                                    size: 14, color: TheyDiColors.textMuted),
                              ),
                            ),
                          ]),
                        ),
                        const SizedBox(height: 10),
                      ],

                      // GPS fallback button (shown when no location set)
                      if (_pinnedLat == null)
                        GestureDetector(
                          onTap: _isGeocoding ? null : _useCurrentLocation,
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 14, vertical: 12),
                            decoration: BoxDecoration(
                              color: TheyDiColors.inputFill,
                              borderRadius: BorderRadius.circular(12),
                              border: Border.all(color: TheyDiColors.divider),
                            ),
                            child: Row(children: [
                              if (_isGeocoding)
                                const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                        color: TheyDiColors.primary,
                                        strokeWidth: 2))
                              else
                                const Icon(Icons.my_location_outlined,
                                    size: 18, color: TheyDiColors.primary),
                              const SizedBox(width: 10),
                              Text('Use GPS instead',
                                  style: TheyDiTextStyles.bodySmall.copyWith(
                                      color: TheyDiColors.textSecondary)),
                              const Spacer(),
                              Text('Optional',
                                  style: TheyDiTextStyles.caption
                                      .copyWith(color: TheyDiColors.textMuted)),
                            ]),
                          ),
                        ),

                      // ── MAP PREVIEW ──
                      if (_showMapPreview &&
                          _pinnedLat != null &&
                          _pinnedLng != null) ...[
                        const SizedBox(height: 12),
                        ClipRRect(
                          borderRadius: BorderRadius.circular(16),
                          child: Container(
                            height: 220,
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(16),
                              border: Border.all(
                                  color: TheyDiColors.primary
                                      .withValues(alpha: 0.3)),
                            ),
                            child: Stack(children: [
                              GoogleMap(
                                initialCameraPosition: CameraPosition(
                                  target: LatLng(_pinnedLat!, _pinnedLng!),
                                  zoom: 15,
                                ),
                                onMapCreated: (controller) {
                                  _mapController = controller;
                                  _currentCenter = LatLng(
                                    _pinnedLat!,
                                    _pinnedLng!,
                                  );
                                  _currentZoom = 15;
                                  // Fix web: google_maps_flutter_web ignores
                                  // initialCameraPosition and defaults to Africa.
                                  // Force a camera move after the map is ready.
                                  Future.microtask(() {
                                    controller.moveCamera(
                                      CameraUpdate.newLatLngZoom(
                                        _currentCenter,
                                        _currentZoom,
                                      ),
                                    );
                                  });
                                },
                                onTap: (LatLng position) {
                                  setState(() {
                                    _pinnedLat = position.latitude;
                                    _pinnedLng = position.longitude;

                                    _currentCenter = position;
                                  });

                                  _reverseGeocode(
                                    position.latitude,
                                    position.longitude,
                                  );
                                },
                                myLocationEnabled: true,
                                myLocationButtonEnabled: true,
                                compassEnabled: true,
                                markers: {
                                  Marker(
                                    markerId:
                                        const MarkerId("selected_location"),
                                    position: LatLng(
                                      _pinnedLat!,
                                      _pinnedLng!,
                                    ),
                                  ),
                                },
                              ),
                              // "Tap to adjust" overlay label
                              Positioned(
                                bottom: 10,
                                left: 0,
                                right: 0,
                                child: Center(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                        horizontal: 12, vertical: 5),
                                    decoration: BoxDecoration(
                                      color:
                                          Colors.black.withValues(alpha: 0.65),
                                      borderRadius: BorderRadius.circular(20),
                                    ),
                                    child: Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          const Icon(Icons.touch_app_outlined,
                                              size: 13, color: Colors.white),
                                          const SizedBox(width: 5),
                                          Text('Tap map to adjust pin',
                                              style: TheyDiTextStyles.caption
                                                  .copyWith(
                                                      color: Colors.white,
                                                      fontSize: 11)),
                                        ]),
                                  ),
                                ),
                              ),

                              // Zoom in/out controls
                            ]),
                          ),
                        ),
                      ],

                      const SizedBox(height: 16),

                      // ── Date & Time ──
                      Row(children: [
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              const _Label('Date'),
                              const SizedBox(height: 8),
                              _PickerTile(
                                  icon: Icons.calendar_today_outlined,
                                  label: _selectedDate != null
                                      ? DateFormat('d MMM yyyy')
                                          .format(_selectedDate!)
                                      : 'Pick date',
                                  onTap: _pickDate)
                            ])),
                        const SizedBox(width: 12),
                        Expanded(
                            child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                              const _Label('Time'),
                              const SizedBox(height: 8),
                              _PickerTile(
                                  icon: Icons.access_time_outlined,
                                  label: _selectedTime != null
                                      ? _selectedTime!.format(context)
                                      : 'Pick time',
                                  onTap: _pickTime)
                            ])),
                      ]).animate(delay: 160.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Duration ──
                      const _Label('Duration (hours)'),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 16, vertical: 8),
                        decoration: BoxDecoration(
                            color: TheyDiColors.inputFill,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: TheyDiColors.divider)),
                        child: Row(children: [
                          const Icon(Icons.timer_outlined,
                              size: 18, color: TheyDiColors.textMuted),
                          const SizedBox(width: 10),
                          Text(
                              '$_durationHours hr${_durationHours > 1 ? 's' : ''}',
                              style: TheyDiTextStyles.bodyMedium),
                          const Spacer(),
                          GestureDetector(
                              onTap: _durationHours > 1
                                  ? () => setState(() => _durationHours--)
                                  : null,
                              child: Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                      color: _durationHours > 1
                                          ? TheyDiColors.primary
                                              .withValues(alpha: 0.2)
                                          : TheyDiColors.card,
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                          color: _durationHours > 1
                                              ? TheyDiColors.primary
                                              : TheyDiColors.divider)),
                                  child: Icon(Icons.remove,
                                      size: 18,
                                      color: _durationHours > 1
                                          ? TheyDiColors.primary
                                          : TheyDiColors.textMuted))),
                          const SizedBox(width: 8),
                          GestureDetector(
                              onTap: _durationHours < 24
                                  ? () => setState(() => _durationHours++)
                                  : null,
                              child: Container(
                                  width: 36,
                                  height: 36,
                                  decoration: BoxDecoration(
                                      color: TheyDiColors.primary
                                          .withValues(alpha: 0.2),
                                      borderRadius: BorderRadius.circular(10),
                                      border: Border.all(
                                          color: TheyDiColors.primary)),
                                  child: const Icon(Icons.add,
                                      size: 18, color: TheyDiColors.primary))),
                        ]),
                      ).animate(delay: 165.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Max Attendees ──
                      const _Label('Max Attendees'),
                      const SizedBox(height: 8),
                      TextFormField(
                              controller: _maxAttendeesController,
                              style: TheyDiTextStyles.bodyMedium,
                              keyboardType: TextInputType.number,
                              inputFormatters: [
                                FilteringTextInputFormatter.digitsOnly
                              ],
                              decoration: const InputDecoration(
                                  hintText: '50',
                                  prefixIcon: Icon(Icons.group_outlined)))
                          .animate(delay: 180.ms)
                          .fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Gender Balance ──
                      const _Label('Gender Balance'),
                      const SizedBox(height: 8),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        _PillButton(
                            label: 'Open',
                            icon: Icons.people_outline,
                            isSelected: _genderBalance == 'Open',
                            onTap: () =>
                                setState(() => _genderBalance = 'Open')),
                        _PillButton(
                            label: 'Ratio',
                            icon: Icons.tune,
                            isSelected: _genderBalance == 'Ratio',
                            onTap: () =>
                                setState(() => _genderBalance = 'Ratio')),
                        _PillButton(
                            label: 'Female Only',
                            icon: Icons.female,
                            isSelected: _genderBalance == 'Female Only',
                            onTap: () =>
                                setState(() => _genderBalance = 'Female Only')),
                        _PillButton(
                            label: 'Male Only',
                            icon: Icons.male,
                            isSelected: _genderBalance == 'Male Only',
                            onTap: () =>
                                setState(() => _genderBalance = 'Male Only')),
                      ]).animate(delay: 190.ms).fade(duration: 300.ms),

                      if (_genderBalance == 'Ratio') ...[
                        const SizedBox(height: 14),
                        Container(
                          padding: const EdgeInsets.all(16),
                          decoration: BoxDecoration(
                              color: TheyDiColors.card,
                              borderRadius: BorderRadius.circular(14),
                              border: Border.all(color: TheyDiColors.divider)),
                          child: Column(children: [
                            _RatioSlider(
                                label: 'Male',
                                value: _malePercent,
                                color: Colors.blue,
                                onChanged: (v) => setState(() {
                                      _malePercent = v;
                                      _updateGenderRatio();
                                    })),
                            const SizedBox(height: 10),
                            _RatioSlider(
                                label: 'Female',
                                value: _femalePercent,
                                color: Colors.pink,
                                onChanged: (v) => setState(() {
                                      _femalePercent = v;
                                      _updateGenderRatio();
                                    })),
                            const SizedBox(height: 10),
                            Row(
                                mainAxisAlignment:
                                    MainAxisAlignment.spaceBetween,
                                children: [
                                  Text('Other',
                                      style: TheyDiTextStyles.caption),
                                  Text('${_otherPercent.round()}%',
                                      style: TheyDiTextStyles.labelMedium
                                          .copyWith(color: Colors.green))
                                ]),
                            const SizedBox(height: 8),
                            ClipRRect(
                                borderRadius: BorderRadius.circular(6),
                                child: Row(children: [
                                  Expanded(
                                      flex: _malePercent.round().clamp(1, 100),
                                      child: Container(
                                          height: 8, color: Colors.blue)),
                                  Expanded(
                                      flex:
                                          _femalePercent.round().clamp(1, 100),
                                      child: Container(
                                          height: 8, color: Colors.pink)),
                                  if (_otherPercent > 0)
                                    Expanded(
                                        flex:
                                            _otherPercent.round().clamp(1, 100),
                                        child: Container(
                                            height: 8, color: Colors.green)),
                                ])),
                          ]),
                        ).animate(delay: 200.ms).fade(duration: 300.ms),
                      ],

                      const SizedBox(height: 16),

                      // ── Age Group ──
                      const _Label('Age Group'),
                      const SizedBox(height: 8),
                      _DropdownField<String>(
                        hint: 'Select age group',
                        value: _ageGroup,
                        items: _kAgeGroups
                            .map(
                              (a) => DropdownMenuItem(
                                value: a,
                                child: Text(
                                  a,
                                  style: TheyDiTextStyles.bodyMedium,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (v) =>
                            setState(() => _ageGroup = v ?? 'All Ages'),
                        icon: Icons.people_alt_outlined,
                      ).animate(delay: 205.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── Approval Type ──
                      const _Label('Approval Type'),
                      const SizedBox(height: 8),
                      Row(children: [
                        Expanded(
                            child: _PillButton(
                                label: 'Host Approval',
                                icon: Icons.verified_user_outlined,
                                isSelected: _approvalType == 'Host Approval',
                                onTap: () => setState(
                                    () => _approvalType = 'Host Approval'))),
                        const SizedBox(width: 10),
                        Expanded(
                            child: _PillButton(
                                label: 'First Come',
                                icon: Icons.flash_on_outlined,
                                isSelected:
                                    _approvalType == 'First Come First Serve',
                                onTap: () => setState(() =>
                                    _approvalType = 'First Come First Serve'))),
                      ]).animate(delay: 210.ms).fade(duration: 300.ms),

                      const SizedBox(height: 20),

                      // ── Free / Paid ──
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                            color: TheyDiColors.card,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: TheyDiColors.divider)),
                        child: Column(children: [
                          Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(children: [
                                  const Icon(Icons.confirmation_number_outlined,
                                      size: 18,
                                      color: TheyDiColors.textSecondary),
                                  const SizedBox(width: 8),
                                  Text('Free Event',
                                      style: TheyDiTextStyles.bodyMedium)
                                ]),
                                // In a free-only market there is nothing to
                                // toggle. The Switch is rendered disabled and
                                // locked on rather than removed, so the row
                                // keeps the same height, the same label and
                                // the same component as every other market —
                                // it simply cannot be turned off.
                                _paidEventsAllowed
                                    ? Switch(
                                        value: _isFree,
                                        activeThumbColor: TheyDiColors.primary,
                                        onChanged: (v) =>
                                            setState(() => _isFree = v))
                                    : Switch(
                                        value: true,
                                        activeThumbColor: TheyDiColors.primary,
                                        onChanged: null),
                              ]),
                          // One line of plain explanation, in the existing
                          // caption style, so a host is not left wondering
                          // where the price field went.
                          if (_market != null && !_paidEventsAllowed) ...[
                            const SizedBox(height: 8),
                            Align(
                              alignment: Alignment.centerLeft,
                              child: Text(
                                MarketService.freeOnlyCreateEventNotice(
                                    _region),
                                style: TheyDiTextStyles.bodySmall.copyWith(
                                    color: TheyDiColors.textSecondary),
                              ),
                            ),
                          ],
                          if (_paidEventsAllowed && !_isFree) ...[
                            const SizedBox(height: 12),
                            TextFormField(
                                controller: _priceController,
                                style: TheyDiTextStyles.bodyMedium,
                                keyboardType:
                                    const TextInputType.numberWithOptions(
                                        decimal: true),
                                // Same InputDecoration, same icon slot, same
                                // label position as before — only the glyph
                                // and the currency code follow the selected
                                // country.
                                decoration: InputDecoration(
                                    hintText: _region.isIndia ? '299' : '99',
                                    prefixIcon: Icon(_region.isIndia
                                        ? Icons.currency_rupee_outlined
                                        : Icons.payments_outlined),
                                    labelText:
                                        'Price (${_region.currencySymbol})'),
                                validator: (v) {
                                  // Free, or a market that has no prices at
                                  // all — nothing to validate either way.
                                  if (_isFree || !_paidEventsAllowed) {
                                    return null;
                                  }
                                  if (v == null || v.isEmpty) {
                                    return 'Enter a price';
                                  }
                                  final parsed = double.tryParse(v);
                                  if (parsed == null || parsed <= 0) {
                                    return 'Enter a valid price';
                                  }
                                  // Reject below the gateway's own floor here
                                  // rather than letting the server bounce it
                                  // after the whole form has been filled in.
                                  final minor =
                                      Money.fromMajor(parsed, _region.currencyCode)
                                          .minor;
                                  if (minor < _region.minChargeMinor) {
                                    final min = _region.minChargeMinor /
                                        _region.minorPerMajor;
                                    return 'Minimum is ${_region.currencySymbol}'
                                        '${min.toStringAsFixed(2)}';
                                  }
                                  return null;
                                }),
                          ],
                        ]),
                      ).animate(delay: 220.ms).fade(duration: 300.ms),

                      const SizedBox(height: 16),

                      // ── QR Check-in Toggle ──────────────────────────────────
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: _enableQrCheckIn
                              ? TheyDiColors.primary.withValues(alpha: 0.06)
                              : TheyDiColors.card,
                          borderRadius: BorderRadius.circular(14),
                          border: Border.all(
                            color: _enableQrCheckIn
                                ? TheyDiColors.primary.withValues(alpha: 0.4)
                                : TheyDiColors.divider,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Row(children: [
                                  Container(
                                    width: 34,
                                    height: 34,
                                    decoration: BoxDecoration(
                                      color: _enableQrCheckIn
                                          ? TheyDiColors.primary
                                              .withValues(alpha: 0.15)
                                          : TheyDiColors.inputFill,
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: Icon(
                                      Icons.qr_code_scanner_outlined,
                                      size: 18,
                                      color: _enableQrCheckIn
                                          ? TheyDiColors.primary
                                          : TheyDiColors.textSecondary,
                                    ),
                                  ),
                                  const SizedBox(width: 12),
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      Text(
                                        'Enable QR Check-in',
                                        style:
                                            TheyDiTextStyles.bodyMedium.copyWith(
                                          fontWeight: FontWeight.w600,
                                        ),
                                      ),
                                      Text(
                                        'Speed up entry with digital tickets',
                                        style: TheyDiTextStyles.caption.copyWith(
                                          color: TheyDiColors.textSecondary,
                                        ),
                                      ),
                                    ],
                                  ),
                                ]),
                                Switch(
                                  value: _enableQrCheckIn,
                                  activeThumbColor: TheyDiColors.primary,
                                  onChanged: (v) =>
                                      setState(() => _enableQrCheckIn = v),
                                ),
                              ],
                            ),
                            if (_enableQrCheckIn) ...[
                              const SizedBox(height: 12),
                              Container(
                                padding: const EdgeInsets.symmetric(
                                    horizontal: 12, vertical: 10),
                                decoration: BoxDecoration(
                                  color: TheyDiColors.primary
                                      .withValues(alpha: 0.08),
                                  borderRadius: BorderRadius.circular(10),
                                ),
                                child: Row(children: [
                                  const Icon(Icons.info_outline,
                                      size: 14,
                                      color: TheyDiColors.primary),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      'Each confirmed attendee will receive a unique QR code. You can scan them at entry using the Host Scanner.',
                                      style: TheyDiTextStyles.caption.copyWith(
                                        color: TheyDiColors.primary,
                                        height: 1.5,
                                      ),
                                    ),
                                  ),
                                ]),
                              ),
                            ],
                          ],
                        ),
                      ).animate(delay: 225.ms).fade(duration: 300.ms),

                      const SizedBox(height: 20),

                      // ── Amenities ──
                      const _Label('Amenities (Optional)'),
                      const SizedBox(height: 4),
                      Text('Let attendees know what\'s available at your event',
                          style: TheyDiTextStyles.caption
                              .copyWith(color: TheyDiColors.textSecondary)),
                      const SizedBox(height: 12),
                      Container(
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                            color: TheyDiColors.card,
                            borderRadius: BorderRadius.circular(14),
                            border: Border.all(color: TheyDiColors.divider)),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(spacing: 8, runSpacing: 8, children: [
                                ..._kDefaultAmenities.map((amenity) {
                                  final label = amenity['label'] as String;
                                  final icon = amenity['icon'] as IconData;
                                  final isSelected =
                                      _selectedAmenities.contains(label);
                                  return GestureDetector(
                                    onTap: () => setState(() {
                                      if (isSelected) {
                                        _selectedAmenities.remove(label);
                                      } else {
                                        _selectedAmenities.add(label);
                                      }
                                    }),
                                    child: AnimatedContainer(
                                        duration:
                                            const Duration(milliseconds: 200),
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 12, vertical: 8),
                                        decoration: BoxDecoration(
                                            color: isSelected
                                                ? TheyDiColors.primary
                                                    .withValues(alpha: 0.18)
                                                : TheyDiColors.inputFill,
                                            borderRadius:
                                                BorderRadius.circular(20),
                                            border: Border.all(
                                                color: isSelected
                                                    ? TheyDiColors.primary
                                                    : TheyDiColors.divider)),
                                        child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              Icon(icon,
                                                  size: 15,
                                                  color: isSelected
                                                      ? TheyDiColors.primary
                                                      : TheyDiColors
                                                          .textSecondary),
                                              const SizedBox(width: 6),
                                              Text(label,
                                                  style: TheyDiTextStyles
                                                      .caption
                                                      .copyWith(
                                                          color: isSelected
                                                              ? TheyDiColors
                                                                  .primary
                                                              : TheyDiColors
                                                                  .textSecondary,
                                                          fontWeight: isSelected
                                                              ? FontWeight.w600
                                                              : FontWeight
                                                                  .normal))
                                            ])),
                                  );
                                }),
                                ..._customAmenities.map((label) {
                                  final isSelected =
                                      _selectedAmenities.contains(label);
                                  return GestureDetector(
                                    onTap: () => setState(() {
                                      if (isSelected) {
                                        _selectedAmenities.remove(label);
                                      } else {
                                        _selectedAmenities.add(label);
                                      }
                                    }),
                                    child: AnimatedContainer(
                                        duration:
                                            const Duration(milliseconds: 200),
                                        padding: const EdgeInsets.symmetric(
                                            horizontal: 12, vertical: 8),
                                        decoration: BoxDecoration(
                                            color: isSelected
                                                ? TheyDiColors.primary
                                                    .withValues(alpha: 0.18)
                                                : TheyDiColors.inputFill,
                                            borderRadius:
                                                BorderRadius.circular(20),
                                            border: Border.all(
                                                color: isSelected
                                                    ? TheyDiColors.primary
                                                    : TheyDiColors.divider)),
                                        child: Row(
                                            mainAxisSize: MainAxisSize.min,
                                            children: [
                                              const Icon(
                                                  Icons.add_circle_outline,
                                                  size: 14,
                                                  color: TheyDiColors.primary),
                                              const SizedBox(width: 5),
                                              Text(label,
                                                  style: TheyDiTextStyles
                                                      .caption
                                                      .copyWith(
                                                          color: isSelected
                                                              ? TheyDiColors
                                                                  .primary
                                                              : TheyDiColors
                                                                  .textSecondary,
                                                          fontWeight: isSelected
                                                              ? FontWeight.w600
                                                              : FontWeight
                                                                  .normal)),
                                              const SizedBox(width: 4),
                                              GestureDetector(
                                                  onTap: () => setState(() {
                                                        _customAmenities
                                                            .remove(label);
                                                        _selectedAmenities
                                                            .remove(label);
                                                      }),
                                                  child: const Icon(Icons.close,
                                                      size: 13,
                                                      color: TheyDiColors
                                                          .textMuted))
                                            ])),
                                  );
                                }),
                              ]),
                              const SizedBox(height: 14),
                              const Divider(color: TheyDiColors.divider),
                              const SizedBox(height: 10),
                              Row(children: [
                                Expanded(
                                    child: TextFormField(
                                        controller: _customAmenityController,
                                        style: TheyDiTextStyles.bodySmall,
                                        textCapitalization:
                                            TextCapitalization.words,
                                        decoration: InputDecoration(
                                            hintText: 'Add custom amenity...',
                                            hintStyle: TheyDiTextStyles.caption
                                                .copyWith(
                                                    color:
                                                        TheyDiColors.textMuted),
                                            contentPadding:
                                                const EdgeInsets.symmetric(
                                                    horizontal: 12,
                                                    vertical: 10),
                                            border: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                borderSide: const BorderSide(
                                                    color:
                                                        TheyDiColors.divider)),
                                            enabledBorder: OutlineInputBorder(
                                                borderRadius:
                                                    BorderRadius.circular(10),
                                                borderSide: const BorderSide(
                                                    color: TheyDiColors.divider)),
                                            focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(10), borderSide: const BorderSide(color: TheyDiColors.primary)),
                                            filled: true,
                                            fillColor: TheyDiColors.inputFill),
                                        onFieldSubmitted: (_) => _addCustomAmenity())),
                                const SizedBox(width: 10),
                                GestureDetector(
                                    onTap: _addCustomAmenity,
                                    child: Container(
                                        width: 42,
                                        height: 42,
                                        decoration: BoxDecoration(
                                            gradient:
                                                TheyDiColors.gradientPrimary,
                                            borderRadius:
                                                BorderRadius.circular(12)),
                                        child: const Icon(Icons.add,
                                            color: Colors.white, size: 20))),
                              ]),
                            ]),
                      ).animate(delay: 228.ms).fade(duration: 300.ms),

                      const SizedBox(height: 24),

                      // ── Event Images ──
                      const _Label('Event Images *'),
                      const SizedBox(height: 4),
                      Text(
                          'At least 1 photo required · up to $_maxImages photos',
                          style: TheyDiTextStyles.caption
                              .copyWith(color: TheyDiColors.textSecondary)),
                      const SizedBox(height: 8),
                      Container(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 8),
                        decoration: BoxDecoration(
                            color: TheyDiColors.primary.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                                color: TheyDiColors.primary
                                    .withValues(alpha: 0.2))),
                        child: Row(children: [
                          const Icon(Icons.lightbulb_outline,
                              size: 14, color: TheyDiColors.primary),
                          const SizedBox(width: 8),
                          Expanded(
                              child: Text(
                                  'Suggestions for $_eventType: ${suggestions.join(' · ')}',
                                  style: TheyDiTextStyles.caption.copyWith(
                                      color: TheyDiColors.primary,
                                      fontSize: 11))),
                        ]),
                      ),
                      const SizedBox(height: 12),
                      SizedBox(
                        height: 110,
                        child: ListView(
                          scrollDirection: Axis.horizontal,
                          children: [
                            if (_eventImages.length < _maxImages)
                              GestureDetector(
                                onTap: _isUploadingImage
                                    ? null
                                    : _showImageSourceSheet,
                                child: Container(
                                  width: 90,
                                  height: 90,
                                  margin: const EdgeInsets.only(right: 10),
                                  decoration: BoxDecoration(
                                      color: TheyDiColors.inputFill,
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                          color: TheyDiColors.primary
                                              .withValues(alpha: 0.4),
                                          width: 1.5)),
                                  child: Column(
                                      mainAxisAlignment:
                                          MainAxisAlignment.center,
                                      children: [
                                        Container(
                                            width: 32,
                                            height: 32,
                                            decoration: const BoxDecoration(
                                                gradient: TheyDiColors
                                                    .gradientPrimary,
                                                shape: BoxShape.circle),
                                            child: const Icon(
                                                Icons
                                                    .add_photo_alternate_outlined,
                                                color: Colors.white,
                                                size: 18)),
                                        const SizedBox(height: 6),
                                        Text('Add Photo',
                                            style: TheyDiTextStyles.caption
                                                .copyWith(
                                                    color: TheyDiColors.primary,
                                                    fontSize: 10)),
                                      ]),
                                ),
                              ),
                            ..._eventImages.map((img) => Container(
                                  width: 90,
                                  height: 90,
                                  margin: const EdgeInsets.only(right: 10),
                                  decoration: BoxDecoration(
                                      borderRadius: BorderRadius.circular(14)),
                                  child: Stack(children: [
                                    ClipRRect(
                                        borderRadius: BorderRadius.circular(14),
                                        child: Image.memory(
                                            Uint8List.fromList(img.bytes),
                                            width: 90,
                                            height: 90,
                                            fit: BoxFit.cover)),
                                    if (img.isUploading)
                                      Container(
                                          width: 90,
                                          height: 90,
                                          decoration: BoxDecoration(
                                              color: Colors.black
                                                  .withValues(alpha: 0.5),
                                              borderRadius:
                                                  BorderRadius.circular(14)),
                                          child: const Center(
                                              child: SizedBox(
                                                  width: 24,
                                                  height: 24,
                                                  child:
                                                      CircularProgressIndicator(
                                                          color: Colors.white,
                                                          strokeWidth: 2)))),
                                    if (!img.isUploading)
                                      Positioned(
                                          top: 4,
                                          right: 4,
                                          child: GestureDetector(
                                              onTap: () => _removeImage(img.id),
                                              child: Container(
                                                  width: 22,
                                                  height: 22,
                                                  decoration: BoxDecoration(
                                                      color: Colors.black
                                                          .withValues(
                                                              alpha: 0.7),
                                                      shape: BoxShape.circle),
                                                  child: const Icon(Icons.close,
                                                      size: 12,
                                                      color: Colors.white)))),
                                    if (_eventImages.first.id == img.id &&
                                        !img.isUploading)
                                      Positioned(
                                          bottom: 0,
                                          left: 0,
                                          right: 0,
                                          child: Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                      vertical: 3),
                                              decoration: BoxDecoration(
                                                  color: TheyDiColors.primary
                                                      .withValues(alpha: 0.8),
                                                  borderRadius: const BorderRadius.vertical(
                                                      bottom:
                                                          Radius.circular(14))),
                                              child: Text('Cover',
                                                  style: TheyDiTextStyles.caption
                                                      .copyWith(
                                                          color: Colors.white,
                                                          fontSize: 9,
                                                          fontWeight:
                                                              FontWeight.w600),
                                                  textAlign: TextAlign.center))),
                                  ]),
                                )),
                          ],
                        ),
                      ),
                      Align(
                          alignment: Alignment.centerRight,
                          child: Text(
                              '${_eventImages.length} / $_maxImages photos',
                              style: TheyDiTextStyles.caption.copyWith(
                                  color: TheyDiColors.textMuted,
                                  fontSize: 11))),

                      const SizedBox(height: 20),
                      Material(
                        color: Colors.transparent,
                        borderRadius: BorderRadius.circular(8),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: () => context.push(AppRoutes.hostDashboard),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 12, vertical: 8),
                            decoration: BoxDecoration(
                              color: TheyDiColors.primary.withValues(alpha: 0.1),
                              border: Border.all(
                                  color: TheyDiColors.primary
                                      .withValues(alpha: 0.5)),
                              borderRadius: BorderRadius.circular(8),
                            ),
                            child: Row(
                              crossAxisAlignment: CrossAxisAlignment.center,
                              children: [
                                const Icon(Icons.info_outline,
                                    color: TheyDiColors.primary, size: 16),
                                const SizedBox(width: 8),
                                Expanded(
                                  child: Text(
                                    'By creating this event, you agree to the Host Guidelines & Rules. Please check the Host Dashboard for important terms regarding payouts, cancellation limits, and platform fees.',
                                    style: TheyDiTextStyles.caption.copyWith(
                                        color: TheyDiColors.textPrimary,
                                        fontSize: 12,
                                        height: 2),
                                  ),
                                ),
                                const SizedBox(width: 6),
                                const Icon(Icons.chevron_right,
                                    color: TheyDiColors.primary, size: 16),
                              ],
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 32),
                      if (_isLoading)
                        const Center(
                            child: CircularProgressIndicator(
                                color: TheyDiColors.primary))
                      else
                        GradientButton(
                                label: 'Create Event 🚀',
                                onPressed: _handleCreateEvent)
                            .animate(delay: 250.ms)
                            .fade(duration: 300.ms),
                    ]),
              ),
            )),
          ]),
        ),
      ),
    );
  }
}

// ── Map zoom button ───────────────────────────────────────────────────────────
// ignore: unused_element
class _MapButton extends StatelessWidget {
  final IconData icon;
  final VoidCallback onTap;
  const _MapButton({required this.icon, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        width: 32,
        height: 32,
        decoration: BoxDecoration(
          color: Colors.black.withValues(alpha: 0.7),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: TheyDiColors.divider),
        ),
        child: Icon(icon, size: 18, color: Colors.white),
      ),
    );
  }
}

// ── Uploaded image data class ─────────────────────────────────────────────────
class _UploadedImage {
  final String id;
  final List<int> bytes;
  final String? url;
  final bool isUploading;
  const _UploadedImage(
      {required this.id,
      required this.bytes,
      required this.url,
      required this.isUploading});
}

// ── Helper widgets ────────────────────────────────────────────────────────────

class _Label extends StatelessWidget {
  final String text;
  const _Label(this.text);
  @override
  Widget build(BuildContext context) => Text(text,
      style: TheyDiTextStyles.labelMedium
          .copyWith(color: TheyDiColors.textSecondary));
}

class _DropdownField<T> extends StatelessWidget {
  final String hint;
  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;
  final IconData icon;
  const _DropdownField(
      {required this.hint,
      required this.value,
      required this.items,
      required this.onChanged,
      required this.icon});

  @override
  Widget build(BuildContext context) {
    return InputDecorator(
      decoration: InputDecoration(
        prefixIcon: Icon(icon, size: 18, color: TheyDiColors.textMuted),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 18, vertical: 13.5),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: TheyDiColors.divider),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: const BorderSide(color: TheyDiColors.divider),
        ),
        fillColor: TheyDiColors.inputFill,
        filled: true,
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: value,
          isDense: true,
          hint: Text(
            hint,
            style: TheyDiTextStyles.bodyMedium
                .copyWith(color: TheyDiColors.textMuted),
          ),
          dropdownColor: TheyDiColors.card,
          isExpanded: true,
          icon: const Icon(Icons.keyboard_arrow_down,
              color: TheyDiColors.textMuted),
          items: items,
          onChanged: onChanged,
        ),
      ),
    );
  }
}

class _PickerTile extends StatelessWidget {
  final IconData icon;
  final String label;
  final VoidCallback onTap;
  const _PickerTile(
      {required this.icon, required this.label, required this.onTap});

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
              color: TheyDiColors.inputFill,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: TheyDiColors.divider)),
          child: Row(children: [
            Icon(icon, size: 16, color: TheyDiColors.textMuted),
            const SizedBox(width: 8),
            Expanded(
                child: Text(label,
                    style: TheyDiTextStyles.bodySmall
                        .copyWith(color: TheyDiColors.textPrimary),
                    overflow: TextOverflow.ellipsis))
          ])),
    );
  }
}

class _PillButton extends StatelessWidget {
  final String label;
  final IconData icon;
  final bool isSelected;
  final VoidCallback? onTap;
  final bool disabled;
  const _PillButton(
      {required this.label,
      required this.icon,
      required this.isSelected,
      required this.onTap})
      : disabled = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: AnimatedContainer(
          duration: const Duration(milliseconds: 200),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          decoration: BoxDecoration(
            color: disabled
                ? TheyDiColors.card.withValues(alpha: 0.5)
                : isSelected
                    ? TheyDiColors.primary.withValues(alpha: 0.2)
                    : TheyDiColors.card,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(
                color: disabled
                    ? TheyDiColors.divider.withValues(alpha: 0.4)
                    : isSelected
                        ? TheyDiColors.primary
                        : TheyDiColors.divider),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon,
                size: 16,
                color: disabled
                    ? TheyDiColors.textMuted
                    : isSelected
                        ? TheyDiColors.primary
                        : TheyDiColors.textSecondary),
            const SizedBox(width: 6),
            Text(label,
                style: TheyDiTextStyles.caption.copyWith(
                    color: disabled
                        ? TheyDiColors.textMuted
                        : isSelected
                            ? TheyDiColors.primary
                            : TheyDiColors.textSecondary,
                    fontWeight:
                        isSelected ? FontWeight.w600 : FontWeight.normal)),
            if (disabled) ...[
              const SizedBox(width: 4),
              const Icon(Icons.lock_outline,
                  size: 11, color: TheyDiColors.textMuted)
            ],
          ])),
    );
  }
}

class _RatioSlider extends StatelessWidget {
  final String label;
  final double value;
  final Color color;
  final ValueChanged<double> onChanged;
  const _RatioSlider(
      {required this.label,
      required this.value,
      required this.color,
      required this.onChanged});

  @override
  Widget build(BuildContext context) {
    return Row(children: [
      SizedBox(width: 55, child: Text(label, style: TheyDiTextStyles.caption)),
      Expanded(
          child: SliderTheme(
              data: SliderTheme.of(context).copyWith(
                  activeTrackColor: color,
                  inactiveTrackColor: color.withValues(alpha: 0.2),
                  thumbColor: color,
                  trackHeight: 4,
                  thumbShape:
                      const RoundSliderThumbShape(enabledThumbRadius: 7)),
              child: Slider(
                  value: value,
                  min: 0,
                  max: 100,
                  divisions: 20,
                  onChanged: onChanged))),
      SizedBox(
          width: 40,
          child: Text('${value.round()}%',
              style: TheyDiTextStyles.labelMedium.copyWith(color: color),
              textAlign: TextAlign.right)),
    ]);
  }
}