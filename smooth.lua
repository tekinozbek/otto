-- Makes a planned route straight and fast. The planner's route is safe, but it wiggles, because it is
-- made of short moves. This changes it again and again: it picks two places on the route and tries
-- to join them with a bend, a straight line and another bend. Where the route is narrow, it also tries
-- to go through a place to the side, where there may be more space. It keeps the new part if the vehicle
-- fits and gets there sooner, even if that way is longer. It starts with the whole route and goes on
-- with shorter and shorter parts, so the route always stays one that the vehicle can drive. At the end it
-- tries more ways around the places that are still slow.
local map = require("map")
local planner = require("planner")
local smooth = {}

smooth.VERSION = 3 -- goes up when a save from before can't go on with its work here
local STEP = 0.5 -- tiles between two points of a route
local ROUNDS = 2
local SHORTEST = 12 -- points in the shortest part to try
local SLOW = 0.5 -- a place is slow if the vehicle could go more than twice as fast on this ground
local SLOW_TIME = 20 -- ticks that a slow place must cost to look at it again
local SLOW_GAP = 12 -- points between two slow places that count as one
-- Points before and after a slow place where the new part can start and end.
local BESIDE = { 2, 6, 10, 15, 21, 28, 36 }
local WORTH = 20 -- how much work a slow place is worth for each tick that it costs
local WAYS = 8 -- to set up this many ways takes as long as one step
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

-- Ticks for one point of a route. `p.extra` is the part of it for rails and belts, `p.ground` the highest
-- speed on this ground, and `p.top` the highest speed at this point.
local function time_at(s, p)
  p.ground = smooth.top_on(s.physics, map.friction(s.map, p.x, p.y))
  p.top = min(smooth.limit(s.physics, p.turn, p.space, p.dir), p.ground)
  local t = STEP / p.top
  p.extra = 0
  if map.near_rail(s.map, p.x, p.y, s.shape.around + 0.4) then p.extra = RAIL_TIME end
  if map.near_belt(s.map, p.x, p.y, s.shape.r) then p.extra = p.extra + BELT_TIME end
  return t + p.extra
end

-- With `moving`, the vehicle is already driving when it gets to the start of this route.
function smooth.new(m, shape, physics, route, moving)
  local s = { map = m, shape = shape, physics = physics, route = route, round = 1, at = 1, size = #route - 1,
    version = smooth.VERSION, moving = moving }
  local function radii(speeds)
    local list = {}
    for i, v in ipairs(speeds) do list[i] = max(radius(physics, v), 2.6) end
    return list
  end
  s.radii = radii({ physics.top, physics.top * 0.5, 0.12 })
  -- More of them, for the slow places.
  s.slow_radii = radii({ physics.top, physics.top * 0.5, physics.top * 0.3, physics.top * 0.2, 0.12 })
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

local BEFORE, AFTER = 80, 160 -- points around a part that its speed depends on
local TIMED = 40 -- timing this many points takes as long as one step

