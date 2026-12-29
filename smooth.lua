-- Makes a planned route straight and fast. The planner's route is safe, but it wiggles, because it is
-- made of short moves. This cuts it short again and again: it picks two places on the route and tries
-- to join them with a bend, a straight line and another bend. It keeps the new part if the vehicle
-- fits and gets there sooner. It starts with the whole route and goes on with shorter and shorter
-- parts, so the route always stays one that the vehicle can drive.
local map = require("map")
local planner = require("planner")
local smooth = {}

local STEP = 0.5 -- tiles between two points of a route
local ROUNDS = 2
local SHORTEST = 12 -- points in the shortest part to try
local RAIL_TIME, BELT_TIME = 4, 1 -- extra ticks for each point on rails and belts
local CROSSING = 60 -- extra ticks for a usual way across rails
local TAU = 2 * math.pi
local sin, cos, abs, sqrt, min, max, floor = math.sin, math.cos, math.abs, math.sqrt, math.min, math.max, math.floor

-- The highest safe speed for a bend (radians per tile), the free space around the vehicle and the direction.
function smooth.limit(physics, turn, space, dir)
  local v = physics.top
  if turn ~= 0 then
    local w = physics.turn / abs(turn)
    v = min(v, physics.tank and w * 0.7 or w * w * 0.6)
  end
  if space < 1.45 then v = min(v, 0.1 + max(space - 0.2, 0) * 0.7) end
  if dir < 0 then v = min(v, 0.12) end
  return max(v, 0.03)
end

-- The tightest bend (as a radius) that can be driven at this speed.
local function radius(physics, v)
  if physics.tank then return v / 0.7 / physics.turn end
  return sqrt(v / 0.6) / physics.turn
end

-- The highest speed that the vehicle can keep up on this ground.
function smooth.top_on(physics, friction)
  return min(max(sqrt(physics.power / (2 * physics.friction * friction)), 0.03), physics.top)
end

-- Ticks for one tile straight on at this position, with this much free space around the vehicle.
function smooth.pace(m, shape, physics, x, y, space)
  local t = 1 / min(smooth.limit(physics, 0, space, 1), smooth.top_on(physics, map.friction(m, x, y)))
  if map.near_rail(m, x, y, shape.around + 0.4) then t = t + RAIL_TIME / STEP end
  if map.near_belt(m, x, y, shape.r) then t = t + BELT_TIME / STEP end
  return t
end

-- Ticks for one point of a route. `p.extra` is the part of it for rails and belts.
local function time_at(s, p)
  p.ground = s.roads and smooth.top_on(s.physics, map.friction(s.map, p.x, p.y)) or s.physics.top
  local t = STEP / min(smooth.limit(s.physics, p.turn, p.space, p.dir), p.ground)
  p.extra = 0
  if map.near_rail(s.map, p.x, p.y, s.shape.around + 0.4) then p.extra = RAIL_TIME end
  if map.near_belt(s.map, p.x, p.y, s.shape.r) then p.extra = p.extra + BELT_TIME end
  return t + p.extra
end

