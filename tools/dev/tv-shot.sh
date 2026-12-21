#!/usr/bin/env bash
# tv-shot.sh — the Live TV Channels tab as a phone sees it: one screenshot and the number of channel
# rows the page drew.
#
#   tools/dev/tv-shot.sh <A|B> <out.png>          prints "<rows> rows  <path>"; exit 1 when no row was drawn
#   tools/dev/tv-shot.sh --selftest               host only: a fixture page behind a stand-in cat.sh; no router
#
# The page is the cat's own app at http://192.168.77.1/travelcat/#<tv>/channels, in headless Chrome. The
# browser talks to the unit itself, so it cannot go through cat.sh: instead the run is BRACKETED by the
# gate — cat.sh (lease, the active SSID read from the beacon, the cat's own name; fails closed) right
# before the browser starts and right after it is gone. The DOM is read once (--dump-dom) to count the
# rows, then the picture is taken (--screenshot); whoever runs the release reads the picture.
# Never prints a router name, SSID or key.
set -euo pipefail
cd "$(dirname "$0")/../.."

rows_in() {   # the number of distinct channel rows in a dumped DOM: an element of class tv-hit with a data-id
  python3 - "$1" <<'PY'
import re, sys
dom = sys.argv[1]
ids = set()
for tag in re.findall(r'<[a-zA-Z][^>]*>', dom):
    if not re.search(r'\bclass="[^"]*\btv-hit\b', tag):
        continue
    m = re.search(r'\bdata-id="([^"]+)"', tag)   # a row is a channel id: an empty data-id is no row
    if m:
        ids.add(m.group(1))
print(len(ids))
PY
}

# the selftest's scratch dir and its fixture server: not local, because the EXIT trap that removes and stops them runs after the function returns
T=''
pid=''
selftest() {   # a fixture page that draws twelve rows a moment after load, behind a stand-in cat.sh
  local port out got
  T=$(mktemp -d); trap '[ -n "${pid:-}" ] && kill "$pid" 2>/dev/null; rm -rf "$T"' EXIT
  mkdir -p "$T/standin" "$T/site/travelcat"
  cat > "$T/standin/cat.sh" <<'STUB'
#!/usr/bin/env bash
case " $* " in *" --wait "*\ B\ state\ *) echo 'gate ok'; exit 0 ;; esac   # one unit in the stand-in; any other call is a bug
echo "stand-in cat.sh: unexpected call: $*" >&2; exit 1
STUB
  cat > "$T/standin/nmcli" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  cat > "$T/site/travelcat/index.html" <<'PAGE'
<!doctype html><meta charset="utf-8"><title>fixture</title><div id="panel"></div>
<script>
  // twelve rows, added 1.5 s after load, the way the page adds them once its channel list has arrived
  setTimeout(function () {
    var p = document.getElementById('panel'), i, b;
    for (i = 0; i < 12; i++) { b = document.createElement('button'); b.className = 'tv-row tv-hit'; b.setAttribute('data-id', 'ch-' + i); b.textContent = 'Channel ' + i; p.appendChild(b); }
  }, 1500);
</script>
PAGE
  port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1]); s.close()')
  [ -n "$port" ] || { echo "tv-shot --selftest: RED — no free port for the fixture server"; return 1; }
  python3 -m http.server "$port" --bind 127.0.0.1 --directory "$T/site" >"$T/http.log" 2>&1 &
  pid=$!; chmod +x "$T/standin/"*
  for _ in $(seq 1 50); do curl -fsS -o /dev/null --max-time 1 "http://127.0.0.1:$port/travelcat/" 2>/dev/null && break; sleep 0.1; done
  curl -fsS -o /dev/null --max-time 1 "http://127.0.0.1:$port/travelcat/" 2>/dev/null || { echo "tv-shot --selftest: RED — the fixture server did not start"; return 1; }
  got=$(TC_FLASH_CAT="$T/standin/cat.sh" TC_SHOT_ORIGIN="http://127.0.0.1:$port" PATH="$T/standin:$PATH" "$0" B "$T/shot.png" 2>"$T/err") \
    || { echo "tv-shot --selftest: RED — the tool failed on a page that draws rows: $(tail -2 "$T/err")"; return 1; }
  [ "$got" = "12 rows  $T/shot.png" ] || { echo "tv-shot --selftest: RED — expected '12 rows', got '$got'"; return 1; }
  [ -s "$T/shot.png" ] && head -c 8 "$T/shot.png" | grep -q PNG || { echo "tv-shot --selftest: RED — no PNG was written"; return 1; }
  sed -i 's/i < 12/i < 0/' "$T/site/travelcat/index.html"    # a page that draws nothing: red, with zero rows
  if got=$(TC_FLASH_CAT="$T/standin/cat.sh" TC_SHOT_ORIGIN="http://127.0.0.1:$port" PATH="$T/standin:$PATH" "$0" B "$T/none.png" 2>/dev/null); then
    echo "tv-shot --selftest: RED — a page with no row must be red"; return 1
  fi
  [ "$got" = "0 rows  $T/none.png" ] || { echo "tv-shot --selftest: RED — expected '0 rows', got '$got'"; return 1; }
  echo "tv-shot --selftest: green — twelve rows counted and shot; a page with none is red"
}

[ $# -ge 1 ] || { sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
[ "$1" = --selftest ] && { selftest; exit $?; }
u=${1:?unit}; out=${2:?png}
CHROME=${CHROME:-google-chrome-stable}
CAT=${TC_FLASH_CAT:-tools/dev/cat.sh}
NMCLI=${TC_FLASH_NMCLI:-nmcli}
ORIGIN=${TC_SHOT_ORIGIN:-http://192.168.77.1}   # a selftest points this at a fixture; a release never sets it
case $u in A|B) ;; *) echo "tv-shot.sh: unit is A or B" >&2; exit 2 ;; esac
[ -x "$(command -v "$CHROME")" ] || { echo "tv-shot.sh: no $CHROME on this PC (CHROME= names another)" >&2; exit 2; }
mkdir -p "$(dirname "$out")"
"$NMCLI" dev wifi list --rescan yes >/dev/null 2>&1 || :          # NetworkManager may not have seen the cat come back
"$CAT" --wait 120 "$u" state >/dev/null                             # the gate, fails closed; attaches the PC if it must
profile=$(mktemp -d); trap 'rm -rf "$profile"' EXIT
url="$ORIGIN/travelcat/#${TV_EXTRA:-tv}/channels"
chrome_flags=(--headless=new --no-sandbox --disable-gpu --disable-dev-shm-usage --hide-scrollbars '--window-size=430,900'
              --virtual-time-budget=20000 --run-all-compositor-stages-before-draw "--user-data-dir=$profile")
dom=$("$CHROME" "${chrome_flags[@]}" --dump-dom "$url" 2>/dev/null || true)
"$CHROME" "${chrome_flags[@]}" "--screenshot=$out" "$url" >/dev/null 2>&1 || true
"$CAT" --wait 120 "$u" state >/dev/null                             # still that unit after the browser is gone
rows=$(rows_in "$dom")
if [ "$rows" -gt 0 ] && [ -s "$out" ]; then echo "$rows rows  $out"; exit 0; fi
echo "$rows rows  $out"; exit 1
