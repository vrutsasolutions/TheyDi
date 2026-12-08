// functions/gateway_router.js
//
// Server-controlled payment gateway routing.
//
//   India transaction → Razorpay → INR verification → Indian booking
//   UAE   transaction → Stripe   → AED verification → UAE booking
//
// The client NEVER chooses the gateway, the amount or the currency. It
// sends an eventId; everything else is derived here from the event
// document. A modified APK can change what it sends and change nothing
// about what it is charged.
//
// ── Why Stripe for the UAE ───────────────────────────────────────────────
// Razorpay settles INR to Indian bank accounts. An India Razorpay account
// cannot charge in AED or settle to a UAE IBAN, so the UAE needs its own
// merchant account on a provider licensed there.
//
// Stripe operates in the UAE, supports AED, and Stripe Connect is available
// for marketplaces, which is what TheyDi is. Two constraints that affect
// host onboarding, verified 2026-12-06 against Stripe's UAE documentation:
//
//   • UAE connected accounts require a valid UAE trade licence. Individuals
//     without a licence cannot be onboarded as connected accounts. A UAE
//     host who is not a licensed entity CANNOT be paid out this way.
//   • UAE Connect supports direct charges, and destination charges with
//     `on_behalf_of`. Platform-liability arrangements are not available.
//   • Minimum charge is AED 2.00.
//
// Checkout.com, Telr and Network International are workable alternatives
// and the adapter interface below is deliberately provider-shaped so one
// can be swapped in without touching the booking logic. The choice depends
// on which entity TheyDi can actually get approved — a commercial decision,
// not a technical one. See the deployment notes.

const { HttpsError } = require("firebase-functions/v2/https");
const logger = require("firebase-functions/logger");
const crypto = require("crypto");

const { GATEWAY, gatewayReadiness } = require("./region_config");

// ── Provider clients, lazily constructed ─────────────────────────────────

let _razorpay = null;
function getRazorpayClient() {
  if (_razorpay) return _razorpay;
  const keyId = String(process.env.RAZORPAY_KEY_ID || "").trim();
  const keySecret = String(process.env.RAZORPAY_SECRET_KEY || "").trim();
  if (!keyId || !keySecret) return null;
  const Razorpay = require("razorpay");
  _razorpay = new Razorpay({ key_id: keyId, key_secret: keySecret });
  return _razorpay;
}

let _stripe = null;
function getStripeClient() {
  if (_stripe) return _stripe;
  const key = String(process.env.STRIPE_SECRET_KEY_AE || "").trim();
  if (!key) return null;
  const Stripe = require("stripe");
  _stripe = new Stripe(key, { apiVersion: "2024-06-20" });
  return _stripe;
}

/**
 * Throws a clear configuration error when the region's gateway is not set
 * up. Per the spec: never simulate a successful payment, never leave a
 * placeholder button, never claim payment is available when it is not.
 */
function assertGatewayReady(region) {
  const { ok, missing } = gatewayReadiness(region);
  if (ok) return;
  logger.error(
    `[Gateway] ${region.countryCode} payments unavailable — missing secrets`,
    { missing }
  );
  throw new HttpsError(
    "failed-precondition",
    `Payments for ${region.countryName} are not yet enabled on this ` +
      `environment. The ${region.gateway} merchant account has not been ` +
      `configured. No charge was attempted.`
  );
}

// ── Order creation ───────────────────────────────────────────────────────

/**
 * Creates a payment order in whichever gateway serves [region].
 *
 * @param {object}  p
 * @param {Money}   p.amount    Total payable, integer minor units.
 * @param {object}  p.region    RegionConfig from region_config.js.
 * @param {string}  p.receipt
 * @param {object}  p.notes     Server-authored metadata only.
 * @returns {Promise<{gateway, orderId, clientSecret, amountMinor, currencyCode, publishableKey}>}
 */
