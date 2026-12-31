import Image from "next/image";
import { BatchTrip } from "@/components/home/BatchTrip";
import { CodeSample } from "@/components/home/CodeSample";
import { ContractTabs } from "@/components/home/ContractTabs";
import { DayAsChart, DayAsRecords } from "@/components/home/DayCharts";
import { DayDone } from "@/components/home/DayDone";
import { SyncDay } from "@/components/home/SyncDay";
import { TypePicker } from "@/components/home/TypePicker";
import { Icon } from "@/components/Icon";
import { SiteFooter, SiteHeader } from "@/components/SiteChrome";
import { assert } from "@/lib/assert";
import { healthTypeCount } from "@/lib/healthTypes";
import { stepSummary, threadSteps } from "@/lib/sampleDay";
import { absoluteUrl, APP_STORE_URL, GITHUB_URL, ORGANIZATION_ID } from "@/lib/site";
import "./home.css";

// The home page is built from one named component per section, so that each stays short enough
// to read on one screen. The page keeps only the order of the sections. One hour of steps, 1,243 of
// them, runs through the page: it is a bar in the opening day, a row in the batch, a value in the
// request, and part of the agent's summary.
export default function Home() {
  return (
    <main className="hp">
      <script
        type="application/ld+json"
        dangerouslySetInnerHTML={{ __html: JSON.stringify(homeStructuredData) }}
      />
      <SiteHeader />
      <HomeHero />
      <BatchTrip />
      <HomeDataTypes />
      <HomeDestinations />
      <HomeDevelopers />
      <HomeSetup />
      <HomePrivacy />
      <HomeFaq />
      <HomeClose />
      <SiteFooter />
    </main>
  );
}

function HomeHero() {
  return (
    <section className="hp-hero" aria-labelledby="hero-title">
      <div className="hp-shell hp-hero-copy">
        <h1 id="hero-title">
          Your Apple Health data, <span>synced to an API you own.</span>
        </h1>
        <div className="hp-hero-row">
          <p>
            HealthSync runs on your iPhone, reads only the types you turn on, and sends them to
            your own server or to private hosted storage. Dashboards, databases, and AI agents
            read them from there.
          </p>
          <div className="hp-actions">
            <AppStoreButton />
            <a className="hp-button" href="/apple-health-app-sync">How the sync works</a>
          </div>
        </div>
      </div>
      <SyncDay chart={<DayAsChart />} records={<DayAsRecords />} />
      <p className="hp-shell hp-hero-note">
        Sample data. Drag the line to move the last sync.
      </p>
    </section>
  );
}

function HomeDataTypes() {
  return (
    <section className="hp-section" id="data-types" aria-labelledby="data-title">
      <div className="hp-shell">
        <header className="hp-head">
          <h2 id="data-title">
            {healthTypeCount} kinds of health data. You decide which ones leave.
          </h2>
          <p>
            Turn on a whole category or a single type. HealthSync asks Apple Health for read access
            to those and nothing else.{" "}
            <a className="hp-inline" href="/support#data-types">See the export format</a>
          </p>
        </header>
        <TypePicker />
      </div>
    </section>
  );
}

function HomeDestinations() {
  return (
    <section className="hp-places" id="storage" aria-labelledby="places-title">
      <h2 id="places-title" className="hp-hidden">Two places your data can go</h2>
      <div className="hp-place hp-place-own">
        <h3>Send it to your own server.</h3>
        <p>
          Run the included FastAPI and Postgres backend, or accept the same request in your own
          code. Your records never pass through ours.
        </p>
        <pre tabIndex={0} aria-label="Commands to start the server">{serverCommands}</pre>
        <p className="hp-price"><strong>Free</strong> and open source</p>
        <a className="hp-button" href="/docs/self-hosting">Set up a server</a>
      </div>
      <div className="hp-place hp-place-hosted">
        <h3>Or let us store it for you.</h3>
        <p>
          Hosted storage gives you a private workspace, a sync address, and a read-only address for
          your AI agent. There is no server to run.
        </p>
        <dl>
          <div><dt>Monthly</dt><dd>$5</dd></div>
          <div><dt>Yearly</dt><dd>$15</dd></div>
        </dl>
        <p className="hp-price">
          <strong>HealthSync Plus</strong> is the plan for it. Many countries pay less.
        </p>
        <a className="hp-button" href="/billing">See your price</a>
      </div>
    </section>
  );
}

