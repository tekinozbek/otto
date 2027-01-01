-- Drives a vehicle along a planned route, as fast as the vehicle and its fuel allow. Cars in Factorio
-- always move where they point, so what matters is to brake early enough and to slow down for bends.
-- Before each tick of driving, this checks that the vehicle can still stop before the next thing in its way.
local map = require("map")
local planner = require("planner")
local smooth = require("smooth")
local driver = {}

local ACC, DIR = defines.riding.acceleration, defines.riding.direction
local TAU = 2 * math.pi
local sin, cos, abs, min, max, sqrt, pi = math.sin, math.cos, math.abs, math.min, math.max, math.sqrt, math.pi

local LOOK_AHEAD = 6 -- tiles to check past the stopping distance
local MAX_AGE = 4 -- ticks before the ground ahead is read again. With more, it can brake too late for a new wall
local SPREAD = 6 -- each point ahead is checked once in this many ticks
-- Speed a locomotive on its own gains each tick (tiles per tick), more than it can with nuclear fuel.
local TRAIN_ACCELERATION = 0.015
local FARTHER = 20 -- tiles that it drives on to find a better place to stop, when it gets a new destination
-- If the new destination is ahead, it also drives on for about this many ticks, to have time to plan before it has to
-- brake. That is at most this part of the distance that it gets closer to it.
local PLAN_TICKS, PLAN_PART = 30, 0.3
local PERSON_SIZE, TOUCHING = 0.25, 0.08
local PATIENCE = 300 -- ticks to wait for something that moves before looking for a way around it
local TRAIN_PATIENCE = 3600
local CAR_SPEED = 1.5 -- tiles per tick that another car can go
local CARS_AGE = 10 -- ticks before it looks for far cars again. That takes a while
local SAME_WAY = 0.85 -- the cosine of the angle between two vehicles that go about the same way

local MOVERS = {
  "character", "unit", "car", "locomotive", "cargo-wagon", "fluid-wagon", "artillery-wagon",
}

-- What the fuel does to the power. The game applies the factor for the top speed twice.
local function fuel_factor(vehicle)
  local burner = vehicle.burner
  if not burner then return 1 end
  local fuel, quality
  local burning = burner.currently_burning
  if burning then
    fuel, quality = burning.name, burning.quality
  else
    local stack = burner.inventory and burner.inventory.get_contents()[1]
    if not stack then return 1 end
    fuel, quality = prototypes.item[stack.name], prototypes.quality[stack.quality]
  end
  local level = quality and quality.level or 0
  local faster = fuel.fuel_acceleration_multiplier + level * fuel.fuel_acceleration_multiplier_quality_bonus
  local top = fuel.fuel_top_speed_multiplier + level * fuel.fuel_top_speed_multiplier_quality_bonus
  return faster * top * top
end

-- Works out the power and the top speed again, because the fuel can change on the way.
function driver.update_power(physics, vehicle)
  physics.power = physics.engine * fuel_factor(vehicle)
  -- As fast as it can get on concrete. On other ground it just doesn't get that fast.
  physics.top = min(max(sqrt(physics.power / (2 * physics.friction * 0.75)), 0.15), 1.5)
end

function driver.physics(vehicle)
  local p = vehicle.prototype
  local mass = p.weight * 3600 / 2
  local physics = {
    -- Both change the square of the speed (tiles per tick) by a fixed amount each tick.
    brake = p.braking_force / mass,
    engine = p.get_max_energy_usage() * p.effectivity / mass,
    friction = p.friction_force, -- part of the speed that is lost each tick, on normal ground
    turn = p.rotation_speed * TAU, tank = p.tank_driving,
  }
  driver.update_power(physics, vehicle)
  return physics
end

-- How far the vehicle turns in one tick at this speed.
local function turn_rate(physics, v)
  if physics.tank then return physics.turn end
  return physics.turn * sqrt(abs(v))
end

