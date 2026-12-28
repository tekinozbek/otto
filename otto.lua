-- Drives a car or tank to a place that you pick, or calls your empty one to you. The game's own
-- pathfinder finds a rough way, planner.lua turns it into a route the vehicle can drive without
-- touching anything, smooth.lua makes that straight, and driver.lua drives it. The vehicle only starts
-- when the whole route is planned. On long trips, faster.lua first looks for a faster way than the short
-- one from the game's pathfinder. If it can't get there safely, it stays where it is or stops, and says
-- why. When you call it, closest.lua then finds the best place near you that it can get to.
--
-- storage.trips: by unit number of the vehicle, the trips that are under way. A trip goes to one or more
-- `stops`, and `ends` has the index in the route where each planned stop is. `job` is the planning that
-- is going on: for the first stop while the vehicle stands still, or for the next one while it drives.
-- storage.last: by player index, the car or tank that the player drove last.
local map = require("map")
local planner = require("planner")
local smooth = require("smooth")
local driver = require("driver")
local closest = require("closest")
local faster = require("faster")
local show = require("show")
local otto = {}

local SEARCH_PER_TICK = 72 -- shared by all trips
local SMOOTH_PER_TICK = 250
local CLOSEST_PER_TICK = 200
local FASTER_PER_TICK = 300
local LONG = 100 -- tiles to the stop from where it is worth to look for a faster way
local MAX_REPLANS = 8 -- without getting closer to the stop
local CLOSER = 20 -- tiles that count as getting closer
local SPOTS = 4 -- places to try near the destination
local SPOT_RANGE = 9 -- how far from the destination they can be
local CALL_RANGE = 500 -- how far to look for an empty vehicle

local function say(player, message, vehicle, extra)
  player.print({ "otto." .. message, vehicle and vehicle.valid and vehicle.localised_name or "", extra })
end

local function tell(trip, message)
  local player = trip.player and game.get_player(trip.player)
  if player and player.connected then say(player, message, trip.vehicle) end
end

-- A text above the vehicle while it stands still and plans.
local function sign(trip, on)
  if trip.sign and trip.sign.valid then trip.sign.destroy() end
  trip.sign = nil
  if on and trip.player then
    trip.sign = rendering.draw_text({
      text = { "otto.sign" }, surface = trip.vehicle.surface, target = { entity = trip.vehicle, offset = { 0, -2.5 } },
      color = { 1, 1, 1 }, scale = 1.5, alignment = "center", players = { trip.player },
    })
  end
end

-- The button on the shortcut bar is lit while a vehicle is on its way to the player.
local function light(trip, on)
  local player = trip.called and trip.player and game.get_player(trip.player)
  if player then player.set_shortcut_toggled("otto-summon", on) end
end

-- A copy of the list of trips. A loop that can end trips has to use this: if a trip is taken out of the
-- list while pairs() goes through it, the next one is left out.
local function all_trips()
  local trips = {}
  for unit, trip in pairs(storage.trips) do trips[unit] = trip end
  return trips
end

-- Ends a trip. With `leave`, someone else has the wheel now, so the vehicle is not touched.
local function stop(unit, message, leave)
  local trip = storage.trips[unit]
  if not trip then return end
  if message then tell(trip, message) end
  storage.trips[unit] = nil
  sign(trip, false)
  light(trip, false)
  show.clear(trip)
  if otto.ended then otto.ended(trip, message) end -- for the tests
  if trip.vehicle.valid and not leave then
    -- Keep braking after the trip. A player who gets in takes over from this.
    driver.brake(trip.vehicle)
    if trip.vehicle.speed ~= 0 then
      trip.vehicle.riding_state = {
        acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight,
      }
    end
  end
end