function HomeDevelopers() {
  return (
    <section className="hp-section hp-dark" id="developers" aria-labelledby="dev-title">
      <div className="hp-shell hp-contract">
        <header>
          <h2 id="dev-title">One POST in. Plain JSON out.</h2>
          <p>
            Metrics, workouts, and deletions arrive in a single request with a bearer token. IDs
            come from Apple Health and stay the same, so you can upsert on every retry.
          </p>
          <div className="hp-actions">
            <a className="hp-button" href="/support#api">API reference</a>
            <a className="hp-inline" href={GITHUB_URL}>Source on GitHub</a>
          </div>
        </header>
        <ContractTabs
          tabs={contractSamples.map(({ source, ...tab }) => ({
            ...tab, code: <CodeSample source={source} />
          }))}
        />
      </div>
    </section>
  );
}

function HomeSetup() {
  assert(steps.length === 3, "the heading promises three steps");

  return (
    <section className="hp-section hp-soft" id="how-it-works" aria-labelledby="how-title">
      <div className="hp-shell">
        <header className="hp-head">
          <h2 id="how-title">Three steps on your iPhone, then it runs by itself.</h2>
        </header>
        <ol className="hp-steps">
          {steps.map((step) => (
            <li key={step.title}>
              <div>
                <h3>{step.title}</h3>
                <p>{step.body}</p>
              </div>
              <div className="hp-phone">
                <Image src={step.screen} alt={step.alt} width={640} height={1387} />
              </div>
            </li>
          ))}
        </ol>
      </div>
    </section>
  );
}

function HomePrivacy() {
  return (
    <section className="hp-section" id="privacy" aria-labelledby="privacy-title">
      <div className="hp-shell hp-privacy">
        <header>
          <h2 id="privacy-title">What it can do, and what it never does.</h2>
          <p>
            The app and the server are open source, so you can check every line of this list.{" "}
            <a className="hp-inline" href="/privacy">Read the privacy policy</a>
          </p>
        </header>
        <PrivacyList title="HealthSync can" icon="check" items={allowed} />
        <PrivacyList title="HealthSync never" icon="cross" items={refused} />
      </div>
    </section>
  );
}

function PrivacyList({ title, icon, items }: { title: string; icon: string; items: string[] }) {
  return (
    <div className={`hp-can hp-can-${icon}`}>
      <h3>{title}</h3>
      <ul>
        {items.map((item) => (
          <li key={item}><Icon name={icon} />{item}</li>
        ))}
      </ul>
    </div>
  );
}

function HomeFaq() {
  return (
    <section className="hp-section hp-faq" id="faq" aria-labelledby="faq-title">
      <div className="hp-shell hp-split">
        <div>
          <h2 id="faq-title">Before you install it</h2>
          <p>
            More answers are in the <a className="hp-inline" href="/docs">documentation</a> and on
            the <a className="hp-inline" href="/support">support page</a>.
          </p>
        </div>
        <div className="faq-list">
          {faqItems.map((item) => (
            <details key={item.question}>
              <summary>{item.question}</summary>
              <p>{item.answer}</p>
            </details>
          ))}
        </div>
      </div>
    </section>
  );
}

function HomeClose() {
  return (
    <section className="hp-close" aria-labelledby="final-title">
      <div className="hp-shell">
        <h2 id="final-title">Own your Apple Health data.</h2>
        <div className="hp-actions">
          <AppStoreButton />
          <a className="hp-button" href="/docs/getting-started">Read the setup guide</a>
        </div>
        <p>Free on iPhone. Needs iOS 17 or later.</p>
      </div>
      <DayDone chart={<DayAsChart />} records={<DayAsRecords />} />
    </section>
  );
}

