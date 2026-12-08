import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cloud_functions/cloud_functions.dart';
import 'package:go_router/go_router.dart';

import '../../../core/constants/bank_constants.dart';
import '../../../core/constants/region_constants.dart';
import '../../../core/router/app_routes.dart';
import '../../../core/services/market_service.dart';
import '../../../core/services/region_service.dart';
import '../../../core/services/regional_validation_service.dart';
import '../../../core/theme/app_theme.dart';

import '../../../core/utils/app_error_utils.dart';

/// Payout setup, country-aware.
///
/// India hosts see: Account Number, Confirm, IFSC, Bank Name.
/// UAE hosts see:   IBAN, SWIFT/BIC (optional), Bank Name, TRN (optional).
///
/// An Indian IFSC field is never shown to a UAE host, and UPI is never
/// offered to one, because neither exists on UAE rails.
///
/// No theme, colour, spacing, radius, font or component style changes here
/// — the fields are built with the same `_buildField` helper as before, so
/// the screen looks identical. Only *which* fields appear changes.
class PersonalDetailsScreen extends StatefulWidget {
  /// When [returnOnSave] is true the screen pops with `true` instead of
  /// navigating to the profile page.  The create-event flow passes true so
  /// it can resume event creation after the host has set up their payout
  /// details.  The profile page passes false (or omits the argument) when
  /// the user opens this screen to update their details directly.
  final bool returnOnSave;

  const PersonalDetailsScreen({
    super.key,
    this.returnOnSave = false,
  });

  @override
  State<PersonalDetailsScreen> createState() => _PersonalDetailsScreenState();
}

class _PersonalDetailsScreenState extends State<PersonalDetailsScreen> {
  final _formKey = GlobalKey<FormState>();
  final _legalNameController = TextEditingController();
  final _emailController = TextEditingController();
  final _mobileController = TextEditingController();
  final _accountHolderController = TextEditingController();

  // India
  final _accountNumberController = TextEditingController();
  final _confirmAccountNumberController = TextEditingController();
  final _ifscController = TextEditingController();

  // UAE
  final _ibanController = TextEditingController();
  final _swiftController = TextEditingController();

  // Shared
  final _bankNameController = TextEditingController();
  final _taxIdController = TextEditingController();

  bool _isLoading = true;
  bool _isSaving = false;
  bool _isExistingSetup = false;
  String? _autoFilledBankName;

  /// The host's PAYOUT country. Deliberately a separate field from the
  /// account country: a host can move, and historical payouts must keep
  /// settling where they were earned.
  RegionConfig _payoutRegion = RegionConstants.fallback;

  bool get _isIndia => _payoutRegion.isIndia;

  /// The account's MARKET — the commercial configuration it runs under.
  /// Separate from [_payoutRegion]: an India-market host may nominate a UAE
  /// bank account, and that path is unchanged.
  RegionConfig _market = RegionConstants.fallback;

  /// Whether this account needs bank/payout details at all.
  ///
  /// A free-only market never moves money, so there is nothing to pay out
  /// and no reason to hold a host's account identifiers. The contact fields
  /// (name, email, verified mobile) stay — phone verification is still
  /// required before hosting.
  bool get _needsPayout => MarketService.needsPayoutDetails(_market);

  @override
  void initState() {
    super.initState();
    _loadProfile();
  }

