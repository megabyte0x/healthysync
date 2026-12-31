import { assert, AssertionError } from "./assert";
import { absoluteUrl, APP_STORE_URL, GITHUB_URL } from "./site";

// The setup guides are written once here and rendered twice: as HTML pages under /docs and as
// Markdown under /docs/{slug}/index.md for AI assistants. Keeping one source means the two
// versions cannot drift apart.

export type DocBlock =
  | { kind: "paragraph"; text: string }
  | { kind: "list"; items: string[] }
  | { kind: "steps"; items: string[] }
  | { kind: "callout"; tone: "note" | "warning"; title: string; text: string }
  | { kind: "table"; headers: [string, string]; rows: [string, string][] }
  | { kind: "code"; language: string; text: string }
  | { kind: "link"; label: string; href: string };

export type Guide = {
  slug: string;
  title: string;
  description: string;
  sections: { id: string; title: string; blocks: DocBlock[] }[];
};

type GuideSection = Guide["sections"][number];

// Every collection in a guide has an upper bound, so that a slip while editing the content (a
// pasted dump, a duplicated section) fails the build instead of producing an unbounded page.
const guideCountMax = 16;
const sectionCountMax = 16;
const blockCountMax = 16;
const listItemCountMax = 16;

// Slugs and section ids become URL path segments and fragment ids, so they stay lower-case words
// joined by hyphens.
const identifierPattern = /^[a-z0-9]+(?:-[a-z0-9]+)*$/;