-- How long the route takes from a bit before the point i to a bit after the point j, with `points` between
-- them, or with the ones that are there now. A slow place costs much more than the time spent in it,
-- because it takes the vehicle long to get fast again.
local function drive_time(s, i, j, points)
  local route, physics = s.route, s.physics
  local list, n = {}, 0
  for k = max(i - BEFORE, 1), i do n = n + 1 list[n] = route[k] end
  if points then for k = 1, #points do n = n + 1 list[n] = points[k] end
  else for k = i + 1, j - 1 do n = n + 1 list[n] = route[k] end end
  for k = j, min(j + AFTER, #route) do n = n + 1 list[n] = route[k] end
  local v, dir = {}, list[n].dir
  local next = j + AFTER >= #route and 0.04 or list[n].top
  v[n] = next
  for k = n - 1, 1, -1 do
    local p = list[k]
    next = p.dir ~= dir and 0.04 or min(p.top, sqrt(next * next + physics.brake * 0.7 * STEP / max(next, 0.05)))
    v[k], dir = next, p.dir
  end
  local u = i <= BEFORE + 1 and not s.moving and 0.05 or v[1]
  local time, extra = 0, 0
  for k = 1, n do
    local p = list[k]
    -- On this ground, the power and the friction are equal at the speed p.ground.
    local gain = physics.power * STEP / u * (1 - (u / p.ground) ^ 2)
    u = max(min(sqrt(max(u * u + gain, 0)), v[k]), 0.03)
    time, extra = time + STEP / u, extra + p.extra
  end
  return time + extra
end

local ASIDE = { 0.7, 1.5, 2.5, 3.7, 5, 8, 12 } -- how far to the side of the route to look for more space
local LONGEST = 320 -- points in the longest part to do that for

-- The shortest way to join two places with this radius.
local function best_join(p, a1, q, a2, r)
  local list = {}
  join(list, p, a1, q, a2, r, math.huge)
  local best
  for _, c in ipairs(list) do if not best or c.length < best.length then best = c end end
  return best
end

-- Ways from p to q through a place to the side of the narrowest point between them.
local function add_aside(s, list, i, j, top)
  local route = s.route
  local p, q, slow = route[i], route[j], nil
  for k = i + 1, j - 1 do
    if route[k].space < 1.45 and (not slow or route[k].space < slow.space) then slow = route[k] end
  end
  if not slow then return end
  local a = math.atan2(q.x - p.x, p.y - q.y)
  for k = 1, s.first and 4 or 2 do
    local r = s.slow_radii[k]
    for _, d in ipairs(ASIDE) do
      for side = -1, 1, 2 do
        local m = { x = slow.x + cos(a) * d * side, y = slow.y + sin(a) * d * side }
        local c, c2 = best_join(p, p.a, m, a, r), best_join(m, a, q, q.a, r)
        if c and c2 then
          c.second, c.via = c2, m
          m.a, m.dir, m.turn = a, 1, c.s2 * min(c.b2 / STEP, 1 / r)
          local v = min(smooth.limit(s.physics, 1 / r, 9, 1), top)
          c.time = (c.l + c2.l) / top + (c.b1 + c.b2 + c2.b1 + c2.b2) * r / v
          list[#list + 1] = c
        end
      end
    end
  end
end

-- Sets up the part of the route from i to j. False if it can't get much better.
local function try_part(s, i, j)
  local route = s.route
  local n = #route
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
      for _, r in ipairs(s.first and s.slow_radii or s.radii) do
        join(list, p, p.a, q, q.a, r, time * top)
        if j == n then join(list, p, p.a, q, math.atan2(q.x - p.x, p.y - q.y), r, time * top) end
      end
      -- The bends are slower than the straight line.
      for _, c in ipairs(list) do
        local v = min(smooth.limit(s.physics, 1 / c.r, 9, 1), top)
        c.time = c.l / top + (c.b1 + c.b2) * c.r / v
      end
      if j - i <= LONGEST then add_aside(s, list, i, j, top) end
      table.sort(list, function(a, b)
        if a.time ~= b.time then return a.time < b.time end
        if a.r ~= b.r then return a.r < b.r end
        if a.s1 ~= b.s1 then return a.s1 < b.s1 end
        if a.length ~= b.length then return a.length < b.length end
        return a.s2 < b.s2
      end)
      s.before = drive_time(s, i, j)
      s.cost = (j - i + BEFORE + AFTER) / TIMED
      s.setup = #list / WAYS
      -- No new part can take less than this around it, so it is too slow if it takes longer than the rest.
      local around = 0
      for k = max(i - BEFORE, 1), i do around = around + route[k].time end
      for k = j, min(j + AFTER, n) do around = around + route[k].time end
      s.i, s.j, s.time, s.list, s.next = i, j, max(s.before - around, time), list, 1
      return true
    end
  end
  return false
end

-- The next slow place at `from` or after it: its first and last point. Nil if there are no more.
local function slow_place(route, from)
  local first, last, lost = nil, nil, 0
  for k = from, #route + 1 do
    local p = route[k]
    if last and (not p or k - last > SLOW_GAP) then
      if lost > SLOW_TIME then return first, last, lost end
      first, last, lost = nil, nil, 0
    end
    if p and p.dir > 0 and p.top < p.ground * SLOW then
      first, last, lost = first or k, k, lost + STEP / p.top - STEP / p.ground
    end
  end
end

-- The rounds only try parts that start and end at certain points, so they can miss the only way past a slow
-- place that is fast. This tries more parts around each of these places, but not for longer than the time it
-- could save is worth. False if all are done.
local function next_slow(s)
  while true do
    if not s.first then
      local lost
      s.first, s.last, lost = slow_place(s.route, s.at)
      if not s.first then return false end
      s.pair, s.work = 0, lost * WORTH
    end
    local n = #s.route
    while s.pair < #BESIDE * #BESIDE and s.work > 0 do
      local b, a = floor(s.pair / #BESIDE) + 1, s.pair % #BESIDE + 1
      s.pair = s.pair + 1
      -- Close to an end of the route, several of these would be the same part.
      if (b == 1 or s.first - BESIDE[b - 1] > 1) and (a == 1 or s.last + BESIDE[a - 1] < n)
        and try_part(s, max(s.first - BESIDE[b], 1), min(s.last + BESIDE[a], n)) then return true end
    end
    s.at, s.first = s.last + 1, nil
  end
end

-- Sets up the next part of the route to try. False if all are done.
local function next_part(s)
  while s.round <= ROUNDS do
    local n = #s.route
    if s.at >= n - 3 then
      s.at = 1
      s.size = floor(min(s.size, n - 1) / 2)
      if s.size < SHORTEST then
        s.round = s.round + 1
        s.size = n - 1
      end
    end
    if s.round <= ROUNDS then
      local i = s.at
      s.at = i + max(floor(s.size / 2), 3)
      if try_part(s, i, min(i + s.size, n)) then return true end
    end
  end
  return next_slow(s)
end

local ORDER = { 0, 4, 2, 6, 1, 3, 5, 7 } -- looks at every eighth point first, to find obstacles sooner

-- Works for a while. Returns the route when it is done.
function smooth.run(s, budget)
  local m, shape = s.map, s.shape
  while budget > 0 do
    local start = budget
    if not s.list then
      if not next_part(s) then return s.route end
      budget = budget - 5 - s.cost - s.setup
    end
    if not s.points then
      local c = s.list[s.next]
      if not c or c.time >= s.time * 0.995 then
        s.list = nil
      else
        s.next = s.next + 1
        s.points, s.turn, s.k, s.sum = points_of(c), 1, 1, 0
        if c.second then
          s.points[#s.points + 1] = c.via
          c = c.second
          for _, p in ipairs(points_of(c)) do s.points[#s.points + 1] = p end
        end
        s.end_a = c.h + c.s2 * c.b2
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
          if s.turn > 8 and drive_time(s, s.i, s.j, points) >= s.before * 0.998 then
            s.points, budget = nil, budget - s.cost
          elseif s.turn > 8 then
            -- It fits, and it is faster.
            local route, new = s.route, {}
            for k = 1, s.i do new[k] = route[k] end
            for k = 1, #points do new[#new + 1] = points[k] end
            for k = s.j, #route do new[#new + 1] = route[k] end
            local last = new[s.i + #points + 1]
            last.a, last.turn = s.end_a, s.end_turn
            last.time = time_at(s, last)
            if s.i == 1 then
              new[1].dir, new[1].turn = 1, 0
              new[1].time = time_at(s, new[1])
            end
            s.route, s.points, s.list = new, nil, nil
            -- The slow place is another one now, or gone.
            if s.first then s.at, s.first = s.i, nil end
          end
        end
      end
    end
    if s.first then
      s.work = s.work - start + budget
      -- Not worth more work. The next slow place is next.
      if s.work <= 0 then s.list, s.points = nil, nil end
    end
  end
end

return smooth
