// lib/core/services/region_service.dart
//
// Resolves "which region applies here?" — and keeps the five DIFFERENT
// regional notions the app deals with strictly apart:
//
//   1. accountRegion   — the country the user chose at signup. Their home.
//   2. deviceRegion    — where the handset physically is right now.
//   3. eventRegion     — the country the event takes place in.
//   4. hostRegion      — the host's payout/settlement country.
//   5. settlementRegion— the country the money actually settles in.
//
// These are NOT interchangeable. An Indian user in Dubai must be able to
// browse and book UAE events without their account country changing, and
// the booking must be in AED because the EVENT is in AED — not because the
// phone happens to be on an Etisalat tower.
//
// The rule, in one line: **money follows the event, discovery follows the
// user, payouts follow the host.**

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../constants/country_constants.dart';
import '../constants/region_constants.dart';

class RegionService {
  RegionService._();

  // ── 1. Account region ────────────────────────────────────────────────────

  /// The region recorded on the user's own profile document.
  ///
  /// Reads the new `countryCode` field first; falls back to the legacy
  /// `country` display-name field so every pre-existing Indian profile keeps
  /// resolving to India without any migration having run yet.
  static RegionConfig accountRegionFromUserData(Map<String, dynamic>? data) {
    if (data == null) return RegionConstants.fallback;
    return RegionConstants.byCode(data['countryCode'] as String?) ??
        RegionConstants.byLegacyName(data['country'] as String?) ??
        RegionConstants.fallback;
  }

  /// Live lookup of the signed-in user's account region.
  static Future<RegionConfig> currentAccountRegion() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return RegionConstants.fallback;
    try {
      final doc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      return accountRegionFromUserData(doc.data());
    } catch (_) {
      return RegionConstants.fallback;
    }
  }

  // ── 3. Event region — THE ONE THAT DECIDES CURRENCY ──────────────────────

  /// The region an event belongs to, which determines its currency, its
  /// displayed location format and its local timezone.
  ///
  /// Resolution order, most to least reliable:
  ///   1. `countryCode` — written by every new Create Event.
  ///   2. `currencyCode` — if the money is known, the country follows.
  ///   3. `country` display name — legacy documents.
  ///   4. India — every event that existed before UAE support was added.
  static RegionConfig eventRegionFromData(Map<String, dynamic>? data) {
    if (data == null) return RegionConstants.fallback;
    return RegionConstants.byCode(data['countryCode'] as String?) ??
        RegionConstants.byCurrency(data['currencyCode'] as String?) ??
        RegionConstants.byLegacyName(data['country'] as String?) ??
        RegionConstants.fallback;
  }

  // ── 4. Host region — decides payout rails and bank fields ────────────────

  /// Where a host is paid out. This is deliberately a SEPARATE field from
  /// the account country: a host can move country, and historical payouts
  /// must keep settling where they were earned.
  static RegionConfig hostPayoutRegionFromUserData(Map<String, dynamic>? data) {
    if (data == null) return RegionConstants.fallback;
    return RegionConstants.byCode(data['payoutCountryCode'] as String?) ??
        accountRegionFromUserData(data);
  }

  // ── Geography bridge ─────────────────────────────────────────────────────

  /// Maps a financial [RegionConfig] onto the geography config that holds
  /// the state/emirate and city lists, so the two never drift apart.
  static CountryConfig geographyFor(RegionConfig region) =>
      CountryConstants.byIso(region.countryCode.toLowerCase()) ??
      CountryConstants.india;

  /// The reverse: geography config → financial region.
  static RegionConfig financialFor(CountryConfig country) =>
      RegionConstants.byCode(country.isoCode) ?? RegionConstants.fallback;

  // ── Display helpers ──────────────────────────────────────────────────────

  /// Formats an event's location the way the spec requires:
  ///   India → "Bengaluru, Karnataka, India"
  ///   UAE   → "Dubai, Dubai, United Arab Emirates"
  /// Empty parts are dropped rather than leaving ", ," in the string.
  static String formatLocation({
    required String city,
    required String stateOrEmirate,
    required RegionConfig region,
  }) {
    final parts = [
      city.trim(),
      stateOrEmirate.trim(),
      region.countryName,
    ].where((p) => p.isNotEmpty).toList();
    return parts.join(', ');
  }

  // ── Booking eligibility ──────────────────────────────────────────────────

  /// Whether a user whose account is in [userRegion] may make a PAID booking
  /// on an event in [eventRegion].
  ///
  /// Cross-border paid booking is DISABLED by default. Charging an Indian
  /// card in AED, or vice versa, needs a server-calculated conversion with
  /// the rate recorded, plus merchant and FX approval that is not in place.
  /// Until that exists, the honest behaviour is to refuse rather than to
  /// quietly convert.
  ///
  /// FREE events are always joinable across borders — no money moves, so
  /// none of the above applies.
  static bool canBookPaid({
    required RegionConfig userRegion,
    required RegionConfig eventRegion,
  }) =>
      userRegion.countryCode == eventRegion.countryCode;

  /// Message shown when [canBookPaid] is false. Plain, no jargon.
  static String crossBorderBlockMessage(RegionConfig eventRegion) =>
      'Paid bookings for events in ${eventRegion.countryName} are currently '
      'available to ${eventRegion.countryName} accounts only. You can still '
      'join free experiences here.';
}