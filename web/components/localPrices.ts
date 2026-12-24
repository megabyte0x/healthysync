"use client";

import { useEffect, useState } from "react";

// Dodo Payments prices HealthSync Plus by the buyer's country (purchasing power parity) and
// charges in their local currency. The Worker asks Dodo for that price ahead of checkout, so
// the page can show it. Dodo's checkout page stays the source of truth.

export type PlanSlug = "hosted_monthly" | "hosted_yearly";

interface PlanPrice {
  slug: PlanSlug;
  interval: "month" | "year";
  list_price_cents: number;
  list_currency: "USD";
  local: { currency: string; amount: number } | null;
}

interface PriceSheet {
  country: string | null;
  plans: PlanPrice[];
}

export type LocalPrices = Partial<Record<PlanSlug, string>>;

// Dodo amounts are in the currency's smallest unit; JPY and similar have none.
export function formatMinorUnits(amount: number, currency: string): string | null {
  try {
    const digits =
      new Intl.NumberFormat("en", { style: "currency", currency }).resolvedOptions()
        .maximumFractionDigits ?? 2;
    const value = amount / 10 ** digits;
    const whole = Number.isInteger(value);
    return new Intl.NumberFormat(undefined, {
      style: "currency",
      currency,
      minimumFractionDigits: whole ? 0 : digits,
      maximumFractionDigits: digits
    }).format(value);
  } catch {
    return null;
  }
}

function localLabels(sheet: PriceSheet): LocalPrices {
  const labels: LocalPrices = {};
  for (const plan of sheet.plans) {
    if (!plan.local || (plan.local.currency === "USD" &&
        plan.local.amount === plan.list_price_cents)) {
      continue;
    }
    const price = formatMinorUnits(plan.local.amount, plan.local.currency);
    if (price) labels[plan.slug] = `${price}/${plan.interval}`;
  }
  return labels;
}

export function useLocalPrices(apiBaseUrl: string): LocalPrices {
  const [prices, setPrices] = useState<LocalPrices>({});
  useEffect(() => {
    const controller = new AbortController();
    fetch(`${apiBaseUrl}/api/hosted/billing/prices`, { signal: controller.signal })
      .then((response) => (response.ok ? response.json() : null))
      .then((sheet: PriceSheet | null) => {
        if (sheet && Array.isArray(sheet.plans)) setPrices(localLabels(sheet));
      })
      .catch(() => undefined);
    return () => controller.abort();
  }, [apiBaseUrl]);
  return prices;
}