  Future<void> _loadProfile() async {
    final user = FirebaseAuth.instance.currentUser;
    final uid = user?.uid;
    if (uid == null) {
      if (mounted) setState(() => _isLoading = false);
      return;
    }

    try {
      final doc =
          await FirebaseFirestore.instance.collection('users').doc(uid).get();
      final data = doc.data() ?? {};

      // Default the payout country to the account country, but let the host
      // change it below — the two are not the same thing.
      _payoutRegion = RegionService.hostPayoutRegionFromUserData(data);

      // The market decides whether the bank section is shown at all.
      _market = MarketService.marketFromUserData(data);

      _isExistingSetup = (data['payoutSetupCompleted'] as bool?) ?? false;
      _legalNameController.text =
          (data['name'] as String?)?.trim().isNotEmpty == true
              ? data['name'] as String
              : (data['displayName'] as String?) ?? user?.displayName ?? '';
      _emailController.text = (data['email'] as String?) ?? user?.email ?? '';
      try {
        final contactCallable =
            FirebaseFunctions.instanceFor(region: 'asia-south1')
                .httpsCallable('getMyContactDetails');
        final contactResult = await contactCallable.call();
        final contactData = contactResult.data as Map<dynamic, dynamic>;
        final stored =
            (contactData['mobile'] as String?) ?? user?.phoneNumber ?? '';
        // Stored numbers are E.164. Show the national part in the field and
        // the calling code as a prefix, so a UAE host is not asked to
        // retype +971 every time.
        final parsed = RegionalValidationService.parseE164(stored);
        _mobileController.text = parsed?.national ?? stored;
      } catch (e) {
        debugPrint('Error fetching contact details: $e');
        _mobileController.text = user?.phoneNumber ?? '';
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Failed to load profile: $e'),
          backgroundColor: TheyDiColors.error,
        ),
      );
    }

