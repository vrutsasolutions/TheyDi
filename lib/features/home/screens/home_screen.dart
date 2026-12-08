import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'dart:math' as math;

import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../core/constants/country_constants.dart';
import '../../../core/services/guest_mode_provider.dart';
import '../../../core/router/app_routes.dart';
import '../../../core/services/location_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/constants/event_constants.dart';
import '../../events/models/event_model.dart';
import '../../map/events_map_screen.dart';
import '../../../shared/widgets/notification_icon_button.dart';

import '../../reviews/services/review_trigger_service.dart';
import '../../reviews/widgets/review_popup.dart';
import 'package:theydi/core/router/root_navigator.dart';


final _userCityProvider = StreamProvider.autoDispose<String>((ref) {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) return Stream.value('');
  return FirebaseFirestore.instance
      .collection('users')
      .doc(uid)
      .snapshots()
      .map((doc) => (doc.data()?['city'] as String?) ?? '');
});

final _allEventsProvider = StreamProvider.autoDispose<List<EventModel>>((ref) {
  final cutoff = DateTime.now().subtract(const Duration(days: 2));
  return FirebaseFirestore.instance
      .collection('events')
      .where('dateTime', isGreaterThan: Timestamp.fromDate(cutoff))
      .orderBy('dateTime')
      .snapshots()
      .map((snapshot) => snapshot.docs
          .map((doc) => EventModel.fromFirestore(doc))
          .where((e) => !e.isCompleted)
          .toList());
});

class HomeScreen extends ConsumerStatefulWidget {
  const HomeScreen({super.key});

  @override
  ConsumerState<HomeScreen> createState() => _HomeScreenState();
}

enum _EventVibe { social, professional }

class _HomeScreenState extends ConsumerState<HomeScreen> {
  static const List<String> homeTabs = ['Social', 'Professional'];

  // Chip categories come from EventConstants — 'All' prepended for the filter pill
  static List<String> get _socialChipCategories =>
      ['All', ...EventConstants.socialCategories];
  static List<String> get _professionalChipCategories =>
      ['All', ...EventConstants.professionalCategories];

  static const Set<String> _professionalCategories = {
    'tech', 'business', 'ai', 'startups', 'startup',
    'hackathon', 'seminar', 'conference', 'workshop', 'networking',
  };
  static const List<String> _professionalKeywords = [
    'hackathon', 'seminar', 'summit', 'conference', 'workshop',
    'crypto', 'startup', 'pitch night', 'networking', 'career',
  ];
  static const List<String> _socialKeywords = [
    'house party', 'party', 'art night', 'art & craft', 'art and craft',
    'mixer', 'game night', 'yoga', 'music night', 'jam', 'potluck',
  ];

  _EventVibe _classifyEvent(EventModel e) {
    if (e.purpose == 'Professional') return _EventVibe.professional;
    if (e.purpose == 'Social') return _EventVibe.social;
    final cat = e.category.toLowerCase().trim();
    if (_professionalCategories.contains(cat)) return _EventVibe.professional;
    final text = '${e.title} ${e.description}'.toLowerCase();
    if (_professionalKeywords.any((k) => text.contains(k))) return _EventVibe.professional;
    if (_socialKeywords.any((k) => text.contains(k))) return _EventVibe.social;
    return _EventVibe.social;
  }

  String _selectedHomeTab = 'Social';
  String _selectedCategory = 'All';
  String _selectedSort = 'Radius';
  // Was 2.0 — that's an unrealistically tight default, so the home feed
  // looked empty even when events existed nearby. -1 is the app's existing
  // "Entire City" sentinel (see _radiusLabel below), so nothing gets
  // filtered out by distance until the user deliberately narrows it.
  double _selectedRadius = -1.0;
  bool _priceAscending = true;
  double? _userLat;
  double? _userLng;
  bool _locationLoading = true;
  DateTime? _selectedDate;
  RangeValues? _priceRange;

  static const double _priceFilterMax = 5000;

  List<String> get _activeChipCategories => _selectedHomeTab == 'Social'
      ? _socialChipCategories
      : _professionalChipCategories;

  void _selectHomeTab(String tab) {
    if (tab == _selectedHomeTab) return;
    setState(() {
      _selectedHomeTab = tab;
      _selectedCategory = 'All';
    });
  }

  @override
  void initState() {
    super.initState();
    _loadUserLocation();
    _checkPendingReview();
    _loadDefaultTabFromPurpose();
  }

