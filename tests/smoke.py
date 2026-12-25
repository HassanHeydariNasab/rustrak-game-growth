"""Exercise a disposable Rustrak server. Supply credentials for that server only."""
import argparse
import hashlib
import http.cookiejar
import json
import time
import urllib.error
import urllib.request
import uuid
from urllib.parse import urlencode
from pathlib import Path

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("base_url")
parser.add_argument("server_env", type=Path)
parser.add_argument("--browser-state", type=Path)
parser.add_argument("--backend-host", default="game-growth")
parser.add_argument("--backend-port", type=int, default=8081)
parser.add_argument("--preconfigured", action="store_true")
args = parser.parse_args()
origin = args.base_url.rstrip("/")
prefix = uuid.uuid4().hex[:8]
account = next(line.removeprefix("CREATE_SUPERUSER=")
               for line in args.server_env.read_text().splitlines()
               if line.startswith("CREATE_SUPERUSER="))
email, password = account.split(":", 1)
backend_token = next(line.removeprefix("GAME_GROWTH_BACKEND_TOKEN=")
                     for line in args.server_env.read_text().splitlines()
                     if line.startswith("GAME_GROWTH_BACKEND_TOKEN="))
cookie_jar = http.cookiejar.CookieJar()
signed_in = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar))
anonymous = urllib.request.build_opener()


def request(method, path, expected, data=None, *, actor=True, headers=None):
    payload = data if isinstance(data, bytes) else json.dumps(data).encode() if data is not None else None
    defaults = {"Origin": origin}
    if payload is not None:
        defaults["Content-Type"] = "application/octet-stream" if isinstance(data, bytes) else "application/json"
    req = urllib.request.Request(origin + path, method=method, data=payload, headers=defaults | (headers or {}))
    try:
        response = (signed_in if actor else anonymous).open(req, timeout=12)
    except urllib.error.HTTPError as error:
        response = error
    with response:
        body = response.read()
        assert response.status == expected, (method, path, response.status, body)
        return (json.loads(body) if body else None), response.headers


request("POST", "/auth/login", 200, {"email": email, "password": password})
root = Path(__file__).resolve().parents[1]
version = json.loads((root / "package.json").read_text())["version"]
bundle = root / f"dist/game-growth-{version}.rtp"
if args.preconfigured:
    plugins, _ = request("GET", "/api/plugins", 200)
    installed = next(plugin for plugin in plugins if plugin["id"] == "game-growth")
    assert installed["version"] == version
else:
    request("POST", "/api/settings/plugins", 201, bundle.read_bytes())
project, _ = request("POST", "/api/projects", 201, {"name": "Growth QA " + prefix, "platform": "godot"})
other, _ = request("POST", "/api/projects", 201, {"name": "Growth QA isolated " + prefix})
request("PUT", "/api/settings/plugins/game-growth", 200, {"allProjects": False, "projects": [project["id"], other["id"]]})
base = f"/api/projects/{project['id']}/plugins/game-growth"
other_base = f"/api/projects/{other['id']}/plugins/game-growth"
if args.preconfigured:
    configured, _ = request("GET", "/api/settings/plugins/game-growth/settings", 200)
    assert configured["resolved"]["backendHost"] == args.backend_host
    assert configured["resolved"]["backendPort"] == args.backend_port
else:
    # Required settings prevent requests from reaching an unconfigured service.
    request("GET", base + "/report", 503)
    configured, _ = request("PUT", "/api/settings/plugins/game-growth/settings", 200, {
        "backendHost": args.backend_host,
        "backendPort": args.backend_port,
        "backendToken": backend_token,
    })
assert configured["secrets"]["backendToken"]
assert backend_token not in json.dumps(configured)
key = project["dsn"].split("://", 1)[1].split("@", 1)[0]
key_headers = {"X-Rustrak-Key": key}
day = int(time.time()) // 86400 * 86400

def event(event_id, kind, offset, second, **fields):
    return {
        "event_id": event_id, "kind": kind, "occurred_at": day + offset * 86400 + second,
        "player_id": "player-1", "session_id": "session-0", "platform": "web",
        "build": "1.2.0", "browser": "Chrome", "os": "Web",
    } | fields

