import 'package:cloud_firestore/cloud_firestore.dart';

import '../../../core/constants/region_constants.dart';
import '../../../core/services/currency_service.dart';

enum BookingStatus { pending, confirmed, cancelled, refunded }

class BookingModel {
  final String id;
  final String eventId;
  final String eventTitle;
  final String userId;
  final String userName;
  final String hostUid;
  final double amount;
  final double platformFee;
  final double totalAmount;
  final BookingStatus status;
  final String paymentMethod;
  final String? transactionId;
  final DateTime createdAt;
  final DateTime? confirmedAt;

  // ── Regional / financial fields ──────────────────────────────────────────
  //
  // Currency is a property of the TRANSACTION, not a display preference.
  // Once written it never changes — a refund two months later must go out
  // in the same currency it came in, whatever the user's account says by
  // then.
  final String countryCode;
  final String currencyCode;
  final int currencyExponent;
  final int amountMinor;
  final int platformFeeMinor;
  final int totalAmountMinor;
  final int taxAmountMinor;

  /// Which gateway processed this — 'razorpay' | 'stripe'. Needed so a
  /// refund is routed back through the provider that took the money.
  final String paymentGateway;

  /// 'created' | 'paid' | 'failed' | 'refunded' | 'partially_refunded'.
  final String paymentStatus;

  const BookingModel({
    required this.id,
    required this.eventId,
    required this.eventTitle,
    required this.userId,
    required this.userName,
    required this.hostUid,
    required this.amount,
    this.platformFee = 0,
    required this.totalAmount,
    this.status = BookingStatus.pending,
    this.paymentMethod = 'mock',
    this.transactionId,
    required this.createdAt,
    this.confirmedAt,
    this.countryCode = 'IN',
    this.currencyCode = 'INR',
    this.currencyExponent = 2,
    this.amountMinor = 0,
    this.platformFeeMinor = 0,
    this.totalAmountMinor = 0,
    this.taxAmountMinor = 0,
    this.paymentGateway = 'razorpay',
    this.paymentStatus = 'paid',
  });

  // ── Money getters — use these, not the raw doubles ───────────────────────

  RegionConfig get region =>
      RegionConstants.byCurrency(currencyCode) ??
      RegionConstants.byCode(countryCode) ??
      RegionConstants.fallback;

  Money get amountMoney => amountMinor > 0
      ? Money.fromMinor(amountMinor, currencyCode)
      : Money.fromMajor(amount, currencyCode);

  Money get platformFeeMoney => platformFeeMinor > 0
      ? Money.fromMinor(platformFeeMinor, currencyCode)
      : Money.fromMajor(platformFee, currencyCode);

  Money get totalAmountMoney => totalAmountMinor > 0
      ? Money.fromMinor(totalAmountMinor, currencyCode)
      : Money.fromMajor(totalAmount, currencyCode);

  Money get taxMoney => Money.fromMinor(taxAmountMinor, currencyCode);

  /// What the host actually receives: ticket price less our commission.
  Money get hostNetMoney => (amountMoney - platformFeeMoney).floorAtZero;

  String get amountLabel => CurrencyService.format(amountMoney);
  String get totalLabel => CurrencyService.format(totalAmountMoney);
  String get platformFeeLabel => CurrencyService.format(platformFeeMoney);