export const guides: Guide[] = [
  {
    slug: "getting-started",
    title: "Getting started",
    description:
      "Choose hosted storage or your own server, connect Apple Health, and verify your first " +
      "sync.",
    sections: [
      {
        id: "choose-storage",
        title: "1. Choose where your data goes",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Install HealthSync on an iPhone running iOS 17 or later. Tap Continue to open " +
              "the destination picker, then follow the hosted or self-hosted path below."
          },
          {
            kind: "callout",
            tone: "note",
            title: "Confirm a destination before connecting Apple Health",
            text: "Neither destination is selected on a fresh install."
          },
          {
            kind: "link",
            label: "Download HealthSync",
            href: APP_STORE_URL
          }
        ]
      },
      {
        id: "hosted-storage",
        title: "Hosted storage: no server setup",
        blocks: [
          {
            kind: "steps",
            items: [
              "Choose HealthSync storage. It needs HealthSync Plus. Buy it in the app, or on " +
                "this website and then open your purchase link on the iPhone.",
              "When the app says hosted storage is ready, tap Continue."
            ]
          },
          {
            kind: "link",
            label: "Next: connect Apple Health and verify your first sync",
            href: "/docs/getting-started#connect"
          }
        ]
      },
      {
        id: "self-hosted-storage",
        title: "Your own backend: confirm your server",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Run the FastAPI server with Postgres or use your own compatible API. A managed " +
              "Postgres database alone is not a sync endpoint. You operate the API, database, " +
              "HTTPS, backups, and updates; you do not need Xcode to run the server."
          },
          {
            kind: "link",
            label: "Set up your own server",
            href: "/docs/self-hosting"
          },
          {
            kind: "steps",
            items: [
              "Select My own backend in the destination picker.",
              "Enter the base URL your iPhone can reach, without /api/apple-health/sync, " +
                "and the upload token (API_TOKEN for a standard self-hosted install).",
              "Tap Save and Test. Once the app confirms the test upload was accepted, tap Continue."
            ]
          },
          {
            kind: "link",
            label: "Next: connect Apple Health and verify your first sync",
            href: "/docs/getting-started#connect"
          }
        ]
      },
      {
        id: "connect",
        title: "2. Connect Apple Health",
        blocks: [
          {
            kind: "paragraph",
            text:
              "On the Health Data screen, pick a preset or individual data types. Include at " +
              "least one type you can see in Apple Health. Tap Allow Health Access and allow " +
              "HealthSync to read the types you want to sync. The app never writes to Apple Health."
          }
        ]
      },
      {
        id: "first-sync",
        title: "3. Verify a real sync",
        blocks: [
          {
            kind: "steps",
            items: [
              "On the dashboard, tap Keep Screen On & Sync when First Apple Health Sync is " +
                "offered, and leave the app open. You can also run Sync Last 24 Hours for " +
                "recent samples or Sync historical data for a specific older range.",
              "Check Recent Activity or Sync Logs for an upload with actual records.",
              "For your own backend, fetch /api/apple-health/metrics or " +
                "/api/apple-health/workouts with API_TOKEN. For hosted storage, use the private " +
                "agent endpoint and read-only agent token."
            ]
          },
          {
            kind: "callout",
            tone: "note",
            title: "A connection test is not a real upload",
            text:
              "Save and Test sends no Apple Health records. A successful /health response " +
              "only confirms the API responds. If no records appear, check the selected types, " +
              "Apple Health read access, and date range."
          },
          {
            kind: "link",
            label: "Read your data with an agent",
            href: "/docs/agent-access"
          }
        ]
      },
      {
        id: "background-sync",
        title: "4. Set your sync preferences",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Open Settings → Sync Controls to set background frequency or independently " +
              "enable Sync when I open the app. Background sync is best effort: iOS controls " +
              "when the app runs."
          },
          {
            kind: "link",
            label: "Set up automatic sync, Shortcuts, or historical imports",
            href: "/docs/sync"
          }
        ]
      }
    ]
  },
  {
    slug: "sync",
    title: "Sync and Shortcuts",
    description:
      "Choose how sync runs, check background activity, use Shortcuts, and resume historical " +
      "imports or export workout GPS routes.",
    sections: [
      {
        id: "automatic-sync",
        title: "Choose when sync runs",
        blocks: [
          {
            kind: "paragraph",
            text: "Open Settings → Sync Controls to manage automatic sync."
          },
          {
            kind: "table",
            headers: ["Mode", "When it runs"],
            rows: [
              ["Background Sync", "Choose Hourly best-effort (the fresh-install default), " +
                "Daily best-effort, or Off. iOS decides when the app actually wakes."],
              ["Sync when I open the app", "Turn on this separate toggle to request an " +
                "incremental sync when the app returns to the foreground, even when " +
                "Background Sync is Off."],
              ["Manual sync", "Use Sync Last 24 Hours for recent samples or Sync historical " +
                "data on the dashboard for a chosen range, without waiting for iOS scheduling."]
            ]
          },
          {
            kind: "callout",
            tone: "note",
            title: "Hourly is best effort",
            text: "An hourly preference is not a guaranteed upload interval."
          }
        ]
      },
      {
        id: "background-diagnostics",
        title: "Check background wakes and uploads",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Open Settings → Background Wake Diagnostics. Next iOS refresh request is " +
              "the earliest requested time, not a confirmed wake. Compare Last background " +
              "wake with Last upload attempt and Last upload success. A wake can find no " +
              "new data and finish without any upload."
          },
          {
            kind: "paragraph",
            text:
              "Recent diagnostic history shows the source and outcome of recorded syncs, " +
              "including Shortcuts runs and the reason a run was skipped. Diagnostics store " +
              "timestamps and status, not health values or credentials. Apple Health can't " +
              "be read while the iPhone is locked, so a locked wake only sends uploads that " +
              "were already waiting and new data syncs after you unlock. Low Power Mode, " +
              "rebooting, or force-quitting can also delay background work."
          }
        ]
      },
      {
        id: "shortcuts",
        title: "Sync and check status with Apple Shortcuts",
        blocks: [
          {
            kind: "paragraph",
            text:
              "In Apple's Shortcuts app, add an action from HealthSync. Confirm your " +
              "destination, grant Apple Health read access, and finish initial import " +
              "before using the sync actions. Runs show in Background Wake Diagnostics " +
              "with their result, including runs that stopped early."
          },
          {
            kind: "table",
            headers: ["Action", "What it does"],
            rows: [
              ["Sync Now", "Opens HealthSync and runs an incremental sync."],
              ["Sync Now in Background", "Runs the same incremental sync without opening " +
                "HealthSync, also from an automation on a locked iPhone. Apple Health can't " +
                "be read while the iPhone is locked, so a locked run only sends uploads that " +
                "were already waiting; new data syncs on the next run after you unlock. A " +
                "Shortcuts trigger does not guarantee delivery."],
              ["Get Last Sync Status", "Returns the timestamp and result of the most recent " +
                "recorded finished sync, regardless of how it started. It does not start " +
                "a sync or return health records, credentials, or server addresses. It " +
                "requires an unlocked iPhone."]
            ]
          }
        ]
      },
      {
        id: "daily-statistics",
        title: "Read daily totals with Shortcuts",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Get Daily Health Statistics reads fresh steps, active energy, and resting " +
              "energy totals from Apple Health and returns JSON. It requires existing read " +
              "access and does not upload to your sync destination or change sync progress."
          },
          {
            kind: "paragraph",
            text:
              "Choose the metrics and set Start Date and End Date (Exclusive) to local " +
              "midnights. Time Zone accepts an IANA name such as America/New_York; leaving " +
              "it blank uses the iPhone's time zone. For today, choose today's midnight " +
              "through tomorrow's midnight. The result only covers elapsed time; empty " +
              "results do not mean zero or prove there is no data."
          },
          {
            kind: "link",
            label: "Daily statistics JSON format",
            href: `${GITHUB_URL}/tree/main/HealthSync#shortcuts-daily-statistics`
          }
        ]
      },
      {
        id: "historical-sync",
        title: "Import or resume historical data",
        blocks: [
          {
            kind: "steps",
            items: [
              "On the dashboard, open Sync historical data and choose a date range.",
              "Choose a data detail. Daily summaries is the default. Original blood oxygen & HRV " +
                "sends individual readings for those two types; other quantity metrics still " +
                "use daily summaries.",
              "Tap Keep Screen On & Sync. If interrupted, return to Historical Sync and tap " +
                "Resume Previous Sync under Interrupted Historical Sync."
            ]
          },
          {
            kind: "paragraph",
            text:
              "HealthSync uses saved progress, date range, and data detail. If resume is " +
              "unavailable, check that the original destination and selected Health data " +
              "types are still in use."
          },
          {
            kind: "callout",
            tone: "warning",
            title: "Custom servers must deduplicate records",
            text:
              "Retries and overlapping imports can submit the same records again, even " +
              "under a different batch export_id. Custom servers must deduplicate repeated " +
              "record IDs within the authenticated workspace, originating device, and record " +
              "kind. Deduplicating batches by export_id alone is not enough. HealthSync's " +
              "included server handles this."
          },
          {
            kind: "link",
            label: "Upload API: retries and deletions",
            href: `${GITHUB_URL}/blob/main/backend/UPLOAD_API.md#retries-and-deletions`
          }
        ]
      },
      {
        id: "workout-gps-routes",
        title: "Export workout GPS routes to your own backend",
        blocks: [
          {
            kind: "paragraph",
            text:
              "GPS routes are off by default and only supported with a compatible custom " +
              "backend. Select Workouts and turn on Include workout GPS routes in onboarding " +
              "or Settings → Health Data. Tap Allow Health Access during onboarding or Save " +
              "selection in Settings, and grant route read access when Apple Health asks."
          },
          {
            kind: "paragraph",
            text:
              "Routes are available only if Apple Health has a route for the workout. HealthSync " +
              "does not request route access or send routes to hosted storage. Ordinary workout " +
              "sync continues if a custom server does not support route uploads."
          },
          {
            kind: "callout",
            tone: "warning",
            title: "Routes contain precise location data",
            text: "GPS points can reveal home and frequently visited places."
          },
          {
            kind: "link",
            label: "Upload API: workout routes",
            href: `${GITHUB_URL}/blob/main/backend/UPLOAD_API.md#workout-routes`
          }
        ]
      }
    ]
  },
  {
    slug: "self-hosting",
    title: "Server setup",
    description:
      "Run the HealthSync API and Postgres with Docker, or connect the API to a managed " +
      "database.",
    sections: [
      {
        id: "requirements",
        title: "1. Get the server code",
        blocks: [
          {
            kind: "paragraph",
            text:
              "You need Git, Python 3.11 or newer for the token helper, and Docker with Compose. " +
              "Docker Desktop works for local testing; a Linux server with Docker works for " +
              "production. Run the following commands from the repository root."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              `git clone ${GITHUB_URL}.git`,
              "cd healthysync",
              "cp .env.example .env",
              "python3 -m backend.scripts.generate_token",
              "python3 -m backend.scripts.generate_token"
            ].join("\n")
          }
        ]
      },
      {
        id: "configure",
        title: "2. Configure secrets",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Edit .env before starting the server. Replace POSTGRES_PASSWORD with a long " +
              "random password, API_TOKEN with the first generated token, and TOKEN_HASH_SECRET " +
              "with the second. Use a URL-safe database password (letters and digits are " +
              "sufficient) because Compose inserts it into the database connection URL. Keep " +
              ".env private and uncommitted."
          },
          {
            kind: "list",
            items: [
              "API_TOKEN: the credential used by the standard self-hosted app and read APIs. " +
                "It allows uploads as well as reads.",
              "TOKEN_HASH_SECRET: a separate HMAC secret required by the API. Preserve it " +
                "across restarts and upgrades; changing it invalidates existing hosted tokens.",
              "POSTGRES_DB and POSTGRES_USER: default to healthsync.",
              "API_HOST_PORT: defaults to 8080. POSTGRES_HOST_PORT: defaults to 15432.",
              "HOSTED_PROVISIONING_ENABLED: leave false for the standard self-hosted setup."
            ]
          }
        ]
      },
      {
        id: "start",
        title: "3. Start and check the API",
        blocks: [
          {
            kind: "code",
            language: "bash",
            text: [
              "docker compose config --quiet",
              "docker compose up --build --wait --wait-timeout 120",
              "docker compose ps",
              "curl --fail --max-time 5 http://127.0.0.1:8080/ready"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              'The readiness endpoint returns {"ok":true} once the API can query Postgres. ' +
              "A 503 means the database check failed; /health only confirms the API process " +
              "responds. The API container runs migrations before starting FastAPI. " +
              "Postgres data is stored in the " +
              "healthsync-postgres-data named volume and survives normal container restarts. Do " +
              "not run docker compose down -v unless you intend to delete the database."
          },
          {
            kind: "paragraph",
            text:
              "To verify an authenticated database read, set API_TOKEN in your shell to the " +
              "value saved in .env, then run:"
          },
          {
            kind: "code",
            language: "bash",
            text: [
              'curl --fail -H "Authorization: Bearer $API_TOKEN" \\',
              '  "http://127.0.0.1:8080/api/apple-health/metrics?limit=10"'
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "An empty items array is expected before your first upload. If you change " +
              "API_HOST_PORT, use that port in these checks."
          },
          {
            kind: "link",
            label: "Post and read a synthetic sync on a disposable instance",
            href: `${GITHUB_URL}/blob/main/backend/README.md#synthetic-first-sync`
          }
        ]
      },
      {
        id: "https",
        title: "4. Make the API reachable over HTTPS",
        blocks: [
          {
            kind: "paragraph",
            text:
              "For production, point a domain at your server and place the API behind an HTTPS " +
              "reverse proxy. For example, if Caddy runs directly on the same server, add the " +
              "following site block to its configuration and replace api.example.com with your " +
              "domain. Allow the proxy's HTTP/HTTPS ports through your firewall and ensure " +
              "certificate issuance can reach the server."
          },
          {
            kind: "code",
            language: "text",
            text: [
              "api.example.com {",
              "    reverse_proxy 127.0.0.1:8080",
              "}"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "The supplied Compose file publishes both database and API ports on all " +
              "interfaces. With a proxy running on the host, change the db ports entry to the " +
              "first line below and the api ports entry to the second line. Keep Postgres " +
              "private. A proxy running in a container needs a shared Docker network and the " +
              "api:8080 service address instead of host loopback."
          },
          {
            kind: "code",
            language: "yaml",
            text: [
              '"127.0.0.1:${POSTGRES_HOST_PORT:-15432}:5432"',
              '"127.0.0.1:${API_HOST_PORT:-8080}:8080"'
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "Apply port changes with docker compose up -d. Check " +
              "https://api.example.com/health from a device outside the server, then repeat an " +
              "authenticated read through HTTPS."
          }
        ]
      },
      {
        id: "iphone",
        title: "5. Connect your iPhone",
        blocks: [
          {
            kind: "list",
            items: [
              "In the destination picker during onboarding, or in Settings on an existing " +
                "install, choose My own backend.",
              "Set the backend URL to your HTTPS base URL, such as https://api.example.com, " +
              "and the auth token to API_TOKEN. Tap Save and Test.",
              "Grant Apple Health read permissions, run Sync Last 24 Hours, and inspect Sync Logs.",
              "Repeat the metrics or workouts fetch after uploading to confirm the records " +
                "were persisted.",
              "For same-Wi-Fi testing only, use http://<server-lan-ip>:8080 and allow iOS " +
                "Local Network access. 127.0.0.1 on an iPhone refers to the phone itself. The " +
                "simulator can use http://127.0.0.1:8080 when the server runs on its Mac."
            ]
          },
          {
            kind: "link",
            label: "Back up and maintain your server",
            href: "/docs/operations"
          }
        ]
      },
      {
        id: "managed-postgres",
        title: "Alternative: use a managed Postgres database",
        blocks: [
          {
            kind: "paragraph",
            text:
              "You can run the same FastAPI service against a managed Postgres database. Obtain " +
              "the provider's connection string and required TLS settings. Set DATABASE_URL " +
              "explicitly where the API runs; the supplied Compose stack constructs its own " +
              "local database URL and does not use this alternative automatically."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              "python3 -m venv .venv",
              "source .venv/bin/activate",
              "pip install -r backend/requirements.txt",
              "export DATABASE_URL='postgresql+psycopg://USER:PASSWORD@HOST:PORT/DATABASE'",
              'export API_TOKEN="$(python3 -m backend.scripts.generate_token)"',
              'export TOKEN_HASH_SECRET="$(python3 -m backend.scripts.generate_token)"',
              "alembic upgrade head",
              "uvicorn backend.main:app --host 0.0.0.0 --port 8080"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "Replace the connection-string placeholders, percent-encode special characters in " +
              "credentials, and apply the provider's TLS requirements. Save the generated " +
              "secrets securely and configure your service manager to reuse them on restart. Put " +
              "the API behind HTTPS as above. The iPhone receives only the API base URL and " +
              "API_TOKEN; database credentials stay on the server."
          },
          {
            kind: "link",
            label: "Optional: provision workspaces with read-only agent tokens",
            href: "/docs/agent-access#your-own-service"
          }
        ]
      }
    ]
  },
  {
    slug: "operations",
    title: "Server operations",
    description:
      "Back up Postgres, apply updates, manage credentials, and troubleshoot sync failures.",
    sections: [
      {
        id: "backups",
        title: "Back up the database and configuration",
        blocks: [
          {
            kind: "paragraph",
            text:
              "For the Docker stack, create a Postgres custom-format backup from the repository " +
              "root. Choose a new filename for each backup so you do not overwrite the previous " +
              "one."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              "docker compose exec -T db sh -c 'pg_dump -U \"$POSTGRES_USER\" -d " +
                "\"$POSTGRES_DB\" -Fc' > healthsync-backup.dump",
              "docker compose exec -T db pg_restore --list < healthsync-backup.dump"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "The archive listing confirms that the dump is readable, but it does not prove " +
              "recovery works. Test a restore into a separate, empty database in an isolated " +
              "environment using pg_restore with --exit-on-error, then verify expected tables " +
              "and record counts. Never test a restore over your live database."
          },
          {
            kind: "paragraph",
            text:
              "Keep encrypted backups off the server and retain a secure copy of .env, " +
              "especially TOKEN_HASH_SECRET, along with the deployed Git revision. Database " +
              "dumps contain private health data. For managed Postgres, also configure and test " +
              "the provider's backup and restore process. A Docker volume alone is not a backup."
          }
        ]
      },
      {
        id: "updates",
        title: "Apply updates",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Back up the database and configuration first, record the current Git revision, " +
              "and review the incoming changes. From your deployment checkout, run:"
          },
          {
            kind: "code",
            language: "bash",
            text: [
              "git rev-parse HEAD",
              "git pull --ff-only",
              "docker compose up --build --wait --wait-timeout 120",
              "docker compose ps",
              "curl --fail --max-time 5 http://127.0.0.1:8080/ready"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "Keep your existing secrets. The rebuilt API container applies migrations on " +
              "startup. Verify an authenticated read and a real iPhone upload after updating. " +
              "For manual deployments, update dependencies, run alembic upgrade head, and " +
              "restart your API service. Code rollback alone may not undo schema changes; plan " +
              "database recovery before rolling back a migration."
          }
        ]
      },
      {
        id: "credentials",
        title: "Manage credentials",
        blocks: [
          {
            kind: "list",
            items: [
              "Self-hosted API_TOKEN: generate a replacement, update .env, run docker compose " +
                "up -d api to recreate the service with the new environment, and update the " +
                "iPhone and any trusted readers. Old credentials stop working when the new " +
                "configuration takes effect.",
              "Hosted agent token: use Refresh read-only agent token in the app's Agent " +
                "Access Details, then update your agent's credential store. Previous agent " +
                "tokens for that workspace are revoked.",
              "TOKEN_HASH_SECRET: preserve it. Changing it makes existing hosted ingest and " +
                "agent tokens unusable; it is not the routine way to rotate one token.",
              "Reset Hosted Storage deletes the current hosted workspace data when the saved " +
                "token is valid, then creates a new workspace and credentials. Use agent-token " +
                "refresh when only the agent credential needs replacement."
            ]
          }
        ]
      },
      {
        id: "troubleshooting",
        title: "Troubleshoot connection and sync issues",
        blocks: [
          {
            kind: "list",
            items: [
              "API will not start: check that the three required secrets are set, run docker " +
                "compose config --quiet, and inspect docker compose logs --tail=100 api db for " +
                "startup or migration errors. Config output without --quiet can include secrets.",
              "401 response: supply Authorization: Bearer <token>. 403 response: check the " +
                "token value and kind; an ingest token cannot read /api/agent/*, and a " +
                "read-only agent token cannot upload.",
              "Phone cannot connect: verify DNS, HTTPS, firewall, and reachability from the " +
                "phone. For local tests, use the server's LAN address and allow Local Network " +
                "access.",
              "Successful sync but empty reads: confirm the app and reader use the same " +
                "backend and workspace. Self-hosted API_TOKEN reads do not include hosted " +
                "workspace data. Confirm you are running backend/, not the non-persistent " +
                "backend_stub/.",
              "No new data: check Apple Health permissions, category selection, and date " +
                "range. Try manual sync or backfill. Background sync timing is controlled by " +
                "iOS.",
              "Uploads retry: inspect Sync Logs and server availability. Failed batches stay " +
                "queued on the iPhone for later retries. The included backend deduplicates " +
                "replayed record IDs; custom implementations must do the same."
            ]
          },
          {
            kind: "link",
            label: "Check background wakes and uploads",
            href: "/docs/sync#background-diagnostics"
          },
          {
            kind: "link",
            label: "Contact support",
            href: "/support"
          }
        ]
      }
    ]
  },
  {
    slug: "agent-access",
    title: "Agent access",
    description:
      "Connect an HTTP-capable agent to your private health data using the correct endpoint and " +
      "credential.",
    sections: [
      {
        id: "hosted-credentials",
        title: "1. Copy your hosted agent credentials",
        blocks: [
          {
            kind: "paragraph",
            text:
              "With hosted HealthSync storage selected, open Settings → Agent Access Details. " +
              "Use Copy agent endpoint and Copy read-only agent token. If these controls are " +
              "missing, finish creating hosted storage first. Upload some Apple Health data " +
              "before expecting records in the response."
          },
          {
            kind: "paragraph",
            text:
              "Save the token in your agent tool's private credential store. Give it only the " +
              "copied endpoint and agent token. Do not give agents your ingest token, API_TOKEN, " +
              "database connection string, or database service credentials. Anyone with the " +
              "agent token can read the workspace's synced health data."
          }
        ]
      },
      {
        id: "cloudflare-migration",
        title: "Update an existing hosted agent",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Hosted HealthSync now uses https://api.healthysync.app. The migration release, " +
              "HealthSync 1.0.3, moves saved HealthSync URLs while keeping your workspace, " +
              "tokens, Apple Health permissions, and queued uploads. Once this release or a " +
              "later version is available in your App Store or TestFlight, install it and open " +
              "the app once."
          },
          {
            kind: "paragraph",
            text:
              "You can move an existing agent to the new address now, without waiting for the " +
              "app release. If it was configured with the old HealthSync Supabase address, " +
              "change only its saved URL. Keep the exact same read-only token and Authorization: " +
              "Bearer header. The app cannot edit a URL already saved in another agent, script, " +
              "or automation service."
          },
          {
            kind: "code",
            language: "text",
            text: [
              "Old endpoint:",
              "https://dtzydnjnqkruxaacgkio.supabase.co/functions/v1/healthsync/api/agent/heal" +
                "th-data",
              "",
              "New endpoint:",
              "https://api.healthysync.app/api/agent/health-data"
            ].join("\n")
          },
          {
            kind: "list",
            items: [
              "For a tool with a full endpoint field, replace the old endpoint with the new " +
                "one above. Keep any existing query filters and pagination parameters.",
              "For an OpenAPI action or tool with separate base URL and path fields, set the " +
                "base URL to https://api.healthysync.app and keep the /api/agent/... path. " +
                "Remove the old /functions/v1/healthsync prefix.",
              "For scripts or automation workflows, update AGENT_ENDPOINT or the HTTP request " +
                "URL. Keep the existing private bearer credential unchanged. The /metrics, " +
                "/workouts, and /syncs agent routes move in the same way.",
              "Verify that the new URL returns your existing workspace_id and expected " +
                "records with your current token. Share neither the token nor the returned " +
                "health records in support messages.",
              "Do not use Refresh read-only agent token or Reset Hosted Storage to move the " +
                "URL. Refreshing rotates the agent token; resetting can delete the workspace. " +
                "Reinstalling the app or reauthorizing Apple Health is unnecessary.",
              "An old app must be updated before the legacy service is retired. An agent " +
                "still using the old address will stop connecting after retirement; updating " +
                "the iPhone app does not update an external agent's configuration.",
              "Your own self-hosted backend address is unchanged. This migration applies only " +
                "to the official HealthSync hosted service."
            ]
          }
        ]
      },
      {
        id: "request",
        title: "2. Make an authenticated request",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Set AGENT_ENDPOINT to the complete endpoint copied from the app, and AGENT_TOKEN " +
              "to its read-only token. Preserve the full URL, including any hosting path prefix; " +
              "do not append /api/agent/health-data again."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              'curl --fail --get "$AGENT_ENDPOINT" \\',
              '  -H "Authorization: Bearer $AGENT_TOKEN" \\',
              '  --data-urlencode "limit=100" \\',
              '  --data-urlencode "offset=0"'
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "Configure an HTTP-capable agent tool to send GET requests to that endpoint with " +
              "the Authorization header. The endpoint returns JSON over HTTP; it is not an MCP " +
              "server URL. Confirm your tool supports custom bearer-authenticated HTTP requests."
          }
        ]
      },
      {
        id: "response",
        title: "3. Read and paginate the response",
        blocks: [
          {
            kind: "list",
            items: [
              "The combined endpoint returns agent_schema_version, workspace_id, range, page, " +
                "catalog, metrics, workouts, syncs, metric_daily_summaries, and " +
                "workout_daily_summaries.",
              "Raw records include timezone and local_date fields when available. Use them " +
                "when interpreting a user's calendar days.",
              "Pagination defaults to 100 records per collection; limit accepts 1–500 and " +
                "offset starts at 0. When page.has_more is true, request the next page by " +
                "adding page.limit to page.offset. Continue until has_more is false.",
              "Records are sorted newest first in a stable order. Deduplicate imports on " +
                "device_id and id.",
              "Every response includes the workspace_id of the agent token, even when empty.",
              "The combined endpoint paginates metrics, workouts, and syncs independently " +
                "using the same offset. Daily summaries describe the full filtered range and " +
                "repeat across pages; do not add them together across responses.",
              "Use from and to with timezone-aware ISO 8601 timestamps to filter a range. The " +
                "type filter applies only to metrics. The range selects metrics/workouts " +
                "starting at or after from and ending at or before to."
            ]
          },
          {
            kind: "code",
            language: "bash",
            text: [
              'curl --fail --get "$AGENT_ENDPOINT" \\',
              '  -H "Authorization: Bearer $AGENT_TOKEN" \\',
              '  --data-urlencode "from=2026-10-01T00:00:00Z" \\',
              '  --data-urlencode "to=2026-10-08T00:00:00Z" \\',
              '  --data-urlencode "type=step_count" \\',
              '  --data-urlencode "limit=100" \\',
              '  --data-urlencode "offset=0"'
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "For individual collections, replace the final /health-data path segment with " +
              "/metrics, /workouts, or /syncs. These return workspace_id, items, and page. " +
              "Metrics accept type, from, and to; workouts accept activity_type, from, and to; " +
              "syncs accept device_id. All accept limit and offset and require the agent token."
          },
          {
            kind: "paragraph",
            text:
              "To fetch only some metric types, call /metrics once per type, for example " +
              "type=resting_heart_rate. catalog.metric_types lists the types in your workspace."
          }
        ]
      },
      {
        id: "refresh",
        title: "4. Refresh or troubleshoot access",
        blocks: [
          {
            kind: "paragraph",
            text:
              "Use Refresh read-only agent token in Agent Access Details to replace the " +
              "credential. Update your agent's saved token immediately; previous agent tokens " +
              "for that workspace stop working. This preserves synced records. Reset Hosted " +
              "Storage is a separate operation that can delete the current hosted data."
          },
          {
            kind: "paragraph",
            text:
              "A 401 means the bearer header is missing or empty. A 403 means the token is " +
              "invalid, revoked, or the wrong kind. Empty arrays can mean no uploads yet or a " +
              "filter outside the available dates. Sync from the iPhone and retry with the " +
              "correct endpoint and date range."
          }
        ]
      },
      {
        id: "self-hosted-reads",
        title: "Standard self-hosted reads",
        blocks: [
          {
            kind: "paragraph",
            text:
              "A standard self-hosted installation uses API_TOKEN for GET " +
              "/api/apple-health/metrics, /workouts, and /syncs under the same /api/apple-health " +
              "prefix. These credentials also allow uploads, so this is not read-only agent " +
              "isolation. Use them only with a trusted integration that should have that " +
              "authority."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              'curl --fail -H "Authorization: Bearer $API_TOKEN" \\',
              "  " +
                '"https://api.example.com/api/apple-health/metrics?type=stepCount&limit=100&offse' +
                't=0"'
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "Self-hosted metric and workout filters use start_at and end_at rather than from " +
              "and to. Metrics also accept type; workouts accept activity_type. All three " +
              "endpoints accept device_id, limit, and offset. API_TOKEN is not accepted by " +
              "/api/agent/*."
          }
        ]
      },
      {
        id: "your-own-service",
        title: "Optional: operate your own workspace service",
        blocks: [
          {
            kind: "paragraph",
            text:
              "The FastAPI backend can provision isolated workspaces with separate ingest and " +
              "read-only agent tokens. On your existing HTTPS deployment, set " +
              "HOSTED_PUBLIC_BASE_URL to its externally reachable base URL and " +
              "HOSTED_PROVISIONING_ENABLED=true, then recreate or restart the API with that " +
              "environment. DATABASE_URL, API_TOKEN, and TOKEN_HASH_SECRET remain required."
          },
          {
            kind: "paragraph",
            text:
              "Enabling provisioning exposes a workspace-creation endpoint without bearer " +
              "authentication. Decide who should be able to reach it and apply appropriate " +
              "access and rate controls before exposing your service. Leave provisioning " +
              "disabled if you only need standard self-hosted storage."
          },
          {
            kind: "code",
            language: "bash",
            text: [
              'curl --fail -X POST "https://api.example.com/api/hosted/workspaces" \\',
              '  -H "Content-Type: application/json" \\',
              "  -d '{\"label\":\"Personal Health\"}'"
            ].join("\n")
          },
          {
            kind: "paragraph",
            text:
              "The response contains workspace_id, backend_url, ingest_token, agent_endpoint, " +
              "and agent_token. Save the credentials securely. In the app's own-backend " +
              "settings, enter backend_url and ingest_token. Give your reader only " +
              "agent_endpoint and agent_token. This creates a separate workspace; it does not " +
              "move existing self-hosted records into it."
          },
          {
            kind: "paragraph",
            text:
              "For a workspace on your own service, POST /api/hosted/agent-token with " +
              "Authorization: Bearer <ingest_token> returns a new agent token and revokes old " +
              "agent tokens. Do this from a trusted administration tool; the app's hosted " +
              "agent-refresh controls target its built-in hosted service."
          },
          {
            kind: "link",
            label: "Server setup prerequisites",
            href: "/docs/self-hosting"
          }
        ]
      }
    ]
  }
];

