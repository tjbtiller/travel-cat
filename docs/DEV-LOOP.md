# The dev loop — fast lanes that still verify what changed

Three loops, three commands. Verification follows the change: the minimal set for the diff on
every landing, the full matrix exactly once per shipped artifact.

## The loops

| Loop | Command | What it does |
|---|---|---|
| edit → router | `tools/dev/push.sh [--wait N] <paths…>` | copies `files/`+`web/` paths to **unit B** over SSH, restarts only the owning service, smokes `op=state` + the service, stamps drift on the router (seconds, not hours) |
| land | `tools/dev/land.sh` | rebase onto `feat/open-wifi` → `tools/dev/verify.sh` (the tier for the diff) → merge gate → fast-forward `feat/open-wifi` + `main` → push to `lan` → QC evidence restamps itself → receipt. No director round trip. Never force. |
| release | `tools/dev/release.sh [--dry-run] [--channel stable\|beta] [--notes "…"]` | build → full proof on the images (`build/proof/<build-id>.json`, once) → publish (consumes the receipt; no suites re-run) → GitHub snapshot (`~/tools/travelcat-gh-push.sh`) → flash B then A by API (`cat.sh`; `tools/dev/flash-unit.sh`: TV bundle current, restart, install, one retry, the channel list back, the full verification list) → summary |

