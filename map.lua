-- What the autopilot knows about the ground: where a vehicle fits, and where there are rails, belts
-- and gates. All of it lives in `storage` (through the trip that owns it), so saving and joining a
-- game in the middle of a trip works. The surroundings are read in blocks, when they are first needed.
local map = {}

local BLOCK = 8 -- size of a block in tiles
map.REACH = 2.5 -- distances to obstacles are exact up to here
local CELL = 4 -- clearance is remembered for 4 x 4 points in a tile

-- Things that move are not part of the map. The driver looks out for them all the time.
local MOVES = {
  character = true, unit = true, ["segmented-unit"] = true, segment = true, ["spider-leg"] = true,
}
local RAILS = {
  "straight-rail", "curved-rail-a", "curved-rail-b", "half-diagonal-rail",
  "legacy-straight-rail", "legacy-curved-rail",
}
local BELTS = {
  "transport-belt", "underground-belt", "splitter", "loader", "loader-1x1", "linked-belt", "lane-splitter",
}
local IS_RAIL, IS_BELT = {}, {}
for _, t in pairs(RAILS) do IS_RAIL[t] = true end
for _, t in pairs(BELTS) do IS_BELT[t] = true end
local EXTRA = {}
for _, t in pairs(RAILS) do EXTRA[#EXTRA + 1] = t end
for _, t in pairs(BELTS) do EXTRA[#EXTRA + 1] = t end
EXTRA[#EXTRA + 1] = "gate"

local ENEMY_RANGE = 52 -- the biggest worm reaches 48 tiles
local ROUTE_RANGE = 50 -- how far a route stays away from them
local DANGER_AREA = 16 -- size of the squares to look for enemies in
local DANGER = { "unit-spawner", "turret", "ammo-turret", "electric-turret", "fluid-turret", "artillery-turret" }
map.EXTRA, map.DANGER = EXTRA, DANGER

local floor, sqrt, abs, max, min = math.floor, math.sqrt, math.abs, math.max, math.min

function map.new(vehicle)
  return {
    surface = vehicle.surface, vehicle = vehicle, force = vehicle.force,
    layers = vehicle.prototype.collision_mask.layers, blocks = {}, danger = {}, close = {}, extra = {}, reads = 0,
  }
end

-- A box as { center x, center y, half width, half height, cos, sin }.
local function to_box(b)
  local l, r = b.left_top, b.right_bottom
  local a = (b.orientation or 0) * 2 * math.pi
  return { (l.x + r.x) / 2, (l.y + r.y) / 2, (r.x - l.x) / 2, (r.y - l.y) / 2, math.cos(a), math.sin(a) }
end

local function distance(box, x, y)
  local dx, dy = x - box[1], y - box[2]
  local c, s = box[5], box[6]
  local u = max(abs(dx * c + dy * s) - box[3], 0)
  local v = max(abs(dy * c - dx * s) - box[4], 0)
  return sqrt(u * u + v * v)
end
map.distance, map.to_box = distance, to_box

local function add(list, entity)
  list[#list + 1] = to_box(entity.bounding_box)
  local second = entity.secondary_bounding_box
  if second then list[#list + 1] = to_box(second) end
end

local STOCK = { locomotive = true, ["cargo-wagon"] = true, ["fluid-wagon"] = true, ["artillery-wagon"] = true, ["infinity-cargo-wagon"] = true }
local only = {}
local function tiles_only(e)
  local name = e.name
  local o = only[name]
  if o == nil then o = e.prototype.collision_mask.colliding_with_tiles_only and true or false only[name] = o end
  return o
end

local function read_block(m, bx, by, tick)
  local reach = map.REACH
  local area = {
    { bx * BLOCK - reach, by * BLOCK - reach }, { (bx + 1) * BLOCK + reach, (by + 1) * BLOCK + reach },
  }
  local solid, rails, belts, gates, clear = {}, {}, {}, {}, {}
  local surface, vehicle, force, layers = m.surface, m.vehicle, m.force, m.layers
  for _, e in pairs(surface.find_entities_filtered({ area = area, collision_mask = layers })) do
    local type = e.type
    if not MOVES[type] and e ~= vehicle and not (type == "gate" and e.force == force) then
      if not tiles_only(e) then
        -- A moving vehicle or train is the driver's business. A parked one is an obstacle.
        local moving = (type == "car" and (e.speed ~= 0 or storage.trips[e.unit_number])) or (STOCK[type] and e.train.speed ~= 0)
        if not moving then add(solid, e) end
      end
    end
  end
  for _, e in pairs(surface.find_entities_filtered({ area = area, type = EXTRA })) do
    local type = e.type
    if IS_RAIL[type] then add(rails, e)
    elseif IS_BELT[type] then add(belts, e)
    elseif e.force == force then
      local box = to_box(e.bounding_box)
      box.gate = e
      gates[#gates + 1] = box
    end
  end
  local rows = {}
  for _, t in pairs(surface.find_tiles_filtered({ area = area, collision_mask = layers })) do
    local p = t.position
    local row = rows[p.y]
    if not row then row = {} rows[p.y] = row end
    row[p.x] = true
  end
  -- Tiles next to each other are one box.
  local x1, x2 = floor(area[1][1]) - 1, floor(area[2][1]) + 1
  for y = floor(area[1][2]) - 1, floor(area[2][2]) + 1 do
    local row, first = rows[y], nil
    if row then
      for x = x1, x2 + 1 do
        if row[x] then first = first or x
        elseif first then
          solid[#solid + 1] = { (first + x) / 2, y + 0.5, (x - first) / 2, 0.5, 1, 0 }
          first = nil
        end
      end
    end
  end
  -- Ground that is not generated yet could hold anything.
  for x = floor(area[1][1] / 32), floor(area[2][1] / 32) do
    for y = floor(area[1][2] / 32), floor(area[2][2] / 32) do
      if not surface.is_chunk_generated({ x, y }) then
        solid[#solid + 1] = { x * 32 + 16, y * 32 + 16, 16, 16, 1, 0 }
      end
    end
  end
  -- Things that moved into the way and stayed there.
  for _, box in pairs(m.extra) do
    if distance(box, (bx + 0.5) * BLOCK, (by + 0.5) * BLOCK) < BLOCK + reach then solid[#solid + 1] = box end
  end
  return { solid = solid, rails = rails, belts = belts, gates = gates, clear = clear, tick = tick }
end

-- The block with this position. `max_age` (in ticks) reads it again if it is older.
local function block_at(m, x, y, max_age)
  local bx, by = floor(x / BLOCK), floor(y / BLOCK)
  local key = (bx + 1048576) * 2097152 + by + 1048576
  local block = m.blocks[key]
  if not block or (max_age and game.tick - block.tick > max_age) then
    block = read_block(m, bx, by, game.tick)
    m.reads = m.reads + 1
    m.blocks[key] = block
  end
  return block
end

local function nearest(list, x, y, limit)
  local start = limit * limit
  local best = start
  for i = 1, #list do
    local box = list[i]
    local dx, dy = x - box[1], y - box[2]
    local s = box[6]
    if s ~= 0 then
      local c = box[5]
      dx, dy = dx * c + dy * s, dy * c - dx * s
    end
    if dx < 0 then dx = -dx end
    if dy < 0 then dy = -dy end
    dx, dy = dx - box[3], dy - box[4]
    local d = 0
    if dx > 0 then d = dx * dx end
    if d < best then
      if dy > 0 then d = d + dy * dy end
      if d < best then best = d end
    end
  end
  return best < start and sqrt(best) or limit
end

-- Distance to the nearest obstacle, at most REACH. It can be a little too small, but never too big.
function map.clearance(m, x, y, max_age)
  local block = block_at(m, x, y, max_age)
  local cx, cy = floor(x * CELL), floor(y * CELL)
  local px, py = (cx + 0.5) / CELL, (cy + 0.5) / CELL
  local key = (cx % (BLOCK * CELL)) * BLOCK * CELL + cy % (BLOCK * CELL)
  local d = block.clear[key]
  if not d then
    d = nearest(block.solid, px, py, map.REACH)
    block.clear[key] = d
  end
  local dx, dy = x - px, y - py
  return d - sqrt(dx * dx + dy * dy)
end

-- The same, but exact and slower. For places that are only just wide enough.
function map.exact_clearance(m, x, y)
  return nearest(block_at(m, x, y).solid, x, y, map.REACH)
end

-- At least this far apart (below 0 if they overlap).
local function apart(p, q)
  local dx, dy = q[1] - p[1], q[2] - p[2]
  local c, s = abs(p[5] * q[5] + p[6] * q[6]), abs(p[5] * q[6] - p[6] * q[5])
  return max(
    abs(dx * p[5] + dy * p[6]) - p[3] - q[3] * c - q[4] * s, abs(dy * p[5] - dx * p[6]) - p[4] - q[3] * s - q[4] * c,
    abs(dx * q[5] + dy * q[6]) - q[3] - p[3] * c - p[4] * s, abs(dy * q[5] - dx * q[6]) - q[4] - p[3] * s - p[4] * c
  )
end

-- True if the vehicle gets no closer to anything it nearly touches when it goes from box p to box q.
function map.leaves(m, p, q)
  for _, box in ipairs(block_at(m, q[1], q[2]).solid) do
    local gap = apart(q, box)
    if gap < 0.08 and gap < apart(p, box) - 0.001 then return false end
  end
  return true
end

function map.near_rail(m, x, y, r)
  local list = block_at(m, x, y).rails
  return #list > 0 and nearest(list, x, y, r) < r
end

function map.near_belt(m, x, y, r, max_age)
  local list = block_at(m, x, y, max_age).belts
  return #list > 0 and nearest(list, x, y, r) < r
end

-- How far the fastest belt moves things in a tick.
local fastest
function map.belt_speed()
  if not fastest then
    fastest = 0
    for _, type in pairs(BELTS) do
      for _, p in pairs(prototypes.get_entity_filtered({ { filter = "type", type = type } })) do
        fastest = max(fastest, p.belt_speed or 0)
      end
    end
  end
  return fastest
end

function map.near_gate(m, x, y, r)
  local list = block_at(m, x, y).gates
  return #list > 0 and nearest(list, x, y, r) < r
end

-- Calls f(gate) for the friendly gates within r.
function map.gates(m, x, y, r, f)
  for _, box in pairs(block_at(m, x, y).gates) do
    if box.gate.valid and distance(box, x, y) < r then f(box.gate) end
  end
end

-- True if there is an enemy base or turret in range of any point within r.
function map.near_enemies(m, position, r)
  local enemies = {}
  for _, force in pairs(game.forces) do
    if m.force.is_enemy(force) then enemies[#enemies + 1] = force end
  end
  return #enemies > 0 and m.surface.count_entities_filtered({
    position = position, radius = ENEMY_RANGE + r, type = DANGER, force = enemies, limit = 1,
  }) > 0
end

-- The same, for the square that this position is in. It remembers the answer.
function map.dangerous(m, x, y)
  local ax, ay = floor(x / DANGER_AREA), floor(y / DANGER_AREA)
  local key = (ax + 1048576) * 2097152 + ay + 1048576
  local danger = m.danger[key]
  if danger == nil then
    local half = DANGER_AREA / 2
    danger = map.near_enemies(m, { x = ax * DANGER_AREA + half, y = ay * DANGER_AREA + half }, half * 1.42)
    m.danger[key] = danger
  end
  return danger
end

-- The same, but exact to about a tile. The guide stays ENEMY_RANGE away from them, and a route that follows
-- it can be a bit closer.
function map.close_to_enemies(m, x, y)
  if not map.dangerous(m, x, y) then return false end
  local cx, cy = floor(x), floor(y)
  local key = (cx + 1048576) * 2097152 + cy + 1048576
  m.close = m.close or {} -- a trip from a save with an older version doesn't have it
  local close = m.close[key]
  if close == nil then
    close = map.near_enemies(m, { x = cx + 0.5, y = cy + 0.5 }, ROUTE_RANGE - ENEMY_RANGE)
    m.close[key] = close
    m.reads = m.reads + 1
  end
  return close
end

-- How much the ground at this position slows a vehicle down: concrete is 0.8, most other ground 1.6.
local slow = {}
function map.friction(m, x, y)
  local tx, ty = floor(x), floor(y)
  local block = block_at(m, tx, ty)
  local list = block.friction
  if not list then list = {} block.friction = list end
  local key = (tx % BLOCK) * BLOCK + ty % BLOCK
  local f = list[key]
  if not f then
    local name = m.surface.get_tile(tx, ty).name
    f = slow[name]
    if not f then f = prototypes.tile[name].vehicle_friction_modifier slow[name] = f end
    list[key] = f
  end
  return f
end

return map