gameplay = {}

def collect(item, expected=200, target=project, event_source="gameplay"):
    delivery_id = hashlib.sha256(item["event_id"].encode()).hexdigest()[:32]
    kinds = {str: "string", int: "integer", float: "double", bool: "boolean", list: "array", dict: "object"}
    attributes = {name: {"type": kinds[type(value)], "value": value}
                  for name, value in item.items() if value is not None}
    attributes["app.platform"] = attributes["platform"]
    attributes["telemetry.source"] = {"type": "string", "value": event_source}
    attributes["game_growth.finalized"] = {"type": "boolean", "value": True}
    payload = {"items": [{"timestamp": item["occurred_at"], "trace_id": delivery_id,
                          "level": "info", "body": item["kind"], "attributes": attributes}]}
    envelope = "\n".join(json.dumps(part) for part in (
        {"event_id": delivery_id}, {"type": "log"}, payload
    )).encode()
    sentry_key = target["dsn"].split("://", 1)[1].split("@", 1)[0] if expected != 401 else "0" * 32
    request("POST", f"/api/{target['id']}/envelope/?sentry_key={sentry_key}&sentry_version=7",
            expected, envelope, actor=False, headers={"Content-Type": "text/plain;charset=UTF-8"})
    if expected == 200 and target == project and event_source == "gameplay":
        gameplay[item["event_id"]] = attributes


# Initial event can arrive out of order. An earlier session must take over first touch.
collect(event("return-d1", "session_start", -9, 10, session_id="session-1", source="return", campaign="later"))
first = event("initial", "session_start", -10, 10, source="newsletter", campaign="launch")
collect(first)
collect(first)
collect(event("return-d7", "session_start", -3, 20, session_id="session-7"))
collect(event("match-start", "progression", -10, 35, status="START", category="ranked",
              language="pt_BR", subcategory="duo", modifiers=["bonus", "timed"], attempt_id="match-attempt-1",
              **{"telemetry.match": True}))
completed = event("match", "progression", -10, 40, status="COMPLETE", category="ranked",
                  value=3, result="Win", subcategory="duo", modifiers=["bonus", "timed"],
                  attempt_id="match-attempt-1", custom_rules={"rounds": 2}, **{"telemetry.match": True})
collect(completed)
collect(completed)
collect(event("match-fail", "progression", -3, 30, session_id="session-7", status="FAIL",
              category="solo", value=1.25, result="Abandoned", subcategory="practice",
              modifiers=["timed"], **{"telemetry.match": True}))
collect(event("other-progression", "progression", -10, 45, status="COMPLETE",
              category="Practice", subcategory="challenge", modifiers=["bonus"], attempt_id="practice-attempt"))
collect(event("level-in", "progression", -10, 50, status="START", category="level-1", subcategory="chapter-a"))
collect(event("level-out", "custom_outcome", -10, 60, status="CUSTOM", result="LEVEL_PASS", category="level-1", subcategory="bonus-route"))
collect(event("level-failed", "progression", -10, 70, status="FAIL", category="level-1"))
collect(event("ended", "session_end", -10, 190, duration_s=180))
collect(event("android", "session_start", -3, 10, platform="android", player_id="player-2",
              browser="", device="Pixel 8", os="Android 15", source="google", campaign="launch",
              country="br", language="pt_BR"))
collect(event("immature", "session_start", 0, 0, player_id="player-3", session_id="session-new"))
collect(first, 401)
request("GET", base + "/report", 401, actor=False)
request("GET", base + "/report?days=91", 400)
request("GET", base + "/report?source=newsletter", 400)

spend = dict(record_id="spend-1", platform="web", kind="spend", occurred_at=day - 10 * 86400,
             currency="USD", micros=8_000_000, source="newsletter", campaign="launch")
request("POST", base + "/finance", 401, spend, actor=False, headers=key_headers)
for record in [
    spend,
    spend | {"record_id": "purchase-1", "kind": "purchase", "micros": 10_000_000, "player_id": "player-1"},
    spend | {"record_id": "ad-1", "kind": "ad_revenue", "micros": 3_000_000, "player_id": "player-1"},
    spend | {"record_id": "refund-1", "kind": "refund", "micros": 1_000_000, "player_id": "player-1"},
    spend | {"record_id": "eur-1", "kind": "purchase", "currency": "EUR", "micros": 1_000_000},
    spend,
]:
    request("POST", base + "/finance", 204, record)

