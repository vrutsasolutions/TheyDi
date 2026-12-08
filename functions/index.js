const { onCall, onRequest, HttpsError } = require("firebase-functions/v2/https");
const { onSchedule } = require("firebase-functions/v2/scheduler");
const logger = require("firebase-functions/logger");
const admin = require("firebase-admin");
const { FieldValue, Timestamp } = require("firebase-admin/firestore");
const { onDocumentCreated } = require("firebase-functions/v2/firestore");
const { beforeUserCreated, beforeUserSignedIn } = require("firebase-functions/v2/identity");
const Razorpay = require("razorpay");
const crypto = require("crypto");
const nodemailer = require("nodemailer");

admin.initializeApp();
const db = admin.firestore();

// ── QR Check-in functions (split into separate file for clarity) ──────────────
const qrCheckin = require("./qr_checkin");
// ── Regional / financial modules ─────────────────────────────────────────
// region_config.js is the AUTHORITATIVE copy of the currency, phone,
// payout and gateway rules. The Flutter copy exists only so the UI can
// render the right label; nothing it sends is trusted here.
const regionConfig = require("./region_config");
const { Money, totalsByCurrency } = require("./money");
const taxEngine = require("./tax_engine");
const gatewayRouter = require("./gateway_router");

exports.generateCheckInToken   = qrCheckin.generateCheckInToken;
exports.generateFreeEventToken = qrCheckin.generateFreeEventToken;
exports.validateCheckIn        = qrCheckin.validateCheckIn;
const REGION = "asia-south1";

function calculateDistance(lat1, lon1, lat2, lon2) {
  const R = 6371;
  const dLat = ((lat2 - lat1) * Math.PI) / 180;
  const dLon = ((lon2 - lon1) * Math.PI) / 180;
  const a =
    Math.sin(dLat / 2) * Math.sin(dLat / 2) +
    Math.cos((lat1 * Math.PI) / 180) *
      Math.cos((lat2 * Math.PI) / 180) *
      Math.sin(dLon / 2) *
      Math.sin(dLon / 2);
  const c = 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a));
  return R * c;
}

const REFERRAL_ALPHABET = "ABCDEFGHJKLMNPQRSTUVWXYZ23456789";
const REFERRAL_CODE_LENGTH = 8;
const REFERRAL_CODE_PATTERN = /^[A-Z0-9]{6,12}$/;
const NEW_ACCOUNT_ATTRIBUTION_WINDOW_MS = 24 * 60 * 60 * 1000;

function normalizeReferralCode(code) {
  return String(code || "").trim().toUpperCase();
}

function isValidReferralCodeFormat(code) {
  return REFERRAL_CODE_PATTERN.test(code);
}

function generateReferralCode() {
  let code = "";
  for (let i = 0; i < REFERRAL_CODE_LENGTH; i++) {
    const index = crypto.randomInt(0, REFERRAL_ALPHABET.length);
    code += REFERRAL_ALPHABET[index];
  }
  return code;
}

async function createReferralCodeForUser(uid) {
  const userRef = db.collection("users").doc(uid);

  for (let attempt = 0; attempt < 12; attempt++) {
    const code = generateReferralCode();
    const codeRef = db.collection("referralCodes").doc(code);

    try {
      await db.runTransaction(async (tx) => {
        const [userDoc, codeDoc] = await Promise.all([
          tx.get(userRef),
          tx.get(codeRef),
        ]);

        if (!userDoc.exists) {
          throw new HttpsError("not-found", "User profile not found.");
        }

        const existingCode = userDoc.data().referralCode;
        if (existingCode && isValidReferralCodeFormat(existingCode)) {
          const existingCodeRef = db.collection("referralCodes").doc(existingCode);
          const existingCodeDoc = await tx.get(existingCodeRef);
          if (!existingCodeDoc.exists) {
            tx.set(existingCodeRef, {
              code: existingCode,
              uid,
              createdAt: FieldValue.serverTimestamp(),
            });
          } else if (existingCodeDoc.data().uid !== uid) {
            throw new HttpsError("already-exists", "Referral code is already assigned.");
          }
          return;
        }

        if (codeDoc.exists) {
          throw new Error("code-collision");
        }

        tx.set(codeRef, {
          code,
          uid,
          createdAt: FieldValue.serverTimestamp(),
        });
        tx.set(userRef, {
          referralCode: code,
          referralCodeCreatedAt: FieldValue.serverTimestamp(),
        }, { merge: true });
      });

      const userDoc = await userRef.get();
      return userDoc.data().referralCode;
    } catch (error) {
      if (error.message === "code-collision") continue;
      throw error;
    }
  }

  throw new HttpsError("resource-exhausted", "Could not generate a unique referral code.");
}

exports.ensureReferralCode = onCall({ region: REGION }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to get an invite code.");
  }

  const uid = request.auth.uid;
  const userDoc = await db.collection("users").doc(uid).get();
  if (!userDoc.exists) {
    throw new HttpsError("not-found", "User profile not found.");
  }

  const existingCode = userDoc.data().referralCode;
  if (existingCode && isValidReferralCodeFormat(existingCode)) {
    const referralCode = await createReferralCodeForUser(uid);
    return { referralCode };
  }

  const referralCode = await createReferralCodeForUser(uid);
  return { referralCode };
});

exports.validateReferralCode = onCall({ region: REGION }, async (request) => {
  const referralCode = normalizeReferralCode(request.data?.referralCode);
  if (!isValidReferralCodeFormat(referralCode)) {
    return { valid: false, error: "This invite link is invalid." };
  }

  const codeDoc = await db.collection("referralCodes").doc(referralCode).get();
  if (!codeDoc.exists) {
    return { valid: false, error: "This invite code does not exist." };
  }

  const referrerUid = codeDoc.data().uid;
  const referrerDoc = await db.collection("users").doc(referrerUid).get();
  if (!referrerDoc.exists) {
    return { valid: false, error: "This invite code is no longer active." };
  }

  const referrer = referrerDoc.data();
  return {
    valid: true,
    referrerUid,
    referrerName: referrer.displayName || referrer.name || "A TheyDi friend",
  };
});

exports.attributeReferral = onCall({ region: REGION }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in to accept an invite.");
  }

  const inviteeUid = request.auth.uid;
  const referralCode = normalizeReferralCode(request.data?.referralCode);
  if (!isValidReferralCodeFormat(referralCode)) {
    throw new HttpsError("invalid-argument", "Invalid referral code.");
  }

  const inviteeRef = db.collection("users").doc(inviteeUid);
  const codeRef = db.collection("referralCodes").doc(referralCode);
  const authUser = await admin.auth().getUser(inviteeUid);
  const createdAtMs = new Date(authUser.metadata.creationTime).getTime();
  if (!createdAtMs || Date.now() - createdAtMs > NEW_ACCOUNT_ATTRIBUTION_WINDOW_MS) {
    return { success: false, notNewSignup: true };
  }

  return db.runTransaction(async (tx) => {
    const [inviteeDoc, codeDoc] = await Promise.all([
      tx.get(inviteeRef),
      tx.get(codeRef),
    ]);

    if (!inviteeDoc.exists) {
      throw new HttpsError("not-found", "Invitee profile not found.");
    }
    if (!codeDoc.exists) {
      throw new HttpsError("not-found", "Referral code not found.");
    }

    const invitee = inviteeDoc.data();
    if (invitee.referredBy || invitee.referredByUid || invitee.referralAttributedAt) {
      return { success: false, alreadyAttributed: true };
    }

    const referrerUid = codeDoc.data().uid;
    if (!referrerUid || referrerUid === inviteeUid) {
      throw new HttpsError("failed-precondition", "Self-referrals are not allowed.");
    }

    const referralRef = db.collection("referrals").doc(inviteeUid);
    const referralDoc = await tx.get(referralRef);
    if (referralDoc.exists) {
      return { success: false, alreadyAttributed: true };
    }

    tx.set(referralRef, {
      referralCode,
      referrerUid,
      referredUid: inviteeUid,
      inviteeUid,
      status: "attributed",
      createdAt: FieldValue.serverTimestamp(),
      attributedAt: FieldValue.serverTimestamp(),
    });
    tx.set(inviteeRef, {
      referredBy: referrerUid,
      referredByUid: referrerUid,
      referredByCode: referralCode,
      referralAttributedAt: FieldValue.serverTimestamp(),
    }, { merge: true });
    tx.set(db.collection("users").doc(referrerUid), {
      referralCount: FieldValue.increment(1),
      updatedAt: FieldValue.serverTimestamp(),
    }, { merge: true });

    return { success: true, referrerUid };
  });
});

exports.ensureReferralCodeOnUserCreate = onDocumentCreated(
  { document: "users/{uid}", region: REGION },
  async (event) => {
    await createReferralCodeForUser(event.params.uid);
  },
);

exports.notifyAllUsersAboutEvent_TEST = onDocumentCreated(
  { document: "events/{eventId}", region: REGION },
  async (event) => {
    const eventData = event.data?.data();
    if (!eventData) {
      logger.log("Event data not found");
      return;
    }
    const eventId = event.params.eventId;

    const usersSnapshot = await db.collection("users").get();
    const batch = db.batch();
    let notifiedCount = 0;

    for (const userDoc of usersSnapshot.docs) {
      const notificationRef = db
        .collection("users")
        .doc(userDoc.id)
        .collection("notifications")
        .doc();

      batch.set(notificationRef, {
        type: "nearby_event",
        title: "New event created",
        body: eventData.title
          ? `${eventData.title} was just created — check it out!`
          : "A new event was just created — check it out!",
        message: eventData.title
          ? `${eventData.title} was just created — check it out!`
          : "A new event was just created — check it out!",
        eventId: eventId,
        imageUrl: eventData.imageUrl || null,
        isRead: false,
        createdAt: FieldValue.serverTimestamp(),
      });
      notifiedCount++;
    }

    await batch.commit();
    logger.log(`[TEST] Created event notifications for ${notifiedCount} users for event ${eventId}`);
  },
);



// exports.notifyNearbyUsersAboutEvent = onDocumentCreated(
//   { document: "events/{eventId}", region: REGION },
//   async (event) => {
//     const eventData = event.data?.data();
//     if (!eventData) {
//       logger.log("Event data not found");
//       return;
//     }
//     const eventId = event.params.eventId;
//     const latitude = eventData.latitude;
//     const longitude = eventData.longitude;
//     if (latitude == null || longitude == null) {
//       logger.log(`Event ${eventId} has no location`);
//       return;
//     }

//     const usersSnapshot = await db.collection("users").get();
//     const batch = db.batch();
//     let nearbyUsers = 0;

//     for (const userDoc of usersSnapshot.docs) {
//       const user = userDoc.data();
//       const userLatitude = user.latitude;
//       const userLongitude = user.longitude;
//       if (userLatitude == null || userLongitude == null) continue;

//       const distance = calculateDistance(
//         Number(latitude), Number(longitude), Number(userLatitude), Number(userLongitude),
//       );

//       if (distance <= 20) {
//         nearbyUsers++;
//         const notificationRef = db.collection("users").doc(userDoc.id).collection("notifications").doc();
//         batch.set(notificationRef, {
//           type: "nearby_event",
//           title: "New event near you",
//           body: eventData.title ? `${eventData.title} is happening near you` : "A new event is happening near you",
//           message: eventData.title ? `${eventData.title} is happening near you` : "A new event is happening near you",
//           eventId: eventId,
//           imageUrl: eventData.imageUrl || null,
//           isRead: false,
//           createdAt: FieldValue.serverTimestamp(),
//         });
//       }
//     }

//     await batch.commit();
//     logger.log(`Created nearby event notifications for ${nearbyUsers} users for event ${eventId}`);
//   },
// );

function getBaseEmailHtml(title, bodyContent) {
  return `<!DOCTYPE html>
<html lang="en">
<head>
  <meta charset="UTF-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>${title}</title>
</head>
<body style="margin: 0; padding: 0; background-color: #F3F4F6; font-family: -apple-system, BlinkMacSystemFont, 'Segoe UI', Roboto, Helvetica, Arial, sans-serif;">
  <table align="center" border="0" cellpadding="0" cellspacing="0" width="100%" style="max-width: 600px; background-color: #FFFFFF; margin: 40px auto; border-radius: 16px; overflow: hidden; box-shadow: 0 4px 20px rgba(0, 0, 0, 0.05); border: 1px solid #E5E7EB;">
    <tr>
      <td align="center" style="padding: 30px 0 20px 0; border-bottom: 1px solid #E5E7EB;">
        <h1 style="color: #10B981; font-size: 28px; font-weight: 700; margin: 0; letter-spacing: 1px;">TheyDi</h1>
      </td>
    </tr>
    <tr>
      <td style="padding: 40px 40px 20px 40px;">
        ${bodyContent}
      </td>
    </tr>
    <tr>
      <td align="center" style="padding: 24px 40px; background-color: #F9FAFB; border-top: 1px solid #E5E7EB;">
        <p style="color: #9CA3AF; font-size: 12px; line-height: 18px; margin: 0;">
          © 2026 TheyDi App. All rights reserved.
        </p>
      </td>
    </tr>
  </table>
</body>
</html>`;
}

function getRazorpay() {
  const keyId = (process.env.RAZORPAY_KEY_ID || "").trim();
  const keySecret = (process.env.RAZORPAY_SECRET_KEY || "").trim();
  if (!keyId || !keySecret) {
    logger.warn("Razorpay keys are missing from environment variables.");
    return null;
  }
  return new Razorpay({ key_id: keyId, key_secret: keySecret });
}

function getTransporter() {
  const user = process.env.GMAIL_USER;
  const pass = process.env.GMAIL_APP_PASSWORD;
  if (!user || !pass) {
    logger.warn("Gmail credentials are missing from environment variables.");
    return null;
  }
  return nodemailer.createTransport({ service: "gmail", auth: { user, pass } });
}

// ══════════════════════════════════════════════════════════════════════════
// Platform fee — single source of truth (server-side).
// Change ratePercent / attendeeFirstFree here; the apps only display what
// getPricingQuote returns and never decide a price themselves.
// ══════════════════════════════════════════════════════════════════════════
const PLATFORM_FEE = {
  ratePercent: 10,
  attendeeFirstFree: true,
  // How long a waiver stays held for one event while its payment is in
  // progress, so several checkouts can't all claim it at once.
  reservationMinutes: 30,
};

function listedPlatformFee(price) {
  return Math.round((Number(price) * PLATFORM_FEE.ratePercent) / 100);
}

/**
 * Prices an event for one attendee. Reads the price from Firestore (never
 * from the client) and checks feeBenefits/{uid}, which only Cloud Functions
 * can write. Keyed by Firebase UID, so reinstalling or switching device
 * cannot reset it.
 * reserve=true holds the waiver for this event (used by createOrder).
 */
