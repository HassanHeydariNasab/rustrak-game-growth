# Game Growth for Rustrak

Game Growth is a project-scoped analytics plugin for the PostgreSQL build of Rustrak v0.40.2 or later. It connects campaign acquisition to exact-day retention, a first-match funnel, progression outcomes, device/build breakdowns, and revenue. The dashboard includes a campaign link builder, campaign drill-down, CSV export, and manual campaign spend entry. The Widgets tab adds customizable player reports. Rustrak’s MCP server exposes a read-only Game Growth SQL tool. Rustrak project Logs includes structured gameplay events. Live controls add remote configuration, staged rollouts, and A/B tests.

## Deploy with PostgreSQL

Game Growth uses ordinary Rustrak WASM plugin routes. Rustrak authenticates each request and enforces project activation and permissions. The plugin forwards authorized requests to the private Game Growth HTTP service, which queries the same PostgreSQL database with the dedicated `game_growth` role. Rustrak provides MCP tool registration.

The [Compose stack](deploy/rustrak.postgres.compose.yaml) can be pasted directly into Dokploy's raw Compose source, or run with Docker Compose and BuildKit. Rustrak uses the official PostgreSQL Docker image. Game Growth build contexts use public Git URLs and the database schema is bundled into the schema-initializer image; no checked-out source files or mounts are required.

For a local deployment from a repository checkout:

```bash
test -f deploy/.env || cp deploy/.env.example deploy/.env
# Fill in deploy/.env first.
docker compose --env-file deploy/.env -f deploy/rustrak.postgres.compose.yaml up -d --build
```

Set `PUBLIC_URL`, your database passwords, `SESSION_SECRET_KEY`, and `GAME_GROWTH_BACKEND_TOKEN` in the environment file. Generate independent 64-character hexadecimal tokens with `openssl rand -hex 32`. For a fresh instance, set `CREATE_SUPERUSER` to the first dashboard owner's credentials and generate `RUSTRAK_BOOTSTRAP_TOKEN` with `openssl rand -hex 20` (40 lowercase hexadecimal characters). Rustrak creates this token only if the database has no API tokens. For an existing instance with API tokens, sign in as an owner and create a token with all permissions and all projects in **Settings → API Tokens**. Use that token as `RUSTRAK_BOOTSTRAP_TOKEN` and redeploy. The deployment installer needs that permission to install and configure the plugin.

In Dokploy, paste the complete Compose YAML under **Docker raw**, set the environment variables from [the template](deploy/.env.example), and deploy. When releasing a new Game Growth version, update the Game Growth image tags in Compose.

Compose:

- Pulls the official Rustrak PostgreSQL image, including its dashboard. Builds the Game Growth images and Dockerfiles from the public Game Growth repository.
- Provisions missing database roles and the `rustrak_core` database, then starts Rustrak and waits for its migrations.
- Initializes [the Game Growth schema](postgres/logs-schema.sql) if missing, and starts the private Game Growth PostgreSQL service.
- Builds, installs or upgrades, and configures the bundled Game Growth plugin, then enables MCP. Existing project activation choices are preserved.

Compose waits for the setup container to configure the plugin and verify the installed version in Rustrak. If deployment fails at that step, inspect `docker compose --env-file deploy/.env -f deploy/rustrak.postgres.compose.yaml logs game-growth-setup`. A 401 from the installer means its token was rejected. On an existing database, set `RUSTRAK_BOOTSTRAP_TOKEN` to a valid Rustrak owner API token.

After the setup container exits successfully, enable Game Growth for the desired projects in **Settings → Plugins** and grant **Game analytics**, **Game finance** and **Live controls** as appropriate. The service host, port and shared token are configured automatically.

When upgrading, retain the existing Compose project name, `postgres_data` and `rustrak_pg_core_data` volumes, database passwords and public Rustrak hostname. The schema initializer applies the current schema transactionally on every run, preserving existing logs, acquisition, configuration and finance tables. Update the database service and rerun the schema initializer together when upgrading. Configure the public reverse proxy to reach Rustrak on port 8080. Remove any older rule forwarding Game Growth paths directly to the database service once the setup succeeds. The service listens privately on port 8081. Plugin HTTP requests have Rustrak's two-second execution budget. Built-in reports, dashboard widgets and MCP SQL run in background jobs with a five-minute PostgreSQL statement limit and poll for the result.

