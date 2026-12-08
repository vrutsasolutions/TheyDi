// functions/region_config.js
//
// Server-side mirror of lib/core/constants/region_constants.dart.
//
// This is the AUTHORITATIVE copy. The Flutter copy exists so the UI can
// render the right label without a round trip; it is never trusted. Every
// amount, currency, gateway choice and payout rule is decided here.
//
// Keep the two files in step. If you change a currency exponent or a
// calling code in one, change it in the other in the same commit.

const PAYOUT_FIELD_SET = {
  INDIA_BANK: "india_bank",
  UAE_BANK: "uae_bank",
};

const GATEWAY = {
  RAZORPAY: "razorpay",
  STRIPE: "stripe",
  NONE: "none",
};

// What a market may do commercially. Mirrors MarketMode in
// lib/core/constants/region_constants.dart.
//
//   FULL      — paid events, checkout, commission, host payouts.
//   FREE_ONLY — free events only. No price, no checkout, no commission, no
//               payout details. All social/community features stay on.
const MARKET_MODE = {
  FULL: "full",
  FREE_ONLY: "free_only",
};

const REGIONS = {
  IN: {
    countryCode: "IN",
    countryName: "India",
    currencyCode: "INR",
    currencyExponent: 2,
    minorPerMajor: 100,
    callingCode: "+91",
    nationalPhoneLengths: [10],
    mobilePrefixes: ["6", "7", "8", "9"],
    adminLabel: "State",
    postalLabel: "PIN Code",
    postalRequired: true,
    timezone: "Asia/Kolkata",
    payoutFieldSet: PAYOUT_FIELD_SET.INDIA_BANK,
    gateway: GATEWAY.RAZORPAY,
    minChargeMinor: 100, // ₹1.00
    taxLabel: "GST",
    // Which secrets must be present for this region to accept money.
    requiredSecrets: ["RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY"],
    // India is UNCHANGED. Paid events, checkout, commission and payouts
    // all keep working exactly as they do today.
    marketMode: MARKET_MODE.FULL,
    // Approximate bounds, for rejecting an event whose pin is plainly not
    // in the country it claims. Coarse by design — see the note in
    // region_constants.dart.
    bounds: { minLat: 6.0, maxLat: 37.6, minLng: 68.0, maxLng: 97.5 },
  },
  AE: {
    countryCode: "AE",
    countryName: "United Arab Emirates",
    currencyCode: "AED",
    currencyExponent: 2,
    minorPerMajor: 100,
    callingCode: "+971",
    nationalPhoneLengths: [9],
    mobilePrefixes: ["50", "52", "54", "55", "56", "58"],
    adminLabel: "Emirate",
    postalLabel: "PO Box",
    postalRequired: false,
    timezone: "Asia/Dubai",
    payoutFieldSet: PAYOUT_FIELD_SET.UAE_BANK,
    gateway: GATEWAY.STRIPE,
    minChargeMinor: 200, // AED 2.00 — Stripe UAE minimum charge
    taxLabel: "VAT",
    requiredSecrets: ["STRIPE_SECRET_KEY_AE", "STRIPE_WEBHOOK_SECRET_AE"],
    // ⚠️  THE UAE MARKET IS FREE-ONLY.
    //
    // No ticket price, no checkout, no commission, no payout details. Every
    // social, community, discovery, QR check-in and moderation feature is
    // fully available — only money is switched off.
    //
    // This one value is the switch. Do not flip it to FULL until UAE
    // merchant onboarding, VAT registration and legal review are complete.
    marketMode: MARKET_MODE.FREE_ONLY,
    bounds: { minLat: 22.0, maxLat: 26.6, minLng: 51.0, maxLng: 56.6 },
  },
};

const SUPPORTED_CODES = Object.keys(REGIONS);
const FALLBACK_REGION = REGIONS.IN;

/** Looks up a region by ISO code, case-insensitively. Null when unsupported. */
function regionByCode(code) {
  if (!code || typeof code !== "string") return null;
  return REGIONS[code.trim().toUpperCase()] || null;
}