async function quoteAttendeeFee(uid, eventId, reserve) {
  const eventSnap = await db.collection("events").doc(eventId).get();
  if (!eventSnap.exists) throw new HttpsError("not-found", "Event not found.");
  const ev = eventSnap.data();

  // The EVENT decides the currency. Not the caller, not the device, not
  // the user's account country. An Indian user booking a Dubai event is
  // quoted — and charged — in AED.
  const region = regionConfig.regionForEvent(ev);

  // ── Free-only market gate ───────────────────────────────────────────────
  //
  // Events in a free-only market carry no price, no fee and no checkout.
  // This refuses BEFORE any amount is computed, so a tampered event
  // document that somehow carries priceMinor > 0 in such a market is never
  // quoted and never charged. Firestore rules should have stopped that
  // document being written at all; this is the second lock on the same
  // door, and the one that holds if the rules are ever relaxed by mistake.
  if (regionConfig.isFreeOnlyMarket(region)) {
    logger.warn("[Market] Quote refused for free-only market event", {
      eventId, countryCode: region.countryCode, priceMinor: ev.priceMinor,
    });
    throw new HttpsError(
      "failed-precondition",
      `Events in ${region.countryName} are free on TheyDi, so there is ` +
        "nothing to pay. No charge was made.",
    );
  }

  // Prefer the integer minor-unit field; fall back to the legacy double
  // for events created before priceMinor existed, all of which are INR.
  const ticketPrice = Number.isInteger(ev.priceMinor) && ev.priceMinor > 0
    ? Money.fromMinor(ev.priceMinor, region.currencyCode)
    : Money.fromMajor(Number(ev.price || 0), region.currencyCode);

  if (ticketPrice.minor <= 0) {
    throw new HttpsError("failed-precondition", "This event has no ticket price.");
  }

  // Integer percentage maths — no float goes anywhere near a settlement
  // figure. listedPlatformFee() is left in place for any other caller.
  const listedFeeMoney = ticketPrice.percentage(PLATFORM_FEE.ratePercent);
  const listedFee = listedFeeMoney.major; // legacy readers
  const eventPrice = ticketPrice.major;   // legacy readers
  const benefitRef = db.collection("feeBenefits").doc(uid);

  const waived = await db.runTransaction(async (tx) => {
    const snap = await tx.get(benefitRef);
    const b = snap.exists ? snap.data() : {};
    let ok = PLATFORM_FEE.attendeeFirstFree && listedFee > 0 && b.attendeeWaiverUsed !== true;
    if (ok && b.attendeeReservation) {
      const r = b.attendeeReservation;
      const live = r.expiresAt && r.expiresAt.toMillis() > Date.now();
      if (live && r.eventId !== eventId) ok = false;
    }
    if (ok && reserve) {
      tx.set(benefitRef, {
        attendeeReservation: {
          eventId,
          expiresAt: Timestamp.fromMillis(Date.now() + PLATFORM_FEE.reservationMinutes * 60 * 1000),
        },
      }, { merge: true });
    }
    return ok;
  });

  const platformFeeMoney = waived
    ? Money.zero(region.currencyCode)
    : listedFeeMoney;

  // Tax comes from configurable rules in config/tax/countries/{code}. If
  // no rule is configured the engine returns zero and flags the record
  // for review rather than inventing a rate.
  const hostSnap = await db.collection("users").doc(ev.creatorUid || "_").get();
  const hostData = hostSnap.exists ? hostSnap.data() : {};
  const priced = await taxEngine.priceBooking({
    ticketPrice,
    platformFee: platformFeeMoney,
    countryCode: region.countryCode,
    hostRegistered: Boolean(hostData.taxRegistered),
    hostTaxId: hostData.taxId || null,
    placeOfSupply: ev.state || ev.stateOrEmirate || null,
  });

  return {
    eventTitle: ev.title || "",
    hostUid: ev.creatorUid || "",

    // ── Currency-explicit fields — use these ──
    region,
    countryCode: region.countryCode,
    currencyCode: region.currencyCode,
    currencyExponent: region.currencyExponent,
    ticketPriceMinor: ticketPrice.minor,
    platformFeeMinor: platformFeeMoney.minor,
    taxMinor: priced.platformFeeTaxMinor + priced.ticketTaxMinor,
    totalMinor: priced.attendeeTotalMinor,
    hostNetPayableMinor: priced.hostNetPayableMinor,
    taxSnapshots: priced.taxSnapshots,
    requiresTaxReview: priced.requiresTaxReview,

    // ── Legacy major-unit fields, so nothing that reads them breaks ──
    eventPrice,
    listedFee,
    platformFee: platformFeeMoney.major,
    total: priced.attendeeTotal.major,

    waived,
    ratePercent: PLATFORM_FEE.ratePercent,
  };
}

// Gives the waiver back when a booking that used it is fully refunded
// (event cancelled by the host). Not called when an attendee leaves on
// their own — that path already charges a cancellation fee.
async function restoreAttendeeWaiver(userId, bookingId) {
  try {
    const ref = db.collection("feeBenefits").doc(userId);
    await db.runTransaction(async (tx) => {
      const snap = await tx.get(ref);
      if (snap.exists && snap.data().attendeeWaiverBookingId === bookingId) {
        tx.update(ref, {
          attendeeWaiverUsed: false,
          attendeeWaiverBookingId: FieldValue.delete(),
          attendeeWaiverEventId: FieldValue.delete(),
          attendeeWaiverUsedAt: FieldValue.delete(),
        });
      }
    });
  } catch (e) {
    logger.error(`[FeeBenefit] Could not restore waiver for ${userId}`, e);
  }
}

exports.getPricingQuote = onCall({ region: REGION, cpu: 0.25 }, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "User must be logged in.");
  }
  const { eventId } = request.data || {};
  if (!eventId || typeof eventId !== "string") {
    throw new HttpsError("invalid-argument", "eventId is required.");
  }
  const q = await quoteAttendeeFee(request.auth.uid, eventId, false);
  return {
    // Currency-explicit — the payment screen renders from these.
    countryCode: q.countryCode,
    currencyCode: q.currencyCode,
    currencyExponent: q.currencyExponent,
    ticketPriceMinor: q.ticketPriceMinor,
    platformFeeMinor: q.platformFeeMinor,
    taxMinor: q.taxMinor,
    totalMinor: q.totalMinor,

    // Legacy major-unit fields, so the current client build keeps working
    // while the new one rolls out.
    eventPrice: q.eventPrice,
    listedFee: q.listedFee,
    platformFee: q.platformFee,
    total: q.total,
    waived: q.waived,
    ratePercent: q.ratePercent,
  };
});

exports.createOrder = onCall({
  region: REGION,
  cpu: 0.25,
  secrets: [
    "RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY",
    "STRIPE_SECRET_KEY_AE", "STRIPE_PUBLISHABLE_KEY_AE",
  ],
}, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "User must be logged in to create an order.");
  }

  // `amount`, `currency` and any gateway hint sent by the client are all
  // ignored on purpose: every one of them is recomputed here from the
  // event document. A modified APK can change what it sends and change
  // nothing about what it is charged.
  const { receipt, notes: clientNotes } = request.data || {};
  const eventId = request.data.eventId || (clientNotes && clientNotes.eventId);
  if (!eventId || typeof eventId !== "string") {
    throw new HttpsError("invalid-argument", "eventId is required.");
  }

  const uid = request.auth.uid;
  const quote = await quoteAttendeeFee(uid, eventId, true);
  const region = quote.region;

  // Cross-border paid booking is not enabled. Charging an Indian card in
  // AED needs a server-calculated conversion with the rate recorded,
  // plus FX and merchant approval that is not in place. Refuse rather
  // than quietly convert.
  const payerSnap = await db.collection("users").doc(uid).get();
  const payerData = payerSnap.exists ? payerSnap.data() : {};

  // ── Market gate ─────────────────────────────────────────────────────────
  //
  // Refuses when the EVENT is in a free-only market, or when the PAYER's
  // account runs under one. quoteAttendeeFee above already refuses the
  // first case; this repeats the check because createOrder is the function
  // that actually moves money, and it must not depend on a caller upstream
  // having validated anything.
  const moneyCheck = regionConfig.assertMoneyAllowed({
    market: regionConfig.marketForUser(payerData),
    eventRegion: region,
  });
  if (!moneyCheck.ok) {
    logger.warn("[Market] Order refused", {
      uid, eventId, eventCountry: region.countryCode, reason: moneyCheck.message,
    });
    throw new HttpsError(moneyCheck.code, moneyCheck.message);
  }

  const payerRegion = regionConfig.regionForHostPayout(payerData);
  if (payerRegion.countryCode !== region.countryCode) {
    throw new HttpsError(
      "failed-precondition",
      `Paid bookings for events in ${region.countryName} are currently ` +
        `available to ${region.countryName} accounts only.`
    );
  }

  const total = Money.fromMinor(quote.totalMinor, region.currencyCode);

  try {
    const order = await gatewayRouter.createOrder({
      amount: total,
      region,
      receipt: receipt || `rcptid_${Date.now()}`,
      notes: {
        eventId,
        eventTitle: String(quote.eventTitle).slice(0, 200),
        userId: uid,
        hostUid: quote.hostUid,
        // Everything below is written BY THE SERVER and read back at
        // verification time, so the client never restates it.
        countryCode: region.countryCode,
        currencyCode: region.currencyCode,
        ticketPriceMinor: String(quote.ticketPriceMinor),
        platformFeeMinor: String(quote.platformFeeMinor),
        taxMinor: String(quote.taxMinor),
        totalMinor: String(quote.totalMinor),
        waiverApplied: String(quote.waived),
        fromApproval: String(!!clientNotes && clientNotes.fromApproval === "true"),
      },
    });

    logger.info("Order created successfully", {
      orderId: order.orderId,
      gateway: order.gateway,
      currency: order.currencyCode,
      waived: quote.waived,
    });

    return {
      gateway: order.gateway,            // 'razorpay' | 'stripe'
      orderId: order.orderId,
      clientSecret: order.clientSecret,  // Stripe only; null for Razorpay
      publishableKey: order.publishableKey,
      amount: order.amountMinor,
      amountMinor: order.amountMinor,
      currency: order.currencyCode,
      currencyCode: order.currencyCode,
      countryCode: region.countryCode,
    };
  } catch (error) {
    logger.error("Error creating Razorpay order", {
      message: error.message,
      statusCode: error.statusCode,
      description: error.error?.description || error.description,
    });
    const detailMsg = error.error?.description || error.message || "Unknown Razorpay error";
    throw new HttpsError("internal", `Failed to create Razorpay order: ${detailMsg}`);
  }
});

exports.verifyPayment = onCall({
  region: REGION,
  cpu: 0.25,
  secrets: [
    "RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY",
    "STRIPE_SECRET_KEY_AE", "STRIPE_PUBLISHABLE_KEY_AE",
  ],
}, async (request) => {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "User must be logged in to verify payment.");
  }

  const {
    razorpay_payment_id, razorpay_order_id, razorpay_signature,
    paymentIntentId,
    paymentMethod, fromApproval,
  } = request.data;

  // Either a full Razorpay triplet (India) or a Stripe payment intent
  // (UAE). The router below validates whichever one arrived; a request
  // carrying neither cannot be verified at all.
  const hasRazorpayParams =
    Boolean(razorpay_payment_id && razorpay_order_id && razorpay_signature);
  if (!hasRazorpayParams && !paymentIntentId) {
    throw new HttpsError("invalid-argument", "Missing payment verification parameters.");
  }

  const uid = request.auth.uid;
  let userName = request.auth.token.name || request.auth.token.email?.split("@")[0] || "User";

  // Which gateway handled this is decided by the EVENT, not the client.
  let region = regionConfig.FALLBACK_REGION;
  if (request.data.eventId) {
    const evSnap = await db.collection("events").doc(request.data.eventId).get();
    if (evSnap.exists) region = regionConfig.regionForEvent(evSnap.data());
  } else if (request.data.paymentIntentId) {
    // A Stripe payment intent carries no Razorpay ids, so it implies AE.
    region = regionConfig.REGIONS.AE;
  }

  // Signature check (constant-time), provider fetch and status check all
  // happen inside the router. `verified.paid` is the PROVIDER's answer,
  // never the client's claim.
  const verified = await gatewayRouter.verifyPayment({
    region,
    payload: request.data,
  });

  if (!verified.paid) {
    throw new HttpsError("failed-precondition", "The payment did not complete.");
  }

  // Event, host and amounts come from the PROVIDER's own order metadata
  // (written by createOrder), not from the request, so they cannot be
  // altered by the client after paying.
  const notes = verified.notes || {};
  if (!notes.eventId || notes.userId !== uid) {
    throw new HttpsError("permission-denied", "This payment does not belong to this account.");
  }

  const eventId = notes.eventId;
  const eventTitle = notes.eventTitle || "Unknown Event";
  const hostUid = notes.hostUid;
  const waiverApplied = notes.waiverApplied === "true";

  // Re-resolve the region from the order's own metadata and confirm the
  // provider charged the currency we asked for. A mismatch means
  // something is badly wrong — fail rather than write a booking.
  region = regionConfig.regionByCode(notes.countryCode) || region;
  if (verified.currencyCode !== region.currencyCode) {
    logger.error("[Payment] Currency mismatch at verification", {
      charged: verified.currencyCode,
      expected: region.currencyCode,
      eventId,
    });
    throw new HttpsError("internal", "Payment currency did not match the event.");
  }

  const cur = region.currencyCode;
  const totalMoney = Money.fromMinor(verified.amountMinor, cur);
  const platformFeeMoney = Money.fromMinor(
    parseInt(notes.platformFeeMinor || "0", 10) || 0, cur);
  const taxMoney = Money.fromMinor(
    parseInt(notes.taxMinor || "0", 10) || 0, cur);
  const amountMoney = Money.fromMinor(
    parseInt(notes.ticketPriceMinor || "0", 10) || 0, cur);

  // Legacy major-unit names, so the rest of this function and every
  // existing reader keep working unchanged.
  const totalAmount = totalMoney.major;
  const platformFee = platformFeeMoney.major;
  const amount = amountMoney.major;

  try {
    const userDoc = await db.collection("users").doc(uid).get();
    if (userDoc.exists) {
      const data = userDoc.data();
      userName = data.displayName || data.fullName || data.name || userName;
    }

    const newBookingRef = db.collection("bookings").doc();
    const eventRef = db.collection("events").doc(eventId);
    const paymentRef = eventRef.collection("attendeePayments").doc(uid);
    const userRef = db.collection("users").doc(uid);
    // Keyed on the provider's own payment id, whichever provider it is,
    // so a retried verification is idempotent on both rails.
    const globalPaymentRef =
      db.collection("payment").doc(verified.providerPaymentId);
    const benefitRef = db.collection("feeBenefits").doc(uid);

    const alreadyProcessed = await db.runTransaction(async (tx) => {
      // Reads first (Firestore requires it), then all writes.
      const paySnap = await tx.get(paymentRef);
      const benefitSnap = await tx.get(benefitRef);

      if (paySnap.exists && paySnap.data().status === "paid") return true;

      tx.set(newBookingRef, {
        eventId, eventTitle, userId: uid, userName, hostUid,
        amount, platformFee, totalAmount, waiverApplied,
        status: "confirmed",
        paymentMethod: verified.method || paymentMethod || "Unknown",
        transactionId: verified.providerPaymentId,
        createdAt: FieldValue.serverTimestamp(),
        confirmedAt: FieldValue.serverTimestamp(),

        // Every financial record carries its own country, currency and
        // exact minor-unit amounts, so no later reader has to guess what
        // a bare number means.
        countryCode: region.countryCode,
        currencyCode: cur,
        currencyExponent: region.currencyExponent,
        amountMinor: amountMoney.minor,
        platformFeeMinor: platformFeeMoney.minor,
        taxAmountMinor: taxMoney.minor,
        totalAmountMinor: totalMoney.minor,
        hostNetPayableMinor:
          amountMoney.minus(platformFeeMoney).floorAtZero.minor,
        paymentGateway: region.gateway,
        paymentStatus: "paid",
        providerOrderId: verified.providerOrderId,
      });

      const eventUpdates = { attendeeUids: FieldValue.arrayUnion(uid) };
      if (fromApproval) {
        eventUpdates.approvedPendingPaymentUids = FieldValue.arrayRemove(uid);
      }
      tx.update(eventRef, eventUpdates);

      tx.set(paymentRef, {
        status: "paid", userName,
        transactionId: verified.providerPaymentId,
        paymentMethod: verified.method || paymentMethod || "Unknown",
        amount: totalAmount,
        amountMinor: totalMoney.minor,
        currencyCode: cur,
        countryCode: region.countryCode,
        paidAt: FieldValue.serverTimestamp(), eventId,
      }, { merge: true });

      tx.set(userRef, { eventsAttended: FieldValue.increment(1) }, { merge: true });

      tx.set(globalPaymentRef, {
        amount: totalAmount,
        createdAt: FieldValue.serverTimestamp(),
        currency: cur, currencyCode: cur,
        countryCode: region.countryCode,
        amountMinor: totalMoney.minor,
        paymentGateway: region.gateway,
        eventId: eventId, orderId: verified.providerOrderId,
        paymentId: verified.providerPaymentId,
        paymentMethod: verified.method || paymentMethod || "Unknown",
        status: "Success", uid: uid, username: userName, verified: true,
      });

      if (waiverApplied) {
        const used = benefitSnap.exists && benefitSnap.data().attendeeWaiverUsed === true;
        if (used) {
          logger.warn(`[FeeBenefit] Waiver already used for ${uid}; booking ${newBookingRef.id} was charged without a fee.`);
        } else {
          tx.set(benefitRef, {
            attendeeWaiverUsed: true,
            attendeeWaiverUsedAt: FieldValue.serverTimestamp(),
            attendeeWaiverBookingId: newBookingRef.id,
            attendeeWaiverEventId: eventId,
            attendeeReservation: FieldValue.delete(),
          }, { merge: true });
        }
      }
      return false;
    });

    if (alreadyProcessed) {
      logger.info("Payment already processed by webhook. Skipping duplicate write.");
      return { success: true, message: "Payment already verified by webhook." };
    }
    return { success: true, message: "Payment verified and booking confirmed." };
  } catch (error) {
    logger.error("Failed to process booking after payment validation", error);
    throw new HttpsError("internal", "Payment was verified but failed to write booking to database.");
  }
});

