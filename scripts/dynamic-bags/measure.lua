-- Measures the inside of an open trunk with lines that end on the car
local M = {}

-- A bag that lies: its long side is its x
local LONG, WIDE, HIGH = 0.66, 0.36, 0.27
local ORIGIN = 0.12  -- from the floor to its middle
local STEP = 0.11  -- between the lines
local HALF_X, HALF_Y = 0.95, 1.3  -- how far from the middle the sides are looked for
local UP = 0.32  -- the lines down begin this far above the floor's bone
local SINK, UNEVEN = 0.05, 0.05  -- what is allowed under one bag
local SUPPORT = 0.75  -- how much of a bag has to lie on something
local LOADS = 1.0  -- no floor is higher than this over the ground
local SOFT = 0.03  -- a bag's ends are round: this much of them lies on nothing
local LID, LID_UP = 0.13, 0.12
local GAP = 0.02  -- between two bags, and to the sides
local MOST = 10  -- the game has no trunk with more places
M.HIGH, M.ORIGIN = HIGH, ORIGIN

local function sorted(list) table.sort(list) return list end

-- cast(from, to) -> the first place on the car between two places in it
local Trunk = {}
Trunk.__index = Trunk

function M.start(cast, bones)
  local t = setmetatable({cast = cast, bones = bones, lines = 0}, Trunk)
  t.work = coroutine.create(function() return t:measure() end)
  return t
end

-- Does up to `lines` more lines
function Trunk:step(lines)
  self.left = lines
  while not self.done and self.left > 0 do
    local ok, result = coroutine.resume(self.work)
    if not ok then self.why, self.places = "error: " .. tostring(result), {} end
    if coroutine.status(self.work) == "dead" then self.done = true end
  end
  return self.done == true
end

function Trunk:line(a, b)
  if self.left <= 0 then coroutine.yield() end
  self.left, self.lines = self.left - 1, self.lines + 1
  return self.cast(a, b)
end

function Trunk:down(x, y, z, deep)
  local hit = self:line({x = x, y = y, z = z}, {x = x, y = y, z = z - (deep or 0.75)})
  return hit and hit.z
end

function Trunk:unclear(why)
  self.places, self.why = {}, why
end

-- Whether the hinge is that of a lid that closes over the bags
function Trunk:lidOver(z)
  local h, back = self.bones.hinge, self.bones.back
  return h ~= nil and h.z > z + 0.2 and math.abs(h.x) < 0.4 and (not back or math.abs(back.y) - math.abs(h.y) > 0.3)
end