report, _ = request("GET", base + "/report", 200)
assert report["active"] == 3 and report["new_players"] == 3 and report["sessions"] == 5, report
assert report["ended_sessions"] == 1 and report["play_seconds"] == 180, report
assert (report["d1"], report["d7"], report["d30"]) == (0.5, 1.0, None), report
assert {(row["category"], row["result"]): row["count"] for row in report["levels"]} == {
    ("ranked", "Win"): 1,
    ("solo", "Abandoned"): 1,
    ("level-1", "LEVEL_PASS"): 1,
}, report
assert report["matches"] == 2 and report["match_players"] == 1, report
assert "first_match_players" not in report, report
campaign = next(row for row in report["campaigns"] if row["source"] == "newsletter")
assert campaign == {"source": "newsletter", "campaign": "launch", "players": 1, "d1": 1.0, "d7": 1.0,
                    "net": 12_000_000, "spend": 8_000_000}, campaign
assert report["finance"]["paying_players"] == 1
assert report["finance"]["ads"] == 3_000_000 and report["finance"]["refunds"] == 1_000_000
report_job = {"id": str(uuid.uuid4()), "filters": {"days": 30}}
report_path = base + "/report/job"
assert request("POST", report_path, 200, report_job)[0] == {"pending": True}
request("POST", report_path, 401, report_job, actor=False)
deadline = time.monotonic() + 30
while True:
    result = request("POST", report_path, 200, report_job)[0]
    if not result.get("pending"):
        assert result == report, result
        break
    assert time.monotonic() < deadline, "Report job did not finish"
    time.sleep(0.1)
request("POST", report_path, 400, {**report_job, "filters": {"days": 7}})
android, _ = request("GET", base + "/report?platform=android", 200)
assert android["sessions"] == 1 and android["devices"][0]["device"] == "Pixel 8"
drilled, _ = request("GET", base + "/report?source=newsletter&campaign=launch", 200)
assert drilled["sessions"] == 3 and drilled["d1"] == 1.0, drilled
unknown, _ = request("GET", base + "/report?source=&campaign=", 200)
assert unknown["new_players"] == 1 and unknown["d1"] is None
euro, _ = request("GET", base + "/report?currency=EUR", 200)
assert euro["finance"]["purchases"] == 1_000_000 and euro["finance"]["spend"] is None
isolated, _ = request("GET", other_base + "/report", 200)
assert isolated["sessions"] == 0 and isolated["finance"]["records"] == 0

request("GET", base + "/widgets/events", 404, actor=False, headers=key_headers)
request("GET", base + "/widgets/metrics", 404)

# The native Logs endpoint holds the typed events and deduplicates retries.
log_path = f"/api/projects/{project['id']}/logs?" + urlencode({
    "query": "telemetry.source:gameplay", "per_page": 100,
})
logs = request("GET", log_path, 200)[0]["items"]
assert len(logs) == len(gameplay), (len(logs), len(gameplay))
assert {log["attributes"]["event_id"]["value"]: log["attributes"] for log in logs} == gameplay
assert request("GET", f"/api/projects/{other['id']}/logs?" + urlencode({
    "query": "telemetry.source:gameplay",
}), 200)[0]["items"] == []


# SQL widgets can aggregate landing and gameplay data without crossing the project boundary.
landing_fields = {
    "language": "pt-BR", "os": "Android", "ip_address": "192.0.2.4",
    "utm_source": "newsletter", "utm_campaign": "launch",
    "player.id": "visitor-1", "marketing.session_id": "visit-1",
}
collect(event("landing-view", "landing_view", -1, 0, **landing_fields), event_source="landing")
collect(event("landing-download", "android_download_click", -1, 3600, **landing_fields), event_source="landing")
collect(event("other-view", "landing_view", 0, 0, **landing_fields), target=other, event_source="landing")

