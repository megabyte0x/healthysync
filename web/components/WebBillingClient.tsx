"use client";

import { useCallback, useEffect, useState } from "react";
import { useLocalPrices } from "./localPrices";

const API_BASE_URL = (
  process.env.NEXT_PUBLIC_API_BASE_URL?.trim() || "https://api.healthysync.app"
).replace(/\/+$/, "");
const TOKEN_STORAGE_KEY = "hs_billing_workspace_token";

type PlanSlug = "hosted_monthly" | "hosted_yearly";

interface HostedPlanOption {
  slug: PlanSlug;
  name: string;
  price_cents: number;
  currency: string;
  interval: string;
  display_price: string;
  apple_product_id?: string;
}

interface BillingStatusResponse {
  workspace_id: string;
  billing_status: string;
  access_allowed: boolean;
  enforcement_mode: string;
  billing_provider: "apple" | "dodo" | "none";
  plan_slug: PlanSlug | null;
  grace_ends_at: string | null;
  current_period_end: string | null;
  cancel_at_period_end: boolean;
  has_customer_portal: boolean;
  plans: HostedPlanOption[];
}

interface CheckoutSessionStatusResponse {
  session_id: string;
  plan_slug: PlanSlug;
  payment_status: string | null;
  session_status: string;
  billing: BillingStatusResponse;
}

async function apiRequest<T>(
  path: string,
  token: string | undefined,
  options: { method?: string; body?: unknown } = {}
): Promise<T> {
  const response = await fetch(`${API_BASE_URL}${path}`, {
    method: options.method || "GET",
    headers: {
      ...(token ? { Authorization: `Bearer ${token}` } : {}),
      ...(options.body ? { "Content-Type": "application/json" } : {})
    },
    body: options.body ? JSON.stringify(options.body) : undefined
  });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok) {
    const detail = typeof payload?.detail === "string" ? payload.detail : null;
    throw new Error(detail || `Request failed (${response.status})`);
  }
  return payload as T;
}

async function fetchWorkspaceBilling(
  trimmed: string,
  checkSessionId?: string | null
): Promise<{ billing: BillingStatusResponse; notice: string | null }> {
  if (!checkSessionId) {
    const billing = await apiRequest<BillingStatusResponse>("/api/hosted/billing/status", trimmed);
    return { billing, notice: null };
  }
  const session = await apiRequest<CheckoutSessionStatusResponse>(
    `/api/hosted/billing/checkout-sessions/${encodeURIComponent(checkSessionId)}`,
    trimmed
  );
  const confirmed =
    session.session_status === "succeeded" || session.billing.billing_status === "active";
  const notice = confirmed
    ? "Checkout confirmed by server. Your hosted storage subscription is active."
    : "Waiting for Dodo Payments webhook confirmation. Refresh in a moment.";
  return { billing: session.billing, notice };
}

function useWebBilling() {
  const [token, setToken] = useState("");
  const [connectedToken, setConnectedToken] = useState("");
  const [status, setStatus] = useState<BillingStatusResponse | null>(null);
  const [loading, setLoading] = useState(false);
  const [actionBusy, setActionBusy] = useState<string | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);

  const loadStatus = useCallback(async (rawToken: string, checkSessionId?: string | null) => {
    const trimmed = rawToken.trim();
    if (!trimmed) {
      setError("Paste your Web Billing Token from HealthSync Settings.");
      return;
    }
    setLoading(true);
    setError(null);
    try {
      const result = await fetchWorkspaceBilling(trimmed, checkSessionId);
      setConnectedToken(trimmed);
      setStatus(result.billing);
      if (result.notice) setNotice(result.notice);
      sessionStorage.setItem(TOKEN_STORAGE_KEY, trimmed);
    } catch (err) {
      setConnectedToken("");
      setStatus(null);
      setError(err instanceof Error ? err.message : "Could not load billing status.");
    } finally {
      setLoading(false);
    }
  }, []);

  function updateToken(nextValue: string) {
    setToken(nextValue);
    if (connectedToken && nextValue.trim() !== connectedToken) {
      setConnectedToken("");
      setStatus(null);
      setNotice(null);
    }
  }

  useEffect(() => {
    const saved = sessionStorage.getItem(TOKEN_STORAGE_KEY);
    const params = new URLSearchParams(window.location.search);
    const sessionId = params.get("session_id") || params.get("checkout_session_id");
    if (saved) {
      setToken(saved);
      void loadStatus(saved, sessionId);
    }
  }, [loadStatus]);

  return {
    token, setToken, updateToken, connectedToken, setConnectedToken,
    status, setStatus, loading, actionBusy, setActionBusy,
    error, setError, notice, setNotice, loadStatus
  };
}

