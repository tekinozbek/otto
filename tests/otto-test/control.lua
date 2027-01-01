-- Checks the autopilot: each case is a trip with something in the way, on its own strip of an empty
-- surface, or on real ground. All run at the same time. Nothing may be damaged. A new headless map has
-- no player, so this runs on tests/player.zip, an empty map that has one. Results go to
-- script-output/otto-test.txt and the log; the last line is "RESULT PASS" or
-- "RESULT FAIL".

local OUT = "otto-test.txt"
local LIMIT = 4500
local GAP = 60 -- between strips

local lines, ok = {}, true
local function say(s)
  lines[#lines + 1] = s
  log(s)
  helpers.write_file(OUT, table.concat(lines, "\n") .. "\n")
end
local function check(good, what)
  say((good and "PASS " or "FAIL ") .. what)
  if not good then ok = false end
end

local s, p
local order, rows = {}, 0
local east, north, south = defines.direction.east, defines.direction.north, defines.direction.south
local damaged = {}

local function call(name, ...) return remote.call("otto-test-hook", name, ...) end
local function vehicle(name, x, y, fuel, direction)
  local e = s.create_entity({ name = name, position = { x, y }, direction = direction or east, force = "player" })
  if fuel ~= false then e.insert({ name = fuel or "coal", count = 50 }) end
  return e
end
local function build(name, x, y, direction, force)
  return s.create_entity({ name = name, position = { x, y }, direction = direction, force = force or "player" })
end
-- Checks that only the player sees the lines of this trip.
local function check_seen(e, what)
  local now = call("progress", e.unit_number)
  check(now and now.lines > 0 and now.seen == "player " .. p.index,
    string.format("%s (%d lines, seen by: %s)", what, now and now.lines or 0, now and now.seen or "no trip"))
end
local function near(e, x, y, r)
  return e.valid and (e.position.x - x) ^ 2 + (e.position.y - y) ^ 2 <= r * r
end

-- A trip from x = -50 to x = 50. `want` is the expected result.
local function case(name, want, setup, options)
  options = options or {}
  local y = rows * GAP - 780
  if not options.from then rows = rows + 1 end
  local c = { name = name, want = want, y = y, options = options, surface = s }
  order[#order + 1] = c
  local from = options.from or { x = -50, y = y }
  c.vehicle = vehicle(options.vehicle or "car", from.x, from.y, options.fuel, options.direction)
  if setup then setup(c, y) end
end

local function start(c)
  if not c.options.own_start then call(c.options.call and "call" or "start", c.vehicle, c.options.target or { x = 50, y = c.y }, c.options.near) end
end

local function setup()
  p = game.players[1]
  call("show_path", p.index, true)
  s = game.create_surface("otto-test", { width = 2000, height = 2000 })
  s.generate_with_lab_tiles = true
  s.request_to_generate_chunks({ 0, 0 }, 26)
  s.force_generate_chunk_requests()

  case("close to enemies", "danger", function(c, y)
    build("small-worm-turret", 0, y - 25, nil, "enemy").disabled_by_script = true
    c.stays = true
  end)
  case("car on open ground", "arrived")
  case("tank on open ground", "arrived", nil, { vehicle = "tank" })
  case("around a wall", "arrived", function(_, y)
    for i = -12, 12 do build("stone-wall", 0, y + i) end
  end)
  case("out of a tight spot in reverse", "arrived", function(_, y)
    for i = -3, 3 do build("stone-wall", -47, y + i) end
    for i = -56, -48 do build("stone-wall", i, y - 3) build("stone-wall", i, y + 3) end
  end)
  case("closed in by walls", "no-route", function(c, y)
    for i = -5, 5 do
      for _, w in pairs({ { -50 + i, y - 5 }, { -50 + i, y + 5 }, { -55, y + i }, { -45, y + i } }) do
        if s.can_place_entity({ name = "stone-wall", position = w, force = "player" }) then
          build("stone-wall", w[1], w[2])
        end
      end
    end
    c.stays = true
  end)
  case("through a gate", "arrived", function(c, y)
    for i = -29, 29 do
      local gate = i >= -2 and i <= 2
      local e = build(gate and "gate" or "stone-wall", 0.5, y + i + 0.5, gate and north or nil)
      if i == 0 then c.gate = e end
    end
    c.tick = function() if c.gate.is_opened() then c.opened = true end end
    c.finish = function() check(c.opened, c.name .. ": the gate opened") end
  end)
  case("wall built in front of it", "arrived", function(c, y)
    c.tick = function()
      if not c.built and c.vehicle.valid and c.vehicle.position.x > -20 then
        c.built = true
        local x = c.vehicle.position.x + 14
        for i = -5, 5 do build("stone-wall", x, y + i) end
      end
    end
    c.finish = function() check(c.built, c.name .. ": the wall was built") end
  end)
  -- The same, but the wall appears at another moment in each of these, because the driver doesn't look at
  -- all of the ground in every tick. They are far from the other strips.
  for i = 0, 11 do
    local y = i * GAP - 780
    case("wall built in front of it, " .. i .. " ticks later", "arrived", function(c)
      c.tick = function()
        local v = c.vehicle
        if c.built or not v.valid or v.position.x < 626 then return end
        c.wait = (c.wait or i) - 1
        if c.wait >= 0 then return end
        c.built, c.speed, c.walls = true, v.speed, {}
        local x = v.position.x + 14
        for k = -5, 5 do c.walls[#c.walls + 1] = build("stone-wall", x, y + k) end
      end
      c.finish = function()
        local whole = c.built and c.vehicle.health == c.vehicle.max_health
        for _, w in pairs(c.walls or {}) do whole = whole and w.valid and w.health == w.max_health end
        check(whole, string.format("%s: it didn't touch the wall (speed %.2f)", c.name, c.speed or 0))
      end
    end, { from = { x = 600, y = y }, target = { x = 700, y = y } })
  end
  case("person who crosses", "arrived", function(c, y)
    c.person = build("character", 0, y - 14)
    c.tick = function()
      local x = c.vehicle.valid and c.vehicle.position.x or 0
      if c.person.valid then
        c.person.walking_state = { walking = x > -12 and c.person.position.y < y + 14, direction = south }
      end
    end
    c.finish = function()
      check(c.person.valid and c.person.health == c.person.max_health, c.name .. ": is not hurt")
    end
  end)
  case("person who stands in the way", "arrived", function(c, y) c.person = build("character", 0, y) end)
  case("called by someone who is in the way", "arrived", function(c, y)
    -- It can't stop on the belts, so the only free place is behind the person.
    c.person = build("character", 40, y)
    for x = 20, 60 do build("stone-wall", x, y - 3) build("stone-wall", x, y + 3) end
    for i = -2, 2 do build("stone-wall", 60, y + i) end
    for x = 20, 38 do
      for i = -2, 1 do build("transport-belt", x, y + i, east) end
    end
    c.options.target = { x = 40, y = y }
    c.options.near = 3.7
    c.finish = function()
      local at = c.vehicle.position
      check(c.person.valid and s.count_entities_filtered({ type = "transport-belt", position = at, radius = 1.5 }) == 0,
        string.format("%s: it is not on the belts (%.1f, %.1f)", c.name, at.x, at.y - y))
      check(near(c.vehicle, 40, y, 10), c.name .. ": it is close to them")
    end
  end)
  case("across belts", "arrived", function(_, y)
    for x = -4, 4, 2 do
      for i = -25, 25 do build("express-transport-belt", x, y + i, x % 4 == 0 and north or south) end
    end
  end)
  case("across rails with a train", "arrived", function(c, y)
    for i = -28, 28, 2 do build("straight-rail", 1, y + i + 1, north) end
    c.train = build("locomotive", 1, y - 22, south)
    c.train.insert({ name = "nuclear-fuel", count = 1 })
    c.tick = function(tick)
      if not c.train.valid then c.early = true return end
      -- Up and down the track without a break for a while.
      local t = c.train.train
      local pos = c.train.position.y - y
      if tick < 900 or math.abs(pos) < 15 then
        if pos > 15 then c.down = false elseif pos < -15 then c.down = true end
        t.speed = (c.train.orientation == 0.5) == (c.down ~= false) and 0.4 or -0.4
        if tick < 900 and c.vehicle.valid and c.vehicle.position.x > -1 then c.early = true end
      else
        t.speed = 0
      end
    end
    c.finish = function() check(not c.early, c.name .. ": it waited") end
  end)
  for _, linked in pairs({ false, true }) do
    -- A train waits at a station close by, and is taken away later. It matters only if its track goes to the crossing.
    case("a train waits on " .. (linked and "the same" or "another") .. " track", "arrived", function(c, y)
      local x = linked and 1 or 31
      for i = -28, 28, 2 do build("straight-rail", 1, y + i + 1, north) end
      if not linked then for i = 8, 28, 2 do build("straight-rail", x, y + i + 1, north) end end
      build("train-stop", x + 2, y + 15, north).backer_name = c.name
      c.train = build("locomotive", x, y + 19, north)
      c.train.insert({ name = "coal", count = 5 })
      local wait = { { type = "time", compare_type = "or", ticks = 999999 } }
      c.train.train.schedule = { current = 1, records = { { station = c.name, wait_conditions = wait } } }
      c.train.train.manual_mode = false
      c.tick = function(tick)
        if not c.train.valid then return end
        if c.vehicle.position.x > -1 then c.crossed = true end
        if tick == 1700 then c.train.destroy() end
      end
      c.finish = function() check((c.crossed or false) ~= linked, c.name .. (linked and ": it waited" or ": it didn't wait")) end
    end)
  end
  case("person right in front of it", "arrived", function(_, y) build("character", -48.4, y) end)
  case("person right behind it", "arrived", function(_, y) build("character", -51.6, y) end)
  case("full speed on a straight road", "arrived", function(c, y)
    local tiles = {}
    for x = -60, 460 do
      for dy = -8, 28 do tiles[#tiles + 1] = { name = "refined-concrete", position = { x, y + dy } } end
    end
    s.set_tiles(tiles, false)
    c.options.target = { x = 450, y = y }
    -- This one drives next to it with full throttle.
    c.other = vehicle("car", -50, y + 20)
    c.max, c.other_max, c.side, c.turned = 0, 0, 0, 0
    c.tick = function()
      local v, o = c.vehicle, c.other
      o.riding_state = {
        acceleration = o.position.x < 350 and defines.riding.acceleration.accelerating or defines.riding.acceleration.braking,
        direction = defines.riding.direction.straight,
      }
      c.max, c.other_max = math.max(c.max, v.speed), math.max(c.other_max, o.speed)
      c.side = math.max(c.side, math.abs(v.position.y - y))
      -- How much it turns in total, in degrees. Nobody can see less than 0.2 degrees.
      local turn = math.abs(v.orientation - (c.heading or v.orientation)) * 360
      if turn > 0.2 then c.turned = c.turned + turn end
      c.heading = v.orientation
    end
    c.finish = function()
      check(near(c.vehicle, 450, y, 2), c.name .. ": it is at the destination")
      check(c.max > c.other_max * 0.97, string.format("%s: %.2f, full throttle is %.2f", c.name, c.max, c.other_max))
      check(c.side < 1 and c.turned < 5,
        string.format("%s: straight (%.2f tiles to the side, turned %.2f degrees)", c.name, c.side, c.turned))
    end
  end)
  -- Cut into parts, a straight route must not have a place where the car twitches. Far from the other strips.
  for i, length in ipairs({ 200, 285, 310 }) do
    local y = -760 + i * GAP
    case("straight for " .. length .. " tiles", "arrived", function(c)
      c.turned = 0
      c.tick = function()
        local o = c.vehicle.orientation
        local turn = math.abs(o - (c.heading or o)) * 360
        if turn > 0.2 then c.turned = c.turned + turn end
        c.heading = o
      end
      c.finish = function()
        check(c.turned < 2, string.format("%s: it doesn't twitch (turned %.2f degrees)", c.name, c.turned))
      end
    end, { from = { x = -800, y = y }, target = { x = -800 + length, y = y } })
  end
  -- Long trips are planned in pieces, while the car drives. Far from the other strips.
  local RAILS_AT = { -679, -479, -277 }
  -- The game's pathfinder finds a way between the two cars, but the planner doesn't.
  local function narrow_ring(x, y)
    for k = -8, 8 do
      for _, w in pairs({ { x + k, y - 9 }, { x + k, y + 9 }, { x + 9, y + k }, math.abs(k) > 3 and { x - 9, y + k } or nil }) do
        build("stone-wall", w[1], w[2])
      end
    end
    for _, k in pairs({ -2.075, 2.075 }) do build("car", x - 8.5, y + 0.5 + k, north) end
  end
  for i, closed in ipairs({ false, true }) do
    local y = -560 + i * 80
    case(closed and "the end of a long way is too narrow" or "a long way gets blocked", closed and "no-route" or "arrived", function(c)
      -- The pieces would end about here, but it must not stop on rails.
      for _, x in pairs(RAILS_AT) do
        for k = -12, 12, 2 do build("straight-rail", x, y + k + 1, north) end
      end
      if closed then narrow_ring(-180, y) end
      c.tick = function()
        local now = call("progress", c.vehicle.unit_number)
        if not now or now.state ~= "drive" then return end
        if not c.built then
          c.built, c.early = true, now.planned == 0
          if not closed then
            for k = -25, 25 do build("stone-wall", -400, y + k) end
          end
        end
      end
      c.finish = function()
        local at = c.vehicle.position
        check(c.early, c.name .. ": it started before all of the way was planned")
        if closed then
          local free = c.vehicle.speed == 0 and at.x > -690 and at.x < -195
          for _, x in pairs(RAILS_AT) do free = free and math.abs(at.x - x) > 3 end
          check(free, string.format("%s: it stopped at a free place on the way (%.1f)", c.name, at.x))
        else
          check(near(c.vehicle, -180, y, 2), c.name .. ": it is at the destination")
        end
      end
    end, { from = { x = -780, y = y }, target = { x = -180, y = y } })
  end
  -- It has planned a part of the way to the second stop when it finds out that it can't get there.
  case("the last stop is left out", "arrived", function(c)
    narrow_ring(-180, -320)
    c.tick = function(tick)
      if tick == 6 then call("add_stop", c.vehicle.unit_number, { x = -180, y = -320 }) end
    end
    c.finish = function() check(near(c.vehicle, -400, -320, 2), c.name .. ": it is at the first one") end
  end, { from = { x = -780, y = -320 }, target = { x = -400, y = -320 } })
  -- It passes the first stop, and then a wall is built in front of it.
  case("blocked after the first stop", "arrived", function(c)
    c.back, c.far = 0, -999
    c.tick = function(tick)
      if tick == 6 then call("add_stop", c.vehicle.unit_number, { x = -180, y = -240 }) end
      local x = c.vehicle.position.x
      if not c.built and x > -590 then
        c.built = true
        for k = -20, 20 do build("stone-wall", -550, -240 + k) end
      end
      c.far = math.max(c.far, x)
      c.back = math.max(c.back, c.far - x)
    end
    c.finish = function()
      check(near(c.vehicle, -180, -240, 2), c.name .. ": it is at the last one")
      check(c.back < 15, string.format("%s: it didn't go back (%.1f tiles)", c.name, c.back))
    end
  end, { from = { x = -780, y = -240 }, target = { x = -600, y = -240 } })
  -- Walls all around the player. The far side is 6 tiles closer to them, but it takes much longer to get there.
  local function ring(y, x1, x2)
    for x = x1, x2 do build("stone-wall", x, y - 12) build("stone-wall", x, y + 12) end
    for i = -11, 11 do build("stone-wall", x1, y + i) build("stone-wall", x2, y + i) end
  end
  for _, name in pairs({ "car", "tank" }) do
    case("called by someone it can't get to, " .. name, "arrived-close", function(c, y)
      ring(y, 10, 34)
      c.options.target, c.options.near = { x = 23, y = y }, 4
      c.finish = function()
        local at = c.vehicle.position
        check(at.x > 3 and at.x < 10 and math.abs(at.y - y) < 8,
          string.format("%s: it stops on the near side (%.1f, %.1f)", c.name, at.x, at.y - y))
      end
    end, { vehicle = name, call = true })
  end
  case("called by someone close to enemies", "arrived-close", function(c, y)
    build("small-worm-turret", 60, y, nil, "enemy").disabled_by_script = true
    c.options.target, c.options.near = { x = 50, y = y }, 4
    c.finish = function()
      local at = c.vehicle.position
      check(at.x > -20 and not near(c.vehicle, 60, y, 45), string.format("%s: it stays away from them (%.1f)", c.name, at.x))
    end
  end, { call = true })
  -- The worm is in the middle, so it has to go around it. This one is far from the other strips.
  case("called from behind enemies", "arrived", function(c)
    build("medium-worm-turret", -500, 0, nil, "enemy").disabled_by_script = true
    c.closest = 999
    c.tick = function()
      local at = c.vehicle.position
      c.closest = math.min(c.closest, math.sqrt((at.x + 500) ^ 2 + at.y ^ 2))
    end
    c.finish = function() check(c.closest > 50, string.format("%s: it stays away from them (%.1f)", c.name, c.closest)) end
  end, { call = true, from = { x = -500, y = -120 }, target = { x = -500, y = 120 }, near = 4 })
  case("called while it is closed in", "no-route", function(c, y)
    ring(y, -58, -42)
    c.options.target, c.options.near, c.stays = { x = 50, y = y }, 4, true
  end, { call = true })
  -- Three stops in a line, and then one behind it. The third one is closed in, so it is left out.
  case("more stops", "arrived", function(c, y)
    ring(y + 14, 20, 40)
    c.options.target = { x = -10, y = y - 5 }
    c.slowest = 9
    c.tick = function(tick)
      local unit = c.vehicle.unit_number
      if tick == 6 then
        for _, stop in ipairs({ { x = 15, y = y - 5 }, { x = 30, y = y + 14 }, { x = 50, y = y - 5 }, { x = -30, y = y - 8 } }) do
          call("add_stop", unit, stop)
        end
      end
      local now = call("progress", unit)
      if not now then return end
      if now.planned > 1 and now.stops == 5 then c.ahead = true end
      if now.stops == 5 and now.state == "drive" then c.before = c.vehicle.position.x end
      c.lines = math.max(c.lines or 0, now.lines)
      local x = c.vehicle.position.x
      if x > -20 and x < 5 and not c.passed then
        c.slowest = math.min(c.slowest, c.vehicle.speed)
        if x > 0 then c.passed = true end
      end
    end
    c.finish = function()
      check(c.ahead, c.name .. ": it planned the next one on the way to the first")
      check(c.slowest > 0.1, string.format("%s: it didn't stop at the first one (%.2f)", c.name, c.slowest))
      check(near(c.vehicle, -30, y - 8, 2), c.name .. ": it is at the last one")
      -- The player wants to see the way, but this is not a trip of theirs.
      check(c.lines == 0, c.name .. ": the way of someone else is not drawn")
    end
  end)
  -- Sand is slow. The straight way is shorter, but there is a road next to it.
  case("a longer way on a road", "arrived", function(c, y)
    local tiles = {}
    for x = -80, 430 do
      for dy = -26, 26 do
        tiles[#tiles + 1] = { name = dy > 12 and dy < 23 and "refined-concrete" or "sand-1", position = { x, y + dy } }
      end
    end
    s.set_tiles(tiles)
    c.options.target = { x = 400, y = y }
    c.on, c.all = 0, 0
    c.tick = function()
      local at = c.vehicle.position
      if at.x > 0 and at.x < 350 then
        c.all = c.all + 1
        if at.y - y > 12 and at.y - y < 23 then c.on = c.on + 1 end
      end
    end
    c.finish = function()
      check(near(c.vehicle, 400, y, 2), c.name .. ": it is at the destination")
      check(c.on > c.all * 0.7, string.format("%s: it used the road (%d of %d ticks)", c.name, c.on, c.all))
    end
  end)
  -- Trees stand along the way, with small gaps between them. It is faster to go around them.
  case("open ground next to trees", "arrived", function(c, y)
    for x = 0, 200, 40 do
      for _, dy in pairs({ -1.3, 1.3 }) do build("tree-01", x, y + dy, nil, "neutral") end
    end
    c.options.target = { x = 250, y = y }
    c.slowest = 9
    c.tick = function()
      local x = c.vehicle.position.x
      if x > 40 and x < 200 then c.slowest = math.min(c.slowest, c.vehicle.speed) end
    end
    c.finish = function()
      check(near(c.vehicle, 250, y, 2), c.name .. ": it is at the destination")
      check(c.slowest > 0.4, string.format("%s: it stays fast (%.2f)", c.name, c.slowest))
    end
  end)
  -- The train goes up and down without a break, and the car has to cross three times.
  case("stops on both sides of the rails", "arrived", function(c, y)
    for i = -28, 28, 2 do build("straight-rail", 1, y + i + 1, north) end
    c.train = build("locomotive", 1, y - 22, south)
    c.train.insert({ name = "nuclear-fuel", count = 1 })
    c.options.target = { x = 9, y = y }
    c.tick = function(tick)
      if tick == 6 then
        for _, stop in ipairs({ { x = -9, y = y + 4 }, { x = 30, y = y } }) do call("add_stop", c.vehicle.unit_number, stop) end
      end
      if not c.train.valid then return end
      local pos = c.train.position.y - y
      if pos > 20 then c.down = false elseif pos < -20 then c.down = true end
      -- Now and then it stays at one end for a while, so that the car can cross.
      local want = (c.train.orientation == 0.5) == (c.down ~= false) and 0.3 or -0.3
      if math.abs(pos) > 20 and tick % 600 > 300 then want = 0 end
      -- It can't get faster than a real one does, because Otto counts on that. It can stop at once.
      local speed = c.train.train.speed
      if want ~= 0 and speed * want < 0 then speed = 0 end
      c.train.train.speed = want == 0 and 0 or math.max(math.min(want, speed + 0.01), speed - 0.01)
    end
    c.finish = function() check(near(c.vehicle, 30, y, 2), c.name .. ": it is at the last one") end
  end)
  -- Two fast cars that come towards each other, or cross each other's way. They are far from the other strips.
  local function road(x1, y1, x2, y2)
    local tiles = {}
    for x = x1, x2 do
      for y = y1, y2 do tiles[#tiles + 1] = { name = "refined-concrete", position = { x, y } } end
    end
    s.set_tiles(tiles, false)
  end
  for i = 0, 2 do
    local y = 260 + i * 40
    road(-820, y - 3, -430, y + 3)
    for _, way in pairs({ 1, -1 }) do
      local middle, half = -625 - i * 4, 176 - i * 4
      case("fast cars head-on " .. i + 1 .. (way > 0 and ", going east" or ", going west"), "arrived", nil, {
        fuel = "nuclear-fuel", direction = way > 0 and east or defines.direction.west,
        from = { x = middle - way * half, y = y }, target = { x = middle + way * (half - 30), y = y },
      })
    end
  end
  road(-820, 397, -430, 403)
  road(-628, 380, -622, 770)
  case("fast cars that cross, going east", "arrived", nil,
    { fuel = "nuclear-fuel", from = { x = -800, y = 400 }, target = { x = -450, y = 400 } })
  case("fast cars that cross, going north", "arrived", nil,
    { fuel = "nuclear-fuel", direction = north, from = { x = -625, y = 575 }, target = { x = -625, y = 385 } })
  -- Someone builds rails across the way of a car, and a train comes. With `second`, there is a track already.
  for i, second in ipairs({ false, false, true }) do
    local y = 420 + i * 60
    case("rails built in front of it " .. i, "arrived", function(c)
      local x = -299
      local function track(at) for k = -18, 18, 2 do build("straight-rail", at, y + k + 1, north) end end
      if second then track(x - 6) end
      c.tick = function(tick)
        local at = c.vehicle.position.x
        if not c.train and at > -380 then
          track(x)
          c.train = build("locomotive", x, y + 18, north)
          c.train.insert({ name = "coal", count = 5 })
          build("train-stop", x + 2, y - 13, north).backer_name = c.name
          local wait = { { type = "time", compare_type = "or", ticks = 999999 } }
          c.train.train.schedule = { current = 1, records = { { station = c.name, wait_conditions = wait } } }
          c.train.train.manual_mode = false
        end
        if not c.train or not c.train.valid then return end
        -- It starts so that they would meet on the rails.
        if at < x - 34 - i * 3 and not c.go then c.train.train.speed = 0 else c.go = true end
        if at > x - 1 then c.crossed = true end
        if tick == 1300 then c.train.destroy() end
      end
      c.finish = function() check(c.go and not c.crossed, c.name .. ": it waited") end
    end, { from = { x = -400, y = y }, target = { x = -240, y = y } })
  end
  -- A field of belts that push it to the side, to the front or to the back. Nothing may push it off its route,
  -- also not while it stands still and plans.
  for i, b in ipairs({
    { "starts on belts to the side", 0, north }, { "starts on belts to the front", 0, east },
    { "starts on belts to the back", 0, defines.direction.west }, { "tank starts on belts", 0, north, "tank" },
    { "slow belts", 0, south, "car", "transport-belt" }, { "goes over belts", -50, north },
    { "wall on belts to the side", -50, north, "car", nil, 14 }, { "wall on belts to the back", -50, defines.direction.west, "car", nil, 14 },
    { "between walls on belts", -50, north, "car", nil, nil, 2.5 },
  }) do
    local x, y = 650, (i - 1) * 60 + 20
    case(b[1], "arrived", function(c)
      for dx = -12, 11 do
        for dy = -20, 19 do
          if not (b[7] and math.abs(dy + 0.5) > b[7]) then build(b[5] or "express-transport-belt", x + dx + 0.5, y + dy + 0.5, b[3]) end
        end
        if b[7] then build("stone-wall", x + dx + 0.5, y - b[7] - 0.5) build("stone-wall", x + dx + 0.5, y + b[7] + 0.5) end
      end
      c.replans = 0
      c.tick = function()
        local now = call("progress", c.vehicle.unit_number)
        if now and now.state == "plan" and c.state == "drive" then c.replans = c.replans + 1 end
        c.state = now and now.state
        if not b[6] or c.built or c.vehicle.position.x < x - 11 then return end
        c.built = true
        for dy = -4, 4 do build("stone-wall", x + b[6] + 0.5, y + dy + 0.5) end
      end
      c.finish = function()
        check(c.replans <= (b[6] and 1 or 0), string.format("%s: it stays on its route (%d new ones)", c.name, c.replans))
      end
    end, { from = { x = x + b[2], y = y }, target = { x = 700, y = y }, vehicle = b[4] })
  end
  -- Someone steps in front of it when it is nearly there, and it has to wait on belts. It must not stay on them.
  case("someone in the way at the end of the belts", "arrived", function(c)
    local y = 620
    -- So thick that there is no place to meet next to them.
    for x = 640, 712 do
      for i = 3, 14 do build("stone-wall", x, y - i) build("stone-wall", x, y + i) end
    end
    for x = 664, 688 do
      for i = -2, 2 do build("transport-belt", x, y + i, east) end
    end
    c.tick = function()
      if not c.person and c.vehicle.position.x > 672 then c.person = build("character", 690, y) end
    end
    c.finish = function()
      local at = c.vehicle.position
      check(c.person and s.count_entities_filtered({ type = "transport-belt", position = at, radius = 1.5 }) == 0,
        string.format("%s: it is not on them (%.1f, %.1f)", c.name, at.x, at.y - y))
    end
  end, { from = { x = 620, y = 620 }, target = { x = 694, y = 620 }, near = 3.7, call = true })
  -- The end of the way is close to belts.
  for i = 0, 1 do
    local y = 260 + i * 25
    case("next to belts " .. i + 1, "arrived", function(c)
      for k = -8, 7 do build("transport-belt", -299.5, y + k + 0.5, south) end
      c.finish = function()
        local at = c.vehicle.position.x
        check(at < -301, string.format("%s: it is not on them (%.2f)", c.name, at))
      end
    end, { from = { x = -380 - i * 0.25, y = y }, target = { x = -299.9 - 1.85, y = y } })
  end
  case("belts built where it wants to stop", "arrived", function(c)
    c.tick = function()
      if c.built or c.vehicle.position.x < -330 then return end
      c.built = true
      for x = -305, -295 do
        for k = -2, 2 do build("transport-belt", x + 0.5, 660.5 + k, east) end
      end
    end
    c.finish = function()
      local at = c.vehicle.position
      check(c.built and near(c.vehicle, -300, 660, 14) and s.count_entities_filtered({
        type = "transport-belt", area = { { at.x - 1, at.y - 1 }, { at.x + 1, at.y + 1 } } }) == 0,
        string.format("%s: it is not on them (%.1f, %.1f)", c.name, at.x, at.y))
    end
  end, { from = { x = -400, y = 660 }, target = { x = -300, y = 660 } })
  -- The game's pathfinder answers in another order, or its path is blocked. These get their paths from the test.
  for i, wide in ipairs({ "later", "none", "found" }) do
    local y = 720 + (i - 1) * 25
    case("the wide way is " .. wide, "arrived", function(c)
      local path = {}
      for x = -395, -300, 5 do
        -- One side of the wall is too close to the worm. The path leads there, between two of the places that
        -- are checked for enemies.
        local aside = wide == "found" and x >= -365 and x <= -355
        path[#path + 1] = { position = { x = x, y = aside and y + 5 or y } }
      end
      if wide == "found" then
        for k = -3, 3 do build("stone-wall", -360, y + k) end
        build("small-worm-turret", -360, y + 52.5, nil, "enemy").disabled_by_script = true
        c.closest = 999
      end
      c.tick = function()
        local now = call("progress", c.vehicle.unit_number)
        if not c.first and now and now.state == "plan" then
          c.first, c.last = call("paths", c.vehicle.unit_number, path, wide)
          c.first = c.first or 0
        end
        local at = c.vehicle.position
        if c.closest then c.closest = math.min(c.closest, math.sqrt((at.x + 360) ^ 2 + (at.y - y - 52.5) ^ 2)) end
      end
      c.finish = function()
        check(c.first == -395 and c.last == -300, string.format("%s: the path starts at the car (%s)", c.name, c.first))
        if c.closest then check(c.closest >= 49, string.format("%s: it stays away from enemies (%.1f)", c.name, c.closest)) end
      end
    end, { from = { x = -400, y = y }, target = { x = -300, y = y } })
  end
  -- Real ground, with trees, rocks, cliffs and water.
  local lab = s
  local ground = game.planets.nauvis.prototype.map_gen_settings
  ground.seed, ground.width, ground.height = 4242424, 640, 640
  s = game.create_surface("otto-nature", ground)
  s.request_to_generate_chunks({ 0, 0 }, 10)
  s.force_generate_chunk_requests()
  for _, e in pairs(s.find_entities_filtered({ force = "enemy" })) do e.destroy() end
  local places = {}
  for i, p in ipairs({ { -200, -150 }, { 150, -200 }, { 200, 150 }, { -100, 200 }, { 0, 0 }, { -220, 60 } }) do
    places[i] = s.find_non_colliding_position("tank", p, 60, 0.5)
  end
  for i, from in ipairs(places) do
    local to = places[i % #places + 1]
    case("real ground, trip " .. i, "arrived", function(c)
      c.options.target = to
      c.way, c.last = 0, from
      c.tick = function()
        local at = c.vehicle.position
        c.way, c.last = c.way + math.sqrt((at.x - c.last.x) ^ 2 + (at.y - c.last.y) ^ 2), at
      end
      c.finish = function()
        check(near(c.vehicle, to.x, to.y, 10), c.name .. ": it is at the destination")
        local direct = math.sqrt((from.x - to.x) ^ 2 + (from.y - to.y) ^ 2)
        check(c.way < direct * 1.6, string.format("%s: %.0f tiles for a distance of %.0f", c.name, c.way, direct))
      end
    end, { vehicle = i % 3 == 0 and "tank" or "car", from = from })
  end
  s = lab
  -- Cars that meet other cars and new rails, on roads of their own.
  s = game.create_surface("otto-cars", { width = 1200, height = 1200 })
  s.generate_with_lab_tiles = true
  s.request_to_generate_chunks({ 0, 0 }, 17)
  s.force_generate_chunk_requests()
  local riding = defines.riding
  local function pedal(car, acceleration) car.riding_state = { acceleration = acceleration, direction = riding.direction.straight } end
  -- As if it had come from far away. The roads here are too short to get that fast.
  local function hurry(c)
    if not c.hurried and c.vehicle.speed > 0.1 then c.hurried, c.vehicle.speed = true, 1 end
  end
  -- One of the two cars gets a new destination right before the crossing, so it slides across while it brakes.
  for i, from in ipairs({ { 24, 119 }, { 19, 116 }, { 39, 125 }, { 29, 122 } }) do
    local x, y = -650 + i * 260, -330
    road(x - 130, y - 3, x + 122, y + 3)
    road(x - 3, y - 142, x + 3, y + 142)
    case("a car gets a new destination before the crossing " .. i, "arrived", function(c)
      c.tick = function()
        hurry(c)
        if c.again or c.vehicle.position.y < y - from[1] then return end
        c.again = true
        call("start", c.vehicle, { x = x, y = y + 130 })
        call("clear", c.vehicle.unit_number)
      end
      c.finish = function() check(c.again, c.name .. ": it got one") end
    end, { fuel = "nuclear-fuel", direction = south, from = { x = x, y = y - 130 }, target = { x = x, y = y + 135 } })
    case("a car comes to that crossing " .. i, "arrived", function(c)
      c.tick = function() hurry(c) end
    end, { fuel = "nuclear-fuel", from = { x = x - from[2], y = y }, target = { x = x + 110, y = y } })
  end
  -- A car that a player drives crosses the way at full speed.
  for i = 0, 3 do
    local x, y = -390 + i * 260, 0
    road(x - 130, y - 3, x + 122, y + 3)
    road(x - 3, y - 142, x + 3, y + 142)
    case("a fast car crosses its way " .. i + 1, "arrived", function(c)
      c.tick = function()
        hurry(c)
        local left = x - c.vehicle.position.x
        if not c.other and left < 75 then
          c.speed = c.vehicle.speed
          c.other = vehicle("car", x, y - 75 / c.speed + i * 5 - 13, "nuclear-fuel", south)
        end
        if not c.other or not c.other.valid then return end
        if c.other.position.y > y + 100 then c.other.destroy() return end
        c.other.speed = 1
        pedal(c.other, riding.acceleration.accelerating)
      end
      c.finish = function() check(c.speed and c.speed > 0.7, string.format("%s: it was fast too (%.2f)", c.name, c.speed or 0)) end
    end, { fuel = "nuclear-fuel", from = { x = x - 118, y = y }, target = { x = x + 110, y = y } })
  end
  -- Nobody stops for a car that drives behind them.
  for i, back in ipairs({ 8, 14, 25 }) do
    local y = 180 + i * 20
    road(-500, y - 3, -80, y + 3)
    case("a player drives " .. back .. " tiles behind it", "arrived", function(c)
      c.other = vehicle("car", -480 - 6, y, "nuclear-fuel")
      c.slowest = 9
      c.tick = function()
        local v, o = c.vehicle, c.other
        if v.position.x > -250 then return pedal(o, riding.acceleration.braking) end
        if v.position.x - o.position.x >= back then c.go = true end
        o.speed = c.go and v.speed or 0
        if v.speed > 0.6 then c.fast = true end
        if c.fast then c.slowest = math.min(c.slowest, v.speed) end
      end
      c.finish = function() check(c.fast and c.slowest > 0.55, string.format("%s: it stays fast (%.2f)", c.name, c.slowest)) end
    end, { fuel = "nuclear-fuel", from = { x = -480, y = y }, target = { x = -90, y = y } })
  end
  for i, older_first in ipairs({ true, false }) do
    local y = 260 + i * 20
    road(-500, y - 3, -80, y + 3)
    local function front()
      case("another trip behind it " .. i, "arrived", function(c)
        c.tick = function(tick) c.time = tick end
        c.finish = function() check(c.time < 1000, string.format("%s: it didn't wait for that one (%d ticks)", c.name, c.time)) end
      end, { fuel = "nuclear-fuel", from = { x = -470, y = y }, target = { x = -90, y = y } })
    end
    if not older_first then front() end
    case("a trip behind another one " .. i, "arrived", nil,
      { fuel = "nuclear-fuel", from = { x = -480, y = y }, target = { x = -110, y = y } })
    if older_first then front() end
  end
  -- A train waits at a station on the new rails. It could start at any time, so the car must not stand on them.
  local function track(x, y) for k = -18, 18, 2 do build("straight-rail", x, y + k + 1, north) end end
  local function waiting_train(c, x, y)
    build("train-stop", x + 2, y + 4, north).backer_name = c.name
    c.train = build("locomotive", x, y + 8, north)
    c.train.insert({ name = "coal", count = 5 })
    local wait = { { type = "time", compare_type = "or", ticks = 999999 } }
    c.train.train.schedule = { current = 1, records = { { station = c.name, wait_conditions = wait } } }
    c.train.train.manual_mode = false
  end
  case("rails built under it", "arrived", function(c)
    local y = 200
    -- The walls keep the car and this person on the way. The car waits, and then the person leaves.
    for k = -1, 1 do build("stone-wall", 24, y + k) end
    for x = 24, 110 do build("stone-wall", x, y - 2) build("stone-wall", x, y + 2) end
    c.tick = function(tick)
      c.time = tick
      local v = c.vehicle
      if not c.person and v.position.x > 65 then c.person = build("character", 95, y) end
      if not c.since and v.position.x > 65 and v.speed == 0 then
        c.x = math.floor(v.position.x / 2) * 2 + 1
        track(c.x, y)
        waiting_train(c, c.x, y)
        c.since = tick
      end
      if c.since and tick == c.since + 30 then c.person.destroy() end
      if tick == 2600 and c.train then c.train.destroy() end
    end
    c.finish = function() check(c.since and c.time < c.since + 500, c.name .. ": it left them") end
  end, { from = { x = 30, y = 200 }, target = { x = 160, y = 200 } })
  for i, gap in ipairs({ 4, 6, 8 }) do
    local y = 220 + i * 50
    case("rails built behind the crossing it is on " .. i, "arrived", function(c)
      track(101, y)
      c.tick = function(tick)
        local v = c.vehicle
        local x = v.position.x
        if not c.train and x > 99 then
          track(101 + gap, y)
          waiting_train(c, 101 + gap, y)
          c.since = tick
        end
        if c.since and v.speed == 0 and x < 101 + gap + 3 and not c.stood then c.stood = x end
        if tick == 2600 then c.train.destroy() end
      end
      c.finish = function()
        check(c.since and not (c.stood and c.stood < 103), string.format("%s: it doesn't wait on the first rails (%.1f)", c.name, c.stood or 0))
      end
    end, { from = { x = 95, y = y }, target = { x = 160, y = y } })
  end
  -- Trees from a real trip. The path of the game's pathfinder goes around them in tight bends, but there is a fast
  -- way next to it.
  local TREES = {
    ["tree-05"] = {
      { -14.62, -8.25 }, { -16.5, -6.5 }, { -14.94, -1.88 }, { -12.5, -1.94 }, { -13.88, 3.75 },
      { -13.25, 4.94 }, { -16.31, 5.31 }, { -15.81, 7.75 }, { -15.56, 8.88 }, { -11.81, 8.62 },
      { -13.62, 9.81 }, { 13.5, -8.31 }, { -9.81, -4.12 }, { 12, -4.75 }, { -9.69, -2.19 }, { -7.94, -2.56 },
      { -3.06, 4.19 }, { -9.88, 5.12 }, { -7.25, 6.31 }, { -10.81, 7.44 }, { -4.31, 8.88 }, { -9.38, 10.19 },
      { 2.25, 9.88 },
    },
    ["dead-dry-hairy-tree"] = {
      { -11.75, 6.12 }, { 6.94, -6.81 }, { 12.88, -3.62 }, { 15.44, -4.75 }, { 11.12, -1.62 }, { 1.75, -1 },
    },
    ["dry-hairy-tree"] = {
      { -6.38, -6 }, { 9.81, -5.69 }, { -3.12, -0.44 }, { -6.69, 4.69 }, { -4.19, 3 },
    },
  }
  local WAY = {
    { -29.5, -1.5 }, { -27.5, 0.5 }, { -16.5, 0.5 }, { -15.5, 1.5 }, { -11.5, 1.5 }, { -10.5, 0.5 },
    { -7.5, 0.5 }, { -5.5, -1.5 }, { -5.5, -2.5 }, { -4.5, -3.5 }, { -1.5, -3.5 }, { -0.5, -2.5 },
    { -0.5, 1.5 }, { 3.5, 1.5 }, { 5.5, -0.5 }, { 7.5, -0.5 }, { 8.5, 0.5 }, { 13.5, 0.5 }, { 15.5, -1.5 },
    { 19.5, -1.5 }, { 20.5, -0.5 }, { 31.5, -0.5 },
  }
  for i, from in ipairs({ 1, 2 }) do
    local x, y = -380, 440 + i * 40
    case("a fast way next to trees " .. i, "arrived", function(c)
      for name, list in pairs(TREES) do
        for _, at in ipairs(list) do build(name, x + at[1], y + at[2], nil, "neutral") end
      end
      local path = {}
      for k = from, #WAY do path[#path + 1] = { position = { x = x + WAY[k][1], y = y + WAY[k][2] } } end
      c.slowest = 9
      c.tick = function()
        local unit, at = c.vehicle.unit_number, c.vehicle.position.x - x
        local now = call("progress", unit)
        if not c.given and now and now.state == "plan" then
          c.given = true
          call("paths", unit, path, "found")
        end
        if at > -10 and at < 12 then c.slowest = math.min(c.slowest, c.vehicle.speed) end
      end
      c.finish = function() check(c.slowest > 0.15, string.format("%s: it stays fast (%.2f)", c.name, c.slowest)) end
    end, { from = { x = x + WAY[from][1], y = y + WAY[from][2] }, target = { x = x + WAY[#WAY][1], y = y + WAY[#WAY][2] } })
  end
  -- It gets another destination while it drives.
  for i, d in ipairs({
    { "farther ahead", 60, 0 }, { "to the side", 10, 90 }, { "behind it", -110, 10 }, { "close in front of it", 12, 0 },
    { "twice", 20, 80 }, { "where it can't go", 60, 20 }, { "on rails", 40, 60 },
  }) do
    local x, y = 250, -560 + i * 130
    local closed = d[1] == "where it can't go"
    case("new destination " .. d[1], closed and "no-route" or "arrived", function(c)
      c.to = { x = x + d[2], y = y + d[3] }
      if closed then
        for k = -13, 13 do
          for _, w in pairs({ { k, -13 }, { k, 13 }, { -13, k }, { 13, k } }) do
            local at = { c.to.x + w[1], c.to.y + w[2] }
            if s.can_place_entity({ name = "stone-wall", position = at }) then build("stone-wall", at[1], at[2]) end
          end
        end
      elseif d[1] == "on rails" then
        for _, rx in pairs({ x + 5, x + 13, x + 21 }) do
          for k = -24, 24, 2 do build("straight-rail", rx, y + k + 1, north) end
        end
      end
      c.slowest, c.options.own_start = 9, true
      c.tick = function(tick)
        c.time = tick
        local v = c.vehicle
        -- Most of the others are done by then, so planning doesn't take longer than usual.
        if tick == 2000 + i * 40 then call("start", v, c.options.target) end
        if not c.given and v.position.x > x then
          c.given, c.speed = tick, v.speed
          call("redirect", v, d[1] == "twice" and { x = x + 90, y = y - 40 } or c.to)
        elseif d[1] == "twice" and not c.again and c.given and tick > c.given + 25 then
          c.again = true
          call("redirect", v, c.to)
        elseif c.given and not near(v, c.to.x, c.to.y, d[1] == "close in front of it" and 4 or 15) then
          c.slowest = math.min(c.slowest, math.abs(v.speed))
          if v.speed == 0 then c.stood = (c.stood or 0) + 1 end
        end
      end
      c.finish = function()
        local at = c.vehicle.position
        say(string.format("%s: %d ticks from the new destination on, slowest %.2f, stood %d", c.name, c.time - (c.given or 0), c.slowest, c.stood or 0))
        if closed then
          check(c.vehicle.speed == 0 and at.x < x + 90, string.format("%s: it stops on the way (%.1f, %.1f)", c.name, at.x - x, at.y - y))
        else check(near(c.vehicle, c.to.x, c.to.y, 2), c.name .. ": it is at the new one") end
        if d[1] == "farther ahead" then check(c.slowest > 0.1, string.format("%s: it drives on (%.2f)", c.name, c.slowest)) end
      end
    end, { from = { x = x - 70, y = y }, target = { x = x + 130, y = y } })
  end
  -- It starts right in front of a tight bend. With rocket fuel, one tick of full power is already too fast for
  -- it, but one tick of braking stops the car. The other two just have to work too.
  for i, fuel in ipairs({ "coal", "rocket-fuel", "nuclear-fuel" }) do
    local y = 420 + i * 30
    case("tight bend with " .. fuel, "arrived", function(c)
      for x = 0, 4 do build("stone-wall", x, y - 7) build("stone-wall", x, y + 3) end
      for k = -6, 2 do
        build("stone-wall", 0, y + k)
        if k > -4 then build("stone-wall", 4, y + k) end
      end
      c.stood = 0
      c.tick = function(tick)
        c.time = tick
        local v = c.vehicle
        -- It can stop now and then to change its direction, but not again and again.
        if v.speed == 0 and c.moving then c.stood = c.stood + 1 end
        c.moving = v.speed ~= 0
      end
      c.finish = function()
        check(c.stood < 8, string.format("%s: it doesn't stop all the time (%d times in %d ticks)", c.name, c.stood, c.time))
      end
    end, { fuel = fuel, direction = north, from = { x = 2, y = y - 1.5 }, target = { x = 40, y = y - 5 } })
  end
  -- More about new destinations and belts, on a surface of their own. Most of the other cases are done when these start.
  s = game.create_surface("otto-new", { width = 800, height = 1000 })
  s.generate_with_lab_tiles = true
  s.request_to_generate_chunks({ 0, 0 }, 16)
  s.force_generate_chunk_requests()
  -- It brakes for a wall, and there are only belts in front of that. It must not forget the wall.
  for i = 1, 6 do
    local y = -480 + i * 40
    case("new destination in front of a wall " .. i, "arrived", function(c)
      for dx = -20, 3 do
        for dy = -15, 14 do build("express-transport-belt", dx + 0.5, y + dy + 0.5, north) end
      end
      c.options.own_start = true
      c.tick = function(tick)
        local v = c.vehicle
        if tick == 2100 + i * 20 then call("start", v, c.options.target) end
        if not c.built and v.position.x > -55 then
          c.built = true
          for k = -4, 4 do build("stone-wall", 4.5, y + k + 0.5) end
        end
        local now = c.built and not c.given and call("info", v.unit_number)
        if not now or not now.wall then return end
        c.seen = (c.seen or 0) + 1
        if c.seen < i * 2 then return end
        c.given = true
        call("redirect", v, { x = 70, y = y + 3 })
        local after = call("info", v.unit_number)
        c.kept = after.n < now.n and (now.wall > after.n or after.wall == now.wall)
      end
      c.finish = function() check(c.kept, c.name .. ": it still knows about the wall") end
    end, { fuel = "nuclear-fuel", from = { x = -80, y = y }, target = { x = 80, y = y } })
  end
  -- If the new destination is ahead, it goes a bit further on the old route, so that it can plan without slowing down
  -- a lot. If it is behind, that would be a detour.
  for i, d in ipairs({ { "ahead", 380, 20 }, { "a little ahead", -130, 10 }, { "behind", -380, 20 } }) do
    local y = 220 + i * 60
    case("another destination " .. d[1], "arrived", function(c)
      c.options.own_start, c.slowest = true, 9
      c.tick = function(tick)
        local v = c.vehicle
        if tick == 2100 + i * 120 then call("start", v, c.options.target) end
        if not c.given and v.position.x > -220 then
          c.given, c.speed = tick, v.speed
          c.kept = call("redirect", v, { x = d[2], y = y + d[3] })
          c.at = call("info", v.unit_number).x - v.position.x
        end
        if c.given and tick < c.given + 90 then c.slowest = math.min(c.slowest, v.speed) end
      end
      c.finish = function()
        local text = string.format("(%.1f tiles, from %.2f to %.2f)", c.at, c.speed, c.slowest)
        if i == 1 then
          check(c.kept and c.at > 80 and c.slowest > c.speed * 0.75, c.name .. ": it goes on without slowing down a lot " .. text)
        else
          check(c.kept and c.at < 78, c.name .. ": it doesn't go far on the old route " .. text)
        end
      end
    end, { fuel = "rocket-fuel", from = { x = -380, y = y }, target = { x = 380, y = y } })
  end
  -- There are belts everywhere ahead, and the new destination is behind it. It must not drive to their end first.
  case("new destination on a long way of belts", "arrived", function(c)
    local y = -180
    for x = -360, 360 do build("stone-wall", x + 0.5, y - 8.5) build("stone-wall", x + 0.5, y + 8.5) end
    for k = -8, 7 do build("stone-wall", -359.5, y + k + 0.5) build("stone-wall", 360.5, y + k + 0.5) end
    for x = -280, 280 do
      for k = -8, 7 do build("transport-belt", x + 0.5, y + k + 0.5, east) end
    end
    c.options.own_start, c.far = true, -999
    c.tick = function(tick)
      local v = c.vehicle
      if tick == 2100 then call("start", v, c.options.target) end
      if not c.given and v.position.x > -150 then
        c.given = v.position.x
        if not call("redirect", v, { x = -340, y = y }) then call("start", v, { x = -340, y = y }) call("clear", v.unit_number) end
      end
      c.far = math.max(c.far, v.position.x)
    end
    c.finish = function()
      check(near(c.vehicle, -340, y, 2), c.name .. ": it is at the new one")
      check(c.far - c.given < 60, string.format("%s: it turns around soon (after %.0f tiles)", c.name, c.far - c.given))
    end
  end, { from = { x = -340, y = -180 }, target = { x = 340, y = -180 } })
  -- The shorter route can't end on rails, also while it waits for a train there, and not on belts if there is a
  -- better place close to them.
  for i = 1, 8 do
    local y, rails = -140 + i * 40, i <= 4
    case("new destination next to " .. (rails and "rails " or "belts ") .. i, "arrived", function(c)
      if rails then
        for k = -14, 14, 2 do build("straight-rail", 25, y + k + 1, north) end
        c.train = build("locomotive", 25, y - 10, south)
        c.train.insert({ name = "coal", count = 1 })
      else
        for x = 0, 60, 12 do
          for k = -14, 13 do build("transport-belt", x + 0.5, y + k + 0.5, north) build("transport-belt", x + 1.5, y + k + 0.5, north) end
        end
      end
      c.options.own_start, c.seen = true, 0
      c.tick = function(tick)
        local v = c.vehicle
        if tick == 2100 + i * 20 then call("start", v, c.options.target) end
        -- It rolls a little all the time, so the car has to wait for it.
        if rails and c.train.valid then
          c.train.train.speed = tick % 2 == 0 and 0.02 or -0.02
          if c.given and tick > c.given + 60 then c.train.destroy() end
        end
        if c.given then return end
        local now = call("info", v.unit_number)
        if rails and now and now.why == "train" then c.seen = c.seen + 1 end
        if rails and c.seen < i * 4 or not rails and v.position.x < (i - 4) * 3 then return end
        c.given = tick
        call("redirect", v, { x = 60, y = y + 12 })
        now = call("info", v.unit_number)
        c.at = now.x - v.position.x
        c.free = s.count_entities_filtered({ type = rails and "straight-rail" or "transport-belt",
          area = { { now.x - 1, now.y - 1 }, { now.x + 1, now.y + 1 } } }) == 0
      end
      c.finish = function()
        check(c.free and c.at < 40, string.format("%s: it can stop next to them (%.1f tiles ahead)", c.name, c.at or 0))
      end
    end, { from = { x = -60, y = y }, target = { x = 90, y = y } })
  end
  -- With roads around, it can look for a faster way. While it only has a short route left, that must not take long.
  case("new destination near roads", "arrived", function(c)
    local y, tiles = 220, {}
    for x = -200, 200 do
      for k = 0, 7 do tiles[#tiles + 1] = { name = "concrete", position = { x, y + k } } end
    end
    s.set_tiles(tiles)
    c.options.own_start = true
    c.tick = function(tick)
      local v = c.vehicle
      if tick == 2100 then call("start", v, c.options.target) end
      if not c.given and v.position.x > -100 then
        c.given = true
        call("redirect", v, { x = 100, y = y + 30 })
      elseif c.given and not c.places then
        local now = call("info", v.unit_number)
        c.places = now and now.places
      end
    end
    c.finish = function()
      check(c.places and c.places < 10, string.format("%s: it doesn't search for long (%d)", c.name, c.places or 0))
    end
  end, { from = { x = -180, y = 224 }, target = { x = 180, y = 224 } })
  -- Belts are built under it while it stands and plans, or there are belts in all directions under it.
  for i, mixed in ipairs({ false, false, false, true, true }) do
    local x, y = -300 + i * 100, 300
    case((mixed and "starts on mixed belts " or "belts built under it ") .. i, "arrived", function(c)
      local function belts()
        for dx = -6, 5 do
          for dy = -9, 8 do
            build("express-transport-belt", x + dx + 0.5, y + dy + 0.5, mixed and math.floor(dx / (i - 3)) % 2 == math.floor(dy / (i - 3)) % 2 and east or north)
          end
        end
      end
      if mixed then belts() end
      c.slid, c.options.own_start = 0, true
      c.tick = function(tick)
        local v = c.vehicle
        if tick < 2100 and mixed then v.teleport({ x, y }) end
        if tick == 2100 then call("start", v, c.options.target) end
        if tick < 2102 then return end
        local now = call("progress", v.unit_number)
        if not now or now.state ~= "plan" then return end
        if not c.at then
          c.at = v.position
          if not mixed then belts() end
        end
        c.slid = math.max(c.slid, math.abs(v.position.x - c.at.x), math.abs(v.position.y - c.at.y))
      end
      c.finish = function() check(c.at and c.slid < 0.3, string.format("%s: it stays there while it plans (%.2f)", c.name, c.slid)) end
    end, { from = { x = x, y = y }, target = { x = x, y = y + 60 } })
  end
  -- It is put back after a push, but not if something else has moved it, and not into a new wall.
  for dx = -6, 5 do
    for dy = -6, 5 do build("transport-belt", dx + 0.5, 400 + dy + 0.5, north) end
  end
  do
    local y = 393.5 + 1.09
    for dx = -6, 5 do build("transport-belt", dx + 0.5, 393.5, north) end
    local v = vehicle("car", 0, 400)
    local _, back = call("undo", v, 0, 0.09)
    check(math.abs(back - 0.09) < 0.01, string.format("a push of a belt is undone (%.2f)", back))
    v.teleport({ 0, 400 })
    _, back = call("undo", v, 0, 1)
    check(back == 0, string.format("a bigger move is not undone (%.2f)", back))
    s.find_entity("transport-belt", { 0.5, 393.5 }).destroy()
    v.teleport({ 0.5, y })
    _, back = call("undo", v, 0, -0.09, { 0.5, 393.5 })
    check(s.count_entities_filtered({ name = "stone-wall", position = { 0.5, 393.5 } }) == 1 and back == 0,
      string.format("it is not put into a wall (%.2f)", back))
    v.destroy()
  end
  s = lab
  case("no fuel", "stuck", nil, { fuel = false })
  case("called by the player", "arrived", function(c, y)
    p.teleport({ 30, y }, s)
    if not p.character then
      p.set_controller({ type = defines.controllers.character, character = build("character", 30, y) })
    end
    c.options.own_start = true
    c.finish = function()
      local d = math.sqrt((c.vehicle.position.x - 30) ^ 2 + (c.vehicle.position.y - y) ^ 2)
      check(d > 1.5 and d < 7, c.name .. string.format(": it stops next to the player (%.1f tiles)", d))
    end
  end)
end

-- After the others: the same player gets in, is driven somewhere, and takes over.
local function player_steps(tick)
  local c = order[#order]
  if tick == 10 then
    call("summon", p.index)
    check(p.is_shortcut_toggled("otto-summon"), "the button is lit when it is called")
  elseif tick == 100 then
    -- Calling again calls it off. The car that someone else drove last stays where it is.
    call("summon", p.index)
    check(call("result", c.vehicle.unit_number) == "cancelled", "calling again calls it off")
    check(not p.is_shortcut_toggled("otto-summon"), "then the button is not lit")
    call("drove", 99, c.vehicle)
    call("clear", c.vehicle.unit_number)
  elseif tick == 101 then
    call("summon", p.index)
    check(not call("busy", c.vehicle.unit_number), "it doesn't take the car of another player")
    call("summon", p.index)
    call("drove", 99, nil)
    call("drove", p.index, c.vehicle)
    call("clear", c.vehicle.unit_number)
    c.free = true
    call("summon", p.index)
  elseif c.done and not c.phase and s.count_entities_filtered({ name = "car", position = p.position, radius = 8 }) > 0 then
    c.phase, c.at = 1, tick
    c.vehicle.set_driver(p)
    call("drive_to", p.index, { x = -50, y = c.y })
    call("clear", c.vehicle.unit_number)
  elseif c.phase == 1 and call("result", c.vehicle.unit_number) then
    c.phase = 2
    check(call("result", c.vehicle.unit_number) == "arrived" and near(c.vehicle, -50, c.y, 2),
      "drives with the player inside")
    check(p.character ~= nil and c.vehicle.get_driver() ~= nil, "the player is still in the car")
    call("clear", c.vehicle.unit_number)
    call("export", p.index)
    call("drive_to", p.index, { x = 50, y = c.y })
  elseif c.phase == 2 and c.vehicle.speed > 0.2 then
    c.phase = 3
    check_seen(c.vehicle, "only the player sees the way of their own trip")
    local unit = c.vehicle.unit_number
    call("guide", unit, { { position = { x = -50, y = c.y } }, { position = { x = 50, y = c.y } } })
    call("setting_changed")
    check(call("progress", unit).rough > 0, "the rough way stays when someone changes the setting")
    call("add_stop", unit, { x = 40, y = c.y })
    check(call("progress", unit).rough > 0, "the rough way stays when there is a new stop")
    call("show_path", p.index, false)
    local saved = call("exported")
    check(saved and not saved.called and saved.driven > 0 and saved.routes > 0 and saved.chunks > 0, "saves the last trip to a file")
    call("take_over", p.index)
    check(call("result", c.vehicle.unit_number) == "taken", "a driving key ends the trip")
    call("clear", c.vehicle.unit_number)
    call("drive_to", p.index, { x = 50, y = c.y })
    c.at = tick
  elseif c.phase == 3 and tick > c.at + 200 and c.vehicle.speed > 0.2 then
    c.phase, c.at = 4, tick
    check(call("progress", c.vehicle.unit_number).lines == 0, "the player doesn't see it with the setting off")
    c.vehicle.set_driver(nil)
  elseif c.phase == 4 and tick > c.at + 120 then
    c.phase = 5
    check(c.vehicle.speed == 0, "it stops when the driver gets out")
    p.teleport({ -80, c.y + 20 })
    c.at = tick
    call("clear", c.vehicle.unit_number)
    call("summon", p.index)
  elseif c.phase == 5 and tick > c.at + 60 and math.abs(c.vehicle.speed) > 0.05 then
    call("export", p.index)
    c.vehicle.set_driver(p)
    c.phase, c.at = 6, tick
  elseif c.phase == 6 and tick > c.at + 2 then
    c.phase = 7
    check(call("result", c.vehicle.unit_number) == "ended", "getting in ends the trip")
  elseif c.phase == 7 and tick > c.at + 60 then
    c.phase = 8
    local saved = call("exported")
    check(saved and saved.called and saved.driven > 0 and saved.last == "end", "saves the trip of a called car")
    -- Now someone else starts a trip, and then the player takes the wheel while a passenger stays inside.
    c.vehicle.set_driver(nil)
    c.vehicle.set_passenger(build("character", p.position.x, p.position.y + 3))
    call("show_path", p.index, true)
    call("clear", c.vehicle.unit_number)
    call("start", c.vehicle, { x = 150, y = c.y })
    p.teleport({ -80, c.y + 20 }) -- out of its way
  elseif c.phase == 8 then
    local unit = c.vehicle.unit_number
    local now = call("progress", unit)
    -- Not while it still plans, because a new route removes the rough way.
    if not now or now.state ~= "drive" or now.planned < now.stops then return end
    c.phase, c.at = 9, tick
    call("guide", unit, { { position = { x = -50, y = c.y } }, { position = { x = 50, y = c.y } } })
    check(call("progress", unit).lines == 0, "the player doesn't see the way of a trip that someone else started")
    c.vehicle.set_driver(p)
  elseif c.phase == 9 and tick > c.at + 2 then
    c.phase, c.at = 10, tick
    local unit = c.vehicle.unit_number
    check_seen(c.vehicle, "a new driver sees the way")
    local now = call("progress", unit)
    check(now and now.rough > 0, "a new driver sees the rough way too")
    check(call("same_trip", 0, p.index), "it is the last trip of the old and the new driver")
    call("take_over", p.index)
    check(call("said", p.index) == "taken", "a new driver gets the messages")
    call("export", p.index)
    call("drive_to", p.index, { x = 150, y = c.y })
  elseif c.phase == 10 and tick > c.at + 60 then
    c.phase = 11
    local saved = call("exported")
    check(saved and not saved.called and saved.driven > 0 and saved.last == "end", "a new driver can save the trip")
    -- Another destination while it drives: it is still the same trip.
    call("clear", c.vehicle.unit_number)
    local before = c.vehicle.speed
    call("drive_to", p.index, { x = 150, y = c.y - 300 })
    call("drive_to", p.index, { x = 150, y = c.y - 5 })
    local now = call("progress", c.vehicle.unit_number)
    check(before > 0.05 and not call("result", c.vehicle.unit_number) and now.state == "drive" and now.stops == 1,
      string.format("the player picks another destination, and it drives on (%.2f)", before))
    check(call("said", p.index) == "planning", "the player gets a message about the new destination")
    -- It saves this one while it still gets longer.
    call("add_stop", c.vehicle.unit_number, { x = 300, y = c.y })
    call("export", p.index)
    c.at = tick
  elseif c.phase == 11 then
    local now = call("progress", c.vehicle.unit_number)
    if now and now.stops == 2 then return end
    c.phase = 12
    check(now and now.circles == 2, "a stop that it has passed is not drawn any more")
    local saved = call("exported")
    check(saved and saved.covered, "the file has the ground under all of the trip")
    check(call("has_ground", 150, c.y - 300), "the file has the ground at a destination that it never planned a way to")
    c.vehicle.set_driver(nil)
    check(c.vehicle.get_passenger() ~= nil, "the passenger is still in the car")
    call("clear", c.vehicle.unit_number)
    c.at = tick
  elseif c.phase == 12 and tick > c.at + 150 then
    c.phase, c.at = 13, tick
    check(c.vehicle.speed == 0 and not call("busy", c.vehicle.unit_number), "it stops when only a passenger is left")
    c.vehicle.set_passenger(nil)
    -- The player calls another car, and gets into this one.
    c.second = vehicle("car", -50, c.y + 20)
    call("drove", p.index, c.second)
    call("summon", p.index)
    check(call("busy", c.second.unit_number), "the other car comes")
    c.vehicle.set_driver(p)
  elseif c.phase == 13 and tick > c.at + 5 then
    c.phase = 14
    call("summon", p.index)
    check(call("result", c.second.unit_number) == "cancelled" and not p.is_shortcut_toggled("otto-summon"),
      "the call can be called off from inside another car")
    check(call("removed", c.second, 98), "nobody has the car of a player who is gone for good")
    check(call("late_path", vehicle("car", -50, c.y + 40)), "a path that comes after the car is gone changes nothing")
  end
  return c.phase == 14
end

script.on_event(defines.events.on_entity_damaged, function(e)
  damaged[#damaged + 1] = e.entity.name .. " at y = " .. math.floor(e.entity.position.y)
end)

local first, finished
script.on_event(defines.events.on_tick, function(e)
  if finished then return end
  first = first or e.tick
  local tick = e.tick - first
  local good, err = pcall(function()
    if tick == 1 then setup() end
    if tick < 5 then return end
    local open, lab = 0, s
    for _, c in ipairs(order) do
      s = c.surface -- what it builds has to be on the same one
      if tick == 5 then start(c) end
      if c.tick and not c.done and c.vehicle.valid then c.tick(tick) end
      local result = c.vehicle.valid and call("result", c.vehicle.unit_number)
      if c == order[#order] and not c.free then result = nil end
      if result and not c.done then
        c.done = true
        check(result == c.want, c.name .. ": " .. result .. (result == c.want and "" or ", want " .. c.want)
          .. " after " .. tick .. " ticks")
        if c.want == "arrived" and not c.options.own_start and not c.options.target then
          check(near(c.vehicle, 50, c.y, 2), c.name .. ": it is at the destination")
        end
        if c.stays then check(near(c.vehicle, -50, c.y, 0.1), c.name .. ": it did not move") end
        if c.finish then c.finish() end
      end
      if not c.done then open = open + 1 end
    end
    s = lab
    local player_done = player_steps(tick)
    if (open == 0 and player_done) or tick > LIMIT then
      finished = true
      for _, c in ipairs(order) do if not c.done then check(false, c.name .. ": no result") end end
      check(player_done, "all steps with the player are done")
      local late = call("late")
      check(late == 0, string.format("no planning is thrown away when it was done in time (%d times)", late))
      check(#damaged == 0, "nothing was damaged" .. (damaged[1] and " (" .. table.concat(damaged, ", ") .. ")" or ""))
      say(ok and "RESULT PASS" or "RESULT FAIL")
    end
  end)
  if not good then
    finished = true
    check(false, "error: " .. tostring(err))
    say("RESULT FAIL")
  end
end)
