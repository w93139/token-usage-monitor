# Token监测 for macOS

Native macOS 13+ menu-bar companion for the Token Usage Monitor Codex plugin.

## Version 1.7.9

The quota ring icon appears in Finder and the monitor panel. Visible panels check for committed task and rollout changes every five seconds. Expanding usage details fetches history immediately and refreshes it every five minutes while visible.

Right-click or Control-click the menu-bar percentage to quit directly. A primary click toggles the monitor popover.

The shared main-window/menu-bar panel now exposes a labeled Quit button directly in its footer, using the existing application termination cleanup.

Monthly renewal estimates require one civil-date entry, retain the original day across short months, and survive timezone changes. The footer labels estimates explicitly; no website login, browser engine, or billing network poll is added. A single system frosted-glass backdrop, tinted cards and hover/press button feedback respect Reduce Transparency and Reduce Motion.

Recovers quota collection after desktop CLI relocation or authentication expiry. Invalid quota responses preserve the previous timestamp and appear as historical. Context polling freshness is distinct from usage-event freshness; synthetic post-compaction estimates remain unknown until measured counters arrive.

Context switching now uses one searchable history list, excluding the selected task. Automatic mode follows the latest updated non-archived task; manual history selection stays fixed until returning or disappearing from available records. Same-name tasks retain separate short IDs. Context reads run independently and discard obsolete requests during rapid switching.

Task cumulative counters and last-reported context are shown separately. Task/API refresh runs independently of network quota requests, with explicit success and error states. Hover tooltips expose exact values, and animations respect Reduce Motion. Custom relay channels support local budgets, menu-bar selection and per-channel ingestion diagnostics. No API credentials are requested and changing a base URL alone does not integrate a client.

Context reads only usage/reset metadata from a bounded in-memory tail of the selected local Codex log. It is a last-call snapshot; stale, missing and reset data are labeled rather than inferred from cumulative usage.

## Features

- Live Codex remaining-quota percentage and reset countdown
- White circular remaining-quota indicator in the menu bar and quota cards
- Exact consumed percentage beneath each remaining-quota bar
- Cached quota fallback with a friendly automatic-retry status during network interruptions
- Product Logo in the panel and macOS application icon
- Collapsed usage details with account summary and 14 local calendar dates including today. Unreported days remain gaps. API call rows load on expansion.
- Mouse-hover details with exact date and Token count on the recent-usage chart
- Automatic panel opening when the app launches
- Header pin switch for a compact always-front quota badge across macOS Spaces
- Readable date ticks, 14-day total, and hover guide in the recent-usage chart
- Automatic GitHub release checks with an in-app update link
- Standard 1024×1024 black graphite application icon with transparent safe margins
- Standard resizable 420×640 macOS window with a 390×540 minimum size
- Local notifications at configurable thresholds
- Detection of scheduled resets and newly granted reset credits
- Manual refresh, local-only storage, and optional launch at login
- Immediate task refresh on opening a panel, followed by five-second polling while visible. Hidden panels pause detail reads and retain only the selected menu-bar budget. The task switcher shows five recent unarchived alternatives and searches the most recent 100 records, including archived tasks.
- Local usage ingestion for OpenAI, DeepSeek, and compatible API responses
- OpenAI/DeepSeek Token budgets with used and remaining quota displays
- Selectable Codex, OpenAI, or DeepSeek quota source for the menu-bar ring
- No prompt text, response text, email address, or API key persistence

## Build

```sh
./scripts/build_app.sh
```

The finished app is written to `dist/Token监测.app`. Move it to the
Applications folder and launch it; the remaining-quota percentage will appear in the
menu bar. The app requires a local Codex CLI installation, an authenticated
Codex session, and macOS 13 or newer.

The app is ad-hoc signed for local use. Public distribution requires an Apple
Developer ID signature and notarization.
