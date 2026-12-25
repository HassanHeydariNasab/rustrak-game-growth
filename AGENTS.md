# Development compatibility

While a feature is still in development and has no users, use its current format directly. Skip legacy readers, migrations, and compatibility shims unless explicitly requested.

# Plugin upgrades

When shipping a Game Growth plugin change that should upgrade existing installations, bump the plugin version in `package.json`, `package-lock.json`, `Cargo.toml`, and `Cargo.lock`. Update the `game-growth-setup` image tag in `deploy/rustrak.postgres.compose.yaml` and the example package filename in `README.md` to match. During deployment, the setup service compares the bundled plugin version with the installed version and skips uploading when they match.
