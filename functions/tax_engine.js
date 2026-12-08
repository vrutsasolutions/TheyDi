// functions/tax_engine.js
//
// Configurable tax engine for India and the UAE.
//
// ⚠️  THIS FILE DELIBERATELY CONTAINS NO TAX RATES.
//
// Rates, effective dates and registration rules live in Firestore at
// `config/tax/{countryCode}`, written by a human who has taken accounting
// advice. If that document is missing, the engine returns a ZERO-tax
// snapshot flagged `requiresReview: true` rather than guessing. Charging a
// made-up percentage to a real customer is worse than charging nothing and
// flagging it.
//
// Place of supply, reverse charge, host registration status and exemptions
// all change the answer, and none of them can be decided in code without a
// policy decision. Those decision points are marked TODO(accountant).

const { getFirestore } = require("firebase-admin/firestore");
const { Money } = require("./money");

const db = getFirestore();

// Config documents change rarely; cache them for the lifetime of the
// instance so a checkout does not pay for a Firestore read every time.
const _cache = new Map();
const CACHE_TTL_MS = 5 * 60 * 1000;

/**
 * Expected shape of config/tax/{countryCode}:
 *
 * {
 *   enabled: true,
 *   jurisdiction: "AE",
 *   taxType: "VAT",
 *   rules: [
 *     {
 *       appliesTo: "platformFee",      // "platformFee" | "ticket"
 *       ratePercent: 5,
 *       effectiveFrom: <Timestamp>,
 *       effectiveTo: null,
 *       // Only charge when the PLATFORM is registered in this jurisdiction.
 *       platformRegistered: true,
 *       // When true, tax moves to the host instead of the platform.
 *       reverseChargeWhenHostRegistered: false,
 *       notes: "UAE VAT on platform commission"
 *     }
 *   ]
 * }
 */
async function loadTaxConfig(countryCode) {
  const key = String(countryCode).toUpperCase();
  const cached = _cache.get(key);
  if (cached && Date.now() - cached.at < CACHE_TTL_MS) return cached.value;

  let value = null;
  try {
    const snap = await db.collection("config").doc("tax")
      .collection("countries").doc(key).get();
    value = snap.exists ? snap.data() : null;
  } catch (e) {
    value = null;
  }
  _cache.set(key, { at: Date.now(), value });
  return value;
}

/** Picks the rule in force on [when] for a given base. */
function activeRule(config, appliesTo, when) {
  if (!config || config.enabled !== true || !Array.isArray(config.rules)) {
    return null;
  }
  const at = when instanceof Date ? when : new Date();
  return (
    config.rules.find((r) => {
      if (r.appliesTo !== appliesTo) return false;
      const from = r.effectiveFrom?.toDate ? r.effectiveFrom.toDate() : null;
      const to = r.effectiveTo?.toDate ? r.effectiveTo.toDate() : null;
      if (from && at < from) return false;
      if (to && at >= to) return false;
      return true;
    }) || null
  );
}

/**
 * Computes tax on one base amount and returns a SNAPSHOT.
 *
 * The snapshot is stored verbatim on the transaction, so a receipt
 * reprinted in two years shows the rate that actually applied then — not
 * whatever the config says by that point.
 *
 * @param {Money}  base            The taxable base.
 * @param {string} countryCode     Jurisdiction, 'IN' | 'AE'.
 * @param {string} appliesTo       'platformFee' | 'ticket'.
 * @param {object} context         { hostRegistered, hostTaxId, placeOfSupply }
 * @returns {Promise<{tax: Money, snapshot: object}>}
 */
