# HealthSync

HealthSync is an open-source iPhone app that syncs selected Apple Health metrics and workouts to your own REST API or a private hosted HealthSync workspace.

[Download on the App Store](https://apps.apple.com/in/app/healthysync/id6776575569) · [User guide](https://healthysync.app/docs) · [Support](https://healthysync.app/support) · [Privacy policy](https://healthysync.app/privacy)

## Getting started

1. Install HealthSync on an iPhone running iOS 17 or later.
2. Tap **Choose where it goes** and pick a destination. HealthSync storage needs HealthSync Plus, bought in the app or on the website, whose purchase link turns it on in the app. To use your own server for free, follow the [self-hosted backend setup](backend/README.md), enter its address and upload token, and tap **Save and test**.
3. Select the data types to sync and grant Apple Health read access. On Home, tap **Keep screen on and sync** if offered or **Sync the last 24 hours** for recent samples. Check that something was sent in **Activity**.

See the [sync guide](https://healthysync.app/docs/sync) for automatic sync, Shortcuts, resumable historical imports, and workout GPS routes.

HealthSync reads Apple Health on-device through HealthKit. It never writes to Apple Health and does not upload health data until you confirm a destination. The iOS app has no analytics or third-party health SDKs.

## Source and development

| Component | Where to start |
| --- | --- |
| iOS app | [Build, test, and understand sync](HealthSync/README.md) |
| Self-hosted FastAPI and Postgres backend | [Setup and read APIs](backend/README.md) · [Upload contract](backend/UPLOAD_API.md) |
| Tencent CloudBase self-hosting | [PostgreSQL and optional MCP with Casdoor](cloudrun/health-sync-api/README.md) |
| Hosted API | [Cloudflare Worker and D1 development](cloudflare/README.md) |
| Public website and user guides | [Next.js development](web/README.md) |

See [Contributing](CONTRIBUTING.md) for testing and reporting issues.

## License

Copyright 2026 megabyte0x. Licensed under [Apache 2.0](LICENSE).
