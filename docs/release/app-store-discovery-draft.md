# HealthySync App Store discovery draft

**For Team review only.** This English copy and screenshot storyboard do not change the live listing, its category, or any release workflow. Confirm the copy against the candidate build before submitting anything in App Store Connect.

## Public baseline — December 16, 2026

- Listing: [HealthySync](https://apps.apple.com/app/id6776575569), app ID `6776575569`, seller Yash Garg, version 1.0.8. The [US](https://apps.apple.com/us/app/healthysync/id6776575569), [UK](https://apps.apple.com/gb/app/healthysync/id6776575569) and [India](https://apps.apple.com/in/app/healthysync/id6776575569) storefronts use **Private Health Data Sync** as the subtitle.
- Categories: **Health & Fitness** (primary) and **Developer Tools** (secondary). Free download, rated 4+. Public lookups showed six iPhone screenshots, no iPad screenshots and zero ratings in the three sampled storefronts. Keep the categories initially.
- The description leads with privacy and control, but opens with “HealthSync” rather than the public “HealthySync” name. It mentions HealthKit, selected data, Keychain, queued sync, historical backfill, custom or hosted storage, and personal dashboards. The private keyword field, store search ranking, impressions and conversion were not observed.

## Proposed English metadata

| Field | Copy | Length |
| --- | --- | ---: |
| Name — recommended | HealthySync | 11 / 30 |
| Subtitle — Arm A | Apple Health to Private API | 27 / 30 |
| Subtitle — fallback | Private Export to Your API | 26 / 30 |
| Alternate name — only if Team wants a rename | HealthySync: Health Data Sync | 29 / 30 |

Keep the existing name for the first change; a descriptive subtitle tests the value proposition without a simultaneous rebrand. Use Arm A only after review of Apple’s naming and trademark guidance; otherwise use the fallback. Pair the alternate name with the fallback, not with a subtitle that repeats “Health” or “Sync.” Do not represent these choices as App Store Product Page Optimization metadata variants: evaluate the approved subtitle change against the previous period.

**Candidate keyword field for Arm A (78 ASCII characters):**

`self-hosted,export,backup,webhook,json,workouts,steps,sleep,backfill,dashboard`

Check against the finally approved name, subtitle and localization to avoid duplicate terms (for example, remove `export` for the fallback subtitle). Research “Apple Health sync,” “HealthKit to API,” “Apple Health export,” and “self-hosted health data” as intent families, not verified rank or volume. Do not put Apple marks, competitor names, claims about unimplemented features, or unverified file formats in the keyword field.

**Description draft**

> Sync the Apple Health data you choose to your own HTTPS API or to private hosted storage. Use HealthySync to bring selected workouts, steps, sleep and more into your own dashboards and tools.
>
> - Choose which data types to sync and grant read access on your iPhone. HealthySync does not write to Apple Health.
> - Choose your storage destination: a backend you run or a private hosted workspace.
> - Run a sync from the app, or enable background sync. iOS controls when background sync can run.
> - Backfill a date range when you need older records.
> - Failed uploads are queued for retry. Your upload token is stored in Keychain.
>
> HealthySync is a personal data sync utility. It does not provide medical advice, diagnosis, or treatment.

Use “HealthySync” consistently for the listing's product name. Avoid promising continuous monitoring, a guaranteed sync interval, compatibility with every data type or platform, or hosted GPS route sync. Check capabilities against the [iOS guide](../../HealthSync/README.md), [setup guide](https://healthysync.app/docs/getting-started), and [privacy policy](https://healthysync.app/privacy).

## Screenshot storyboard

Review the existing [6.5-inch iPhone assets](../../screenshots/appstore-6_5/) against the candidate build before reusing them. The six public screenshots do not establish which of the repo’s assets are currently live. Prioritize the first three captions and make their screens legible at storefront size.

| Order | Caption | Show |
| --- | --- | --- |
| 1 | Sync selected Apple Health data | Dashboard with a successful sync and clearly synthetic data. |
| 2 | You choose what to share | Data selection, followed by the actual iOS read-permission screen if legible at storefront size. |
| 3 | Your server or private hosted storage | Destination choice with both paths visible; no real endpoint, token, or workspace identifier. |
| 4 | Pick the data types you need | Representative category toggles, not an unverified category count. |
| 5 | Backfill your history | Historical date-range controls and the real resume affordance where applicable. |
| 6 | See what synced | A synthetic success and pending status; do not show real samples or account details. |

Review screenshots for real health values, credentials, identifiable names, workspace IDs, personal URLs and notifications. Check that labels, permissions and destination choices match the released UI. Do not submit draft images, or change the listing while reviewing this document.

## Approval and measurement

1. Team approves the name/subtitle, description, keyword field and screenshot order against Apple's [product page guidance](https://developer.apple.com/app-store/product-page/) and [App Review Guidelines](https://developer.apple.com/app-store/review/guidelines/). Use the [release checklist](app-review-resubmission.md) to verify actual onboarding.
2. Before an approved listing change, capture a 28-day aggregate baseline per English storefront where available: App Store Search impressions and product-page views, first-time downloads, and product-page conversion. Keep low-volume metrics marked as insufficient rather than claiming a change.
3. Recheck after 28 comparable days using the same storefronts and visible source breakdown. Annotate app releases, website changes, campaigns and the D1 outage separately; don't assume an increase in installs caused more syncs.
4. Track the Team’s primary outcome separately: workspaces synced in the last 30 days (91 on December 16, depressed by the D1 outage). Use the existing workspace metric and approved aggregates only, without health records or workspace IDs in this report.