exports.razorpayWebhook = onRequest(
  { region: REGION, cpu: 0.25, secrets: ["RAZORPAY_WEBHOOK_SECRET"] },
  async (req, res) => {
    const webhookSecret = process.env.RAZORPAY_WEBHOOK_SECRET;

    if (webhookSecret) {
      const signature = req.headers["x-razorpay-signature"];
      if (!signature) return res.status(400).send("No signature found");
      const expectedSignature = crypto.createHmac("sha256", webhookSecret).update(req.rawBody).digest("hex");
      if (expectedSignature !== signature) {
        logger.error("Webhook signature verification failed");
        return res.status(400).send("Invalid signature");
      }
    } else {
      logger.warn("RAZORPAY_WEBHOOK_SECRET not set. Proceeding without signature verification (NOT RECOMMENDED for production).");
    }

    try {
      const event = req.body;

      if (event.event === "order.paid") {
        const order = event.payload.order.entity;
        const payment = event.payload.payment.entity;
        const { notes } = order;

        if (!notes || !notes.eventId || !notes.userId) {
          logger.info("Ignored webhook: missing notes");
          return res.status(200).send("Ignored, missing notes");
        }

        const existingPaymentRef = await db.collection("events").doc(notes.eventId)
          .collection("attendeePayments").doc(notes.userId).get();

        if (existingPaymentRef.exists && existingPaymentRef.data().status === "paid") {
          logger.info("Payment already processed by client");
          return res.status(200).send("Already processed");
        }

        logger.info("Processing webhook for order.paid", { orderId: order.id, userId: notes.userId });

        let resolvedUserName = "User";
        try {
          const userDoc = await db.collection("users").doc(notes.userId).get();
          if (userDoc.exists) {
            const data = userDoc.data();
            resolvedUserName = data.displayName || data.fullName || data.name || "User";
          }
        } catch (_) {}

        const platformFee = parseFloat(notes.platformFee || "0") || 0;
        const totalAmount = order.amount / 100;
        // notes.eventPrice is the ticket price. (order.amount is the total
        // charged, fee included, so it must not be used as the ticket price.)
        const eventPrice = notes.eventPrice
          ? parseFloat(notes.eventPrice)
          : Number((totalAmount - platformFee).toFixed(2));
        const waiverApplied = notes.waiverApplied === "true";

        const bookingData = {
          eventId: notes.eventId,
          eventTitle: notes.eventTitle || "Unknown Event",
          userId: notes.userId, userName: resolvedUserName, hostUid: notes.hostUid,
          amount: eventPrice,
          platformFee,
          totalAmount,
          waiverApplied,
          status: "confirmed",
          paymentMethod: payment.method || "Unknown",
          transactionId: payment.id,
          createdAt: FieldValue.serverTimestamp(),
          confirmedAt: FieldValue.serverTimestamp(),
        };

        const newBookingRef = db.collection("bookings").doc();
        const eventRef = db.collection("events").doc(notes.eventId);
        const paymentRef = eventRef.collection("attendeePayments").doc(notes.userId);
        const userRef = db.collection("users").doc(notes.userId);
        const globalPaymentRef = db.collection("payment").doc(payment.id);
        const benefitRef = db.collection("feeBenefits").doc(notes.userId);

        await db.runTransaction(async (tx) => {
          const paySnap = await tx.get(paymentRef);
          const benefitSnap = await tx.get(benefitRef);
          if (paySnap.exists && paySnap.data().status === "paid") return;

          tx.set(newBookingRef, bookingData);

          const eventUpdates = { attendeeUids: FieldValue.arrayUnion(notes.userId) };
          if (notes.fromApproval === "true") {
            eventUpdates.approvedPendingPaymentUids = FieldValue.arrayRemove(notes.userId);
          }
          tx.update(eventRef, eventUpdates);

          tx.set(paymentRef, {
            status: "paid", userName: resolvedUserName, transactionId: payment.id,
            paymentMethod: payment.method || "Unknown", amount: bookingData.totalAmount,
            paidAt: FieldValue.serverTimestamp(), eventId: notes.eventId,
          }, { merge: true });

          tx.update(userRef, { eventsAttended: FieldValue.increment(1) });

          tx.set(globalPaymentRef, {
            amount: bookingData.totalAmount,
            createdAt: FieldValue.serverTimestamp(),
            currency: "INR", eventId: notes.eventId, orderId: order.id,
            paymentId: payment.id, paymentMethod: payment.method || "Unknown",
            status: "Success", uid: notes.userId, username: resolvedUserName, verified: true,
          });

          if (waiverApplied) {
            const used = benefitSnap.exists && benefitSnap.data().attendeeWaiverUsed === true;
            if (used) {
              logger.warn(`[FeeBenefit] Waiver already used for ${notes.userId}; booking ${newBookingRef.id} was charged without a fee.`);
            } else {
              tx.set(benefitRef, {
                attendeeWaiverUsed: true,
                attendeeWaiverUsedAt: FieldValue.serverTimestamp(),
                attendeeWaiverBookingId: newBookingRef.id,
                attendeeWaiverEventId: notes.eventId,
                attendeeReservation: FieldValue.delete(),
              }, { merge: true });
            }
          }
        });
        logger.info("Webhook processed payment successfully", { orderId: order.id });
      }

      return res.status(200).send("OK");
    } catch (error) {
      logger.error("Error processing webhook", error);
      return res.status(500).send("Internal Server Error");
    }
  }
);

function encryptField(plainText) {
  if (!plainText) return null;
  const key = Buffer.from((process.env.PAYOUT_ENCRYPTION_KEY || "").trim(), "hex");
  if (key.length !== 32) {
    throw new Error("PAYOUT_ENCRYPTION_KEY is not configured or not 32 bytes.");
  }
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv("aes-256-gcm", key, iv);
  const encrypted = Buffer.concat([cipher.update(String(plainText), "utf8"), cipher.final()]);
  const authTag = cipher.getAuthTag();
  return Buffer.concat([iv, authTag, encrypted]).toString("base64");
}

function decryptField(encoded) {
  if (!encoded) return null;
  const key = Buffer.from((process.env.PAYOUT_ENCRYPTION_KEY || "").trim(), "hex");
  const data = Buffer.from(encoded, "base64");
  const iv = data.subarray(0, 12);
  const authTag = data.subarray(12, 28);
  const encrypted = data.subarray(28);
  const decipher = crypto.createDecipheriv("aes-256-gcm", key, iv);
  decipher.setAuthTag(authTag);
  const decrypted = Buffer.concat([decipher.update(encrypted), decipher.final()]);
  return decrypted.toString("utf8");
}

exports.savePayoutDetails = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

    const uid = request.auth.uid;

    // ── Free-only market gate ─────────────────────────────────────────────
    //
    // A free-only market never moves money, so there is nothing to pay out
    // and no reason to hold a host's bank details. Collecting them "just in
    // case" would mean storing account identifiers that serve no purpose.
    //
    // Gated on the ACCOUNT's market, not on the payout country: an
    // India-market host may still legitimately nominate a UAE bank account,
    // and that path is unchanged.
    const accountSnap = await db.collection("users").doc(uid).get();
    const accountMarket = regionConfig.marketForUser(
      accountSnap.exists ? accountSnap.data() : {}
    );
    if (regionConfig.isFreeOnlyMarket(accountMarket)) {
      throw new HttpsError(
        "failed-precondition",
        `TheyDi runs as a free platform in ${accountMarket.countryName}, so ` +
          "hosts are not paid out and no bank details are needed.",
      );
    }

    // The payout country comes from the request but is validated against
    // the supported list, so a client cannot invent a third country to
    // sidestep either rail's rules. Omitted country falls back to India,
    // which keeps every existing Indian client build working unchanged.
    const region =
      regionConfig.regionByCode(request.data.countryCode) ||
      regionConfig.FALLBACK_REGION;

    // Full re-validation server-side. The Flutter validators are a
    // convenience; this is the one that counts. Rejects an IFSC sent for
    // a UAE host, a UPI id for a UAE host, a bad IBAN checksum, and so on.
    let clean;
    try {
      clean = regionConfig.validatePayoutPayload(request.data, region);
    } catch (validationErr) {
      throw new HttpsError("invalid-argument", validationErr.message);
    }

    let payoutDoc;
    try {
      const isUpi = clean.payoutMethod === "upi";
      payoutDoc = {
        payoutMethod: clean.payoutMethod,
        countryCode: region.countryCode,
        payoutCurrency: region.currencyCode,
        name: clean.name || null,
        bankName: clean.bankName || null,

        // Account identifiers are encrypted at rest. Which fields exist
        // depends on the rail: IFSC + account number in India, IBAN +
        // optional SWIFT in the UAE. The other set is explicitly null so
        // a stale value from a previous country can never linger.
        upiId: isUpi ? encryptField(clean.upiId) : null,
        accountNumber: clean.accountNumber
          ? encryptField(clean.accountNumber) : null,
        ifsc: clean.ifsc ? encryptField(clean.ifsc) : null,
        iban: clean.iban ? encryptField(clean.iban) : null,
        swiftBic: clean.swiftBic ? encryptField(clean.swiftBic) : null,

        // Tax registration is optional in both jurisdictions — not every
        // host is GST or VAT registered, and the platform must not assume
        // they are.
        taxId: clean.gstin || clean.trn || null,
        taxRegistered: Boolean(clean.gstin || clean.trn),

        updatedAt: FieldValue.serverTimestamp(),
      };
    } catch (encErr) {
      logger.error("[Payout] Encryption failed:", encErr);
      throw new HttpsError("internal", "Failed to secure payout details.");
    }

    try {
      await db.collection("users").doc(uid)
        .collection("private").doc("payoutDetails")
        .set(payoutDoc, { merge: true });

      await db.collection("users").doc(uid).set({
        payoutSetupCompleted: true,
        payoutMode: clean.payoutMethod,
        payoutCountryCode: region.countryCode,
        payoutCurrency: region.currencyCode,
        taxRegistered: payoutDoc.taxRegistered,

        // Saving bank details is NOT the same as being able to receive
        // money. The provider still has to verify the beneficiary, so
        // this stays 'pending_verification' until a provider webhook
        // says otherwise. Never set payoutReady true from here.
        payoutKycStatus: "pending_verification",
        payoutReady: false,
      }, { merge: true });

      // If an event already ended and its payout was parked as
      // "blocked_no_details", it can move to "pending" now that details exist.
      try {
        const blocked = await db.collection("payouts")
          .where("hostUid", "==", uid)
          .where("status", "==", "blocked_no_details")
          .get();
        if (!blocked.empty) {
          const unblock = db.batch();
          blocked.docs.forEach((d) =>
            unblock.update(d.ref, {
              // Details exist, but eligibility is still the provider's
              // call. 'awaiting_kyc' is a holding state, not 'pending'.
              status: "awaiting_kyc",
              payoutDetailsAvailable: true,
              countryCode: region.countryCode,
              payoutCurrency: region.currencyCode,
            }));
          await unblock.commit();
        }
      } catch (unblockErr) {
        logger.error("[Payout] Could not unblock waiting payouts:", unblockErr);
      }

      logger.info(`[Payout] Saved payout details for UID: ${uid} (method: ${clean.payoutMethod}, country: ${region.countryCode})`);
      return { success: true };
    } catch (e) {
      logger.error("[Payout] Failed to save payout details:", e);
      throw new HttpsError("internal", "Failed to save payout details.");
    }
  }
);

exports.saveContactDetails = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

    const uid = request.auth.uid;
    const { mobile } = request.data;
    if (!mobile || !mobile.trim()) {
      throw new HttpsError("invalid-argument", "Missing mobile number.");
    }

    let encryptedMobile;
    try {
      encryptedMobile = encryptField(mobile.trim());
    } catch (encErr) {
      logger.error("[Contact] Encryption failed:", encErr);
      throw new HttpsError("internal", "Failed to secure contact details.");
    }

    try {
      await db.collection("users").doc(uid)
        .collection("private").doc("contactDetails")
        .set({ mobile: encryptedMobile, updatedAt: FieldValue.serverTimestamp() }, { merge: true });

      logger.info(`[Contact] Saved mobile number for UID: ${uid}`);
      return { success: true };
    } catch (e) {
      logger.error("[Contact] Failed to save contact details:", e);
      throw new HttpsError("internal", "Failed to save contact details.");
    }
  }
);

exports.getMyContactDetails = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");
    const uid = request.auth.uid;

    const doc = await db.collection("users").doc(uid)
      .collection("private").doc("contactDetails").get();
    if (!doc.exists) return { exists: false, mobile: null };

    try {
      return { exists: true, mobile: decryptField(doc.data().mobile) };
    } catch (decErr) {
      logger.error("[Contact] Decryption failed:", decErr);
      throw new HttpsError("internal", "Failed to read contact details.");
    }
  }
);

