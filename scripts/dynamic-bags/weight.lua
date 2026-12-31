-- Bags slow down whoever carries them: heavier loot more, and two bags more than one
local log = require("log")
local bags = require("bags")

local M = {}
local SLOWEST = 0.6  -- however much is carried
local NO_SPRINT = 0.8  -- slower than this, they can run but not sprint
local RUN, SPRINT = 2.0, 3.0
local LOOK_MS = 200  -- how often to look at what somebody carries

local loads = {}  -- tostring(ped) -> {ped, factor, looked}

local function factorOf(ped)
  local factor, carried = 1, bags.of(ped)
  for _, bag in ipairs(carried) do factor = factor * bags.speed(bag) end
  for _ = #carried + 1, bags.count(ped) do factor = factor * bags.UNKNOWN_SPEED end  -- ones we can't see
  return math.max(factor, SLOWEST)
end

local function free(load)
  if bags.there(load.ped) and load.factor < NO_SPRINT then vh.native("PED::SET_PED_MAX_MOVE_BLEND_RATIO", load.ped, SPRINT) end
end

function M.update(now, peds)
  local here = {}
  for _, ped in ipairs(peds) do
    local key = tostring(ped)
    here[key] = true
    local load = loads[key] or {ped = ped, factor = 1, looked = -LOOK_MS}
    loads[key] = load
    if now - load.looked >= LOOK_MS then
      load.looked = now
      load.riding = vh.native("PED::IS_PED_IN_ANY_VEHICLE", ped, false, false, false)
      local factor = factorOf(ped)
      if math.abs(factor - load.factor) > 0.001 then
        free(load)
        load.factor = factor
        log(string.format("load: %s at %d%% speed", key, math.floor(factor * 100 + 0.5)))
      end
    end
    -- The game forgets the rate after each frame
    if load.factor < 1 and not load.riding then
      vh.native("PED::SET_PED_MOVE_RATE_OVERRIDE", ped, load.factor)
      if load.factor < NO_SPRINT then vh.native("PED::SET_PED_MAX_MOVE_BLEND_RATIO", ped, RUN) end
    end
  end
  for key, load in pairs(loads) do
    if not here[key] then
      free(load)
      loads[key] = nil
    end
  end
end

return M