validateGuides(guides);

/**
 * Returns the guide with `slug`, or `undefined` when there is none. The slug comes from a URL, so
 * an unknown slug is an operating error that the caller turns into a 404.
 */
export function findGuide(slug: string) {
  assert(typeof slug === "string", "findGuide slug must be a string");

  const guide = guides.find((candidate) => candidate.slug === slug);
  if (guide !== undefined) {
    assert(guide.slug === slug, "findGuide must return the guide with the requested slug");
  }
  return guide;
}

/** Renders a guide as Markdown, with site-relative links made absolute for use off the site. */
export function guideMarkdown(guide: Guide) {
  assert(guides.includes(guide), "guideMarkdown renders only published, validated guides");
  assert(guide.sections.length > 0, "a guide must have at least one section");

  const sections = guide.sections.map(guideMarkdownSection);
  const markdown =
    `# ${guide.title}\n\n${guide.description}\n\n${sections.join("\n\n")}\n\n` +
    `[All HealthSync documentation](${absoluteUrl("/docs")})\n`;

  assert(markdown.startsWith(`# ${guide.title}\n`), "guide Markdown must start with its title");
  assert(markdown.endsWith("\n"), "guide Markdown must end with a newline");
  return markdown;
}

function guideMarkdownSection(section: GuideSection) {
  assert(section.blocks.length > 0, "a guide section must have at least one block");
  assert(section.blocks.length <= blockCountMax, "a guide section has too many blocks");

  const blocks = section.blocks.map(guideMarkdownBlock);
  return `## ${section.title}\n\n${blocks.join("\n\n")}`;
}

