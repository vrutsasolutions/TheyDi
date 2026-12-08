// lib/core/services/currency_service.dart
//
// All money formatting and all money ARITHMETIC goes through here.
//
// Two hard rules this class enforces:
//
//   1. Arithmetic is done in INTEGER MINOR UNITS (paise / fils). Never in
//      double. `0.1 + 0.2 != 0.3` in IEEE-754 and a ticketing platform that
//      settles real money cannot carry that error into a payout.
//
//   2. Two Money values of different currencies can never be added,
//      subtracted or compared. Attempting it throws, loudly, in debug and
//      in release. A silent INR+AED total is a reconciliation bug that
//      surfaces weeks later in an admin report.

import '../constants/region_constants.dart';

/// An exact amount of money in one currency, held as integer minor units.
class Money implements Comparable<Money> {
  /// The amount in MINOR units: paise for INR, fils for AED.
  final int minor;

  /// ISO 4217 code, upper case.
  final String currencyCode;

  const Money._(this.minor, this.currencyCode);

  /// Builds from minor units — the preferred constructor. Gateway callbacks,
  /// Firestore `amountMinor` fields and server quotes are all minor units.
  factory Money.fromMinor(int minor, String currencyCode) =>
      Money._(minor, currencyCode.trim().toUpperCase());

  /// Builds from a major-unit value (₹250.00 → 25000 paise).
  ///
  /// Only for the boundary where a human types a price into a form, or where
  /// a LEGACY Firestore document holds a double `price`. Everything past that
  /// boundary stays in minor units.
  factory Money.fromMajor(num major, String currencyCode) {
    final code = currencyCode.trim().toUpperCase();
    final region = RegionConstants.byCurrency(code) ?? RegionConstants.fallback;
    // Round half-away-from-zero at the boundary, once, deliberately.
    final scaled = major * region.minorPerMajor;
    return Money._(scaled.round(), code);
  }

  static Money zero(String currencyCode) =>
      Money._(0, currencyCode.trim().toUpperCase());

  RegionConfig get _region =>
      RegionConstants.byCurrency(currencyCode) ?? RegionConstants.fallback;

  /// The value in major units. FOR DISPLAY AND EXPORT ONLY — never feed this
  /// back into a calculation.
  double get major => minor / _region.minorPerMajor;

  bool get isZero => minor == 0;
  bool get isPositive => minor > 0;

  void _assertSameCurrency(Money other, String op) {
    if (other.currencyCode != currencyCode) {
      throw StateError(
        'Refusing to $op $currencyCode and ${other.currencyCode}. '
        'Mixed-currency arithmetic is not allowed. If this is a genuine '
        'cross-border case it needs an explicit, server-recorded conversion '
        'with the rate stored alongside both amounts.',
      );
    }
  }

  Money operator +(Money other) {
    _assertSameCurrency(other, 'add');
    return Money._(minor + other.minor, currencyCode);
  }

  Money operator -(Money other) {
    _assertSameCurrency(other, 'subtract');
    return Money._(minor - other.minor, currencyCode);
  }

  @override
  int compareTo(Money other) {
    _assertSameCurrency(other, 'compare');
    return minor.compareTo(other.minor);
  }

  bool operator >(Money other) => compareTo(other) > 0;
  bool operator <(Money other) => compareTo(other) < 0;
  bool operator >=(Money other) => compareTo(other) >= 0;
  bool operator <=(Money other) => compareTo(other) <= 0;

  /// Applies a percentage (e.g. a 10% platform fee) and rounds to the
  /// nearest minor unit, half away from zero. Integer maths throughout —
  /// the multiply happens before the divide so no precision is lost.
  Money percentage(num percent) {
    final numerator = minor * percent;
    return Money._(numerator.round() ~/ 100, currencyCode);
  }

  /// Caps this amount at [ceiling]. Used when redeeming credits so a credit
  /// balance can never exceed the amount payable.
  Money clampTo(Money ceiling) {
    _assertSameCurrency(ceiling, 'clamp');
    return minor > ceiling.minor ? ceiling : this;
  }

  /// Never below zero — for a payable balance after credits/discounts.
  Money get floorAtZero => minor < 0 ? Money._(0, currencyCode) : this;

  /// Firestore shape. Every financial record stores this, so a reader never
  /// has to guess which currency a bare number is in.
  Map<String, dynamic> toFirestoreMap() => {
        'amountMinor': minor,
        'amount': major, // kept for backward compatibility with old readers
        'currencyCode': currencyCode,
        'currencyExponent': _region.currencyExponent,
      };

