"use client";

import { useEffect, useState } from "react";
import { purchaseCode, purchaseLink } from "@/lib/purchase";
import { APP_STORE_URL, CONTACT_EMAIL } from "@/lib/site";

const CODE_STORAGE_KEY = "hs_purchase_code";
const failedStatuses = ["failed", "cancelled", "expired"];

// Dodo adds the code, the email address and the status to this page's address. They leave the
// address at once, so that they don't stay in the history or in a shared link.
function readPurchase(): { code: string; hasFailed: boolean } {
  const params = new URLSearchParams(window.location.search);
  const fromAddress = purchaseCode(params.get("license_key"));
  const hasFailed = failedStatuses.includes(params.get("status") ?? "");
  if (window.location.search) {
    window.history.replaceState(null, "", window.location.pathname);
  }
  // The tab keeps the code, because Safari can reload it while the app is being installed.
  if (fromAddress) sessionStorage.setItem(CODE_STORAGE_KEY, fromAddress);
  return { code: fromAddress ?? sessionStorage.getItem(CODE_STORAGE_KEY) ?? "", hasFailed };
}

export function PurchaseLink() {
  const [text, setText] = useState("");
  const [hasFailed, setHasFailed] = useState(false);
  const code = purchaseCode(text);

  useEffect(() => {
    const purchase = readPurchase();
    setText(purchase.code);
    setHasFailed(purchase.hasFailed && !purchase.code);
  }, []);

  return (
    <div className="kb-content" style={{ maxWidth: 760, margin: "0 auto", padding: "0 0 4rem" }}>
      {hasFailed && (
        <p className="kb-callout warn" role="alert">
          The payment didn’t go through, so nothing was turned on.{" "}
          <a href="/billing">Choose a plan again</a>.
        </p>
      )}
      <ol className="kb-steps">
        <li>
          <strong>Install HealthSync on your iPhone</strong>
          <span>
            Get it or update it in the <a href={APP_STORE_URL}>App Store</a>. The link needs
            version 1.1 or later.
          </span>
        </li>
        <li>
          <strong>Check your purchase code</strong>
          <span>It’s filled in right after payment. It’s also in your purchase email.</span>
          <PurchaseCodeField value={text} onChange={setText} />
        </li>
        <li>
          <strong>Open HealthSync on this iPhone</strong>
          <span>The app opens and turns on Plus. A purchase works for one storage.</span>
          <OpenAppButton code={code} />
        </li>
      </ol>
      <p>
        On a computer? Open this page on your iPhone and paste the code from your purchase email.
        If the app says the purchase isn’t active, write to{" "}
        <a href={`mailto:${CONTACT_EMAIL}`}>{CONTACT_EMAIL}</a>.
      </p>
    </div>
  );
}

function PurchaseCodeField({
  value, onChange
}: {
  value: string;
  onChange: (value: string) => void;
}) {
  return (
    <input
      type="text"
      value={value}
      onChange={(e) => onChange(e.target.value)}
      placeholder="Paste your purchase code"
      aria-label="Purchase code"
      autoComplete="off"
      autoCapitalize="off"
      spellCheck={false}
      style={{
        // Safari zooms into fields with smaller text.
        fontSize: 16,
        width: "100%",
        marginTop: "0.75rem",
        padding: "0.75rem 0.9rem",
        borderRadius: 10,
        border: "1px solid var(--border, #d4d4d8)"
      }}
    />
  );
}

function OpenAppButton({ code }: { code: string | null }) {
  const style = { marginTop: "0.75rem", justifySelf: "start" };
  if (!code) {
    return (
      <button type="button" className="hs-nav-cta" style={style} disabled>
        Open HealthSync
      </button>
    );
  }
  return (
    <a className="hs-nav-cta" style={style} href={purchaseLink(code)}>
      Open HealthSync
    </a>
  );
}
