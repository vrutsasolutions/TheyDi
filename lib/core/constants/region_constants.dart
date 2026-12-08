// lib/core/constants/region_constants.dart
//
// SINGLE SOURCE OF TRUTH for everything money / phone / tax / payout related,
// keyed by ISO 3166-1 alpha-2 country code.
//
// This file deliberately does NOT duplicate the geography lists (states,
// emirates, cities, map centres) — those already live in
// `country_constants.dart` and stay there. This file is the *financial and
// regulatory* layer that sits beside it. `RegionService` bridges the two.
//
// Rules this file enforces:
//   • ISO code is the key everywhere. Display names are never used for logic.
//   • Currency is a property of the EVENT and the TRANSACTION, not of the
//     device or the viewer.
//   • Tax RATES are NOT hardcoded here. They are fetched from Firestore
//     (`config/tax/{countryCode}`) by the backend tax engine. The values in
//     [defaultTaxRates] below are seed/fallback values only and are flagged
//     for accountant sign-off before go-live.

/// How a host gets paid in a given country. Drives which bank fields the
/// Personal Details screen renders and which validators run.
enum PayoutFieldSet { indiaBank, uaeBank }

/// Which gateway handles a transaction. Resolved SERVER-SIDE. The client
/// only ever reads this to decide which SDK to open.
enum PaymentGateway { razorpay, stripe, none }

/// What a market is allowed to do commercially.
///
/// This is a SEPARATE concern from currency and address format. A market can
/// be fully localised (its own currency, phone format, emirate list) and
/// still carry no money at all.
///
///   • [full]     — paid events, checkout, commissions and host payouts.
///   • [freeOnly] — free events only. No ticket price, no checkout, no
///                  commission, no payout configuration. Every social and
///                  community feature stays available.
enum MarketMode { full, freeOnly }

class RegionConfig {
  /// ISO 3166-1 alpha-2, UPPER CASE. The canonical key. e.g. 'IN', 'AE'.
  final String countryCode;

  /// Display name. For UI only — never branch on this.
  final String countryName;

  /// ISO 4217. e.g. 'INR', 'AED'.
  final String currencyCode;

  /// Short symbol for compact UI (cards, chips, price badges).
  final String currencySymbol;

  /// Longer/native symbol for receipts and invoices.
  final String currencySymbolLong;

  /// ISO 4217 exponent — number of decimal places. Both INR and AED are 2,
  /// so 1 INR = 100 paise and 1 AED = 100 fils.
  final int currencyExponent;

  /// E.164 calling code including the '+'. e.g. '+91'.
  final String callingCode;

  /// Number of digits in a national (subscriber) phone number, excluding the
  /// calling code. India: 10. UAE: 9 (e.g. 50 123 4567).
  final List<int> nationalPhoneLengths;

  /// First digits a valid mobile number may start with, after the calling
  /// code. Used by [RegionalValidationService].
  final List<String> mobilePrefixes;

  /// Label for the first-level administrative division.
  final String adminLabel;

  /// Label for the postal field. India: 'PIN Code'. UAE: 'PO Box'.
  final String postalLabel;

  /// Whether the postal field is mandatory. UAE addresses frequently have no
  /// PO Box, so it is optional there.
  final bool postalRequired;

  /// IANA timezone for displaying event local time. All timestamps are
  /// STORED IN UTC and converted for display only.
  final String timezone;

  /// Which bank fields a host in this country must fill in.
  final PayoutFieldSet payoutFieldSet;

  /// Gateway that CAN serve this country, subject to merchant onboarding.
  /// The server still refuses to charge if credentials are missing.
  final PaymentGateway gateway;

  /// Smallest chargeable amount in MINOR UNITS, imposed by the gateway.
  /// Razorpay: 100 paise (₹1). Stripe UAE: 200 fils (AED 2.00).
  final int minChargeMinor;

  /// Tax label shown on invoices in this jurisdiction.
  final String taxLabel;

  /// What this market may do commercially. See [MarketMode].
  ///
  /// The client reads this to decide what to RENDER. It is never the
  /// enforcement point — Firestore rules and the Cloud Functions enforce the
  /// same rule independently, so a modified client gains nothing.
  final MarketMode marketMode;