  Future<void> _loadDefaultTabFromPurpose() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;
    try {
      final doc = await FirebaseFirestore.instance.collection('users').doc(uid).get();
      final purpose = (doc.data()?['purpose'] as String?) ?? '';
      if (purpose == 'Professional' && mounted) {
        setState(() => _selectedHomeTab = 'Professional');
      }
    } catch (_) {}
  }

  Future<void> _checkPendingReview() async {
    await Future.delayed(const Duration(milliseconds: 1500));
    if (!mounted) return;
    final pendingEvent = await ReviewTriggerService.getPendingReviewEvent();
    if (pendingEvent != null && mounted) {
      showReviewPopup(context, event: pendingEvent);
    }
  }

  Future<void> _loadUserLocation() async {
    try {
      final position = await LocationService.getCurrentPosition();
      if (position != null && mounted) {
        setState(() {
          _userLat = position.latitude;
          _userLng = position.longitude;
          _locationLoading = false;
        });
      } else {
        if (mounted) setState(() => _locationLoading = false);
      }
    } catch (_) {
      if (mounted) setState(() => _locationLoading = false);
    }
  }

  double _getEventDistance(EventModel event) {
    if (_userLat == null || _userLng == null) return -1;
    return LocationService.calculateDistanceKm(
      lat1: _userLat!, lon1: _userLng!,
      lat2: event.latitude, lon2: event.longitude,
    );
  }

  List<EventModel> _filterAndSortEvents(List<EventModel> events, String userCity) {
    List<EventModel> filtered = List.of(events);

    if (_selectedHomeTab == 'Social') {
      filtered = filtered.where((e) => _classifyEvent(e) == _EventVibe.social).toList();
    } else if (_selectedHomeTab == 'Professional') {
      filtered = filtered.where((e) => _classifyEvent(e) == _EventVibe.professional).toList();
    }
    if (_selectedDate != null) {
      filtered = filtered.where((e) =>
          e.dateTime.year == _selectedDate!.year &&
          e.dateTime.month == _selectedDate!.month &&
          e.dateTime.day == _selectedDate!.day).toList();
    }
    if (_priceRange != null) {
      filtered = filtered.where((e) =>
          e.price >= _priceRange!.start && e.price <= _priceRange!.end).toList();
    }
    if (_selectedCategory != 'All') {
      filtered = filtered.where((e) =>
          e.category.toLowerCase() == _selectedCategory.toLowerCase()).toList();
    }
    // GPS radius filter with city fallback when GPS unavailable
    if (_selectedRadius > 0 && _userLat != null && _userLng != null) {
      filtered = filtered.where((e) {
        final d = _getEventDistance(e);
        return d >= 0 && d <= _selectedRadius;
      }).toList();
    } else if (_userLat == null && userCity.isNotEmpty) {
      filtered = filtered
          .where((e) => e.city.toLowerCase() == userCity.toLowerCase())
          .toList();
    }
    switch (_selectedSort) {
      case 'Radius':
        if (_userLat != null && _userLng != null) {
          filtered.sort((a, b) {
            final dA = _getEventDistance(a), dB = _getEventDistance(b);
            if (dA < 0 && dB < 0) return 0;
            if (dA < 0) return 1;
            if (dB < 0) return -1;
            return dA.compareTo(dB);
          });
        }
      case 'Date':
        filtered.sort((a, b) => a.dateTime.compareTo(b.dateTime));
      case 'Price':
        filtered.sort((a, b) => _priceAscending
            ? a.price.compareTo(b.price)
            : b.price.compareTo(a.price));
    }
    return filtered;
  }

  List<EventModel> _topEventsForLocation(List<EventModel> events, String userCity) {
    final locationEvents = userCity.isEmpty
        ? events.toList()
        : events.where((e) => e.city.toLowerCase() == userCity.toLowerCase()).toList();
    locationEvents.sort((a, b) {
      final attendeeCompare = b.currentAttendees.compareTo(a.currentAttendees);
      if (attendeeCompare != 0) return attendeeCompare;
      return a.dateTime.compareTo(b.dateTime);
    });
    return locationEvents.take(5).toList();
  }

  void _openMapView(List<EventModel> events) {
    Navigator.of(context).push(PageRouteBuilder(
      pageBuilder: (_, anim, __) => FadeTransition(
        opacity: anim,
        child: EventsMapScreen(events: events, userLat: _userLat, userLng: _userLng),
      ),
      transitionDuration: const Duration(milliseconds: 300),
    ));
  }

  void _showRadiusSelector() {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        final size = MediaQuery.sizeOf(ctx);
        final maxWidth = math.min(size.width, 520.0);
        final maxHeight = size.height * 0.78;
        final options = LocationService.radiusOptions
            .where((o) => o['value'] != 50.0 && o['value'] != -1.0)
            .toList();
        return SafeArea(
          child: Align(
            alignment: Alignment.bottomCenter,
            child: ConstrainedBox(
              constraints: BoxConstraints(maxWidth: maxWidth, maxHeight: maxHeight),
              child: Container(
                decoration: const BoxDecoration(
                  color: Color(0xFFF3F4F6),
                  borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
                ),
                padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Center(child: Container(width: 40, height: 4,
                        decoration: BoxDecoration(color: TheyDiColors.divider,
                            borderRadius: BorderRadius.circular(2)))),
                    const SizedBox(height: 16),
                    Text('Distance filter', style: TheyDiTextStyles.displayMedium),
                    const SizedBox(height: 16),
                    Flexible(
                      child: ListView.separated(
                        shrinkWrap: true,
                        itemCount: options.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final option = options[index];
                          final isSelected = _selectedRadius == option['value'];
                          return GestureDetector(
                            onTap: () {
                              setState(() => _selectedRadius = option['value'] as double);
                              Navigator.pop(ctx);
                            },
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                              decoration: BoxDecoration(
                                color: isSelected ? TheyDiColors.primary.withValues(alpha: 0.15) : TheyDiColors.card,
                                borderRadius: BorderRadius.circular(12),
                                border: Border.all(color: isSelected ? TheyDiColors.primary : TheyDiColors.divider),
                              ),
                              child: Row(children: [
                                Icon(isSelected ? Icons.radio_button_checked : Icons.radio_button_off,
                                    color: isSelected ? TheyDiColors.primary : TheyDiColors.textMuted, size: 20),
                                const SizedBox(width: 12),
                                Expanded(child: Text(option['label'] as String,
                                    style: TheyDiTextStyles.labelMedium.copyWith(
                                        color: isSelected ? TheyDiColors.primary : TheyDiColors.textSecondary,
                                        fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal))),
                                if (isSelected) const Icon(Icons.check, color: TheyDiColors.primary, size: 18),
                              ]),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }

  Future<void> _showDateSelector() async {
    final now = DateTime.now();
    final picked = await showDatePicker(
      context: context,
      firstDate: now.subtract(const Duration(days: 2)),
      lastDate: now.add(const Duration(days: 365)),
      initialDate: _selectedDate ?? now,
      builder: (context, child) {
        return Theme(
          data: Theme.of(context).copyWith(
            colorScheme: Theme.of(context).colorScheme.copyWith(primary: TheyDiColors.primary),
          ),
          child: child!,
        );
      },
    );
    if (picked != null && mounted) {
      setState(() { _selectedDate = picked; _selectedSort = 'Date'; });
    }
  }

  void _showPriceRangeSelector() {
    RangeValues tempRange = _priceRange ?? const RangeValues(0, _priceFilterMax);
    bool tempAscending = _priceAscending;
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setModalState) {
            final size = MediaQuery.sizeOf(ctx);
            final maxWidth = math.min(size.width, 520.0);
            Widget sortToggle(String label, bool ascending) {
              final isSelected = tempAscending == ascending;
              return Expanded(
                child: GestureDetector(
                  onTap: () => setModalState(() => tempAscending = ascending),
                  child: Container(
                    padding: const EdgeInsets.symmetric(vertical: 10),
                    decoration: BoxDecoration(
                      color: isSelected ? TheyDiColors.primary.withValues(alpha: 0.15) : TheyDiColors.card,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(color: isSelected ? TheyDiColors.primary : TheyDiColors.divider),
                    ),
                    child: Text(label, textAlign: TextAlign.center,
                        style: TheyDiTextStyles.labelMedium.copyWith(
                            color: isSelected ? TheyDiColors.primary : TheyDiColors.textSecondary,
                            fontWeight: isSelected ? FontWeight.w600 : FontWeight.normal)),
                  ),
                ),
              );
            }
            return SafeArea(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: ConstrainedBox(
                  constraints: BoxConstraints(maxWidth: maxWidth),
                  child: Container(
                    decoration: const BoxDecoration(color: Color(0xFFF3F4F6),
                        borderRadius: BorderRadius.vertical(top: Radius.circular(20))),
                    padding: const EdgeInsets.fromLTRB(20, 12, 20, 20),
                    child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Center(child: Container(width: 40, height: 4,
                          decoration: BoxDecoration(color: TheyDiColors.divider, borderRadius: BorderRadius.circular(2)))),
                      const SizedBox(height: 16),
                      Text('Price filter', style: TheyDiTextStyles.displayMedium),
                      const SizedBox(height: 8),
                      Text('${tempRange.start.toInt()} – ${tempRange.end.toInt()}',
                          style: TheyDiTextStyles.labelMedium.copyWith(color: TheyDiColors.primary)),
                      RangeSlider(
                        values: tempRange, min: 0, max: _priceFilterMax, divisions: 50,
                        activeColor: TheyDiColors.primary,
                        labels: RangeLabels('${tempRange.start.toInt()}', '${tempRange.end.toInt()}'),
                        onChanged: (values) => setModalState(() => tempRange = values),
                      ),
                      const SizedBox(height: 8),
                      Text('Sort order', style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.textSecondary)),
                      const SizedBox(height: 8),
                      Row(children: [sortToggle('Low → High', true), const SizedBox(width: 8), sortToggle('High → Low', false)]),
                      const SizedBox(height: 16),
                      Row(children: [
                        Expanded(child: OutlinedButton(
                          style: OutlinedButton.styleFrom(padding: const EdgeInsets.symmetric(vertical: 12),
                              side: const BorderSide(color: TheyDiColors.divider),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                          onPressed: () { setState(() => _priceRange = null); Navigator.pop(ctx); },
                          child: Text('Clear', style: TheyDiTextStyles.labelMedium.copyWith(color: TheyDiColors.textSecondary)),
                        )),
                        const SizedBox(width: 12),
                        Expanded(child: ElevatedButton(
                          style: ElevatedButton.styleFrom(backgroundColor: TheyDiColors.primary,
                              padding: const EdgeInsets.symmetric(vertical: 12),
                              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
                          onPressed: () {
                            setState(() { _priceRange = tempRange; _priceAscending = tempAscending; _selectedSort = 'Price'; });
                            Navigator.pop(ctx);
                          },
                          child: Text('Apply', style: TheyDiTextStyles.labelMedium.copyWith(color: Colors.white)),
                        )),
                      ]),
                    ]),
                  ),
                ),
              ),
            );
          },
        );
      },
    );
  }

  // "Entire City" only makes sense once we actually know a city/location —
  // showing it as the default before we know where the user is was
  // confusing, so fall back to a neutral label until a location is known.
  String get _radiusLabel {
    if (_selectedRadius >= 0) return '${_selectedRadius.toInt()} km';
    return _userLat != null ? 'Entire City' : 'No location set';
  }

  String get _dateChipLabel {
    if (_selectedDate == null) return 'Date';
    return DateFormat('MMM d').format(_selectedDate!);
  }

  String get _priceChipLabel {
    // No currency glyph: this chip filters a mixed INR/AED result list,
    // so stamping either symbol on it would be wrong half the time.
    if (_priceRange != null) {
      return '${_priceRange!.start.toInt()}-${_priceRange!.end.toInt()}';
    }
    if (_selectedSort == 'Price') return _priceAscending ? 'Price ↑' : 'Price ↓';
    return 'Price';
  }

  // Guests haven't set a city / interests yet, so Home has nothing
  // personalized to show them — same empty state used when a signed-in
  // user's area genuinely has no events nearby.
  Widget _buildEventsSection(List<EventModel> allEvents, String userCity, {required bool isGuest}) {
    final filtered = isGuest ? <EventModel>[] : _filterAndSortEvents(allEvents, userCity);
    final isSocial = _selectedHomeTab == 'Social';
    final title = isSocial ? 'Social Experiences' : 'Professional Experiences';
    final subtitle = isSocial
        ? 'Fun meetups & social gatherings near you'
        : 'Career-building events & professional meetups';

    return SliverMainAxisGroup(
      slivers: [
        _EventSectionHeader(title: title, subtitle: subtitle),
        if (filtered.isEmpty)
          SliverToBoxAdapter(
            child: _EmptySectionMessage(
              message: isGuest
                  ? 'Sign in to see experiences picked for you — or head to Explore to browse everything.'
                  : _selectedCategory != 'All'
                      ? 'No ${_selectedCategory.toLowerCase()} experiences found around you. Try a different tag.'
                      : 'No events around you right now. Try widening your distance filter, or check Explore for what\'s happening elsewhere.',
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            sliver: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final event = filtered[index];
                  return _EventCard(event: event, distance: _getEventDistance(event))
                      .animate(delay: Duration(milliseconds: 60 * index))
                      .fade(duration: 350.ms)
                      .slideY(begin: 0.08, end: 0);
                },
                childCount: filtered.length,
              ),
            ),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final userCityAsync = ref.watch(_userCityProvider);
    final userCity = userCityAsync.asData?.value ?? '';
    // Guests aren't signed in to Firebase, so this query is rejected by
    // Firestore rules (permission-denied) and the screen used to sit on
    // "Failed to load events" forever. Home has nothing personalized for a
    // guest anyway (see the empty-state below), so skip the query entirely.
    final isGuest = kIsWeb && ref.watch(isGuestModeProvider);
    final eventsAsync = isGuest ? null : ref.watch(_allEventsProvider);

    return Scaffold(
      floatingActionButton: GestureDetector(
        onTap: () => GoRouter.of(rootNavigatorKey.currentContext!).push(AppRoutes.darlaChat),
        child: Container(
          width: 62, height: 62,
          decoration: BoxDecoration(
            gradient: TheyDiColors.gradientPrimary, shape: BoxShape.circle,
            boxShadow: [BoxShadow(color: TheyDiColors.primary.withValues(alpha: 0.35), blurRadius: 16, offset: const Offset(0, 6))],
          ),
          child: const Icon(Icons.support_agent_rounded, color: Colors.white, size: 30),
        ),
      ),
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(colors: [Color(0xFFFFFFFF), Color(0xFFF3F4F6)],
              begin: Alignment.topCenter, end: Alignment.bottomCenter),
        ),
        child: SafeArea(
          child: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(20, 20, 20, 0),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── TOP BAR ──
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.spaceBetween,
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              Flexible(
                                child: Row(mainAxisSize: MainAxisSize.min, children: [
                                  Container(width: 48, height: 48,
                                      decoration: BoxDecoration(borderRadius: BorderRadius.circular(12)),
                                      child: Center(child: Image.asset('assets/images/theydi_logo.png', height: 56, fit: BoxFit.contain))),
                                  const SizedBox(width: 4),
                                  Text('Hey there 👋', style: TheyDiTextStyles.headlineSmall.copyWith(fontWeight: FontWeight.w700)),
                                ]),
                              ),
                              const SizedBox(width: 8),
                              Row(mainAxisSize: MainAxisSize.min, children: [
                                NotificationIconButton(
                                  borderColor: const Color.fromARGB(255, 229, 235, 229),
                                  iconColor: const Color.fromARGB(255, 75, 85, 99),
                                ),
                                const SizedBox(width: 8),
                                GestureDetector(
                                  onTap: () => context.push(AppRoutes.friendsHub),
                                  child: Container(width: 44, height: 44,
                                      decoration: BoxDecoration(color: TheyDiColors.card,
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(color: TheyDiColors.divider)),
                                      child: const Icon(Icons.group_outlined, color: TheyDiColors.textSecondary, size: 20)),
                                ),
                              ]),
                            ],
                          ),
                          const SizedBox(height: 16),
                          Text('Discover Gatherings', style: TheyDiTextStyles.displaySmall),
                        ],
                      ).animate().fade(duration: 400.ms),

                      const SizedBox(height: 20),

                      // ── Search bar ──
                      Row(children: [
                        Expanded(
                          child: GestureDetector(
                            onTap: () => context.push(AppRoutes.search),
                            child: Container(height: 48,
                              decoration: BoxDecoration(color: TheyDiColors.card,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Border.all(color: TheyDiColors.divider)),
                              child: Row(children: [
                                const SizedBox(width: 12),
                                const Icon(Icons.search, color: TheyDiColors.textMuted, size: 20),
                                const SizedBox(width: 8),
                                Expanded(child: Text('Search experiences near you...',
                                    style: TheyDiTextStyles.bodySmall.copyWith(color: TheyDiColors.textMuted))),
                              ]),
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        eventsAsync == null
                            ? Container(width: 48, height: 48,
                                decoration: BoxDecoration(color: TheyDiColors.card,
                                    borderRadius: BorderRadius.circular(12),
                                    border: Border.all(color: TheyDiColors.divider)),
                                child: const Icon(Icons.map_outlined, color: TheyDiColors.textMuted, size: 20))
                            : eventsAsync.maybeWhen(
                                data: (events) => GestureDetector(
                                  onTap: () => _openMapView(events),
                                  child: Container(width: 48, height: 48,
                                      decoration: BoxDecoration(color: TheyDiColors.card,
                                          borderRadius: BorderRadius.circular(12),
                                          border: Border.all(color: TheyDiColors.divider)),
                                      child: const Icon(Icons.map_outlined, color: TheyDiColors.textSecondary, size: 20)),
                                ),
                                orElse: () => Container(width: 48, height: 48,
                                    decoration: BoxDecoration(color: TheyDiColors.card,
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(color: TheyDiColors.divider)),
                                    child: const Icon(Icons.map_outlined, color: TheyDiColors.textMuted, size: 20)),
                              ),
                      ]).animate(delay: 100.ms).fade(duration: 400.ms),

                      const SizedBox(height: 18),

                      // ── Social / Professional tabs ──
                      // Mobile: compact pills. Tablet+: banner cards.
                      Builder(builder: (context) {
                        final isMobile = MediaQuery.of(context).size.width < 600;
                        if (isMobile) {
                          // Compact pill tabs
                          return Row(
                            children: homeTabs.map((tab) {
                              final isSelected = tab == _selectedHomeTab;
                              final isLast = tab == homeTabs.last;
                              final isSocial = tab == 'Social';
                              final activeColor = isSocial
                                  ? const Color(0xFFFF7A59)
                                  : const Color(0xFF4C6FFF);
                              return Expanded(
                                child: Padding(
                                  padding: EdgeInsets.only(right: isLast ? 0 : 10),
                                  child: GestureDetector(
                                    onTap: () => _selectHomeTab(tab),
                                    child: AnimatedContainer(
                                      duration: const Duration(milliseconds: 200),
                                      height: 42,
                                      decoration: BoxDecoration(
                                        color: isSelected ? activeColor : TheyDiColors.card,
                                        borderRadius: BorderRadius.circular(12),
                                        border: Border.all(
                                          color: isSelected ? activeColor : TheyDiColors.divider,
                                        ),
                                        boxShadow: isSelected ? [
                                          BoxShadow(
                                            color: activeColor.withValues(alpha: 0.3),
                                            blurRadius: 8,
                                            offset: const Offset(0, 3),
                                          )
                                        ] : null,
                                      ),
                                      child: Row(
                                        mainAxisAlignment: MainAxisAlignment.center,
                                        children: [
                                          Icon(
                                            isSocial ? Icons.celebration_outlined : Icons.work_outline,
                                            size: 16,
                                            color: isSelected ? Colors.white : TheyDiColors.textSecondary,
                                          ),
                                          const SizedBox(width: 6),
                                          Text(tab,
                                              style: TheyDiTextStyles.labelMedium.copyWith(
                                                  color: isSelected ? Colors.white : TheyDiColors.textSecondary,
                                                  fontWeight: isSelected ? FontWeight.w700 : FontWeight.w400)),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              );
                            }).toList(),
                          ).animate(delay: 120.ms).fade(duration: 400.ms);
                        }
                        // Tablet/desktop: full banner cards
                        return Row(
                          children: homeTabs.map((tab) {
                            final isSelected = tab == _selectedHomeTab;
                            final isLast = tab == homeTabs.last;
                            return Expanded(
                              child: Padding(
                                padding: EdgeInsets.only(right: isLast ? 0 : 12),
                                child: _PressableScale(
                                  onTap: () => _selectHomeTab(tab),
                                  child: _HomeVibeTabBanner(tab: tab, isSelected: isSelected),
                                ),
                              ),
                            );
                          }).toList(),
                        ).animate(delay: 120.ms).fade(duration: 400.ms);
                      }),

                      const SizedBox(height: 16),

                      // ── Filters & Location ──
                      Builder(builder: (context) {
                        final isMobile = MediaQuery.of(context).size.width < 600;
                        final chipHeight = isMobile ? 30.0 : 34.0;
                        final chipPadding = isMobile ? 8.0 : 12.0;
                        final iconSize = isMobile ? 12.0 : 14.0;
                        final fontSize = isMobile ? 10.5 : 12.0;

                        Widget chip({required Widget child, required VoidCallback onTap, bool selected = false}) {
                          return _PressableScale(
                            onTap: onTap,
                            child: Container(
                              height: chipHeight,
                              padding: EdgeInsets.symmetric(horizontal: chipPadding),
                              decoration: BoxDecoration(
                                color: selected ? TheyDiColors.primary.withValues(alpha: 0.15) : TheyDiColors.card,
                                borderRadius: BorderRadius.circular(16),
                                border: Border.all(color: selected ? TheyDiColors.primary : TheyDiColors.divider),
                                boxShadow: selected ? [BoxShadow(color: TheyDiColors.primary.withValues(alpha: 0.15), blurRadius: 6, offset: const Offset(0, 2))] : null,
                              ),
                              child: child,
                            ),
                          );
                        }

                        return Row(children: [
                          Expanded(
                            child: SingleChildScrollView(
                              scrollDirection: Axis.horizontal,
                              physics: isMobile ? const NeverScrollableScrollPhysics() : const BouncingScrollPhysics(),
                              child: Row(children: [
                                chip(
                                  onTap: _showRadiusSelector,
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Icon(Icons.radar, size: iconSize, color: TheyDiColors.primary),
                                    const SizedBox(width: 4),
                                    Text(_radiusLabel, style: TheyDiTextStyles.caption.copyWith(fontSize: fontSize, color: TheyDiColors.primary, fontWeight: FontWeight.w600)),
                                    if (!isMobile) ...[const SizedBox(width: 4), Icon(Icons.keyboard_arrow_down, size: iconSize, color: TheyDiColors.primary)],
                                  ]),
                                ),
                                const SizedBox(width: 8),
                                chip(
                                  selected: _selectedSort == 'Date' || _selectedDate != null,
                                  onTap: _showDateSelector,
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Icon(Icons.schedule, size: iconSize, color: (_selectedSort == 'Date' || _selectedDate != null) ? TheyDiColors.primary : TheyDiColors.textSecondary),
                                    const SizedBox(width: 4),
                                    Text(_dateChipLabel, style: TheyDiTextStyles.caption.copyWith(fontSize: fontSize, color: (_selectedSort == 'Date' || _selectedDate != null) ? TheyDiColors.primary : TheyDiColors.textSecondary)),
                                    if (_selectedDate != null) ...[const SizedBox(width: 4), GestureDetector(onTap: () => setState(() => _selectedDate = null), child: Icon(Icons.close, size: iconSize, color: TheyDiColors.primary))],
                                  ]),
                                ),
                                const SizedBox(width: 8),
                                chip(
                                  selected: _selectedSort == 'Price' || _priceRange != null,
                                  onTap: _showPriceRangeSelector,
                                  child: Row(mainAxisSize: MainAxisSize.min, children: [
                                    Icon(Icons.sell_outlined, size: iconSize, color: (_selectedSort == 'Price' || _priceRange != null) ? TheyDiColors.primary : TheyDiColors.textSecondary),
                                    const SizedBox(width: 4),
                                    Text(_priceChipLabel, style: TheyDiTextStyles.caption.copyWith(fontSize: fontSize, color: (_selectedSort == 'Price' || _priceRange != null) ? TheyDiColors.primary : TheyDiColors.textSecondary)),
                                    if (_priceRange != null) ...[const SizedBox(width: 4), GestureDetector(onTap: () => setState(() => _priceRange = null), child: Icon(Icons.close, size: iconSize, color: TheyDiColors.primary))],
                                  ]),
                                ),
                              ]),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Row(mainAxisSize: MainAxisSize.min, children: [
                            Icon(Icons.location_on, size: iconSize, color: TheyDiColors.primary),
                            const SizedBox(width: 3),
                            Text(userCity.isNotEmpty ? '$userCity, ${CountryConstants.uae.allCities.any((c) => c.toLowerCase() == userCity.toLowerCase()) ? 'UAE' : 'India'}' : 'All Cities',
                                style: TheyDiTextStyles.caption.copyWith(fontSize: fontSize, color: TheyDiColors.primary, fontWeight: FontWeight.w600)),
                            const SizedBox(width: 4),
                            if (_locationLoading)
                              const SizedBox(width: 12, height: 12, child: CircularProgressIndicator(strokeWidth: 2))
                            else if (_userLat != null)
                              const Icon(Icons.gps_fixed, color: Colors.green, size: 12)
                            else
                              GestureDetector(onTap: _loadUserLocation, child: const Icon(Icons.gps_off, size: 12, color: TheyDiColors.textMuted)),
                          ]),
                        ]);
                      }).animate(delay: 150.ms).fade(duration: 400.ms),

                      // ── Category chips ──
                      const SizedBox(height: 14),
                      SizedBox(
                        height: 36,
                        child: ListView.separated(
                          scrollDirection: Axis.horizontal,
                          itemCount: _activeChipCategories.length,
                          separatorBuilder: (_, __) => const SizedBox(width: 8),
                          itemBuilder: (context, index) {
                            final cat = _activeChipCategories[index];
                            final isSelected = cat == _selectedCategory;
                            return _PressableScale(
                              onTap: () => setState(() => _selectedCategory = cat),
                              child: AnimatedContainer(
                                duration: const Duration(milliseconds: 200),
                                padding: const EdgeInsets.symmetric(horizontal: 16),
                                decoration: BoxDecoration(
                                  gradient: isSelected ? TheyDiColors.gradientPrimary : null,
                                  color: isSelected ? null : TheyDiColors.card,
                                  borderRadius: BorderRadius.circular(20),
                                  border: Border.all(color: isSelected ? Colors.transparent : TheyDiColors.divider),
                                  boxShadow: isSelected ? [BoxShadow(color: TheyDiColors.primary.withValues(alpha: 0.28), blurRadius: 8, offset: const Offset(0, 3))] : null,
                                ),
                                child: Center(child: Text(cat, style: TheyDiTextStyles.labelMedium.copyWith(color: isSelected ? Colors.white : TheyDiColors.textSecondary))),
                              ),
                            );
                          },
                        ),
                      ).animate(delay: 200.ms).fade(duration: 400.ms),

                      const SizedBox(height: 20),
                    ],
                  ),
                ),
              ),

              // Guests never hit Firestore for this section (eventsAsync is
              // null for them) — they go straight to the empty state below.
              isGuest
                  ? _buildEventsSection(const [], userCity, isGuest: true)
                  : eventsAsync!.when(
                      loading: () => const SliverToBoxAdapter(
                          child: Padding(padding: EdgeInsets.only(top: 60),
                              child: Center(child: CircularProgressIndicator(color: TheyDiColors.primary)))),
                      error: (e, _) => SliverToBoxAdapter(
                          child: Center(child: Padding(padding: const EdgeInsets.all(40),
                              child: Text('Failed to load events: $e', style: TheyDiTextStyles.bodySmall)))),
                      data: (allEvents) => _buildEventsSection(allEvents, userCity, isGuest: false),
                    ),
              const SliverToBoxAdapter(child: SizedBox(height: 100)),
            ],
          ),
        ),
      ),
    );
  }
}