exports.getContactDetailsForAdmin = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

    const callerDoc = await db.collection("users").doc(request.auth.uid).get();
    if (!callerDoc.exists || callerDoc.data().isAdmin !== true) {
      throw new HttpsError("permission-denied", "Admin access required.");
    }

    const { targetUid } = request.data;
    if (!targetUid) throw new HttpsError("invalid-argument", "Missing targetUid.");

    const doc = await db.collection("users").doc(targetUid)
      .collection("private").doc("contactDetails").get();
    if (!doc.exists) {
      throw new HttpsError("not-found", "No contact details on file for this user.");
    }

    try {
      return { mobile: decryptField(doc.data().mobile) };
    } catch (decErr) {
      logger.error("[Contact] Admin decryption failed:", decErr);
      throw new HttpsError("internal", "Failed to read contact details.");
    }
  }
);

exports.getPayoutDetailsForAdmin = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

    const callerDoc = await db.collection("users").doc(request.auth.uid).get();
    if (!callerDoc.exists || callerDoc.data().isAdmin !== true) {
      throw new HttpsError("permission-denied", "Admin access required.");
    }

    const { hostUid } = request.data;
    if (!hostUid) throw new HttpsError("invalid-argument", "Missing hostUid.");

    const payoutDoc = await db.collection("users").doc(hostUid)
      .collection("private").doc("payoutDetails").get();

    if (!payoutDoc.exists) {
      throw new HttpsError("not-found", "No payout details on file for this host.");
    }

    const data = payoutDoc.data();
    try {
      return {
        payoutMethod: data.payoutMethod,
        name: data.name,
        bankName: data.bankName || null,
        upiId: decryptField(data.upiId),
        accountNumber: decryptField(data.accountNumber),
        ifsc: decryptField(data.ifsc),
      };
    } catch (decErr) {
      logger.error("[Payout] Decryption failed:", decErr);
      throw new HttpsError("internal", "Failed to read payout details.");
    }
  }
);

exports.getMyPayoutDetailsMasked = onCall(
  { region: REGION, secrets: ["PAYOUT_ENCRYPTION_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");
    const uid = request.auth.uid;

    const doc = await db.collection("users").doc(uid)
      .collection("private").doc("payoutDetails").get();
    if (!doc.exists) return { exists: false };

    const data = doc.data();
    const mask = (encrypted) => {
      if (!encrypted) return null;
      try {
        const full = decryptField(encrypted);
        return full.length > 4 ? "•".repeat(full.length - 4) + full.slice(-4) : full;
      } catch (e) {
        logger.error("[Payout] Mask decrypt failed:", e);
        return null;
      }
    };

    return {
      exists: true,
      payoutMethod: data.payoutMethod,
      name: data.name,
      bankName: data.bankName || null,
      accountNumberMasked: mask(data.accountNumber),
      ifscMasked: mask(data.ifsc),
      upiIdMasked: mask(data.upiId),
    };
  }
);

exports.markPayoutCompleted = onCall({ region: REGION }, async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

  const callerDoc = await db.collection("users").doc(request.auth.uid).get();
  if (!callerDoc.exists || callerDoc.data().isAdmin !== true) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }

  const { payoutId, paymentReference } = request.data;
  if (!payoutId || !paymentReference || !paymentReference.trim()) {
    throw new HttpsError("invalid-argument", "Missing payoutId or paymentReference.");
  }

  const payoutRef = db.collection("payouts").doc(payoutId);
  const payoutDoc = await payoutRef.get();
  if (!payoutDoc.exists) throw new HttpsError("not-found", "Payout not found.");
  if (payoutDoc.data().status === "completed") {
    throw new HttpsError("failed-precondition", "Payout already marked completed.");
  }

  const bookingIds = payoutDoc.data().bookingIds || [];

  const batch = db.batch();
  batch.update(payoutRef, {
    status: "completed",
    completedAt: FieldValue.serverTimestamp(),
    completedBy: request.auth.uid,
    paymentReference: paymentReference.trim(),
  });
  for (const bookingId of bookingIds) {
    batch.update(db.collection("bookings").doc(bookingId), {
      payoutStatus: "completed",
    });
  }
  await batch.commit();

  logger.info(`[Payout] Marked payout ${payoutId} completed by admin ${request.auth.uid}`);
  return { success: true };
});

/**
 * processEventCompletion (internal helper)
 * Creates a payouts/{id} doc summarizing what a host is owed once their
 * event ends, and tags each covered booking with payoutId + payoutStatus.
 * Does NOT transfer money — no payout provider is wired up. A human (admin)
 * is responsible for actually transferring funds and calling
 * markPayoutCompleted afterward.
 */
async function processEventCompletion(eventId) {
  if (!eventId) {
    throw new HttpsError("invalid-argument", "Event ID required.");
  }

  logger.info(`[EventCompletion] Processing completion for event: ${eventId}`);

  const eventDoc = await db.collection("events").doc(eventId).get();
  if (!eventDoc.exists) {
    throw new HttpsError("not-found", "Event not found.");
  }

  const eventData = eventDoc.data();

  // =========================================================
  // 1. NEVER process a cancelled event
  // =========================================================
  if (eventData.status === "cancelled") {
    logger.info(`[EventCompletion] Event ${eventId} is cancelled. Skipping completion and payout.`);
    return { success: true, skipped: true, reason: "cancelled", bookingsProcessed: 0, totalPending: 0 };
  }

  // =========================================================
  // 2. Idempotency guard
  // =========================================================
  if (eventData.payoutProcessed === true) {
    logger.info(`[EventCompletion] Event ${eventId} already processed, skipping.`);
    return { success: true, skipped: true, reason: "already_processed", bookingsProcessed: 0, totalPending: 0 };
  }

  const hostUid = eventData.creatorUid;
  const hostDoc = await db.collection("users").doc(hostUid).get();
  const hostData = hostDoc.data() || {};

  // =========================================================
  // 3. Get confirmed bookings
  //    NOTE: We deliberately do NOT gate this on eventData.isFree or
  //    eventData.price. Those fields describe how the event was *listed*,
  //    not what actually changed hands. The only source of truth for
  //    whether a host is owed money is the bookings that were actually
  //    paid for via Razorpay (bData.totalAmount / bData.amount below).
  //    This also protects against isFree/price ever disagreeing with
  //    each other due to a bug elsewhere in event creation.
  // =========================================================
  const allBookingsSnap = await db.collection("bookings").where("eventId", "==", eventId).get();
  const confirmedBookings = allBookingsSnap.docs.filter((d) => d.data().status === "confirmed");
  const unpaidBookings = confirmedBookings.filter((d) => !["completed"].includes(d.data().payoutStatus));
  const attendeeUids = eventData.attendeeUids || [];

  let totalPending = 0;
  let bookingsProcessed = 0;
  const eligibleBookingIds = [];

  for (const doc of unpaidBookings) {
    const bData = doc.data();

    if (!attendeeUids.includes(bData.userId)) {
      logger.info(`[EventCompletion] Skipping booking ${doc.id} — user no longer in attendee list.`);
      continue;
    }

    const baseAmount = bData.amount !== undefined
      ? Number(bData.amount)
      : Number(bData.totalAmount || 0) - Number(bData.platformFee || 0);

    const payoutAmount = Number(baseAmount.toFixed(2));

    if (payoutAmount > 0) {
      totalPending += payoutAmount;
      bookingsProcessed++;
      eligibleBookingIds.push(doc.id);
    }
  }

  totalPending = Number(totalPending.toFixed(2));

  const hasBookings = confirmedBookings.length > 0;
  const hasPayout = totalPending > 0 && eligibleBookingIds.length > 0;

  logger.info(
    `[EventCompletion] Event ${eventId}: hasBookings=${hasBookings}, ` +
    `eligibleBookings=${eligibleBookingIds.length}, totalPending=${totalPending}, hasPayout=${hasPayout}`
  );

  // =========================================================
  // 4. Create payout ONLY when actual money is owed
  // =========================================================
  let payoutId = null;

  if (hasPayout) {
    // ── Check whether the host has set up bank/UPI details ──
    const payoutDetailsDoc = await db.collection("users").doc(hostUid)
      .collection("private").doc("payoutDetails").get();
    const payoutDetailsData = payoutDetailsDoc.exists ? payoutDetailsDoc.data() : {};
    const hasPayoutDetails = payoutDetailsDoc.exists && !!payoutDetailsData.payoutMethod;

    // A payout settles in the EVENT's currency, through the rails of the
    // host's own payout country. There is no conversion step anywhere in
    // this path, and there must never be one added without an explicitly
    // recorded rate.
    const payoutRegion = regionConfig.regionForEvent(eventData);
    const hostRegion = regionConfig.regionForHostPayout({
      ...(hostDoc.exists ? hostDoc.data() : {}),
      payoutCountryCode: payoutDetailsData.countryCode,
    });

    // Saving bank details is not the same as being cleared to receive
    // money. Only a provider verification may set payoutReady, so a host
    // who has merely typed an IBAN in is held, not paid.
    const hostIsVerified = hostDoc.exists && hostDoc.data().payoutReady === true;

    // A host registered to settle in one country cannot be paid for an
    // event priced in another. Flag it for an admin rather than guess.
    const currencyMismatch =
      hasPayoutDetails && hostRegion.currencyCode !== payoutRegion.currencyCode;

    let payoutStatus;
    if (!hasPayoutDetails) {
      payoutStatus = "blocked_no_details";
    } else if (currencyMismatch) {
      payoutStatus = "blocked_currency_mismatch";
    } else if (!hostIsVerified) {
      payoutStatus = "awaiting_kyc";
    } else {
      payoutStatus = "pending";
    }

    if (!hasPayoutDetails) {
      logger.warn(
        `[EventCompletion] Host ${hostUid} has NO payout details but is owed ` +
        `${payoutRegion.currencyCode} ${totalPending} for event ${eventId}. ` +
        `Creating payout with status "blocked_no_details" and alerting admin.`
      );
    }
    if (currencyMismatch) {
      logger.error(
        `[EventCompletion] Currency mismatch for host ${hostUid}: event settles ` +
        `in ${payoutRegion.currencyCode} but host is set up for ` +
        `${hostRegion.currencyCode}. Payout held for admin review.`
      );
    }

    const totalMoney = Money.fromMajor(totalPending, payoutRegion.currencyCode);

    const payoutRef = await db.collection("payouts").add({
      hostUid,
      eventId,
      eventTitle: eventData.title || "Unknown Event",
      bookingIds: eligibleBookingIds,
      totalAmount: totalPending,

      // Currency-explicit, so an admin report never sums INR with AED.
      totalAmountMinor: totalMoney.minor,
      currencyCode: payoutRegion.currencyCode,
      currencyExponent: payoutRegion.currencyExponent,
      countryCode: payoutRegion.countryCode,
      hostCountryCode: hostRegion.countryCode,
      paymentGateway: payoutRegion.gateway,

      status: payoutStatus,
      payoutDetailsAvailable: hasPayoutDetails,
      hostVerified: hostIsVerified,
      createdAt: FieldValue.serverTimestamp(),
      completedAt: null,
      completedBy: null,
      paymentReference: null,
    });

    // If details are missing, create an admin alert and notify the host
    if (!hasPayoutDetails) {
      await db.collection("admin_alerts").add({
        type: "payout_no_details",
        message: `Host ${hostUid} is owed ${payoutRegion.currencyCode} ${totalPending} for event "${eventData.title || eventId}" but has not set up bank/UPI details.`,
        hostUid,
        eventId,
        payoutId: payoutRef.id,
        createdAt: FieldValue.serverTimestamp(),
        resolved: false,
      });

      // Notify the host to add their payout details
      await db.collection("users").doc(hostUid).collection("notifications").add({
        title: "⚠️ Payout details missing",
        body: `Your event "${eventData.title || "your event"}" has ended and you're owed ${payoutRegion.currencyCode} ${totalPending.toFixed(0)}, but you haven't set up your bank/UPI details yet. Please add them in your Host Dashboard so we can transfer your earnings.`,
        type: "system",
        eventId,
        createdAt: FieldValue.serverTimestamp(),
        isRead: false,
      });
    }

    payoutId = payoutRef.id;

    const bookingBatch = db.batch();
    for (const bookingId of eligibleBookingIds) {
      bookingBatch.update(db.collection("bookings").doc(bookingId), {
        payoutId,
        payoutStatus: "pending",
      });
    }
    await bookingBatch.commit();

    logger.info(`[EventCompletion] Created payout ${payoutId} for ${payoutRegion.currencyCode} ${totalPending} for event ${eventId}`);
  } else {
    logger.info(`[EventCompletion] No payout created for event ${eventId}.`);
  }

  // =========================================================
  // 5. Mark event completed
  // =========================================================
  await eventDoc.ref.update({
    status: "completed",
    payoutProcessed: true,
    completedAt: FieldValue.serverTimestamp(),
  });

  // =========================================================
  // 6. Send emails / notifications — three cases only, all driven
  //    by real booking data (hasBookings / hasPayout), never by
  //    eventData.isFree or eventData.price.
  // =========================================================
  try {
    const transporter = getTransporter();

    if (transporter) {
      const eventTitle = eventData.title || "Your Event";
      const hostName = eventData.creatorName || hostData.displayName || "Host";

      if (hostDoc.exists && hostDoc.data()?.email) {
        const hostEmail = hostDoc.data().email;

        let hostBody;
        let hostNotificationBody;

        // Host-facing amounts are quoted in the event's own settlement
        // currency, never converted. Events with no currency recorded are
        // pre-UAE INR events.
        const payoutCurrency =
          regionConfig.regionForEvent(eventData).currencyCode;

        if (!hasBookings) {
          // No one booked — free or paid, doesn't matter, nothing to pay out.
          hostBody = `
            <h2 style="color:#000000;font-size:20px;font-weight:600;margin:0 0 16px 0;">Hello ${hostName},</h2>
            <p style="color:#4B5563;font-size:15px;line-height:24px;margin:0 0 30px 0;">
              Your event "${eventTitle}" has ended.
              <br><br>
              Unfortunately, no one booked this event, so there are no earnings or payout associated with it.
              <br><br>
              Thank you for hosting on TheyDi!
            </p>
          `;
          hostNotificationBody = `"${eventTitle}" has ended with no bookings.`;
        } else if (hasPayout && hasPayoutDetails) {
          // Real money is owed and host has bank/UPI set up.
          hostBody = `
            <h2 style="color:#000000;font-size:20px;font-weight:600;margin:0 0 16px 0;">Hello ${hostName},</h2>
            <p style="color:#4B5563;font-size:15px;line-height:24px;margin:0 0 30px 0;">
              Your event "${eventTitle}" has been successfully completed.
              <br><br>
              Your payout of ${payoutCurrency} ${totalPending.toFixed(0)} is being reviewed and will be transferred to your registered bank/UPI account manually by our team.
              <br><br>
              Thank you for hosting on TheyDi!
            </p>
          `;
          hostNotificationBody = `"${eventTitle}" is now marked as completed. Payout of ${payoutCurrency} ${totalPending.toFixed(0)} pending.`;
        } else if (hasPayout && !hasPayoutDetails) {
          // Real money is owed but host hasn't set up bank/UPI.
          hostBody = `
            <h2 style="color:#000000;font-size:20px;font-weight:600;margin:0 0 16px 0;">Hello ${hostName},</h2>
            <p style="color:#4B5563;font-size:15px;line-height:24px;margin:0 0 30px 0;">
              Your event "${eventTitle}" has been successfully completed.
              <br><br>
              You've earned ${payoutCurrency} ${totalPending.toFixed(0)} from this event, but we don't have your bank or UPI details on file yet. Please open the TheyDi app, go to your Host Dashboard, and add your payout details so we can transfer your earnings.
              <br><br>
              Thank you for hosting on TheyDi!
            </p>
          `;
          hostNotificationBody = `"${eventTitle}" is completed. You're owed ${payoutCurrency} ${totalPending.toFixed(0)} — please add your bank/UPI details to receive your payout.`;
        } else {
          // Bookings exist (free RSVPs, or paid bookings that net to ₹0) but nothing is owed.
          hostBody = `
            <h2 style="color:#000000;font-size:20px;font-weight:600;margin:0 0 16px 0;">Hello ${hostName},</h2>
            <p style="color:#4B5563;font-size:15px;line-height:24px;margin:0 0 30px 0;">
              Your event "${eventTitle}" has been successfully completed.
              <br><br>
              Thank you for hosting on TheyDi!
            </p>
          `;
          hostNotificationBody = `"${eventTitle}" is now marked as completed.`;
        }

        await transporter.sendMail({
          from: `"TheyDi" <${process.env.GMAIL_USER}>`,
          to: hostEmail,
          subject: `✅ Event Completed — ${eventTitle}`,
          html: getBaseEmailHtml(`✅ Event Completed — ${eventTitle}`, hostBody),
        });

        await db.collection("users").doc(hostUid).collection("notifications").add({
          title: "✅ Event completed",
          body: hostNotificationBody,
          type: "system",
          eventId,
          createdAt: FieldValue.serverTimestamp(),
          isRead: false,
        });
      }

      // Attendee emails — unchanged, never mentioned payouts anyway.
      for (const uid of attendeeUids) {
        const userDoc = await db.collection("users").doc(uid).get();
        if (userDoc.exists && userDoc.data()?.email) {
          const attendeeName = userDoc.data().displayName || "there";
          const attendeeEmail = userDoc.data().email;

          const attendeeBody = `
            <h2 style="color:#000000;font-size:20px;font-weight:600;margin:0 0 16px 0;">Hello ${attendeeName},</h2>
            <p style="color:#4B5563;font-size:15px;line-height:24px;margin:0 0 30px 0;">
              "${eventTitle}" hosted by ${hostName} has ended.
              <br><br>
              Thank you for being there! We hope you had a wonderful experience.
              <br><br>
              If you enjoyed the event, consider leaving a review for the host on TheyDi.
            </p>
          `;

          await transporter.sendMail({
            from: `"TheyDi" <${process.env.GMAIL_USER}>`,
            to: attendeeEmail,
            subject: `🙌 "${eventTitle}" has ended`,
            html: getBaseEmailHtml(`🙌 "${eventTitle}" has ended`, attendeeBody),
          });

          await db.collection("users").doc(uid).collection("notifications").add({
            title: "Event ended",
            body: `Hope you enjoyed "${eventTitle}"!`,
            type: "system",
            eventId,
            createdAt: FieldValue.serverTimestamp(),
            isRead: false,
          });
        }
      }
    }
  } catch (err) {
    logger.error("[EventCompletion] Error sending completion emails:", err);
  }

  return { success: true, bookingsProcessed, totalPending, hasPayout };
}

