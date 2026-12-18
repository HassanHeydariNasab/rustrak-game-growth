# Game Growth

Game Growth brings campaign attribution, player retention, first-match conversion, level progression, device breakdowns, and revenue into a Rustrak project.

Configure the database service token in the plugin’s instance settings, enable the plugin on a project, then open **Game Growth → Setup** for the event endpoint and campaign link builder. The source distribution includes a Godot adapter and an integration guide for Android and web.

**Game Growth → Widgets** runs read-only SQL against the unified events dataset. Start with a preset for landing views, Android download clicks, campaigns, active players, or playtime, then choose a table, chart, or single number.

The Rustrak project’s **Logs** page shows structured gameplay events. Search for `telemetry.source:gameplay` and expand a row to see its stored attributes.

The analytics permission covers reports and raw game events. The finance permission covers trusted backend submission of purchases, ad revenue, refunds and spend.

Remote config supports version history, rollback, platform and build targeting, and staged rollouts. A/B tests use stable assignments, explicit exposure, mature outcome windows, and exposure balance checks.

Connect an OAuth-capable AI assistant to Rustrak’s `/mcp`. The `plugin_game-growth__query` tool takes a project ID and a read-only SQL query over the same `events` dataset as Widgets. It requires **Game analytics → Read** on the selected project.
