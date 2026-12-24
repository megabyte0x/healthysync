import type { Metadata } from "next";
import { SiteFooter, SiteHeader } from "@/components/SiteChrome";
import { WebBillingClient } from "@/components/WebBillingClient";
import { absoluteUrl } from "@/lib/site";

const pageTitle = "HealthSync Plus";
const pageDescription =
  "Subscribe to HealthSync hosted storage ($5/month or $15/year) on the web via Dodo Payments, " +
  "or manage your existing hosted workspace subscription.";

export const metadata: Metadata = {
  title: pageTitle,
  description: pageDescription,
  alternates: {
    canonical: "/billing"
  },
  openGraph: {
    title: `${pageTitle} | HealthSync`,
    description: pageDescription,
    url: "/billing",
    siteName: "HealthSync",
    type: "website",
    images: [
      {
        url: absoluteUrl("/healthsync-logo.png"),
        width: 1024,
        height: 1024,
        alt: "HealthSync app icon"
      }
    ]
  }
};

export default function BillingPage() {
  return (
    <main className="lp kb-page">
      <SiteHeader />
      <section className="kb-hero" aria-labelledby="billing-title">
        <div className="lp-shell">
          <p className="lp-kicker">Hosted Storage</p>
          <h1 id="billing-title">HealthSync Plus hosted storage</h1>
          <p className="lp-lede">
            Choose $5/month or $15/year on the web with Dodo Payments, with lower prices in many
            countries, or subscribe inside the
            HealthSync iOS app with Apple In-App Purchase. Both unlock the same hosted service.
            Self-hosted backends remain completely free.
          </p>
        </div>
      </section>
      <div className="lp-shell">
        <WebBillingClient />
      </div>
      <SiteFooter />
    </main>
  );
}
