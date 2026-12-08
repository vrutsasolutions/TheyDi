import 'package:firebase_auth/firebase_auth.dart';
import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:flutter_dotenv/flutter_dotenv.dart';
import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:razorpay_web/razorpay_web.dart';

import '../../../core/constants/region_constants.dart';
import '../../../core/router/app_routes.dart';
import '../../../core/theme/app_theme.dart';
import '../../../core/services/currency_service.dart';
import '../../../core/services/market_service.dart';
import '../../../core/services/notification_service.dart';
import '../../../core/services/event_circle_service.dart';
import '../models/event_model.dart';

// ══════════════════════════════════════════════════════════════════════════
// PaymentScreen — the actual checkout screen for AppRoutes.payment.
//
// This class did not exist anywhere in the codebase: app_router.dart calls
// `PaymentScreen(event: ..., fromApproval: ...)` at two GoRoutes, but this
// file only contained a duplicate of PaymentSuccessScreen (see
// DuplicatePaymentSuccessScreen below, kept rather than deleted). That
// mismatch is what showed up as "The function 'PaymentScreen' isn't
// defined" in your Problems panel — a pre-existing gap, not something the
// earlier fixes touched.
//
// Flow modeled directly off event_detail_screen.dart's _joinEvent /
// _handleAction, which already distinguishes the two ways a user lands
// here:
//   • fromApproval == false → "Paid + First Come": straight to payment,
//     confirming adds the uid directly to attendeeUids.
//   • fromApproval == true  → "Paid + Host Approval": host already moved
//     the uid from pendingUids to approvedPendingPaymentUids; confirming
//     here moves it from approvedPendingPaymentUids to attendeeUids.
// Pricing (event price, platform fee, any waiver, total) comes from the
// server via the getPricingQuote callable; the app only displays it. On
// success this pushes to AppRoutes.paymentsuccess with the same
// eventTitle/amount/transactionId/dateTime/venue map app_router.dart's
// GoRoute already expects.
// ══════════════════════════════════════════════════════════════════════════

class PaymentScreen extends StatefulWidget {
  final EventModel event;
  final bool fromApproval;

  const PaymentScreen({
    super.key,
    required this.event,
    required this.fromApproval,
  });

  @override
  State<PaymentScreen> createState() => _PaymentScreenState();
}

class _PaymentScreenState extends State<PaymentScreen> {
  late final Razorpay _razorpay;
  bool _isProcessing = false;
  String? _error;

  // Pricing comes from the server (getPricingQuote) so the fee and any
  // waiver are decided in one place and can't be altered from the app.
  Map<String, dynamic>? _quote;
  bool _quoteLoading = true;
  String? _quoteError;

  // Event Credit
  double _creditBalance = 0;
  bool _applyCredit = false;

  /// The currency credits are held in. Credits earned on INR bookings are
  /// INR credits and cannot pay for an AED booking, or the reverse.
  String _creditCurrency = 'INR';

  // ── Currency ──────────────────────────────────────────────────────────
  //
  // The currency comes from the EVENT, never from the device or the user's
  // account country. An Indian user booking a Dubai event pays in AED.
  // The server quote is preferred because it is authoritative; the event
  // document is the fallback while the quote is still loading.
  RegionConfig get _region =>
      RegionConstants.byCurrency(_quote?['currencyCode'] as String?) ??
      widget.event.region;

  String get _cur => _region.currencyCode;

  /// Credits are only spendable against a booking in the same currency.
  bool get _creditsUsable => _creditBalance > 0 && _creditCurrency == _cur;

  double get _eventPrice =>
      (_quote?['eventPrice'] as num?)?.toDouble() ?? widget.event.price;
  double get _listedFee => (_quote?['listedFee'] as num?)?.toDouble() ?? 0;
  double get _platformFee => (_quote?['platformFee'] as num?)?.toDouble() ?? 0;
  double get _total => (_quote?['total'] as num?)?.toDouble() ?? 0;
  bool get _waived => _quote?['waived'] == true;
  int get _ratePercent => (_quote?['ratePercent'] as num?)?.toInt() ?? 10;

