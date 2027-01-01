-- Drives a car or tank to a place that you pick, or calls your empty one to you. The game's own
-- pathfinder finds a rough way, planner.lua turns it into a route the vehicle can drive without
-- touching anything, smooth.lua makes that straight, and driver.lua drives it. A long way is planned in
-- pieces. The vehicle starts when the first piece is planned, and plans the others while it drives. Each
-- piece ends where the vehicle can stop, in case it finds no way to go on from there. On long trips, faster.lua first looks for a faster way than the short
-- one from the game's pathfinder. If it can't get there safely, it stays where it is or stops, and says
-- why. When you call it, closest.lua then finds the best place near you that it can get to.
--
-- storage.trips: by unit number of the vehicle, the trips that are under way. A trip goes to one or more
-- `stops`, and `ends` has the index in the route where each planned stop is. `job` is the planning that
-- is going on, while the vehicle stands still or while it drives. `job.path` is the rough way, and
-- `job.at` is how far along it the route is planned. If there is no way to go on, `failed` has the reason,
-- and the trip ends when the vehicle gets to the end of its route.
-- storage.last: by player index, the car or tank that the player drove last.
local map = require("map")
local planner = require("planner")
local smooth = require("smooth")
local driver = require("driver")
local closest = require("closest")
local faster = require("faster")
local show = require("show")
local record = require("record")
local otto = {}

local SEARCH_PER_TICK = 72 -- shared by all trips
local SMOOTH_PER_TICK = 400
local CLOSEST_PER_TICK = 200
local FASTER_PER_TICK = 300
local PIECE, LATER = 100, 200 -- tiles of the rough way to plan before it starts, and at a time after that
local OVERLAP = 200 -- tiles at the end of a piece that are made straight again together with the next one
local SMOOTH_TICKS = 40 -- about how long that takes
local MAX_SMOOTH = 120 -- it stops after so many
local CUT_PER_TICK = 100
local PATIENCE = 120 -- ticks to wait for a wide way before it looks for a narrow one too
local LONG = 100 -- tiles to the stop from where it is worth to look for a faster way
local MAX_REPLANS = 8 -- without getting closer to the stop
local CLOSER = 20 -- tiles that count as getting closer
local SIZES = 3 -- boxes to try for each of them, see request()
local MAX_CLOSEST = 3 -- how often to look for the closest place in one go
local SPOTS = 4 -- places to try near the destination
local SPOT_RANGE = 9 -- how far from the destination they can be
local CALL_RANGE = 500 -- how far to look for an empty vehicle

local function say(player, message, vehicle, extra)
  player.print({ "otto." .. message, vehicle and vehicle.valid and vehicle.localised_name or "", extra })
  if otto.said then otto.said(player, message) end -- for the tests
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

-- If another player has the wheel now, it is their trip from here on.
local function hand_over(trip)
  local who = trip.vehicle.get_driver()
  local player = who and (who.is_player() and who or who.player)
  if not player or player.index == trip.player then return end
  trip.player = player.index
  record.share(trip)
  if trip.sign then sign(trip, true) end
  show.again(trip)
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
  record.log(trip, "end", message or "stopped")
  trip.record = nil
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

-- Starts to look for the place where the next piece of the path ends.
local function next_piece(job)
  job.state, job.cut = "cut", job.at
end