function guideMarkdownBlock(block: DocBlock): string {
  switch (block.kind) {
    case "paragraph": {
      return block.text;
    }
    case "list": {
      assert(block.items.length > 0, "a list block must have at least one item");
      return block.items.map((item) => `- ${item}`).join("\n");
    }
    case "steps": {
      return block.items.map((item, index) => `${index + 1}. ${item}`).join("\n");
    }
    case "callout": {
      const label = block.tone === "warning" ? "Warning" : "Note";
      return `> **${label}: ${block.title}**\n>\n> ${block.text}`;
    }
    case "table": {
      return [
        markdownTableRow(block.headers),
        "| --- | --- |",
        ...block.rows.map(markdownTableRow)
      ].join("\n");
    }
    case "code": {
      return `\`\`\`${block.language}\n${block.text}\n\`\`\``;
    }
    case "link": {
      return `[${block.label}](${guideMarkdownHref(block.href)})`;
    }
    default: {
      const unknown: never = block;
      throw new AssertionError(`unknown doc block: ${JSON.stringify(unknown)}`);
    }
  }
}

function markdownTableRow(cells: [string, string]) {
  return `| ${cells.map((cell) => cell.replaceAll("|", "\\|")).join(" | ")} |`;
}

// Site-relative links are made absolute because Markdown is read away from the site, while
// external links are already absolute.
function guideMarkdownHref(href: string) {
  if (href.startsWith("/")) {
    return absoluteUrl(href);
  } else {
    assert(href.startsWith("https://"), "an external guide link must use HTTPS");
    return href;
  }
}

