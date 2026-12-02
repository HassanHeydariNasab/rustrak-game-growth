# Game Growth for Rustrak

Game Growth is a project-scoped analytics plugin for Rustrak 0.36.1. It connects campaign acquisition to exact-day retention, an ordered onboarding funnel, progression outcomes, device/build breakdowns, and revenue. The dashboard includes a campaign link builder, campaign drill-down, CSV export, and manual campaign spend entry. The Widgets tab adds customizable player reports. Rustrak project Logs includes structured gameplay events. Live controls add remote configuration, staged rollouts, and A/B tests.

## Deploy with PostgreSQL

Game Growth reports read gameplay directly from the Rustrak PostgreSQL database. The analytics service uses the dedicated `game_growth` schema for attribution, finance, remote configuration, and experiments.

1. Initialize the Rustrak database and create a dedicated database login named `game_growth`. Apply [postgres/logs-schema.sql](postgres/logs-schema.sql), [the SQL widget migration](postgres/migrations/0006_sql_widgets.sql), and [the progression view migration](postgres/migrations/0007_level_progression.sql) to the Rustrak database as its administrator.
2. Build the analytics image with `deploy/build-postgres-image.sh`. Set its `DATABASE_URL` to the Rustrak database using the Game Growth login. Keep `RUSTRAK_INTERNAL_URL` pointed at Rustrak. The [deployment compose file](deploy/rustrak.postgres.compose.yaml) defines the analytics routes.
3. Upload `dist/game-growth-0.4.14.rtp` under **Settings → Plugins**. Enable it for the game projects and grant access to **Game analytics**, **Game finance**, or **Live controls** as appropriate.

Existing deployments can transfer gameplay history and operational state after taking a backup and stopping the old analytics writer. Initialize the new schema first, then run `deploy/migrate-gameplay-to-logs.py CONTAINER ADMIN_ROLE`. It inserts missing gameplay logs and copies state before the analytics service switches databases. Verify reports and backups before decommissioning the legacy database. For an older SQLite install, the legacy `postgres/schema.sql` and `deploy/import-sqlite.py` can initialize and populate the source PostgreSQL tables for this migration.

Existing log-backed installations with SQL widgets apply [the progression view migration](postgres/migrations/0007_level_progression.sql) before deploying the updated analytics service.

To build the dashboard and authentication package, use official Node.js with TypeScript type stripping and built-in SQLite support for the build tool, plus Rust 1.98 or later. Run `rustup target add wasm32-wasip2`, `npm ci`, `npm run build`, and `npm run check`. The native service builds separately with `cargo build --manifest-path postgres/Cargo.toml --release --locked`.

## SQL widgets

Open **Game Growth → Widgets → Build widget**. Choose a preset or enter one read-only PostgreSQL query. Preview it with **Run query**, choose a table, line chart, bar chart, or single number, then save. The layout is saved in the current browser for each project.

- `events` includes the project's landing and gameplay logs. Common columns include `kind`, `occurred_at` (timestamp), `event_source`, `platform`, `session_id`, `source`, `campaign`, `ip_address`, `language`, `os`, and `browser`. Use the editor's **Log attributes** list to explore typed JSON fields, and select their values with expressions like `attributes -> 'utm_source' ->> 'value'`.
- `gameplay` includes deduplicated game events and their JSON `attributes`. Its `occurred_at` is in Unix seconds. Both datasets contain project data. Use SQL conditions to filter by date, platform, or campaign.
- Presets default to events from the past 30 days. Edit `INTERVAL '30 days'` to change the cutoff.
- Preset SQL uses an editable `'UTC'` time zone for day and hour buckets. Change it in the query to group events in another zone, for example `date_trunc('hour', occurred_at, 'Asia/Kolkata')` with `events` or `date_trunc('hour', to_timestamp(occurred_at), 'Asia/Kolkata')` with `gameplay`.
- Charts use the first result column for labels and subsequent numeric columns for series. Charts and tables display timestamps in your browser's time zone. SQL `date` values keep their calendar day. Queries return up to 500 rows, or 2,184 when the first column is a timestamp.
- Timestamp labels show only the time for today and omit the month or year when it is already implied. Tables and charts display readable column labels such as `Active Players` for `active_players`. Tables support sorting and pagination. Single numbers require one row and one numeric column.

Presets include landing views, Android download clicks, landing activity, campaigns and devices, active and returning players, sessions, playtime, and match attempts. Each preset opens with its SQL and display settings ready to edit. A download click records intent to download.

## Rustrak Logs

Open your project’s **Logs** page in Rustrak and search for `telemetry.source:gameplay` or `telemetry.source:landing`. The message is the gameplay event kind. Expand a row to see every populated gameplay field as a typed attribute under its original field name. You can narrow the search using `app.platform`, `player_id`, `event_id`, `kind`, `category`, or `attempt_id`.

Clients send gameplay log envelopes to Rustrak's DSN endpoint. Gameplay reports use the project's retained logs, so set retention to cover the full reporting window. The earliest session per player is recorded separately as derived first-touch attribution. Historical progression logs copied from the prior service include any captured IP address. The native Rustrak log endpoint receives direct gameplay events without adding an IP attribute.

