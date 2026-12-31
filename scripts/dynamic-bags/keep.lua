-- A bag that the player stows with the game's own button stays the very bag they carried
local log = require("log")
local bags = require("bags")
local boot = require("boot")
local mission = require("mission_state")

local M = {}
local function native(...) return vh.native(...) end
local TELL_MS = 400  -- the plugin forgets the bags when it hears nothing for 1.5 seconds
local HANDS_MS = 3000
local LOOK_MS = 100
local looked = -LOOK_MS
local told, last = -TELL_MS, ""
local mine = {}  -- its text -> {bag, car, at, pieces, read, kept}

-- An entity the way the plugin reads it: the two numbers of ViceLua's text
local function text(e) return tostring(e):match("%x+:%x+") end

local function tell(now)
  local list, first = {}, nil
  for k, it in pairs(mine) do
    if now - it.at > HANDS_MS or not bags.there(it.bag) or not bags.there(it.car) then
      if it.kept and it.kept > 1 then log("keep: the game asked " .. it.kept .. " times to have the bag gone") end
      mine[k] = nil
    else
      first = first or it.car
      if it.car == first and #list < 4 then list[#list + 1] = k end
    end
  end
  table.sort(list)
  local line = #list > 0 and text(first) .. " " .. table.concat(list, " ") or ""
  if line == last and (line == "" or now - told < TELL_MS) then return end
  last, told = line, now
  vh.emit("bagroom:keep", line)
end

vh.on("bagroom:kept", function(_, value)
  local k, how = tostring(value):match("^(%S+) (.+)$")
  local it = k and mine[k]
  if not it then return log("keep: a bag was kept that isn't known: " .. tostring(value)) end
  it.kept = (it.kept or 0) + 1
  if it.kept > 1 then return end
  local now = vh.ticks()
  it.at = now
  log("keep: the game wants the bag gone: " .. how)
  boot.keep(it.bag, it.car, now, it.pieces)
end)

-- The mod deletes a bag itself: the plugin has to let it
bags.unname = function(bag)
  local k = text(bag)
  if not k or not mine[k] then return false end
  mine[k] = nil
  tell(vh.ticks())
  return true
end

-- car: gives the nearest car with an open trunk, or nil
function M.update(now, me, car)
  if now - looked < LOOK_MS then return end
  looked = now
  local held = {}
  for _, bag in ipairs(bags.of(me)) do
    if bags.is_cargo(bag) and not bags.shells[tostring(bag)] then bags.learn_home(bag) end
    if (bags.is_loot(bag) or bags.owned(bag)) and not bags.shells[tostring(bag)] and not bags.emptying[tostring(bag)] then held[#held + 1] = bag end
  end
  -- A mission may wait for its bag to be gone after a stow
  car = held[1] and not mission.on and car() or nil
  for _, bag in ipairs(car and held or {}) do
    local k = text(bag)
    if k and not (mine[k] and mine[k].kept) then
      if not mine[k] then log("keep: a bag in the player's hands near an open trunk: " .. k) end
      local it = mine[k] or {}
      it.bag, it.car, it.at, mine[k] = bag, car, now, it
      if not it.read or now - it.read >= TELL_MS then
        local pieces = bags.pieces(bag)
        if pieces > 0 or not it.pieces then it.pieces = pieces end  -- none once the game moves them
        it.read = now
      end
    end
  end
  for k, it in pairs(mine) do
    if bags.shells[tostring(it.bag)] and not it.kept then mine[k] = nil end  -- thrown into the trunk: that needs no help
  end
  tell(now)
end

return M