-- Lists of speeds, and the distances and ticks it takes to stop from them. They only depend on the arguments, so
-- it is safe to keep them outside `storage`.
local stops = {}
local function stop_list(brake, friction)
  local by = stops[brake]
  if not by then by = {} stops[brake] = by end
  local list = by[friction]
  if not list then
    -- Concrete slows a vehicle down less than other ground.
    local keep = (1 - friction * 0.75) ^ 2
    list = { v = { 0 }, d = { 0 }, t = { 0 } }
    local u, d = 0, 0
    while u < 4 do
      u = u / keep + brake
      d = d + sqrt(u)
      list.t[#list.t + 1] = #list.v
      list.v[#list.v + 1], list.d[#list.d + 1] = sqrt(u), d
    end
    by[friction] = list
  end
  return list
end

-- Finds x in the sorted list `from`, and the value at the same place in `to`.
local function look_up(from, to, x)
  local low, high = 1, #from
  if x >= from[high] then return to[high] end
  while high - low > 1 do
    local mid = math.floor((low + high) / 2)
    if from[mid] <= x then low = mid else high = mid end
  end
  return to[low] + (to[high] - to[low]) * (x - from[low]) / (from[high] - from[low])
end

local function stopping_distance(physics, v)
  local list = stop_list(physics.brake, physics.friction)
  return look_up(list.v, list.d, abs(v))
end

-- The speed from which it can slow down to `v` within this distance, with some braking power to spare.
local function speed_before(physics, v, distance)
  local list = stop_list(physics.brake * 0.7, physics.friction)
  return look_up(list.d, list.v, look_up(list.v, list.d, v) + max(distance, 0))
end

-- How many route points between two rails are too few to stop there.
local function rail_gap(shape)
  return math.floor(shape.around * 4 + 3)
end

-- Rails that are too close together to stop between them count as one crossing. The one that the vehicle
-- is on doesn't get longer.
local function join_rails(trip)
  local route, last = trip.route, nil
  for i = (trip.crossing or 0) + 1, #route do
    if route[i].rail then
      if last and i - last <= rail_gap(trip.shape) then
        for k = last + 1, i - 1 do route[k].rail = true end
      end
      last = i
    end
  end
end

-- Someone has built rails across the route at the point `k`. Finds the whole crossing.
local function new_rails(trip, k)
  local m, shape, route = trip.map, trip.shape, trip.route
  local function is_rail(i)
    local p = route[i]
    return p and map.near_rail(m, p.x, p.y, shape.around + 0.4)
  end
  local from, to = k, k
  while from > trip.at and is_rail(from - 1) do from = from - 1 end
  while is_rail(to + 1) do to = to + 1 end
  for i = from, to do route[i].rail = true end
  -- If it stands on them, or if there is no room in front of them, it must not wait there.
  local at = route[trip.at]
  if trip.crossing and from <= trip.crossing + 2 or from == trip.at and map.near_rail(m, at.x, at.y, shape.around) then
    trip.crossing = max(trip.crossing or 0, to)
  end
  join_rails(trip)
end

-- Adds the speed limits, the rail crossings and the ends of each stretch to a route. The points before
-- `from` have been here before.
local function add_limits(trip, from)
  local m, shape, physics, route = trip.map, trip.shape, trip.physics, trip.route
  local n = #route
  for i = from, n do
    local p = route[i]
    p.space = planner.space(m, shape, p.x, p.y, p.a, planner.MARGIN)
    p.limit = smooth.limit(physics, p.turn, p.space, p.dir)
    p.gate = map.near_gate(m, p.x, p.y, shape.around + 0.3)
    p.rail = map.near_rail(m, p.x, p.y, shape.around + 0.4)
  end
  for i = n, trip.at, -1 do
    local p, q = route[i], route[i + 1]
    p.stop = i == n or q.dir ~= p.dir
    if p.stop then p.v = 0.04
    else p.v = min(p.limit, speed_before(physics, q.v, 0.5)) end
  end
  join_rails(trip)
end

-- Gets a new route ready to drive.
function driver.prepare(trip, route)
  local m, shape = trip.map, trip.shape
  trip.route, trip.at, trip.crossing, trip.wall, trip.no_park, trip.look = route, 1, nil, nil, nil, nil
  add_limits(trip, 1)
  trip.heading = trip.vehicle.orientation * TAU
  local first = route[1]
  if first.rail and map.near_rail(m, first.x, first.y, shape.around) then
    -- It stands on the rails now, so it should leave right away.
    trip.crossing = 1
    while route[trip.crossing + 1] and route[trip.crossing + 1].rail do trip.crossing = trip.crossing + 1 end
  end
end

-- The speed that the vehicle has at most after this many ticks.
function driver.speed_in(trip, ticks)
  local physics, speed = trip.physics, abs(trip.vehicle.speed)
  return max(speed, min(sqrt(speed * speed + physics.power * ticks), physics.top))
end

-- How many route points ahead of the vehicle have to stay as they are, so that it can always brake for
-- what comes after them. Without `speed`, this is for the speed that it has now.
function driver.fixed(trip, speed)
  local physics = trip.physics
  speed = speed or abs(trip.vehicle.speed)
  local list = stop_list(physics.brake * 0.7, physics.friction)
  return math.ceil((look_up(list.v, list.d, speed) + LOOK_AHEAD + speed * (MAX_AGE + SPREAD)) * 2) + 2
end

-- Adds another route to this one, also while the vehicle is driving. It starts exactly at the point `from`
-- of this route (or at its end), and replaces what comes after that, so the vehicle doesn't have to stop
-- there. Returns false if it has to wait: while the vehicle is crossing rails, the crossing must not get
-- longer. Returns "late" if the vehicle is too close to that point by now.
function driver.extend(trip, more, from)
  if trip.crossing then return false end
  local route = trip.route
  from = from or #route
  if from < #route then
    if from < trip.at + driver.fixed(trip) then return "late" end
    for i = #route, from + 1, -1 do route[i] = nil end
    if trip.wall and trip.wall > from then trip.wall = nil end
    trip.look = nil
  end
  trip.no_park = nil
  for i = 2, #more do route[#route + 1] = more[i] end
  add_limits(trip, from + 1)
  trip.still = 0
  return true
end

-- `to` is a new place to go to. Ends the route at a place ahead where the vehicle can stop, so that the way there can
-- start from it. That is about as far as it would get if it just braked, or a bit further if `to` is ahead too. If the
-- way is planned before it gets there, it drives on without stopping. It doesn't like to stop on belts, but that is
-- better than to drive far the wrong way. Returns where the route ends now, or nil if there is no place close enough.
function driver.shorten(trip, to)
  local m, shape, physics, route = trip.map, trip.shape, trip.physics, trip.route
  local speed = abs(trip.vehicle.speed)
  local stop = stopping_distance(physics, speed) + 0.5
  local i = min(trip.at + math.ceil(stop * 2), #route)
  local p, before = route[i], route[max(i - 4, 1)]
  local dx, dy = p.x - before.x, p.y - before.y
  local ahead = ((to.x - p.x) * dx + (to.y - p.y) * dy) / max(sqrt(dx * dx + dy * dy), 0.01)
  stop = stop + max(min(speed * PLAN_TICKS, ahead * PLAN_PART), 0)
  local first = trip.at + math.ceil(stop * 2)
  first = max(first, (trip.crossing or 0) + 1)
  if first >= #route then return #route end
  local best
  for i = first, min(first + FARTHER * 2, #route) do
    local p = route[i]
    if i == #route or planner.can_park(m, shape, p.x, p.y) then best = i break end
    if not best and not p.rail and not p.gate then best = i end
  end
  if not best or best == #route then return best end
  for k = #route, best + 1, -1 do route[k] = nil end
  -- It may be braking for a wall. Finding that again would take some ticks.
  if trip.wall and trip.wall > best then trip.wall = nil end
  trip.look, trip.no_park = nil, nil
  add_limits(trip, best)
  return best
end

local STATE = defines.train_state
local ELEVATED = {
  ["elevated-straight-rail"] = true, ["elevated-curved-rail-a"] = true, ["elevated-curved-rail-b"] = true,
  ["elevated-half-diagonal-rail"] = true,
}
-- Trains that stand still and won't start on their own.
local function parked(train)
  local state = train.state
  if state == STATE.manual_control then return #train.passengers == 0 end
  return state == STATE.no_path or state == STATE.no_schedule
end

local RAIL_DIR, TURN = defines.rail_direction, defines.rail_connection_direction
local MAX_RAILS = 1000

-- For a train that has no path, or not a long enough one: follows the rails from both of its ends, and
-- every way it could turn. True if it could get within `size` of x, y before it has moved `reach` tiles.
local function rails_reach(train, x, y, size, reach)
  local open, best = {}, {}
  for _, rail_end in pairs({ train.front_end, train.back_end }) do
    open[#open + 1] = { rail_end.rail, rail_end.direction, 0 }
  end
  local i = 1
  while open[i] do
    if i > MAX_RAILS then return true end -- too many to look at, so be careful
    local rail, direction, moved = open[i][1], open[i][2], open[i][3]
    i = i + 1
    local p = rail.position
    if (p.x - x) ^ 2 + (p.y - y) ^ 2 < size * size and not ELEVATED[rail.type] then return true end
    for _, turn in pairs({ TURN.straight, TURN.left, TURN.right }) do
      local next, back = rail.get_connected_rail({ rail_direction = direction, rail_connection_direction = turn })
      if next then
        local q = next.position
        local far = moved + sqrt((q.x - p.x) ^ 2 + (q.y - p.y) ^ 2)
        local key = next.unit_number * 2 + (back == RAIL_DIR.front and 1 or 0)
        if far <= reach and not (best[key] and best[key] <= far) then
          best[key] = far
          open[#open + 1] = { next, back == RAIL_DIR.front and RAIL_DIR.back or RAIL_DIR.front, far }
        end
      end
    end
  end
  return false
end

-- True if this train could get within `size` of the crossing at x, y before it has moved `reach` tiles.
local function can_reach(train, x, y, size, reach)
  local near = false
  for _, carriage in pairs(train.carriages) do
    local p = carriage.position
    local d = (p.x - x) ^ 2 + (p.y - y) ^ 2
    if d < size * size and carriage.draw_data.height < 1 then return true end
    if d < (size + reach) ^ 2 then near = true end
  end
  if not near then return false end
  -- It is close enough, but maybe it goes somewhere else. After its next stop, that is not known.
  local path = train.path
  if not path or train.manual_mode or path.total_distance - path.travelled_distance < reach then
    return rails_reach(train, x, y, size, reach)
  end
  local rails, last, moved = path.rails, nil, 0
  for i = path.current, path.size do
    local rail = rails[i]
    if not (rail and rail.valid) then return true end
    local p = rail.position
    if (p.x - x) ^ 2 + (p.y - y) ^ 2 < size * size and not ELEVATED[rail.type] then return true end
    if last then moved = moved + sqrt((p.x - last.x) ^ 2 + (p.y - last.y) ^ 2) end
    if moved > reach then return false end
    last = p
  end
  return true
end

-- True if no train can get to the crossing before the vehicle has left it.
local function crossing_clear(trip, from, to, v)
  local route, physics = trip.route, trip.physics
  local ticks, k, d = 0, trip.at, 0
  local goal = min(to + 2, #route)
  while k < goal and ticks < 2000 do
    v = min(sqrt(v * v + physics.power * 0.6), max(route[k].v, 0.035))
    d = d + v
    while d >= 0.5 and k < goal do d, k = d - 0.5, k + 1 end
    ticks = ticks + 1
  end
  ticks = ticks * 1.2 + 20
  local a, b = route[from], route[to]
  local x, y = (a.x + b.x) / 2, (a.y + b.y) / 2
  local size = sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2) / 2 + trip.shape.around + 5
  for _, train in pairs(game.train_manager.get_trains({ surface = trip.map.surface })) do
    local speed = abs(train.speed)
    if speed > 0 or not parked(train) then
      local engines = train.locomotives
      local pull = max(#engines.front_movers, #engines.back_movers) / #train.carriages
      local reach = speed * ticks + TRAIN_ACCELERATION * pull * ticks * ticks / 2
      if can_reach(train, x, y, size, reach) then
        return false
      end
    end
  end
  return true
end

-- How much room there is between the vehicle at this place and a person.
local function room(shape, x, y, a, person)
  return map.distance({ x, y, shape.w, shape.l, cos(a), sin(a) }, person.x, person.y) - PERSON_SIZE
end

-- Something that moves and is in the way: its route index and the entity.
local function find_mover(trip, from, to)
  local route, shape, vehicle = trip.route, trip.shape, trip.vehicle
  local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
  for i = from, to do
    local p = route[i]
    x1, y1, x2, y2 = min(x1, p.x), min(y1, p.y), max(x2, p.x), max(y2, p.y)
  end
  local pad = shape.around + 16
  local found, who
  local speed = max(abs(vehicle.speed), 0.1)
  local at = vehicle.position
  local first = route[from]
  local hx, hy = sin(first.a) * first.dir, -cos(first.a) * first.dir
  -- With the layers, this skips trains on elevated rails.
  local list = vehicle.surface.find_entities_filtered({
    area = { { x1 - pad, y1 - pad }, { x2 + pad, y2 + pad } }, type = MOVERS, collision_mask = trip.map.layers,
  })
  -- Cars can come from farther away before it has stopped.
  local brakes = stop_list(trip.physics.brake, trip.physics.friction)
  local soon = min(look_up(brakes.v, brakes.t, speed) + 20, 90)
  local stop, far = look_up(brakes.v, brakes.d, speed), pad + soon * CAR_SPEED
  local cars = trip.cars
  if not cars or game.tick - cars.tick >= CARS_AGE then
    cars = { tick = game.tick, list = vehicle.surface.find_entities_filtered({
      area = { { x1 - far, y1 - far }, { x2 + far, y2 + far } }, type = "car",
    }) }
    trip.cars = cars
  end
  for _, e in pairs(cars.list) do
    if e.valid and e.speed ~= 0 then
      local p = e.position
      if p.x < x1 - pad or p.x > x2 + pad or p.y < y1 - pad or p.y > y2 + pad then list[#list + 1] = e end
    end
  end
  for _, e in pairs(list) do
    if e ~= vehicle and not (e.type == "unit" and vehicle.force.is_enemy(e.force)) then
      local box = map.to_box(e.bounding_box)
      local gap = shape.w + 0.3
      local walk_x, walk_y -- where a car goes, in tiles per tick
      local person, now
      if e.type == "character" then
        -- Someone right next to the vehicle is only in the way if it would get closer.
        person = e.position
        now = room(shape, at.x, at.y, trip.heading, person)
        -- Someone who touches the vehicle would get hurt, whatever it does.
        if now < TOUCHING then return from, e end
        now = min(now - 0.005, 0.3)
      elseif e.type == "car" and e.speed ~= 0 then
        -- It may keep going straight on. The ones that Otto drives along a route are checked in find_traffic.
        local other = storage.trips[e.unit_number]
        if not (other and other.state == "drive") then
          local angle = e.orientation * TAU
          walk_x, walk_y = sin(angle) * e.speed, -cos(angle) * e.speed
          gap = gap + 1
          -- One that drives behind it has to look out itself. If this one brakes, they only meet sooner.
          if (box[1] - at.x) * hx + (box[2] - at.y) * hy < 0 and walk_x * hx + walk_y * hy > abs(e.speed) * SAME_WAY then
            walk_x, walk_y = nil, nil
          end
        end
      elseif e.train and e.train.speed ~= 0 then
        gap = gap + 3
      end
      local cx, cy = box[1], box[2]
      for i = from, min(to, (found or to + 1) - 1) do
        local p = route[i]
        local hit
        if person then
          -- The first point can be a bit behind the vehicle.
          hit = i > from and room(shape, p.x, p.y, p.a, person) < now
        else
          local dx, dy = sin(p.a) * shape.offset, -cos(p.a) * shape.offset
          hit = min(map.distance(box, p.x + dx, p.y + dy), map.distance(box, p.x - dx, p.y - dy)) < gap
        end
        if walk_x and not hit then
          -- Where this car can be until the vehicle gets there. If it can't stop in front of that place any
          -- more, it is better to go on if there is just enough time to get past.
          local way = (i - from) * 0.5
          local ticks = min(way / speed + (way < stop and 10 or 20), 90)
          local wx, wy = walk_x * ticks, walk_y * ticks
          local t = max(min(((p.x - cx) * wx + (p.y - cy) * wy) / (wx * wx + wy * wy), 1), 0)
          local r = shape.around + 1.8
          hit = (cx + wx * t - p.x) ^ 2 + (cy + wy * t - p.y) ^ 2 < r * r
        end
        if hit then
          found, who = i, e
          break
        end
      end
    end
  end
  return found, who
end

-- Even a slow car hurts, and people can turn or start to run at any time. So this looks at how soon
-- each person could get in front of the vehicle. If it is faster than this speed (tiles per tick), it
-- could be unable to stop in time.
local function safe_speed(trip, from)
  local route, shape, physics, vehicle = trip.route, trip.shape, trip.physics, trip.vehicle
  local list = stop_list(physics.brake * 0.85, physics.friction)
  -- Right next to people who don't come closer, it is slow enough to stop in one tick.
  local slow = sqrt(physics.brake)
  local v = abs(vehicle.speed) + 0.02
  local ticks, stop = look_up(list.v, list.t, v), look_up(list.v, list.d, v)
  local to = min(from + math.ceil(stop * 2) + 2, #route)
  local x1, y1, x2, y2 = math.huge, math.huge, -math.huge, -math.huge
  for i = from, to do
    local p = route[i]
    x1, y1, x2, y2 = min(x1, p.x), min(y1, p.y), max(x2, p.x), max(y2, p.y)
  end
  local pad = min(ticks * 0.25, 40) + 4
  local safe = physics.top
  for _, e in pairs(vehicle.surface.find_entities_filtered({
    area = { { x1 - pad, y1 - pad }, { x2 + pad, y2 + pad } }, type = "character",
  })) do
    if e ~= vehicle.get_driver() and e ~= vehicle.get_passenger() then
      local at = e.position
      local pace = max(e.character_running_speed, 0.15)
      local walking = e.walking_state
      local angle = walking.direction / 16 * TAU
      local wx, wy = sin(angle), -cos(angle)
      for i = from, to do
        local p = route[i]
        local dx, dy = sin(p.a) * shape.offset, -cos(p.a) * shape.offset
        local rx, ry = p.x - at.x, p.y - at.y
        local d = sqrt(min(rx * rx + ry * ry, (rx + dx) ^ 2 + (ry + dy) ^ 2, (rx - dx) ^ 2 + (ry - dy) ^ 2))
        -- How long this person needs to get there. It may look only every other tick.
        local time = max(d - shape.r - 0.4, 0) / pace - 2
        local s = (i - from) * 0.5
        -- And how long the vehicle needs, if it brakes from now on.
        if time < ticks and s <= stop + 0.5 and time < ticks - look_up(list.d, list.t, max(stop - s, 0)) + 2 then
          -- The speed from which it stops in that time, or before this place.
          local limit = max(look_up(list.t, list.v, max(time, 0)), look_up(list.d, list.v, max(s - 1, 0)))
          local closer = walking.walking and wx * rx + wy * ry > 0
          if limit < slow and not closer then limit = slow end
          if limit < safe then safe = limit end
        end
      end
    end
  end
  return safe
end

-- The first route index that gets in the way of another trip, and its vehicle. Every trip keeps out
-- of the stretch that another vehicle needs to stop. Of two trips, the older vehicle goes first. But if
-- they go the same way, the one behind keeps away from the one in front.
local function find_traffic(trip, from, to)
  local route, shape, vehicle = trip.route, trip.shape, trip.vehicle
  local found, who
  local first = route[from]
  local hx, hy = sin(first.a) * first.dir, -cos(first.a) * first.dir
  for unit, other in pairs(storage.trips) do
    local car = other.vehicle
    if other ~= trip and other.state == "drive" and car.valid and car.surface == vehicle.surface then
      local a, b = car.position, vehicle.position
      local ahead = stopping_distance(other.physics, car.speed) + 1
      if unit < vehicle.unit_number then ahead = ahead + 5 end
      -- Both need room to stop, so two fast ones have to see each other from far away.
      local far = (to - from) * 0.5 + ahead + shape.around + other.shape.around + 2
      if abs(a.x - b.x) < far and abs(a.y - b.y) < far then
        local r2 = (shape.around + other.shape.around + 0.3) ^ 2
        local last = min(other.at + math.ceil(ahead * 2), #other.route)
        local behind = (a.x - b.x) * hx + (a.y - b.y) * hy < 0
        if car.speed ~= 0 or unit < vehicle.unit_number then
          for i = from, min(to, (found or to + 1) - 1), 2 do
            local p = route[i]
            for k = other.at, last, 2 do
              local q = other.route[k]
              if (p.x - q.x) ^ 2 + (p.y - q.y) ^ 2 < r2
                and not (behind and cos(p.a - q.a) * p.dir * q.dir > SAME_WAY) then found, who = i, car break end
            end
            if who == car then break end
          end
        end
      end
    end
  end
  return found, who
end

local function set(vehicle, acceleration)
  vehicle.riding_state = { acceleration = acceleration, direction = DIR.straight }
end

-- Belts push a vehicle off its route, and also away from the place where it stands and plans. So this puts it
-- back to where it would be without them. It runs in each tick of a trip, before anything else.
function driver.undo_belts(trip)
  local vehicle, m, shape, was = trip.vehicle, trip.map, trip.shape, trip.was
  local pos = vehicle.position
  local x, y = pos.x, pos.y
  if was then
    -- What is left when its own speed is taken away is the push. Belts that go different ways can push it harder
    -- together than one alone. If it is more than that, something else has moved the vehicle.
    local a, v = vehicle.orientation * TAU, vehicle.speed
    local wx, wy = was.x + sin(a) * v, was.y - cos(a) * v
    local push = sqrt((x - wx) ^ 2 + (y - wy) ^ 2)
    -- The belts can be new, so what it knows about the ground must not be old.
    if push > 0.01 and push < map.belt_speed() * 2.5 and map.near_belt(m, x, y, shape.around, MAX_AGE) then
      -- Not into something that has just been built there.
      local space = planner.space(m, shape, wx, wy, a, 0.02, MAX_AGE)
      if (space >= 0.02 or space >= planner.space(m, shape, x, y, a, 0.02)) and vehicle.teleport({ wx, wy }) then x, y = wx, wy end
    end
  end
  trip.was = { x = x, y = y }
end

function driver.brake(vehicle)
  set(vehicle, vehicle.speed == 0 and ACC.nothing or ACC.braking)
end

-- One tick of driving. Returns "arrived", "blocked" (it stands still and needs a new route, with the
-- thing in the way if that moves), "train" (gave up waiting), "stuck", or nil to go on.
function driver.drive(trip)
  local vehicle, route, shape, physics, m = trip.vehicle, trip.route, trip.shape, trip.physics, trip.map
  local pos, v = vehicle.position, vehicle.speed
  -- The game turns a vehicle to the nearest of 8 directions when it is close to one. Setting the heading
  -- each tick avoids that, so the trip has to remember it.
  local x, y, a = pos.x, pos.y, trip.heading

  -- Where it is on the route.
  local at = trip.at
  local best, best_d = at, math.huge
  for i = at, min(at + 5, #route) do
    local p = route[i]
    local d = (p.x - x) ^ 2 + (p.y - y) ^ 2
    if d < best_d then best, best_d = i, d end
    if p.stop then break end
  end
  at = best
  trip.at = at
  local p = route[at]
  local dir = p.dir
  local fx, fy = sin(p.a), -cos(p.a)
  local ex, ey = x - p.x, y - p.y
  local ahead = (ex * fx + ey * fy) * dir -- how far past this point
  local side = -ex * fy + ey * fx -- how far to the right of the route

  -- The end of this stretch: stop there, then go on in the other direction.
  if p.stop and ahead > -0.12 then
    driver.brake(vehicle)
    if v ~= 0 then return end
    if at == #route then return "arrived" end
    trip.at = at + 1
    trip.still = 0
    return
  end

  -- The first place on the route where it has to wait or stop.
  local stop = stopping_distance(physics, v)
  local speed = abs(v)
  local tick = game.tick
  local reach = math.ceil((stop + LOOK_AHEAD + speed * (MAX_AGE + SPREAD)) * 2)
  local last = min(at + reach, #route)
  if trip.crossing and at > trip.crossing then trip.crossing = nil end
  if trip.crossing then last = max(last, min(trip.crossing + 1, #route)) end
  local crossing
  local i = at
  while i <= last do
    if route[i].rail and not crossing and not (trip.crossing and i <= trip.crossing) then
      crossing = i
      -- Look past the whole crossing, so it never has to stop on the rails.
      local to = i
      while route[to + 1] and route[to + 1].rail do to = to + 1 end
      -- There can be new rails right behind it.
      last = max(last, min(to + max(rail_gap(shape), 4), #route))
      trip.crossing_end = to
    end
    i = i + 1
  end
  local wall, why
  local function fits(q)
    local need = min(q.space - 0.05, 0.25)
    return planner.space(m, shape, q.x, q.y, q.a, need, MAX_AGE) >= need
  end
  -- Checking every point each tick would be slow, so each has its turn. The look-ahead allows for that.
  if trip.wall and (trip.wall < at or trip.wall > last or fits(route[trip.wall])) then trip.wall = nil end
  for k = at + (tick - at) % SPREAD, min(last, (trip.wall or last + 1) - 1), SPREAD do
    local q = route[k]
    q.gate = map.near_gate(m, q.x, q.y, shape.around + 0.3)
    if not fits(q) then trip.wall = k break end
    if not q.rail and map.near_rail(m, q.x, q.y, shape.around + 0.4) then new_rails(trip, k) end
    -- Someone has built rails, belts or a gate where the route ends. Stop in front of them, and look for
    -- another place.
    if k > #route - SPREAD then
      local i = #route
      while i > at and not planner.can_park(m, shape, route[i].x, route[i].y) do i = i - 1 end
      trip.no_park = i < #route and i + 1 or nil
    end
  end
  if trip.wall then wall, why = trip.wall, "solid" end
  if trip.no_park and not (wall and wall <= trip.no_park) then wall, why = trip.no_park, "solid" end
  -- A closed gate in the way: ask it to open, and wait for it.
  for k = at, min(last, wall or last) do
    local q = route[k]
    if q.gate then
      map.gates(m, q.x, q.y, shape.around + 0.3, function(gate)
        gate.request_to_open(vehicle.force, 60)
        if not gate.is_opened() and not (wall and wall <= k) then wall, why = k, "gate" end
      end)
    end
  end
  -- Looking for people and vehicles takes a while too, so far from people it does that every other tick.
  local look = trip.look
  if not look or tick - look.tick > 1 or speed < 0.05 or look.safe < 0.2 then
    local mover, who = find_mover(trip, at, last)
    local other, car = find_traffic(trip, at, last)
    if other and not (mover and mover <= other) then mover, who = other, car end
    look = { tick = tick, mover = mover, who = who, safe = safe_speed(trip, at) }
    trip.look = look
  end
  local mover, who = look.mover, look.who
  if mover and not (wall and wall <= mover) then wall, why = mover, "mover" else who = nil end
  if crossing then
    local distance = (crossing - at) * 0.5
    if wall and wall <= trip.crossing_end + 4 then
      -- Something is on the crossing or right behind it. Wait in front of the rails.
      if crossing < wall then wall = crossing end
    elseif distance <= stop + 2.5 then
      -- Asking about all trains is slow, so while it waits it asks only six times a second.
      if game.tick >= (trip.ask_trains or 0) and crossing_clear(trip, crossing, trip.crossing_end, speed) then
        if distance <= stop + 1.5 then trip.crossing = trip.crossing_end end
      else
        if game.tick >= (trip.ask_trains or 0) then trip.ask_trains = game.tick + 10 end
        wall, why = crossing, "train"
      end
    end
  end

  local safe = look.safe
  -- Someone walks towards it, so it waits until they have passed.
  local must_stop = safe < 0.015
  if wall then
    local free = (wall - at) * 0.5 - 1
    if free <= stop + 0.3 + speed * 2 then must_stop = true
    else safe = min(safe, speed_before(physics, 0, free - speed * 2)) end
  end
  local target = min(p.v, safe)
  trip.why = must_stop and (why or "person") or nil -- for the record of the trip
  -- Steer, also while it brakes: point along the route, and a bit towards it if it is off to the side.
  local w = turn_rate(physics, v)
  local q = route[p.stop and at or at + 1]
  local along_route = p.a + ahead * q.turn
  -- Positions are only exact to 1/256 of a tile, so a tiny error to the side means nothing.
  local error = side > 0 and max(side - 0.03, 0) or min(side + 0.03, 0)
  local wanted = along_route + speed / 2 * q.turn - dir * max(min(error * 0.35, 0.4), -0.4)
  local off = (wanted - a + pi) % TAU - pi
  if abs(off) < 0.001 then off = 0 end
  local heading_off = abs((along_route - a + pi) % TAU - pi)
  -- Too far off the route. Stop and plan again from here.
  if abs(side) > 0.6 or heading_off > 0.7
    or planner.space(m, shape, x, y, a, min(p.space - 0.3, 0.05)) < min(p.space - 0.3, 0.05) then
    driver.brake(vehicle)
    if v == 0 then return "blocked" end
    return
  end
  -- With the steering wheel it could only turn by a fixed amount each tick, and it would wobble. So
  -- this sets the heading itself, but never turns faster than the steering wheel can.
  if v ~= 0 or physics.tank then trip.heading = (a + max(min(off, w), -w)) % TAU end
  vehicle.orientation = trip.heading / TAU

  if must_stop then
    driver.brake(vehicle)
    if v ~= 0 then return end
    trip.waited, trip.waited_at = (trip.waited or 0) + 1, at
    trip.still = 0
    if why == "solid" then return "blocked" end
    -- When you call it, the one in the way is often you. Then it is close enough, but it doesn't park on belts.
    if why ~= "train" and trip.near > 0 and (x - trip.target.x) ^ 2 + (y - trip.target.y) ^ 2 < (trip.near + 4) ^ 2
      and trip.waited > 20 and planner.can_park(m, shape, x, y) then return "arrived" end
    if why == "train" then return trip.waited > TRAIN_PATIENCE and "train" or nil end
    -- Someone who just stands there won't move soon.
    local stands = who and who.valid and who.type == "character" and not who.walking_state.walking
    if trip.waited > (stands and 90 or PATIENCE) then return "blocked", who end
    return
  end

  if tick % 60 == 0 then driver.update_power(physics, vehicle) end
  speed = v * dir
  local acceleration = ACC.nothing
  if speed < target - 0.003 then acceleration = dir > 0 and ACC.accelerating or ACC.reversing
  elseif speed > target + 0.01 then
    -- When it is slow, one tick of braking can stop it. If nothing is in the way, and braking would take it
    -- further from the right speed than it is now, it rolls on. Or else it would stop and start all the time.
    local after = sqrt(max(speed * speed - physics.brake, 0))
    if speed > safe + 0.01 or speed - target > target - after then acceleration = ACC.braking end
  end
  set(vehicle, acceleration)

  -- No fuel, or it touches something. Pushing on would break that.
  if at ~= trip.waited_at then trip.waited, trip.waited_at = 0, at end
  trip.still = v == 0 and (trip.still or 0) + 1 or 0
  if trip.still > 4 then return "stuck" end
end

return driver
