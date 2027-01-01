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
# Each run has its own folder, so two can run at the same time. It stays if something fails.
work="$(mktemp -d "${TMPDIR:-/tmp}/otto-test-XXXXXX")"
mkdir -p "$work/mods" "$work/data"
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
local otto, show, results, exported = require("otto"), require("show"), {}, nil
local said = {}
otto.said = function(player, message) said[player.index] = message end
require("record").saved = function(data) exported = data end
otto.ended = function(trip, message)
  if trip.vehicle.valid then results[trip.vehicle.unit_number] = message or "ended" end
end
-- How often a planned piece came too late, although it took no longer than it may.
local map, planner = require("map"), require("planner")
local driver, smooth, began, late = require("driver"), require("smooth"), {}, 0
local new, extend = smooth.new, driver.extend
smooth.new = function(m, ...) began[m] = game.tick return new(m, ...) end
driver.extend = function(trip, ...)
  local result = extend(trip, ...)
  if result == "late" and game.tick - began[trip.map] <= 40 then late = late + 1 end
  return result
end
remote.add_interface("otto-test-hook", {
  late = function() return late end,
  start = function(vehicle, target, near) otto.start(vehicle, target, near or 0) end,
  -- Where it is on its route, the wall it brakes for, and where the route ends.
  info = function(unit)
    local trip = storage.trips[unit]
    if not trip then return end
    local route, job = trip.route, trip.job
    return { why = trip.why, wall = trip.wall, n = route and #route, x = route and route[#route].x, y = route and route[#route].y,
      places = job and job.faster and job.faster.places }
  end,
  -- As if belts had pushed this vehicle away from a place that is dx, dy from here. Returns how far it is put back.
  -- With `wall`, one has been built there since the map was read.
  undo = function(vehicle, dx, dy, wall)
    local p = vehicle.position
    local trip = { vehicle = vehicle, map = map.new(vehicle), shape = planner.shape(vehicle.prototype),
      was = { x = p.x + dx, y = p.y + dy } }
    map.clearance(trip.map, p.x, p.y)
    for _, block in pairs(trip.map.blocks) do block.tick = -1000 end
    if wall then vehicle.surface.create_entity({ name = "stone-wall", position = wall, force = "player" }) end
    driver.undo_belts(trip)
    local q = vehicle.position
    return q.x - p.x, q.y - p.y
  end,
  redirect = function(vehicle, target)
    return otto.redirect(storage.trips[vehicle.unit_number], target)
  end,
  summon = function(player) otto.summon(game.get_player(player)) end,
  drive_to = function(player, target) otto.drive_to(game.get_player(player), target) end,
  take_over = function(player) otto.take_over(game.get_player(player)) end,
  result = function(unit) return results[unit] end,
  clear = function(unit) results[unit] = nil end,
  busy = function(unit) return storage.trips[unit] ~= nil end,
  call = function(vehicle, target, near) otto.start(vehicle, target, near).called = true end,
  add_stop = function(unit, target) otto.add_stop(storage.trips[unit], target) end,
  -- How many stops it still has, how many of them are planned, how many lines are drawn, and who sees them.
  progress = function(unit)
    local trip = storage.trips[unit]
    if not trip then return end
    local lines, circles, seen, by = 0, 0, {}, {}
    for _, list in pairs({ trip.lines or {}, trip.guide_lines or {} }) do
      for _, object in pairs(list) do
        lines = lines + 1
        if object.type == "circle" then circles = circles + 1 end
        local players = object.players or {}
        if #players == 0 then seen.everyone = true end
        for _, player in pairs(players) do seen["player " .. (type(player) == "number" and player or player.index)] = true end
      end
    end
    for name in pairs(seen) do by[#by + 1] = name end
    return { stops = #trip.stops, planned = #trip.ends, lines = lines, circles = circles, rough = #(trip.guide_lines or {}),
      seen = table.concat(by, ", "), state = trip.state }
  end,
  export = function(player) exported = nil otto.export(game.get_player(player)) end,
  -- What the last file has in it.
  exported = function()
    if not exported then return end
    local r = exported
    -- If it has the ground under all of the rough ways and routes.
    local chunks, covered = {}, true
    for _, chunk in pairs(r.ground.chunks) do chunks[chunk.x .. "," .. chunk.y] = true end
    for size, list in pairs({ [2] = r.guides, [7] = r.routes }) do
      for _, part in pairs(list) do
        for i = 1, #part.points, size do
          covered = covered and chunks[math.floor(part.points[i] / 32) .. "," .. math.floor(part.points[i + 1] / 32)] or false
        end
      end
    end
    return { called = r.called, driven = #r.driven, routes = #r.routes, chunks = #r.ground.chunks, covered = covered, last = r.log[#r.log][2] }
  end,
  -- If the last file has the ground at this place.
  has_ground = function(x, y)
    for _, chunk in pairs(exported and exported.ground.chunks or {}) do
      if chunk.x == math.floor(x / 32) and chunk.y == math.floor(y / 32) then return true end
    end
    return false
  end,
  -- Only the mod itself can change its settings.
  show_path = function(player, on) settings.get_player_settings(player)["otto-show-path"] = { value = on } end,
  -- Draws a rough way, as if the planner had just found it.
  guide = function(unit, path) show.guide(storage.trips[unit], path) end,
  -- As if a player had just changed the setting.
  setting_changed = function()
    script.get_event_handler(defines.events.on_runtime_mod_setting_changed)({ setting = "otto-show-path" })
  end,
  -- The last message that this player got.
  said = function(player) return said[player] end,
  -- If the last trip of these two is the same one. It is 0 for trips that no player started.
  same_trip = function(a, b) return storage.records[a] ~= nil and storage.records[a] == storage.records[b] end,
  -- Gives a new trip the answers of the game's pathfinder: this path, for the wide box and for the narrow one.
  -- The narrow one is asked for the way back. `wide` is what the wide one gets: "none", "later" (it is still
  -- looking when the narrow one is done) or "found". Returns where the path that it uses starts and ends.
  paths = function(unit, path, wide)
    local trip = storage.trips[unit]
    local job, done = trip.job, script.get_event_handler(defines.events.on_script_path_request_finished)
    if wide == "found" then done({ id = job.request, path = path })
    else
      local back = {}
      for i = #path, 1, -1 do back[#back + 1] = path[i] end
      -- It asks for the narrow one now, not only after a while.
      job.asked = -1000
      script.get_event_handler(defines.events.on_tick)({ tick = game.tick })
      local narrow = job.second
      if wide == "none" then done({ id = job.request }) end
      done({ id = narrow, path = back })
    end
    local used = job.path
    return used and used[1].position.x, used and used[#used].position.x
  end,
  -- As if this player had called it, and then left the game for good.
  removed = function(vehicle, player)
    otto.start(vehicle, vehicle.position, 0)
    local trip = storage.trips[vehicle.unit_number]
    trip.called, trip.player = true, player
    storage.last[player] = vehicle
    script.get_event_handler(defines.events.on_player_removed)({ player_index = player })
    local free = storage.trips[vehicle.unit_number] == nil and storage.last[player] == nil
    storage.trips[vehicle.unit_number], storage.last[player] = nil, nil
    return free
  end,
  -- A path for a trip whose vehicle is gone, and its surface with it. The game would stop if the mod looked at that.
  late_path = function(vehicle)
    otto.start(vehicle, vehicle.position, 0)
    local unit = vehicle.unit_number
    local trip = storage.trips[unit]
    trip.job, trip.map.surface = { state = "smooth", wide_request = -5 }, nil
    vehicle.destroy()
    local good = pcall(script.get_event_handler(defines.events.on_script_path_request_finished),
      { id = -5, path = { { position = { x = 0, y = 0 } } } })
    storage.trips[unit] = nil
    return good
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
status=0
"$exe" --config "$(win "$work/config.ini")" --mod-directory "$(win "$work/mods")" --benchmark "$(win "$save")" \
  --benchmark-ticks 5000 $audio > "$work/bench.log" 2>&1 || status=$?

out="$work/data/script-output/otto-test.txt"
if [ -f "$out" ]; then cat "$out"; else echo "no results; see $work/bench.log"; tail -40 "$work/bench.log"; fi
# The game can still fail after the tests are done, so the result alone is not enough.
if [ "$status" != 0 ]; then echo "FAIL the game ended with an error ($status)"; tail -20 "$work/bench.log"
elif [ -f "$out" ] && [ "$(tail -n 1 "$out" | tr -d '\r')" = "RESULT PASS" ]; then rm -rf "$work"; exit 0; fi
echo "The logs are in $work"
exit 1