For development outside Compose, `npm ci`, `npm run check` and `npm run build` produce `dist/game-growth-0.7.8.rtp` using Node.js 24 and Rust with the `wasm32-wasip2` target. Use `deploy/build-postgres-image.sh` to build the Game Growth database service separately.

## SQL widgets

Open **Game Growth → Widgets → Build widget**. Choose a preset or enter one read-only PostgreSQL query. Preview it with **Run query**, choose a table, line chart, bar chart, or single number, then save. The layout is saved in the current browser for each project.

- `events` includes the project's deduplicated landing and gameplay events. Common columns include `kind`, `occurred_at` (timestamp), `event_source`, `platform`, `session_id`, `source`, `campaign`, `ip_address`, `language`, `os`, and `browser`. Tag landing logs with `telemetry.source:landing` and use `app.platform`, `player.id`, `marketing.session_id`, `utm_source`, and `utm_campaign` for landing metadata. Use the editor's **Log attributes** list to explore typed JSON fields, and select their values with expressions like `attributes -> 'utm_source' ->> 'value'`.
- Filter `event_source` by `landing` or `gameplay`. The `first_seen` timestamp records first-touch acquisition for gameplay events. Use SQL conditions to filter by date, platform, or campaign.
- Presets default to events from the past 30 days. Edit `INTERVAL '30 days'` to change the cutoff.
- Preset SQL uses an editable `'UTC'` time zone for day and hour buckets. Change it in the query to group events in another zone, for example `date_trunc('hour', occurred_at, 'Asia/Kolkata')`.
- Charts use the first result column for labels and subsequent numeric columns for series. Charts and tables display timestamps in your browser's time zone. SQL `date` values keep their calendar day. Queries return up to 500 rows, or 2,184 when the first column is a timestamp.
- Timestamp labels show only the time for today and omit the month or year when it is already implied. Tables and charts display readable column labels such as `Active Players` for `active_players`. Tables support sorting and pagination. Single numbers require one row and one numeric column.

Presets include landing views, Android download clicks, landing activity, campaigns and devices, active and returning players, sessions, playtime, and match attempts. Each preset opens with its SQL and display settings ready to edit. A download click records intent to download.

## AI via MCP

Enable **Settings → AI assistants (MCP)** and connect an OAuth-capable client to `https://<rustrak-dashboard>/mcp`. The shared tool list includes `plugin_game-growth__query` when the signed-in user has **Game analytics → Read** on an active project. Pass a numeric `project_id`, a read-only `sql` query over `events`, and a fresh UUID as `id`. If the tool returns `{"pending":true}`, poll with the same arguments until it returns the result. The tool runs the same project-scoped SQL handler as dashboard widgets.

The upstream Rustrak Rust plugin SDK exposes MCP tools through the `mcp` route attribute. A WASM plugin exposes an authenticated JSON POST route as a tool. Rustrak checks the caller's project and route permissions before the plugin forwards a query to Game Growth's database service.

## Rustrak Logs

Open your project’s **Logs** page in Rustrak and search for `telemetry.source:gameplay` or `telemetry.source:landing`. The message is the gameplay event kind. Expand a row to see every populated gameplay field as a typed attribute under its original field name. You can narrow the search using `app.platform`, `player_id`, `event_id`, `kind`, `category`, or `attempt_id`.

Clients send gameplay log envelopes to Rustrak's DSN endpoint. Gameplay reports use the project's retained logs, so set retention to cover the full reporting window. The earliest session per player is recorded separately as derived first-touch attribution. The native Rustrak log endpoint receives direct gameplay events without adding an IP attribute.

## Wire the Godot game

