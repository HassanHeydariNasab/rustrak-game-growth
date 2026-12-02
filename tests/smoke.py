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
parser.add_argument("--analytics-url", help="Use the PostgreSQL analytics service for plugin data routes")
args = parser.parse_args()
origin = args.base_url.rstrip("/")
prefix = uuid.uuid4().hex[:8]
account = next(line.removeprefix("CREATE_SUPERUSER=")
               for line in args.server_env.read_text().splitlines()
               if line.startswith("CREATE_SUPERUSER="))
email, password = account.split(":", 1)
cookie_jar = http.cookiejar.CookieJar()
signed_in = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(cookie_jar))
anonymous = urllib.request.build_opener()


def request(method, path, expected, data=None, *, actor=True, headers=None):
    payload = data if isinstance(data, bytes) else json.dumps(data).encode() if data is not None else None
    defaults = {"Origin": origin}
    if payload is not None:
        defaults["Content-Type"] = "application/octet-stream" if isinstance(data, bytes) else "application/json"
    target = args.analytics_url.rstrip("/") if args.analytics_url and path.startswith("/api/projects/") and "/plugins/game-growth/" in path else origin
    req = urllib.request.Request(target + path, method=method, data=payload, headers=defaults | (headers or {}))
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
request("POST", "/api/settings/plugins", 201, bundle.read_bytes())
project, _ = request("POST", "/api/projects", 201, {"name": "Growth QA " + prefix, "platform": "godot"})
other, _ = request("POST", "/api/projects", 201, {"name": "Growth QA isolated " + prefix})
request("PUT", "/api/settings/plugins/game-growth", 200, {"allProjects": False, "projects": [project["id"], other["id"]]})
base = f"/api/projects/{project['id']}/plugins/game-growth"
other_base = f"/api/projects/{other['id']}/plugins/game-growth"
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
collect(event("tutorial-in", "tutorial_start", -10, 20))
collect(event("tutorial-out", "tutorial_complete", -10, 30))
collect(event("match-start", "progression", -10, 35, status="START", category="player vs player",
              language="pt_BR", subcategory="real_time", balls=["classic", "fire"], attempt_id="match-attempt-1",
              **{"telemetry.match": True}))
completed = event("match", "progression", -10, 40, status="COMPLETE", category="player vs player",
                  value=3, result="Left side win", subcategory="real_time", balls=["classic", "fire"],
                  attempt_id="match-attempt-1", custom_rules={"spike_pairs": 2}, **{"telemetry.match": True})
collect(completed)
collect(completed)
collect(event("match-fail", "progression", -3, 30, session_id="session-7", status="FAIL",
              category="player vs bot", value=1.25, result="Abandoned", subcategory="turn_based",
              balls=["leather"], **{"telemetry.match": True}))
collect(event("retired-match", "match_complete", -10, 43, status="COMPLETE",
              category="Two player - real-time", subcategory="match", attempt_id="retired-attempt"))
collect(event("other-progression", "progression", -10, 45, status="COMPLETE",
              category="Practice", subcategory="challenge", balls=["classic"], attempt_id="practice-attempt"))
collect(event("level-in", "progression", -10, 50, status="START", category="level-1", subcategory="chapter-a"))
collect(event("level-out", "progression", -10, 60, status="COMPLETE", category="level-1", subcategory="bonus-route"))
collect(event("level-failed", "progression", -10, 70, status="FAIL", category="level-1"))
for kind in ("level_start", "level_complete", "level_fail"):
    collect(event("retired-" + kind, kind, -10, 80, level="level-1"))
collect(event("ended", "session_end", -10, 190, duration_s=180))
collect(event("android", "session_start", -3, 10, platform="android", player_id="player-2",
              browser="", device="Pixel 8", os="Android 15", source="google", campaign="launch",
              country="br", language="pt_BR"))