/** Looks up a region by ISO 4217 currency code. */
function regionByCurrency(currencyCode) {
  if (!currencyCode || typeof currencyCode !== "string") return null;
  const upper = currencyCode.trim().toUpperCase();
  return SUPPORTED_CODES.map((c) => REGIONS[c])
    .find((r) => r.currencyCode === upper) || null;
}

/**
 * LEGACY BRIDGE. Pre-UAE documents store `country` as a display name.
 * New writes always store `countryCode`; this keeps old ones resolving.
 */
function regionByLegacyName(name) {
  if (!name || typeof name !== "string") return null;
  const n = name.trim().toLowerCase();
  if (n === "india" || n === "bharat") return REGIONS.IN;
  if (["united arab emirates", "uae", "u.a.e.", "emirates"].includes(n)) {
    return REGIONS.AE;
  }
  return null;
}

/**
 * THE function that decides an event's currency. Resolution order is most
 * to least reliable, ending at India — which is correct, because every
 * event that predates UAE support was an Indian INR event.
 */
function regionForEvent(eventData) {
  if (!eventData) return FALLBACK_REGION;
  return (
    regionByCode(eventData.countryCode) ||
    regionByCurrency(eventData.currencyCode) ||
    regionByLegacyName(eventData.country) ||
    FALLBACK_REGION
  );
}

// ── Market resolution and capabilities ────────────────────────────────────
//
// "Market" is the commercial configuration an ACCOUNT runs under. It is a
// different thing from the event's country (which decides currency) and from
// the host's payout country (which decides bank fields).
//
// Resolution order, authoritative to legacy:
//   1. marketCountryCode — written at signup. The real value.
//   2. countryCode       — accounts created before the market field existed.
//   3. country           — legacy display name.
//   4. India             — every account predating UAE support.
//
// Nationality, name, ethnicity and passport country are never consulted.

const MARKET_FIELD = "marketCountryCode";
const CROSS_MARKET_APPROVAL_FIELD = "crossMarketEventApproval";

/** THE function that decides which market an account runs under. */
function marketForUser(userData) {
  if (!userData) return FALLBACK_REGION;
  return (
    regionByCode(userData[MARKET_FIELD]) ||
    regionByCode(userData.countryCode) ||
    regionByLegacyName(userData.country) ||
    FALLBACK_REGION
  );
}

/** True when a market carries no money at all. */
function isFreeOnlyMarket(region) {
  return !region || region.marketMode === MARKET_MODE.FREE_ONLY;
}

/** True when paid events exist in this market/country. */
function allowsPaidEvents(region) {
  return Boolean(region) && region.marketMode === MARKET_MODE.FULL;
}

/** True when attendee checkout may run for an event in this region. */
function allowsCheckout(region) {
  return allowsPaidEvents(region);
}

/** True when a host in this market needs bank/payout details on file. */
function allowsHostPayouts(region) {
  return allowsPaidEvents(region);
}

/**
 * Whether a host under [market] may price an event held in [eventRegion].
 * BOTH must permit it, so neither a full-market host creating a UAE event
 * nor a UAE-market host creating an Indian one can charge.
 */
function canCreatePaidEvent(market, eventRegion) {
  return allowsPaidEvents(market) && allowsPaidEvents(eventRegion);
}

/** ISO codes an account may create events in: own market + admin grants. */
function allowedEventCountryCodes(userData) {
  const codes = new Set([marketForUser(userData).countryCode]);
  const raw = userData && userData[CROSS_MARKET_APPROVAL_FIELD];
  if (Array.isArray(raw)) {
    for (const entry of raw) {
      const r = regionByCode(entry);
      if (r) codes.add(r.countryCode);
    }
  }
  return SUPPORTED_CODES.filter((c) => codes.has(c));
}

/** Whether an account may create an event located in [eventRegion]. */
function canCreateEventIn(userData, eventRegion) {
  if (!eventRegion) return false;
  return allowedEventCountryCodes(userData).includes(eventRegion.countryCode);
}

/**
 * Whether coordinates sit inside a region's approximate bounds. Coarse by
 * design: catches an event pinned in Mumbai but filed as Dubai, and does not
 * resolve precise borders.
 */
