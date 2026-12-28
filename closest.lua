-- For when the vehicle can't get to the player who called it: finds the best place to meet. From the
-- vehicle, this looks at the ground tile by tile, and works out how long it takes to drive to each one.
-- Being close counts most, but a place that is a bit farther away wins if the vehicle gets there much
-- sooner.
-- It runs a little each tick.
local map = require("map")
local planner = require("planner")
local smooth = require("smooth")
local closest = {}

-- How many ticks of driving it is worth to get one tile closer: twice the time a player needs to walk it.
local CLOSER = 2 / 0.15
local DETOUR = 2 -- the way there takes about this many times as long as a straight road
-- It takes the best place so far after this many tiles, or if it finds nothing better for a while.
local MAX_TILES, MORE, MORE_PART = 40000, 8000, 0.5
local READ_COST = 20 -- reading a new block of the map takes as long as this many tiles
local GOOD = 60 -- ticks that a place may be worse than the best one, and still be tried after it
local WORTH, PART = 4, 0.1 -- it has to get this many tiles closer, and this part of the distance
local SPOTS, APART = 3, 6
-- Clearances are exact at this place in a tile.
local MIDDLE = 0.625
local floor, sqrt = math.floor, math.sqrt

local AROUND = {}
for dx = -1, 1 do
  for dy = -1, 1 do
    if dx ~= 0 or dy ~= 0 then AROUND[#AROUND + 1] = { dx, dy, sqrt(dx * dx + dy * dy) } end
  end
end

local function key_of(cx, cy)
  return (cx + 1048576) * 2097152 + cy + 1048576
end

function closest.new(m, shape, physics, start, target)
  local cx, cy = floor(start.x), floor(start.y)
  local key = key_of(cx, cy)
  local away = sqrt((start.x - target.x) ^ 2 + (start.y - target.y) ^ 2)
  return {
    map = m, shape = shape, physics = physics, target = { x = target.x, y = target.y },
    -- By tile: ticks to get there, the tile before it, and true when that is final.
    time = { [key] = 0 }, from = {}, done = {}, heap = { { 0, { cx, cy } } },
    count = 0, list = {}, best = math.huge, enough = MAX_TILES,
    limit = away - math.max(WORTH, away * PART),
  }
end

-- The way to a tile, in the same form as the paths from the game's pathfinder.
local function path_to(s, place)
  local back, tile = {}, { place.cx, place.cy }
  while tile do
    back[#back + 1] = { position = { x = tile[1] + MIDDLE, y = tile[2] + MIDDLE } }
    tile = s.from[key_of(tile[1], tile[2])]
  end
  local path = {}
  for i = #back, 1, -1 do
    if i % 2 == 1 then path[#path + 1] = back[i] end
  end
  return path
end

-- The best places that are not right next to each other, the best one first.
local function finish(s)
  table.sort(s.list, function(p, q)
    if p.cost ~= q.cost then return p.cost < q.cost end
    if p.x ~= q.x then return p.x < q.x end
    return p.y < q.y
  end)
  local spots = {}
  for _, p in ipairs(s.list) do
    local apart = true
    for _, q in ipairs(spots) do
      if (p.x - q.x) ^ 2 + (p.y - q.y) ^ 2 < APART * APART then apart = false end
    end
    if apart then
      p.path = path_to(s, p)
      spots[#spots + 1] = p
      if #spots == SPOTS then break end
    end
  end
  return spots
end

-- Searches for a while. Returns the list of places when it is done. It is empty if no place is worth
-- driving to.
function closest.run(s, budget)
  local m, shape, target, time, done = s.map, s.shape, s.target, s.time, s.done
  local need, top = shape.r + planner.MARGIN, s.physics.top
  local reads = m.reads
  while budget > 0 do
    local first = s.heap[1]
    -- The rest would most likely take longer, even if there is a way to the player from there.
    if not first or first[1] > s.best + GOOD or s.count > s.enough then return finish(s) end
    local tile = planner.pop(s.heap)
    local cx, cy = tile[1], tile[2]
    local key = key_of(cx, cy)
    if not done[key] then
      done[key] = true
      s.count = s.count + 1
      local t = time[key]
      local x, y = cx + MIDDLE, cy + MIDDLE
      local d = sqrt((x - target.x) ^ 2 + (y - target.y) ^ 2)
      local cost = t + d * CLOSER
      if cost < s.best + GOOD and d < s.limit and planner.can_stop(m, shape, x, y) then
        s.list[#s.list + 1] = { x = x, y = y, cx = cx, cy = cy, cost = cost }
        if cost < s.best then
          s.best = cost
          s.enough = math.min(s.count * (1 + MORE_PART) + MORE, MAX_TILES)
        end
      end
      for _, a in ipairs(AROUND) do
        local nx, ny = cx + a[1], cy + a[2]
        local n = key_of(nx, ny)
        if not done[n] then
          local px, py = nx + MIDDLE, ny + MIDDLE
          local space = map.clearance(m, px, py)
          if space >= need and not map.dangerous(m, px, py) then
            local nt = t + a[3] * smooth.pace(m, shape, s.physics, px, py, space - shape.r)
            if not time[n] or nt < time[n] then
              time[n], s.from[n] = nt, tile
              planner.push(s.heap, nt + sqrt((px - target.x) ^ 2 + (py - target.y) ^ 2) * DETOUR / top, { nx, ny })
            end
          end
        end
      end
      budget = budget - 1 - (m.reads - reads) * READ_COST
      reads = m.reads
    end
  end
end

return closest