const processPayoutForEventId = processEventCompletion;

const MAX_OTP_ATTEMPTS = 5;

exports.sendOtp = onCall({ region: REGION }, async (request) => {
  try {
    const { email } = request.data || {};
    if (!email) throw new HttpsError("invalid-argument", "Email is required");
    const emailTrimmed = email.trim().toLowerCase();

    try {
      await admin.auth().getUserByEmail(emailTrimmed);
    } catch {
      throw new HttpsError("not-found", "No account found with this email");
    }

    const transporter = getTransporter();
    if (!transporter) {
      throw new HttpsError("internal", "Email service is not configured.");
    }

    const otp = Math.floor(100000 + Math.random() * 900000).toString();
    const expiresAt = new Date(Date.now() + 10 * 60 * 1000);

    await db.collection("password_reset_otps").doc(emailTrimmed).set({
      email: emailTrimmed, otp, expiresAt, verified: false, attempts: 0,
    });

    const emailBody = `
      <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello there,</h2>
      <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0;">
        Here is your secure verification code. Please use this to complete your current action in the TheyDi app. This code will expire in 10 minutes.
      </p>
      <table border="0" cellpadding="0" cellspacing="0" width="100%" style="background-color: #F9FAFB; border-radius: 12px; border: 1px solid #E5E7EB;">
        <tr>
          <td align="center" style="padding: 24px;">
            <h1 style="color: #10B981; font-size: 38px; font-weight: 700; margin: 0; letter-spacing: 12px; font-family: monospace;">${otp}</h1>
          </td>
        </tr>
      </table>
      <p style="color: #9CA3AF; font-size: 13px; line-height: 20px; margin: 30px 0 0 0; text-align: center;">
        If you didn't request this email, please ignore it or contact TheyDi support immediately if you feel your account is at risk.
      </p>
    `;
    const html = getBaseEmailHtml("Your TheyDi Verification Code", emailBody);

    await transporter.sendMail({
      from: `"TheyDi" <${process.env.GMAIL_USER}>`,
      to: emailTrimmed, subject: "Password Reset OTP",
      text: `Your OTP is ${otp}. Valid for 10 mins.`, html: html,
    });

    return { success: true, message: "OTP sent" };
  } catch (error) {
    logger.error("Error sending OTP", error);
    if (error instanceof HttpsError) throw error;
    throw new HttpsError("internal", error.message || "Error sending OTP");
  }
});

exports.verifyOtp = onCall({ region: REGION }, async (request) => {
  try {
    const { email, otp } = request.data || {};
    if (!email || !otp) throw new HttpsError("invalid-argument", "Missing fields");

    const emailTrimmed = email.trim().toLowerCase();
    const docRef = db.collection("password_reset_otps").doc(emailTrimmed);
    const doc = await docRef.get();
    if (!doc.exists) throw new HttpsError("not-found", "No active OTP request");

    const data = doc.data();
    if (data.expiresAt.toDate() < new Date()) {
      throw new HttpsError("deadline-exceeded", "OTP expired");
    }
    if ((data.attempts || 0) >= MAX_OTP_ATTEMPTS) {
      throw new HttpsError("resource-exhausted", "Too many attempts. Please request a new OTP.");
    }
    if (data.otp !== otp.trim()) {
      await docRef.update({ attempts: FieldValue.increment(1) });
      throw new HttpsError("invalid-argument", "Invalid OTP");
    }

    const verifiedExpiresAt = new Date(Date.now() + 5 * 60 * 1000);
    await docRef.update({ verified: true, verifiedExpiresAt });

    return { success: true, message: "OTP verified" };
  } catch (error) {
    logger.error("Error verifying OTP", error);
    if (error instanceof HttpsError) throw error;
    throw new HttpsError("internal", error.message || "Error verifying OTP");
  }
});

exports.resetPassword = onCall({ region: REGION }, async (request) => {
  try {
    const { email, password } = request.data || {};
    if (!email || !password) throw new HttpsError("invalid-argument", "Missing fields");

    const emailTrimmed = email.trim().toLowerCase();
    const docRef = db.collection("password_reset_otps").doc(emailTrimmed);
    const doc = await docRef.get();
    if (!doc.exists) throw new HttpsError("not-found", "Session not found");

    const data = doc.data();
    if (!data.verified || data.verifiedExpiresAt.toDate() < new Date()) {
      await db.collection("password_reset_logs").add({
        email: emailTrimmed, resetAt: FieldValue.serverTimestamp(),
        success: false, reason: "Verification expired or invalid",
      });
      throw new HttpsError("failed-precondition", "Verification expired or invalid");
    }

    const user = await admin.auth().getUserByEmail(emailTrimmed);
    await admin.auth().updateUser(user.uid, { password });

    await db.collection("password_reset_logs").add({
      email: emailTrimmed, resetAt: FieldValue.serverTimestamp(), success: true,
    });

    await docRef.delete();
    return { success: true, message: "Password updated" };
  } catch (error) {
    logger.error("Error resetting password", error);
    if (error instanceof HttpsError) throw error;
    throw new HttpsError("internal", error.message || "Error resetting password");
  }
});

exports.sendSignupOtpEmail = onCall({ region: REGION }, async (request) => {
  try {
    const { toEmail, toName, otp } = request.data;
    if (!toEmail || !otp) throw new HttpsError("invalid-argument", "Missing email or OTP");

    const transporter = getTransporter();
    if (!transporter) throw new HttpsError("internal", "Email service not configured.");

    const emailBody = `
      <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello ${toName || 'there'},</h2>
      <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0;">
        Here is your verification code to complete your TheyDi registration. This code will expire in 10 minutes.
      </p>
      <table border="0" cellpadding="0" cellspacing="0" width="100%" style="background-color: #F9FAFB; border-radius: 12px; border: 1px solid #E5E7EB;">
        <tr>
          <td align="center" style="padding: 24px;">
            <h1 style="color: #10B981; font-size: 38px; font-weight: 700; margin: 0; letter-spacing: 12px; font-family: monospace;">${otp}</h1>
          </td>
        </tr>
      </table>
    `;
    const html = getBaseEmailHtml("Your TheyDi Verification Code", emailBody);

    await transporter.sendMail({
      from: `"TheyDi" <${process.env.GMAIL_USER}>`,
      to: toEmail, subject: "TheyDi Registration OTP",
      text: `Your OTP is ${otp}.`, html: html,
    });
    return { success: true };
  } catch (e) {
    logger.error("sendSignupOtpEmail failed", e);
    throw new HttpsError("internal", e.message);
  }
});

exports.sendSystemNotificationEmail = onCall({ region: REGION }, async (request) => {
  try {
    const { toEmail, toName, title, message } = request.data;
    if (!toEmail || !message) throw new HttpsError("invalid-argument", "Missing fields");

    const transporter = getTransporter();
    if (!transporter) throw new HttpsError("internal", "Email service not configured.");

    let cleanMessage = message.replace(new RegExp(`^Hi ${toName},?\\s*\\n*`, 'i'), '');

    const emailBody = `
      <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello ${toName || 'there'},</h2>
      <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0; white-space: pre-wrap;">
        ${cleanMessage}
      </p>
    `;
    const html = getBaseEmailHtml(title || "TheyDi Notification", emailBody);

    await transporter.sendMail({
      from: `"TheyDi" <${process.env.GMAIL_USER}>`,
      to: toEmail, subject: title || "New Notification from TheyDi",
      text: cleanMessage, html: html,
    });
    return { success: true };
  } catch (e) {
    logger.error("sendSystemNotificationEmail failed", e);
    throw new HttpsError("internal", e.message);
  }
});

exports.processAutomaticPayouts = onSchedule(
  "every 4 hours",
  async (event) => {
    logger.info("[Cron] Starting processAutomaticPayouts...");

    const db = admin.firestore();
    const now = admin.firestore.Timestamp.now();

    try {
      // Only ONE where() here on purpose: combining payoutProcessed == false
      // with an endTime range needs a composite index, and without it this
      // query fails and nothing ever gets a payout. The "has it ended yet?"
      // check is done in code below instead.
      const eventsSnap = await db
        .collection("events")
        .where("payoutProcessed", "==", false)
        .get();

      if (eventsSnap.empty) {
        logger.info("[Cron] No completed events awaiting payout.");
        return;
      }

      logger.info(
        `[Cron] Found ${eventsSnap.size} events awaiting automatic payout.`
      );

      for (const doc of eventsSnap.docs) {
        try {
          const eventData = doc.data();

          // Not finished yet — check again on the next run.
          if (!eventData.endTime || eventData.endTime.toMillis() > now.toMillis()) {
            continue;
          }

          // NEVER process cancelled events
          if (eventData.status === "cancelled") {
            logger.info(
              `[Cron] Skipping cancelled event ${doc.id}.`
            );
            continue;
          }

          await processPayoutForEventId(doc.id);
        } catch (e) {
          logger.error(
            `[Cron] Failed to process payout for event ${doc.id}:`,
            e
          );
        }
      }
    } catch (e) {
      logger.error("[Cron] Error querying events:", e);
    }

    logger.info("[Cron] Finished processAutomaticPayouts.");
  }
);