  /// Approximate geographic bounds, used to reject an event whose pinned
  /// coordinates are plainly not in the country it claims.
  ///
  /// A bounding box is deliberately coarse: it catches an event pinned in
  /// Mumbai but filed as Dubai. It does NOT resolve precise borders — the box
  /// for the UAE overlaps slivers of Oman and Saudi Arabia. Treat it as a
  /// sanity check, not as a border authority.
  final double minLatitude;
  final double maxLatitude;
  final double minLongitude;
  final double maxLongitude;

  const RegionConfig({
    required this.countryCode,
    required this.countryName,
    required this.currencyCode,
    required this.currencySymbol,
    required this.currencySymbolLong,
    required this.currencyExponent,
    required this.callingCode,
    required this.nationalPhoneLengths,
    required this.mobilePrefixes,
    required this.adminLabel,
    required this.postalLabel,
    required this.postalRequired,
    required this.timezone,
    required this.payoutFieldSet,
    required this.gateway,
    required this.minChargeMinor,
    required this.taxLabel,
    required this.marketMode,
    required this.minLatitude,
    required this.maxLatitude,
    required this.minLongitude,
    required this.maxLongitude,
  });

  /// 10^exponent — how many minor units make one major unit.
  int get minorPerMajor {
    var m = 1;
    for (var i = 0; i < currencyExponent; i++) {
      m *= 10;
    }
    return m;
  }

  bool get isIndia => countryCode == 'IN';
  bool get isUae => countryCode == 'AE';

  // ── Market capabilities ──────────────────────────────────────────────────
  //
  // Everything below is derived from [marketMode] alone, so there is exactly
  // one switch to flip if a market's commercial model ever changes.

  /// Whether a host in this market may put a price on an event.
  bool get allowsPaidEvents => marketMode == MarketMode.full;

  /// Whether attendee checkout exists in this market at all.
  bool get allowsCheckout => marketMode == MarketMode.full;

  /// Whether the platform takes a convenience fee in this market.
  bool get allowsPlatformFee => marketMode == MarketMode.full;

  /// Whether a host in this market needs to supply bank/payout details.
  /// No money moves in a free-only market, so there is nothing to pay out.
  bool get allowsHostPayouts => marketMode == MarketMode.full;

  /// Whether this market is free-only. Convenience inverse of the above.
  bool get isFreeOnly => marketMode == MarketMode.freeOnly;

  /// True when [lat]/[lng] fall inside this country's approximate bounds.
  /// See the caveat on [minLatitude].
  bool containsCoordinates(double? lat, double? lng) {
    if (lat == null || lng == null) return false;
    return lat >= minLatitude &&
        lat <= maxLatitude &&
        lng >= minLongitude &&
        lng <= maxLongitude;
  }
}

class RegionConstants {
  RegionConstants._();

  static const RegionConfig india = RegionConfig(
    countryCode: 'IN',
    countryName: 'India',
    currencyCode: 'INR',
    currencySymbol: '₹', // ₹
    currencySymbolLong: '₹',
    currencyExponent: 2,
    callingCode: '+91',
    nationalPhoneLengths: [10],
    mobilePrefixes: ['6', '7', '8', '9'],
    adminLabel: 'State',
    postalLabel: 'PIN Code',
    postalRequired: true,
    timezone: 'Asia/Kolkata',
    payoutFieldSet: PayoutFieldSet.indiaBank,
    gateway: PaymentGateway.razorpay,
    minChargeMinor: 100, // ₹1.00
    taxLabel: 'GST',
    // India is UNCHANGED: paid events, checkout, commission and payouts all
    // continue exactly as they do today.
    marketMode: MarketMode.full,
    minLatitude: 6.0,
    maxLatitude: 37.6,
    minLongitude: 68.0,
    maxLongitude: 97.5,
  );