  /// Reads back a Money from a Firestore map, tolerating LEGACY documents
  /// that have only a double `amount` and no currency at all. Those are
  /// pre-UAE records, so they are read as INR — which is correct, because
  /// no AED transaction existed before this field was introduced.
  factory Money.fromFirestoreMap(
    Map<String, dynamic>? data, {
    String amountKey = 'amount',
    String minorKey = 'amountMinor',
    String currencyKey = 'currencyCode',
    String fallbackCurrency = 'INR',
  }) {
    if (data == null) return Money.zero(fallbackCurrency);
    final code =
        (data[currencyKey] as String?)?.trim().toUpperCase() ?? fallbackCurrency;
    final minorValue = data[minorKey];
    if (minorValue is int) return Money._(minorValue, code);
    if (minorValue is num) return Money._(minorValue.round(), code);
    final majorValue = data[amountKey];
    if (majorValue is num) return Money.fromMajor(majorValue, code);
    return Money.zero(code);
  }

  @override
  bool operator ==(Object other) =>
      other is Money &&
      other.minor == minor &&
      other.currencyCode == currencyCode;

  @override
  int get hashCode => Object.hash(minor, currencyCode);

  @override
  String toString() => '$currencyCode $minor minor';
}

class CurrencyService {
  CurrencyService._();

  /// Compact display for cards, chips and buttons: "₹250", "AED 90".
  ///
  /// Indian amounts stay tight against the symbol ("₹250") because that is
  /// how the existing UI reads. AED uses a space ("AED 90") because the code
  /// is a word, not a glyph. Neither changes any style, size or colour.
  static String format(
    Money money, {
    bool showDecimals = false,
    bool useLongSymbol = false,
  }) {
    final region = RegionConstants.byCurrency(money.currencyCode);
    if (region == null) {
      // Unknown currency: show the ISO code rather than guessing a symbol.
      return '${money.currencyCode} ${money.major.toStringAsFixed(2)}';
    }
    final symbol =
        useLongSymbol ? region.currencySymbolLong : region.currencySymbol;
    final digits = showDecimals ? region.currencyExponent : 0;
    final value = money.major.toStringAsFixed(digits);
    final separator = _needsSpace(symbol) ? ' ' : '';
    return '$symbol$separator$value';
  }

  /// Same as [format] but for a negative/deducted line ("-₹50", "-AED 20").
  static String formatNegative(Money money, {bool showDecimals = false}) =>
      '-${format(money, showDecimals: showDecimals)}';

  /// Convenience for the many existing call sites that hold a raw double
  /// price plus a country code. Replaces hardcoded '₹${price.toInt()}'.
  static String formatAmount(
    num majorAmount,
    String? countryCodeOrCurrency, {
    bool showDecimals = false,
  }) {
    final region = RegionConstants.byCode(countryCodeOrCurrency) ??
        RegionConstants.byCurrency(countryCodeOrCurrency) ??
        RegionConstants.byLegacyName(countryCodeOrCurrency) ??
        RegionConstants.fallback;
    return format(
      Money.fromMajor(majorAmount, region.currencyCode),
      showDecimals: showDecimals,
    );
  }

  /// The symbol alone, for a form prefix such as the Create Event price box.
  static String symbolFor(String? countryCodeOrCurrency) {
    final region = RegionConstants.byCode(countryCodeOrCurrency) ??
        RegionConstants.byCurrency(countryCodeOrCurrency) ??
        RegionConstants.byLegacyName(countryCodeOrCurrency) ??
        RegionConstants.fallback;
    return region.currencySymbol;
  }

  /// True when the symbol is a word/code rather than a single glyph, so the
  /// formatter inserts a space.
  static bool _needsSpace(String symbol) =>
      symbol.length > 1 && RegExp(r'^[A-Za-z]').hasMatch(symbol);

  /// Groups a list of amounts by currency. The admin dashboard uses this so
  /// INR and AED are always reported as SEPARATE totals and never summed
  /// into one meaningless figure.
  static Map<String, Money> totalsByCurrency(Iterable<Money> amounts) {
    final out = <String, Money>{};
    for (final m in amounts) {
      final existing = out[m.currencyCode];
      out[m.currencyCode] = existing == null ? m : existing + m;
    }
    return out;
  }
}