-- For long trips with roads around: looks for a faster way than the short one from the game's
-- pathfinder, even if it is longer. This looks at every second tile, and works out how long
-- it takes to drive there. It gives up on places from where it can't be faster any more, and it doesn't
-- look for longer than the time it could save is worth. It runs a little each tick.
local map = require("map")
local planner = require("planner")
local smooth = require("smooth")
local faster = {}

local GRID = 2 -- tiles from one place to the next
local READ_COST = 20 -- reading a new block of the map takes as long as this many places
local GAIN = 0.8 -- it only takes another way that is clearly faster, because these times are not exact
local STRAIGHT = 1.3 -- the higher this is, the more it looks straight ahead first
-- How many places to look at, for each tick that the short way takes. There is more time while the
-- vehicle still drives to the stop before.
local PLACES, PLACES_AHEAD, MAX_PLACES = 5, 40, 40000
-- Without at least this many tiles of road around, it is not worth to look.
local ROAD, ROAD_TILES = 1.1, 200
local MIDDLE = 0.625 -- clearances are exact at this place in a tile
local floor, sqrt, min, max, huge = math.floor, math.sqrt, math.min, math.max, math.huge

local AROUND = {}
for dx = -1, 1 do
  for dy = -1, 1 do
    if dx ~= 0 or dy ~= 0 then AROUND[#AROUND + 1] = { dx, dy, sqrt(dx * dx + dy * dy) * GRID } end
  end
end

local function key_of(cx, cy)
  return (cx + 1048576) * 2097152 + cy + 1048576
end

-- The names of the tiles that are as fast as a road. Water doesn't slow vehicles down, but it blocks them.
local roads
function faster.has_roads(m, start, goal)
  if not roads then
    roads = {}
    for name, tile in pairs(prototypes.tile) do
      if tile.vehicle_friction_modifier <= ROAD and not tile.collision_mask.layers.player then roads[#roads + 1] = name end
    end
  end
  if #roads == 0 then return false end
  local pad = 50
  return m.surface.count_tiles_filtered({
    area = { { min(start.x, goal.x) - pad, min(start.y, goal.y) - pad }, { max(start.x, goal.x) + pad, max(start.y, goal.y) + pad } },
    name = roads, limit = ROAD_TILES,
  }) >= ROAD_TILES
end

-- `path` is the way from the game's pathfinder.
function faster.new(m, shape, physics, start, goal, path, ahead)
  local points = { { x = start.x, y = start.y } }
  for _, p in ipairs(path) do points[#points + 1] = p.position end
  points[#points + 1] = { x = goal.x, y = goal.y }
  return {
    top = physics.top,
    map = m, shape = shape, physics = physics, goal = { x = goal.x, y = goal.y }, start = points[1],
    -- First it measures the short way: the point it is at, how far it is after that, and the time so far.
    points = points, at = 1, along = 0, short = 0,
    time = {}, from = {}, done = {}, heap = {}, count = 0, places = ahead and PLACES_AHEAD or PLACES,
  }
end

-- Ticks for one tile at this place.
local function pace_at(s, x, y)
  local space = map.clearance(s.map, x, y) - s.shape.r
  return smooth.pace(s.map, s.shape, s.physics, x, y, space)
end

-- Works out how long the short way takes. The planner keeps away from walls where it can, but this path
-- goes right along them. So it takes the best pace close to each point.
local function measure(s, budget)
  while budget > 0 do
    local p, q = s.points[s.at], s.points[s.at + 1]
    if not q then
      s.points, s.limit = nil, s.short * GAIN
      s.enough = min(s.short * s.places, MAX_PLACES)
      local cx, cy = floor(s.start.x / GRID), floor(s.start.y / GRID)
      -- The start is not on the grid, so it begins at all the places around it.
      for dx = 0, 1 do
        for dy = 0, 1 do
          local x, y = (cx + dx) * GRID + MIDDLE, (cy + dy) * GRID + MIDDLE
          if map.clearance(s.map, x, y) >= s.shape.r + planner.MARGIN then
            local t = sqrt((x - s.start.x) ^ 2 + (y - s.start.y) ^ 2) * pace_at(s, x, y)
            s.time[key_of(cx + dx, cy + dy)] = t
            planner.push(s.heap, t, { cx + dx, cy + dy })
          end
        end
      end
      return
    end
    local d = sqrt((q.x - p.x) ^ 2 + (q.y - p.y) ^ 2)
    if s.along >= d then
      s.at, s.along = s.at + 1, s.along - d
    else
      local x, y = p.x + (q.x - p.x) * s.along / d, p.y + (q.y - p.y) * s.along / d
      local best = pace_at(s, x, y)
      for _, a in ipairs(AROUND) do best = min(best, pace_at(s, x + a[1], y + a[2])) end
      s.short, s.along = s.short + best * GRID, s.along + GRID
      budget = budget - 5
    end
    budget = budget - 1
  end
end

-- Searches for a while. Returns a path in the same form as the ones from the game's pathfinder, or
-- false if there is no way that is clearly faster, or nil to go on.
function faster.run(s, budget)
  if s.points then return measure(s, budget) end
  local m, shape, goal, time, done = s.map, s.shape, s.goal, s.time, s.done
  local need, top = shape.r + planner.MARGIN, s.top
  local reads = m.reads
  while budget > 0 do
    if #s.heap == 0 or s.count > s.enough then return false end
    local place = planner.pop(s.heap)
    local cx, cy = place[1], place[2]
    local key = key_of(cx, cy)
    if not done[key] then
      done[key] = true
      s.count = s.count + 1
      local t = time[key]
      local x, y = cx * GRID + MIDDLE, cy * GRID + MIDDLE
      if (x - goal.x) ^ 2 + (y - goal.y) ^ 2 < GRID * GRID then
        local back = {}
        while place do
          back[#back + 1] = { position = { x = place[1] * GRID + MIDDLE, y = place[2] * GRID + MIDDLE } }
          place = s.from[key_of(place[1], place[2])]
        end
        local path = {}
        for i = #back, 1, -1 do path[#path + 1] = back[i] end
        return path
      end
      for _, a in ipairs(AROUND) do
        local nx, ny = cx + a[1], cy + a[2]
        local n = key_of(nx, ny)
        if not done[n] then
          local px, py = nx * GRID + MIDDLE, ny * GRID + MIDDLE
          local left = sqrt((px - goal.x) ^ 2 + (py - goal.y) ^ 2) / top
          -- Look at the map only if this could still be faster.
          if t + a[3] / top + left < min(s.limit, (time[n] or huge) + left) then
            if map.clearance(m, px, py) >= need and not map.dangerous(m, px, py)
              and (a[1] == 0 or a[2] == 0 or map.clearance(m, (x + px) / 2, (y + py) / 2) >= need) then
              local nt = t + a[3] * pace_at(s, px, py)
              if nt + left < s.limit and (not time[n] or nt < time[n]) then
                time[n], s.from[n] = nt, place
                planner.push(s.heap, nt + left * STRAIGHT, { nx, ny })
              end
            end
          end
        end
      end
      budget = budget - 1 - (m.reads - reads) * READ_COST
      reads = m.reads
    end
  end
end

return faster