collect(event("immature", "session_start", 0, 0, player_id="player-3", session_id="session-new"))
collect(first, 401)
request("POST", base + "/events", 404, first, actor=False, headers=key_headers)
request("POST", base + "/events/ack", 404, first, actor=False, headers=key_headers)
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
assert report["funnel"] == [3, 1, 1, 1], report
assert {row["level"]: (row["started"], row["completed"], row["failed"]) for row in report["levels"]} == {
    "level-1": (1, 1, 1),
    "player vs player": (1, 1, 0),
    "player vs bot": (0, 0, 1),
    "Practice": (0, 1, 0),
}, report
assert report["matches"] == report["match_players"] == report["first_match_players"] == 1, report
campaign = next(row for row in report["campaigns"] if row["source"] == "newsletter")
assert campaign == {"source": "newsletter", "campaign": "launch", "players": 1, "d1": 1.0, "d7": 1.0,
                    "net": 12_000_000, "spend": 8_000_000}, campaign
assert report["finance"]["paying_players"] == 1
assert report["finance"]["ads"] == 3_000_000 and report["finance"]["refunds"] == 1_000_000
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
landing_fields = {"language": "pt-BR", "os": "Android", "ip_address": "192.0.2.4", "utm_source": "newsletter"}
collect(event("landing-view", "landing_view", -1, 0, **landing_fields), event_source="landing")
collect(event("landing-download", "android_download_click", -1, 3600, **landing_fields), event_source="landing")
collect(event("legacy-match", "match_started", 0, 0), event_source="legacy")
collect(event("other-view", "landing_view", 0, 0, **landing_fields), target=other, event_source="landing")

def sql(statement, status=200, actor=True):
    return request("POST", base + "/widgets/sql", status, {"sql": statement}, actor=actor)[0]

assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view'")["rows"] == [{"views": 1}]
assert sql("SELECT count(*) AS legacy FROM events WHERE kind = 'match_started'")["rows"] == [{"legacy": 0}]
assert sql("""SELECT count(*) AS legacy FROM gameplay
              WHERE kind IN ('level_start', 'level_complete', 'level_fail')""")["rows"] == [{"legacy": 0}]
assert sql("""SELECT status, count(DISTINCT attempt_id) AS attempts FROM gameplay
              WHERE kind = 'progression' AND attributes->'telemetry.match'->'value' = 'true'::jsonb
                AND attempt_id IS NOT NULL
              GROUP BY status ORDER BY status""")["rows"] == [
    {"status": "COMPLETE", "attempts": 1}, {"status": "START", "attempts": 1}
]
match_fields = sql("""SELECT attributes->'balls'->'value' AS balls,
                             attributes->'custom_rules'->'value' AS custom_rules
                      FROM gameplay WHERE event_id = 'match'""")
assert match_fields["columns"] == [{"name": "balls", "type": "json"}, {"name": "custom_rules", "type": "json"}]
assert match_fields["rows"] == [{"balls": ["classic", "fire"], "custom_rules": {"spike_pairs": 2}}]
assert sql("SELECT count(*) AS sessions FROM gameplay WHERE kind = 'session_start'")["rows"] == [{"sessions": 5}]
assert sql("SELECT sum(duration_s) AS play_seconds FROM gameplay WHERE kind = 'session_end' AND platform = 'web'")["rows"] == [{"play_seconds": 180}]
assert sql("""WITH date_range AS (
    SELECT extract(epoch FROM now() - INTERVAL '7 days') AS start_at
), player_starts AS (
    SELECT platform, player_id, min(first_seen) AS first_seen
    FROM gameplay WHERE kind = 'session_start' AND occurred_at >= (SELECT start_at FROM date_range)
    GROUP BY 1, 2
)
SELECT count(*) AS active_players,
    count(*) FILTER (WHERE first_seen >= start_at) AS new_players,
    count(*) FILTER (WHERE first_seen < start_at) AS returning_players
FROM player_starts CROSS JOIN date_range""")["rows"] == [
    {"active_players": 3, "new_players": 2, "returning_players": 1}
]
assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view' AND platform = 'android'")["rows"] == [{"views": 0}]
assert sql("SELECT count(*) AS views FROM events WHERE kind = 'landing_view' AND source = 'newsletter'")["rows"] == [{"views": 1}]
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
attributes = request("GET", base + "/widgets/fields", 200)[0]
assert {"name":"duration_s", "type":"number"} in attributes
assert {"name":"language", "type":"string"} in attributes
assert {"name":"balls", "type":"json"} in attributes
assert {"name":"custom_rules", "type":"json"} in attributes
request("GET", base + "/widgets/fields", 401, actor=False)
sql("SELECT count(*) AS n FROM events", 401, actor=False)
for denied in (
    "SELECT * FROM public.logs",
    "SELECT count(*) FROM game_growth.widget_events",
    "SELECT * FROM pg_roles",
    "SELECT set_config('game_growth.widget_project', '2', true)",
    "SELECT pg_sleep(10)",
    "SELECT $1::text AS filter",
    "SELECT 1; SELECT 2",
    "SELECT * INTO copies FROM events",
    "WITH mutation AS (DELETE FROM public.logs RETURNING id) SELECT * FROM mutation",
    "SELECT 1 AS same, 2 AS same",
    "SELECT * FROM events FOR UPDATE",
):
    sql(denied, 400)