## Wire the Godot game

Copy [godot/game_growth.gd](godot/game_growth.gd) into your Godot 4.5+ game and register it as the `GameGrowth` autoload. Call `configure` after your analytics opt-in. Use `begin_session()` when the game opens or returns to the foreground and `end_session()` when it closes or goes to the background. A visit can contain multiple matches. The native adapter recovers an unclosed visit from its last saved duration after relaunch. For a web export, use the `session_checkpoint` signal to persist a checkpoint and send the final event from the page lifecycle handler. Completed session durations are reported separately from the count of started sessions.

```gdscript
var attempt_id := Crypto.new().generate_random_bytes(16).hex_encode()
var enabled := GameGrowth.configure(RUSTRAK_DSN, BUILD_VERSION, install_referrer, analytics_player_id)
if enabled:
    GameGrowth.begin_session()

# Call these from the corresponding gameplay hooks.
GameGrowth.tutorial_started()
GameGrowth.tutorial_completed()
var match_attributes := {"telemetry.match": true}
GameGrowth.progression("START", "Two player", null, null, null, attempt_id, "", match_attributes)
GameGrowth.progression("COMPLETE", "Two player", 4, "Left side win", null, attempt_id, "", match_attributes)
GameGrowth.level_started("level-1")
GameGrowth.level_completed("level-1")
GameGrowth.end_session()
```

The adapter keeps up to 500 queued events, retries transient failures, and reuses the event IDs for retries. It generates an opaque local player ID by default. To associate verified revenue with a player, pass your own opaque backend-issued analytics ID and use the same value in the finance record. Supply it before the first session. Player identity is scoped to each platform, so the same ID on Android and web counts as two platform players.

- **Web.** The adapter reads the initial page's UTM query string and records a coarse browser family. If a landing page redirects to the game, forward the campaign query parameters. Verify the event endpoint is allowed by your game's Content Security Policy.
- **Android.** Use the dashboard to build a Google Play URL. Retrieve its referrer with your Android Play Install Referrer integration, then pass the decoded query string as `install_referrer` before the first session. The adapter accepts first-touch campaign data from your own referrer integration. FootballMess uses the Play Install Referrer library through the Godot Android bridge.
- **Both exports.** Use the game's Rustrak DSN from **Project Settings → SDK**. Call `disable()` to stop collection and discard local identity and unsent events. Set Rustrak Logs retention to match your reporting window. A window of at least 90 days covers all views. First-touch acquisition rows are kept separately so history expiry cannot turn returning players into new players.

## Send events directly

POST a Sentry log envelope to `/api/{project_id}/envelope/` using the project's Rustrak DSN key. Use the event kind as the log body, the occurrence time as the log timestamp, and `telemetry.source:gameplay` as a typed string attribute. Include the gameplay fields as typed attributes. Reuse the log envelope ID and bytes when retrying delivery.

Required fields are `event_id`, `player_id`, `session_id`, `platform` (`android`, `web`), `kind`, and `occurred_at` (Unix seconds). Opaque IDs use ASCII letters, digits, hyphens, underscores, colons, and periods, up to 96 characters. Optional fields are `source`, `campaign`, `build`, `device`, `os`, `browser`, `duration_s`, `country`, and `language`. Country accepts a two-letter code from the game or its backend. Language accepts a locale such as `pt-BR`. The updated Godot adapter sends the device locale and accepts country as the optional fifth argument to `configure`. The adapter retries recent queued events for up to 30 days. Reports deduplicate event IDs and session markers.

| Event | When to send it |
| --- | --- |
| `session_start` | A player starts playing. Include campaign, build, and device metadata where available. |
| `session_end` | A session ends. Include its elapsed playtime in `duration_s`. |
| `tutorial_start`, `tutorial_complete` | A player starts or finishes onboarding. |
| `progression` | A gameplay attempt starts or ends. Include `status` (`START`, `FAIL`, or `COMPLETE`) and a nonempty `category`. Optional fields are the numeric `value` and the strings `result` and `subcategory`. |

Send level starts and outcomes as `progression` with the stable level ID as `category`. The Godot level helpers take any `subcategory` string as an optional second argument. The Progression report counts starts, completions, and failures by category regardless of subcategory.

Send match starts, completions and abandons as `progression` with the boolean attribute `telemetry.match` set to `true`. Reuse the same `attempt_id` for the start and outcome, including across visits. The first-match funnel counts records with `status:COMPLETE`. Match reporting also recognizes historical events marked with `subcategory:match`.

Games can send custom typed attributes, including JSON arrays and objects. Pass them as the final dictionary argument to Godot's `progression()` or include them in a direct log envelope. In SQL, use `attributes->'field_name'->'value'` to preserve the JSON type. FootballMess uses this for its custom `balls` array of enabled ball names.

Public gameplay telemetry is suitable for product metrics. Server-authoritative verification is needed when gameplay events feed rewards, accounting, or other protected decisions. Avoid putting personal data or raw device identifiers in analytics labels.

## Import verified revenue and spend