-- With `roads`, it also counts how fast the ground is. Then it doesn't cut the way short where that would
-- take the vehicle off a road.
function smooth.new(m, shape, physics, route, roads)
  local s = { map = m, shape = shape, physics = physics, route = route, roads = roads, round = 1, at = 1, size = #route - 1 }
  s.radii = {}
  for _, v in ipairs({ physics.top, physics.top * 0.5, 0.12 }) do
    s.radii[#s.radii + 1] = max(radius(physics, v), 2.6)
  end
  for _, p in ipairs(route) do
    p.space = planner.space(m, shape, p.x, p.y, p.a, planner.MARGIN)
    p.time = time_at(s, p)
  end
  return s
end

-- The four ways to join two places with two bends (1 is right, -1 is left) and a straight line.
local function join(list, p, a1, q, a2, r, best)
  for s1 = -1, 1, 2 do
    local x1, y1 = p.x + s1 * r * cos(a1), p.y + s1 * r * sin(a1)
    for s2 = -1, 1, 2 do
      local dx, dy = q.x + s2 * r * cos(a2) - x1, q.y + s2 * r * sin(a2) - y1
      local d2 = dx * dx + dy * dy
      local h, l = math.atan2(dx, -dy), sqrt(d2)
      if s1 ~= s2 then
        if d2 < 4 * r * r then
          l = nil
        else
          h = h + s1 * math.asin(2 * r / l)
          l = sqrt(d2 - 4 * r * r)
        end
      end
      if l then
        local b1, b2 = (s1 * (h - a1)) % TAU, (s2 * (a2 - h)) % TAU
        if b1 > TAU - 0.0001 then b1 = 0 end
        if b2 > TAU - 0.0001 then b2 = 0 end
        local length = l + (b1 + b2) * r
        if b1 < 3.6 and b2 < 3.6 and length < best then
          list[#list + 1] = { x = p.x, y = p.y, a = a1, h = h, s1 = s1, s2 = s2, r = r, l = l, b1 = b1, b2 = b2, length = length }
        end
      end
    end
  end
end

-- The points along such a join, without the first and the last.
local function points_of(c)
  local n = max(floor(c.length / STEP), 1)
  local step = c.length / n
  local points = {}
  local first, second = c.b1 * c.r, c.b1 * c.r + c.l
  local r, a0, h = c.r, c.a, c.h
  -- Where the first bend and the straight line end.
  local x1 = c.x + c.s1 * r * (cos(a0) - cos(h))
  local y1 = c.y + c.s1 * r * (sin(a0) - sin(h))
  local x2, y2 = x1 + sin(h) * c.l, y1 - cos(h) * c.l
  local before = a0
  for i = 1, n - 1 do
    local d = i * step
    local p = { dir = 1 }
    if d < first then
      p.a = a0 + c.s1 * d / r
      p.x, p.y = c.x + c.s1 * r * (cos(a0) - cos(p.a)), c.y + c.s1 * r * (sin(a0) - sin(p.a))
    elseif d < second then
      p.a, p.x, p.y = h, x1 + sin(h) * (d - first), y1 - cos(h) * (d - first)
    else
      p.a = h + c.s2 * (d - second) / r
      p.x, p.y = x2 + c.s2 * r * (cos(h) - cos(p.a)), y2 + c.s2 * r * (sin(h) - sin(p.a))
    end
    -- Where a bend starts or ends between two points, this is less than in the rest of the bend.
    p.turn = ((p.a - before + math.pi) % TAU - math.pi) / step
    if abs(p.turn) < 0.0001 then p.turn = 0 end
    before = p.a
    points[i] = p
  end
  return points
end

-- Sets up the next part of the route to try. False if all are done.
local function next_part(s)
  while true do
    local route = s.route
    local n = #route
    if s.at >= n - 3 then
      s.at = 1
      s.size = floor(min(s.size, n - 1) / 2)
      if s.size < SHORTEST then
        s.round = s.round + 1
        s.size = n - 1
        if s.round > ROUNDS then return false end
      end
    end
    local i = s.at
    local j = min(i + s.size, n)
    s.at = i + max(floor(s.size / 2), 3)
    -- The new part is driven forwards, so what it joins must be too. At the start it stands still.
    local p, q = route[i], route[j]
    if (p.dir > 0 or i == 1) and q.dir > 0 and j - i > 3 then
      -- It assumes that the ground on the new part is about as fast as on this one.
      local time, extra, top = 0, 0, 0
      for k = i + 1, j - 1 do
        time, extra, top = time + route[k].time, extra + route[k].extra, top + route[k].ground
      end
      top = top / (j - i - 1)
      local direct = sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2)
      -- A straight part that just crosses rails or belts can't get much better. It would take long to try.
      local plain = extra < max(CROSSING, time / 3) and time - extra or time
      if plain > (direct - STEP) / top * 1.01 + 0.5 then
        local list = {}
        for _, r in ipairs(s.radii) do
          join(list, p, p.a, q, q.a, r, time * top)
          if j == n then join(list, p, p.a, q, math.atan2(q.x - p.x, p.y - q.y), r, time * top) end
        end
        -- The bends are slower than the straight line.
        for _, c in ipairs(list) do
          local v = min(smooth.limit(s.physics, 1 / c.r, 9, 1), top)
          c.time = c.l / top + (c.b1 + c.b2) * c.r / v
        end
        table.sort(list, function(a, b)
          if a.time ~= b.time then return a.time < b.time end
          if a.r ~= b.r then return a.r < b.r end
          if a.s1 ~= b.s1 then return a.s1 < b.s1 end
          return a.s2 < b.s2
        end)
        s.i, s.j, s.time, s.list, s.next = i, j, time, list, 1
        return true
      end
    end
  end
end

local ORDER = { 0, 4, 2, 6, 1, 3, 5, 7 } -- looks at every eighth point first, to find obstacles sooner

-- Works for a while. Returns the route when it is done.
function smooth.run(s, budget)
  local m, shape = s.map, s.shape
  while budget > 0 do
    if not s.list then
      if not next_part(s) then return s.route end
      budget = budget - 5
    end
    if not s.points then
      local c = s.list[s.next]
      if not c or c.time >= s.time * 0.995 then
        s.list = nil
      else
        s.next = s.next + 1
        s.points, s.turn, s.k, s.sum, s.end_a = points_of(c), 1, 1, 0, c.h + c.s2 * c.b2
        s.end_turn = c.s2 * min(c.b2 / STEP, 1 / c.r)
      end
      budget = budget - 3
    else
      local points = s.points
      local p = points[s.k + ORDER[s.turn]]
      if p then
        local reads = m.reads
        p.space = planner.space(m, shape, p.x, p.y, p.a, planner.MARGIN)
        -- The way around enemies must stay around them.
        if p.space >= planner.MARGIN and map.dangerous(m, p.x, p.y) then p.space = -1 end
        if p.space >= planner.MARGIN then
          p.time = time_at(s, p)
          s.sum = s.sum + p.time
        end
        budget = budget - 1 - (m.reads - reads) * 20
        if p.space < planner.MARGIN or s.sum >= s.time * 0.995 then s.points = nil end
      end
      if s.points then
        s.k = s.k + 8
        if s.k > #points then
          -- Every eighth point is enough to see that the ground is too slow there.
          if s.turn < 8 and s.sum * 8 / s.turn > s.time * (1 + 0.2 / s.turn) then s.points = nil end
          s.k, s.turn = 1, s.turn + 1
          if s.turn > 8 then
            -- It fits, and it is faster.
            local route, new = s.route, {}
            for k = 1, s.i do new[k] = route[k] end
            for k = 1, #points do new[#new + 1] = points[k] end
            for k = s.j, #route do new[#new + 1] = route[k] end
            local last = new[s.i + #points + 1]
            last.a, last.turn = s.end_a, s.end_turn
            if s.i == 1 then new[1].dir, new[1].turn = 1, 0 end
            s.route, s.points, s.list = new, nil, nil
          end
        end
      end
    end
  end
end

return smooth