export function WebBillingClient() {
  const state = useWebBilling();

  async function startCheckout(plan: PlanSlug) {
    if (!state.connectedToken) return;
    state.setActionBusy(plan);
    state.setError(null);
    try {
      const returnUrl = `${window.location.origin}/billing`;
      const result = await apiRequest<{ checkout_url: string }>(
        "/api/hosted/billing/checkout",
        state.connectedToken,
        { method: "POST", body: { plan, return_url: returnUrl } }
      );
      window.location.assign(result.checkout_url);
    } catch (err) {
      state.setError(err instanceof Error ? err.message : "Could not start Dodo checkout.");
      state.setActionBusy(null);
    }
  }

  async function openPortal() {
    if (!state.connectedToken) return;
    state.setActionBusy("portal");
    state.setError(null);
    try {
      const returnUrl = `${window.location.origin}/billing`;
      const result = await apiRequest<{ url: string }>(
        "/api/hosted/billing/portal",
        state.connectedToken,
        { method: "POST", body: { return_url: returnUrl } }
      );
      window.location.assign(result.url);
    } catch (err) {
      state.setError(err instanceof Error ? err.message : "Could not open billing portal.");
      state.setActionBusy(null);
    }
  }

  function clearWorkspace() {
    sessionStorage.removeItem(TOKEN_STORAGE_KEY);
    state.setToken("");
    state.setConnectedToken("");
    state.setStatus(null);
    state.setNotice(null);
    state.setError(null);
  }

  return (
    <div className="kb-content" style={{ maxWidth: 760, margin: "0 auto", padding: "2rem 0 4rem" }}>
      <LicenseCheckout />
      <TokenForm
        token={state.token} loading={state.loading} connected={state.status !== null}
        onChange={state.updateToken} onSubmit={() => void state.loadStatus(state.token)}
        onClear={clearWorkspace}
      />
      {state.notice && <p className="kb-callout" role="status">{state.notice}</p>}
      {state.error && <p className="kb-callout warn" role="alert">{state.error}</p>}
      {state.status && (
        <BillingStatusPanel
          status={state.status} actionBusy={state.actionBusy}
          onCheckout={(slug) => void startCheckout(slug)} onPortal={() => void openPortal()}
          onRefresh={() => void state.loadStatus(state.connectedToken)}
        />
      )}
    </div>
  );
}

const licensePlans = [
  { slug: "hosted_monthly", name: "Monthly", price: "$5/month" },
  { slug: "hosted_yearly", name: "Yearly", price: "$15/year" }
] as const;

function LicenseCheckout() {
  const [busy, setBusy] = useState<PlanSlug | null>(null);
  const [error, setError] = useState<string | null>(null);
  const localPrices = useLocalPrices(API_BASE_URL);

  async function startCheckout(plan: PlanSlug) {
    setBusy(plan);
    setError(null);
    try {
      const result = await apiRequest<{ checkout_url: string }>(
        "/api/hosted/billing/license-checkout",
        undefined,
        { method: "POST", body: { plan, return_url: `${window.location.origin}/billing/success` } }
      );
      window.location.assign(result.checkout_url);
    } catch (err) {
      setError(err instanceof Error ? err.message : "Could not start Dodo checkout.");
      setBusy(null);
    }
  }

  return (
    <section aria-labelledby="license-plans-title" style={{ marginBottom: "2rem" }}>
      <h2 id="license-plans-title">Buy HealthSync Plus</h2>
      <p>
        No workspace or token needed at checkout. After payment you get a link that opens
        HealthSync on your iPhone and turns on your plan. It needs HealthSync 1.1 or later.
        Dodo Payments also emails you your purchase code, so you can make the link again.
        Already paid? <a href="/billing/success">Get your link</a>.
      </p>
      <p>
        Prices adjust to your country, and you pay in your local currency where Dodo supports
        it. Checkout shows the final amount, including any local tax.
      </p>
      <div className="kb-mode-grid">
        {licensePlans.map((plan) => {
          const price = localPrices[plan.slug] ?? plan.price;
          return (
            <div className="kb-mode" key={plan.slug}>
              <div className="kb-mode-head">
                <h3>{plan.name}</h3>
                <span>{price}</span>
              </div>
              {price !== plan.price && <p>Usually {plan.price}</p>}
              <button
                type="button"
                className="hs-nav-cta"
                disabled={busy !== null}
                onClick={() => void startCheckout(plan.slug)}
              >
                {busy === plan.slug ? "Redirecting to Dodo…" : `Subscribe ${price}`}
              </button>
            </div>
          );
        })}
      </div>
      {error && <p className="kb-callout warn" role="alert">{error}</p>}
    </section>
  );
}