function AppStoreButton() {
  return (
    <a className="hp-button hp-store" href={APP_STORE_URL}>
      <svg aria-hidden="true" viewBox="0 0 24 24">
        <path d={appleLogoPath} />
      </svg>
      Download on the App Store
    </a>
  );
}

const appleLogoPath = [
  "M16.4 12.6c0-2.4 2-3.6 2.1-3.7-1.1-1.7-2.9-1.9-3.5-1.9-1.5-.2-2.9.9-3.7.9-.8 ",
  "0-1.9-.9-3.2-.8-1.6 0-3.1 1-4 2.4-1.7 3-.4 7.4 1.2 9.8.8 1.2 1.8 2.5 3 2.4 1.2 ",
  "0 1.7-.8 3.1-.8 1.5 0 1.9.8 3.2.8 1.3 0 2.2-1.2 3-2.4.9-1.4 1.3-2.7 1.3-2.8 0 ",
  "0-2.5-1-2.5-3.9ZM14 5.4c.7-.8 1.1-1.9 1-3-1 0-2.1.7-2.8 1.5-.6.7-1.2 1.8-1 2.9 ",
  "1.1.1 2.1-.6 2.8-1.4Z"
].join("");

const serverCommands = `git clone ${GITHUB_URL}.git
cd healthysync
cp .env.example .env   # add your tokens
docker compose up --build`;

const steps = [
  {
    screen: "/screens/01-onboarding.webp",
    alt: "HealthSync onboarding screen with hosted storage and controlled sync options",
    title: "Choose where it goes",
    body:
      "Pick hosted storage or type in your server's address and token. Nothing is chosen for you."
  },
  {
    screen: "/screens/02-health-access-prompt.webp",
    alt: "Apple Health permission sheet asking to allow HealthSync to read selected data",
    title: "Allow read access",
    body: "Apple's own screen asks you, type by type. You can change your mind in Settings."
  },
  {
    screen: "/screens/06-historical-sync.webp",
    alt: "HealthSync historical sync screen with a start and end date",
    title: "Send your history",
    body: "Pick any date range and send it once. New records follow in the background."
  }
];

const allowed = [
  "Read the Apple Health types you turn on",
  "Send them to the one address you set",
  "Keep unsent batches on your iPhone until they arrive",
  "Store your tokens in the iOS Keychain"
];

const refused = [
  "Writes to Apple Health",
  "Puts analytics, ads, or tracking in the app",
  "Shows your health data to this website",
  "Writes your tokens to its logs"
];

const faqItems = [
  {
    question: "Where can I download HealthSync?",
    answer: "HealthSync is available from the App Store for iPhone."
  },
  {
    question: "Is HealthSync free?",
    answer:
      "Yes. HealthSync is free to download from the App Store, and the source code is open under " +
      "Apache-2.0."
  },
  {
    question: "Will this website read my Apple Health data?",
    answer:
      "No. Apple Health permissions are handled inside the iOS app, and this website never " +
      "reads or stores your Apple Health data."
  },
  {
    question: "Can I choose what HealthSync syncs?",
    answer:
      "Yes. HealthSync lets you choose the health data types and sync timing from inside the " +
      "iOS app."
  },
  {
    question: "Do I need my own server?",
    answer:
      "No. You can choose to create a private hosted workspace. You can switch to " +
      "your own backend at any time in Settings."
  },
  {
    question: "How often does HealthSync sync in the background?",
    answer:
      "Choose hourly, daily, or off. iOS decides when background sync actually runs, so hourly " +
      "is not guaranteed. Sync when I open the app is a separate setting."
  }
];

