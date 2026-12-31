-- Finds a route that the vehicle can really drive. The game's own pathfinder gives a rough line (the
-- guide). This search follows that line with curves the vehicle can take, forwards or in reverse, and
-- keeps the whole vehicle clear of everything it could hit. It runs a little each tick.
local map = require("map")
local planner = {}

local HEADINGS = 32
local STEP = 1.5 -- length of one move
local RAIL_COST, BELT_COST = 3, 0.7 -- extra cost for each tile
local MARGIN = 0.35 -- free space to keep around the vehicle
planner.MAX_STEPS = 12000 -- before it gives up
local READ_COST = 8 -- reading a new block of the map takes as long as this many steps
planner.MARGIN = MARGIN
local TAU = 2 * math.pi
local BIN = TAU / HEADINGS
local floor, sqrt, sin, cos, abs, min, max = math.floor, math.sqrt, math.sin, math.cos, math.abs, math.min, math.max

-- Moves: { forwards or reverse, headings turned }
local MOVES = {}
for _, dir in pairs({ 1, -1 }) do
  for _, turn in pairs({ 0, 1, -1, 2, -2, 3, -3 }) do MOVES[#MOVES + 1] = { dir, turn } end
end

-- The vehicle as three circles in a row that cover its collision box.
function planner.shape(prototype)
  local b = prototype.collision_box
  local w = max(-b.left_top.x, b.right_bottom.x)
  local l = max(-b.left_top.y, b.right_bottom.y)
  if l < w then l = w end
  return { w = w, l = l, offset = l * 2 / 3, r = sqrt(w * w + l * l / 9), around = sqrt(w * w + l * l) }
end

-- Free space around the vehicle at this position and heading (radians, 0 is north). It can be a bit too
-- small, but if it is below `need`, it is exact.
function planner.space(m, shape, x, y, a, need, max_age)
  local dx, dy = sin(a) * shape.offset, -cos(a) * shape.offset
  local d = min(map.clearance(m, x + dx, y + dy, max_age), map.clearance(m, x - dx, y - dy, max_age))
  d = min(d, map.clearance(m, x, y, max_age)) - shape.r
  if d >= need or d < need - 0.36 then return d end
  d = min(map.exact_clearance(m, x + dx, y + dy), map.exact_clearance(m, x - dx, y - dy))
  return min(d, map.exact_clearance(m, x, y)) - shape.r
end

-- True if the vehicle can stand here in any direction, away from rails, belts and gates.
function planner.can_stop(m, shape, x, y)
  if map.clearance(m, x, y) <= min(shape.around + MARGIN + 0.1, map.REACH - 0.2)
    or map.near_rail(m, x, y, shape.around + 2) or map.near_belt(m, x, y, shape.around + 0.6) then return false end
  return not map.near_gate(m, x, y, shape.around + 1)
end

-- True if the vehicle doesn't stand on rails or belts or in a gate here. A route can end a bit away from the
-- place that can_stop found.
function planner.can_park(m, shape, x, y)
  return not (map.near_rail(m, x, y, shape.around + 0.4) or map.near_belt(m, x, y, shape.around + 0.1)
    or map.near_gate(m, x, y, shape.around + 0.3))
end

-- Where a move ends, or any point `s` along it.
local function along(x, y, a, dir, turn, s)
  if turn == 0 then return x + sin(a) * s * dir, y - cos(a) * s * dir, a end
  local da = turn * BIN * s / STEP
  local r = STEP / (turn * BIN)
  local a2 = a + da
  return x + dir * r * (cos(a) - cos(a2)), y - dir * r * (sin(a2) - sin(a)), a2
end

local function push(heap, f, n)
  local i = #heap + 1
  while i > 1 do
    local p = floor(i / 2)
    if heap[p][1] <= f then break end
    heap[i] = heap[p]
    i = p
  end
  heap[i] = { f, n }
end

local function pop(heap)
  local top, last = heap[1], heap[#heap]
  heap[#heap] = nil
  local size = #heap
  if size == 0 then return top[2] end
  local i = 1
  while true do
    local c = i * 2
    if c > size then break end
    if c < size and heap[c + 1][1] < heap[c][1] then c = c + 1 end
    if heap[c][1] >= last[1] then break end
    heap[i] = heap[c]
    i = c
  end
  heap[i] = last
  return top[2]
end

planner.push, planner.pop = push, pop

-- Distance still to go from here along the guide, and the guide point that is nearest. Pointing the
-- wrong way counts as extra distance, because the vehicle has to turn around first.
local function to_go(guide, x, y, a, at)
  local near, near_d = at, math.huge
  local count = #guide
  for i = max(at - 1, 1), min(at + 5, count) do
    local p = guide[i]
    local dx, dy = p[1] - x, p[2] - y
    local d = dx * dx + dy * dy
    if d < near_d then near, near_d = i, d end
  end
  local best = sqrt(near_d) + guide[near][3]
  local p = guide[min(near + 2, count)]
  local dx, dy = p[1] - x, p[2] - y
  if best > 4 then
    local off = abs((math.atan2(dx, -dy) - a + math.pi) % TAU - math.pi)
    best = best + min(off, math.pi - off + 2) * 3
  end
  return best, near
end

-- `path` is a list of positions from the game's pathfinder.
function planner.new(m, shape, position, orientation, path, goal, limit)
  local points = { { position.x, position.y } }
  for _, p in ipairs(path) do
    p = p.position
    local last = points[#points]
    local dx, dy = p.x - last[1], p.y - last[2]
    local d = sqrt(dx * dx + dy * dy)
    local n = math.ceil(d / 2)
    for i = 1, n do points[#points + 1] = { last[1] + dx * i / n, last[2] + dy * i / n } end
  end
  points[#points + 1] = { goal.x, goal.y }
  points[#points][3] = 0
  local a = orientation * TAU
  return {
    map = m, shape = shape, guide = points, goal = { x = goal.x, y = goal.y }, measured = #points,
    -- A node: x, y, heading, direction, turn, cost, guide index, parent
    nodes = { { position.x, position.y, a, 0, 0, 0, 1, 0 } }, heap = { { 0, 1 } }, seen = {},
    -- The vehicle may be parked closer to something than the margin. Then it may leave from there.
    start_space = planner.space(m, shape, position.x, position.y, a, MARGIN), done = 0, limit = limit,
  }
end

-- Works out how far it is to the goal from each point of the guide. Rails and belts count as extra,
-- or else the search would look for a way around them first.
local function measure(plan, budget)
  local points, m, shape = plan.guide, plan.map, plan.shape
  local reads = m.reads
  while plan.measured > 1 and budget > 0 do
    local i = plan.measured - 1
    local p, q = points[i], points[i + 1]
    local d = sqrt((p[1] - q[1]) ^ 2 + (p[2] - q[2]) ^ 2)
    local cost = 1
    if map.near_rail(m, p[1], p[2], shape.around + 0.4) then cost = cost + RAIL_COST end
    if map.near_belt(m, p[1], p[2], shape.r) then cost = cost + BELT_COST end
    p[3] = q[3] + d * cost
    plan.measured, budget = i, budget - 1 - (m.reads - reads) * READ_COST
    reads = m.reads
  end
end

local function finish(plan, n)
  local moves = {}
  while n ~= 1 do
    local node = plan.nodes[n]
    moves[#moves + 1] = node
    n = node[8]
  end
  local route = {}
  local first = plan.nodes[1]
  local x, y, a = first[1], first[2], first[3]
  for i = #moves, 1, -1 do
    local node = moves[i]
    for s = (i == #moves) and 0 or 1, 3 do
      local px, py, pa = along(x, y, a, node[4], node[5], s * 0.5)
      route[#route + 1] = { x = px, y = py, a = pa, dir = node[4], turn = node[5] * BIN / STEP }
    end
    x, y, a = node[1], node[2], node[3]
  end
  return route
end

-- One number for each place, heading and direction.
local function key_of(x, y, a, dir)
  return ((floor(x * 2) + 1048576) * 2097152 + floor(y * 2) + 1048576) * 128
    + floor(a / BIN + 0.5) % HEADINGS * 2 + (dir < 0 and 1 or 0)
end

local function hull(shape, x, y, a)
  return { x, y, shape.w, shape.l, cos(a), sin(a) }
end

-- The cost of the free space, rails and belts on a move, or nil if the vehicle doesn't fit or
-- enemies are too close.
local function check(plan, from, node)
  local m, shape = plan.map, plan.shape
  -- Close to the start, the space only has to be as big as it was there.
  local need = MARGIN
  if plan.start_space < MARGIN and node[6] < 12 then
    need = max(plan.start_space - 0.02, 0.02)
  end
  local worst = 9
  for s = 1, 3 do
    local x, y, a = along(from[1], from[2], from[3], node[4], node[5], s * 0.5)
    local space = planner.space(m, shape, x, y, a, need)
    if space < need then
      -- A vehicle that touches something may only leave it in a straight line.
      local first = plan.nodes[1]
      if plan.start_space >= 0.04 or need == MARGIN or a ~= first[3]
        or not map.leaves(m, hull(shape, first[1], first[2], a), hull(shape, x, y, a)) then return nil end
    end
    if space < worst then worst = space end
  end
  if map.close_to_enemies(m, node[1], node[2]) then
    plan.danger = true
    return nil
  end
  local extra = max(1.2 - worst, 0)
  if map.near_rail(m, node[1], node[2], shape.around + 0.4) then
    -- Bends are slow, and the vehicle should not spend long on the rails.
    extra = extra + RAIL_COST * STEP + abs(node[5]) * 4 + (node[4] < 0 and 10 or 0)
  end
  if map.near_belt(m, node[1], node[2], shape.r) then extra = extra + BELT_COST * STEP end
  return extra
end

-- Searches for a while: `budget` is a number of steps. Returns "found" and the route, "failed", or nil to go on.
function planner.search(plan, budget)
  if plan.measured > 1 then return measure(plan, budget) end
  local nodes, heap, seen, guide, goal = plan.nodes, plan.heap, plan.seen, plan.guide, plan.goal
  local reads = plan.map.reads
  while budget > 0 do
    budget = budget - 1 - (plan.map.reads - reads) * READ_COST
    reads = plan.map.reads
    if #heap == 0 or plan.done > plan.limit then return "failed" end
    local n = pop(heap)
    local node = nodes[n]
    local x, y, a, dir, turn, at = node[1], node[2], node[3], node[4], node[5], node[7]
    local key = key_of(x, y, a, dir)
    if not seen[key] then
      plan.done = plan.done + 1
      local extra = n == 1 and 0 or check(plan, nodes[node[8]], node)
      if extra then
        seen[key] = true
        local cost = node[6] + extra
        node[6] = cost
        if n > 1 and (x - goal.x) ^ 2 + (y - goal.y) ^ 2 < 1 and planner.can_park(plan.map, plan.shape, x, y) then
          return "found", finish(plan, n)
        end
        for i = 1, #MOVES do
          local mdir, mturn = MOVES[i][1], MOVES[i][2]
          local nx, ny, na = along(x, y, a, mdir, mturn, STEP)
          if not seen[key_of(nx, ny, na, mdir)] then
            local c = mdir < 0 and STEP * 2 or STEP
            if dir ~= 0 and mdir ~= dir then c = c + 5 end
            c = cost + c + abs(mturn) * 0.12 + abs(mturn - turn) * 0.08
            local h, near = to_go(guide, nx, ny, na, at)
            nodes[#nodes + 1] = { nx, ny, na, mdir, mturn, c, near, n }
            push(heap, c + h * 1.4, #nodes)
          end
        end
      end
    end
  end
end

return planner
