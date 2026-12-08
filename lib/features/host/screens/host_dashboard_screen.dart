import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter_animate/flutter_animate.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../../core/services/currency_service.dart';
import '../../../core/theme/app_theme.dart';
import '../../events/models/booking_model.dart';
import '../../events/models/event_model.dart';
import 'package:theydi/core/router/app_routes.dart';

// Stream host's events
final _hostEventsProvider = StreamProvider.autoDispose<List<EventModel>>((ref) {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) return Stream.value([]);
  return FirebaseFirestore.instance
      .collection('events')
      .where('creatorUid', isEqualTo: uid)
      .orderBy('dateTime', descending: true)
      .snapshots()
      .map((s) => s.docs.map((d) => EventModel.fromFirestore(d)).toList());
});

// Stream bookings for host's events
final _hostBookingsProvider =
    StreamProvider.autoDispose<List<BookingModel>>((ref) {
  final uid = FirebaseAuth.instance.currentUser?.uid;
  if (uid == null) return Stream.value([]);
  return FirebaseFirestore.instance
      .collection('bookings')
      .where('hostUid', isEqualTo: uid)
      .orderBy('createdAt', descending: true)
      .snapshots()
      .map((s) => s.docs.map((d) => BookingModel.fromFirestore(d)).toList());
});

class HostDashboardScreen extends ConsumerStatefulWidget {
  const HostDashboardScreen({super.key});

  @override
  ConsumerState<HostDashboardScreen> createState() =>
      _HostDashboardScreenState();
}

