import type { Metadata } from "next";
import Image from "next/image";
import { SiteFooter, SiteHeader } from "@/components/SiteChrome";
import { assert } from "@/lib/assert";
import { absoluteUrl, CONTACT_EMAIL, GITHUB_URL } from "@/lib/site";

const contactEmail = CONTACT_EMAIL;
const pageTitle = "Terms of Use";
const pageDescription =
  "Terms of use for the HealthSync app, website and HealthSync storage, including how " +
  "HealthSync Plus renews, how to cancel, refunds, and what happens to stored data.";

const appleLicenseUrl = "https://www.apple.com/legal/internet-services/itunes/dev/stdeula/";
const appleRefundUrl = "https://reportaproblem.apple.com";
const dodoBuyerTermsUrl = "https://dodopayments.com/buyer-terms";

export const metadata: Metadata = {
  title: pageTitle,
  description: pageDescription,
  alternates: {
    canonical: "/terms"
  },
  openGraph: {
    title: `${pageTitle} | HealthSync`,
    description: pageDescription,
    url: "/terms",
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

// The page is built from one named component per section, so that each stays short enough to
// read on one screen. The page component keeps only the order of the sections.
export default function TermsPage() {
  return (
    <main className="resource-page">
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{ __html: JSON.stringify(termsStructuredData) }}
      />

      <SiteHeader />
      <TermsHero />
      <TermsSummary />
      <TermsUse />
      <TermsPlus />
      <TermsApple />
      <TermsWeb />
      <TermsPlanEnd />
      <TermsHealth />
      <TermsLicense />
      <TermsLimits />
      <TermsChanges />
      <TermsCallToAction />
      <SiteFooter />
    </main>
  );
}

function TermsHero() {
  return (
    <section className="resource-hero policy-hero" aria-labelledby="terms-title">
      <div className="resource-shell resource-hero-grid">
        <div>
          <p className="resource-kicker">Terms of use</p>
          <h1 id="terms-title">HealthSync terms of use.</h1>
          <p className="resource-lede">
            These terms cover the HealthSync app, this website and HealthSync storage, the hosted
            service that keeps your synced records. By using them, you agree to these terms.
          </p>
          <p className="policy-updated">Last updated: December 25, 2026</p>
        </div>
        <TermsHeroFacts />
      </div>
    </section>
  );
}

function TermsHeroFacts() {
  return (
    <div className="resource-proof" aria-label="Terms at a glance">
      <Image src="/healthsync-logo.png" alt="" width={92} height={92} priority />
      <dl>
        <div>
          <dt>Run by</dt>
          <dd>Faafo Labs (“we” and “us” on this page)</dd>
        </div>
        <div>
          <dt>Contact</dt>
          <dd>
            <a href={`mailto:${contactEmail}`}>{contactEmail}</a>
          </dd>
        </div>
        <div>
          <dt>Plus</dt>
          <dd>$5 a month or $15 a year</dd>
        </div>
        <div>
          <dt>Own server</dt>
          <dd>Free, no plan needed</dd>
        </div>
      </dl>
    </div>
  );
}

function TermsSummary() {
  return (
    <section className="resource-band muted" aria-labelledby="summary-title">
      <div className="resource-shell">
        <p className="resource-kicker">Summary</p>
        <h2 id="summary-title">The important points.</h2>
        <div className="policy-summary-grid">
          {summaryItems.map((item) => (
            <article key={item.term}>
              <h3>{item.term}</h3>
              <p>{item.detail}</p>
            </article>
          ))}
        </div>
      </div>
    </section>
  );
}

function TermsUse() {
  return (
    <section className="resource-band" aria-labelledby="use-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Using HealthSync</p>
          <h2 id="use-title">Sync your own data, and keep your tokens private.</h2>
        </div>
        <div className="resource-copy">
          <p>
            You must be at least 13 to use HealthSync. If you are not yet an adult where you live,
            you need a parent or guardian&apos;s permission.
          </p>
          <p>
            HealthSync has no account or password. The tokens in the app are the keys to your
            storage: the upload token can add and delete records, and the agent token can read
            them. You choose who gets them, including any AI agent or other tool, and that
            tool&apos;s own terms apply to what it does with your data. If you lose your tokens, we
            may not be able to reconnect you to your storage.
          </p>
          <p>Please don&apos;t:</p>
          <ul className="policy-copy-list">
            {useLimitItems.map((item) => (
              <li key={item}>{item}</li>
            ))}
          </ul>
          <p>
            We may limit or close storage that breaks these terms or puts the service or other
            people at risk.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsPlus() {
  return (
    <section className="resource-band muted" aria-labelledby="plus-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">HealthSync Plus</p>
          <h2 id="plus-title">HealthSync storage needs a plan. Your own server doesn&apos;t.</h2>
        </div>
        <div className="resource-copy">
          <p>
            HealthSync Plus is a subscription that pays for HealthSync storage: a private place for
            the records you sync, and a read-only address for your agents and tools. It costs $5 a
            month or $15 a year. Tax may be added, and the price can be lower in some countries.
            You see the final price before you pay.
          </p>
          <p>
            There is no free trial. If you were already using HealthSync storage before it needed a
            plan, we give you at least 14 days&apos; notice before you need one.
          </p>
          <p>
            Plus renews by itself every month or every year, at the price shown when you bought it,
            until you cancel. If the price goes up, you are told before you pay the new price, so
            that you can cancel first.
          </p>
          <p>
            You can buy Plus from Apple in the app, or on our{" "}
            <a href="/billing">HealthSync Plus page</a> through Dodo Payments. How you
            cancel or ask for a refund depends on where you bought it, as the next two sections
            explain. Deleting the app or resetting your storage does not cancel a plan.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsApple() {
  return (
    <section className="resource-band" aria-labelledby="apple-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Bought from Apple</p>
          <h2 id="apple-title">Apple handles the payment.</h2>
        </div>
        <div className="resource-copy">
          <p>
            <strong>Paying.</strong> Apple charges your Apple Account when you confirm the purchase
            and each time the plan renews.
          </p>
          <p>
            <strong>Cancelling.</strong> On your iPhone, open Settings, tap your name, then
            Subscriptions. Cancel at least 24 hours before the renewal date. You keep Plus until
            the end of the time you have paid for.
          </p>
          <p>
            <strong>Refunds.</strong> Apple decides on refunds, and we can&apos;t give one for a
            purchase made through Apple. Ask Apple at{" "}
            <a href={appleRefundUrl}>reportaproblem.apple.com</a>.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsWeb() {
  return (
    <section className="resource-band muted" aria-labelledby="web-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Bought on this website</p>
          <h2 id="web-title">Dodo Payments is the seller.</h2>
        </div>
        <div className="resource-copy">
          <p>
            <strong>Paying.</strong> Dodo Payments is our reseller and merchant of record. It takes
            the payment, adds any tax and sends the receipt, and its{" "}
            <a href={dodoBuyerTermsUrl}>buyer terms</a> apply too. We provide HealthSync itself and
            support for it.
          </p>
          <p>
            <strong>Turning on Plus.</strong> Dodo Payments emails you a purchase code. Our website
            uses it to make a link that opens the app on your iPhone and turns on Plus. The link
            needs HealthSync 1.1 or later. One purchase turns on Plus for one HealthSync storage,
            so please don&apos;t share or resell the code.
          </p>
          <p>
            <strong>Cancelling.</strong> Open the <a href="/billing">HealthSync Plus page</a>, load
            your plan with the web billing token from the app, and choose Manage Dodo Subscription.
            You can also email <a href={`mailto:${contactEmail}`}>{contactEmail}</a> from the
            address you used at checkout. Cancel at least 48 hours before the renewal date. If you
            cancel for the next billing date, you keep Plus until then. If you choose to cancel
            immediately, Plus ends right away.
          </p>
          <p>
            <strong>Refunds.</strong> Email{" "}
            <a href={`mailto:${contactEmail}`}>{contactEmail}</a> within 7 days of the payment. We
            decide each request one by one, and Dodo Payments returns approved refunds to the way
            you paid. A full refund ends Plus.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsPlanEnd() {
  return (
    <section className="resource-band" aria-labelledby="end-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">When a plan ends</p>
          <h2 id="end-title">Syncing to HealthSync storage stops. Your records stay.</h2>
        </div>
        <div className="resource-copy">
          <ul className="policy-copy-list">
            {planEndItems.map((item) => (
              <li key={item}>{item}</li>
            ))}
          </ul>
          <p>
            To delete your stored records, reset HealthSync storage in the app. That deletes them,
            discards any records still waiting on your iPhone, and sets up new, empty storage. Or
            email{" "}
            <a href={`mailto:${contactEmail}`}>{contactEmail}</a>. You can&apos;t undo this. It
            does not remove anything from Apple Health, or copies that your agents and tools have
            already read.
          </p>
          <p>
            Your health data stays yours. We store and process it only to run HealthSync for you.
            The <a href="/privacy">privacy policy</a> explains what is stored and how to control
            it.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsHealth() {
  return (
    <section className="resource-band muted" aria-labelledby="health-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Health information</p>
          <h2 id="health-title">Not medical advice, and not for emergencies.</h2>
        </div>
        <div className="resource-copy">
          <p>
            HealthSync copies data. It is not a medical device, and it does not diagnose, treat or
            monitor any condition. Check with a doctor before you make a medical decision.
          </p>
          <p>
            Synced records can be late, incomplete or wrong. iOS decides when background syncing
            runs, and the data depends on your devices and on the Health permissions you give.
            Don&apos;t rely on HealthSync for alerts or in an emergency.
          </p>
          <p>
            The same goes for what an AI agent or other tool says about your data. We don&apos;t
            control or check it.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsLicense() {
  return (
    <section className="resource-band" aria-labelledby="license-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">App and source code</p>
          <h2 id="license-title">The licenses that go with these terms.</h2>
        </div>
        <div className="resource-copy">
          <p>
            The app you download from the App Store is licensed to you under Apple&apos;s{" "}
            <a href={appleLicenseUrl}>standard license agreement</a>. That agreement is between you
            and the seller named on the App Store page, not Apple, and Apple is not responsible for
            HealthSync or for support.
          </p>
          <p>
            HealthSync&apos;s <a href={GITHUB_URL}>source code</a> is open source under the Apache
            License 2.0. That license covers the code. It does not cover the HealthSync name or
            logo, or the use of HealthSync storage.
          </p>
          <p>
            If you sync to your own server, you run it. Its security, backups, costs and upkeep are
            up to you.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsLimits() {
  return (
    <section className="resource-band muted" aria-labelledby="limits-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Limits and law</p>
          <h2 id="limits-title">Keep Apple Health as your main copy.</h2>
        </div>
        <div className="resource-copy">
          <p>
            We work to keep HealthSync running and your records safe, but we can&apos;t promise
            that it is always available, free of errors or never loses data. HealthSync storage is
            a copy, not a backup. As far as the law allows, HealthSync is provided as it is,
            without warranties.
          </p>
          <p>
            As far as the law allows, we are not responsible for indirect losses, or for losses
            that come from lost or late data. Our total responsibility to you is limited to what
            you paid for HealthSync Plus in the 12 months before the problem.
          </p>
          <p>The laws of India govern these terms.</p>
          <p>
            Nothing here takes away rights that the law where you live gives you as a consumer,
            including a right to cancel or to get a refund, or limits responsibility that the law
            does not let us limit.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsChanges() {
  return (
    <section className="resource-band" aria-labelledby="changes-title">
      <div className="resource-shell resource-columns">
        <div>
          <p className="resource-kicker">Changes</p>
          <h2 id="changes-title">We tell you before something important changes.</h2>
        </div>
        <div className="resource-copy">
          <p>
            We may update these terms, and the date at the top shows the latest version. If a
            change affects your plan, your stored records or your rights, we say so in the app or
            on this website before it applies. If you don&apos;t agree, you can stop using
            HealthSync and cancel your plan.
          </p>
          <p>
            You can stop using HealthSync at any time. If we ever close HealthSync storage, we tell
            you in advance, so that you have time to copy your records, and we stop renewals.
          </p>
        </div>
      </div>
    </section>
  );
}

function TermsCallToAction() {
  return (
    <section className="resource-cta" aria-labelledby="questions-title">
      <div className="resource-shell">
        <h2 id="questions-title">Questions about these terms?</h2>
        <p>
          Write to {contactEmail}. For help with setup or syncing, start with the support page.
        </p>
        <a className="resource-button" href="/support">Open support</a>
      </div>
    </section>
  );
}

const summaryItems = [
  {
    term: "What needs a plan",
    detail:
      "HealthSync storage needs HealthSync Plus. Syncing to a server you run yourself is free."
  },
  {
    term: "Renewal",
    detail:
      "Plus renews every month or year until you cancel. You cancel with Apple or on our " +
      "website, depending on where you bought it."
  },
  {
    term: "Your records",
    detail:
      "Your health data stays yours. We don't delete it because a plan ends, and you can have it " +
      "deleted at any time."
  },
  {
    term: "Health",
    detail:
      "HealthSync copies data. It gives no medical advice, and it isn't for emergencies."
  }
];

const useLimitItems = [
  "Sync health data about another person without their permission.",
  "Try to reach storage, tokens or data that isn't yours.",
  "Overload the service, get around its limits, or resell access to it.",
  "Use HealthSync to break the law or to harm someone."
];

const planEndItems = [
  "A cancelled plan works until the time you have paid for ends.",
  "After that, HealthSync storage takes no new records. They wait on your iPhone until you start " +
    "a plan again.",
  "If you move to your own server instead, waiting records don't move with you. Sync that period " +
    "again from Apple Health.",
  "Your agents and tools can't read HealthSync storage without a plan. If you want a copy of " +
    "your records, read them through the agent address before the plan ends.",
  "We don't delete stored records because a plan ends. If you start a plan again for the same " +
    "storage, they are still there."
];

const termsStructuredData = {
  "@context": "https://schema.org",
  "@type": "WebPage",
  name: "HealthSync Terms of Use",
  description: pageDescription,
  url: absoluteUrl("/terms"),
  publisher: {
    "@type": "Organization",
    name: "HealthSync",
    url: absoluteUrl("/"),
    email: contactEmail,
    logo: {
      "@type": "ImageObject",
      url: absoluteUrl("/healthsync-logo.png")
    }
  }
};

// Each list below is rendered with one of its fields as the React key, so that field must be
// unique within the list. These checks run once, when the page module loads during the build.
assert(
  new Set(summaryItems.map((item) => item.term)).size === summaryItems.length,
  "summary terms repeat"
);
assert(new Set(useLimitItems).size === useLimitItems.length, "use limit items repeat");
assert(new Set(planEndItems).size === planEndItems.length, "plan end items repeat");
