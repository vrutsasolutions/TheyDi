// lib/core/services/regional_validation_service.dart
//
// Country-aware validators for phone numbers, postal codes and bank
// details. Every one of these returns `null` when valid and an error
// string when not, so they drop straight into a Flutter
// `TextFormField.validator` with no wrapper.
//
// These are CLIENT-SIDE conveniences. The same checks are repeated
// server-side in `functions/region_config.js` — a modified client must
// never be able to save an unvalidated IBAN.

import '../constants/region_constants.dart';

class RegionalValidationService {
  RegionalValidationService._();

  // ── Phone ────────────────────────────────────────────────────────────────

  /// Validates the NATIONAL part of a mobile number (no calling code).
  /// India: 10 digits starting 6–9. UAE: 9 digits starting 50/52/54/55/56/58.
  static String? validateMobile(String? value, RegionConfig region) {
    final raw = (value ?? '').trim();
    if (raw.isEmpty) return 'Required';

    var digits = raw.replaceAll(RegExp(r'\D'), '');

    // Tolerate a pasted number that still carries its calling code or a
    // leading zero, rather than rejecting something the user clearly meant.
    final cc = region.callingCode.replaceAll('+', '');
    if (digits.startsWith(cc) &&
        digits.length > region.nationalPhoneLengths.first) {
      digits = digits.substring(cc.length);
    }
    if (digits.startsWith('0') && digits.length > 1) {
      digits = digits.substring(1);
    }

    if (!region.nationalPhoneLengths.contains(digits.length)) {
      final expected = region.nationalPhoneLengths.join(' or ');
      return 'Enter a $expected-digit ${region.countryName} mobile number';
    }
    final prefixOk =
        region.mobilePrefixes.any((p) => digits.startsWith(p));
    if (!prefixOk) {
      return 'Enter a valid ${region.countryName} mobile number';
    }
    return null;
  }

  /// Normalises any accepted input into strict E.164: "+919876543210".
  /// This is the ONLY format written to Firestore or sent to an OTP
  /// provider, so a number is always stored one way regardless of how it
  /// was typed.
  static String toE164(String input, RegionConfig region) {
    var digits = input.replaceAll(RegExp(r'\D'), '');
    final cc = region.callingCode.replaceAll('+', '');
    if (digits.startsWith(cc) &&
        digits.length > region.nationalPhoneLengths.first) {
      digits = digits.substring(cc.length);
    }
    if (digits.startsWith('0') && digits.length > 1) {
      digits = digits.substring(1);
    }
    return '${region.callingCode}$digits';
  }

  /// Splits a stored E.164 number back into its region and national part,
  /// so an edit form can show "+971" in the prefix and "501234567" in the
  /// field. Returns null when the number does not match a supported region.
  static ({RegionConfig region, String national})? parseE164(String? e164) {
    if (e164 == null || e164.trim().isEmpty) return null;
    final v = e164.trim();
    for (final r in RegionConstants.all) {
      if (v.startsWith(r.callingCode)) {
        return (region: r, national: v.substring(r.callingCode.length));
      }
    }
    return null;
  }

  // ── Postal ───────────────────────────────────────────────────────────────

  /// India: exactly 6 digits, first digit 1–9. UAE: PO Box, optional,
  /// 1–8 digits when supplied.
  static String? validatePostal(String? value, RegionConfig region) {
    final raw = (value ?? '').trim();
    if (raw.isEmpty) {
      return region.postalRequired ? '${region.postalLabel} is required' : null;
    }
    if (region.isIndia) {
      return RegExp(r'^[1-9][0-9]{5}$').hasMatch(raw)
          ? null
          : 'Enter a valid 6-digit PIN code';
    }
    if (region.isUae) {
      return RegExp(r'^[0-9]{1,8}$').hasMatch(raw)
          ? null
          : 'Enter a valid PO Box number';
    }
    return null;
  }

  // ── India bank details ───────────────────────────────────────────────────

  /// IFSC: 4 letters, then '0', then 6 alphanumerics. e.g. HDFC0001234.
  static String? validateIfsc(String? value) {
    final raw = (value ?? '').trim().toUpperCase();
    if (raw.isEmpty) return 'Required';
    return RegExp(r'^[A-Z]{4}0[A-Z0-9]{6}$').hasMatch(raw)
        ? null
        : 'Enter a valid IFSC code (e.g. HDFC0001234)';
  }

  /// Indian account numbers run roughly 9–18 digits across banks.
  static String? validateIndianAccountNumber(String? value) {
    final raw = (value ?? '').trim();
    if (raw.isEmpty) return 'Required';
    if (!RegExp(r'^[0-9]{9,18}$').hasMatch(raw)) {
      return 'Enter a valid account number (9–18 digits)';
    }
    return null;
  }