class _EventSectionHeader extends StatelessWidget {
  final String title;
  final String subtitle;
  const _EventSectionHeader({required this.title, required this.subtitle});

  @override
  Widget build(BuildContext context) {
    return SliverToBoxAdapter(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: TheyDiTextStyles.labelLarge),
          const SizedBox(height: 4),
          Text(subtitle, style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.textSecondary)),
        ]),
      ),
    );
  }
}

class _EmptySectionMessage extends StatelessWidget {
  final String message;
  const _EmptySectionMessage({required this.message});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Text(message, style: TheyDiTextStyles.bodySmall.copyWith(color: TheyDiColors.textSecondary)),
    );
  }
}

const _kFemaleHostPink = Color.fromARGB(255, 255, 29, 162);

class _EventCard extends StatefulWidget {
  final EventModel event;
  final double distance;
  const _EventCard({required this.event, required this.distance});

  @override
  State<_EventCard> createState() => _EventCardState();
}

class _EventCardState extends State<_EventCard> {
  bool _isFemaleHost = false;

  @override
  void initState() {
    super.initState();
    _fetchHostGender();
  }

  Future<void> _fetchHostGender() async {
    try {
      final doc = await FirebaseFirestore.instance
          .collection('users')
          .doc(widget.event.creatorUid)
          .get();
      if (!mounted) return;
      final gender = (doc.data()?['gender'] as String? ?? '').toLowerCase();
      if (gender == 'female') setState(() => _isFemaleHost = true);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) {
    final event = widget.event;
    final dateStr = DateFormat('EEE, MMM d · h:mm a').format(event.dateTime);
    final distanceLabel = LocationService.formatDistance(widget.distance);

    return Container(
      margin: const EdgeInsets.only(bottom: 16),
      decoration: BoxDecoration(
          color: TheyDiColors.card,
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: TheyDiColors.divider),
          boxShadow: [
            BoxShadow(color: Colors.black.withValues(alpha: 0.05), blurRadius: 16, offset: const Offset(0, 6))
          ]),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Stack(children: [
          GestureDetector(
            onTap: () => context.push('/event/${event.id}', extra: event),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: event.allImages.isNotEmpty
                  ? Image.network(event.allImages.first, height: 120, width: double.infinity, fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => Container(height: 120, decoration: const BoxDecoration(gradient: TheyDiColors.gradientPrimary)))
                  : Container(height: 120, decoration: const BoxDecoration(gradient: TheyDiColors.gradientPrimary)),
            ),
          ),
          if (event.isOngoing)
            Positioned(top: 12, left: 12,
                child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(color: Colors.green, borderRadius: BorderRadius.circular(20)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(width: 6, height: 6, decoration: const BoxDecoration(color: Colors.white, shape: BoxShape.circle)),
                      const SizedBox(width: 4),
                      Text('Live', style: TheyDiTextStyles.caption.copyWith(color: Colors.white)),
                    ])))
          else
            Positioned(top: 12, left: 12,
                child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                    decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.4), borderRadius: BorderRadius.circular(20)),
                    child: Text(event.category, style: TheyDiTextStyles.caption.copyWith(color: Colors.white)))),
          Positioned(top: 12, right: 12,
              child: Container(padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
                  decoration: BoxDecoration(color: event.isFree ? Colors.green : Colors.black.withValues(alpha: 0.7), borderRadius: BorderRadius.circular(20)),
                  child: Text(event.priceLabel, style: TheyDiTextStyles.labelMedium.copyWith(color: Colors.white)))),
          if (distanceLabel.isNotEmpty)
            Positioned(bottom: 12, left: 12,
                child: Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                    decoration: BoxDecoration(color: Colors.black.withValues(alpha: 0.6), borderRadius: BorderRadius.circular(12)),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.near_me, size: 10, color: Colors.white70),
                      const SizedBox(width: 4),
                      Text(distanceLabel, style: TheyDiTextStyles.caption.copyWith(color: Colors.white70, fontSize: 10)),
                    ]))),
          if (_isFemaleHost)
            Positioned(
              bottom: 12,
              right: 12,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: _kFemaleHostPink.withValues(alpha: 0.88),
                  borderRadius: BorderRadius.circular(20),
                ),
                child: const Row(mainAxisSize: MainAxisSize.min, children: [
                  Text('♀', style: TextStyle(fontSize: 10, color: Colors.white)),
                  SizedBox(width: 3),
                  Text('Women-led', style: TextStyle(fontSize: 10, color: Colors.white, fontWeight: FontWeight.w600)),
                ]),
              ),
            ),
        ]),
        GestureDetector(
          onTap: () => context.push('/event/${event.id}', extra: event),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(child: Text(event.title, style: TheyDiTextStyles.headlineMedium.copyWith(letterSpacing: -0.2, height: 1.15), maxLines: 1, overflow: TextOverflow.ellipsis)),
                if (event.ageGroup.isNotEmpty) ...[
                  const SizedBox(width: 8),
                  Container(padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                      decoration: BoxDecoration(color: TheyDiColors.primary.withValues(alpha: 0.12), borderRadius: BorderRadius.circular(8)),
                      child: Text(event.ageGroup, style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.primary, fontSize: 10, fontWeight: FontWeight.w600))),
                ],
              ]),
              if (event.description.isNotEmpty) ...[
                const SizedBox(height: 4),
                Text(event.description, style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.textSecondary, height: 1.4), maxLines: 2, overflow: TextOverflow.ellipsis),
              ],
              const SizedBox(height: 10),
              Row(children: [const Icon(Icons.calendar_today_outlined, size: 14, color: TheyDiColors.textMuted), const SizedBox(width: 4), Text(dateStr, style: TheyDiTextStyles.caption)]),
              const SizedBox(height: 4),
              if (distanceLabel.isNotEmpty) ...[
                Row(children: [const Icon(Icons.near_me, size: 14, color: TheyDiColors.primary), const SizedBox(width: 4), Text(distanceLabel, style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.primary))]),
                const SizedBox(height: 4),
              ],
              Row(children: [const Icon(Icons.location_on_outlined, size: 14, color: TheyDiColors.textMuted), const SizedBox(width: 4), Expanded(child: Text(event.location, style: TheyDiTextStyles.caption, maxLines: 1, overflow: TextOverflow.ellipsis))]),
              const SizedBox(height: 10),
              Row(children: [
                Row(children: [
                  const Icon(Icons.people_outline, size: 14, color: TheyDiColors.textMuted),
                  const SizedBox(width: 4),
                  Text('${event.currentAttendees} / ${event.maxAttendees} going',
                      style: TheyDiTextStyles.caption.copyWith(color: event.spotsLeft < 5 ? TheyDiColors.error : TheyDiColors.textMuted)),
                ]),
                if (event.durationHours > 0) ...[
                  const SizedBox(width: 10),
                  Row(children: [const Icon(Icons.timer_outlined, size: 14, color: TheyDiColors.textMuted), const SizedBox(width: 4), Text('${event.durationHours}h', style: TheyDiTextStyles.caption.copyWith(color: TheyDiColors.textMuted))]),
                ],
                const Spacer(),
                Container(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                  decoration: BoxDecoration(gradient: TheyDiColors.gradientPrimary, borderRadius: BorderRadius.circular(20),
                      boxShadow: [BoxShadow(color: TheyDiColors.primary.withValues(alpha: 0.35), blurRadius: 10, offset: const Offset(0, 4))]),
                  child: Text('View', style: TheyDiTextStyles.labelMedium.copyWith(color: Colors.white)),
                ),
              ]),
            ]),
          ),
        ),
      ]),
    );
  }
}