async function createOrder({ amount, region, receipt, notes }) {
  assertGatewayReady(region);

  if (amount.currencyCode !== region.currencyCode) {
    throw new HttpsError(
      "internal",
      `Currency mismatch: tried to charge ${amount.currencyCode} through the ` +
        `${region.countryCode} gateway, which settles ${region.currencyCode}.`
    );
  }
  if (amount.minor < region.minChargeMinor) {
    const min = region.minChargeMinor / region.minorPerMajor;
    throw new HttpsError(
      "invalid-argument",
      `Amount must be at least ${region.currencyCode} ${min.toFixed(2)}.`
    );
  }

  if (region.gateway === GATEWAY.RAZORPAY) {
    const razorpay = getRazorpayClient();
    if (!razorpay) throw new HttpsError("internal", "Razorpay is not configured.");
    const order = await razorpay.orders.create({
      amount: amount.minor,
      currency: region.currencyCode, // 'INR' — from config, not a literal
      receipt: receipt || `rcptid_${Date.now()}`,
      notes,
    });
    return {
      gateway: GATEWAY.RAZORPAY,
      orderId: order.id,
      clientSecret: null,
      amountMinor: order.amount,
      currencyCode: order.currency,
      publishableKey: String(process.env.RAZORPAY_KEY_ID || "").trim(),
    };
  }

  if (region.gateway === GATEWAY.STRIPE) {
    const stripe = getStripeClient();
    if (!stripe) throw new HttpsError("internal", "Stripe is not configured.");
    // Idempotency key keyed on the user + event + amount so a retried call
    // from a flaky connection cannot create a second charge.
    const idempotencyKey = crypto
      .createHash("sha256")
      .update(`${notes.userId}|${notes.eventId}|${amount.minor}|${receipt}`)
      .digest("hex");

    const intent = await stripe.paymentIntents.create(
      {
        amount: amount.minor,
        currency: region.currencyCode.toLowerCase(), // Stripe wants 'aed'
        automatic_payment_methods: { enabled: true },
        metadata: notes,
        description: String(notes.eventTitle || "TheyDi booking").slice(0, 200),
      },
      { idempotencyKey }
    );

    return {
      gateway: GATEWAY.STRIPE,
      orderId: intent.id,
      clientSecret: intent.client_secret,
      amountMinor: intent.amount,
      currencyCode: intent.currency.toUpperCase(),
      publishableKey: String(process.env.STRIPE_PUBLISHABLE_KEY_AE || "").trim(),
    };
  }

  throw new HttpsError(
    "failed-precondition",
    `No payment gateway is configured for ${region.countryName}.`
  );
}

// ── Verification ─────────────────────────────────────────────────────────

/**
 * Confirms with the PROVIDER that a payment actually succeeded, and returns
 * the server's own view of what was paid.
 *
 * Nothing in the return value comes from the client. The amount, currency
 * and metadata are read back from the provider, so a client that lies about
 * what it paid is caught here.
 *
 * @returns {Promise<{paid, amountMinor, currencyCode, providerPaymentId, notes}>}
 */