def sql(statement, status=200, actor=True):
    return request("POST", base + "/widgets/sql", status, {"sql": statement}, actor=actor)[0]

assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view'")["rows"] == [{"views": 1}]
assert sql("""SELECT status, count(DISTINCT attempt_id) AS attempts FROM events
              WHERE kind = 'progression' AND attributes->'telemetry.match'->'value' = 'true'::jsonb
                AND attempt_id IS NOT NULL
              GROUP BY status ORDER BY status""")["rows"] == [
    {"status": "COMPLETE", "attempts": 1}, {"status": "START", "attempts": 1}
]
match_fields = sql("""SELECT attributes->'modifiers'->'value' AS modifiers,
                             attributes->'custom_rules'->'value' AS custom_rules
                      FROM events WHERE event_id = 'match'""")
assert match_fields["columns"] == [{"name": "modifiers", "type": "json"}, {"name": "custom_rules", "type": "json"}]
assert match_fields["rows"] == [{"modifiers": ["bonus", "timed"], "custom_rules": {"rounds": 2}}]
assert sql("SELECT count(*) AS sessions FROM events WHERE event_source = 'gameplay' AND kind = 'session_start'")["rows"] == [{"sessions": 5}]
assert sql("SELECT sum(duration_s) AS play_seconds FROM events WHERE event_source = 'gameplay' AND kind = 'session_end' AND platform = 'web'")["rows"] == [{"play_seconds": 180}]
assert sql("""WITH date_range AS (
    SELECT now() - INTERVAL '7 days' AS start_at
), player_starts AS (
    SELECT platform, player_id, min(first_seen) AS first_seen
    FROM events WHERE event_source = 'gameplay' AND kind = 'session_start' AND occurred_at >= (SELECT start_at FROM date_range)
    GROUP BY 1, 2
)
SELECT count(*) AS active_players,
    count(*) FILTER (WHERE first_seen >= start_at) AS new_players,
    count(*) FILTER (WHERE first_seen < start_at) AS returning_players
FROM player_starts CROSS JOIN date_range""")["rows"] == [
    {"active_players": 3, "new_players": 2, "returning_players": 1}
]
assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view' AND platform = 'android'")["rows"] == [{"views": 0}]
assert sql("""SELECT source, campaign, player_id, session_id FROM events
              WHERE kind = 'landing_view'""")["rows"] == [
    {"source": "newsletter", "campaign": "launch", "player_id": "visitor-1", "session_id": "visit-1"}
]
assert sql("WITH totals AS (SELECT count(*) AS n FROM events WHERE event_source = 'landing') SELECT n FROM totals")["rows"] == [{"n": 2}]
typed = sql("SELECT os, ip_address, occurred_at::date AS day FROM events WHERE kind = 'landing_view'")
assert typed["rows"][0]["ip_address"] == "192.0.2.4"
assert typed["columns"] == [{"name":"os", "type":"string"}, {"name":"ip_address", "type":"string"}, {"name":"day", "type":"datetime"}]
hourly = sql("""SELECT date_trunc('hour', occurred_at) AS hour, count(*) AS total
                FROM events WHERE event_source = 'landing' GROUP BY 1 ORDER BY 1""")
assert hourly["columns"] == [{"name": "hour", "type": "datetime"}, {"name": "total", "type": "number"}]
assert [(row["hour"][11:16], row["total"]) for row in hourly["rows"]] == [("00:00", 1), ("01:00", 1)]
local_hours = sql("""SELECT date_trunc('hour', occurred_at, 'Asia/Kolkata') AS hour, count(*) AS total
                     FROM events WHERE event_source = 'landing' GROUP BY 1 ORDER BY 1; -- trailing comment""")
assert [(row["hour"][11:16], row["total"]) for row in local_hours["rows"]] == [("23:30", 1), ("00:30", 1)]
collect(event("older-android-view", "landing_view", -120, 0, platform="android"), event_source="landing")
assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view'")["rows"] == [{"views": 2}]
assert sql("""SELECT count(*) AS views FROM events
              WHERE kind = 'landing_view' AND occurred_at >= now() - INTERVAL '30 days'""")["rows"] == [{"views": 1}]