function coordinatesInsideRegion(region, lat, lng) {
  if (!region || !region.bounds) return false;
  if (typeof lat !== "number" || typeof lng !== "number") return false;
  if (!Number.isFinite(lat) || !Number.isFinite(lng)) return false;
  const b = region.bounds;
  return lat >= b.minLat && lat <= b.maxLat &&
         lng >= b.minLng && lng <= b.maxLng;
}

/**
 * Single gate every money endpoint calls before doing anything.
 *
 * Returns { ok: true } or { ok: false, code, message } so the caller can
 * raise the right HttpsError. Never throws, so it is safe to call from a
 * webhook path where throwing would retry the delivery forever.
 */
function assertMoneyAllowed({ market, eventRegion }) {
  if (isFreeOnlyMarket(eventRegion)) {
    return {
      ok: false,
      code: "failed-precondition",
      message:
        `Events in ${eventRegion.countryName} are free on TheyDi, so there ` +
        "is nothing to pay. No charge was made.",
    };
  }
  if (market && isFreeOnlyMarket(market)) {
    return {
      ok: false,
      code: "failed-precondition",
      message:
        `Your account is registered in ${market.countryName}, where TheyDi ` +
        "runs as a free platform. Paid bookings are not available.",
    };
  }
  return { ok: true };
}

/** Where a host settles. Separate field from account country by design. */
function regionForHostPayout(userData) {
  if (!userData) return FALLBACK_REGION;
  return (
    regionByCode(userData.payoutCountryCode) ||
    regionByCode(userData.countryCode) ||
    regionByLegacyName(userData.country) ||
    FALLBACK_REGION
  );
}

/**
 * Whether this deployment can actually take money in [region].
 *
 * Returns { ok, missing[] }. When a secret is absent the caller MUST raise
 * a configuration error — never fall through to a different gateway and
 * never report success. A UAE checkout button that does nothing is worse
 * than one that says "not available yet".
 */
function gatewayReadiness(region) {
  const missing = (region.requiredSecrets || []).filter(
    (name) => !String(process.env[name] || "").trim()
  );
  return { ok: missing.length === 0, missing };
}

// ── Validators — repeated here so a modified client cannot bypass them ────

function isValidMobile(nationalDigits, region) {
  const digits = String(nationalDigits || "").replace(/\D/g, "");
  if (!region.nationalPhoneLengths.includes(digits.length)) return false;
  return region.mobilePrefixes.some((p) => digits.startsWith(p));
}

function toE164(input, region) {
  let digits = String(input || "").replace(/\D/g, "");
  const cc = region.callingCode.replace("+", "");
  if (digits.startsWith(cc) && digits.length > region.nationalPhoneLengths[0]) {
    digits = digits.slice(cc.length);
  }
  if (digits.startsWith("0") && digits.length > 1) digits = digits.slice(1);
  return `${region.callingCode}${digits}`;
}

function isValidIfsc(value) {
  return /^[A-Z]{4}0[A-Z0-9]{6}$/.test(String(value || "").trim().toUpperCase());
}

function isValidIndianAccountNumber(value) {
  return /^[0-9]{9,18}$/.test(String(value || "").trim());
}

function isValidUpiId(value) {
  return /^[a-zA-Z0-9._-]{2,256}@[a-zA-Z]{2,64}$/.test(String(value || "").trim());
}

/** ISO 13616 mod-97-10 checksum, chunked so it never overflows. */
function ibanChecksumValid(iban) {
  const rearranged = iban.slice(4) + iban.slice(0, 4);
  let digits = "";
  for (const ch of rearranged) {
    if (/[0-9]/.test(ch)) digits += ch;
    else if (/[A-Z]/.test(ch)) digits += (ch.charCodeAt(0) - 55).toString();
    else return false;
  }
  let remainder = 0;
  for (let i = 0; i < digits.length; i += 7) {
    remainder = Number(`${remainder}${digits.slice(i, i + 7)}`) % 97;
  }
  return remainder === 1;
}

function isValidUaeIban(value) {
  const raw = String(value || "").replace(/\s/g, "").toUpperCase();
  if (!/^AE[0-9]{21}$/.test(raw)) return false;
  return ibanChecksumValid(raw);
}