async function verifyPayment({ region, payload }) {
  assertGatewayReady(region);

  if (region.gateway === GATEWAY.RAZORPAY) {
    const { razorpay_payment_id, razorpay_order_id, razorpay_signature } = payload;
    if (!razorpay_payment_id || !razorpay_order_id || !razorpay_signature) {
      throw new HttpsError("invalid-argument", "Missing payment verification parameters.");
    }
    const secret = String(process.env.RAZORPAY_SECRET_KEY || "").trim();
    const expected = crypto
      .createHmac("sha256", secret)
      .update(`${razorpay_order_id}|${razorpay_payment_id}`)
      .digest("hex");

    // Constant-time compare — a plain !== leaks timing information.
    const a = Buffer.from(expected, "utf8");
    const b = Buffer.from(String(razorpay_signature), "utf8");
    if (a.length !== b.length || !crypto.timingSafeEqual(a, b)) {
      throw new HttpsError("permission-denied", "Payment signature is invalid.");
    }

    const razorpay = getRazorpayClient();
    const order = await razorpay.orders.fetch(razorpay_order_id);
    const payment = await razorpay.payments.fetch(razorpay_payment_id);

    return {
      paid: payment.status === "captured" || payment.status === "authorized",
      amountMinor: order.amount,
      currencyCode: String(order.currency).toUpperCase(),
      providerPaymentId: razorpay_payment_id,
      providerOrderId: razorpay_order_id,
      method: payment.method || "Unknown",
      notes: order.notes || {},
    };
  }

  if (region.gateway === GATEWAY.STRIPE) {
    const { paymentIntentId } = payload;
    if (!paymentIntentId) {
      throw new HttpsError("invalid-argument", "paymentIntentId is required.");
    }
    const stripe = getStripeClient();
    const intent = await stripe.paymentIntents.retrieve(paymentIntentId);

    return {
      paid: intent.status === "succeeded",
      amountMinor: intent.amount_received || intent.amount,
      currencyCode: String(intent.currency).toUpperCase(),
      providerPaymentId: intent.id,
      providerOrderId: intent.id,
      method: intent.payment_method_types?.[0] || "card",
      notes: intent.metadata || {},
    };
  }

  throw new HttpsError("failed-precondition", "Unsupported gateway.");
}

// ── Refunds ──────────────────────────────────────────────────────────────

/**
 * Refunds in the ORIGINAL transaction currency. There is no conversion
 * step and there never should be — a refund returns the same money that
 * was taken.
 */
async function refund({ region, providerPaymentId, amountMinor, reason, idempotencyKey }) {
  assertGatewayReady(region);

  if (region.gateway === GATEWAY.RAZORPAY) {
    const razorpay = getRazorpayClient();
    const r = await razorpay.payments.refund(providerPaymentId, {
      amount: amountMinor,
      speed: "normal",
      notes: { reason: String(reason || "").slice(0, 200) },
    });
    return { refundId: r.id, status: r.status, amountMinor: r.amount };
  }

  if (region.gateway === GATEWAY.STRIPE) {
    const stripe = getStripeClient();
    const r = await stripe.refunds.create(
      {
        payment_intent: providerPaymentId,
        amount: amountMinor,
        metadata: { reason: String(reason || "").slice(0, 200) },
      },
      idempotencyKey ? { idempotencyKey } : undefined
    );
    return { refundId: r.id, status: r.status, amountMinor: r.amount };
  }

  throw new HttpsError("failed-precondition", "Unsupported gateway.");
}

// ── Webhook signature verification ───────────────────────────────────────

function verifyRazorpayWebhook(rawBody, signatureHeader) {
  const secret = String(process.env.RAZORPAY_WEBHOOK_SECRET || "").trim();
  if (!secret) return false;
  const expected = crypto.createHmac("sha256", secret).update(rawBody).digest("hex");
  const a = Buffer.from(expected, "utf8");
  const b = Buffer.from(String(signatureHeader || ""), "utf8");
  return a.length === b.length && crypto.timingSafeEqual(a, b);
}

function verifyStripeWebhook(rawBody, signatureHeader) {
  const stripe = getStripeClient();
  const secret = String(process.env.STRIPE_WEBHOOK_SECRET_AE || "").trim();
  if (!stripe || !secret) return null;
  try {
    return stripe.webhooks.constructEvent(rawBody, signatureHeader, secret);
  } catch (e) {
    logger.error("[Gateway] Stripe webhook signature failed", e.message);
    return null;
  }
}

module.exports = {
  createOrder,
  verifyPayment,
  refund,
  assertGatewayReady,
  verifyRazorpayWebhook,
  verifyStripeWebhook,
  getRazorpayClient,
  getStripeClient,
};