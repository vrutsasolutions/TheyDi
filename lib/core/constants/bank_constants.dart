class BankConstants {
  BankConstants._();

  /// India — first 4 characters of an IFSC identify the bank.
  static const Map<String, String> bankNamesByIfscPrefix = {
    'SBIN': 'State Bank of India',
    'HDFC': 'HDFC Bank',
    'ICIC': 'ICICI Bank',
    'UTIB': 'Axis Bank',
    'KKBK': 'Kotak Mahindra Bank',
    'PUNB': 'Punjab National Bank',
    'BARB': 'Bank of Baroda',
    'CNRB': 'Canara Bank',
    'IDIB': 'Indian Bank',
    'IOBA': 'Indian Overseas Bank',
    'YESB': 'Yes Bank',
    'INDB': 'IndusInd Bank',
    'FDRL': 'Federal Bank',
    'IDFB': 'IDFC First Bank',
    'AUBL': 'AU Small Finance Bank',
  };

  /// UAE — a UAE IBAN is AE + 2 check digits + a 3-digit CENTRAL BANK
  /// INSTITUTION CODE + a 16-digit account number, so characters 5–7
  /// (0-indexed 4–6) identify the bank.
  ///
  /// This map is a convenience for auto-filling the Bank Name field only.
  /// It is never used to validate an IBAN — that is the mod-97 checksum's
  /// job — and a host can always overwrite the suggestion, so a missing or
  /// out-of-date code here cannot block anyone from saving their details.
  ///
  /// Verify codes against the UAE Central Bank's current institution list
  /// before relying on this for anything beyond a field suggestion.
  static const Map<String, String> uaeBankNamesByIbanCode = {
    '030': 'Abu Dhabi Commercial Bank',
    '033': 'Abu Dhabi Islamic Bank',
    '026': 'First Abu Dhabi Bank',
    '020': 'Mashreq Bank',
    '023': 'Emirates NBD',
    '024': 'Dubai Islamic Bank',
    '044': 'Emirates Islamic Bank',
    '021': 'Commercial Bank of Dubai',
    '035': 'RAKBANK (National Bank of Ras Al Khaimah)',
    '037': 'Sharjah Islamic Bank',
    '031': 'Bank of Sharjah',
    '034': 'National Bank of Fujairah',
    '029': 'United Arab Bank',
    '038': 'Ajman Bank',
    '025': 'HSBC Bank Middle East',
    '022': 'Citibank N.A. UAE',
    '039': 'Standard Chartered Bank UAE',
    '058': 'Al Hilal Bank',
  };

  /// Convenience for a dropdown of common UAE banks, when a host would
  /// rather pick than type. Sorted for display.
  static List<String> get uaeBankNames =>
      uaeBankNamesByIbanCode.values.toSet().toList()..sort();
}