// The checks below run once, when this module is first imported during the build. They guard the
// content above, which is our own data, so a failure is a programmer error that stops the build.

function validateGuides(all: readonly Guide[]) {
  assert(all.length > 0, "there must be at least one guide");
  assert(all.length <= guideCountMax, "there are more guides than guideCountMax");

  const slugs = new Set<string>();
  for (const guide of all) {
    assert(identifierPattern.test(guide.slug), `guide slug is not URL-safe: ${guide.slug}`);
    assert(!slugs.has(guide.slug), `guide slug is not unique: ${guide.slug}`);
    slugs.add(guide.slug);
    validateGuide(guide);
  }
  assert(slugs.size === all.length, "every guide must have its own slug");
}

function validateGuide(guide: Guide) {
  assert(guide.title.length > 0, `guide ${guide.slug} must have a title`);
  assert(guide.description.length > 0, `guide ${guide.slug} must have a description`);
  assert(guide.sections.length > 0, `guide ${guide.slug} must have a section`);
  assert(guide.sections.length <= sectionCountMax, `guide ${guide.slug} has too many sections`);

  const ids = new Set<string>();
  for (const section of guide.sections) {
    assert(identifierPattern.test(section.id), `section id is not URL-safe: ${section.id}`);
    assert(!ids.has(section.id), `section id is not unique in ${guide.slug}: ${section.id}`);
    ids.add(section.id);
    validateSection(section);
  }
}