  factory BookingModel.fromFirestore(DocumentSnapshot doc) {
    final data = doc.data() as Map<String, dynamic>;

    // Helper function to parse DateTime from either Timestamp or String
    DateTime parseDateTime(dynamic dateValue) {
      if (dateValue == null) return DateTime.now();

      if (dateValue is Timestamp) {
        return dateValue.toDate();
      } else if (dateValue is String) {
        try {
          return DateTime.parse(dateValue);
        } catch (e) {
          return DateTime.now();
        }
      } else if (dateValue is DateTime) {
        return dateValue;
      }
      return DateTime.now();
    }

    // Helper function to parse nullable DateTime
    DateTime? parseNullableDateTime(dynamic dateValue) {
      if (dateValue == null) return null;

      if (dateValue is Timestamp) {
        return dateValue.toDate();
      } else if (dateValue is String) {
        try {
          return DateTime.parse(dateValue);
        } catch (e) {
          return null;
        }
      } else if (dateValue is DateTime) {
        return dateValue;
      }
      return null;
    }

    return BookingModel(
      id: doc.id,
      eventId: data['eventId'] ?? '',
      eventTitle: data['eventTitle'] ?? '',
      userId: data['userId'] ?? '',
      userName: data['userName'] ?? '',
      hostUid: data['hostUid'] ?? '',
      amount: (data['amount'] ?? 0).toDouble(),
      platformFee: (data['platformFee'] ?? 0).toDouble(),
      totalAmount: (data['totalAmount'] ?? 0).toDouble(),
      status: BookingStatus.values.firstWhere(
        (e) => e.name == (data['status'] ?? 'pending'),
        orElse: () => BookingStatus.pending,
      ),
      paymentMethod: data['paymentMethod'] ?? 'mock',
      transactionId: data['transactionId'],
      createdAt: parseDateTime(data['createdAt']),
      confirmedAt: parseNullableDateTime(data['confirmedAt']),

      // Legacy bookings carry no currency. Reading them as INR is correct,
      // not a guess: no AED booking could exist before this field did.
      countryCode: (data['countryCode'] as String?) ?? 'IN',
      currencyCode: (data['currencyCode'] as String?) ?? 'INR',
      currencyExponent: (data['currencyExponent'] as int?) ?? 2,
      amountMinor: (data['amountMinor'] as int?) ?? 0,
      platformFeeMinor: (data['platformFeeMinor'] as int?) ?? 0,
      totalAmountMinor: (data['totalAmountMinor'] as int?) ?? 0,
      taxAmountMinor: (data['taxAmountMinor'] as int?) ?? 0,
      paymentGateway: (data['paymentGateway'] as String?) ?? 'razorpay',
      paymentStatus: (data['paymentStatus'] as String?) ?? 'paid',
    );
  }

  Map<String, dynamic> toFirestoreMap() {
    return {
      'eventId': eventId,
      'eventTitle': eventTitle,
      'userId': userId,
      'userName': userName,
      'hostUid': hostUid,
      'amount': amount,
      'platformFee': platformFee,
      'totalAmount': totalAmount,
      'status': status.name,
      'paymentMethod': paymentMethod,
      'transactionId': transactionId,
      'createdAt': Timestamp.fromDate(createdAt),
      'confirmedAt':
          confirmedAt != null ? Timestamp.fromDate(confirmedAt!) : null,

      // Every financial record carries its own currency and country, so no
      // reader ever has to infer what a bare number means.
      'countryCode': countryCode,
      'currencyCode': currencyCode,
      'currencyExponent': currencyExponent,
      'amountMinor': amountMoney.minor,
      'platformFeeMinor': platformFeeMoney.minor,
      'totalAmountMinor': totalAmountMoney.minor,
      'taxAmountMinor': taxAmountMinor,
      'paymentGateway': paymentGateway,
      'paymentStatus': paymentStatus,
    };
  }

  /// ⚠️ DEPRECATED — client-side fee maths.
  ///
  /// The platform fee is calculated SERVER-SIDE by `getPricingQuote` /
  /// `createOrder` and is never trusted from the client. These two helpers
  /// remain only so existing call sites compile; they must not be used to
  /// decide what anyone is charged. They also assume INR and so are wrong
  /// for AED events by construction.
  @Deprecated('Use the server quote from getPricingQuote instead.')
  static double calculatePlatformFee(double eventPrice) {
    return (eventPrice * 0.10).roundToDouble();
  }

  @Deprecated('Use the server quote from getPricingQuote instead.')
  static double calculateTotal(double eventPrice) {
    return eventPrice + calculatePlatformFee(eventPrice);
  }

  /// Status display helpers
  String get statusLabel {
    switch (status) {
      case BookingStatus.pending:
        return 'Pending';
      case BookingStatus.confirmed:
        return 'Confirmed';
      case BookingStatus.cancelled:
        return 'Cancelled';
      case BookingStatus.refunded:
        return 'Refunded';
    }
  }

  bool get isConfirmed => status == BookingStatus.confirmed;
  bool get isPending => status == BookingStatus.pending;
}