The release is two steps: `tools/dev/release.sh build-prove`, then `tools/dev/release.sh
publish` (no argument runs both). The stop between them is where a lane waits on another
lane's on-unit proof of the built image — nothing is published until `publish` runs. Per
unit (B first, then A) the flash step is `tools/dev/flash-unit.sh`, and `--dry-run` prints
its whole plan: the TV bundle brought to the store's current (the unit's own `extras.check`
first; `extras.install` when the bundle is installed but behind — the check restores what a
firmware update removed and does not upgrade), a restart through the unit's API, the install
by API with one restart-and-retry after a memory refusal, the wait for the TV bundle and the
channel list to come back (about seven minutes after boot), then the list: build id,
identity and own Wi-Fi, the updater, the Library, the app on http and https, TV version,
channels and guide rows, a Live TV segment, the pause request, name resolution, and the
Channels tab in one screenshot. Every red names the unit and the check. The step waits for
this PC to be attached to the unit again after every restart, asking NetworkManager for a
scan each round (it auto-joins the other unit's network meanwhile). `land.sh --selftest`
runs it against a stand-in unit.

Router access always goes through `tools/dev/cat.sh <A|B> <op> [--data json]`: it takes the
unit's lease (`tools/dev/unit-lease.sh`), switches this PC's Wi-Fi to that unit's SSID,
asserts SSID + the cat's own name against `identities/unit-<unit>.json`, and fails closed on
any mismatch. A hot-push goes through `tools/dev/push.sh`, which holds unit B's lease for the
whole push and asserts the active SSID and the cat's name before its first write and again
before each later write (each service restart, the drift stamp), failing closed the same way.
Hot-push to unit B is a standing order; **unit A is never hot-pushed** — it only sees released,
proven images.

## Tiers — verify what changed, prove the artifact once

`tools/dev/what.sh <base> [<head>]` prints the tier; `tools/dev/verify.sh --base … --head …
--receipt <file>` runs that set. Unknown paths → the full matrix.

- **tier 0** — docs, `tools/dev/` itself, meta files: shell syntax + diff hygiene. No simulator.
- **tier 1** — host tools under `tools/`: tier 0 + lint of the changed tools.
- **tier 2** — overlay/PWA (`files/`, `web/`, `extras/`): the tiered simulator set for the
  touched surface (`tcstate:<area>`, `ota`, `web`, `firstboot`, `e2e`).
- **tier 3** — updater/OTA, storage/format, network join, TLS, or anything the tier picker
  cannot classify: the full tiered set + **independent review** before landing.

The FULL matrix on built images runs **once**, in `tools/build-image.sh`, and its receipt
(`build/proof/<build-id>.json`) rides the artifact: `tools/publish-ota.sh` refuses to publish
without a matching green receipt and never re-runs suites. A publish is a receipt check, not a
test run. Suites queue through `tools/dev/sim-slot` (N flock slots) instead of waiting for a
quiet PC.
A receipt is the whole matrix or nothing: exactly the five suites — firstboot, tcstate, ota, web,
e2e — each once, tier full. `tools/dev/proof-receipt.sh` refuses any other set of entries (a matrix
that dies mid-run leaves a partial entries file beside the image, and completing it by hand must not
turn it into a green receipt), and `tools/publish-ota.sh` judges the receipt by the same rule at the
gate, where the release leaves.

## STANDING ORDERS — do these without asking anyone

- Work in your own worktree; land with `tools/dev/land.sh`.
- Take the unit lease (`unit-lease.sh acquire B`); queue on it instead of ending your turn.
  The lease is for SHORT critical sections only — one `cat.sh` request, one `push.sh` run
  (push.sh takes it for the whole push, assertion included),
  one release step — and never outlives `TC_LEASE_TTL` (300s default). Never held across a
  measurement, a bench session or a simulator; long bench work takes explicit
  acquire/release pairs around each section and says so in its report. The lease belongs to the
  process that took it: once that process is gone the holder ends within a second or two and
  `TC_LEASE_TTL` is only the hard stop — `cat.sh` releases on every exit path, and a bench
  section's acquire/release pair is taken from one shell that stays alive for it; the sims
  never touch the lease (`tools/dev/check-sim-no-lease.sh` gates that).
- Restart a router service by API or through `push.sh` (it restarts only the owning service).
- Hot-push to **unit B** with `push.sh`: it refuses unless this PC is on unit B's Wi-Fi and the
  cat answers as unit B, before anything is written — if this PC is on unit A, `cat.sh B state`
  attaches it to B first. Then smoke with `cat.sh B state`.
- Re-import a playlist on unit B.
- Flash both routers by API (`release.sh`, or `cat.sh <A|B> ota.install`) after a **green proof
  receipt**.

## STOP LINES — these still need the owner

- Factory reset of a unit; erasing or formatting a stick.
- `sudo` anything.
- Anything touching GitHub history, or pushing development history anywhere.
- Changing a router's Wi-Fi credentials or identity.
- The Beryl on the bench — never touched.
- Anything the identity/secret guard refuses.

## Lane behaviour

- **No wall-clock budgets.** Stop only at a red you cannot resolve or a stop line.
- One report at the end; no waiting for acknowledgements.
- Peers coordinate directly (`write agent://<id>`); ask the one agent that can answer, keep
  working on whatever the question does not block.
- Queue on a lease instead of ending the turn.
- A red that appears only under load is re-run once inside the slot; if green alone, report it
  as a timing flake **with both runs** — never silently accepted.
- Run every simulator with `< /dev/null`, and one heavy suite on this box at a time. A sim
  run as a named service or background job gets a pipe for stdin that never ends; a guest
  `tc-api` call with no body of its own then reads that pipe forever and the scenario hangs
  holding the suite lock (thirteen minutes, once). The simulators harden this themselves on
  `perf/sim-fast`; the rule stands until that lands.
- A landing takes `/tmp/tc-sim.lock` **if and only if it will run at least one simulator
  suite** — one heavy suite on the box at a time, and never a simulator-free landing queued
  behind one. `land.sh` decides it itself and prints the case in its landing line:
  selector present, tier 0 → no lock; selector present, tier ≥ 1 → lock; selector absent →
  by path (docs, `docs-private/`, `tools/dev/`, host tools `tools/*.sh` and comments-only
  shell edits are simulator-free: diff hygiene + shellcheck + the sims-never-lease gate, no
  lock; anything else is proved by the full suite list under the lock). A no-lock landing
  still lands on a green proof — a simulator-free one. Never a skipped proof.
- **A landing proves the surface it changed, green on the final tree; the full matrix is owed
  once, on the built image.** Until the selector lands, a lander names its proof explicitly:
  `TC_LAND_CHECKS='ota tcstate:ota tcstate:library' tools/dev/land.sh` runs exactly that list
  under the sim lock and prints it in the landing line (`suite[:scenario …]`; with neither
  selector nor list, the full suite list runs). Publish/build/OTA/TLS tooling and the
  simulators never count as simulator-free — the ota simulator exercises `publish-ota.sh`
  (`tools/dev/land.sh --selftest` pins it).
- Independent review only for tier-3 changes and the risky surfaces (updater/OTA,
  storage/format, network join, TLS) — never for tier 0/1.
- Worktree locks live inside `.git/` (`tc-land.lock`, `tc-release.lock`): invisible to `git
  status`, auto-released on death. Land and release never force.

## Hazard for tool authors: `$$` and `$PPID` are virtual in a lane shell

On this box an omp lane's bash commands come from a fork server, and `$$`/`$PPID` are the
server's bookkeeping numbers (0x4000_0000-ish), not OS pids. Five-line repro:

```sh
bash -c 'echo $$; awk "{print \$1}" /proc/self/stat; echo $PPID
         awk "/^PPid:/{print \$2}" /proc/self/status'
#        $$ and $PPID print 0x4000_0000-range numbers; /proc/self prints the SESSION's pid
#        (omp's own), not the script's; /proc/<pid> is real.
```

A script that records `$$` to a pid file, liveness-checks a holder with `kill -0 $$`-derived
pids, or compares `$PPID` against a recorded pid will silently misjudge: the pids never
exist, so "the holder died" and "the client died" can both read false while nothing runs —
or a pid REUSE makes a stranger match. The rule: never trust `$$`, `$PPID`, or `kill -0` on
them for liveness in a script that may run from a lane shell. `/proc/self` is no better
there. Read other processes from `/proc/<pid>` (a parent from `status`, a start time from
`stat`, both real); a script that must know ITSELF finds its pid by a nonce in its own
cmdline (`unit-lease.sh`, `self_pid`). Or hold locks by open fd (`flock 9` — the kernel
frees the lock at process death, no pid needed), and cap every hold with a TTL. `$!` of a
background spawn IS a real pid. In `tools/dev/` this is handled in `unit-lease.sh`
(`self_pid`/`ppid_of`/`proc_state`); `land.sh` and `release.sh` hold their gates by fd, no
pids at all.