month = sql("""WITH digits(n) AS (VALUES (0), (1), (2), (3), (4), (5), (6), (7), (8), (9)),
hours AS (
    SELECT hundreds.n * 100 + tens.n * 10 + ones.n AS n
    FROM digits hundreds CROSS JOIN digits tens CROSS JOIN digits ones
)
SELECT now() - (n + 1) * INTERVAL '1 hour' AS hour, n AS total
FROM hours WHERE n < 720 ORDER BY hour""")
assert len(month["rows"]) == 720 and not month["truncated"]

# Widget jobs survive the plugin's individual request budget and preserve project scope.
job = {"id": str(uuid.uuid4()), "sql": "SELECT count(*) AS views FROM events WHERE kind = 'landing_view'"}
job_path = base + "/widgets/sql/job"
assert request("POST", job_path, 200, job)[0] == {"pending": True}
request("POST", job_path, 401, job, actor=False)
for path, views in [(job_path, 2), (other_base + "/widgets/sql/job", 1)]:
    deadline = time.monotonic() + 30
    while True:
        result = request("POST", path, 200, job)[0]
        if not result.get("pending"):
            assert result["rows"] == [{"views": views}]
            break
        assert time.monotonic() < deadline, "Widget job did not finish"
        time.sleep(0.1)
request("POST", job_path, 400, {**job, "sql": "SELECT 1"})

attributes = request("GET", base + "/widgets/fields", 200)[0]
assert {"name":"duration_s", "type":"number"} in attributes
assert {"name":"language", "type":"string"} in attributes
assert {"name":"modifiers", "type":"json"} in attributes
assert {"name":"custom_rules", "type":"json"} in attributes
request("GET", base + "/widgets/fields", 401, actor=False)
sql("SELECT count(*) AS n FROM events", 401, actor=False)
for denied in (
    "SELECT * FROM public.logs",
    "SELECT count(*) FROM game_growth.events",
    "SELECT * FROM pg_roles",
    "SELECT set_config('game_growth.project_id', '2', true)",
    "SELECT pg_sleep(10)",
    "SELECT $1::text AS filter",
    "SELECT 1; SELECT 2",
    "SELECT * INTO copies FROM events",
    "WITH mutation AS (DELETE FROM public.logs RETURNING id) SELECT * FROM mutation",
    "SELECT 1 AS same, 2 AS same",
    "SELECT * FROM events FOR UPDATE",
):
    sql(denied, 400)

configuration = {"values": {"show_hints": False}, "rollouts": [
    {"key": "show_hints", "value": True, "percent": 100, "platform": "web", "build": "qa-rollout"}
]}
publish = {"expected_revision": 0, "document": configuration, "note": "Initial configuration"}
request("POST", base + "/config/publish", 204, publish)
request("POST", base + "/config/publish", 400, publish)
tester = {"player_id": "preview-player", "platform": "web", "build": "qa-rollout"}
preview, _ = request("POST", base + "/config/preview", 200, tester)
assert preview["values"] == {"show_hints": True}
client, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
assert client == preview
other_controls, _ = request("GET", other_base + "/controls", 200)
assert other_controls["history"] == []
request("POST", base + "/experiments/create", 204, {
    "experiment_key": "hints", "parameter": "show_hints", "traffic": 100,
    "control": False, "treatment": True, "platform": "web", "build": "qa-rollout",
})
assignment, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
arm = assignment["assignments"]["show_hints"]["variant"]
assert assignment["values"]["show_hints"] == (arm == "treatment")
exposure = {"player": tester, "experiment_key": "hints", "variant": arm}
ack, _ = request("POST", base + "/experiments/expose/ack", 200, exposure, actor=False, headers=key_headers)
assert ack == {"accepted": True}
request("POST", base + "/experiments/expose", 204, exposure, actor=False, headers=key_headers)
controls, _ = request("GET", base + "/controls", 200)
assert controls["outcomes"][0]["exposed"] == 1
collect(event("experiment-match", "progression", 0, int(time.time()) - day,
              player_id=tester["player_id"], status="END", result="RIGHT_WINS", category="Two player",
              subcategory="practice", modifiers=["bonus"], attempt_id="experiment-match-attempt",
              **{"telemetry.match": True}))