exports.cancelEventAndRefund = onCall({ region: REGION, secrets: ["RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY"] }, async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Must be logged in.");

  const { eventId } = request.data;
  if (!eventId) throw new HttpsError("invalid-argument", "Missing eventId.");

  const db = admin.firestore();
  const eventRef = db.collection("events").doc(eventId);
  const eventDoc = await eventRef.get();

  if (!eventDoc.exists) throw new HttpsError("not-found", "Event not found.");

  const eventData = eventDoc.data();
  if (eventData.creatorUid !== request.auth.uid) {
    throw new HttpsError("permission-denied", "Only the host can cancel this event.");
  }
  if (eventData.status === "cancelled") {
    throw new HttpsError("failed-precondition", "Event is already cancelled.");
  }

  if (eventData.dateTime) {
    let eventTime;
    if (eventData.dateTime.toDate) {
      eventTime = eventData.dateTime.toDate().getTime();
    } else {
      eventTime = new Date(eventData.dateTime).getTime();
    }
    const now = Date.now();
    const hoursDifference = (eventTime - now) / (1000 * 60 * 60);
    if (hoursDifference < 48) {
      throw new HttpsError("failed-precondition", "Events can only be cancelled at least 48 hours before the start time.");
    }
  }

  const razorpay = getRazorpay();
  const transporter = getTransporter();

  const bookingsSnap = await db.collection("bookings")
    .where("eventId", "==", eventId)
    .where("status", "==", "confirmed")
    .get();

  let refundCount = 0;

  for (const bookingDoc of bookingsSnap.docs) {
    const bData = bookingDoc.data();
    const transactionId = bData.transactionId;
    const isPaidBooking = bData.totalAmount > 0 && transactionId;

    // A refund goes out in the currency the money came in. Bookings
    // written before currencyCode existed are INR, which is correct.
    const bookingCurrency = bData.currencyCode || "INR";

    if (isPaidBooking && razorpay) {
      try {
        await razorpay.payments.refund(transactionId, {
          speed: "normal",
          notes: { reason: "Event cancelled by host", bookingId: bookingDoc.id },
        });

        await bookingDoc.ref.update({ status: "refunded" });
        await restoreAttendeeWaiver(bData.userId, bookingDoc.id);
        refundCount++;

        const userDoc = await db.collection("users").doc(bData.userId).get();
        if (userDoc.exists && userDoc.data().email && transporter) {
          const attendeeName = userDoc.data().displayName || "there";
          const attendeeEmail = userDoc.data().email;

          const refundBody = `
            <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello ${attendeeName},</h2>
            <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0; white-space: pre-wrap;">The event "${eventData.title}" was cancelled by the host.\n\nA full refund of ${bookingCurrency} ${bData.totalAmount.toFixed(0)} has been initiated and will reflect in your original payment method in 5-7 business days.</p>
          `;

          await transporter.sendMail({
            from: `"TheyDi" <${process.env.GMAIL_USER}>`,
            to: attendeeEmail,
            subject: `Event Cancelled & Refund Initiated — ${eventData.title}`,
            html: getBaseEmailHtml(`Event Cancelled & Refund Initiated`, refundBody),
          });

          await db.collection("users").doc(bData.userId).collection("notifications").add({
            title: 'Refund Initiated',
            body: `"${eventData.title}" was cancelled. ${bookingCurrency} ${bData.totalAmount.toFixed(0)} is being refunded in full.`,
            type: 'system', eventId: eventId,
            createdAt: FieldValue.serverTimestamp(), isRead: false,
          });
        }
      } catch (err) {
        logger.error(`Refund failed for booking ${bookingDoc.id}`, err);
        await bookingDoc.ref.update({
          status: "refund_failed",
          refundFailureReason: err.message || "Razorpay refund API error",
        });
      }
    } else if (isPaidBooking && !razorpay) {
      logger.error(
        `[cancelEventAndRefund] Razorpay not configured — cannot refund paid booking ${bookingDoc.id} (${bookingCurrency} ${bData.totalAmount}) for event ${eventId}.`
      );

      await bookingDoc.ref.update({
        status: "refund_failed",
        refundFailureReason: "Razorpay not configured on server",
      });

      await db.collection("admin_alerts").add({
        type: "refund_config_error",
        message: `Razorpay not configured — booking ${bookingDoc.id} for event ${eventId} needs a manual refund of ${bookingCurrency} ${bData.totalAmount}.`,
        bookingId: bookingDoc.id, eventId,
        createdAt: FieldValue.serverTimestamp(), resolved: false,
      });
    } else {
      await bookingDoc.ref.update({ status: "cancelled" });

      const userDoc = await db.collection("users").doc(bData.userId).get();
      if (userDoc.exists && userDoc.data().email && transporter) {
        const attendeeName = userDoc.data().displayName || "there";
        const attendeeEmail = userDoc.data().email;
        const cancelBody = `
          <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello ${attendeeName},</h2>
          <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0; white-space: pre-wrap;">The event "${eventData.title}" has been cancelled by the host.</p>
        `;
        await transporter.sendMail({
          from: `"TheyDi" <${process.env.GMAIL_USER}>`,
          to: attendeeEmail,
          subject: `Event Cancelled — ${eventData.title}`,
          html: getBaseEmailHtml(`Event Cancelled`, cancelBody),
        });

        await db.collection("users").doc(bData.userId).collection("notifications").add({
          title: 'Event Cancelled',
          body: `"${eventData.title}" has been cancelled.`,
          type: 'system', eventId: eventId,
          createdAt: FieldValue.serverTimestamp(), isRead: false,
        });
      }
    }
  }

  await eventRef.update({ status: "cancelled" });
  return { success: true, refundsProcessed: refundCount };
});

exports.processRefund = onDocumentCreated({ document: "refunds/{refundId}", region: REGION, secrets: ["RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY"] }, async (event) => {
  const snapshot = event.data;
  if (!snapshot) return;

  const refundData = snapshot.data();
  if (refundData.status !== "pending") return;

  const razorpay = getRazorpay();
  const transporter = getTransporter();

  try {
    const bookingsSnap = await db.collection("bookings")
      .where("eventId", "==", refundData.eventId)
      .where("userId", "==", refundData.userId)
      .get();

    if (bookingsSnap.empty) {
      logger.error(`No booking found for refund ${event.params.refundId}`);
      await snapshot.ref.update({ status: "failed", error: "No booking found" });
      return;
    }

    const sortedDocs = bookingsSnap.docs.sort((a, b) => {
      const aTime = a.data().createdAt?.toMillis() || 0;
      const bTime = b.data().createdAt?.toMillis() || 0;
      return bTime - aTime;
    });

    const bookingDoc = sortedDocs[0];
    const bookingData = bookingDoc.data();
    const transactionId = bookingData.transactionId;

    if (transactionId && razorpay && refundData.refundAmount > 0) {
      const refundAmountPaise = Math.round(refundData.refundAmount * 100);
      await razorpay.payments.refund(transactionId, {
        amount: refundAmountPaise,
        speed: "normal",
        notes: { reason: "Attendee left event", refundId: event.params.refundId },
      });
    }

    await snapshot.ref.update({ status: "processed", processedAt: FieldValue.serverTimestamp() });
    await bookingDoc.ref.update({ status: "cancelled_by_attendee" });

    const userDoc = await db.collection("users").doc(refundData.userId).get();
    if (userDoc.exists && userDoc.data().email && transporter) {
      const attendeeName = userDoc.data().displayName || "there";
      const attendeeEmail = userDoc.data().email;

      const eventDoc = await db.collection("events").doc(refundData.eventId).get();
      const eventTitle = eventDoc.exists ? eventDoc.data().title : "the event";

      const refundBody = `
        <h2 style="color: #000000; font-size: 20px; font-weight: 600; margin: 0 0 16px 0;">Hello ${attendeeName},</h2>
        <p style="color: #4B5563; font-size: 15px; line-height: 24px; margin: 0 0 30px 0; white-space: pre-wrap;">You have successfully left "${eventTitle}".\n\nA partial refund of ${refundData.currencyCode || "INR"} ${refundData.refundAmount} (after a 10% cancellation fee) has been initiated and will reflect in your original payment method in 5-7 business days.</p>
      `;
      await transporter.sendMail({
        from: `"TheyDi" <${process.env.GMAIL_USER}>`,
        to: attendeeEmail,
        subject: `Event Cancellation & Refund — ${eventTitle}`,
        html: getBaseEmailHtml(`Event Cancellation & Refund`, refundBody),
      });
    }
  } catch (error) {
    logger.error(`Error processing refund ${event.params.refundId}:`, error);
    const errMsg = error.message || (error.error && error.error.description) || error.toString();
    await snapshot.ref.update({ status: "failed", error: errMsg });
  }
});

exports.sendPushOnNotification = onDocumentCreated(
  { document: "users/{uid}/notifications/{notifId}", region: REGION },
  async (event) => {
    const snapshot = event.data;
    if (!snapshot) return;

    const data = snapshot.data();
    const uid = event.params.uid;

    try {
      const userDoc = await db.collection("users").doc(uid).get();
      const token = userDoc.exists ? userDoc.data().fcmToken : null;

      if (!token) {
        logger.info(`[Push] No fcmToken for user ${uid}, skipping push.`);
        return;
      }

      const response = await admin.messaging().send({
        token,
        notification: {
          title: data.title || "TheyDi",
          body: data.body || "",
          imageUrl: data.imageUrl || undefined,
        },
        data: {
          type: data.type || "",
          title: data.title || "",   // ← add
          body: data.body || "",  
          eventId: data.eventId || "",
          fromUid: data.fromUid || "",
          circleId: data.circleId || "",
          chatId: data.chatId || "",
          imageUrl: data.imageUrl || "",
        },
        android: {
          priority: "high",
          notification: {
            channelId: "high_importance_channel",
            imageUrl: data.imageUrl || undefined,
          },
        },
      });

      logger.info(`[Push] Sent to user ${uid}: ${response}`);
    } catch (err) {
      logger.error(`[Push] Failed to send push to user ${uid}:`, err);

      if (err.code === "messaging/registration-token-not-registered") {
        await db.collection("users").doc(uid).update({
          fcmToken: FieldValue.delete(),
        }).catch((cleanupErr) => {
          logger.error(`[Push] Failed to clear stale token for ${uid}:`, cleanupErr);
        });
      }
    }
  }
);
// ══════════════════════════════════════════════════════════════════════════
// REFERRAL CREDIT SYSTEM
// Added as append-block so existing functions stay untouched.
//
// Collections used:
//   referrals/{inviteeUid}           — one doc per referred user
//   users/{uid}/referralStats/stats  — referrer's counter + credit balance
//   creditTransactions/{id}          — append-only ledger
//
// Reward per 5-member milestone:
//   Normal : up to 5   (1 % of sum of referred-user booking amounts)
//   Women  : up to 10  (2 % of sum of referred-user booking amounts)
//
// CURRENCY: a credit ledger is denominated in ONE currency — the
// referrer's own account currency — and is recorded on the stats doc as
// `currencyCode`. An AED credit can never be redeemed against an INR
// booking, or the reverse: there is no approved conversion mechanism, so
// the redemption is refused rather than converted. The caps above are
// therefore per-currency amounts, not rupees specifically.
// ⚠️ TODO(product): the AED caps are currently the same numbers as the
// INR ones, which is almost certainly not the intended value. Set them
// per-currency before UAE launch.
//
// A milestone key (e.g. "normal_1", "women_2") is stored in
// rewardedMilestones[] and is NEVER rewarded twice.
// ══════════════════════════════════════════════════════════════════════════

const REFERRAL_MILESTONE_SIZE  = 5;
const NORMAL_MAX_REWARD        = 5;    // ₹ cap per 5-normal milestone (₹1 per referral)
const NORMAL_REWARD_RATE_PCT   = 1;    // 1 % of booking sum → max ₹5 per milestone
const WOMEN_MAX_REWARD         = 10;   // ₹ cap per 5-women milestone (₹2 per referral)
const WOMEN_REWARD_RATE_PCT    = 2;    // 2 % of booking sum → max ₹10 per milestone

function _calcReward(bookingAmounts, type) {
  const sum  = bookingAmounts.reduce((a, b) => a + (Number(b) || 0), 0);
  const rate = type === "women" ? WOMEN_REWARD_RATE_PCT  : NORMAL_REWARD_RATE_PCT;
  const cap  = type === "women" ? WOMEN_MAX_REWARD        : NORMAL_MAX_REWARD;
  return Math.max(0, Number(Math.min(cap, (sum * rate) / 100).toFixed(2)));
}

// ── _buildAdminSummary — must be declared before getReferralAdmin ─────────
function _buildAdminSummary(records) {
  return {
    total:           records.length,
    eligible:        records.filter(r => r.status === "eligible").length,
    pending:         records.filter(r => r.status === "attributed").length,
    women:           records.filter(r => r.gender === "female").length,
    rewarded:        records.filter(r => r.rewardStatus === "rewarded").length,
    milestonesCount: new Set(
      records.filter(r => r.milestoneKey).map(r => r.milestoneKey)
    ).size,
  };
}

// ── Process milestones for a referrer ────────────────────────────────────
async function _processMilestones(referrerUid) {
  const statsRef = db.collection("users").doc(referrerUid)
    .collection("referralStats").doc("stats");

  // Fetch ALL eligible referrals for this referrer OUTSIDE the transaction
  // (Firestore transactions cannot run collection queries)
  let eligibleSnap;
  try {
    eligibleSnap = await db.collection("referrals")
      .where("referrerUid", "==", referrerUid)
      .where("status", "==", "eligible")
      .get();
  } catch (e) {
    logger.error("[Referral] eligibleSnap fetch failed:", e.message);
    throw e;
  }

  const allEligible = eligibleSnap.docs.map(d => ({ id: d.id, ...d.data() }));
  const totalEligible = allEligible.length;
  const womenEligible = allEligible.filter(
    r => (r.inviteeGender || "").toLowerCase() === "female"
  ).length;

  // Sort in memory — no Firestore composite index required
  const allSorted = [...allEligible].sort((a, b) =>
    (a.eligibleAt && a.eligibleAt.toMillis ? a.eligibleAt.toMillis() : 0) -
    (b.eligibleAt && b.eligibleAt.toMillis ? b.eligibleAt.toMillis() : 0));
  const womenSorted = allSorted.filter(
    r => (r.inviteeGender || "").toLowerCase() === "female"
  );

  const normalMilestonesEarned = Math.floor(totalEligible / REFERRAL_MILESTONE_SIZE);
  const womenMilestonesEarned  = Math.floor(womenEligible  / REFERRAL_MILESTONE_SIZE);

  // The referrer's own account country decides which currency their
  // credits are issued in.
  const referrerSnap = await db.collection("users").doc(referrerUid).get();
  const referrerCurrency = regionConfig
    .regionForHostPayout(referrerSnap.exists ? referrerSnap.data() : {})
    .currencyCode;

  return db.runTransaction(async (tx) => {
    const snap  = await tx.get(statsRef);
    const stats = snap.exists ? snap.data() : {
      totalEligible: 0, womenEligible: 0,
      creditBalance: 0, totalCreditEarned: 0, rewardedMilestones: [],
    };

    const rewardedMilestones = [...(stats.rewardedMilestones || [])];
    let creditBalance     = Number(stats.creditBalance     || 0);
    let totalCreditEarned = Number(stats.totalCreditEarned || 0);
    const newMilestones   = [];
    const notifications   = [];

    // Normal milestones
    for (let n = 1; n <= normalMilestonesEarned; n++) {
      const key = `normal_${n}`;
      if (rewardedMilestones.includes(key)) continue;

      const group   = allSorted.slice((n - 1) * REFERRAL_MILESTONE_SIZE, n * REFERRAL_MILESTONE_SIZE);
      const amounts = group.map(r => Number(r.firstBookingAmount) || 0);
      const reward  = _calcReward(amounts, "normal");
      const refUids = group.map(r => r.referredUid || r.id || "");

      creditBalance     += reward;
      totalCreditEarned += reward;
      rewardedMilestones.push(key);
      newMilestones.push({ key, reward });

      const ledgerRef = db.collection("creditTransactions").doc();
      tx.set(ledgerRef, {
        uid: referrerUid, type: "referral_reward",
        amount: reward, milestoneKey: key,
        relatedReferralUids: refUids,
        bookingAmounts: amounts,
        createdAt: FieldValue.serverTimestamp(),
      });

      for (const r of group) {
        const rId = r.referredUid || r.id;
        if (!rId) continue;
        tx.update(db.collection("referrals").doc(rId), {
          milestoneKey: key, rewardStatus: "rewarded",
          calculatedReward: Number((reward / REFERRAL_MILESTONE_SIZE).toFixed(2)),
          rewardedAt: FieldValue.serverTimestamp(),
        });
      }

      notifications.push({
        title: "🎉 Event Credit earned!",
        body: reward > 0
          ? `${n * REFERRAL_MILESTONE_SIZE} referrals! ₹${reward.toFixed(2)} Event Credit added.`
          : `${n * REFERRAL_MILESTONE_SIZE} referrals reached! Credit grows as friends book events.`,
        type: "referral_reward", creditAmount: reward, milestoneKey: key,
      });
    }

    // Women milestones
    for (let n = 1; n <= womenMilestonesEarned; n++) {
      const key = `women_${n}`;
      if (rewardedMilestones.includes(key)) continue;

      const group   = womenSorted.slice((n - 1) * REFERRAL_MILESTONE_SIZE, n * REFERRAL_MILESTONE_SIZE);
      const amounts = group.map(r => Number(r.firstBookingAmount) || 0);
      const reward  = _calcReward(amounts, "women");
      const refUids = group.map(r => r.referredUid || r.id || "");

      creditBalance     += reward;
      totalCreditEarned += reward;
      rewardedMilestones.push(key);
      newMilestones.push({ key, reward });

      const ledgerRef = db.collection("creditTransactions").doc();
      tx.set(ledgerRef, {
        uid: referrerUid, type: "referral_reward",
        amount: reward, milestoneKey: key,
        relatedReferralUids: refUids,
        bookingAmounts: amounts,
        createdAt: FieldValue.serverTimestamp(),
      });

      for (const r of group) {
        const rId = r.referredUid || r.id;
        if (!rId) continue;
        tx.update(db.collection("referrals").doc(rId), {
          milestoneKey: key, rewardStatus: "rewarded",
          calculatedReward: Number((reward / REFERRAL_MILESTONE_SIZE).toFixed(2)),
          rewardedAt: FieldValue.serverTimestamp(),
        });
      }

      notifications.push({
        title: "🌸 Women Referral Bonus!",
        body: reward > 0
          ? `${n * REFERRAL_MILESTONE_SIZE} women referred! ₹${reward.toFixed(2)} Event Credit added.`
          : `${n * REFERRAL_MILESTONE_SIZE} women referrals reached!`,
        type: "referral_reward", creditAmount: reward, milestoneKey: key,
      });
    }

    // Always sync counters
    tx.set(statsRef, {
      totalEligible, womenEligible,
      creditBalance:     Number(creditBalance.toFixed(2)),
      totalCreditEarned: Number(totalCreditEarned.toFixed(2)),
      rewardedMilestones,
      // The ledger's denomination. Set once from the referrer's account
      // country and never changed afterwards — a balance cannot be
      // re-denominated without converting money that was already issued.
      currencyCode: stats.currencyCode || referrerCurrency,
      lastUpdated: FieldValue.serverTimestamp(),
    }, { merge: true });

    return { newMilestones, notifications };
  });
}