function TokenForm({
  token, loading, connected, onChange, onSubmit, onClear
}: {
  token: string;
  loading: boolean;
  connected: boolean;
  onChange: (value: string) => void;
  onSubmit: () => void;
  onClear: () => void;
}) {
  return (
    <section className="kb-mode" aria-labelledby="billing-connect-title">
      <div className="kb-mode-head">
        <h2 id="billing-connect-title">Connect your hosted workspace</h2>
        <span>Web checkout via Dodo Payments</span>
      </div>
      <p>
        Paste your Web Billing Token from HealthSync on iPhone (Settings → HealthSync Plus →
        Copy web billing token) to check your server-verified entitlement or subscribe on the web.
        Your token stays in this browser tab only and is never added to URLs.
      </p>
      <div style={{ display: "flex", gap: "0.75rem", flexWrap: "wrap", marginTop: "1rem" }}>
        <input
          type="password"
          value={token}
          onChange={(e) => onChange(e.target.value)}
          placeholder="Paste Web Billing Token"
          aria-label="Web Billing Token"
          style={{
            flex: "1 1 280px",
            padding: "0.75rem 0.9rem",
            borderRadius: 10,
            border: "1px solid var(--border, #d4d4d8)"
          }}
        />
        <button type="button" className="hs-nav-cta" disabled={loading} onClick={onSubmit}>
          {loading ? "Checking…" : "Load Billing Status"}
        </button>
        {connected && (
          <button type="button" className="lp-button-light" onClick={onClear}>
            Disconnect
          </button>
        )}
      </div>
    </section>
  );
}

function BillingStatusPanel({
  status, actionBusy, onCheckout, onPortal, onRefresh
}: {
  status: BillingStatusResponse;
  actionBusy: string | null;
  onCheckout: (slug: PlanSlug) => void;
  onPortal: () => void;
  onRefresh: () => void;
}) {
  const isAppleActive = status.billing_provider === "apple" && status.billing_status === "active";
  const isDodoActive = status.billing_provider === "dodo" && status.billing_status === "active";

  return (
    <section style={{ marginTop: "2rem" }} aria-labelledby="billing-status-title">
      <div className="kb-mode">
        <div className="kb-mode-head">
          <h2 id="billing-status-title">Workspace entitlement</h2>
          <span>{status.access_allowed ? "Allowed" : status.billing_status}</span>
        </div>
        <ul className="kb-list">
          <li>
            <strong>Status:</strong> <code>{status.billing_status}</code>
            {status.billing_provider !== "none" ? ` (${status.billing_provider})` : ""}
          </li>
          {status.grace_ends_at && (
            <li>
              <strong>Time to choose a plan ends:</strong>{" "}
              {new Date(status.grace_ends_at).toLocaleString()}
            </li>
          )}
          {status.current_period_end && (
            <li>
              <strong>Current period ends:</strong>{" "}
              {new Date(status.current_period_end).toLocaleString()}
            </li>
          )}
        </ul>
        <div style={{ display: "flex", gap: "0.75rem", flexWrap: "wrap", marginTop: "1rem" }}>
          <button type="button" className="lp-button-light" onClick={onRefresh}>
            Refresh Status
          </button>
          {status.has_customer_portal && (
            <button
              type="button"
              className="hs-nav-cta"
              disabled={actionBusy !== null}
              onClick={onPortal}
            >
              {actionBusy === "portal" ? "Opening…" : "Manage Dodo Subscription"}
            </button>
          )}
        </div>
      </div>
      <PlanOptionsGrid
        plans={status.plans}
        isAppleActive={isAppleActive}
        isDodoActive={isDodoActive}
        actionBusy={actionBusy}
        onCheckout={onCheckout}
      />
    </section>
  );
}

function PlanOptionsGrid({
  plans, isAppleActive, isDodoActive, actionBusy, onCheckout
}: {
  plans: HostedPlanOption[];
  isAppleActive: boolean;
  isDodoActive: boolean;
  actionBusy: string | null;
  onCheckout: (slug: PlanSlug) => void;
}) {
  if (isAppleActive) {
    return (
      <p className="kb-callout" style={{ marginTop: "1.5rem" }}>
        This workspace is already covered by an active Apple In-App Purchase subscription. Manage
        it from iPhone Settings → Apple Account → Subscriptions.
      </p>
    );
  }
  return (
    <div className="kb-mode-grid" style={{ marginTop: "1.5rem" }}>
      {plans.map((plan) => (
        <div className="kb-mode" key={plan.slug}>
          <div className="kb-mode-head">
            <h3>{plan.name}</h3>
            <span>{plan.display_price}</span>
          </div>
          <p>
            Hosted HealthSync storage with encrypted sync, read-only AI agent access, and
            automatic server-verified entitlement.
          </p>
          <button
            type="button"
            className="hs-nav-cta"
            style={{ marginTop: "1rem" }}
            disabled={actionBusy !== null || isDodoActive}
            onClick={() => onCheckout(plan.slug)}
          >
            {actionBusy === plan.slug
              ? "Redirecting to Dodo…"
              : isDodoActive
                ? "Subscribed"
                : `Subscribe ${plan.display_price}`}
          </button>
        </div>
      ))}
    </div>
  );
}