function isValidSwiftBic(value) {
  const raw = String(value || "").replace(/\s/g, "").toUpperCase();
  return /^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$/.test(raw);
}

function isValidUaeTrn(value) {
  return /^[0-9]{15}$/.test(String(value || "").replace(/\s/g, ""));
}

function isValidGstin(value) {
  const raw = String(value || "").replace(/\s/g, "").toUpperCase();
  return /^[0-9]{2}[A-Z]{5}[0-9]{4}[A-Z]{1}[1-9A-Z]{1}Z[0-9A-Z]{1}$/.test(raw);
}

/**
 * Validates a whole payout payload against its region and returns a
 * normalised object ready to encrypt. Throws a plain Error with a
 * user-safe message when something is wrong.
 */
function validatePayoutPayload(payload, region) {
  const method = payload.payoutMethod;

  if (region.payoutFieldSet === PAYOUT_FIELD_SET.INDIA_BANK) {
    if (method === "upi") {
      if (!isValidUpiId(payload.upiId)) throw new Error("Enter a valid UPI ID.");
      return { payoutMethod: "upi", upiId: String(payload.upiId).trim() };
    }
    if (method !== "bank") throw new Error("payoutMethod must be 'upi' or 'bank'.");
    if (!String(payload.name || "").trim()) throw new Error("Account holder name is required.");
    if (!isValidIndianAccountNumber(payload.accountNumber)) {
      throw new Error("Enter a valid account number (9–18 digits).");
    }
    if (!isValidIfsc(payload.ifsc)) throw new Error("Enter a valid IFSC code.");
    return {
      payoutMethod: "bank",
      name: String(payload.name).trim(),
      accountNumber: String(payload.accountNumber).trim(),
      ifsc: String(payload.ifsc).trim().toUpperCase(),
      bankName: String(payload.bankName || "").trim() || null,
      gstin: payload.gstin ? String(payload.gstin).trim().toUpperCase() : null,
    };
  }

  // UAE — IBAN rails only. UPI does not exist here and must never be shown.
  if (method === "upi") {
    throw new Error("UPI is not available for UAE payouts.");
  }
  if (method !== "bank") throw new Error("payoutMethod must be 'bank'.");
  if (!String(payload.name || "").trim()) throw new Error("Account holder name is required.");
  if (!isValidUaeIban(payload.iban)) throw new Error("Enter a valid UAE IBAN.");
  if (payload.swiftBic && !isValidSwiftBic(payload.swiftBic)) {
    throw new Error("Enter a valid SWIFT/BIC code.");
  }
  if (payload.trn && !isValidUaeTrn(payload.trn)) {
    throw new Error("A UAE TRN is 15 digits.");
  }
  return {
    payoutMethod: "bank",
    name: String(payload.name).trim(),
    iban: String(payload.iban).replace(/\s/g, "").toUpperCase(),
    swiftBic: payload.swiftBic
      ? String(payload.swiftBic).replace(/\s/g, "").toUpperCase()
      : null,
    bankName: String(payload.bankName || "").trim() || null,
    trn: payload.trn ? String(payload.trn).replace(/\s/g, "") : null,
  };
}

module.exports = {
  PAYOUT_FIELD_SET,
  GATEWAY,
  MARKET_MODE,
  MARKET_FIELD,
  CROSS_MARKET_APPROVAL_FIELD,
  REGIONS,
  SUPPORTED_CODES,
  FALLBACK_REGION,
  regionByCode,
  regionByCurrency,
  regionByLegacyName,
  regionForEvent,
  regionForHostPayout,
  // Market configuration
  marketForUser,
  isFreeOnlyMarket,
  allowsPaidEvents,
  allowsCheckout,
  allowsHostPayouts,
  canCreatePaidEvent,
  allowedEventCountryCodes,
  canCreateEventIn,
  coordinatesInsideRegion,
  assertMoneyAllowed,
  gatewayReadiness,
  isValidMobile,
  toE164,
  isValidIfsc,
  isValidIndianAccountNumber,
  isValidUpiId,
  isValidUaeIban,
  isValidSwiftBic,
  isValidUaeTrn,
  isValidGstin,
  validatePayoutPayload,
};