configuration = {"values": {"default_turn_based": False}, "rollouts": [
    {"key": "default_turn_based", "value": True, "percent": 100, "platform": "web", "build": "qa-rollout"}
]}
publish = {"expected_revision": 0, "document": configuration, "note": "Initial configuration"}
request("POST", base + "/config/publish", 204, publish)
request("POST", base + "/config/publish", 400, publish)
tester = {"player_id": "preview-player", "platform": "web", "build": "qa-rollout"}
preview, _ = request("POST", base + "/config/preview", 200, tester)
assert preview["values"] == {"default_turn_based": True}
client, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
assert client == preview
other_controls, _ = request("GET", other_base + "/controls", 200)
assert other_controls["history"] == []
request("POST", base + "/experiments/create", 204, {
    "experiment_key": "pace", "parameter": "default_turn_based", "traffic": 100,
    "control": False, "treatment": True, "platform": "web", "build": "qa-rollout",
})
assignment, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
arm = assignment["assignments"]["default_turn_based"]["variant"]
assert assignment["values"]["default_turn_based"] == (arm == "treatment")
exposure = {"player": tester, "experiment_key": "pace", "variant": arm}
ack, _ = request("POST", base + "/experiments/expose/ack", 200, exposure, actor=False, headers=key_headers)
assert ack == {"accepted": True}
request("POST", base + "/experiments/expose", 204, exposure, actor=False, headers=key_headers)
controls, _ = request("GET", base + "/controls", 200)
assert controls["outcomes"][0]["exposed"] == 1
collect(event("experiment-match", "progression", 0, int(time.time()) - day,
              player_id=tester["player_id"], status="COMPLETE", category="Two player",
              subcategory="turn_based", balls=["classic"], attempt_id="experiment-match-attempt",
              **{"telemetry.match": True}))
controls, _ = request("GET", base + "/controls", 200)
assert controls["outcomes"][0]["observed"] == 1, controls["outcomes"]
request("POST", base + "/experiments/state", 204, {"experiment_key": "pace", "state": "paused"})
paused, _ = request("POST", base + "/config/evaluate", 200, tester, actor=False, headers=key_headers)
assert paused["assignments"] == {} and paused["values"] == {"default_turn_based": True}

if args.browser_state:
    args.browser_state.touch(mode=0o600)
    args.browser_state.write_text(json.dumps({
        "origin": origin,
        "project": project["id"],
        "cookies": [{"name": c.name, "value": c.value, "url": origin} for c in cookie_jar],
    }))
print("Rustrak smoke test passed: attribution, retention, deduplication, CORS, finance, filters, SQL widgets, landing and gameplay logs, project isolation, config and experiments.")
