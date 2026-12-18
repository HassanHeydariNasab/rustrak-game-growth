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
        raise RuntimeError(f"Rustrak {method} {path} returned HTTP {error.code}") from None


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
    installed = next((p for p in plugins if p["id"] == plugin_id), None)
    if installed and version(installed["version"]) > version(bundled_version):
        raise RuntimeError(
            f"Installed {plugin_id} {installed['version']} is newer than bundled {bundled_version}"
        )
    if not installed or installed["version"] != bundled_version:
        request("POST", "/api/settings/plugins?approve=true", token, BUNDLE.read_bytes())
        print(f"Installed {plugin_id} {bundled_version}")
    else:
        print(f"{plugin_id} {bundled_version} already installed")

    request("PUT", f"/api/settings/plugins/{plugin_id}/settings", token, {
        "backendHost": "game-growth",
        "backendPort": 8081,
        "backendToken": service_token,
    })
    request("PUT", "/api/settings/mcp", token, {"enabled": True})
    print("Game Growth database service configured; MCP enabled.")


if __name__ == "__main__":
    try:
        main()
    except (RuntimeError, OSError, KeyError, ValueError) as error:
        print(f"Game Growth setup failed: {error}", file=sys.stderr)
        sys.exit(1)