    if (mounted) setState(() => _isLoading = false);
  }

  @override
  void dispose() {
    _legalNameController.dispose();
    _emailController.dispose();
    _mobileController.dispose();
    _accountHolderController.dispose();
    _accountNumberController.dispose();
    _confirmAccountNumberController.dispose();
    _ifscController.dispose();
    _ibanController.dispose();
    _swiftController.dispose();
    _bankNameController.dispose();
    _taxIdController.dispose();
    super.dispose();
  }

  void _onPayoutCountryChanged(RegionConfig? region) {
    if (region == null || region.countryCode == _payoutRegion.countryCode) {
      return;
    }
    setState(() {
      _payoutRegion = region;
      // Bank identifiers are not portable between rails — an IFSC means
      // nothing in the UAE. Clear them rather than carry a stale value
      // into a different country's validator.
      _accountNumberController.clear();
      _confirmAccountNumberController.clear();
      _ifscController.clear();
      _ibanController.clear();
      _swiftController.clear();
      _bankNameController.clear();
      _taxIdController.clear();
      _autoFilledBankName = null;
    });
  }

  void _onIfscChanged(String value) {
    final normalized = value.toUpperCase();
    if (_ifscController.text != normalized) {
      _ifscController.value = _ifscController.value.copyWith(
        text: normalized,
        selection: TextSelection.collapsed(offset: normalized.length),
      );
    }

    final prefix = normalized.length >= 4 ? normalized.substring(0, 4) : '';
    final bankName = BankConstants.bankNamesByIfscPrefix[prefix];
    if (bankName == null) return;

    final currentBankName = _bankNameController.text.trim();
    if (currentBankName.isEmpty || currentBankName == _autoFilledBankName) {
      _bankNameController.text = bankName;
      _autoFilledBankName = bankName;
    }
  }

  /// A UAE IBAN embeds a 3-digit bank code at positions 4–6
  /// (AE | 2 check digits | 3-digit bank code | 16-digit account), so the
  /// bank name can be auto-filled the same way IFSC does in India.
  void _onIbanChanged(String value) {
    final normalized = value.replaceAll(RegExp(r'\s'), '').toUpperCase();
    if (_ibanController.text != normalized) {
      _ibanController.value = _ibanController.value.copyWith(
        text: normalized,
        selection: TextSelection.collapsed(offset: normalized.length),
      );
    }

    if (normalized.length < 7) return;
    final bankCode = normalized.substring(4, 7);
    final bankName = BankConstants.uaeBankNamesByIbanCode[bankCode];
    if (bankName == null) return;

    final currentBankName = _bankNameController.text.trim();
    if (currentBankName.isEmpty || currentBankName == _autoFilledBankName) {
      _bankNameController.text = bankName;
      _autoFilledBankName = bankName;
    }
  }

  Future<void> _save() async {
    if (!_formKey.currentState!.validate()) return;

    final uid = FirebaseAuth.instance.currentUser?.uid;
    if (uid == null) return;

    setState(() => _isSaving = true);
    try {
      await FirebaseFirestore.instance.collection('users').doc(uid).set({
        'name': _legalNameController.text.trim(),
        'email': _emailController.text.trim(),
        // Record the payout country on the profile so the backend can
        // route payouts without re-deriving it from a display name.
        // Omitted in a free-only market: there are no payouts, so writing a
        // payout country would record a routing decision that means nothing.
        if (_needsPayout) 'payoutCountryCode': _payoutRegion.countryCode,
      }, SetOptions(merge: true));

      final contactCallable =
          FirebaseFunctions.instanceFor(region: 'asia-south1')
              .httpsCallable('saveContactDetails');
      await contactCallable.call({
        // Always send strict E.164 — one stored format, whatever was typed.
        'mobile': RegionalValidationService.toE164(
          _mobileController.text.trim(),
          _payoutRegion,
        ),
        'countryCode': _payoutRegion.countryCode,
      });

      // Trigger Cloud Function to save payout details (bank).
      // This is the ONLY write path to users/{uid}/private/payoutDetails —
      // Firestore rules block direct client writes to that document, since
      // the sensitive fields must be encrypted server-side. The function
      // re-validates everything below against the same country rules.
      //
      // Skipped entirely in a free-only market. The function refuses such
      // calls anyway, so sending one would only produce an error the host
      // cannot act on — and it would transmit bank fields that are empty
      // because the form never showed them.
      if (_needsPayout) {
        final callable = FirebaseFunctions.instanceFor(region: 'asia-south1')
            .httpsCallable('savePayoutDetails');

        final payload = <String, dynamic>{
          'payoutMethod': 'bank',
          'countryCode': _payoutRegion.countryCode,
          'name': _accountHolderController.text.trim(),
          'bankName': _bankNameController.text.trim(),
        };

        if (_isIndia) {
          payload.addAll({
            'ifsc': _ifscController.text.trim().toUpperCase(),
            'accountNumber': _accountNumberController.text.trim(),
            'gstin': _taxIdController.text.trim().toUpperCase(),
          });
        } else {
          payload.addAll({
            'iban':
                _ibanController.text.replaceAll(RegExp(r'\s'), '').toUpperCase(),
            'swiftBic': _swiftController.text
                .replaceAll(RegExp(r'\s'), '')
                .toUpperCase(),
            'trn': _taxIdController.text.replaceAll(RegExp(r'\s'), ''),
          });
        }

        await callable.call(payload);
      }

      if (!mounted) return;

      final messenger = ScaffoldMessenger.of(context);

      // When opened from the create-event flow, return `true` so the caller
      // can resume event creation after payout setup is complete. When opened
      // directly from the profile page, keep the prior navigation flow.
      if (widget.returnOnSave) {
        if (context.canPop()) {
          context.pop(true);
        } else {
          context.go(AppRoutes.profile);
        }
      } else {
        context.go(AppRoutes.profile);
      }

      messenger.showSnackBar(
        SnackBar(
          // Saving bank details is NOT the same as being payout-ready. The
          // provider still has to verify the beneficiary before any money
          // can move, so the wording stops short of promising that.
          //
          // In a free-only market no bank details were sent at all, so
          // claiming they were saved would simply be untrue.
          content: Text(_needsPayout
              ? 'Bank details saved. Verification is pending.'
              : 'Contact details saved.'),
          backgroundColor: Colors.green,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _isSaving = false);
      AppErrorUtils.showErrorSnackBar(context, e);
    }
  }

  String? _required(String? value) {
    if (value == null || value.trim().isEmpty) return 'Required';
    return null;
  }

  String? _validateEmail(String? value) {
    final required = _required(value);
    if (required != null) return required;
    final email = value!.trim();
    final valid = RegExp(r'^[^@\s]+@[^@\s]+\.[^@\s]+$').hasMatch(email);
    return valid ? null : 'Enter a valid email';
  }

  String? _validateMobile(String? value) =>
      RegionalValidationService.validateMobile(value, _payoutRegion);

  String? _validateConfirmAccountNumber(String? value) {
    final required = _required(value);
    if (required != null) return required;
    if (value!.trim() != _accountNumberController.text.trim()) {
      return 'Account numbers do not match';
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          onPressed: () {
            Navigator.of(context).pop();
          },
        ),
        title: const Text('Personal Details'),
      ),
      body: _isLoading
          ? const Center(
              child: CircularProgressIndicator(color: TheyDiColors.primary),
            )
          : Form(
              key: _formKey,
              child: ListView(
                padding:
                    const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
                children: [
                  Text(
                    _needsPayout
                        ? (_isExistingSetup
                            ? 'Update Your Bank Details'
                            : 'Complete Payout Setup')
                        : 'Your Contact Details',
                    style: TheyDiTextStyles.displaySmall,
                  ),
                  // In a free-only market, say why there is no bank section
                  // rather than leaving the screen looking half-built.
                  if (!_needsPayout) ...[
                    const SizedBox(height: 12),
                    Text(
                      'TheyDi is free in ${_market.countryName} — all '
                      'gatherings are free to host and to join, so there are '
                      'no payouts and no bank details to add. Your verified '
                      'mobile number is still needed before you can host.',
                      style: TheyDiTextStyles.bodySmall
                          .copyWith(color: TheyDiColors.textSecondary),
                    ),
                  ],
                  const SizedBox(height: 28),
                  _buildSectionTitle('Personal Details'),
                  const SizedBox(height: 16),
                  _buildField(
                    label: 'Full Legal Name *',
                    controller: _legalNameController,
                    textInputAction: TextInputAction.next,
                    validator: _required,
                  ),
                  _buildField(
                    label: 'Email *',
                    controller: _emailController,
                    keyboardType: TextInputType.emailAddress,
                    textInputAction: TextInputAction.next,
                    validator: _validateEmail,
                  ),
                  // The payout country picker only matters when there are
                  // payouts. Hidden in a free-only market so the host is not
                  // asked to choose a banking rail that will never be used.
                  if (_needsPayout) _buildPayoutCountryField(),
                  _buildField(
                    label: 'Mobile Number *',
                    controller: _mobileController,
                    keyboardType: TextInputType.phone,
                    textInputAction: TextInputAction.next,
                    prefixText: '${_payoutRegion.callingCode} ',
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    validator: _validateMobile,
                  ),
                  // ── Bank details: only where money moves ──────────────
                  if (_needsPayout) ...[
                    const SizedBox(height: 12),
                    _buildSectionTitle('Bank Details'),
                    const SizedBox(height: 16),
                    _buildField(
                      label: 'Account Holder Name *',
                      controller: _accountHolderController,
                      textInputAction: TextInputAction.next,
                      validator: _required,
                    ),
                    // The two rails diverge from here.
                    ...(_isIndia
                        ? _buildIndiaBankFields()
                        : _buildUaeBankFields()),
                  ],
                  const SizedBox(height: 8),
                  const SizedBox(height: 20),
                  SizedBox(
                    width: double.infinity,
                    height: 56,
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(16),
                        gradient: TheyDiColors.gradientPrimary,
                      ),
                      child: ElevatedButton(
                        onPressed: _isSaving ? null : _save,
                        style: ElevatedButton.styleFrom(
                          backgroundColor: Colors.transparent,
                          disabledBackgroundColor: Colors.transparent,
                          shadowColor: Colors.transparent,
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(16),
                          ),
                        ),
                        child: _isSaving
                            ? const SizedBox(
                                height: 24,
                                width: 24,
                                child: CircularProgressIndicator(
                                  color: Colors.white,
                                  strokeWidth: 2.5,
                                ),
                              )
                            : Text(
                                _isExistingSetup
                                    ? 'Save & Update Details'
                                    : 'Save & Continue',
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 32),
                ],
              ),
            ),
    );
  }

  // ── Country-specific field groups ────────────────────────────────────────

  List<Widget> _buildIndiaBankFields() => [
        _buildField(
          label: 'Bank Account Number *',
          controller: _accountNumberController,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.next,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          validator: RegionalValidationService.validateIndianAccountNumber,
        ),
        _buildField(
          label: 'Confirm Account Number *',
          controller: _confirmAccountNumberController,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.next,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          validator: _validateConfirmAccountNumber,
        ),
        _buildField(
          label: 'IFSC Code *',
          controller: _ifscController,
          textCapitalization: TextCapitalization.characters,
          textInputAction: TextInputAction.next,
          onChanged: _onIfscChanged,
          validator: RegionalValidationService.validateIfsc,
        ),
        _buildField(
          label: 'Bank Name (auto-filled if possible, otherwise editable)',
          controller: _bankNameController,
          textInputAction: TextInputAction.next,
        ),
        _buildField(
          // Optional on purpose — not every Indian host is GST registered,
          // and the platform must not assume they are.
          label: 'GSTIN (optional — only if you are GST registered)',
          controller: _taxIdController,
          textCapitalization: TextCapitalization.characters,
          textInputAction: TextInputAction.done,
          validator: (v) => RegionalValidationService.validateGstin(v),
        ),
      ];

  List<Widget> _buildUaeBankFields() => [
        _buildField(
          label: 'IBAN *',
          controller: _ibanController,
          textCapitalization: TextCapitalization.characters,
          textInputAction: TextInputAction.next,
          onChanged: _onIbanChanged,
          validator: RegionalValidationService.validateUaeIban,
          helperText: 'Starts with AE, 23 characters',
        ),
        _buildField(
          label: 'SWIFT / BIC (optional)',
          controller: _swiftController,
          textCapitalization: TextCapitalization.characters,
          textInputAction: TextInputAction.next,
          validator: (v) => RegionalValidationService.validateSwiftBic(v),
        ),
        _buildField(
          label: 'Bank Name (auto-filled if possible, otherwise editable)',
          controller: _bankNameController,
          textInputAction: TextInputAction.next,
        ),
        _buildField(
          // Optional — not every UAE host crosses the VAT registration
          // threshold, so a TRN cannot be mandatory.
          label: 'TRN (optional — only if you are VAT registered)',
          controller: _taxIdController,
          keyboardType: TextInputType.number,
          textInputAction: TextInputAction.done,
          inputFormatters: [FilteringTextInputFormatter.digitsOnly],
          validator: (v) => RegionalValidationService.validateUaeTrn(v),
        ),
      ];

  /// Payout-country selector, built from the same `_buildField` padding and
  /// label style as every other field so it sits flush with them.
  Widget _buildPayoutCountryField() {
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Payout Country *',
            style: TheyDiTextStyles.labelLarge.copyWith(
              color: TheyDiColors.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          // Same DropdownButtonHideUnderline + DropdownButton pattern the
          // signup and Create Event screens already use, so it matches the
          // surrounding fields without introducing a new component style.
          Container(
            height: 56,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            decoration: BoxDecoration(
              color: TheyDiColors.cardLight,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: TheyDiColors.divider),
            ),
            child: DropdownButtonHideUnderline(
              child: DropdownButton<String>(
                isExpanded: true,
                isDense: true,
                value: _payoutRegion.countryCode,
                icon: const Icon(Icons.keyboard_arrow_down, size: 20),
                style: TheyDiTextStyles.bodyMedium,
                items: RegionConstants.all
                    .map((r) => DropdownMenuItem(
                          value: r.countryCode,
                          child: Text(
                            '${r.countryName} (${r.currencyCode})',
                            style: TheyDiTextStyles.bodyMedium,
                          ),
                        ))
                    .toList(),
                onChanged: (code) =>
                    _onPayoutCountryChanged(RegionConstants.byCode(code)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSectionTitle(String text) {
    return Text(text, style: TheyDiTextStyles.headlineSmall);
  }

  Widget _buildField({
    required String label,
    required TextEditingController controller,
    TextInputType? keyboardType,
    TextInputAction? textInputAction,
    TextCapitalization textCapitalization = TextCapitalization.none,
    List<TextInputFormatter>? inputFormatters,
    String? Function(String?)? validator,
    ValueChanged<String>? onChanged,
    String? prefixText,
    String? helperText,
  }) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            label,
            style: TheyDiTextStyles.labelLarge.copyWith(
              color: TheyDiColors.textSecondary,
              fontWeight: FontWeight.w600,
            ),
          ),
          const SizedBox(height: 6),
          TextFormField(
            controller: controller,
            keyboardType: keyboardType,
            textInputAction: textInputAction,
            textCapitalization: textCapitalization,
            inputFormatters: inputFormatters,
            validator: validator,
            onChanged: onChanged,
            style: TheyDiTextStyles.bodyMedium,
            decoration: InputDecoration(
              prefixText: prefixText,
              helperText: helperText,
            ),
          ),
        ],
      ),
    );
  }
}