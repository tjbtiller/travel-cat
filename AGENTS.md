# AGENTS.md — rules for agent lanes in this repository

You are a lane developing Travel Cat in your own worktree. Read `docs/DEV-LOOP.md` first; it is
binding. The short form:

- **Loops:** edit → `tools/dev/push.sh <paths…>` (unit B only, seconds); land → `tools/dev/land.sh`
  (rebase, tiered verify, lock, fast-forward `feat/open-wifi` + `main`, push to `lan`, QC evidence
  restamps itself — no director round trip, never force); release → `tools/dev/release.sh`
  (build → proof receipt once → publish consumes it → GitHub snapshot → flash both units by API).
- **Verification:** the tier for the diff (`tools/dev/what.sh`), the full matrix once per shipped
  artifact (`build/proof/<build-id>.json`). A red seen only under load is re-run once inside the
  slot and reported as a timing flake with both runs if it passes alone.
- **Standing orders (no asking):** worktree + `land.sh`, unit lease, restart a router service,
  hot-push to unit B, re-import a playlist, flash both routers by API after a green receipt.
  Every router request goes through `tools/dev/cat.sh`, or through `tools/dev/push.sh` — which
  holds the unit's lease for the whole push and asserts the active SSID and the cat's name
  before its first write and again before each later write. Both fail closed, and unit A is
  never hot-pushed.
- **Stop lines (owner only):** factory reset, stick erase/format, `sudo`, GitHub history or
  development-history pushes, Wi-Fi credentials or identity changes, the Beryl, anything the
  identity/secret guard refuses. Unit A is never hot-pushed.
- **Behaviour:** no wall-clock budgets — stop at a red or a stop line; one report at the end; peers
  coordinate directly via `write agent://<id>`; queue on a lease instead of ending the turn.
  Independent review only for tier-3 changes and risky surfaces (updater/OTA, storage/format,
  network join, TLS).
- **Privacy:** router names, SSIDs and keys never leave `identities/` and `docs-private/` — never
  into a commit, a doc or a report. GitHub receives snapshot commits only, through
  `~/tools/travelcat-gh-push.sh`.
- **Commits:** explicit paths; footer `Co-Authored-By: omp`.