// ── onBookingCreated — marks a referral eligible on first booking ─────────
exports.onBookingCreated = onDocumentCreated(
  { document: "bookings/{bookingId}", region: REGION },
  async (event) => {
    const booking = event.data && event.data.data();
    if (!booking || booking.status !== "confirmed") return;
    if (booking.paymentMethod === "event_credit") return; // avoid loops

    const inviteeUid = booking.userId;
    const bookingId  = event.params.bookingId;
    if (!inviteeUid) return;

    const referralRef  = db.collection("referrals").doc(inviteeUid);
    const referralSnap = await referralRef.get();
    if (!referralSnap.exists) return;

    const referral    = referralSnap.data();
    if (referral.status === "eligible") return; // already counted
    const referrerUid = referral.referrerUid;
    if (!referrerUid || referrerUid === inviteeUid) return;

    // Verify invitee still exists in Auth
    try { await admin.auth().getUser(inviteeUid); }
    catch (e) { logger.warn(`[Referral] Invitee ${inviteeUid} deleted.`); return; }

    // Get invitee gender
    const inviteeDoc = await db.collection("users").doc(inviteeUid).get();
    if (!inviteeDoc.exists) return;
    const gender = (inviteeDoc.data().gender || "").toLowerCase();
    const bookingAmount = Number(booking.totalAmount || booking.amount || 0);

    // Atomically mark eligible + store booking details
    let alreadyEligible = false;
    await db.runTransaction(async (tx) => {
      const rSnap = await tx.get(referralRef);
      if (!rSnap.exists || rSnap.data().status === "eligible") {
        alreadyEligible = true;
        return;
      }
      tx.update(referralRef, {
        status: "eligible",
        eligibleAt: FieldValue.serverTimestamp(),
        inviteeGender: gender || "unknown",
        firstBookingId: bookingId,
        firstBookingAmount: bookingAmount,
        rewardStatus: "pending",
      });
    });
    if (alreadyEligible) return;

    // Process milestones
    try {
      const { newMilestones, notifications } = await _processMilestones(referrerUid);
      for (const notif of notifications) {
        await db.collection("users").doc(referrerUid)
          .collection("notifications").add({
            ...notif, isRead: false,
            createdAt: FieldValue.serverTimestamp(),
          });
      }
      if (newMilestones.length > 0) {
        logger.info(`[Referral] Milestones for ${referrerUid}: ` +
          newMilestones.map(m => `${m.key}=₹${m.reward}`).join(", "));
      }
    } catch (e) {
      logger.error(`[Referral] Milestone error for ${referrerUid}:`, e);
    }
  }
);

// ── getReferralStats — callable, returns user's own referral dashboard ────
exports.getReferralStats = onCall({ region: REGION }, async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Must be signed in.");
  const uid = request.auth.uid;

  // No .orderBy() — avoids missing composite-index error; sort in memory
  const [statsSnap, referralsSnap, userSnap, creditTxSnap] = await Promise.all([
    db.collection("users").doc(uid).collection("referralStats").doc("stats").get(),
    db.collection("referrals").where("referrerUid", "==", uid).limit(50).get(),
    db.collection("users").doc(uid).get(),
    db.collection("creditTransactions").where("uid", "==", uid).limit(20).get(),
  ]);

  const stats = statsSnap.exists ? statsSnap.data() : {
    totalEligible: 0, womenEligible: 0, creditBalance: 0,
    totalCreditEarned: 0, rewardedMilestones: [],
  };

  const sortedRefs = [...referralsSnap.docs].sort((a, b) => {
    const aMs = a.data().attributedAt && a.data().attributedAt.toMillis ? a.data().attributedAt.toMillis() : 0;
    const bMs = b.data().attributedAt && b.data().attributedAt.toMillis ? b.data().attributedAt.toMillis() : 0;
    return bMs - aMs;
  });
  const sortedTx = [...creditTxSnap.docs].sort((a, b) => {
    const aMs = a.data().createdAt && a.data().createdAt.toMillis ? a.data().createdAt.toMillis() : 0;
    const bMs = b.data().createdAt && b.data().createdAt.toMillis ? b.data().createdAt.toMillis() : 0;
    return bMs - aMs;
  });

  // Enrich history with invitee names
  const history = [];
  for (const doc of sortedRefs) {
    const r = doc.data();
    let inviteeName = "Member";
    let inviteePhoto = "";
    try {
      const inv = await db.collection("users").doc(r.referredUid).get();
      if (inv.exists) {
        const d = inv.data();
        inviteeName  = d.displayName || d.fullName || d.name || "Member";
        inviteePhoto = d.profileImageUrl || d.photoUrl || "";
      }
    } catch (_) {}
    history.push({
      referredUid:        r.referredUid || "",
      inviteeName, inviteePhoto,
      status:             r.status || "attributed",
      gender:             r.inviteeGender || "unknown",
      attributedAt:       r.attributedAt && r.attributedAt.toMillis ? r.attributedAt.toMillis()  : 0,
      eligibleAt:         r.eligibleAt   && r.eligibleAt.toMillis   ? r.eligibleAt.toMillis()    : null,
      firstBookingAmount: r.firstBookingAmount || null,
      calculatedReward:   r.calculatedReward   || null,
      milestoneKey:       r.milestoneKey       || null,
      rewardStatus:       r.rewardStatus       || "pending",
    });
  }

  const creditHistory = sortedTx.map(doc => {
    const t = doc.data();
    return {
      txId:        doc.id,
      type:        t.type,
      amount:      t.amount || 0,
      milestoneKey: t.milestoneKey || null,
      bookingId:   t.bookingId || null,
      createdAt:   t.createdAt && t.createdAt.toMillis ? t.createdAt.toMillis() : 0,
    };
  });

  const totalEligible = stats.totalEligible || 0;
  const womenEligible = stats.womenEligible || 0;
  const normalProgress = totalEligible % REFERRAL_MILESTONE_SIZE;
  const womenProgress  = womenEligible  % REFERRAL_MILESTONE_SIZE;

  return {
    totalEligible, womenEligible,
    creditBalance:     Number((stats.creditBalance     || 0).toFixed(2)),
    totalCreditEarned: Number((stats.totalCreditEarned || 0).toFixed(2)),
    rewardedMilestones: stats.rewardedMilestones || [],
    referralCode: userSnap.exists ? (userSnap.data().referralCode || "") : "",
    history, creditHistory,
    normalProgress,
    womenProgress,
    normalRemainingToNext: REFERRAL_MILESTONE_SIZE - normalProgress,
    womenRemainingToNext:  REFERRAL_MILESTONE_SIZE - womenProgress,
    normalMilestoneSize: REFERRAL_MILESTONE_SIZE,
    normalMaxReward:     NORMAL_MAX_REWARD,
    womenMilestoneSize:  REFERRAL_MILESTONE_SIZE,
    womenMaxReward:      WOMEN_MAX_REWARD,
  };
});

// ── getPaymentQuoteWithCredit — quote + available credit info ─────────────
exports.getPaymentQuoteWithCredit = onCall({ region: REGION, cpu: 0.25 }, async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Must be signed in.");
  const uid = request.auth.uid;
  const { eventId } = request.data || {};
  if (!eventId) throw new HttpsError("invalid-argument", "eventId is required.");

  const q = await quoteAttendeeFee(uid, eventId, false);

  const statsSnap = await db.collection("users").doc(uid)
    .collection("referralStats").doc("stats").get();
  const statsData = statsSnap.exists ? statsSnap.data() : {};
  const creditBalance = statsData.creditBalance || 0;

  // Credits are denominated. A balance in one currency cannot pay for a
  // booking in another — there is no approved conversion — so the
  // redeemable amount is zero when they differ, and the client is told
  // why rather than silently seeing a credit that does not apply.
  const creditCurrency = (statsData.currencyCode || "INR").toUpperCase();
  const creditsRedeemable = creditCurrency === q.currencyCode;
  const maxCreditApplicable = creditsRedeemable
    ? Math.min(creditBalance, q.total)
    : 0;

  return {
    countryCode: q.countryCode,
    currencyCode: q.currencyCode,
    currencyExponent: q.currencyExponent,
    totalMinor: q.totalMinor,
    eventPrice: q.eventPrice, listedFee: q.listedFee,
    platformFee: q.platformFee, total: q.total,
    waived: q.waived, ratePercent: q.ratePercent,
    creditBalance, creditCurrency, creditsRedeemable,
    maxCreditApplicable,
    totalAfterCredit: Math.max(0, q.total - maxCreditApplicable),
  };
});

// ── createOrderWithCredit — Razorpay order with optional credit deduction ─
exports.createOrderWithCredit = onCall(
  { region: REGION, cpu: 0.25, secrets: ["RAZORPAY_KEY_ID", "RAZORPAY_SECRET_KEY"] },
  async (request) => {
    if (!request.auth) throw new HttpsError("unauthenticated", "Must be signed in.");
    const uid = request.auth.uid;
    const { eventId, applyCredit } = request.data || {};
    if (!eventId) throw new HttpsError("invalid-argument", "eventId is required.");

    const quote    = await quoteAttendeeFee(uid, eventId, true);
    const statsRef = db.collection("users").doc(uid)
      .collection("referralStats").doc("stats");

    let creditDeducted = 0;
    let remainingTotal = quote.total;

    if (applyCredit) {
      await db.runTransaction(async (tx) => {
        const snap    = await tx.get(statsRef);
        const data    = snap.exists ? snap.data() : {};
        const balance = data.creditBalance || 0;

        // Credits are denominated. Redeeming an AED balance against an
        // INR booking (or the reverse) would be an unrecorded currency
        // conversion, so it is refused outright rather than converted at
        // some implied rate.
        const creditCurrency = (data.currencyCode || "INR").toUpperCase();
        if (creditCurrency !== quote.currencyCode) {
          throw new HttpsError(
            "failed-precondition",
            `Your Event Credit is held in ${creditCurrency} and cannot be ` +
              `used for a booking priced in ${quote.currencyCode}.`
          );
        }

        creditDeducted = Math.min(balance, quote.total);
        remainingTotal = Math.max(0, quote.total - creditDeducted);
        if (creditDeducted > 0) {
          tx.set(statsRef, {
            creditBalance: balance - creditDeducted,
            currencyCode: creditCurrency,
            lastUpdated: FieldValue.serverTimestamp(),
          }, { merge: true });
        }
      });
    }

    // Helper: write a fully-credit-paid booking
    async function _writeCreditBooking() {
      const eventSnap = await db.collection("events").doc(eventId).get();
      if (!eventSnap.exists) throw new HttpsError("not-found", "Event not found.");
      const ev      = eventSnap.data();
      const userDoc = await db.collection("users").doc(uid).get();
      const userName = userDoc.exists
        ? (userDoc.data().displayName || userDoc.data().fullName || "User") : "User";
      const bookingRef = db.collection("bookings").doc();
      const batch      = db.batch();
      batch.set(bookingRef, {
        eventId, eventTitle: ev.title || "", userId: uid, userName,
        hostUid: ev.creatorUid || "", amount: quote.eventPrice,
        platformFee: quote.platformFee, totalAmount: quote.total,
        creditApplied: creditDeducted, status: "confirmed",
        paymentMethod: "event_credit", transactionId: `credit_${bookingRef.id}`,
        createdAt: FieldValue.serverTimestamp(), confirmedAt: FieldValue.serverTimestamp(),

        // Same currency-explicit shape as a gateway booking, so credit
        // bookings appear correctly in reports and refunds.
        countryCode: quote.countryCode,
        currencyCode: quote.currencyCode,
        currencyExponent: quote.currencyExponent,
        amountMinor: quote.ticketPriceMinor,
        platformFeeMinor: quote.platformFeeMinor,
        taxAmountMinor: quote.taxMinor,
        totalAmountMinor: quote.totalMinor,
        hostNetPayableMinor: quote.hostNetPayableMinor,
        paymentGateway: "event_credit",
        paymentStatus: "paid",
      });
      batch.update(db.collection("events").doc(eventId), { attendeeUids: FieldValue.arrayUnion(uid) });
      batch.set(db.collection("users").doc(uid), { eventsAttended: FieldValue.increment(1) }, { merge: true });
      await batch.commit();
      await db.collection("creditTransactions").add({
        uid, type: "credit_used", amount: -creditDeducted,
        currencyCode: quote.currencyCode,
        eventId, bookingId: bookingRef.id,
        createdAt: FieldValue.serverTimestamp(),
      });
      return bookingRef.id;
    }

    if (remainingTotal === 0 && creditDeducted > 0) {
      const bookingId = await _writeCreditBooking();
      return { fullyPaidByCredit: true, creditDeducted, bookingId };
    }

    const razorpay = getRazorpay();
    if (!razorpay) {
      if (creditDeducted > 0) {
        await statsRef.set({ creditBalance: FieldValue.increment(creditDeducted),
          lastUpdated: FieldValue.serverTimestamp() }, { merge: true });
      }
      throw new HttpsError("internal", "Razorpay is not configured.");
    }

    const amountPaise = Math.round(remainingTotal * 100);
    if (amountPaise < 100 && creditDeducted > 0) {
      const bookingId = await _writeCreditBooking();
      return { fullyPaidByCredit: true, creditDeducted, bookingId };
    }
    if (amountPaise < 100) {
      throw new HttpsError("invalid-argument", "Amount too small.");
    }

    try {
      const order = await razorpay.orders.create({
        amount: amountPaise, currency: "INR",
        receipt: `cr_${Date.now()}`,
        notes: {
          eventId, userId: uid, hostUid: quote.hostUid,
          eventPrice: String(quote.eventPrice), platformFee: String(quote.platformFee),
          totalAmount: String(quote.total), creditApplied: String(creditDeducted),
          waiverApplied: String(quote.waived), fromApproval: "false",
        },
      });
      if (creditDeducted > 0) {
        await db.collection("creditTransactions").add({
          uid, type: "credit_used", amount: -creditDeducted,
          eventId, orderId: order.id,
          createdAt: FieldValue.serverTimestamp(),
        });
      }
      return {
        fullyPaidByCredit: false, orderId: order.id,
        amount: order.amount, currency: order.currency,
        creditDeducted, remainingTotal,
      };
    } catch (e) {
      if (creditDeducted > 0) {
        await statsRef.set({ creditBalance: FieldValue.increment(creditDeducted),
          lastUpdated: FieldValue.serverTimestamp() }, { merge: true });
      }
      throw new HttpsError("internal", `Razorpay error: ${e.message}`);
    }
  }
);