-- Where the floor is: height, and a place on it to look round from
function Trunk:findFloor()
  local c, h = self.bones.cargo, self.bones.hinge
  if c then
    local found = {}
    for _, x in ipairs{0.0, 0.2, -0.2} do
      for _, y in ipairs{0.0, 0.15, -0.15} do found[#found + 1] = self:down(c.x + x, c.y + y, c.z + UP) end
    end
    if #found < 5 then return nil, "no floor where the car has its trunk (" .. #found .. " of 9 lines)" end
    local z = sorted(found)[(#found + 1) // 2]
    if math.abs(z - c.z) > 0.12 then return nil, string.format("the floor is at %.2f, but the car says %.2f", z, c.z) end
    return z, c.x, c.y
  end
  -- From under the hinge, or from above where there is no lid
  local back = self.bones.back
  if not back then return nil, "the car has no trunk that can be found" end
  local top, dir = math.min(self:lidOver(back.z) and h.z - 0.06 or 1e9, back.z + LOADS), back.y < 0 and 1 or -1
  local found, at = {}, {}
  for i = 1, 8 do
    local y = back.y + dir * (0.15 + i * 0.1)
    for _, x in ipairs{0.0, 0.25, -0.25} do
      local z = self:down(x, y, top, top - back.z + 0.3)
      if z then found[#found + 1], at[#at + 1] = z, {z = z, y = y} end
    end
  end
  local best, most
  for _, z in ipairs(found) do
    local n = 0
    for _, other in ipairs(found) do if math.abs(other - z) < 0.03 then n = n + 1 end end
    if not most or n > most then best, most = z, n end
  end
  if not best or most < 12 then return nil, "the lines don't agree on a floor (" .. (most or 0) .. " of 24)" end
  local y, n = 0, 0
  for _, a in ipairs(at) do if math.abs(a.z - best) < 0.03 then y, n = y + a.y, n + 1 end end
  return best, 0.0, y / n
end

function Trunk:measure()
  local floor, x0, y0 = self:findFloor()
  if not floor then return self:unclear(x0) end
  self.floor = floor
  local hinge = self.bones.hinge
  -- The sides, at two heights
  local function side(dx, dy, far)
    local best = far
    for _, up in ipairs{0.1, 0.2} do
      local a = {x = x0, y = y0, z = floor + up}
      local hit = self:line(a, {x = a.x + dx * far, y = a.y + dy * far, z = a.z})
      local d = hit and math.abs(dx ~= 0 and hit.x - a.x or hit.y - a.y)
      if d and d > 0.05 and d < best then best = d end
    end
    return best
  end
  -- Both sides of a car are the same
  local half = math.min(side(-1, 0, HALF_X), side(1, 0, HALF_X))
  local left, right = x0 - half, x0 + half
  local low, high = y0 - side(0, -1, HALF_Y), y0 + side(0, 1, HALF_Y)
  -- An open lid leaves nothing at the bumper to end on
  local back = self.bones.back
  if back and back.y < 0 then low = math.max(low, back.y + LID) elseif back then high = math.min(high, back.y - LID) end
  self.left_, self.right_, self.low, self.high = left, right, low, high
  if right - left < WIDE or high - low < WIDE then return self:unclear(string.format("it is only %.2f by %.2f m", right - left, high - low)) end
  -- The floor and what stands on it, line by line
  local nx, ny = math.floor((right - left) / STEP) + 1, math.floor((high - low) / STEP) + 1
  local sx, sy = (right - left) / nx, (high - low) / ny
  local H, ceiling = {}, self:lidOver(floor) and hinge.z - 0.04 or 1e9
  local from = math.min(floor + UP, math.max(ceiling, floor + 0.2))
  for i = 1, nx do
    H[i] = {}
    for j = 1, ny do H[i][j] = self:down(left + (i - 0.5) * sx, low + (j - 0.5) * sy, from) or false end
  end
  -- A bed: nothing closes over it, and nothing is above it
  if not self:lidOver(floor) then
    local hit = self:down(x0, y0, floor + 2.2, 2.4)
    self.open = hit ~= nil and hit < floor + 0.4
  end
  self:fit(H, nx, ny, left, low, sx, sy, ceiling)
end

-- How high a bag comes to lie with its middle there, or nil when it can't
local function rest(H, nx, ny, left, low, sx, sy, x, y, w, d)
  w, d = w - 2 * SOFT, d - 2 * SOFT
  local i0, i1 = math.floor((x - w / 2 - left) / sx + 0.5) + 1, math.floor((x + w / 2 - left) / sx + 0.5)
  local j0, j1 = math.floor((y - d / 2 - low) / sy + 0.5) + 1, math.floor((y + d / 2 - low) / sy + 0.5)
  if i0 < 1 or j0 < 1 or i1 > nx or j1 > ny then return nil end
  local all = {}
  for i = i0, i1 do
    for j = j0, j1 do
      local z = H[i][j]
      if not z then return nil end
      all[#all + 1] = z
    end
  end
  table.sort(all)
  local middle, top = all[(#all + 1) // 2], all[#all]
  if top - middle > SINK then return nil end
  local on = 0
  for _, z in ipairs(all) do if z > top - UNEVEN then on = on + 1 end end
  return on >= SUPPORT * #all and (top + middle) / 2 or nil
end

-- Lines through where the bag would be: along its edges and up from the floor
function Trunk:clear(x, y, z, w, d)
  local a, b = w / 2 - 0.05, d / 2 - 0.05
  local function free(x1, y1, z1, x2, y2, z2)
    return not self:line({x = x + x1, y = y + y1, z = z + z1}, {x = x + x2, y = y + y2, z = z + z2})
  end
  return free(-a, -b, 0.1, a, -b, 0.1) and free(a, b, 0.1, -a, b, 0.1) and free(-a, b, 0.16, -a, -b, 0.16) and free(a, -b, 0.16, a, b, 0.16)
    and free(-a, -b, HIGH - 0.06, a, b, HIGH - 0.06) and free(0, 0, 0.05, 0, 0, HIGH - 0.03)
end

function Trunk:fit(H, nx, ny, left, low, sx, sy, ceiling)
  local right, high = left + nx * sx, low + ny * sy
  local opening = (low + high) / 2 < 0 and low or high  -- the end where people stand
  local tries = {}
  for turn = 0, 1 do
    local w, d = turn == 0 and LONG or WIDE, turn == 0 and WIDE or LONG
    for cols = 1, math.min(5, math.floor((right - left - GAP) / w)) do
      local spread = math.min(0.06, (right - left - GAP - cols * w) / cols)
      for shift = 0, math.floor(d / 0.06) do
        local spots, y = {}, low + d / 2 + GAP + shift * 0.06
        local lowest, highest = 1e9, -1e9
        while y + d / 2 + GAP <= high + 1e-6 do
          local row = 0
          for c = 1, cols do
            local x = (left + right) / 2 + (c - (cols + 1) / 2) * (w + spread)
            local z = rest(H, nx, ny, left, low, sx, sy, x, y, w, d)
            if z and z + HIGH <= ceiling + 0.04 then
              spots[#spots + 1] = {x = x, y = y, z = z, turn = turn, w = w, d = d}
              lowest, highest, row = math.min(lowest, z), math.max(highest, z), row + 1
            end
          end
          y = y + (row > 0 and d + GAP or 0.06)
        end
        if spots[1] then
          local far = 0
          for _, s in ipairs(spots) do far = far + math.abs(s.y - opening) / #spots end
          tries[#tries + 1] = {spots = spots, score = math.min(#spots, 4) + 0.15 * #spots - 3 * (lowest - self.floor) - 3 * (highest - lowest) - 0.3 * far - 0.1 * turn}
        end
      end
    end
  end
  if not tries[1] then return self:unclear("no place where a bag lies flat") end
  table.sort(tries, function(a, b) return a.score > b.score end)
  -- The best few are looked through with lines; what is left of them decides
  local known, best = {}, nil
  for n = 1, math.min(8, #tries) do
    if best and #best >= #tries[n].spots then break end
    local good = {}
    for _, s in ipairs(tries[n].spots) do
      local k = string.format("%d %.2f %.2f", s.turn, s.x, s.y)
      if known[k] == nil then known[k] = self:clear(s.x, s.y, s.z, s.w, s.d) end
      if known[k] then good[#good + 1] = s end
    end
    if good[1] and (not best or #good > #best) then best = good end
  end
  if not best then return self:unclear("something is in the way of a bag everywhere") end
  -- The deepest first; then more on top of them, where the trunk is high enough
  table.sort(best, function(a, b)
    local da, db = math.abs(a.y - opening), math.abs(b.y - opening)
    if math.abs(da - db) > 0.01 then return da > db end
    return a.x < b.x
  end)
  local places, layer = {}, best
  while layer[1] and #places < MOST do
    local over = {}
    for _, s in ipairs(layer) do
      if #places < MOST then places[#places + 1] = {x = s.x, y = s.y, z = s.z + ORIGIN, turn = s.turn == 1 and math.pi / 2 or 0.0, layer = s.layer or 1} end
    end
    for _, s in ipairs(layer) do
      local up = {x = s.x, y = s.y, z = s.z + HIGH, turn = s.turn, w = s.w, d = s.d, layer = (s.layer or 1) + 1}
      local back = self.bones.back
      local lid = back and math.abs(back.y - up.y) - up.d / 2 < LID + LID_UP * (up.layer - 1)
      if #places < MOST and up.z + HIGH <= ceiling and not lid and self:clear(up.x, up.y, up.z, up.w, up.d) then over[#over + 1] = up end
    end
    layer = over
  end
  self.places = places
end

return M