  static const RegionConfig uae = RegionConfig(
    countryCode: 'AE',
    countryName: 'United Arab Emirates',
    currencyCode: 'AED',
    currencySymbol: 'AED',
    currencySymbolLong: 'د.إ', // د.إ
    currencyExponent: 2,
    callingCode: '+971',
    // UAE mobile subscriber numbers are 9 digits after +971 (e.g. 501234567).
    nationalPhoneLengths: [9],
    // UAE mobile network prefixes.
    mobilePrefixes: ['50', '52', '54', '55', '56', '58'],
    adminLabel: 'Emirate',
    postalLabel: 'PO Box',
    postalRequired: false,
    timezone: 'Asia/Dubai',
    payoutFieldSet: PayoutFieldSet.uaeBank,
    // Kept as the gateway that WOULD serve this country if the market ever
    // moved to MarketMode.full. While marketMode is freeOnly nothing reads
    // it, because no order is ever created for a UAE event.
    gateway: PaymentGateway.stripe,
    minChargeMinor: 200, // AED 2.00 — Stripe UAE minimum
    taxLabel: 'VAT',
    // ⚠️  THE UAE MARKET IS FREE-ONLY.
    //
    // No ticket price, no checkout, no commission, no payout details. Every
    // social, community, discovery, QR check-in and moderation feature stays
    // fully available — only money is switched off.
    //
    // Flipping this single value to MarketMode.full is what would re-enable
    // paid events in the UAE, and it must not be flipped until UAE merchant
    // onboarding, VAT registration and a legal review are actually complete.
    marketMode: MarketMode.freeOnly,
    minLatitude: 22.0,
    maxLatitude: 26.6,
    minLongitude: 51.0,
    maxLongitude: 56.6,
  );

  /// Every supported region, in the order they should appear in dropdowns.
  static const List<RegionConfig> all = [india, uae];

  /// The region used when nothing else is known. Keeps every pre-existing
  /// Indian record and every legacy code path behaving exactly as before.
  static const RegionConfig fallback = india;

  static const List<String> supportedCodes = ['IN', 'AE'];

  /// Looks up a region by ISO code, case-insensitively. Accepts 'in', 'IN',
  /// 'ae', 'AE'. Returns null when unsupported, so callers can decide
  /// whether to fall back or to reject.
  static RegionConfig? byCode(String? code) {
    if (code == null) return null;
    final normalized = code.trim().toUpperCase();
    if (normalized.isEmpty) return null;
    for (final r in all) {
      if (r.countryCode == normalized) return r;
    }
    return null;
  }

  /// Looks up by ISO 4217 currency code — 'INR' / 'AED'.
  static RegionConfig? byCurrency(String? currencyCode) {
    if (currencyCode == null) return null;
    final normalized = currencyCode.trim().toUpperCase();
    for (final r in all) {
      if (r.currencyCode == normalized) return r;
    }
    return null;
  }

  /// Bridge for LEGACY DATA ONLY. Existing Firestore documents store
  /// `country` as a display name ('India', 'United Arab Emirates') rather
  /// than an ISO code. New writes must always store `countryCode`; this
  /// exists so old documents still resolve correctly.
  static RegionConfig? byLegacyName(String? name) {
    if (name == null) return null;
    final n = name.trim().toLowerCase();
    if (n.isEmpty) return null;
    if (n == 'india' || n == 'bharat') return india;
    if (n == 'united arab emirates' ||
        n == 'uae' ||
        n == 'u.a.e.' ||
        n == 'emirates') {
      return uae;
    }
    return null;
  }

  // ── Tax seed values ──────────────────────────────────────────────────────
  //
  // ⚠️  THESE ARE SEED / FALLBACK VALUES ONLY AND REQUIRE ACCOUNTANT SIGN-OFF.
  //
  // The authoritative rates are read at runtime by the backend from
  // Firestore `config/tax/{countryCode}`, which carries effective dates and
  // registration-status rules. These constants exist so the app has a sane
  // value before that config document is seeded, and so a developer can see
  // the expected shape.
  //
  // Sources checked on 2026-12-06:
  //   • UAE: standard VAT rate 5%, registration threshold AED 375,000
  //     (voluntary AED 187,500) — UAE Federal Tax Authority.
  //   • India: GST on platform/commission (intermediary service) is NOT a
  //     single universal number. It depends on place of supply, the host's
  //     registration status and the nature of the supply. It is intentionally
  //     left null here so nothing is silently charged before review.
  static const Map<String, double?> defaultTaxRatePercentOnPlatformFee = {
    'AE': 5.0, // UAE VAT standard rate
    'IN': null, // ⚠️ MUST be set by the accountant in config/tax/IN
  };

  /// VAT registration thresholds, in MAJOR units of the local currency.
  /// Used only to prompt a host to supply a TRN — never to decide tax.
  static const Map<String, double?> vatRegistrationThreshold = {
    'AE': 375000.0, // AED — mandatory registration threshold
    'IN': null, // ⚠️ GST thresholds vary by state and supply type
  };
}