// ── getReferralAdmin — admin-only, for /admin/referrals page ──────────────
// _buildAdminSummary is defined above this export (before it) so it is
// always in scope when this function body executes.
exports.getReferralAdmin = onCall({ region: REGION }, async (request) => {
  if (!request.auth) throw new HttpsError("unauthenticated", "Sign in required.");

  let callerDoc;
  try {
    callerDoc = await db.collection("users").doc(request.auth.uid).get();
  } catch (e) {
    logger.error("[ReferralAdmin] caller fetch failed:", e.message);
    throw new HttpsError("internal", "Could not verify admin role.");
  }
  if (!callerDoc.exists || callerDoc.data().isAdmin !== true) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }

  const reqLimit = Math.min(Number((request.data || {}).limit) || 200, 500);

  // No .orderBy() — avoids Firestore composite-index requirement
  let snap;
  try {
    snap = await db.collection("referrals").limit(reqLimit).get();
  } catch (e) {
    logger.error("[ReferralAdmin] referrals fetch failed:", e.message);
    throw new HttpsError("internal", `Firestore fetch failed: ${e.message}`);
  }

  if (snap.empty) {
    return { records: [], total: 0, hasMore: false, summary: _buildAdminSummary([]) };
  }

  // Batch-resolve user names
  const uids = new Set();
  snap.docs.forEach(d => {
    const r = d.data();
    if (r.referrerUid) uids.add(r.referrerUid);
    if (r.referredUid) uids.add(r.referredUid);
  });

  const userCache = {};
  await Promise.all([...uids].map(async uid => {
    try {
      const u = await db.collection("users").doc(uid).get();
      if (u.exists) {
        const d = u.data();
        userCache[uid] = { name: d.displayName || d.fullName || d.name || "Unknown" };
      }
    } catch (e) {
      logger.warn(`[ReferralAdmin] user ${uid} fetch failed:`, e.message);
    }
  }));

  const records = snap.docs.map(doc => {
    const r = doc.data();
    return {
      inviteeUid:         doc.id,
      referrerUid:        r.referrerUid || "",
      referrerName:       (userCache[r.referrerUid] || {}).name || "Unknown",
      referredUid:        r.referredUid || "",
      referredName:       (userCache[r.referredUid] || {}).name || "Unknown",
      referralCode:       r.referralCode || "",
      gender:             r.inviteeGender || "unknown",
      referralType:       (r.inviteeGender || "").toLowerCase() === "female" ? "women" : "normal",
      registeredAt:       r.attributedAt && r.attributedAt.toMillis ? r.attributedAt.toMillis() : 0,
      status:             r.status || "attributed",
      eligibleAt:         r.eligibleAt && r.eligibleAt.toMillis ? r.eligibleAt.toMillis() : null,
      firstBookingId:     r.firstBookingId     || null,
      firstBookingAmount: r.firstBookingAmount || null,
      calculatedReward:   r.calculatedReward   || null,
      milestoneKey:       r.milestoneKey       || null,
      rewardStatus:       r.rewardStatus       || "pending",
      rewardedAt:         r.rewardedAt && r.rewardedAt.toMillis ? r.rewardedAt.toMillis() : null,
    };
  }).sort((a, b) => b.registeredAt - a.registeredAt);

  let totalCreditIssued = 0;
  let totalCreditUsed   = 0;
  try {
    const txSnap = await db.collection("creditTransactions").get();
    txSnap.docs.forEach(d => {
      const t   = d.data();
      const amt = Number(t.amount || 0);
      if (t.type === "referral_reward") totalCreditIssued += amt;
      if (t.type === "credit_used")     totalCreditUsed   += Math.abs(amt);
    });
  } catch (e) {
    logger.warn("[ReferralAdmin] creditTransactions fetch failed:", e.message);
  }

  return {
    records,
    total:   records.length,
    hasMore: snap.size === reqLimit,
    summary: {
      ..._buildAdminSummary(records),
      totalCreditIssued: Number(totalCreditIssued.toFixed(2)),
      totalCreditUsed:   Number(totalCreditUsed.toFixed(2)),
    },
  };
});

// ══════════════════════════════════════════════════════════════════════════
// Self-heal: ensure every Firebase-Auth user has a Firestore profile
// ══════════════════════════════════════════════════════════════════════════

// Helper — creates a minimal Firestore profile from an Auth record if none
// exists yet. Returns true when a new document was created.
async function _ensureFirestoreProfile(user) {
  const docRef = db.collection("users").doc(user.uid);
  const snap = await docRef.get();
  if (snap.exists) return false;

  await docRef.set({
    uid:          user.uid,
    name:         user.displayName || "User",
    displayName:  user.displayName || "User",
    email:        user.email || "",
    phone:        user.phoneNumber || "",
    createdAt:    FieldValue.serverTimestamp(),
    eventsJoined: [],
    eventsHosted: [],
    city:         "",
    bio:          "",
    photoUrl:     user.photoURL || "",
    age:          null,
    gender:       "",
    interests:    [],
    isVerified:   false,
  });
  return true;
}

// ── 1. Blocking sign-in trigger ──────────────────────────────────────────
// Fires on EVERY sign-in (including returning sessions). If the Firestore
// profile is missing it creates one. Wrapped in try/catch so a transient
// Firestore error never blocks the user from signing in.
exports.ensureUserProfileOnSignIn = beforeUserSignedIn(
  { region: REGION },
  async (event) => {
    try {
      const user = event.data;
      const created = await _ensureFirestoreProfile(user);
      if (created) {
        logger.info(`[ensureUserProfileOnSignIn] Created missing profile for ${user.uid}`);
      }
    } catch (err) {
      // Log but do NOT throw — sign-in must not be blocked.
      logger.error("[ensureUserProfileOnSignIn] Non-fatal:", err.message);
    }
    // Returning nothing (or an empty object) lets sign-in proceed normally.
  },
);

// ── 2. One-time backfill callable ────────────────────────────────────────
// Call once from the Firebase console (or Flutter app) to create Firestore
// profiles for every Auth user that is currently missing one.
exports.backfillMissingUserProfiles = onCall(
  { region: REGION },
  async (request) => {
    let fixed = 0;
    let total = 0;
    let nextPageToken;

    do {
      const listResult = await admin.auth().listUsers(1000, nextPageToken);
      for (const user of listResult.users) {
        total++;
        try {
          const created = await _ensureFirestoreProfile(user);
          if (created) {
            fixed++;
            logger.info(`[backfill] Created profile for ${user.uid} (${user.email || "no-email"})`);
          }
        } catch (err) {
          logger.error(`[backfill] Failed for ${user.uid}:`, err.message);
        }
      }
      nextPageToken = listResult.pageToken;
    } while (nextPageToken);

    logger.info(`[backfill] Done. Fixed ${fixed} out of ${total} users.`);
    return { fixed, total };
  },
);

// ═══════════════════════════════════════════════════════════════════════════
// MARKET ADMINISTRATION (spec §7)
// ═══════════════════════════════════════════════════════════════════════════
//
// Admins can see each market's state, see UAE users and events separately,
// and grant a specific user permission to create events outside their own
// market.
//
// What admins deliberately CANNOT do here: turn a free-only market into a
// paying one. `marketMode` lives in region_config.js and in firestore.rules,
// not in a config document, because "the UAE carries no money" is tied to
// merchant onboarding, VAT registration and legal review — not a toggle.
// A config document that could switch on charging would mean anyone with
// write access to one document could start taking payments in a country
// where TheyDi is not set up to take them.
//
// What admins CAN do: open or close a market for new signups, which is the
// operational switch, and is stored in config/markets/{code}.

/** Shared admin assertion. Throws unless the caller is an admin. */
async function _assertAdmin(request, tag) {
  if (!request.auth) {
    throw new HttpsError("unauthenticated", "Sign in required.");
  }
  let callerDoc;
  try {
    callerDoc = await db.collection("users").doc(request.auth.uid).get();
  } catch (e) {
    logger.error(`[${tag}] caller fetch failed:`, e.message);
    throw new HttpsError("internal", "Could not verify admin role.");
  }
  if (!callerDoc.exists || callerDoc.data().isAdmin !== true) {
    throw new HttpsError("permission-denied", "Admin access required.");
  }
  return callerDoc;
}

/**
 * Market overview: per-market configuration and counts.
 *
 * Counts use Firestore aggregation queries so a large collection is not
 * read document by document. `country` is matched as well as `countryCode`
 * so pre-UAE documents are counted in the right market.
 */
exports.getMarketConfigAdmin = onCall({ region: REGION }, async (request) => {
  await _assertAdmin(request, "MarketAdmin");

  const out = [];
  for (const code of regionConfig.SUPPORTED_CODES) {
    const region = regionConfig.REGIONS[code];

    let enabled = true;
    try {
      const cfg = await db.collection("config").doc("markets")
        .collection("countries").doc(code).get();
      if (cfg.exists && typeof cfg.data().enabled === "boolean") {
        enabled = cfg.data().enabled;
      }
    } catch (e) {
      logger.warn(`[MarketAdmin] config read failed for ${code}:`, e.message);
    }

    let userCount = null;
    let eventCount = null;
    try {
      const u = await db.collection("users")
        .where("marketCountryCode", "==", code).count().get();
      userCount = u.data().count;
      const ev = await db.collection("events")
        .where("countryCode", "==", code).count().get();
      eventCount = ev.data().count;
    } catch (e) {
      // Counts are informational. A missing index must not take the whole
      // screen down, so report null rather than failing the call.
      logger.warn(`[MarketAdmin] count failed for ${code}:`, e.message);
    }

    out.push({
      countryCode: region.countryCode,
      countryName: region.countryName,
      currencyCode: region.currencyCode,
      marketMode: region.marketMode,
      paidEventsAllowed: regionConfig.allowsPaidEvents(region),
      hostPayoutsAllowed: regionConfig.allowsHostPayouts(region),
      enabledForSignup: enabled,
      userCount,
      eventCount,
    });
  }
  return { markets: out };
});

/**
 * Opens or closes a market for new signups. Does NOT and cannot change
 * whether the market charges — see the note at the top of this section.
 */
exports.setMarketEnabledAdmin = onCall({ region: REGION }, async (request) => {
  const caller = await _assertAdmin(request, "MarketAdmin");

  const { countryCode, enabled } = request.data || {};
  const region = regionConfig.regionByCode(countryCode);
  if (!region) {
    throw new HttpsError("invalid-argument",
      `Unsupported country code: ${countryCode}`);
  }
  if (typeof enabled !== "boolean") {
    throw new HttpsError("invalid-argument", "`enabled` must be a boolean.");
  }

  await db.collection("config").doc("markets")
    .collection("countries").doc(region.countryCode)
    .set({
      enabled,
      updatedAt: FieldValue.serverTimestamp(),
      updatedBy: caller.id,
    }, { merge: true });

  logger.info("[MarketAdmin] market availability changed", {
    countryCode: region.countryCode, enabled, by: caller.id,
  });
  return { countryCode: region.countryCode, enabled };
});

/**
 * Grants or revokes permission for one user to create events in a market
 * other than their own (spec §3, §7).
 *
 * This is the "authorised process" the spec refers to. It is admin-only in
 * three independent places: here, in the Firestore rules for /users (which
 * refuse any self-edit of crossMarketEventApproval), and in the event-create
 * rule that reads the granted list.
 *
 * Note what a grant does NOT do: it never unlocks charging. A user granted
 * UAE event creation still creates FREE UAE events, because the free-only
 * rule is attached to the event's country, not to the host's permission.
 */
exports.setCrossMarketApprovalAdmin = onCall(
  { region: REGION },
  async (request) => {
    const caller = await _assertAdmin(request, "MarketAdmin");

    const { uid, countryCodes } = request.data || {};
    if (!uid || typeof uid !== "string") {
      throw new HttpsError("invalid-argument", "`uid` is required.");
    }
    if (!Array.isArray(countryCodes)) {
      throw new HttpsError("invalid-argument",
        "`countryCodes` must be an array (empty array revokes all).");
    }

    const clean = [];
    for (const c of countryCodes) {
      const r = regionConfig.regionByCode(c);
      if (!r) {
        throw new HttpsError("invalid-argument",
          `Unsupported country code: ${c}`);
      }
      if (!clean.includes(r.countryCode)) clean.push(r.countryCode);
    }

    const target = await db.collection("users").doc(uid).get();
    if (!target.exists) {
      throw new HttpsError("not-found", "User not found.");
    }

    await db.collection("users").doc(uid).set({
      [regionConfig.CROSS_MARKET_APPROVAL_FIELD]: clean,
      crossMarketApprovalUpdatedAt: FieldValue.serverTimestamp(),
      crossMarketApprovalUpdatedBy: caller.id,
    }, { merge: true });

    logger.info("[MarketAdmin] cross-market approval set", {
      uid, countryCodes: clean, by: caller.id,
    });
    return { uid, countryCodes: clean };
  },
);

/**
 * Moves a user between markets. Admin-only, because the Firestore rules
 * freeze `marketCountryCode` against self-edits — that freeze is what stops
 * a user flipping to India to unlock paid events.
 *
 * Recorded with who did it and when, since it changes what a person may do
 * commercially and that should not be silently rewritable.
 */
exports.setUserMarketAdmin = onCall({ region: REGION }, async (request) => {
  const caller = await _assertAdmin(request, "MarketAdmin");

  const { uid, countryCode } = request.data || {};
  if (!uid || typeof uid !== "string") {
    throw new HttpsError("invalid-argument", "`uid` is required.");
  }
  const region = regionConfig.regionByCode(countryCode);
  if (!region) {
    throw new HttpsError("invalid-argument",
      `Unsupported country code: ${countryCode}`);
  }

  const target = await db.collection("users").doc(uid).get();
  if (!target.exists) throw new HttpsError("not-found", "User not found.");

  const previous = regionConfig.marketForUser(target.data()).countryCode;

  await db.collection("users").doc(uid).set({
    [regionConfig.MARKET_FIELD]: region.countryCode,
    marketPreviousCountryCode: previous,
    marketUpdatedAt: FieldValue.serverTimestamp(),
    marketUpdatedBy: caller.id,
  }, { merge: true });

  logger.info("[MarketAdmin] user market changed", {
    uid, from: previous, to: region.countryCode, by: caller.id,
  });
  return { uid, from: previous, to: region.countryCode };
});