class _HostDashboardScreenState extends ConsumerState<HostDashboardScreen> {
  void _showPayoutSettingsSheet() {
    showDialog(
      context: context,
      builder: (context) {
        return Dialog(
          backgroundColor: Colors.transparent,
          elevation: 0,
          child: Container(
            width: 420,
            padding: const EdgeInsets.all(24),
            decoration: BoxDecoration(
              color: TheyDiColors.card,
              borderRadius: BorderRadius.circular(24),
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Container(
                  width: 50,
                  height: 5,
                  decoration: BoxDecoration(
                    color: TheyDiColors.divider,
                    borderRadius: BorderRadius.circular(10),
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  children: [
                    Container(
                      width: 56,
                      height: 56,
                      decoration: BoxDecoration(
                        color: TheyDiColors.primary.withValues(alpha: .12),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Icon(
                        Icons.account_balance,
                        color: TheyDiColors.primary,
                      ),
                    ),
                    const SizedBox(width: 16),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'Payout Settings',
                            style: TheyDiTextStyles.headlineMedium,
                          ),
                          const SizedBox(height: 4),
                          Text(
                            'Manage how you get paid',
                            style: TheyDiTextStyles.bodySmall,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                ListTile(
                  leading: const Icon(Icons.edit_outlined),
                  title: const Text('Change Bank Details'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () {
                    Navigator.pop(context);
                    context.push(AppRoutes.personalDetails);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final eventsAsync = ref.watch(_hostEventsProvider);
    final bookingsAsync = ref.watch(_hostBookingsProvider);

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
              // App bar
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
                    Expanded(
                      child: Text(
                        'Host Dashboard',
                        style: TheyDiTextStyles.displayMedium,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    MediaQuery.of(context).size.width < 600
                        ? IconButton(
                            onPressed: _showPayoutSettingsSheet,
                            icon: const Icon(
                              Icons.account_balance,
                              color: TheyDiColors.primary,
                            ),
                          )
                        : InkWell(
                            onTap: _showPayoutSettingsSheet,
                            borderRadius: BorderRadius.circular(14),
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 14,
                                vertical: 10,
                              ),
                              decoration: BoxDecoration(
                                color: TheyDiColors.card,
                                borderRadius: BorderRadius.circular(14),
                                border: Border.all(
                                  color: TheyDiColors.primary
                                      .withValues(alpha: 0.25),
                                ),
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Container(
                                    padding: const EdgeInsets.all(8),
                                    decoration: BoxDecoration(
                                      color: TheyDiColors.primary
                                          .withValues(alpha: 0.12),
                                      borderRadius: BorderRadius.circular(10),
                                    ),
                                    child: const Icon(
                                      Icons.account_balance,
                                      size: 18,
                                      color: TheyDiColors.primary,
                                    ),
                                  ),
                                  const SizedBox(width: 10),
                                  Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        'Bank Setup',
                                        style: TheyDiTextStyles.labelMedium,
                                      ),
                                      Text(
                                        'Change Details',
                                        style:
                                            TheyDiTextStyles.bodySmall.copyWith(
                                          color: TheyDiColors.textMuted,
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(width: 8),
                                  const Icon(
                                    Icons.chevron_right,
                                    color: TheyDiColors.primary,
                                    size: 18,
                                  ),
                                ],
                              ),
                            ),
                          ),
                  ],
                ),
              ).animate().fade(duration: 300.ms),

              const SizedBox(height: 16),

              Expanded(
                child: eventsAsync.when(
                  loading: () => const Center(
                    child:
                        CircularProgressIndicator(color: TheyDiColors.primary),
                  ),
                  error: (e, _) => Center(
                    child: Text('Failed to load: $e',
                        style: TheyDiTextStyles.bodySmall),
                  ),
                  data: (events) {
                    return bookingsAsync.when(
                      loading: () => const Center(
                        child: CircularProgressIndicator(
                            color: TheyDiColors.primary),
                      ),
                      error: (e, _) => Center(
                        child: Text('Failed to load: $e',
                            style: TheyDiTextStyles.bodySmall),
                      ),
                      data: (bookings) {
                        if (events.isEmpty) {
                          return _buildEmptyState();
                        }

                        return _DashboardContent(
                          events: events,
                          bookings: bookings,
                        );
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildEmptyState() {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.analytics_outlined, size: 64, color: Colors.grey[700]),
          const SizedBox(height: 16),
          Text('No experiences created yet', style: TheyDiTextStyles.headlineMedium),
          const SizedBox(height: 8),
          Text(
            'Create your first experience to see analytics here',
            style: TheyDiTextStyles.bodySmall
                .copyWith(color: TheyDiColors.textSecondary),
          ),
        ],
      ),
    );
  }
}

class _DashboardContent extends StatelessWidget {
  final List<EventModel> events;
  final List<BookingModel> bookings;

  const _DashboardContent({
    required this.events,
    required this.bookings,
  });

  @override
  Widget build(BuildContext context) {
    // Calculate stats
    final totalEvents = events.length;
    final totalAttendees =
        events.fold(0, (sum, e) => sum + e.attendeeUids.length);
    final confirmedBookings = bookings.where((b) => b.isConfirmed).toList();

    // Earnings are grouped BY CURRENCY. A host with both INR and AED
    // events sees two figures, never one meaningless sum. A host who only
    // ever earned in rupees sees exactly what they saw before.
    final revenueByCurrency = CurrencyService.totalsByCurrency(
        confirmedBookings.map((b) => b.amountMoney));
    final feesByCurrency = CurrencyService.totalsByCurrency(
        confirmedBookings.map((b) => b.platformFeeMoney));
    final netByCurrency = CurrencyService.totalsByCurrency(
        confirmedBookings.map((b) => b.hostNetMoney));

    final currencies = netByCurrency.keys.toList()..sort();
    final primaryCurrency = currencies.isEmpty ? 'INR' : currencies.first;

    String fmt(Map<String, Money> m, String cur) {
      final v = m[cur];
      return v == null
          ? CurrencyService.formatAmount(0, cur)
          : CurrencyService.format(v);
    }

    // Upcoming vs past events
    final now = DateTime.now();
    final upcomingEvents =
        events.where((e) => e.dateTime.isAfter(now)).toList();
    final pastEvents = events.where((e) => e.dateTime.isBefore(now)).toList();

    // Average fill rate
    final totalCapacity = events.fold(0, (sum, e) => sum + e.maxAttendees);
    final fillRate =
        totalCapacity > 0 ? (totalAttendees / totalCapacity * 100) : 0.0;

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      children: [
        // Revenue card
        Container(
          width: double.infinity,
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            gradient: TheyDiColors.gradientPrimary,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Total earnings',
                  style:
                      TheyDiTextStyles.caption.copyWith(color: Colors.white70)),
              const SizedBox(height: 4),
              Text(
                fmt(netByCurrency, primaryCurrency),
                style: TheyDiTextStyles.displayLarge
                    .copyWith(color: Colors.white, fontSize: 36),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  _miniStat('Revenue', fmt(revenueByCurrency, primaryCurrency)),
                  const SizedBox(width: 20),
                  _miniStat('Platform cut (-10%)',
                      fmt(feesByCurrency, primaryCurrency)),
                ],
              ),
              // Second and subsequent currencies get their own line rather
              // than being folded into the figure above.
              for (final cur in currencies.skip(1)) ...[
                const SizedBox(height: 8),
                Text(
                  '${fmt(netByCurrency, cur)} net · '
                  '${fmt(revenueByCurrency, cur)} revenue',
                  style: TheyDiTextStyles.caption
                      .copyWith(color: Colors.white70),
                ),
              ],
            ],
          ),
        ).animate(delay: 100.ms).fade(duration: 400.ms),

        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            color: TheyDiColors.card,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(color: TheyDiColors.divider, width: 1),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                'Host Guidelines & Rules',
                style: TheyDiTextStyles.labelLarge
                    .copyWith(color: TheyDiColors.textPrimary),
              ),
              const SizedBox(height: 12),
              _RuleItem(
                  text:
                      'Payouts will be credited to your linked bank account within 48 hours after your experience completes successfully.'),
              const SizedBox(height: 8),
              _RuleItem(
                  text:
                      'Ensure your bank details are correct before experience completion. Incorrect details may lead to payment loss.'),
              const SizedBox(height: 8),
              _RuleItem(
                  text:
                      'Experiences can only be cancelled up to 48 hours prior to the scheduled start time.'),
              const SizedBox(height: 8),
              _RuleItem(
                  text:
                      'A 10% platform convenience fee is deducted from your base ticket revenue.'),
            ],
          ),
        ),
        const SizedBox(height: 24),

        // Stats grid
        Row(
          children: [
            Expanded(
              child: _StatCard(
                icon: Icons.event,
                label: 'Total experiences',
                value: totalEvents.toString(),
                iconColor: Colors.blue,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _StatCard(
                icon: Icons.people,
                label: 'Total attendees',
                value: totalAttendees.toString(),
                iconColor: Colors.green,
              ),
            ),
          ],
        ).animate(delay: 150.ms).fade(duration: 400.ms),

        const SizedBox(height: 12),

        Row(
          children: [
            Expanded(
              child: _StatCard(
                icon: Icons.confirmation_num,
                label: 'Bookings',
                value: confirmedBookings.length.toString(),
                iconColor: Colors.purple,
              ),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: _StatCard(
                icon: Icons.pie_chart_outline,
                label: 'Fill rate',
                value: '${fillRate.toStringAsFixed(0)}%',
                iconColor: Colors.amber,
              ),
            ),
          ],
        ).animate(delay: 200.ms).fade(duration: 400.ms),

        const SizedBox(height: 24),

        // Event performance
        Text('Experience performance', style: TheyDiTextStyles.labelLarge)
            .animate(delay: 250.ms)
            .fade(duration: 300.ms),
        const SizedBox(height: 4),
        Text(
          '${upcomingEvents.length} upcoming · ${pastEvents.length} completed',
          style: TheyDiTextStyles.caption
              .copyWith(color: TheyDiColors.textSecondary),
        ).animate(delay: 280.ms).fade(duration: 300.ms),
        const SizedBox(height: 12),

        ...List.generate(events.length, (index) {
          final event = events[index];
          final isPast = event.dateTime.isBefore(now);
          final eventBookings =
              confirmedBookings.where((b) => b.eventId == event.id).toList();
          // One event is always in one currency, so a plain sum is safe
          // here — but the label must use that event's own currency.
          final eventRevenue =
              eventBookings.fold(0.0, (sum, b) => sum + b.amount);
          final eventCurrency = event.currencyCode;

          return _EventPerformanceCard(
            event: event,
            isPast: isPast,
            bookingCount: eventBookings.length,
            revenue: eventRevenue,
            currencyCode: eventCurrency,
          )
              .animate(delay: Duration(milliseconds: 300 + 50 * index))
              .fade(duration: 300.ms)
              .slideY(begin: 0.1, end: 0);
        }),

        const SizedBox(height: 40),
      ],
    );
  }

  Widget _miniStat(String label, String value) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label,
            style: TheyDiTextStyles.caption
                .copyWith(color: Colors.white60, fontSize: 11)),
        Text(value,
            style: TheyDiTextStyles.labelMedium.copyWith(color: Colors.white)),
      ],
    );
  }
}

