"""Install and configure the bundled Game Growth plugin through Rustrak's API."""
import json
import os
import re
import sys
import tomllib
import urllib.error
import urllib.request
import zipfile
from pathlib import Path

ORIGIN = "http://rustrak:8080"
BUNDLE = Path("/app/game-growth.rtp")


def request(method, path, token, data=None):
    headers = {"Authorization": f"Bearer {token}"}
    if isinstance(data, bytes):
        headers["Content-Type"] = "application/octet-stream"
    elif data is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(data).encode()
    req = urllib.request.Request(ORIGIN + path, method=method, headers=headers, data=data)
    try:
        with urllib.request.urlopen(req, timeout=120) as response:
            body = response.read()
            return json.loads(body) if body else None
    except urllib.error.HTTPError as error:
        detail = ""
        if isinstance(data, bytes):
            try:
                payload = json.loads(error.read(4096))
                detail = payload.get("error", {}).get("message") or payload.get("detail", "")
            except (ValueError, AttributeError):
                pass
        suffix = f": {detail}" if isinstance(detail, str) and detail else ""
        raise RuntimeError(f"Rustrak {method} {path} returned HTTP {error.code}{suffix}") from None


def version(value):
    match = re.match(r"^(\d+)\.(\d+)\.(\d+)", value)
    if not match:
        raise RuntimeError("Invalid installed plugin version")
    return tuple(map(int, match.groups()))


def main():
    token = os.environ["RUSTRAK_BOOTSTRAP_TOKEN"]
    service_token = os.environ["GAME_GROWTH_BACKEND_TOKEN"]
    with zipfile.ZipFile(BUNDLE) as bundle:
        manifest = tomllib.loads(bundle.read("rustrak-plugin.toml").decode())
    plugin = manifest["plugin"]
    plugin_id = plugin["id"]
    bundled_version = plugin["version"]

    plugins = request("GET", "/api/plugins", token)
    installed_version = next((p["version"] for p in plugins if p["id"] == plugin_id), None)
    print(f"{plugin_id}: installed {installed_version or 'none'}, bundled {bundled_version}", flush=True)
    if installed_version and version(installed_version) > version(bundled_version):
        raise RuntimeError(
            f"Installed {plugin_id} {installed_version} is newer than bundled {bundled_version}"
        )
    if installed_version != bundled_version:
        request("POST", "/api/settings/plugins?approve=true", token, BUNDLE.read_bytes())

    request("PUT", f"/api/settings/plugins/{plugin_id}/settings", token, {
        "backendHost": "game-growth",
        "backendPort": 8081,
        "backendToken": service_token,
    })
    request("PUT", "/api/settings/mcp", token, {"enabled": True})
    installed = request("GET", "/api/plugins", token)
    running_version = next((p["version"] for p in installed if p["id"] == plugin_id), None)
    if running_version != bundled_version:
        raise RuntimeError(f"Expected {plugin_id} {bundled_version}; Rustrak reports {running_version or 'not installed'}")
    print(f"Verified {plugin_id} {running_version}; database service configured and MCP enabled.")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, KeyError, ValueError) as error:
        print(f"Game Growth setup failed: {error}", file=sys.stderr)
        sys.exit(1)