async function computeTax(base, countryCode, appliesTo, context = {}) {
  const now = new Date();
  const config = await loadTaxConfig(countryCode);
  const rule = activeRule(config, appliesTo, now);

  // No configured rule → charge nothing and flag it. Never invent a rate.
  if (!rule) {
    return {
      tax: Money.zero(base.currencyCode),
      snapshot: {
        jurisdiction: String(countryCode).toUpperCase(),
        taxType: config?.taxType || null,
        ratePercent: 0,
        taxableBaseMinor: base.minor,
        taxAmountMinor: 0,
        currencyCode: base.currencyCode,
        appliesTo,
        effectiveDate: now.toISOString(),
        registrationStatus: context.hostRegistered ? "registered" : "unregistered",
        hostTaxId: context.hostTaxId || null,
        exemptionReason: "no_active_tax_rule_configured",
        requiresReview: true, // surfaces in the admin "Tax status" filter
        computedAt: now.toISOString(),
      },
    };
  }

  // TODO(accountant): reverse charge. When the host is registered in the
  // same jurisdiction, liability may shift to them. Decide per jurisdiction
  // and per supply type before enabling this branch.
  const reverseCharge =
    rule.reverseChargeWhenHostRegistered === true && context.hostRegistered === true;

  if (reverseCharge) {
    return {
      tax: Money.zero(base.currencyCode),
      snapshot: {
        jurisdiction: String(countryCode).toUpperCase(),
        taxType: config.taxType,
        ratePercent: 0,
        taxableBaseMinor: base.minor,
        taxAmountMinor: 0,
        currencyCode: base.currencyCode,
        appliesTo,
        effectiveDate: now.toISOString(),
        registrationStatus: "registered",
        hostTaxId: context.hostTaxId || null,
        exemptionReason: "reverse_charge",
        requiresReview: false,
        computedAt: now.toISOString(),
      },
    };
  }

  const tax = base.percentage(Number(rule.ratePercent) || 0);

  return {
    tax,
    snapshot: {
      jurisdiction: String(countryCode).toUpperCase(),
      taxType: config.taxType,
      ratePercent: Number(rule.ratePercent) || 0,
      taxableBaseMinor: base.minor,
      taxAmountMinor: tax.minor,
      currencyCode: base.currencyCode,
      appliesTo,
      effectiveDate: now.toISOString(),
      registrationStatus: context.hostRegistered ? "registered" : "unregistered",
      hostTaxId: context.hostTaxId || null,
      placeOfSupply: context.placeOfSupply || null,
      exemptionReason: null,
      requiresReview: false,
      ruleNotes: rule.notes || null,
      computedAt: now.toISOString(),
    },
  };
}

/**
 * Prices one ticket end to end, in integer minor units, for one region.
 *
 * Returns every component separately so the receipt, the host statement
 * and the admin report all read the same numbers rather than each
 * recomputing them.
 */
async function priceBooking({
  ticketPrice,     // Money
  platformFee,     // Money
  countryCode,
  hostRegistered = false,
  hostTaxId = null,
  placeOfSupply = null,
}) {
  const ctx = { hostRegistered, hostTaxId, placeOfSupply };

  const feeTax = await computeTax(platformFee, countryCode, "platformFee", ctx);
  // TODO(accountant): tax on the ticket itself (the host's supply to the
  // attendee) is a separate question from tax on our commission. It is only
  // charged here if a 'ticket' rule is configured for this jurisdiction.
  const ticketTax = await computeTax(ticketPrice, countryCode, "ticket", ctx);

  const attendeeTotal = ticketPrice
    .plus(platformFee)
    .plus(feeTax.tax)
    .plus(ticketTax.tax);

  // The host receives the ticket price less our commission. Tax on our
  // commission is ours to remit, not a deduction from the host.
  const hostNetPayable = ticketPrice.minus(platformFee).floorAtZero;

  return {
    currencyCode: ticketPrice.currencyCode,
    ticketPriceMinor: ticketPrice.minor,
    platformFeeMinor: platformFee.minor,
    platformFeeTaxMinor: feeTax.tax.minor,
    ticketTaxMinor: ticketTax.tax.minor,
    attendeeTotalMinor: attendeeTotal.minor,
    hostNetPayableMinor: hostNetPayable.minor,
    attendeeTotal,
    hostNetPayable,
    taxSnapshots: [feeTax.snapshot, ticketTax.snapshot].filter(
      (s) => s.taxAmountMinor > 0 || s.requiresReview
    ),
    requiresTaxReview:
      feeTax.snapshot.requiresReview || ticketTax.snapshot.requiresReview,
  };
}

/** Clears the config cache — call after an admin edits a tax rule. */
function invalidateTaxCache() {
  _cache.clear();
}

module.exports = { computeTax, priceBooking, loadTaxConfig, invalidateTaxCache };