controls, _ = request("GET", base + "/controls", 200)
assert controls["outcomes"][0]["observed"] == 1, controls["outcomes"]
request("POST", base + "/experiments/state", 204, {"experiment_key": "hints", "state": "paused"})
paused, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
assert paused["assignments"] == {} and paused["values"] == {"show_hints": True}

# Remote board URLs resolve for both platforms, respect targeting and clear on rollback.
shared = "https://example.test/shared.png"
specific = "https://example.test/board01.png"
ads = {"values": {"ad_board_image_url": shared, "ad_board_01_image_url": ""},
       "rollouts": [{"key": "ad_board_01_image_url", "value": specific, "percent": 100, "platform": "android"}]}
request("POST", base + "/config/publish", 204, {"expected_revision": 1, "document": ads})
for platform, override in (("web", ""), ("android", specific)):
    player = tester | {"platform": platform}
    resolved, _ = request("POST", base + "/config/evaluate", 200, player, actor=False, headers=key_headers)
    assert resolved == {"revision": 2, "values": {"ad_board_image_url": shared, "ad_board_01_image_url": override}, "assignments": {}}
request("POST", base + "/config/publish", 204, {"expected_revision": 2, "document": {"values": {}}})
cleared, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
assert cleared == {"revision": 3, "values": {}, "assignments": {}}

# Star transactions are standard gameplay logs and stay deduplicated on retry.
for kind, amount, balance in (("earn", 5, 5), ("expense", 3, 2)):
    transaction = event("stars-" + kind, kind, 0, 3600, currency="stars", amount=amount,
                        balance=balance, category="challenge" if kind == "earn" else "turf",
                        subcategory="pack-1" if kind == "earn" else "Plain")
    collect(transaction)
    collect(transaction)
assert sql("""SELECT kind, sum((attributes->'amount'->>'value')::integer) AS total
              FROM events WHERE kind IN ('earn', 'expense') GROUP BY kind ORDER BY kind""")["rows"] == [
    {"kind": "earn", "total": 5}, {"kind": "expense", "total": 3}]

# The Godot browser SDK batches logs without an envelope event_id. One
# trace can contain multiple events, including a recovered session end.
sdk_items = []
for name in ["session_start", "tutorial_start", "tutorial_complete", "session_end"]:
    fields = {
        "telemetry.source": "gameplay", "platform": "android", "player_id": "sdk-player",
        "session_id": "sdk-session", "event_id": "sdk-" + name,
        "source": "cafebazaar", "installer": "com.farsitel.bazaar",
        "occurred_at": day - (3700 if name == "session_start" else 3600),
    }
    sdk_items.append({
        "body": name, "level": "info", "timestamp": day, "trace_id": "a" * 32,
        "attributes": {k: {"type": "integer" if isinstance(v, int) else "string", "value": v}
                       for k, v in fields.items()},
    })
batch = "\n".join(json.dumps(part) for part in (
    {"sdk": {"name": "sentry.javascript.godot", "version": "2.6.0"}},
    {"type": "log", "item_count": len(sdk_items), "content_type": "application/vnd.sentry.items.log+json"},
    {"version": 2, "items": sdk_items},
)).encode()
request("POST", f"/api/{project['id']}/envelope/?sentry_key={key}&sentry_version=7",
        200, batch, actor=False, headers={"Content-Type": "text/plain;charset=UTF-8"})
assert sql("SELECT count(*) AS n FROM events WHERE player_id = 'sdk-player'")["rows"] == [{"n": 4}]
assert sql("SELECT extract(epoch FROM occurred_at)::bigint AS start_at FROM events WHERE event_id = 'sdk-tutorial_start'")["rows"] == [{"start_at": day - 3600}]
assert sql("""SELECT extract(epoch FROM first_seen)::bigint AS first_seen, extract(epoch FROM occurred_at)::bigint AS occurred_at FROM events
              WHERE event_id = 'sdk-session_start'""")["rows"] == [
    {"first_seen": day - 3700, "occurred_at": day - 3700}
]
assert sql("""SELECT source, installer, extract(epoch FROM occurred_at)::bigint AS ended
              FROM events WHERE player_id = 'sdk-player' AND kind = 'session_end'""")["rows"] == [
    {"source": "cafebazaar", "installer": "com.farsitel.bazaar", "ended": day - 3600}
]
collect(event("organic", "landing_view", 0, 0, **{"marketing.referrer": "example.org"}),
        event_source="landing")