Send `POST /api/projects/{project_id}/plugins/game-growth/finance` from your backend with a Bearer token that holds the project's finance create permission. Use a stable `record_id` from a verified transaction, mediation event, or spend import so retries do not double-count. Finance accepts timestamps up to 365 days old.

Required fields are `record_id`, `kind` (`purchase`, `refund`, `ad_revenue`, `spend`), `platform`, `occurred_at` (Unix seconds), `currency` (uppercase currency code), and positive integer `micros`. One currency unit is 1,000,000 micros. Refunds are sent as positive amounts and subtracted in the report.

For revenue, include `player_id` to inherit first-touch attribution. If the player has no acquisition row, supplied `source` and `campaign` are used. Spend requires both labels and omits `player_id`. Import one platform's spend at a time. The Revenue tab can also record spend manually.

Example payload for a $4.99 verified purchase.

```json
{
  "record_id": "play:transaction-123",
  "kind": "purchase",
  "platform": "android",
  "occurred_at": 1796083200,
  "currency": "USD",
  "micros": 4990000,
  "player_id": "player-123"
}
```

## How to read the dashboard

- **New player.** The earliest known session start for a player on a platform. An earlier session received out of order corrects the acquisition date and campaign.
- **D1, D7, D30.** An exact UTC-day session return, among cohorts whose return day has finished. Use the 90-day report for D30. Missing spend and immature cohorts display a dash.
- **Funnel.** New players that start the tutorial, finish it, and complete a first match in that order during the selected period. Events at the same Unix second can satisfy consecutive steps.
- **Campaign scorecard.** New players and cohort retention by first-touch source/campaign, plus period revenue and spend. Clicking a row filters every report. Cost per new player divides recorded spend by observed new players. Period ROAS divides net revenue by spend in the selected window. It is a period ratio, while the retention columns follow acquisition cohorts.
- **Revenue.** Purchases plus ads minus refunds in the selected currency. The report does not convert currencies or use clients' reports as a source of financial truth. Connect your purchase verification, mediation, and ad spend sources to the finance endpoint.
- **Devices.** Top device, OS, browser, and build combinations by active players. One player may appear under multiple combinations.

The reporting design draws on [GameAnalytics cohorts and progression](https://docs.gameanalytics.com/products-and-features/analytics-iq/overview/), [AppsFlyer campaign cost and ROAS reporting](https://support.appsflyer.com/hc/en-us/articles/207040526-ROI360-cost-aggregation-overview), and [Amplitude behavioral cohorts](https://info.amplitude.com/rs/138-CDN-550/images/Amplitude-behavioral-cohorting-guide.pdf).

## Live controls

Publish a configuration in the **Remote config** tab. Each change creates a new immutable revision. The editor can restore an earlier snapshot by publishing it as a new revision. An older editor cannot overwrite a newer revision. Preview evaluates a given opaque player ID, platform, and exact build without generating an exposure.

```json
{
  "values": {"default_turn_based": false},
  "rollouts": [
    {"key": "default_turn_based", "value": true, "percent": 10, "platform": "web", "build": "0.2.4"}
  ]
}
```

The config document accepts 32 named booleans, numbers, or strings and one rollout per key. Platform and exact build are optional targeting conditions. Buckets use the project, platform, parameter, and player ID, so an increased rollout preserves users already in the bucket. Client-readable configuration must contain public values only.

A/B tests define two distinct values for an existing game parameter and split eligible players 50/50. Experiment assignment overrides the published value for enrolled players. Pause temporarily removes the override and preserves assignments; ending a test is final. The **Experiments** tab reports exposed players, first-match conversion within 24 hours, exact day-1 return, per-arm denominators, and a sample-ratio mismatch warning once at least 50 exposures are recorded. It displays observed completions while conversion windows mature.

The Godot adapter fetches a configuration on initialization. Read the value with `GameGrowth.get_remote_value("default_turn_based", false)` when initializing the feature, and call `GameGrowth.expose("default_turn_based")` once it affects the player. The adapter uses safe game defaults when the configuration is unavailable. It includes `refresh_configuration()` for games that choose to refresh outside startup. Apply new results at a safe lifecycle point.

| Endpoint | Access |
| --- | --- |
| `POST /config/evaluate` with `player_id`, `platform`, `build` | Project public key |
| `POST /experiments/expose` with `player` context, `experiment_key`, `variant` | Project public key, matching server assignment |
| `GET /controls` and `POST /config/preview` | Analytics read |
| `POST /config/publish`, `POST /experiments/create`, `POST /experiments/state` | Live controls update |

Remote config is inspired by [Firebase staged rollouts](https://firebase.google.com/docs/remote-config/rollouts/about) and the diagnostic follows [Statsig experiment quality checks](https://docs.statsig.com/statsig-warehouse-native/features/monitor-an-experiment).

## Verification

`python3 tests/smoke.py BASE_URL SERVER_ENV` installs the package, creates two projects, posts synthetic events, and verifies reports and project boundaries. Use a disposable Rustrak server with a generated owner in `CREATE_SUPERUSER` and the PostgreSQL analytics service. Pass `--analytics-url URL` if the two API origins are separate in the test environment.