// ── Stat Card ──
class _StatCard extends StatelessWidget {
  final IconData icon;
  final String label;
  final String value;
  final Color iconColor;

  const _StatCard({
    required this.icon,
    required this.label,
    required this.value,
    required this.iconColor,
  });

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: TheyDiColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: TheyDiColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Container(
            width: 36,
            height: 36,
            decoration: BoxDecoration(
              color: iconColor.withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(icon, color: iconColor, size: 18),
          ),
          const SizedBox(height: 12),
          Text(value, style: TheyDiTextStyles.displayMedium),
          const SizedBox(height: 2),
          Text(label, style: TheyDiTextStyles.caption),
        ],
      ),
    );
  }
}

// ── Event Performance Card ──
class _EventPerformanceCard extends StatelessWidget {
  final EventModel event;
  final bool isPast;
  final int bookingCount;
  final double revenue;
  final String currencyCode;

  const _EventPerformanceCard({
    required this.event,
    required this.isPast,
    required this.bookingCount,
    required this.revenue,
    this.currencyCode = 'INR',
  });

  @override
  Widget build(BuildContext context) {
    final dateStr = DateFormat('MMM d, yyyy').format(event.dateTime);
    final fillPercent = event.maxAttendees > 0
        ? (event.attendeeUids.length / event.maxAttendees * 100)
        : 0.0;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: TheyDiColors.card,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: TheyDiColors.divider),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Title + status
          Row(
            children: [
              Expanded(
                child: Text(event.title,
                    style: TheyDiTextStyles.labelLarge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis),
              ),
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: isPast
                      ? Colors.grey.withValues(alpha: 0.15)
                      : Colors.green.withValues(alpha: 0.15),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  isPast ? 'Completed' : 'Upcoming',
                  style: TheyDiTextStyles.caption.copyWith(
                    color: isPast ? Colors.grey : Colors.green,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(dateStr, style: TheyDiTextStyles.caption),
          const SizedBox(height: 10),

          // Fill bar
          Row(
            children: [
              Expanded(
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(4),
                  child: LinearProgressIndicator(
                    value: fillPercent / 100,
                    backgroundColor: TheyDiColors.divider,
                    valueColor: AlwaysStoppedAnimation(
                      fillPercent > 80
                          ? Colors.green
                          : fillPercent > 50
                              ? Colors.amber
                              : TheyDiColors.primary,
                    ),
                    minHeight: 6,
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text(
                '${event.attendeeUids.length}/${event.maxAttendees}',
                style: TheyDiTextStyles.caption,
              ),
            ],
          ),
          const SizedBox(height: 8),

          // Stats row
          Row(
            children: [
              Icon(Icons.confirmation_num_outlined,
                  size: 13, color: TheyDiColors.textMuted),
              const SizedBox(width: 4),
              Text('$bookingCount bookings', style: TheyDiTextStyles.caption),
              const SizedBox(width: 16),
              if (revenue > 0) ...[
                Icon(Icons.currency_rupee,
                    size: 13, color: TheyDiColors.textMuted),
                const SizedBox(width: 2),
                Text(CurrencyService.formatAmount(revenue, currencyCode),
                    style:
                        TheyDiTextStyles.caption.copyWith(color: Colors.green)),
              ],
              if (event.isFree)
                Text('Free experience',
                    style: TheyDiTextStyles.caption
                        .copyWith(color: TheyDiColors.textMuted)),
            ],
          ),
        ],
      ),
    );
  }
}

class _RuleItem extends StatelessWidget {
  final String text;

  const _RuleItem({required this.text});

  @override
  Widget build(BuildContext context) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 4, right: 8),
          child: Icon(Icons.circle, size: 6, color: TheyDiColors.primary),
        ),
        Expanded(
          child: Text(
            text,
            style: TheyDiTextStyles.bodySmall
                .copyWith(color: TheyDiColors.textSecondary),
          ),
        ),
      ],
    );
  }
}