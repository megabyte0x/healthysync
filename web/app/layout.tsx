import type { Metadata, Viewport } from "next";
import { Geist_Mono, Rethink_Sans } from "next/font/google";
import {
  absoluteUrl,
  APP_STORE_ID,
  APP_STORE_URL,
  GITHUB_URL,
  ORGANIZATION_ID,
  SITE_NAME,
  SITE_URL,
  WEBSITE_ID
} from "@/lib/site";
import "./globals.css";
import "./site.css";

const sans = Rethink_Sans({ subsets: ["latin"], variable: "--font-sans" });
const mono = Geist_Mono({ subsets: ["latin"], variable: "--font-mono" });

const siteStructuredData = {
  "@context": "https://schema.org",
  "@graph": [
    {
      "@type": "Organization",
      "@id": ORGANIZATION_ID,
      name: SITE_NAME,
      url: SITE_URL,
      logo: {
        "@type": "ImageObject",
        url: absoluteUrl("/healthsync-logo.png")
      },
      sameAs: [APP_STORE_URL, GITHUB_URL]
    },
    {
      "@type": "WebSite",
      "@id": WEBSITE_ID,
      name: SITE_NAME,
      url: SITE_URL,
      inLanguage: "en",
      publisher: {
        "@id": ORGANIZATION_ID
      }
    }
  ]
};

export const metadata: Metadata = {
  metadataBase: new URL(SITE_URL),
  title: {
    default: "HealthSync - Apple Health App Sync for Private APIs",
    template: "%s | HealthSync"
  },
  description:
    "HealthSync is a privacy-first iOS app for syncing selected Apple Health data from HealthKit " +
    "to your own backend.",
  keywords: [
    "Apple Health app sync",
    "HealthKit sync",
    "Apple Health API",
    "sync Apple Health data",
    "self-hosted health data"
  ],
  applicationName: SITE_NAME,
  itunes: { appId: APP_STORE_ID },
  category: "health data synchronization",
  alternates: {
    canonical: "/"
  },
  openGraph: {
    title: "HealthSync - Apple Health App Sync for Private APIs",
    description:
      "Privacy-first iOS Apple Health sync for selected HealthKit data and private API endpoints.",
    url: "/",
    siteName: "HealthSync",
    locale: "en_US",
    type: "website",
    images: [
      {
        url: absoluteUrl("/healthsync-logo.png"),
        width: 1024,
        height: 1024,
        alt: "HealthSync app icon"
      }
    ]
  },
  twitter: {
    card: "summary",
    title: "HealthSync - Apple Health App Sync for Private APIs",
    description:
      "Privacy-first iOS Apple Health sync for selected HealthKit data and private API endpoints.",
    images: [absoluteUrl("/healthsync-logo.png")]
  },
  robots: {
    index: true,
    follow: true
  }
};

export const viewport: Viewport = { themeColor: "#06252f" };

export default function RootLayout({
  children
}: Readonly<{
  children: React.ReactNode;
}>) {
  return (
    <html lang="en" className={`${sans.variable} ${mono.variable}`}>
      <head>
        <link
          rel="alternate"
          type="text/plain"
          href="/llms.txt"
          title="HealthSync documentation for AI assistants"
        />
      </head>
      <body>
        <script
          type="application/ld+json"
          dangerouslySetInnerHTML={{ __html: JSON.stringify(siteStructuredData) }}
        />
        {children}
      </body>
    </html>
  );
}