Install [Sentry Godot 2.6.0](https://docs.sentry.io/platforms/godot/) and initialize the SDK with your Rustrak DSN before configuring the adapter. Copy [godot/game_growth.gd](godot/game_growth.gd) into your Godot 4.5+ game and register it as the `GameGrowth` autoload. Call `configure` after your analytics opt-in. Use `begin_session()` when the game opens or returns to the foreground and `end_session()` when it closes or goes to the background. A visit can contain multiple matches. The native adapter recovers an unclosed visit from its last saved duration after relaunch. If a web page lifecycle handler sends the final event, set `GameGrowth.web_session_end_delivery = true` and persist the checkpoint from the `session_checkpoint` signal. Completed session durations are reported separately from the count of started sessions.

```gdscript
var attempt_id := Crypto.new().generate_random_bytes(16).hex_encode()
var enabled := GameGrowth.configure(RUSTRAK_DSN, BUILD_VERSION, install_referrer, analytics_player_id)
if enabled:
    GameGrowth.begin_session()

# Call these from the corresponding gameplay hooks.
var match_attributes := {"telemetry.match": true}
GameGrowth.progression("START", "ranked", null, attempt_id, "", match_attributes)
var outcome := match_attributes.merged({"duration_s": 48, "result": "PLAYER_WINS", "left_score": 1, "right_score": 3})
GameGrowth.progression("END", "ranked", null, attempt_id, "", outcome)
var level_attempt := GameGrowth.level_started("level-1")
GameGrowth.level_completed("level-1", level_attempt, 23)
GameGrowth.end_session()
```

Call `end_session()` before quitting the scene tree. The adapter checkpoints Android playtime every five seconds, persists every gameplay event before sending it through Sentry, and checks receipts in batches of up to 32 while the game is active. Unconfirmed events are retried with their original IDs and occurrence times, including after relaunch. Web exports also store pending events individually in browser local storage. Events older than 30 days expire.

Deploy the database definitions and configure the Game Growth plugin and database service before shipping the updated adapter. The adapter sends `POST /api/projects/{project_id}/plugins/game-growth/events/receipts` with the DSN public key in `X-Rustrak-Key` and a JSON body containing `platform`, `player_id` and `event_ids` (1–32 IDs). The response is a JSON array of supplied IDs found in that player's landing or gameplay logs for the project and platform. The previous session receipts URL also accepts these requests from installed clients.

The Sentry SDK handles log transport. The adapter queues up to 500 experiment exposures and retries transient failures. It generates an opaque local player ID by default. To associate verified revenue with a player, pass your own opaque backend-issued analytics ID and use the same value in the finance record. Supply it before the first session. Player identity is scoped to each platform, so the same ID on Android and web counts as two platform players. The adapter identifies the Editor and native operating system automatically.

- **Web.** The adapter reads the initial page's UTM query string and records a coarse browser family. If a landing page redirects to the game, forward the campaign query parameters. Verify the event endpoint is allowed by your game's Content Security Policy.
- **Android.** Use the dashboard to build a Google Play URL. Retrieve its referrer with your Android Play Install Referrer integration, then pass the decoded query string as `install_referrer` before the first session. Supply the installing package name as `{"installer": package_name}` in the sixth argument to `configure`. Only look up the Play referrer for `com.android.vending`. The adapter records the installer as source and keeps the UTM parameters separate.
- **All exports.** Use the game's Rustrak DSN from **Project Settings → SDK**. Pass `{"sentry.environment": "test"}` in the adapter context for test builds, and initialize the SDK with the same environment and test DSN. Test outboxes use a separate save file. Call `disable()` to stop collection and discard local identity and unsent events. Set Rustrak Logs retention to match your reporting window. A window of at least 90 days covers all views. First-touch acquisition rows are kept separately so history expiry cannot turn returning players into new players.

## Project Setup

Open Game Growth → Setup for the Sentry envelope endpoint, all public plugin API routes with project-specific URLs, request examples and response contracts, and the protected finance endpoint. The URLs use the Rustrak server’s configured public address.

## Send events directly

POST a Sentry log envelope to `/api/{project_id}/envelope/` using the project's Rustrak DSN key. Use the event kind as the log body, the occurrence time as the log timestamp, and `telemetry.source:gameplay` as a typed string attribute. Include the gameplay fields as typed attributes. Reuse the log envelope ID and bytes when retrying delivery.

Required fields are `event_id`, `player_id`, `session_id`, `platform` (`android`, `web`, `editor`, `ios`, `windows`, `macos`, `linux`, `bsd`, `visionos`), `kind`, and `occurred_at` (Unix seconds). Opaque IDs use ASCII letters, digits, hyphens, underscores, colons, and periods, up to 96 characters. Optional fields are `source`, `campaign`, `build`, `device`, `os`, `browser`, `duration_s`, `country`, and `language`. Country accepts a two-letter code from the game or its backend. Language accepts a locale such as `pt-BR`. The Godot adapter sends the device locale and accepts country as the optional fifth argument to `configure`. The adapter retains pending exposures for up to 30 days. Reports deduplicate event IDs and session markers.

| Event | When to send it |
| --- | --- |
| `session_start` | A player starts playing. Include campaign, build, and device metadata where available. The Godot adapter includes `sentry.environment` from the supplied context (default `production`) in every gameplay log. |
| `session_end` | A session ends. Include its elapsed playtime in `duration_s`. The Godot adapter carries over `sentry.environment` from the session start. |
| `progression` | A gameplay attempt starts or ends. Include `status` (`START` or `END`), `category`, and `attempt_id`. Include `result` and elapsed `duration_s` on `END`. Use optional `subcategory` and separate score fields where applicable. |
| `earn`, `expense` | A committed virtual-currency credit or debit. Include `currency`, `amount`, `balance`, `category` and `subcategory`. |

Send level starts and outcomes as `progression` with the stable level ID as `category`. The Godot level helpers take any `subcategory` string as an optional second argument. The Progression report counts starts, completions, and failures by category regardless of subcategory.

Send match starts, completions and abandons as `progression` with the boolean attribute `telemetry.match` set to `true`. Reuse the same `attempt_id` for the start and outcome, including across visits. The first-match funnel counts match events with a result.

### Transform older builds

In the project's Game Growth plugin settings, paste a read-only SELECT into **Event transformation SQL**. The view supplies a single-row relation named `event` with `kind` and `attributes` (the typed Sentry JSON object). Return exactly one row and name the transformed JSON object `attributes`. Use `CASE` to target old builds or values and return the original attributes for other events.

See the [Football Mess transformation](examples/football-mess-transformation.sql) for progression outcomes and wallet field renames. The editor accepts up to 4,096 bytes. Clear it to restore raw analytics. The SQL setting starts empty on upgrade from the JSON editor; paste a SQL transformation for the project after upgrading. The transformation runs when analytics reads the view and leaves stored logs and receipts intact. Progression groups events with a category and result, regardless of event kind or status.

Games can send custom typed attributes, including JSON arrays and objects. The Godot SDK serializes arrays and dictionaries from `progression()` as JSON strings. Direct envelopes support nested JSON. In SQL, use `attributes->'field_name'->'value'` to preserve the JSON type.

Public gameplay telemetry is suitable for product metrics. Server-authoritative verification is needed when gameplay events feed rewards, accounting, or other protected decisions. Avoid putting personal data or raw device identifiers in analytics labels.

## Import verified revenue and spend

Send `POST /api/projects/{project_id}/plugins/game-growth/finance` from your backend with a Bearer token that holds the project's finance create permission. Use a stable `record_id` from a verified transaction, mediation event, or spend import so retries do not double-count. Finance accepts timestamps up to 365 days old.

Required fields are `record_id`, `kind` (`purchase`, `refund`, `ad_revenue`, `spend`), `platform`, `occurred_at` (Unix seconds), `currency` (uppercase currency code), and positive integer `micros`. One currency unit is 1,000,000 micros. Refunds are sent as positive amounts and subtracted in the report.

For revenue, include `player_id` to inherit first-touch attribution. If the player has no acquisition row, supplied `source` and `campaign` are used. Spend requires both labels and omits `player_id`. Import one platform's spend at a time. The Campaigns tab provides the campaign link builder and manual campaign spend recording.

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
- **Funnel.** New players who complete their first match at or after their first session during the selected period.
- **Campaign scorecard.** New players and cohort retention by first-touch source/campaign, plus period revenue and spend. Clicking a row filters every report. Cost per new player divides recorded spend by observed new players. Period ROAS divides net revenue by spend in the selected window. It is a period ratio, while the retention columns follow acquisition cohorts.
- **Revenue.** Purchases plus ads minus refunds in the selected currency. The report does not convert currencies or use clients' reports as a source of financial truth. Connect your purchase verification, mediation, and ad spend sources to the finance endpoint.
- **Devices.** Top device, OS, browser, and build combinations by active players. One player may appear under multiple combinations.

The reporting design draws on [GameAnalytics cohorts and progression](https://docs.gameanalytics.com/products-and-features/analytics-iq/overview/), [AppsFlyer campaign cost and ROAS reporting](https://support.appsflyer.com/hc/en-us/articles/207040526-ROI360-cost-aggregation-overview), and [Amplitude behavioral cohorts](https://info.amplitude.com/rs/138-CDN-550/images/Amplitude-behavioral-cohorting-guide.pdf).


### Virtual currency

Use the Sentry log messages `earn` and `expense` via the standard gameplay event contract. Include every shared player, session, platform, build and attribution field. Additional attributes are `currency` (for example, `stars`), positive integer `amount`, resulting `balance`, `reason` and `item` identifying the source or purchased item. Record an earn or expense only after it is committed; do not send another event for retries or free re-equips. These virtual-currency events are available in Logs and the widgets SQL dataset through their typed attributes.

## Live controls

In the **Remote config** tab, add a parameter, select String, Boolean or Number, enter its value and publish. Use Add rollout on a parameter to set an override value, traffic, platform and build. Each change creates a new immutable revision. The editor can restore an earlier snapshot by publishing it as a new revision. An older editor cannot overwrite a newer revision. Preview evaluates a given opaque player ID, platform, and exact build without generating an exposure.

```json
{
  "values": {"show_hints": false},
  "rollouts": [
    {"key": "show_hints", "value": true, "percent": 10, "platform": "web", "build": "0.2.4"}
  ]
}
```

The config document accepts 32 named booleans, numbers, or strings (up to 240 UTF-8 bytes per string) and one rollout per key. For a game with configurable ad boards, add a String parameter such as `ad_board_image_url` and paste the direct public HTTPS image URL. The game defines how the parameter is used. Platform and exact build are optional targeting conditions. Buckets use the project, platform, parameter, and player ID, so an increased rollout preserves users already in the bucket. Client-readable configuration must contain public values only.

A/B tests define two distinct values for an existing game parameter and split eligible players 50/50. Experiment assignment overrides the published value for enrolled players. Pause temporarily removes the override and preserves assignments; ending a test is final. The **Experiments** tab reports exposed players, first-match conversion within 24 hours, exact day-1 return, per-arm denominators, and a sample-ratio mismatch warning once at least 50 exposures are recorded. It displays observed completions while conversion windows mature.

The Godot adapter fetches a configuration on initialization. Read the value with `GameGrowth.get_remote_value("show_hints", false)` when initializing the feature, and call `GameGrowth.expose("show_hints")` once it affects the player. The adapter uses safe game defaults when the configuration is unavailable. It includes `refresh_configuration()` for games that choose to refresh outside startup. Apply new results at a safe lifecycle point.

| Endpoint | Access |
| --- | --- |
| `POST /config/evaluate` with `player_id`, `platform`, `build` | Project public key |
| `POST /experiments/expose` with `player` context, `experiment_key`, `variant` | Project public key, matching server assignment |
| `GET /controls` and `POST /config/preview` | Analytics read |
| `POST /config/publish`, `POST /experiments/create`, `POST /experiments/state` | Live controls update |

Remote config is inspired by [Firebase staged rollouts](https://firebase.google.com/docs/remote-config/rollouts/about) and the diagnostic follows [Statsig experiment quality checks](https://docs.statsig.com/statsig-warehouse-native/features/monitor-an-experiment).

## Verification

`python3 tests/smoke.py BASE_URL SERVER_ENV` installs the package, creates two projects, posts synthetic events, and verifies reports and project boundaries. Use a disposable Rustrak server with `CREATE_SUPERUSER` and `GAME_GROWTH_BACKEND_TOKEN` in SERVER_ENV and the private PostgreSQL service running. Pass `--backend-host HOST --backend-port PORT` if the service is reachable at a different address from the Rustrak process. Pass `--preconfigured` for a Compose deployment that has already run the setup service; the test verifies the installed version and settings and uses them directly.
