// The link that turns on a web purchase in the iPhone app. The app refuses any other form, so
// change this together with `HealthSync/Views/WebPurchaseView.swift`.
const LINK_BASE = "com.megabyte0x.healthsync://plus?purchase=";
const CODE_CHARACTERS_MAX = 256;

// Dodo Payments calls the code of a purchase a license key. `null` for anything else.
export function purchaseCode(raw: string | null): string | null {
  // More than one bought at once arrives as a list. Checkout sells one, and one turns Plus on.
  const code = (raw ?? "").split(",")[0].trim();
  if (code.length > CODE_CHARACTERS_MAX) return null;
  return /^[A-Za-z0-9_-]+$/.test(code) ? code : null;
}

export function purchaseLink(code: string): string {
  return `${LINK_BASE}${encodeURIComponent(code)}`;
}
