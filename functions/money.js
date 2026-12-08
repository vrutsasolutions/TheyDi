// functions/money.js
//
// Integer minor-unit money for the backend. Mirrors
// lib/core/services/currency_service.dart.
//
// Every settlement figure — ticket price, platform fee, tax, credit
// redemption, host net payable — is computed here in whole paise/fils.
// JavaScript's Number is a double; `0.1 + 0.2 === 0.30000000000000004`.
// That error is harmless in a UI label and unacceptable in a payout.

const { regionByCurrency, FALLBACK_REGION } = require("./region_config");

class Money {
  /** @param {number} minor integer minor units @param {string} currencyCode */
  constructor(minor, currencyCode) {
    if (!Number.isInteger(minor)) {
      throw new Error(`Money requires integer minor units, got ${minor}`);
    }
    this.minor = minor;
    this.currencyCode = String(currencyCode).trim().toUpperCase();
  }

  static fromMinor(minor, currencyCode) {
    return new Money(Math.round(Number(minor) || 0), currencyCode);
  }

  /**
   * Boundary constructor: a human-entered price, or a LEGACY Firestore
   * double. Rounds once, here, and never again.
   */
  static fromMajor(major, currencyCode) {
    const region = regionByCurrency(currencyCode) || FALLBACK_REGION;
    return new Money(
      Math.round((Number(major) || 0) * region.minorPerMajor),
      currencyCode
    );
  }

  static zero(currencyCode) {
    return new Money(0, currencyCode);
  }

  get region() {
    return regionByCurrency(this.currencyCode) || FALLBACK_REGION;
  }

  /** Major units. DISPLAY AND EXPORT ONLY — never an input to a sum. */
  get major() {
    return this.minor / this.region.minorPerMajor;
  }

  _assertSame(other, op) {
    if (other.currencyCode !== this.currencyCode) {
      throw new Error(
        `Refusing to ${op} ${this.currencyCode} and ${other.currencyCode}. ` +
          "Mixed-currency arithmetic is not allowed."
      );
    }
  }

  plus(other) {
    this._assertSame(other, "add");
    return new Money(this.minor + other.minor, this.currencyCode);
  }

  minus(other) {
    this._assertSame(other, "subtract");
    return new Money(this.minor - other.minor, this.currencyCode);
  }

  /**
   * Percentage of this amount, rounded half-up to the nearest minor unit.
   * Multiply first, then divide, so no precision is lost on the way.
   */
  percentage(percent) {
    const scaled = this.minor * Number(percent);
    return new Money(Math.round(scaled / 100), this.currencyCode);
  }

  clampTo(ceiling) {
    this._assertSame(ceiling, "clamp");
    return this.minor > ceiling.minor ? ceiling : this;
  }

  get floorAtZero() {
    return this.minor < 0 ? new Money(0, this.currencyCode) : this;
  }

  get isZero() {
    return this.minor === 0;
  }

  isAtLeast(other) {
    this._assertSame(other, "compare");
    return this.minor >= other.minor;
  }

  /**
   * The canonical Firestore shape for any financial record. `amount` is
   * written alongside `amountMinor` so existing readers and existing admin
   * screens keep working untouched during the transition.
   */
  toFirestore(prefix = "") {
    const key = (k) => (prefix ? prefix + k.charAt(0).toUpperCase() + k.slice(1) : k);
    return {
      [key("amount")]: this.major,
      [key("amountMinor")]: this.minor,
      [key("currencyCode")]: this.currencyCode,
      [key("currencyExponent")]: this.region.currencyExponent,
    };
  }

  toString() {
    return `${this.currencyCode} ${this.major.toFixed(this.region.currencyExponent)}`;
  }
}

/**
 * Groups amounts by currency. The admin dashboard and every financial
 * report uses this: INR and AED are reported as separate totals, never
 * added into one figure.
 */
function totalsByCurrency(amounts) {
  const out = {};
  for (const m of amounts) {
    out[m.currencyCode] = out[m.currencyCode]
      ? out[m.currencyCode].plus(m)
      : m;
  }
  return out;
}

module.exports = { Money, totalsByCurrency };