-- Searches for a route along this path.
local function follow(trip, job, path)
  show.guide(trip, path)
  record.guide(trip, path)
  job.path, job.at = path, 1
  -- How long the path is from each of its points to its end.
  local left = { [#path] = 0 }
  for i = #path - 1, 1, -1 do
    local p, q = path[i].position, path[i + 1].position
    left[i] = left[i + 1] + math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2)
  end
  job.left = left
  next_piece(job)
end

-- A piece ends at the first place after so many tiles where the vehicle can stop. The last one ends at the
-- goal, and it isn't shorter than half a piece.
local function cut(trip, job, budget)
  local path, left, goal = job.path, job.left, nil
  local i, size = job.cut, trip.state == "drive" and LATER or PIECE
  while not goal do
    if i > #path or left[i] < PIECE / 2 then
      i, goal = #path + 1, job.goal
    else
      if left[job.at] - left[i] >= size then
        local p = path[i].position
        budget = budget - 1
        if planner.can_stop(trip.map, trip.shape, p.x, p.y) then goal = { x = p.x, y = p.y } end
      end
      i = i + 1
      if budget <= 0 and not goal then job.cut = i return end
    end
  end
  local piece = {}
  for k = job.at, i - 1 do piece[#piece + 1] = path[k] end
  job.at = i
  -- One bad path must not use up all the steps, or else the other ones are never tried.
  local steps = math.min(job.steps, planner.MAX_STEPS / 2)
  job.search = planner.new(trip.map, trip.shape, job.from, job.from.a / (2 * math.pi), piece, goal, steps)
  job.state = "search"
end

-- Starts to make the route of this piece straight. If the vehicle is far enough from the end of the route
-- that it already has, that end is made straight again too. So there is no kink between two pieces.
local function start_smooth(trip, job)
  local points = {}
  job.join = nil
  if trip.state == "drive" then
    local route, first = trip.route, trip.ends[#trip.ends] or 1
    -- It can get much faster until this is done, above all when it has just started.
    local speed = driver.speed_in(trip, SMOOTH_TICKS)
    local ready = trip.at + driver.fixed(trip, speed) + math.ceil(speed * 2 * SMOOTH_TICKS) + 20
    local i = math.max(#route - OVERLAP * 2, first, ready)
    while route[i] and (route[i].dir < 0 or route[i].stop) do i = i + 1 end
    if i < #route then
      job.join = i
      for k = i, #route do
        local p = route[k]
        points[#points + 1] = { x = p.x, y = p.y, a = p.a, dir = p.dir, turn = p.turn }
      end
    end
  end
  for k = job.join and 2 or 1, #job.rough do
    local p = job.rough[k]
    points[#points + 1] = { x = p.x, y = p.y, a = p.a, dir = p.dir, turn = p.turn }
  end
  driver.update_power(trip.physics, trip.vehicle)
  job.smooth = smooth.new(trip.map, trip.shape, trip.physics, points, job.join and true)
  job.state, job.smoothed = "smooth", 0
end

-- Asks the game's pathfinder for a way to the goal, for a box of this size. With `back`, it asks for the
-- way from the goal to the start.
local function ask(trip, job, half, back)
  local start, goal = guide_start(trip, job.from, half), job.goal
  if back then start, goal = goal, start end
  return trip.map.surface.request_path({
    bounding_box = { { -half, -half }, { half, half } },
    collision_mask = trip.vehicle.prototype.collision_mask,
    start = start, goal = goal, radius = 1,
    -- For the vehicle's own force, the path would lead through trees and rocks, for units to destroy.
    force = "neutral",
    can_open_gates = true, entity_to_ignore = trip.vehicle, path_resolution_modifier = 0,
    pathfind_flags = { cache = false, prefer_straight_paths = false },
  })
end

-- Asks for the next guide. Each spot is tried with three boxes: a wide one, which avoids narrow gaps, a small
-- one, and a tiny one. The box doesn't turn with the vehicle, so where trees stand close together, only the
-- tiny one fits through every gap that the vehicle fits through. Places from closest.lua come with their
-- own guide.
local function request(trip, job)
  local spot = job.spots[job.close and job.try + 1 or math.floor(job.try / SIZES) + 1]
  if not spot then return false end
  job.goal = spot
  job.wide, job.wide_request, job.raced, job.back = nil, nil, nil, nil
  if spot.path then
    follow(trip, job, spot.path)
    return true
  end
  local shape, size = trip.shape, job.try % SIZES
  local small = shape.w + planner.MARGIN - 0.05
  local half = size == 0 and math.min(shape.around + 0.3, 2.4) or size == 1 and small or (shape.r + planner.MARGIN) / 1.42
  job.state, job.asked, job.second = "path", game.tick, nil
  -- If there is no wide way, the pathfinder looks at all of the ground around before it says so, and that
  -- can take a minute. So after a while, work() asks for a narrow way too. It asks for the way back,
  -- because the pathfinder doesn't start on a second request from the same place before the first one is done.
  job.small = size == 0 and not job.patient and small or nil
  job.request = ask(trip, job, half)
  return true
end

-- Reads the map again. The game's pathfinder finds nothing if someone stands where the route starts or
-- ends, so this looks for people there. It forgets the people and vehicles that have left since they
-- were in the way.
local function refresh(trip, places)
  trip.map.blocks, trip.map.danger, trip.map.close = {}, {}, {}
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

-- The game's pathfinder has found this way.
local function use_path(trip, job, path)
  local from, goal = job.from, job.goal
  job.request, job.second, job.small, job.wide, job.danger = nil, nil, nil, nil, nil
  if (from.x - goal.x) ^ 2 + (from.y - goal.y) ^ 2 > LONG * LONG and not job.compared
    and faster.has_roads(trip.map, from, goal) then
    job.compared, job.short = true, path
    driver.update_power(trip.physics, trip.vehicle)
    -- It has more time for this while it still drives to the stop before. After a new destination, there is none.
    job.faster = faster.new(trip.map, trip.shape, trip.physics, from, goal, path, trip.state == "drive" and #trip.ends > 0)
    job.state = "faster"
  else
    follow(trip, job, path)
  end
end

-- Ends the trip, but not before the vehicle gets to the end of its route. It can stop there safely.
local function stop_later(unit, trip, reason)
  if trip.state ~= "drive" then return stop(unit, reason) end
  trip.failed, trip.job = reason, nil
  show.route(trip)
end

-- Gets as close to the player as it can.
local function find_closest(trip, job)
  job.close, job.going, job.search, job.steps = true, nil, nil, planner.MAX_STEPS
  job.closests = (job.closests or 0) + 1
  job.state = "closest"
  driver.update_power(trip.physics, trip.vehicle)
  job.closest = closest.new(trip.map, trip.shape, trip.physics,
    guide_start(trip, job.from, (trip.shape.r + planner.MARGIN) / 1.42), trip.place or trip.target)
end

-- There is no way to the place of this job.
local function give_up(unit, trip, job, reason)
  local ends, stops = trip.ends, trip.stops
  local last = ends[#ends]
  if trip.called and not job.close then
    job.reason = reason == "danger" and reason or "no-route"
    return find_closest(trip, job)
  elseif trip.place then return stop_later(unit, trip, "arrived-close")
  elseif #stops == 1 then return stop_later(unit, trip, job.reason or reason) end
  -- Leave this one out, and go on to the next. The route ends at the stop before it again, if the vehicle
  -- can still stop there.
  local back = not last or last == #trip.route
  if not back and driver.extend(trip, {}, last) == true then
    back = true
    record.route(trip, last)
  end
  if not back and #stops == #ends + 1 then return stop_later(unit, trip, reason) end
  tell(trip, "skipped")
  trip.job = nil
  table.remove(stops, #ends + 1)
  if not last then trip.target, trip.replans, trip.nearest = stops[1], 0, nil end
  if trip.state == "drive" then show.route(trip) else plan(unit, trip) end
end

-- The part of the path that is still ahead, if the vehicle has left the place where it starts. Nil if the
-- path is too far away by now.
local function from_here(job, path)
  local best, best_d = nil, PIECE * PIECE
  for i, p in ipairs(path) do
    local d = (p.position.x - job.from.x) ^ 2 + (p.position.y - job.from.y) ^ 2
    if d < best_d then best, best_d = i, d end
  end
  if not best or best == 1 then return best and path end
  local part = {}
  for i = best, #path do part[#part + 1] = path[i] end
  return part
end

local function next_try(unit, trip, job)
  if job.search then job.steps = job.steps - job.search.done end
  job.search = nil
  record.log(trip, "failed", job.danger and "danger" or job.state)
  if job.close and job.going then
    -- The ways to the other places start where the vehicle was before. So it has to look again from here.
    if job.closests < MAX_CLOSEST then return find_closest(trip, job) end
    return give_up(unit, trip, job, job.reason)
  end
  if job.short and job.steps >= 500 then
    -- The faster way didn't work out, so try the short one.
    local path = job.short
    job.short = nil
    return follow(trip, job, path)
  end
  if job.raced then
    -- The vehicle doesn't fit through the narrow way that was found first. So now it waits for the wide one.
    job.raced, job.patient, job.steps = nil, true, planner.MAX_STEPS
    if job.wide_request then
      job.state, job.request, job.wide_request = "path", job.wide_request, nil
      return
    elseif job.wide then
      local path = from_here(job, job.wide)
      if path then return use_path(trip, job, path) end
    end
    if job.wide ~= false then
      job.try = job.try - 1
      if request(trip, job) then return end
    end
  end
  job.try = job.try + 1
  -- When it is called, closest.lua finds out sooner than the other spots would if there is a way at all.
  local enough = trip.called and not job.close and job.try >= SIZES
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
  trip.waited, trip.still, trip.route, trip.job, trip.ends, trip.failed = 0, 0, nil, nil, {}, nil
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
    driven = occupied(vehicle), driver = vehicle.get_driver() and true or false, map = map.new(vehicle),
    shape = planner.shape(vehicle.prototype), physics = driver.physics(vehicle), replans = 0,
  }
  trip.target = trip.stops[1]
  storage.trips[unit] = trip
  driver.brake(vehicle)
  trip.state = "wait" -- it has to stand still before a route can start here
  record.start(trip)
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
    if job and not trip.vehicle.valid then
      -- Its surface can be gone too. The next tick ends this trip.
    elseif job and job.wide_request == event.id then
      -- It uses a narrow way already. This one is for when that doesn't work out.
      job.wide_request = nil
      if not event.try_again_later then job.wide = event.path and not near_enemies(trip, event.path) and event.path or false end
      return
    elseif job and job.state == "path" and (job.request == event.id or job.second == event.id) then
      local second = job.second == event.id
      local danger = event.path and near_enemies(trip, event.path)
      if danger then job.danger = true end
      if event.try_again_later then
        if second then job.second, job.asked = nil, game.tick
        else job.state, job.again = "again", game.tick + 30 end
      elseif event.path and not danger then
        -- The narrow one counts as the next try.
        local path, wide = event.path, nil
        if job.back == event.id then
          path = {}
          for i = #event.path, 1, -1 do path[#path + 1] = event.path[i] end
        end
        if job.patient and job.going then path = from_here(job, path) end
        if not path then
          -- It is too far from this way by now, so ask again from here.
          if not request(trip, job) then next_try(unit, trip, job) end
          return
        end
        if second then job.try, wide = job.try + 1, job.request end
        use_path(trip, job, path)
        job.raced, job.wide_request = second, wide
      elseif second then
        job.second, job.small = nil, nil -- the wide one can still find something
        job.no_small = job.try
      elseif job.second then
        -- There is no wide way, and it is looking for a narrow one already.
        job.try, job.request, job.second, job.small = job.try + 1, job.second, nil, nil
      else
        if job.no_small == job.try then job.try = job.try + 1 end
        next_try(unit, trip, job)
      end
      return
    end
  end
end

-- The job has the route for a piece now.
local function use_route(trip, job)
  local from = 0
  if trip.state == "drive" then
    from = job.join or #trip.route
    local result = driver.extend(trip, job.route, from)
    -- The vehicle was faster than expected, so leave more of the route as it is.
    if result == "late" then return start_smooth(trip, job) end
    if not result then return end
  else
    driver.prepare(trip, job.route)
    trip.state = "drive"
    sign(trip, false)
  end
  record.route(trip, from)
  if not job.going then
    job.going = true
    local place, goal = trip.place or trip.target, job.goal
    local close = job.close and (goal.x - place.x) ^ 2 + (goal.y - place.y) ^ 2 > (trip.near + SPOT_RANGE) ^ 2
    if close or job.close and trip.place then
      -- From now on this is where it goes, also when it has to plan again.
      trip.place = place
      trip.target, trip.near = { x = goal.x, y = goal.y }, 0
      trip.stops[1] = trip.target
    end
    if not trip.told then tell(trip, close and "driving-close" or "driving") end
    trip.told = true
  end
  if not job.path or job.at > #job.path then
    trip.job = nil
    trip.ends[#trip.ends + 1] = #trip.route
    show.route(trip)
  else
    -- Go on with the next piece. From here on, only this path fits.
    local last, rest = trip.route[#trip.route], {}
    job.from = { x = last.x, y = last.y, a = last.a }
    job.route, job.rough, job.short, job.steps = nil, nil, nil, planner.MAX_STEPS
    next_piece(job)
    show.route(trip)
    for i = job.at, #job.path do rest[#rest + 1] = job.path[i] end
    show.guide(trip, rest)
  end
end

-- One tick of planning. `share` is how many jobs are searching at the same time.
local function work(unit, trip, job, share)
  if job.state == "again" then
    if game.tick >= job.again then request(trip, job) end
  elseif job.state == "path" then
    if job.small and not job.second and game.tick - job.asked >= PATIENCE then
      job.second = ask(trip, job, job.small, true)
      job.back = job.second -- this path leads from the goal to the start
    end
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
      if not path then job.short = nil end
      follow(trip, job, path or short)
    end
  elseif job.state == "cut" then
    cut(trip, job, math.max(math.floor(CUT_PER_TICK / share), 5))
  elseif job.state == "search" then
    local result, route = planner.search(job.search, math.max(math.floor(SEARCH_PER_TICK / share), 5))
    if result == "found" then
      job.search, job.rough = nil, route
      start_smooth(trip, job)
    elseif result then
      if job.search.danger then job.danger = true end
      next_try(unit, trip, job)
    end
  elseif job.state == "smooth" then
    if not job.smoothed or job.smooth.version ~= smooth.VERSION then
      -- This is from a save with an older version.
      job.smooth, job.smoothed = smooth.new(trip.map, trip.shape, trip.physics, job.smooth.route, job.join and true), 0
    end
    local route = smooth.run(job.smooth, math.max(math.floor(SMOOTH_PER_TICK / share), 10))
    job.smoothed = job.smoothed + 1 / share
    -- It can drive the route as it is, so don't look for something better for too long.
    if not route and job.smoothed >= MAX_SMOOTH then route = job.smooth.route end
    if route then job.smooth, job.route, job.state = nil, route, "ready" end
  end
  if job.state == "ready" then use_route(trip, job) end
end

local function on_tick()
  record.work()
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
    elseif trip.driver and not vehicle.get_driver() then
      stop(unit) -- only a passenger is left
    else
      trip.driver = vehicle.get_driver() and true or false
      if trip.driven then hand_over(trip) end
      driver.undo_belts(trip)
      if trip.state == "drive" then
        local result, who = driver.drive(trip)
        if result == "arrived" then
          -- If there are more stops, it waits here until the way to the next one is planned.
          if #trip.ends == #trip.stops then stop(unit, trip.place and "arrived-close" or "arrived")
          elseif trip.failed then stop(unit, trip.failed) end
        elseif result == "blocked" then
          record.log(trip, "blocked", who and who.valid and who.name or trip.why)
          if who and who.valid then
            local extra = trip.map.extra
            extra[#extra + 1] = map.to_box(who.bounding_box)
            extra[#extra].who = who
          end
          plan(unit, trip)
        elseif result then stop(unit, result) end
        -- It has passed a stop, and is on the way to the next one.
        while trip.ends[1] and trip.at >= trip.ends[1] and trip.ends[1] < #trip.route do
          table.remove(trip.ends, 1)
          table.remove(trip.stops, 1)
          trip.target, trip.replans, trip.nearest = trip.stops[1], 0, nil
          show.again(trip)
        end
      else
        driver.brake(vehicle)
        if trip.state == "wait" and vehicle.speed == 0 then plan(unit, trip) end
      end
      -- The trip can be over by now.
      if storage.trips[unit] == trip then
        record.tick(trip)
        if trip.job then work(unit, trip, trip.job, share)
        elseif trip.state == "drive" and #trip.ends < #trip.stops and not trip.failed then plan_ahead(unit, trip) end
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
  -- Calling again while it is on its way calls it off, also from inside another vehicle.
  for unit, trip in pairs(storage.trips) do
    if trip.called and trip.player == player.index then return stop(unit, "cancelled") end
  end
  if player.physical_vehicle then return end
  local vehicle = find_vehicle(player)
  if not vehicle then return say(player, "none") end
  if not has_fuel(vehicle) then return say(player, "no-fuel", vehicle) end
  local trip = otto.start(vehicle, player.physical_position, planner.shape(vehicle.prototype).around + 2.5, player)
  trip.called = true
  light(trip, true)
  tell(trip, "planning-call")
end

-- Goes to another place instead, and drives on while it plans the way. Returns false if it has to start a new
-- trip for that, because it stands still, or because there is no good place to stop ahead.
function otto.redirect(trip, position)
  if trip.state ~= "drive" or trip.vehicle.speed == 0 then return false end
  local last = #trip.route
  local from = driver.shorten(trip, position)
  if not from then return false end
  record.log(trip, "new", { position.x, position.y })
  trip.stops, trip.ends = { { x = position.x, y = position.y } }, {}
  trip.target, trip.near, trip.replans = trip.stops[1], 0, 0
  trip.job, trip.place, trip.nearest, trip.failed, trip.told = nil, nil, nil, nil, nil
  if from < last then record.route(trip, from) end
  show.route(trip)
  return true
end

function otto.drive_to(player, position)
  local vehicle = driven_by(player)
  if not vehicle then return say(player, "not-driving") end
  if player.surface ~= vehicle.surface then return say(player, "other-surface") end
  if not has_fuel(vehicle) then return say(player, "no-fuel", vehicle) end
  local trip = storage.trips[vehicle.unit_number]
  if not (trip and otto.redirect(trip, position)) then trip = otto.start(vehicle, position, 0, player) end
  tell(trip, "planning")
end

-- Adds a stop to the end of a trip. The way there is planned while the vehicle drives.
function otto.add_stop(trip, position)
  if trip.failed then
    -- It can't get to the stop it has now, so it goes to this one instead.
    trip.failed, trip.stops[#trip.stops] = nil, nil
    if #trip.stops == 0 then trip.target, trip.replans, trip.nearest = { x = position.x, y = position.y }, 0, nil end
  end
  record.log(trip, "stop", { position.x, position.y })
  trip.stops[#trip.stops + 1] = { x = position.x, y = position.y }
  show.again(trip)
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
  for _, trip in pairs(storage.trips) do show.again(trip) end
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

-- Starts to save the last trip of the player to a file.
function otto.export(player)
  if not record.export(player.index) then player.print({ "otto.no-trip" }) end
end
script.on_event(defines.events.on_player_removed, function(event)
  local index = event.player_index
  -- Nobody waits for a vehicle that they called any more, and others can call the one they drove last.
  for unit, trip in pairs(all_trips()) do
    if trip.called and trip.player == index then stop(unit) end
  end
  storage.last[index] = nil
  record.forget(index)
end)
commands.add_command("otto-export", { "otto.export-help" }, function(event)
  if event.player_index then otto.export(game.get_player(event.player_index)) end
end)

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