assert sql("SELECT source FROM events WHERE referrer = 'example.org'")["rows"] == [{"source": "example.org"}]

# The public receipt lookup confirms supplied event IDs from one player.
receipt_path = base + "/events/receipts"
lookup = {"platform": "android", "player_id": "sdk-player",
          "event_ids": ["sdk-session_end", "sdk-tutorial_start", "missing"]}
def receipts(data, expected=200):
    return request("POST", receipt_path, expected, data, actor=False, headers=key_headers)[0]

assert set(receipts(lookup)) == {"sdk-session_end", "sdk-tutorial_start"}
assert set(receipts(lookup | {"event_ids": ["sdk-session_end", "sdk-session_end", "sdk-tutorial_start"]})) == {"sdk-session_end", "sdk-tutorial_start"}
assert set(request("POST", base + "/sessions/receipts", 200, lookup, actor=False, headers=key_headers)[0]) == set(receipts(lookup))
assert receipts(lookup | {"platform": "web"}) == []
assert receipts(lookup | {"player_id": "player-1"}) == []
assert set(receipts({"platform": "web", "player_id": "player-1", "event_ids": ["initial", "match", "landing-view"]})) == {"initial", "match", "landing-view"}
receipts(lookup | {"event_ids": ["sdk-session_end,missing"]}, 400)
receipts(lookup | {"event_ids": ["missing"] * 33}, 400)
receipts(lookup | {"event_ids": []}, 400)
assert receipts(lookup | {"event_ids": ["missing"] * 32}) == []
request("POST", receipt_path, 401, lookup, actor=False)
other_key = other["dsn"].split("://", 1)[1].split("@", 1)[0]
assert request("POST", other_base + "/events/receipts", 200, lookup, actor=False,
               headers={"X-Rustrak-Key": other_key})[0] == []

# Native game exports and the editor use their own stable platform IDs.
platforms = ["editor", "ios", "windows", "macos", "linux", "bsd", "visionos"]
for platform in platforms:
    player = {"player_id": "qa-" + platform, "platform": platform, "build": "native-qa"}
    collect(event("native-" + platform, "session_start", 0, 5,
                  player_id=player["player_id"], platform=platform, source="native-qa"))
    resolved, _ = request("POST", base + "/config/evaluate", 200, player, actor=False, headers=key_headers)
    assert resolved["revision"] == 3
    assert receipts({"player_id": player["player_id"], "platform": platform,
                     "event_ids": ["native-" + platform]}) == ["native-" + platform]
    report, _ = request("GET", base + "/report?platform=" + platform, 200)
    assert report["active"] == 1 and report["new_players"] == 1, report
    request("POST", base + "/finance", 204, spend | {"record_id": "native-spend-" + platform, "platform": platform})

editor_config = {"values": {"test": False}, "rollouts": [
    {"key": "test", "value": True, "percent": 100, "platform": "editor"}
]}
request("POST", base + "/config/publish", 204, {"expected_revision": 3, "document": editor_config})
editor, _ = request("POST", base + "/config/preview", 200, tester | {"platform": "editor"})
assert editor["values"]["test"] is True
ios, _ = request("POST", base + "/config/preview", 200, tester | {"platform": "ios"})
assert ios["values"]["test"] is False
request("POST", base + "/experiments/create", 204, {
    "experiment_key": "native_test", "parameter": "native_value", "platform": "windows",
    "traffic": 100, "control": False, "treatment": True,
})
windows = tester | {"platform": "windows"}
evaluated, _ = request("POST", base + "/config/evaluate", 200, windows, actor=False, headers=key_headers)
ack, _ = request("POST", base + "/experiments/expose/ack", 200,
                 {"player": windows} | evaluated["assignments"]["native_value"], actor=False, headers=key_headers)
