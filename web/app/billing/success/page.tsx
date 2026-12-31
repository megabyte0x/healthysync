import type { Metadata } from "next";
import { PurchaseLink } from "@/components/PurchaseLink";
import { SiteFooter, SiteHeader } from "@/components/SiteChrome";

export const metadata: Metadata = {
  title: "Turn on HealthSync Plus",
  robots: { index: false }
};

export default function BillingSuccessPage() {
  return (
    <main className="lp kb-page">
      <SiteHeader />
      <section className="kb-hero" aria-labelledby="billing-success-title">
        <div className="lp-shell">
          <p className="lp-kicker">HealthSync Plus</p>
          <h1 id="billing-success-title">Turn on your plan in the app</h1>
          <p className="lp-lede">
            Three steps on your iPhone turn on the plan you bought on this website.
          </p>
        </div>
      </section>
      <div className="lp-shell">
        <PurchaseLink />
      </div>
      <SiteFooter />
    </main>
  );
}