function validateSection(section: GuideSection) {
  assert(section.title.length > 0, `section ${section.id} must have a title`);
  assert(section.blocks.length > 0, `section ${section.id} must have a block`);
  assert(section.blocks.length <= blockCountMax, `section ${section.id} has too many blocks`);

  for (const block of section.blocks) {
    validateBlock(section.id, block);
  }
}

function validateBlock(sectionId: string, block: DocBlock) {
  switch (block.kind) {
    case "paragraph": {
      assert(block.text.length > 0, `a paragraph in ${sectionId} is empty`);
      break;
    }
    case "list":
    case "steps": {
      assert(block.items.length > 0, `a list in ${sectionId} is empty`);
      assert(block.items.length <= listItemCountMax, `a list in ${sectionId} is too long`);
      for (const item of block.items) {
        assert(item.length > 0, `a list item in ${sectionId} is empty`);
      }
      break;
    }
    case "callout": {
      assert(block.title.length > 0, `a callout in ${sectionId} has no title`);
      assert(block.text.length > 0, `a callout in ${sectionId} is empty`);
      break;
    }
    case "table": {
      assert(block.rows.length > 0, `a table in ${sectionId} has no rows`);
      assert(block.rows.length <= listItemCountMax, `a table in ${sectionId} is too long`);
      for (const row of [block.headers, ...block.rows]) {
        assert(row.every((cell) => cell.length > 0), `a table cell in ${sectionId} is empty`);
      }
      assert(new Set(block.rows.map(([label]) => label)).size === block.rows.length,
        `a table in ${sectionId} has duplicate row labels`);
      break;
    }
    case "code": {
      assert(block.language.length > 0, `a code block in ${sectionId} has no language`);
      assert(block.text.length > 0, `a code block in ${sectionId} is empty`);
      break;
    }
    case "link": {
      assert(block.label.length > 0, `a link in ${sectionId} has no label`);
      assert(block.href.length > 0, `a link in ${sectionId} has no target`);
      break;
    }
    default: {
      const unknown: never = block;
      throw new AssertionError(`unknown doc block: ${JSON.stringify(unknown)}`);
    }
  }
}