  @override
  void initState() {
    super.initState();
    _razorpay = Razorpay();
    _razorpay.on(Razorpay.EVENT_PAYMENT_SUCCESS, _handlePaymentSuccess);
    _razorpay.on(Razorpay.EVENT_PAYMENT_ERROR, _handlePaymentError);
    _razorpay.on(Razorpay.EVENT_EXTERNAL_WALLET, _handleExternalWallet);
    _loadQuote();
    _loadCreditBalance();
  }

  Future<void> _loadCreditBalance() async {
    try {
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid == null) return;
      final snap = await FirebaseFirestore.instance
          .collection('users')
          .doc(uid)
          .collection('referralStats')
          .doc('stats')
          .get();
      if (!mounted) return;
      final balance =
          (snap.data()?['creditBalance'] as num?)?.toDouble() ?? 0.0;
      // Ledgers written before credits were denominated hold INR, which is
      // correct — no AED credit could have been earned before that field
      // existed.
      final currency =
          (snap.data()?['creditCurrency'] as String?)?.toUpperCase() ?? 'INR';
      setState(() {
        _creditBalance = balance;
        _creditCurrency = currency;
      });
    } catch (_) {}
  }

  Future<void> _loadQuote() async {
    setState(() {
      _quoteLoading = true;
      _quoteError = null;
    });
    try {
      final result = await FirebaseFunctions.instanceFor(region: 'asia-south1')
          .httpsCallable('getPricingQuote')
          .call({'eventId': widget.event.id});
      if (!mounted) return;
      setState(() {
        _quote = Map<String, dynamic>.from(result.data as Map);
        _quoteLoading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _quoteError = 'Unable to load price details. Please try again.';
        _quoteLoading = false;
      });
    }
  }

  @override
  void dispose() {
    _razorpay.clear();
    super.dispose();
  }

  Future<void> _confirmAndPay() async {
    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null || _isProcessing || _quote == null) return;

    // ── Free-only market guard ──────────────────────────────────────────
    //
    // Events in a free-only market carry no price and no fee, so there is
    // nothing to charge. This screen should be unreachable for them — a
    // free event joins directly from the event detail screen — but if it is
    // reached by a deep link or a stale route it must say so plainly and
    // make no charge.
    //
    // The server refuses the same thing independently: quoteAttendeeFee
    // throws for any event in a free-only market, so no order can be
    // created even if this guard were bypassed.
    if (!MarketService.canCheckout(_region)) {
      setState(() {
        _error = MarketService.freeOnlyCheckoutMessage(_region);
        _isProcessing = false;
      });
      return;
    }

    // ── Gateway guard ───────────────────────────────────────────────────
    //
    // This screen drives the Razorpay SDK, which settles INR to Indian
    // bank accounts. It cannot charge AED.
    //
    // Reachable only for a market that is BOTH full and non-Razorpay, which
    // no configured market currently is — the UAE is free-only, so it is
    // caught by the guard above. Kept as the honest fallback for any market
    // added later: say so rather than open a checkout that will fail, and
    // never report a success that did not happen.
    if (_region.gateway != PaymentGateway.razorpay) {
      setState(() {
        _error = 'Paid bookings for ${_region.countryName} events are not '
            'enabled yet. No charge was made.';
        _isProcessing = false;
      });
      return;
    }

    setState(() {
      _isProcessing = true;
      _error = null;
    });

    // If credit is applied, route through createOrderWithCredit
    if (_applyCredit && _creditsUsable) {
      try {
        final result = await FirebaseFunctions.instanceFor(region: 'asia-south1')
            .httpsCallable('createOrderWithCredit')
            .call({'eventId': widget.event.id, 'applyCredit': true});
        final data = Map<String, dynamic>.from(result.data as Map);

        if (data['fullyPaidByCredit'] == true) {
          // Booking was created server-side; navigate to success
          if (mounted) {
            setState(() => _isProcessing = false);
            context.push(AppRoutes.paymentsuccess, extra: {
              'eventTitle': widget.event.title,
              'amount': 0.0,
              'transactionId': data['bookingId'] ?? '',
              'dateTime': widget.event.dateTime,
              'venue': widget.event.location,
            });
          }
          return;
        }

        // Partial credit — proceed with Razorpay for the remaining amount
        final keyId = dotenv.env['RAZORPAY_KEY_ID']?.trim();
        if (keyId == null || keyId.isEmpty || !mounted) {
          setState(() => _isProcessing = false);
          return;
        }
        _razorpay.open({
          'key': keyId,
          'amount': data['amount'],
          'currency': data['currency'] ?? _cur,
          'name': 'TheyDi',
          'description': widget.event.title,
          'order_id': data['orderId'],
          'prefill': {
            'name': FirebaseAuth.instance.currentUser?.displayName ?? '',
            'email': FirebaseAuth.instance.currentUser?.email ?? '',
          },
        }, context: context);
      } catch (e) {
        _showPaymentError('Unable to start payment: $e');
      }
      return;
    }

    try {
      final event = widget.event;
      final createOrder = FirebaseFunctions.instanceFor(region: 'asia-south1')
          .httpsCallable('createOrder');
      final result = await createOrder.call({
        'eventId': event.id,
        // The server recomputes the charge; this value is not trusted.
        // Both ignored by the server, which recomputes the charge and
        // the currency from the event document. Sent only so older
        // server builds still receive the shape they expect.
        'amount': (_total * _region.minorPerMajor).round(),
        'currency': _cur,
        'receipt': 'event_${event.id}_${uid.substring(0, 8)}',
        'notes': {
          'eventId': event.id,
          'eventTitle': event.title,
          'userId': uid,
          'hostUid': event.creatorUid,
          'platformFee': _platformFee.toString(),
          'totalAmount': _total.toString(),
          'fromApproval': widget.fromApproval.toString(),
        },
      });
      final order = Map<String, dynamic>.from(result.data as Map);
      final keyId = dotenv.env['RAZORPAY_KEY_ID']?.trim();
      if (keyId == null || keyId.isEmpty) {
        throw StateError('Razorpay key is not configured for this build.');
      }
      if (!mounted) return;

      _razorpay.open({
        'key': keyId,
        'amount': order['amount'],
        'currency': order['currency'] ?? _cur,
        'name': 'TheyDi',
        'description': event.title,
        'order_id': order['orderId'],
        'prefill': {
          'name': FirebaseAuth.instance.currentUser?.displayName ?? '',
          'email': FirebaseAuth.instance.currentUser?.email ?? '',
        },
      }, context: context);
    } catch (e) {
      _showPaymentError('Unable to start payment: $e');
    }
  }

  Future<void> _handlePaymentSuccess(PaymentSuccessResponse response) async {
    final event = widget.event;
    try {
      final verifyPayment =
          FirebaseFunctions.instanceFor(region: 'asia-south1')
              .httpsCallable('verifyPayment');
      await verifyPayment.call({
        'razorpay_payment_id': response.paymentId,
        'razorpay_order_id': response.orderId,
        'razorpay_signature': response.signature,
        'eventId': event.id,
        'eventTitle': event.title,
        'hostUid': event.creatorUid,
        'amount': _eventPrice,
        'platformFee': _platformFee,
        'totalAmount': _total,
        'paymentMethod': 'razorpay',
        'fromApproval': widget.fromApproval,
      });

      // Booking is confirmed at this point (verifyPayment adds the uid to
      // attendeeUids server-side). Notify the host about the new booking,
      // and if a circle already exists for this event, add this attendee
      // and let them know.
      final uid = FirebaseAuth.instance.currentUser?.uid;
      if (uid != null) {
        // Resolve the attendee's name from Firestore (covers users whose
        // Auth displayName differs from Firestore, or was never set).
        String userName =
            FirebaseAuth.instance.currentUser?.displayName ?? 'Someone';
        try {
          final userDoc = await FirebaseFirestore.instance
              .collection('users')
              .doc(uid)
              .get();
          if (userDoc.exists) {
            userName = userDoc.data()?['displayName'] ??
                userDoc.data()?['name'] ??
                userName;
          }
        } catch (_) {}

        // ── Notify the host that this attendee has paid ──
        await NotificationService.notifyHostNewAttendeeEmail(
          hostUid: event.creatorUid,
          attendeeName: userName,
          eventTitle: event.title,
          amount: _total.toStringAsFixed(0),
          eventId: event.id,
        );

        // ── Circle auto-join ──
        final existingCircle =
            await EventCircleService.getExistingEventCircle(event.id);
        if (existingCircle != null) {
          await FirebaseFirestore.instance
              .collection('circles')
              .doc(existingCircle.id)
              .update({
            'memberUids': FieldValue.arrayUnion([uid]),
            'memberNames': FieldValue.arrayUnion([userName]),
          });
          await NotificationService.send(
            toUid: uid,
            title: 'Join the circle 👥',
            body:
                'There\'s already a circle for "${event.title}" — jump in and say hi!',
            type: 'social',
            eventId: event.id,
          );
        }
      }

      if (mounted) {
        context.push(AppRoutes.paymentsuccess, extra: {
          'eventTitle': event.title,
          'amount': _total,
          'currencyCode': _cur,
          'transactionId': response.paymentId,
          'dateTime': event.dateTime,
          'venue': event.venue,
        });
      }
    } catch (e) {
      _showPaymentError('Payment was received but confirmation failed: $e');
    }
  }

  void _handlePaymentError(PaymentFailureResponse response) {
    _showPaymentError('Payment failed: ${response.message ?? 'Please try again.'}');
  }

  void _handleExternalWallet(ExternalWalletResponse response) {
    _showPaymentError('External wallet selected: ${response.walletName}');
  }

  void _showPaymentError(String message) {
    if (!mounted) return;
    setState(() {
      _error = message;
      _isProcessing = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    final event = widget.event;
    final dateStr =
        DateFormat('EEE, MMM d · h:mm a').format(event.dateTime);

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [TheyDiColors.cardLight, TheyDiColors.surface],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: SafeArea(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              // ── App bar ──
              Padding(
                padding: const EdgeInsets.fromLTRB(8, 8, 20, 0),
                child: Row(
                  children: [
                    IconButton(
                      icon: const Icon(Icons.arrow_back,
                          color: TheyDiColors.textPrimary),
                      onPressed: () => context.pop(),
                    ),
                    const SizedBox(width: 4),
                    Text('Confirm & Pay',
                        style: TheyDiTextStyles.displayMedium),
                  ],
                ),
              ).animate().fade(duration: 300.ms),

              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(24, 16, 24, 24),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      // ── Experience summary card ──
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(20),
                        decoration: BoxDecoration(
                          color: TheyDiColors.card,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: TheyDiColors.divider),
                          boxShadow: [
                            BoxShadow(
                              color: Colors.black.withValues(alpha: 0.05),
                              blurRadius: 16,
                              offset: const Offset(0, 6),
                            ),
                          ],
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(event.title,
                                style: TheyDiTextStyles.headlineMedium,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis),
                            const SizedBox(height: 14),
                            _detailRow(
                                Icons.calendar_today_outlined, dateStr),
                            const SizedBox(height: 10),
                            _detailRow(Icons.location_on_outlined,
                                '${event.venue}, ${event.city}'),
                          ],
                        ),
                      ).animate(delay: 100.ms).fade(duration: 300.ms).slideY(
                          begin: 0.08, end: 0),

                      const SizedBox(height: 20),

                      Text('Price details',
                              style: TheyDiTextStyles.labelLarge)
                          .animate(delay: 180.ms)
                          .fade(duration: 300.ms),
                      const SizedBox(height: 10),

                      // ── Price breakdown card ──
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(16),
                        decoration: BoxDecoration(
                          color: TheyDiColors.card,
                          borderRadius: BorderRadius.circular(16),
                          border: Border.all(color: TheyDiColors.divider),
                        ),
                        child: _quoteLoading
                            ? const Padding(
                                padding: EdgeInsets.symmetric(vertical: 24),
                                child: Center(
                                  child: CircularProgressIndicator(
                                      color: TheyDiColors.primary),
                                ),
                              )
                            : _quoteError != null
                                ? Column(
                                    children: [
                                      Text(_quoteError!,
                                          style: TheyDiTextStyles.caption
                                              .copyWith(
                                                  color: TheyDiColors.error)),
                                      const SizedBox(height: 8),
                                      TextButton(
                                        onPressed: _loadQuote,
                                        child: const Text('Retry'),
                                      ),
                                    ],
                                  )
                                : Column(
                                    children: [
                                      _priceRow('Experience price',
                                          CurrencyService.formatAmount(_eventPrice, _cur)),
                                      const SizedBox(height: 8),
                                      if (_waived) ...[
                                        _priceRow(
                                          'Platform fee ($_ratePercent% incl. GST)',
                                          CurrencyService.formatAmount(_listedFee, _cur),
                                          struck: true,
                                        ),
                                        const SizedBox(height: 8),
                                        _priceRow(
                                          'Platform fee (0%)',
                                          CurrencyService.formatAmount(0, _cur),
                                          valueColor: Colors.green,
                                        ),
                                      ] else
                                        _priceRow(
                                          'Platform fee ($_ratePercent% incl. GST)',
                                          CurrencyService.formatAmount(_platformFee, _cur),
                                        ),
                                      const SizedBox(height: 12),
                                      Container(
                                          height: 1,
                                          color: TheyDiColors.divider),
                                      const SizedBox(height: 12),
                                      // ── Event Credit row ──
                                      if (_creditsUsable) ...[
                                        Container(
                                          padding: const EdgeInsets.all(12),
                                          decoration: BoxDecoration(
                                            color: TheyDiColors.primary
                                                .withValues(alpha: 0.06),
                                            borderRadius:
                                                BorderRadius.circular(10),
                                            border: Border.all(
                                                color: TheyDiColors.primary
                                                    .withValues(alpha: 0.2)),
                                          ),
                                          child: Row(children: [
                                            const Icon(
                                                Icons.wallet_rounded,
                                                size: 16,
                                                color:
                                                    TheyDiColors.primary),
                                            const SizedBox(width: 8),
                                            Expanded(
                                              child: Column(
                                                crossAxisAlignment:
                                                    CrossAxisAlignment.start,
                                                children: [
                                                  Text(
                                                      'Event Credit Available',
                                                      style: TheyDiTextStyles
                                                          .caption
                                                          .copyWith(
                                                              fontWeight:
                                                                  FontWeight
                                                                      .w700)),
                                                  Text(
                                                      '${CurrencyService.formatAmount(_creditBalance, _cur, showDecimals: true)} available',
                                                      style: TheyDiTextStyles
                                                          .caption
                                                          .copyWith(
                                                              color: TheyDiColors
                                                                  .textSecondary)),
                                                ],
                                              ),
                                            ),
                                            Switch(
                                              value: _applyCredit,
                                              onChanged: (v) =>
                                                  setState(() =>
                                                      _applyCredit = v),
                                              activeColor:
                                                  TheyDiColors.primary,
                                            ),
                                          ]),
                                        ),
                                        if (_applyCredit) ...[
                                          const SizedBox(height: 8),
                                          _priceRow(
                                              'Event Credit',
                                              '-${CurrencyService.formatAmount(_creditBalance.clamp(0, _total), _cur, showDecimals: true)}',
                                              valueColor: Colors.green),
                                        ],
                                        const SizedBox(height: 12),
                                      ],
                                      Row(
                                        mainAxisAlignment:
                                            MainAxisAlignment.spaceBetween,
                                        children: [
                                          Text('Total',
                                              style:
                                                  TheyDiTextStyles.labelLarge),
                                          Text(
                                              _applyCredit && _creditsUsable
                                                  ? CurrencyService.formatAmount(_total - _creditBalance.clamp(0, _total), _cur)
                                                  : CurrencyService.formatAmount(_total, _cur),
                                              style: TheyDiTextStyles
                                                  .displayMedium
                                                  .copyWith(
                                                      color: TheyDiColors
                                                          .primary)),
                                        ],
                                      ),
                                      if (_waived) ...[
                                        const SizedBox(height: 10),
                                        Align(
                                          alignment: Alignment.centerLeft,
                                          child: Text(
                                            '0% platform fee applied',
                                            style: TheyDiTextStyles.caption
                                                .copyWith(
                                                    color: Colors.green),
                                          ),
                                        ),
                                      ],
                                    ],
                                  ),
                      ).animate(delay: 240.ms).fade(duration: 300.ms),

                      if (_error != null) ...[
                        const SizedBox(height: 16),
                        Text(_error!,
                            style: TheyDiTextStyles.caption
                                .copyWith(color: TheyDiColors.error)),
                      ],

                      const SizedBox(height: 32),

                      // ── Pay button ──
                      SizedBox(
                        width: double.infinity,
                        height: 56,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(16),
                            gradient: _isProcessing
                                ? null
                                : TheyDiColors.gradientPrimary,
                            color: _isProcessing
                                ? Colors.grey[800]
                                : null,
                            boxShadow: _isProcessing
                                ? null
                                : [
                                    BoxShadow(
                                      color: TheyDiColors.primary
                                          .withValues(alpha: 0.35),
                                      blurRadius: 16,
                                      offset: const Offset(0, 6),
                                    ),
                                  ],
                          ),
                          child: ElevatedButton(
                            onPressed: (_isProcessing || _quote == null)
                                ? null
                                : _confirmAndPay,
                            style: ElevatedButton.styleFrom(
                              backgroundColor: Colors.transparent,
                              shadowColor: Colors.transparent,
                              shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(16)),
                            ),
                            child: _isProcessing
                                ? const SizedBox(
                                    height: 24,
                                    width: 24,
                                    child: CircularProgressIndicator(
                                        color: Colors.white,
                                        strokeWidth: 2.5),
                                  )
                                : Text(
                                    _quote == null
                                        ? 'Pay'
                                        : _applyCredit && _creditsUsable && _creditBalance >= _total
                                            ? 'Pay with Credit (Free)'
                                            : _applyCredit && _creditsUsable
                                                ? 'Pay ${CurrencyService.formatAmount(_total - _creditBalance, _cur)}'
                                                : 'Pay ${CurrencyService.formatAmount(_total, _cur)}',
                                    style: TheyDiTextStyles.labelLarge
                                        .copyWith(
                                            color: Colors.white,
                                            fontSize: 16)),
                          ),
                        ),
                      ).animate(delay: 300.ms).fade(duration: 300.ms),

                      // ── Cancellation & Refund Policy link ──
                      const SizedBox(height: 20),
                      Center(
                        child: GestureDetector(
                          onTap: () => _showCancellationPolicy(context),
                          child: Text(
                            'Terms of Cancellation & Refund Policy',
                            style: TheyDiTextStyles.caption.copyWith(
                              color: TheyDiColors.primary,
                              decoration: TextDecoration.underline,
                              decorationColor: TheyDiColors.primary,
                            ),
                          ),
                        ),
                      ).animate(delay: 360.ms).fade(duration: 300.ms),
                      const SizedBox(height: 16),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showCancellationPolicy(BuildContext context) {
    showModalBottomSheet(
      context: context,
      isScrollControlled: true,
      backgroundColor: TheyDiColors.card,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      builder: (context) {
        return DraggableScrollableSheet(
          initialChildSize: 0.7,
          minChildSize: 0.4,
          maxChildSize: 0.92,
          expand: false,
          builder: (context, scrollController) {
            return Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Drag handle
                  Center(
                    child: Container(
                      width: 40,
                      height: 4,
                      margin: const EdgeInsets.only(bottom: 16),
                      decoration: BoxDecoration(
                        color: TheyDiColors.divider,
                        borderRadius: BorderRadius.circular(2),
                      ),
                    ),
                  ),
                  Text(
                    'Cancellation & Refund Policy',
                    style: TheyDiTextStyles.headlineMedium,
                  ),
                  const SizedBox(height: 16),
                  Expanded(
                    child: ListView(
                      controller: scrollController,
                      children: const [
                        _PolicyItem(
                          number: 1,
                          text:
                              'Attendee Cancellation: Attendees may cancel their confirmed booking through the app, subject to the applicable cancellation terms.',
                        ),
                        _PolicyItem(
                          number: 2,
                          text:
                              'Refund for Paid Bookings: As per the current policy, eligible paid bookings receive a 90% refund, with 10% deducted as a cancellation fee.',
                        ),
                        _PolicyItem(
                          number: 3,
                          text:
                              'Refund Processing Time: Refunds are expected to take approximately 5–7 business days. Actual processing time may vary depending on the payment provider and payment method.',
                        ),
                        _PolicyItem(
                          number: 4,
                          text:
                              'Free Experiences: Free bookings do not qualify for monetary refunds. Cancellation will follow the app\'s booking cancellation process.',
                        ),
                        _PolicyItem(
                          number: 5,
                          text:
                              'Host Cancels an Experience: If the host cancels an eligible paid Experience, the attendee should receive a full refund of the amount paid, subject to successful payment-provider processing.',
                        ),
                        _PolicyItem(
                          number: 6,
                          text:
                              'Refund Status: Users can check their booking or payment history in the app for the latest available refund status.',
                        ),
                        _PolicyItem(
                          number: 7,
                          text:
                              'Refund Failures or Delays: If a refund fails or is delayed, the user should contact TheyDi support with their booking and payment details.',
                        ),
                        _PolicyItem(
                          number: 8,
                          text:
                              'Review Before Payment: Users should read these terms before completing payment.',
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            );
          },
        );
      },
    );
  }

  Widget _detailRow(IconData icon, String text) {
    return Row(
      children: [
        Icon(icon, size: 16, color: TheyDiColors.textMuted),
        const SizedBox(width: 10),
        Expanded(
          child: Text(text,
              style: TheyDiTextStyles.caption,
              maxLines: 1,
              overflow: TextOverflow.ellipsis),
        ),
      ],
    );
  }

  Widget _priceRow(String label, String value,
      {bool struck = false, Color? valueColor}) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        Text(label,
            style: TheyDiTextStyles.bodySmall.copyWith(
              color: TheyDiColors.textSecondary,
              decoration: struck ? TextDecoration.lineThrough : null,
            )),
        Text(value,
            style: TheyDiTextStyles.bodySmall.copyWith(
              color: valueColor,
              decoration: struck ? TextDecoration.lineThrough : null,
            )),
      ],
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════
// DuplicatePaymentSuccessScreen — the content that was previously living
// in this file under the name `PaymentSuccessScreen`, colliding with the
// canonical copy in payment_success_screen.dart. Renamed rather than
// deleted, per request. It is currently unreferenced by any route or
// import — the canonical PaymentSuccessScreen (with the same UI-polish
// pass applied) is the one wired up at AppRoutes.paymentsuccess.
// ══════════════════════════════════════════════════════════════════════════
class DuplicatePaymentSuccessScreen extends StatelessWidget {
  final String eventTitle;
  final double amount;

  /// Currency actually charged. Defaults to INR so existing call sites
  /// keep compiling and behave exactly as before.
  final String currencyCode;
  final String transactionId;
  final DateTime dateTime;
  final String venue;

  const DuplicatePaymentSuccessScreen({
    super.key,
    required this.eventTitle,
    required this.amount,
    this.currencyCode = 'INR',
    required this.transactionId,
    required this.dateTime,
    required this.venue,
  });

  @override
  Widget build(BuildContext context) {
    final dateStr = DateFormat('EEE, MMM d · h:mm a').format(dateTime);

    return Scaffold(
      body: Container(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            colors: [TheyDiColors.cardLight, TheyDiColors.surface],
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
          ),
        ),
        child: SafeArea(
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Column(
              children: [
                const Spacer(flex: 2),
                Container(
                  width: 96,
                  height: 96,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: Colors.green.withValues(alpha: 0.15),
                    border: Border.all(
                      color: Colors.green.withValues(alpha: 0.4),
                      width: 2,
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.green.withValues(alpha: 0.25),
                        blurRadius: 24,
                        offset: const Offset(0, 8),
                      ),
                    ],
                  ),
                  child: const Icon(
                    Icons.check_rounded,
                    color: Colors.green,
                    size: 48,
                  ),
                )
                    .animate()
                    .scale(
                      begin: const Offset(0.3, 0.3),
                      end: const Offset(1, 1),
                      duration: 500.ms,
                      curve: Curves.elasticOut,
                    )
                    .fade(duration: 300.ms),
                const SizedBox(height: 24),
                Text('Booking confirmed!',
                        style: TheyDiTextStyles.displayMedium)
                    .animate(delay: 200.ms)
                    .fade(duration: 400.ms),
                const SizedBox(height: 8),
                Text(
                  'You\'re all set for this experience',
                  style: TheyDiTextStyles.bodySmall
                      .copyWith(color: TheyDiColors.textSecondary),
                ).animate(delay: 300.ms).fade(duration: 300.ms),
                const SizedBox(height: 32),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(20),
                  decoration: BoxDecoration(
                    color: TheyDiColors.card,
                    borderRadius: BorderRadius.circular(16),
                    border: Border.all(color: TheyDiColors.divider),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.05),
                        blurRadius: 16,
                        offset: const Offset(0, 6),
                      ),
                    ],
                  ),
                  child: Column(
                    children: [
                      Text(
                        eventTitle,
                        style: TheyDiTextStyles.headlineMedium,
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      const SizedBox(height: 16),
                      _detailRow(Icons.calendar_today_outlined, dateStr),
                      const SizedBox(height: 10),
                      _detailRow(Icons.location_on_outlined, venue),
                      const SizedBox(height: 10),
                      _detailRow(Icons.receipt_outlined, transactionId),
                      const SizedBox(height: 16),
                      Container(height: 1, color: TheyDiColors.divider),
                      const SizedBox(height: 16),
                      Row(
                        mainAxisAlignment: MainAxisAlignment.spaceBetween,
                        children: [
                          Text('Amount paid',
                              style: TheyDiTextStyles.bodySmall
                                  .copyWith(color: TheyDiColors.textSecondary)),
                          Text(
                            CurrencyService.formatAmount(amount, currencyCode),
                            style: TheyDiTextStyles.displayMedium.copyWith(
                              color: Colors.green,
                            ),
                          ),
                        ],
                      ),
                    ],
                  ),
                )
                    .animate(delay: 400.ms)
                    .fade(duration: 400.ms)
                    .slideY(begin: 0.15, end: 0),
                const Spacer(flex: 3),
                SizedBox(
                  width: double.infinity,
                  height: 56,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(16),
                      gradient: TheyDiColors.gradientPrimary,
                      boxShadow: [
                        BoxShadow(
                          color: TheyDiColors.primary.withValues(alpha: 0.35),
                          blurRadius: 16,
                          offset: const Offset(0, 6),
                        ),
                      ],
                    ),
                    child: ElevatedButton(
                      onPressed: () => context.go(AppRoutes.myEvents),
                      style: ElevatedButton.styleFrom(
                        backgroundColor: Colors.transparent,
                        shadowColor: Colors.transparent,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      child: Text(
                        'View My Experiences',
                        style: TheyDiTextStyles.labelLarge
                            .copyWith(color: Colors.white, fontSize: 16),
                      ),
                    ),
                  ),
                ).animate(delay: 550.ms).fade(duration: 300.ms),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  height: 48,
                  child: OutlinedButton(
                    onPressed: () => context.go(AppRoutes.home),
                    style: OutlinedButton.styleFrom(
                      side: BorderSide(color: TheyDiColors.divider),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                      ),
                    ),
                    child: Text(
                      'Back to Home',
                      style: TheyDiTextStyles.labelMedium
                          .copyWith(color: TheyDiColors.textSecondary),
                    ),
                  ),
                ).animate(delay: 600.ms).fade(duration: 300.ms),
                const SizedBox(height: 32),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _detailRow(IconData icon, String text) {
    return Row(
      children: [
        Icon(icon, size: 16, color: TheyDiColors.textMuted),
        const SizedBox(width: 10),
        Expanded(
          child: Text(
            text,
            style: TheyDiTextStyles.caption,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
      ],
    );
  }
}

// ══════════════════════════════════════════════════════════════════════════
// _PolicyItem — a single numbered policy point used in the Cancellation &
// Refund Policy bottom sheet.
// ══════════════════════════════════════════════════════════════════════════
class _PolicyItem extends StatelessWidget {
  final int number;
  final String text;

  const _PolicyItem({required this.number, required this.text});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 26,
            height: 26,
            margin: const EdgeInsets.only(right: 12, top: 1),
            decoration: BoxDecoration(
              color: TheyDiColors.primary.withValues(alpha: 0.12),
              borderRadius: BorderRadius.circular(8),
            ),
            alignment: Alignment.center,
            child: Text(
              '$number',
              style: TheyDiTextStyles.caption.copyWith(
                color: TheyDiColors.primary,
                fontWeight: FontWeight.w700,
              ),
            ),
          ),
          Expanded(
            child: Text(
              text,
              style: TheyDiTextStyles.bodySmall.copyWith(
                color: TheyDiColors.textSecondary,
                height: 1.5,
              ),
            ),
          ),
        ],
      ),
    );
  }
}