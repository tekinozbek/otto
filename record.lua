-- Remembers the last trip of each player, and saves it to a file with the ground around it. The file
-- shows what the vehicle did and why, so that someone who works on this mod can find out what went wrong.
--
-- storage.records: by player index, the last trip (0 for trips that no player started):
-- `log` has what happened and when, `guides` the rough ways, `routes` the planned routes, and `driven`
-- what the vehicle really did. All ticks count from the start of the trip.
local map = require("map")
local record = {}

local EVERY = 5 -- ticks between two places to remember
local TWITCH = 0.004 -- radians that the turning can change in a tick before that place is remembered too
-- So that saves don't get big: numbers and lines to keep. Of longer trips, it forgets the beginning.
local MAX_DRIVEN, MAX_ROUTES, MAX_LOG = 60000, 100000, 3000
local AROUND = 24 -- tiles of ground around the trip to save
local DANGER_AROUND = 80 -- and for enemies
local FIELDS = 7 -- numbers for each point of a route
local TAU = 2 * math.pi
local floor, abs, pi = math.floor, math.abs, math.pi

local function round(x)
  return floor(x * 1000 + 0.5) / 1000
end

local function xy(p)
  return { round(p.x), round(p.y) }
end

-- One after the other, because a list that is filled in another order is not saved as a list.
local function add_pair(list, a, b)
  list[#list + 1] = a
  list[#list + 1] = b
end

-- The second half of the list if it is too long. It has groups of `size` numbers that belong together.
local function shorter(list, max, size)
  if #list <= max then return list end
  local new = {}
  for i = floor(#list / size / 2) * size + 1, #list do new[#new + 1] = list[i] end
  return new
end

-- Forgets the oldest ones if there are too many points in all of them.
local function forget_oldest(list)
  local count = 0
  for _, one in ipairs(list) do count = count + #one.points end
  while count > MAX_ROUTES and #list > 1 do
    count = count - #list[1].points
    table.remove(list, 1)
  end
end

-- Writes down that something happened.
function record.log(trip, what, detail)
  local r = trip.record
  if not r then return end
  r.called = trip.called or false
  r.log = shorter(r.log, MAX_LOG, 1)
  r.log[#r.log + 1] = { game.tick - r.tick, what, detail }
end

function record.start(trip)
  local vehicle, physics = trip.vehicle, {}
  for k, v in pairs(trip.physics) do physics[k] = v end
  local r = {
    tick = game.tick, vehicle = vehicle, name = vehicle.name, surface = vehicle.surface, force = vehicle.force,
    layers = trip.map.layers, from = xy(vehicle.position), heading = vehicle.orientation * TAU, to = xy(trip.target),
    near = trip.near, physics = physics, shape = trip.shape, log = {}, guides = {}, routes = {}, driven = {},
  }
  -- The mod can be newer than the save.
  storage.records = storage.records or {}
  storage.records[trip.player or 0] = r
  trip.record = r
end

-- Another player has the trip now. It is the last trip of both, so both can save it.
function record.share(trip)
  if trip.record then storage.records[trip.player] = trip.record end
end

-- A rough way that the planner starts from.
function record.guide(trip, path)
  local r = trip.record
  if not r then return end
  local list = {}
  for _, p in ipairs(path) do add_pair(list, p.position.x, p.position.y) end
  r.guides[#r.guides + 1] = { tick = game.tick - r.tick, points = list }
  forget_oldest(r.guides)
end

-- The points of a route after `from`, as x, y, heading, direction, turn, free space and speed.
local function flat(route, from)
  local list = {}
  for i = from + 1, #route do
    local p = route[i]
    for _, x in ipairs({ p.x, p.y, p.a, p.dir, p.turn, p.space, p.v }) do list[#list + 1] = x end
  end
  return list
end

-- The trip has a new route (`from` is 0), or its route is new after the point `from`.
function record.route(trip, from)
  local r = trip.record
  if not r then return end
  -- What comes after that point in the parts before is not used any more.
  for i = from > 0 and #r.routes or 0, 1, -1 do
    local part = r.routes[i]
    for k = #part.points, math.max(from - part.from, 0) * FIELDS + 1, -1 do part.points[k] = nil end
    if part.from <= from then break end
  end
  r.routes[#r.routes + 1] = { tick = game.tick - r.tick, at = trip.at, from = from, points = flat(trip.route, from) }
  forget_oldest(r.routes)
end

-- Once in every tick of a trip.
function record.tick(trip)
  local r, vehicle = trip.record, trip.vehicle
  if not r then return end
  local job = trip.job and trip.job.state
  if job ~= r.job then
    r.job = job
    record.log(trip, "planning", job or "done")
  end
  local why = trip.state == "drive" and trip.why or nil
  if why ~= r.why then
    r.why = why
    record.log(trip, "waits", why or "no more")
  end
  if trip.state ~= "drive" then return end
  local a = vehicle.orientation * TAU
  local turn = (a - (r.a or a) + pi) % TAU - pi
  if game.tick % EVERY == 0 or abs(turn - (r.turn or 0)) > TWITCH then
    r.driven = shorter(r.driven, MAX_DRIVEN, 6)
    local list, p = r.driven, vehicle.position
    for _, x in ipairs({ game.tick - r.tick, p.x, p.y, a, vehicle.speed, trip.at }) do list[#list + 1] = x end
  end
  r.a, r.turn = a, turn
end

local function rounded(list)
  local new = {}
  for i, x in ipairs(list) do new[i] = round(x) end
  return new
end

-- The squares of ground (32 x 32 tiles) that are close to the trip.
local function chunks_of(r)
  local list, seen = {}, {}
  local function add(x, y)
    for dx = -AROUND, AROUND, AROUND do
      for dy = -AROUND, AROUND, AROUND do
        local cx, cy = floor((x + dx) / 32), floor((y + dy) / 32)
        local key = cx .. "," .. cy
        if not seen[key] then
          seen[key] = true
          list[#list + 1] = { x = cx, y = cy }
        end
      end
    end
  end
  local function add_all(points, first, size)
    for i = first, #points - 1, size do add(points[i], points[i + 1]) end
  end
  add(r.from[1], r.from[2])
  add(r.to[1], r.to[2])
  -- The stops that were added, and new destinations.
  for _, entry in ipairs(r.log) do
    if type(entry[3]) == "table" then add(entry[3][1], entry[3][2]) end
  end
  for _, guide in ipairs(r.guides) do add_all(guide.points, 1, 8) end
  for _, route in ipairs(r.routes) do add_all(route.points, 1, FIELDS * 8) end
  add_all(r.driven, 2, 6)
  return list
end

-- The number of this tile or thing in the list that says what the names mean.
local function tile_number(job, name)
  local i = job.tile_index[name]
  if not i then
    local prototype = prototypes.tile[name]
    local blocks = false
    for layer in pairs(prototype.collision_mask.layers) do blocks = blocks or job.record.layers[layer] or false end
    i = #job.tiles + 1
    job.tiles[i] = { name = name, friction = round(prototype.vehicle_friction_modifier), blocks = blocks }
    job.tile_index[name] = i
  end
  return i
end

local function add_thing(job, e)
  local r = job.record
  if e == r.vehicle then return end
  local name, type, p = e.name, e.type, e.position
  local key = e.unit_number or (name .. p.x .. "," .. p.y)
  if job.seen[key] then return end
  job.seen[key] = true
  local i = job.kind_index[name]
  if not i then
    local box = e.prototype.collision_box
    i = #job.kinds + 1
    job.kinds[i] = { name = name, type = type, box = { xy(box.left_top), xy(box.right_bottom) } }
    job.kind_index[name] = i
  end
  local extra
  if type == "underground-belt" then extra = e.belt_to_ground_type
  elseif type == "loader" or type == "loader-1x1" then extra = e.loader_type
  elseif type == "cliff" then extra = e.cliff_orientation
  elseif type == "car" or e.train then extra = round(e.orientation) end
  local side = e.force == r.force and "own" or r.force.is_enemy(e.force) and "enemy" or "other"
  job.things[#job.things + 1] = { i, round(p.x), round(p.y), e.direction, side, extra }
end

-- Reads one square of ground.
local function read_chunk(job, chunk)
  local r, x, y = job.record, chunk.x * 32, chunk.y * 32
  local surface = r.surface
  if not surface.is_chunk_generated(chunk) then return end
  -- Row by row: a tile, and how many there are of it in a row.
  local list, last, count = {}, nil, 0
  for ty = y, y + 31 do
    for tx = x, x + 31 do
      local name = surface.get_tile(tx, ty).name
      if name == last then count = count + 1
      else
        if last then add_pair(list, tile_number(job, last), count) end
        last, count = name, 1
      end
    end
  end
  add_pair(list, tile_number(job, last), count)
  chunk.tiles = list
  local area = { { x, y }, { x + 32, y + 32 } }
  for _, e in pairs(surface.find_entities_filtered({ area = area, collision_mask = r.layers })) do add_thing(job, e) end
  for _, e in pairs(surface.find_entities_filtered({ area = area, type = map.EXTRA })) do add_thing(job, e) end
  -- Enemies that are farther away matter too.
  for _, e in pairs(surface.find_entities_filtered({
    area = { { x - DANGER_AROUND, y - DANGER_AROUND }, { x + 32 + DANGER_AROUND, y + 32 + DANGER_AROUND } }, type = map.DANGER,
  })) do
    if r.force.is_enemy(e.force) then add_thing(job, e) end
  end
end

-- The trip can go on while its ground is read. Adds the ground that is new since then. False if there is none.
local function add_chunks(job)
  local known, count = {}, #job.chunks
  for _, chunk in ipairs(job.chunks) do known[chunk.x .. "," .. chunk.y] = true end
  for _, chunk in ipairs(chunks_of(job.record)) do
    if not known[chunk.x .. "," .. chunk.y] then job.chunks[#job.chunks + 1] = chunk end
  end
  return #job.chunks > count
end

local function write(job)
  local r = job.record
  local guides, routes, physics = {}, {}, {}
  for i, guide in ipairs(r.guides) do guides[i] = { tick = guide.tick, points = rounded(guide.points) } end
  for i, route in ipairs(r.routes) do
    routes[i] = { tick = route.tick, at = route.at, from = route.from, points = rounded(route.points) }
  end
  for k, v in pairs(r.physics) do physics[k] = v end
  local data = {
    format = 1, mods = script.active_mods, tick = r.tick, saved = game.tick - r.tick, surface = r.surface.name,
    vehicle = r.name, shape = r.shape, physics = physics, from = r.from, heading = r.heading, to = r.to, near = r.near,
    called = r.called or false, log = r.log,
    guides = guides, routes = routes, driven = rounded(r.driven),
    fields = {
      guide = { "x", "y" }, route = { "x", "y", "heading", "direction", "turn", "space", "speed" },
      driven = { "tick", "x", "y", "heading", "speed", "route point" },
      thing = { "kind", "x", "y", "direction", "force", "more" }, tiles = { "tile", "count" },
    },
    ground = { chunks = job.chunks, tiles = job.tiles, things = job.things, kinds = job.kinds },
  }
  local file = "otto/trip-" .. r.tick .. ".json"
  helpers.write_file(file, helpers.table_to_json(data), false, job.player)
  local player = game.get_player(job.player)
  if player then player.print({ "otto.exported", "script-output/" .. file }) end
  if record.saved then record.saved(data) end -- for the tests
end

-- Starts to save the last trip of this player, also if it is still under way. Reading the ground takes a
-- while, so this does it in the next ticks, or else the game would stand still. False if there is no trip.
function record.export(index)
  local r = storage.records and storage.records[index]
  if not r or not r.surface.valid then return false end
  storage.exports = storage.exports or {}
  storage.exports[index] = {
    player = index, record = r, chunks = chunks_of(r), at = 1,
    tiles = {}, tile_index = {}, kinds = {}, kind_index = {}, things = {}, seen = {},
  }
  return true
end

-- One tick of saving.
function record.work()
  local index, job = next(storage.exports or {})
  if not job then return end
  local r = job.record
  if not r.surface.valid or not r.force.valid then storage.exports[index] = nil
  elseif job.chunks[job.at] then
    read_chunk(job, job.chunks[job.at])
    job.at = job.at + 1
  elseif not add_chunks(job) then
    storage.exports[index] = nil
    write(job)
  end
end

function record.forget(index)
  if storage.records then storage.records[index] = nil end
  if storage.exports then storage.exports[index] = nil end
end

return record
