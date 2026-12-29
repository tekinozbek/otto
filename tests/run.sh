#!/usr/bin/env bash
# In-game test: runs a separate headless copy of Factorio with its own config and write-data
# folder (so it doesn't touch your saves or a running game), loads this mod and the otto-test
# harness on player.zip, an empty map that has a player, and prints the harness's results.
#   bash tests/run.sh [path/to/factorio.exe]      (SPACE_AGE=1 to also load Space Age)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
repo="$(dirname "$here")"
exe="${1:-/c/Program Files (x86)/Steam/steamapps/common/Factorio/bin/x64/factorio.exe}"
# Headless Factorio has no sound, and doesn't know this option.
audio=--disable-audio; [[ "$exe" == *.exe ]] || audio=
work="${TMPDIR:-/tmp}/otto-test-${SPACE_AGE:-0}"
rm -rf "$work" && mkdir -p "$work/mods" "$work/data"
win() { cygpath -m "$1" 2>/dev/null || echo "$1"; }
cat > "$work/config.ini" <<INI
[path]
read-data=__PATH__executable__/../../data
write-data=$(win "$work/data")
INI
cp -r "$repo" "$work/mods/otto" && rm -rf "$work/mods/otto/.git" "$work/mods/otto/tests"
# No script can press a key, so the test copy gets a way for the harness to start trips and see how
# they end.
cat >> "$work/mods/otto/control.lua" <<'LUA'
local otto, results, exported = require("otto"), {}, nil
require("record").saved = function(data) exported = data end
otto.ended = function(trip, message)
  if trip.vehicle.valid then results[trip.vehicle.unit_number] = message or "ended" end
end
remote.add_interface("otto-test-hook", {
  start = function(vehicle, target, near) otto.start(vehicle, target, near or 0) end,
  summon = function(player) otto.summon(game.get_player(player)) end,
  drive_to = function(player, target) otto.drive_to(game.get_player(player), target) end,
  take_over = function(player) otto.take_over(game.get_player(player)) end,
  result = function(unit) return results[unit] end,
  clear = function(unit) results[unit] = nil end,
  busy = function(unit) return storage.trips[unit] ~= nil end,
  call = function(vehicle, target, near) otto.start(vehicle, target, near).called = true end,
  add_stop = function(unit, target) otto.add_stop(storage.trips[unit], target) end,
  -- How many stops it still has, how many of them are planned, and how many lines are drawn.
  progress = function(unit)
    local trip = storage.trips[unit]
    if trip then return { stops = #trip.stops, planned = #trip.ends, lines = #(trip.lines or {}), state = trip.state } end
  end,
  export = function(player) exported = nil otto.export(game.get_player(player)) end,
  -- What the last file has in it.
  exported = function()
    if not exported then return end
    local r = exported
    return { called = r.called, driven = #r.driven, routes = #r.routes, chunks = #r.ground.chunks, last = r.log[#r.log][2] }
  end,
  -- As if this player had driven this vehicle last.
  drove = function(player, vehicle) storage.last[player] = vehicle end,
})
LUA
cp -r "$here/otto-test" "$work/mods/otto-test"
sa=false; [ "${SPACE_AGE:-0}" = 1 ] && sa=true
cat > "$work/mods/mod-list.json" <<JSON
{"mods":[{"name":"base","enabled":true},{"name":"quality","enabled":true},
{"name":"recycler","enabled":true},
{"name":"elevated-rails","enabled":$sa},{"name":"space-age","enabled":$sa},{"name":"otto","enabled":true},{"name":"otto-test","enabled":true}]}
JSON
save="$here/player.zip"
"$exe" --config "$(win "$work/config.ini")" --mod-directory "$(win "$work/mods")" --benchmark "$(win "$save")" \
  --benchmark-ticks 5000 $audio > "$work/bench.log" 2>&1 || true

out="$work/data/script-output/otto-test.txt"
if [ -f "$out" ]; then cat "$out"; else echo "no results; see $work/bench.log"; tail -40 "$work/bench.log"; fi
grep -qs "RESULT PASS" "$out"