class _HomeVibeTabBanner extends StatelessWidget {
  final String tab;
  final bool isSelected;
  const _HomeVibeTabBanner({required this.tab, required this.isSelected});

  static const Map<String, String> _bannerImageUrls = {
    'Social': '',
    'Professional': '',
  };

  @override
  Widget build(BuildContext context) {
    final isSocial = tab == 'Social';
    final gradientColors = isSocial
        ? const [Color(0xFFFF7A59), Color(0xFFFFB199)]
        : const [Color(0xFF4C6FFF), Color(0xFF7B5CFA)];
    final glowColor = isSocial ? const Color(0xFFFF7A59) : const Color(0xFF4C6FFF);
    final bannerUrl = _bannerImageUrls[tab] ?? '';

    return AnimatedContainer(
      duration: const Duration(milliseconds: 200),
      height: 92,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(18),
        gradient: LinearGradient(colors: gradientColors, begin: Alignment.topLeft, end: Alignment.bottomRight),
        image: bannerUrl.isNotEmpty
            ? DecorationImage(image: NetworkImage(bannerUrl), fit: BoxFit.cover,
                colorFilter: ColorFilter.mode(Colors.black.withValues(alpha: 0.32), BlendMode.darken),
                onError: (_, __) {})
            : null,
        border: Border.all(color: isSelected ? Colors.white : Colors.transparent, width: isSelected ? 2.5 : 0),
        boxShadow: isSelected ? [BoxShadow(color: glowColor.withValues(alpha: 0.45), blurRadius: 16, offset: const Offset(0, 6))] : null,
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(16),
        child: Stack(children: [
          Positioned(right: -8, bottom: -8,
              child: Icon(isSocial ? Icons.celebration_outlined : Icons.work_outline, size: 64, color: Colors.white.withValues(alpha: 0.18))),
          Padding(padding: const EdgeInsets.all(14),
              child: Align(alignment: Alignment.bottomLeft,
                  child: Text(tab, style: TheyDiTextStyles.headlineMedium.copyWith(color: Colors.white, fontWeight: FontWeight.w700)))),
          if (isSelected) const Positioned(top: 10, right: 10, child: Icon(Icons.check_circle, color: Colors.white, size: 18)),
        ]),
      ),
    );
  }
}

class _PressableScale extends StatefulWidget {
  final Widget child;
  final VoidCallback onTap;
  const _PressableScale({required this.child, required this.onTap});

  @override
  State<_PressableScale> createState() => _PressableScaleState();
}

class _PressableScaleState extends State<_PressableScale> {
  bool _pressed = false;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: widget.onTap,
      onTapDown: (_) => setState(() => _pressed = true),
      onTapCancel: () => setState(() => _pressed = false),
      onTapUp: (_) => setState(() => _pressed = false),
      child: AnimatedScale(
        scale: _pressed ? 0.94 : 1.0,
        duration: const Duration(milliseconds: 110),
        curve: Curves.easeOut,
        child: widget.child,
      ),
    );
  }
}