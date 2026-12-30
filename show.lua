-- Draws the route of a trip for the player it belongs to, if they turned that on in the mod settings, on
-- the ground and on the map. Nobody else sees it.
-- Red is slow and green is fast, blue is reverse. A thin white line is the rough way that the planner
-- is working on. The lines are kept in the trip, so that they can be removed again.
local show = {}

local WHITE = { 0.7, 0.7, 0.7, 0.7 }
local BLUE = { 0.3, 0.6, 1 }
local LEVELS = 5 -- different colors between red and green

-- The player who sees the lines of this trip, as a list for the game. It is nil if nobody does: an empty
-- list would show the lines to everyone.
local function viewers(trip)
  local player = trip.player and game.get_player(trip.player)
  if player and settings.get_player_settings(player)["otto-show-path"].value then return { player } end
end

local function remove(list)
  for _, object in pairs(list or {}) do
    if object.valid then object.destroy() end
  end
end

local function line(list, trip, players, from, to, color, width)
  for _, mode in pairs({ "game", "chart" }) do
    list[#list + 1] = rendering.draw_line({
      color = color, width = width, from = { from.x, from.y }, to = { to.x, to.y },
      surface = trip.map.surface, players = players, render_mode = mode,
    })
  end
end

function show.clear(trip)
  remove(trip.lines)
  remove(trip.guide_lines)
  trip.lines, trip.guide_lines, trip.guide = nil, nil, nil
end

-- The rough way, a list of positions like the ones from the game's pathfinder.
function show.guide(trip, path)
  remove(trip.guide_lines)
  trip.guide_lines, trip.guide = nil, path
  local players = viewers(trip)
  if not players then return end
  local list, last = {}, nil
  for i, p in ipairs(path) do
    p = p.position
    if last and (i == #path or (p.x - last.x) ^ 2 + (p.y - last.y) ^ 2 > 16) then
      line(list, trip, players, last, p, WHITE, 1)
      last = p
    end
    last = last or p
  end
  trip.guide_lines = list
end

-- The route from here on, and the places it goes to.
function show.route(trip)
  show.clear(trip)
  local players = viewers(trip)
  if not players then return end
  local list = {}
  for _, place in ipairs(trip.stops) do
    for _, mode in pairs({ "game", "chart" }) do
      list[#list + 1] = rendering.draw_circle({
        color = BLUE, radius = 1, width = 3, target = { place.x, place.y },
        surface = trip.map.surface, players = players, render_mode = mode,
      })
    end
  end
  local route = trip.route
  if route then
    local function level(p)
      return p.dir < 0 and -1 or math.min(math.floor(p.v / trip.physics.top * LEVELS), LEVELS - 1)
    end
    -- One line for each part that is nearly straight and has one color.
    local from = trip.at
    for i = from + 1, #route do
      local p, q = route[from], route[i]
      if i == #route or level(q) ~= level(p) or math.abs(q.a - p.a) > 0.1 then
        local k = level(p)
        local fast = k / (LEVELS - 1)
        line(list, trip, players, p, q, k < 0 and BLUE or { math.min(2 - fast * 2, 1), math.min(fast * 2, 1), 0 }, 3)
        from = i
      end
    end
  end
  trip.lines = list
end

-- Draws the same again, for example for another player. A new route removes the rough way, this keeps it.
function show.again(trip)
  local guide = trip.guide
  show.route(trip)
  if guide then show.guide(trip, guide) end
end

return show
