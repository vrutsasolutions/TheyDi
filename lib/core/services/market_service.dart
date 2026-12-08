// lib/core/services/market_service.dart
//
// Answers one question: WHICH MARKET is this account in, and what may that
// market do?
//
// "Market" is deliberately a different thing from the other regional notions
// already handled by RegionService:
//
//   • accountRegion  — the country on the profile (address/display).
//   • eventRegion    — the country the event happens in (decides currency).
//   • hostRegion     — the country a host settles in (decides bank fields).
//   • MARKET         — the commercial configuration the account runs under.
//
// The market is what decides whether paid events exist at all. It is stored
// in its own field, `marketCountryCode`, so that a user editing their city or
// country on the profile screen can never move themselves between markets.
//
// ── How the market is determined (spec §1) ───────────────────────────────
//
//   1. `marketCountryCode` — written once at signup from the country the user
//      selected. The authoritative value.
//   2. `countryCode`       — the account country, for accounts created before
//      the market field existed.
//   3. `country`           — the legacy display name.
//   4. India               — every account that predates UAE support.
//
// Nationality, name, ethnicity and passport country are NEVER consulted. An
// Indian national resident in the UAE selects the UAE at signup and gets the
// UAE market, exactly like anyone else there.
//
// ── Where this is enforced ───────────────────────────────────────────────
//
// This file decides what the app RENDERS. It is not the enforcement point.
// The same rules are enforced independently in:
//
//   • firestore.rules  — event creation and update, and the market lock.
//   • functions/index.js — every order, quote and payout call.
//
// So a modified client that skips these checks still cannot create a paid
// UAE event or reach checkout.

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';

import '../constants/region_constants.dart';

class MarketService {
  MarketService._();

  /// Firestore field holding the account's market. Declared here so the
  /// signup writer, the profile screens and the admin tooling all agree.
  static const String marketFieldName = 'marketCountryCode';

  /// Firestore field holding ISO codes a user has been explicitly approved
  /// to create events in, beyond their own market (spec §3, §7). Absent or
  /// empty for virtually every account; only an admin can write it.
  static const String crossMarketApprovalFieldName = 'crossMarketEventApproval';

  // ── Resolution ───────────────────────────────────────────────────────────

  /// Resolves the market from a user document, following the order documented
  /// at the top of this file. Never throws; never returns null.
  static RegionConfig marketFromUserData(Map<String, dynamic>? data) {
    if (data == null) return RegionConstants.fallback;
    return RegionConstants.byCode(data[marketFieldName] as String?) ??
        RegionConstants.byCode(data['countryCode'] as String?) ??
        RegionConstants.byLegacyName(data['country'] as String?) ??
        RegionConstants.fallback;
  }

  /// Live lookup of the signed-in account's market.
  ///
  /// Falls back to India on any read failure. That is the safe direction: a
  /// transient Firestore error must not silently hand someone the wrong
  /// commercial configuration, and India is where every pre-existing account
  /// already is.
  static Future<RegionConfig> currentMarket() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return RegionConstants.fallback;
    try {
      final doc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      return marketFromUserData(doc.data());
    } catch (_) {
      return RegionConstants.fallback;
    }
  }

  /// The ISO codes a user document is allowed to create events in: their own
  /// market, plus any admin-granted exceptions.
  static List<String> allowedEventCountryCodes(Map<String, dynamic>? data) {
    final market = marketFromUserData(data);
    final codes = <String>{market.countryCode};
    final raw = data?[crossMarketApprovalFieldName];
    if (raw is List) {
      for (final entry in raw) {
        if (entry is String) {
          final region = RegionConstants.byCode(entry);
          if (region != null) codes.add(region.countryCode);
        }
      }
    }
    // Preserve the dropdown order declared in RegionConstants.all rather than
    // whatever order the set happens to iterate in.
    return RegionConstants.all
        .map((r) => r.countryCode)
        .where(codes.contains)
        .toList();
  }

  /// The regions a user may create events in, ready for a dropdown.
  static List<RegionConfig> allowedEventRegions(Map<String, dynamic>? data) =>
      allowedEventCountryCodes(data)
          .map((c) => RegionConstants.byCode(c)!)
          .toList();

  // ── Capability questions ─────────────────────────────────────────────────

  /// Whether a host operating under [market] may price an event held in
  /// [eventRegion].
  ///
  /// BOTH have to permit it. A host in a full market cannot create a paid
  /// event in a free-only country, and a host in a free-only market cannot
  /// create a paid event anywhere.
  static bool canCreatePaidEvent({
    required RegionConfig market,
    required RegionConfig eventRegion,
  }) =>
      market.allowsPaidEvents && eventRegion.allowsPaidEvents;

  /// Whether checkout may run for an event in [eventRegion].
  static bool canCheckout(RegionConfig eventRegion) =>
      eventRegion.allowsCheckout;

  /// Whether the payout/bank section should be shown to an account in
  /// [market]. Free-only markets never move money, so there is nothing to
  /// collect bank details for (spec §2).
  static bool needsPayoutDetails(RegionConfig market) =>
      market.allowsHostPayouts;

  // ── Location validation (spec §3) ────────────────────────────────────────

  /// Whether [lat]/[lng] sit inside [region]'s approximate bounds.
  ///
  /// Checked against the pinned coordinates rather than the typed address,
  /// because the address field is free text and a host can put anything in
  /// it. See the caveat on [RegionConfig.minLatitude]: this rejects gross
  /// mismatches, not borderline ones.
  static bool coordinatesInsideRegion({
    required RegionConfig region,
    required double? lat,
    required double? lng,
  }) =>
      region.containsCoordinates(lat, lng);

  /// Message shown when the pin does not match the selected country.
  static String coordinateMismatchMessage(RegionConfig region) =>
      'The pinned location does not look like it is in '
      '${region.countryName}. Move the pin to a venue in '
      '${region.countryName}, or change the country above.';

  // ── User-facing copy ─────────────────────────────────────────────────────

  /// Shown on the Create Event screen in a free-only market, in place of the
  /// Free/Paid switch.
  static String freeOnlyCreateEventNotice(RegionConfig market) =>
      'All gatherings in ${market.countryName} are free on TheyDi. '
      'There is no ticket price and no booking fee.';

  /// Shown if anything tries to reach checkout for a free-only event.
  static String freeOnlyCheckoutMessage(RegionConfig eventRegion) =>
      'Events in ${eventRegion.countryName} are free on TheyDi, so there is '
      'nothing to pay. No charge was made.';

  /// Shown when a host tries to create an event outside their own market.
  static String outsideMarketMessage({
    required RegionConfig market,
    required RegionConfig attempted,
  }) =>
      'Your account is registered in ${market.countryName}, so you can create '
      'events in ${market.countryName} only. Creating events in '
      '${attempted.countryName} needs approval from TheyDi support.';
}