const contractSamples = [
  {
    id: "upload",
    label: "The upload",
    note: "What your iPhone sends for one hour of walking.",
    source: `POST /api/apple-health/sync
Authorization: Bearer ••••••••

{
  "schema_version": 2,
  "device_id": "3F2A…",
  "export_id": "b1c4…",
  "timezone": "Europe/Berlin",
  "metrics": [
    {
      "id": "healthkit:9E1D…",
      "type": "step_count",
      "value": ${threadSteps},
      "unit": "count",
      "start_at": "2026-10-16T06:00:00Z",
      "end_at": "2026-10-16T07:00:00Z"
    }
  ],
  "workouts": [ … ],
  "deletions": [ … ]
}`
  },
  {
    id: "answer",
    label: "The answer",
    note: "What the included server says back. Any 2xx status takes the batch off the queue.",
    source: `HTTP/1.1 200 OK
Content-Type: application/json

{
  "ok": true,
  "received": 3,
  "duplicates": 0,
  "deleted": 0
}`
  },
  {
    id: "read",
    label: "Read it back",
    note: "The same hour, read from your own server.",
    source: `GET /api/apple-health/metrics?type=step_count
Authorization: Bearer ••••••••

{
  "items": [
    {
      "id": "healthkit:9E1D…",
      "type": "step_count",
      "value": ${threadSteps},
      "unit": "count",
      "local_date": "2026-10-16",
      "timezone": "Europe/Berlin",
      "source_name": "iPhone"
    }
  ],
  "page": { "limit": 100, "offset": 0, "has_more": false }
}`
  },
  {
    id: "agent",
    label: "For an AI agent",
    note: "Hosted storage has a read-only address that adds up each day.",
    source: `GET /api/agent/health-data
Authorization: Bearer ••••••••

{
  "metric_daily_summaries": [
    {
      "local_date": "2026-10-16",
      "type": "step_count",
      "unit": "count",
      "sample_count": ${stepSummary.count},
      "total_value": ${stepSummary.total},
      "minimum_value": ${stepSummary.minimum},
      "maximum_value": ${stepSummary.maximum}
    }
  ],
  "workout_daily_summaries": [ … ],
  "metrics": [ … ]
}`
  }
];

const homeStructuredData = {
  "@context": "https://schema.org",
  "@graph": [
    {
      "@type": "SoftwareApplication",
      "@id": absoluteUrl("/#software-application"),
      name: "HealthSync",
      applicationCategory: "HealthApplication",
      applicationSubCategory: "Health data synchronization",
      operatingSystem: "iOS",
      url: absoluteUrl("/"),
      description:
        "Privacy-first iOS app for syncing selected Apple Health data from HealthKit to a " +
        "private backend API.",
      image: absoluteUrl("/healthsync-logo.png"),
      author: {
        "@id": ORGANIZATION_ID
      },
      offers: {
        "@type": "Offer",
        price: "0",
        priceCurrency: "USD",
        availability: "https://schema.org/InStock",
        url: APP_STORE_URL
      },
      featureList: [
        "Apple Health app sync through HealthKit",
        "Private REST backend uploads",
        "Selected HealthKit data type toggles",
        "Automatic HealthKit change delivery and scheduled catch-up",
        "Queued retry for failed sync batches",
        "Backfill of historical Apple Health data",
        "Read-only AI agent endpoint for hosted workspaces",
        "No website access to Apple Health data"
      ],
      sameAs: [APP_STORE_URL, GITHUB_URL]
    },
    {
      "@type": "FAQPage",
      "@id": absoluteUrl("/#faq"),
      mainEntity: faqItems.map((item) => ({
        "@type": "Question",
        name: item.question,
        acceptedAnswer: {
          "@type": "Answer",
          text: item.answer
        }
      }))
    }
  ]
};

// Each list below is rendered with one of its fields as the React key, so that field must be
// unique within the list. These checks run once, when the page module loads during the build.
assert(new Set(steps.map((step) => step.title)).size === steps.length, "step titles repeat");
assert(new Set([...allowed, ...refused]).size === allowed.length + refused.length, "items repeat");
assert(
  new Set(contractSamples.map(({ id }) => id)).size === contractSamples.length,
  "contract sample ids repeat"
);
assert(new Set(faqItems.map((item) => item.question)).size === faqItems.length, "FAQs repeat");