assert ack == {"accepted": True}
request("POST", base + "/config/evaluate", 400, tester | {"platform": "unsupported"}, actor=False, headers=key_headers)

# MCP reuses the same permission-protected SQL route as dashboard widgets.
if args.preconfigured:
    mcp_settings, _ = request("GET", "/api/settings/mcp", 200)
    assert mcp_settings["enabled"]
else:
    request("PUT", "/api/settings/mcp", 200, {"enabled": True})
mcp_token, _ = request("POST", "/api/tokens", 201, {
    "description": "Game Growth MCP smoke test",
    "permissions": [],
    "plugin_permissions": [{"resource": "game-growth:analytics", "action": "read"}],
    "project_ids": [project["id"]],
})

def mcp(method, params, token=mcp_token["token"]):
    headers = {
        "Authorization": f"Bearer {token}",
        "Accept": "application/json, text/event-stream",
        "MCP-Protocol-Version": "2026-07-28",
        "Mcp-Method": method,
    }
    if method == "tools/call":
        headers["Mcp-Name"] = params["name"]
    params = params | {"_meta": {
        "io.modelcontextprotocol/protocolVersion": "2026-07-28",
        "io.modelcontextprotocol/clientInfo": {"name": "game-growth-smoke", "version": "1.0"},
        "io.modelcontextprotocol/clientCapabilities": {},
    }}
    result, _ = request("POST", "/mcp", 200, {
        "jsonrpc": "2.0", "id": 1, "method": method, "params": params,
    }, actor=False, headers=headers)
    return result["result"]

projects = mcp("tools/call", {"name": "list_projects", "arguments": {}})
assert not projects.get("isError"), projects
assert [item["id"] for item in json.loads(projects["content"][0]["text"])["items"]] == [project["id"]]

tool = next(tool for tool in mcp("tools/list", {})["tools"]
            if tool["name"] == "plugin_game-growth__query")
assert tool["inputSchema"]["properties"]["project_id"]["type"] == "integer"
assert tool["inputSchema"]["properties"]["sql"]["type"] == "string"
assert set(tool["inputSchema"]["required"]) == {"project_id", "sql", "id"}
assert tool["annotations"]["readOnlyHint"]

def mcp_query(project_id, statement):
    arguments = {"project_id": project_id, "sql": statement, "id": str(uuid.uuid4())}
    deadline = time.monotonic() + 30
    while True:
        result = mcp("tools/call", {"name": tool["name"], "arguments": arguments})
        if result.get("isError") or not json.loads(result["content"][0]["text"]).get("pending"):
            return result
        assert time.monotonic() < deadline, "MCP SQL job did not finish"
        time.sleep(0.1)

statement = "SELECT count(*) AS n FROM events"
result = mcp_query(project["id"], statement)
assert not result.get("isError"), result
assert json.loads(result["content"][0]["text"]) == sql(statement)
assert mcp_query(other["id"], statement)["isError"]
assert mcp_query(2147483647, statement)["isError"]
assert mcp_query(project["id"], "DELETE FROM public.logs")["isError"]

no_analytics, _ = request("POST", "/api/tokens", 201, {
    "description": "MCP without Game Growth permissions",
    "permissions": [],
    "project_ids": [project["id"]],
})
assert all(item["name"] != tool["name"] for item in
           mcp("tools/list", {}, no_analytics["token"])["tools"])
assert mcp("tools/call", {"name": tool["name"], "arguments": {
    "project_id": project["id"], "sql": statement, "id": str(uuid.uuid4()),
}}, no_analytics["token"])["isError"]
request("DELETE", f"/api/tokens/{no_analytics['id']}", 204)
request("DELETE", f"/api/tokens/{mcp_token['id']}", 204)

if args.browser_state:
    args.browser_state.touch(mode=0o600)
    args.browser_state.write_text(json.dumps({
        "origin": origin,
        "project": project["id"],
        "cookies": [{"name": c.name, "value": c.value, "url": origin} for c in cookie_jar],
    }))
print("Rustrak smoke test passed: event receipts, attribution, retention, deduplication, CORS, finance, filters, SQL widgets, landing and gameplay logs, project isolation, config, experiments and MCP.")