-- Free places near the target where the vehicle can stand in any direction, the best ones first.
local function find_spots(trip, target, start, from, to)
  local m, shape = trip.map, trip.shape
  local list = {}
  for ring = from, to, 0.75 do
    local count = ring == 0 and 1 or math.ceil(ring * 4)
    for i = 1, count do
      local a = i / count * 2 * math.pi
      local x, y = target.x + math.sin(a) * ring, target.y - math.cos(a) * ring
      if planner.can_stop(m, shape, x, y) then
        local far = math.sqrt((x - start.x) ^ 2 + (y - start.y) ^ 2)
        list[#list + 1] = { x = x, y = y, cost = ring + far * 0.3 }
      end
    end
  end
  table.sort(list, function(p, q)
    if p.cost ~= q.cost then return p.cost < q.cost end
    if p.x ~= q.x then return p.x < q.x end
    return p.y < q.y
  end)
  local spots = {}
  for _, p in ipairs(list) do
    local apart = true
    for _, q in ipairs(spots) do
      if (p.x - q.x) ^ 2 + (p.y - q.y) ^ 2 < 9 then apart = false end
    end
    if apart then
      spots[#spots + 1] = p
      if #spots == SPOTS then break end
    end
  end
  return spots
end

-- The game's pathfinder finds nothing if its box doesn't fit at the start. So this looks for a free
-- place next to the start of the route, with nothing in between, where a box of this size fits.
local function guide_start(trip, at, half)
  local m = trip.map
  local want = math.min(half * 1.42, map.REACH - 0.2)
  for ring = 0, 6, 0.5 do
    local count = ring == 0 and 1 or math.ceil(ring * 6)
    for i = 1, count do
      local a = i / count * 2 * math.pi
      local dx, dy = math.sin(a), -math.cos(a)
      if map.clearance(m, at.x + dx * ring, at.y + dy * ring) >= want then
        local free = true
        for d = 0.5, ring - 0.5, 0.5 do
          if map.clearance(m, at.x + dx * d, at.y + dy * d) < 0.3 then free = false break end
        end
        if free then return { x = at.x + dx * ring, y = at.y + dy * ring } end
      end
    end
  end
  return { x = at.x, y = at.y }
end

-- Searches for a route along this path.
local function follow(trip, job, path)
  show.guide(trip, path)
  job.state = "search"
  -- One bad path must not use up all the steps, or else the other ones are never tried.
  local steps = math.min(job.steps, planner.MAX_STEPS / 2)
  job.search = planner.new(trip.map, trip.shape, job.from, job.from.a / (2 * math.pi), path, job.goal, steps)
end

-- Asks the game's pathfinder for the next guide. Each spot is tried with a wide box, which avoids
-- narrow gaps, and then with a small one. Places from closest.lua come with their own guide.
local function request(trip, job)
  local spot = job.spots[job.close and job.try + 1 or math.floor(job.try / 2) + 1]
  if not spot then return false end
  job.goal = spot
  if spot.path then
    follow(trip, job, spot.path)
    return true
  end
  local half = job.try % 2 == 0 and math.min(trip.shape.around + 0.3, 2.4) or trip.shape.w + planner.MARGIN - 0.05
  job.state = "path"
  job.request = trip.map.surface.request_path({
    bounding_box = { { -half, -half }, { half, half } },
    collision_mask = trip.vehicle.prototype.collision_mask,
    start = guide_start(trip, job.from, half), goal = spot, radius = 1,
    -- For the vehicle's own force, the path would lead through trees and rocks, for units to destroy.
    force = "neutral",
    can_open_gates = true, entity_to_ignore = trip.vehicle, path_resolution_modifier = 0,
    pathfind_flags = { cache = false, prefer_straight_paths = false },
  })
  return true
end

-- Reads the map again. The game's pathfinder finds nothing if someone stands where the route starts or
-- ends, so this looks for people there. It forgets the people and vehicles that have left since they
-- were in the way.
local function refresh(trip, places)
  trip.map.blocks, trip.map.danger = {}, {}
  local extra = {}
  for _, place in pairs(places) do
    for _, who in pairs(trip.map.surface.find_entities_filtered({ type = "character", position = place, radius = 10 })) do
      if who ~= trip.vehicle.get_driver() and who ~= trip.vehicle.get_passenger() then
        extra[#extra + 1] = map.to_box(who.bounding_box)
        extra[#extra].who = who
      end
    end
  end
  for _, box in ipairs(trip.map.extra) do
    if box.who and box.who.valid and map.distance(box, box.who.position.x, box.who.position.y) < 0.5 then extra[#extra + 1] = box end
  end
  trip.map.extra = extra
end

local plan

-- There is no way to the place of this job.
local function give_up(unit, trip, job, reason)
  if trip.called and not job.close then
    -- Then get as close to the player as it can.
    job.close, job.reason, job.search, job.steps = true, reason == "danger" and reason or "no-route", nil, planner.MAX_STEPS
    job.state = "closest"
    driver.update_power(trip.physics, trip.vehicle)
    job.closest = closest.new(trip.map, trip.shape, trip.physics,
      guide_start(trip, job.from, (trip.shape.r + planner.MARGIN) / 1.42), trip.place or trip.target)
  elseif trip.place then stop(unit, "arrived-close")
  elseif #trip.stops == 1 then stop(unit, job.reason or reason)
  else
    -- Leave this one out, and go on to the next.
    tell(trip, "skipped")
    trip.job = nil
    table.remove(trip.stops, #trip.ends + 1)
    if #trip.ends == 0 then
      trip.target, trip.replans, trip.nearest = trip.stops[1], 0, nil
      plan(unit, trip)
    else show.route(trip) end
  end
end

local function next_try(unit, trip, job)
  if job.search then job.steps = job.steps - job.search.done end
  job.search = nil
  if job.short and job.steps >= 500 then
    -- The faster way didn't work out, so try the short one.
    local path = job.short
    job.short, job.fast = nil, nil
    return follow(trip, job, path)
  end
  job.try = job.try + 1
  -- When it is called, closest.lua finds out sooner than the other spots would if there is a way at all.
  local enough = trip.called and not job.close and job.try >= 2
  if enough or job.steps < 500 or not request(trip, job) then give_up(unit, trip, job, job.danger and "danger" or "no-route") end
end

-- Starts to plan the way to `target`. `from` is where the route starts: x, y and heading.
local function new_job(unit, trip, target, near, from)
  local job = { from = from, try = 0, steps = planner.MAX_STEPS }
  trip.job = job
  job.spots = find_spots(trip, target, from, near, near + SPOT_RANGE)
  if not request(trip, job) then give_up(unit, trip, job, "no-space") end
end

-- Plans the way to the next stop from where the vehicle stands.
function plan(unit, trip)
  local vehicle = trip.vehicle
  local left = map.distance({ trip.target.x, trip.target.y, 0, 0, 1, 0 }, vehicle.position.x, vehicle.position.y)
  if not trip.nearest or left < trip.nearest - CLOSER then trip.nearest, trip.replans = left, 0 end
  trip.replans = trip.replans + 1
  if trip.replans > MAX_REPLANS then return stop(unit, "blocked") end
  refresh(trip, { vehicle.position, trip.target })
  trip.waited, trip.still, trip.route, trip.job, trip.ends = 0, 0, nil, nil, {}
  trip.state = "plan"
  sign(trip, true)
  show.route(trip)
  local at = vehicle.position
  new_job(unit, trip, trip.target, trip.near, { x = at.x, y = at.y, a = vehicle.orientation * 2 * math.pi })
end

-- Plans the way from the last planned stop to the one after it, while the vehicle drives.
local function plan_ahead(unit, trip)
  local target, last = trip.stops[#trip.ends + 1], trip.route[#trip.route]
  refresh(trip, { target })
  new_job(unit, trip, target, 0, { x = last.x, y = last.y, a = last.a })
end

local function occupied(vehicle)
  return (vehicle.get_driver() or vehicle.get_passenger()) and true or false
end

-- Starts a trip to `target`. `near` is how far from it the vehicle should stay.
function otto.start(vehicle, target, near, player)
  local unit = vehicle.unit_number
  if storage.trips[unit] then stop(unit) end
  local trip = {
    vehicle = vehicle, stops = { { x = target.x, y = target.y } }, ends = {}, near = near,
    player = player and player.index,
    driven = occupied(vehicle), map = map.new(vehicle),
    shape = planner.shape(vehicle.prototype), physics = driver.physics(vehicle), replans = 0,
  }
  trip.target = trip.stops[1]
  storage.trips[unit] = trip
  driver.brake(vehicle)
  trip.state = "wait" -- it has to stand still before a route can start here
  sign(trip, true)
  show.route(trip)
  return trip
end

local function near_enemies(trip, path)
  local last
  for i, p in ipairs(path) do
    p = p.position
    if not last or i == #path or (p.x - last.x) ^ 2 + (p.y - last.y) ^ 2 > 400 then
      last = p
      if map.near_enemies(trip.map, p, 0) then return true end
    end
  end
  return false
end

local function on_path(event)
  for unit, trip in pairs(storage.trips) do
    local job = trip.job
    if job and job.state == "path" and job.request == event.id then
      if not trip.vehicle.valid then return stop(unit) end
      if event.try_again_later then
        job.state, job.again = "again", game.tick + 30
      elseif not event.path then
        next_try(unit, trip, job)
      elseif near_enemies(trip, event.path) then
        job.danger = true
        next_try(unit, trip, job)
      else
        local from, goal = job.from, job.goal
        if (from.x - goal.x) ^ 2 + (from.y - goal.y) ^ 2 > LONG * LONG and not job.compared
          and faster.has_roads(trip.map, from, goal) then
          job.compared, job.short = true, event.path
          driver.update_power(trip.physics, trip.vehicle)
          job.faster = faster.new(trip.map, trip.shape, trip.physics, from, goal, event.path, trip.state == "drive")
          job.state = "faster"
        else
          follow(trip, job, event.path)
        end
      end
      return
    end
  end
end

-- The job has a route now.
local function use_route(trip, job)
  if trip.state == "drive" then
    if not driver.extend(trip, job.route) then return end
  else
    driver.prepare(trip, job.route)
    trip.state = "drive"
    sign(trip, false)
    local place, goal = trip.place or trip.target, job.goal
    local close = job.close and (goal.x - place.x) ^ 2 + (goal.y - place.y) ^ 2 > (trip.near + SPOT_RANGE) ^ 2
    if close then
      -- From now on this is where it goes, also when it has to plan again.
      trip.place = place
      trip.target, trip.near = { x = goal.x, y = goal.y }, 0
      trip.stops[1] = trip.target
    end
    if not trip.told then tell(trip, close and "driving-close" or "driving") end
    trip.told = true
  end
  trip.job = nil
  trip.ends[#trip.ends + 1] = #trip.route
  show.route(trip)
end

-- One tick of planning. `share` is how many jobs are searching at the same time.
local function work(unit, trip, job, share)
  if job.state == "again" then
    if game.tick >= job.again then request(trip, job) end
  elseif job.state == "closest" then
    local spots = closest.run(job.closest, math.max(math.floor(CLOSEST_PER_TICK / share), 20))
    if spots then
      job.closest, job.spots, job.try = nil, spots, 0
      if not request(trip, job) then give_up(unit, trip, job, job.reason) end
    end
  elseif job.state == "faster" then
    local path = faster.run(job.faster, math.max(math.floor(FASTER_PER_TICK / share), 20))
    if path ~= nil then
      local short = job.short
      job.faster = nil
      if path then job.fast = true else job.short = nil end
      follow(trip, job, path or short)
    end
  elseif job.state == "search" then
    local result, route = planner.search(job.search, math.max(math.floor(SEARCH_PER_TICK / share), 5))
    if result == "found" then
      job.search = nil
      driver.update_power(trip.physics, trip.vehicle)
      job.smooth = smooth.new(trip.map, trip.shape, trip.physics, route, job.fast)
      job.state = "smooth"
    elseif result then
      next_try(unit, trip, job)
    end
  elseif job.state == "smooth" then
    local route = smooth.run(job.smooth, math.max(math.floor(SMOOTH_PER_TICK / share), 10))
    if route then job.smooth, job.route, job.state = nil, route, "ready" end
  end
  if job.state == "ready" then use_route(trip, job) end
end

local function on_tick()
  if not next(storage.trips) then return end
  local share = 0
  for _, trip in pairs(storage.trips) do
    local state = trip.job and trip.job.state
    if state == "search" or state == "smooth" or state == "closest" or state == "faster" then share = share + 1 end
  end
  share = math.max(share, 1)
  for unit, trip in pairs(all_trips()) do
    local vehicle = trip.vehicle
    if not vehicle.valid then
      stop(unit, "lost")
    elseif occupied(vehicle) ~= trip.driven then
      -- Someone got in, and has the wheel now. Or the driver got out, and then it stops.
      stop(unit, nil, not trip.driven)
    else
      if trip.state == "drive" then
        local result, who = driver.drive(trip)
        if result == "arrived" then
          -- If there are more stops, it waits here until the way to the next one is planned.
          if #trip.ends == #trip.stops then stop(unit, trip.place and "arrived-close" or "arrived") end
        elseif result == "blocked" then
          if who and who.valid then
            local extra = trip.map.extra
            extra[#extra + 1] = map.to_box(who.bounding_box)
            extra[#extra].who = who
          end
          plan(unit, trip)
        elseif result then stop(unit, result) end
        -- It has passed a stop, and the way to the next one is planned.
        while trip.ends[2] and trip.at >= trip.ends[1] do
          table.remove(trip.ends, 1)
          table.remove(trip.stops, 1)
          trip.target, trip.replans, trip.nearest = trip.stops[1], 0, nil
        end
      else
        driver.brake(vehicle)
        if trip.state == "wait" and vehicle.speed == 0 then plan(unit, trip) end
      end
      -- The trip can be over by now.
      if storage.trips[unit] == trip then
        if trip.job then work(unit, trip, trip.job, share)
        elseif trip.state == "drive" and #trip.ends < #trip.stops then plan_ahead(unit, trip) end
      end
    end
  end
end

-- The car or tank this player drives.
local function driven_by(player)
  local vehicle = player.physical_vehicle
  if not (vehicle and vehicle.valid and vehicle.type == "car") then return end
  local who = vehicle.get_driver()
  if who and (who == player or who == player.character) then return vehicle end
end

local function has_fuel(vehicle)
  local burner = vehicle.burner
  if not burner then return true end
  return burner.remaining_burning_fuel > 0 or not (burner.inventory and burner.inventory.is_empty())
end

local function can_call(vehicle, player)
  return vehicle and vehicle.valid and vehicle.type == "car" and vehicle.force == player.force
    and vehicle.surface == player.physical_surface and not occupied(vehicle)
end

-- The last vehicle this player drove, or else the nearest empty one that isn't someone else's.
local function find_vehicle(player)
  local last = storage.last[player.index]
  if can_call(last, player) then return last end
  local taken = {}
  for index, vehicle in pairs(storage.last) do
    if index ~= player.index and vehicle.valid then taken[vehicle.unit_number] = true end
  end
  for unit in pairs(storage.trips) do taken[unit] = true end
  local at = player.physical_position
  local best, best_d
  for _, vehicle in pairs(player.physical_surface.find_entities_filtered({
    type = "car", force = player.force, position = at, radius = CALL_RANGE,
  })) do
    local p = vehicle.position
    local d = (p.x - at.x) ^ 2 + (p.y - at.y) ^ 2
    if not taken[vehicle.unit_number] and can_call(vehicle, player) and has_fuel(vehicle) and (not best or d < best_d) then best, best_d = vehicle, d end
  end
  return best
end

otto.stop = stop

function otto.summon(player)
  if player.physical_vehicle then return end
  -- Calling again while it is on its way calls it off.
  for unit, trip in pairs(storage.trips) do
    if trip.called and trip.player == player.index then return stop(unit, "cancelled") end
  end
  local vehicle = find_vehicle(player)
  if not vehicle then return say(player, "none") end
  if not has_fuel(vehicle) then return say(player, "no-fuel", vehicle) end
  local trip = otto.start(vehicle, player.physical_position, planner.shape(vehicle.prototype).around + 2.5, player)
  trip.called = true
  light(trip, true)
  tell(trip, "planning-call")
end

function otto.drive_to(player, position)
  local vehicle = driven_by(player)
  if not vehicle then return say(player, "not-driving") end
  if player.surface ~= vehicle.surface then return say(player, "other-surface") end
  if not has_fuel(vehicle) then return say(player, "no-fuel", vehicle) end
  tell(otto.start(vehicle, position, 0, player), "planning")
end

-- Adds a stop to the end of a trip. The way there is planned while the vehicle drives.
function otto.add_stop(trip, position)
  trip.stops[#trip.stops + 1] = { x = position.x, y = position.y }
  show.route(trip)
end

function otto.drive_next(player, position)
  local vehicle = driven_by(player)
  local trip = vehicle and storage.trips[vehicle.unit_number]
  if not trip then return otto.drive_to(player, position) end
  if player.surface ~= vehicle.surface then return say(player, "other-surface") end
  otto.add_stop(trip, position)
  say(player, "added", vehicle, #trip.stops)
end

script.on_event("otto-summon", function(event) otto.summon(game.get_player(event.player_index)) end)
script.on_event(defines.events.on_lua_shortcut, function(event)
  if event.prototype_name == "otto-summon" then otto.summon(game.get_player(event.player_index)) end
end)
script.on_event("otto-drive-here", function(event)
  otto.drive_to(game.get_player(event.player_index), event.cursor_position)
end)
script.on_event("otto-drive-next", function(event)
  otto.drive_next(game.get_player(event.player_index), event.cursor_position)
end)
script.on_event(defines.events.on_runtime_mod_setting_changed, function(event)
  if event.setting ~= "otto-show-path" then return end
  for _, trip in pairs(storage.trips) do show.route(trip) end
end)

-- A driving key gives the wheel back to the player.
function otto.take_over(player)
  local vehicle = driven_by(player)
  -- With the map open, these keys move the map.
  if vehicle and player.controller_type ~= defines.controllers.remote and storage.trips[vehicle.unit_number] then
    stop(vehicle.unit_number, "taken", true)
  end
end
for _, key in pairs({ "up", "down", "left", "right" }) do
  script.on_event("otto-move-" .. key, function(event)
    otto.take_over(game.get_player(event.player_index))
  end)
end

script.on_event(defines.events.on_player_driving_changed_state, function(event)
  local vehicle, player = event.entity, game.get_player(event.player_index)
  if not (vehicle and vehicle.valid and vehicle.type == "car") then return end
  local last = storage.last
  if driven_by(player) == vehicle then
    -- It belongs to whoever drove it last.
    for index, other in pairs(last) do
      if other == vehicle then last[index] = nil end
    end
    last[player.index] = vehicle
  elseif not player.physical_vehicle and not last[player.index] and not occupied(vehicle) then
    -- Got out of a vehicle that was entered before Otto was on.
    for _, other in pairs(last) do
      if other == vehicle then return end
    end
    last[player.index] = vehicle
  end
end)
script.on_event(defines.events.on_script_path_request_finished, on_path)

script.on_event(defines.events.on_tick, on_tick)
script.on_init(function()
  storage.trips, storage.last = {}, {}
  -- The mod may have been removed while a vehicle was on its way. That one is still driving.
  for _, surface in pairs(game.surfaces) do
    for _, vehicle in pairs(surface.find_entities_filtered({ type = "car" })) do
      if not occupied(vehicle) then
        vehicle.riding_state = {
          acceleration = defines.riding.acceleration.braking, direction = defines.riding.direction.straight,
        }
      end
    end
  end
end)
-- Another version may not understand the trips of this one. A car keeps its last pedal position when
-- nobody is in it, so all of them have to brake.
script.on_configuration_changed(function()
  for unit in pairs(all_trips()) do stop(unit, "cancelled") end
end)

return otto
