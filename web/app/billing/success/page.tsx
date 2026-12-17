import type { Metadata } from "next";
import { SiteFooter, SiteHeader } from "@/components/SiteChrome";

export const metadata: Metadata = {
  title: "Check your email for your license",
  robots: { index: false }
};

export default function BillingSuccessPage() {
  return (
    <main className="lp kb-page">
      <SiteHeader />
      <section className="kb-hero" aria-labelledby="billing-success-title">
        <div className="lp-shell">
          <p className="lp-kicker">HealthSync Plus</p>
          <h1 id="billing-success-title">Check your email for your license key</h1>
          <p className="lp-lede">
            If your payment completed, Dodo Payments will send the key to the email address
            you used at checkout. In HealthSync on iPhone, go to Settings → Hosted Storage
            and choose “Have a license key?” to redeem it.
          </p>
          <a href="/billing">Back to billing</a>
        </div>
      </section>
      <SiteFooter />
    </main>
  );
}