  /// UPI VPA, e.g. name@okhdfcbank.
  static String? validateUpiId(String? value) {
    final raw = (value ?? '').trim();
    if (raw.isEmpty) return 'Required';
    return RegExp(r'^[a-zA-Z0-9._-]{2,256}@[a-zA-Z]{2,64}$').hasMatch(raw)
        ? null
        : 'Enter a valid UPI ID (e.g. name@bank)';
  }

  // ── UAE bank details ─────────────────────────────────────────────────────

  /// UAE IBAN: 'AE' + 2 check digits + 3-digit bank code + 16-digit account
  /// = 23 characters. Also runs the ISO 13616 mod-97 checksum, which catches
  /// transposed digits that a length check alone would pass.
  static String? validateUaeIban(String? value) {
    final raw = (value ?? '').replaceAll(RegExp(r'\s'), '').toUpperCase();
    if (raw.isEmpty) return 'Required';
    if (!raw.startsWith('AE')) return 'A UAE IBAN starts with AE';
    if (raw.length != 23) {
      return 'A UAE IBAN is 23 characters (you entered ${raw.length})';
    }
    if (!RegExp(r'^AE[0-9]{21}$').hasMatch(raw)) {
      return 'Enter a valid UAE IBAN';
    }
    return _ibanChecksumValid(raw) ? null : 'This IBAN failed its checksum';
  }

  /// ISO 13616 mod-97-10. Move the first four characters to the end, convert
  /// letters to numbers (A=10 … Z=35), and the remainder modulo 97 must be 1.
  /// Computed in chunks so the value never overflows an int.
  static bool _ibanChecksumValid(String iban) {
    final rearranged = iban.substring(4) + iban.substring(0, 4);
    final buffer = StringBuffer();
    for (final rune in rearranged.runes) {
      final ch = String.fromCharCode(rune);
      if (RegExp(r'[0-9]').hasMatch(ch)) {
        buffer.write(ch);
      } else if (RegExp(r'[A-Z]').hasMatch(ch)) {
        buffer.write(rune - 55); // 'A'(65) → 10
      } else {
        return false;
      }
    }
    final digits = buffer.toString();
    var remainder = 0;
    for (var i = 0; i < digits.length; i += 7) {
      final end = (i + 7 < digits.length) ? i + 7 : digits.length;
      final chunk = '$remainder${digits.substring(i, end)}';
      remainder = int.parse(chunk) % 97;
    }
    return remainder == 1;
  }

  /// SWIFT/BIC: 8 or 11 characters. Optional in the UI — several UAE banks
  /// settle domestically on IBAN alone — but validated when supplied.
  static String? validateSwiftBic(String? value, {bool required = false}) {
    final raw = (value ?? '').replaceAll(RegExp(r'\s'), '').toUpperCase();
    if (raw.isEmpty) return required ? 'Required' : null;
    return RegExp(r'^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$').hasMatch(raw)
        ? null
        : 'Enter a valid SWIFT/BIC code (8 or 11 characters)';
  }

  // ── Tax registration numbers ─────────────────────────────────────────────

  /// UAE TRN: 15 digits. Optional — only VAT-registered hosts have one, and
  /// the platform must not assume every UAE host is registered.
  static String? validateUaeTrn(String? value, {bool required = false}) {
    final raw = (value ?? '').replaceAll(RegExp(r'\s'), '');
    if (raw.isEmpty) return required ? 'Required' : null;
    return RegExp(r'^[0-9]{15}$').hasMatch(raw)
        ? null
        : 'A UAE TRN is 15 digits';
  }

  /// Indian GSTIN: 15 characters — 2-digit state code, 10-character PAN,
  /// entity digit, 'Z', then a check character. Optional, for the same
  /// reason: not every Indian host is GST registered.
  static String? validateGstin(String? value, {bool required = false}) {
    final raw = (value ?? '').replaceAll(RegExp(r'\s'), '').toUpperCase();
    if (raw.isEmpty) return required ? 'Required' : null;
    return RegExp(r'^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[1-9A-Z]{1}Z[0-9A-Z]{1}$')
            .hasMatch(raw)
        ? null
        : 'Enter a valid 15-character GSTIN';
  }

  // ── Dispatcher ───────────────────────────────────────────────────────────

  /// Validates whichever account-identifier field applies in [region]:
  /// IFSC in India, IBAN in the UAE.
  static String? validateAccountIdentifier(String? value, RegionConfig region) {
    switch (region.payoutFieldSet) {
      case PayoutFieldSet.indiaBank:
        return validateIfsc(value);
      case PayoutFieldSet.uaeBank:
        return validateUaeIban(value);
    }
  }
}