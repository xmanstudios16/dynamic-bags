-- The crew: the game's own partner
local log = require("log")
local bags = require("bags")
local throw = require("throw")
local trunk = require("trunk")
local boot = require("boot")
local mission = require("mission_state")

local TAKE_BACK_RANGE = 20
local GROUP_MAX = 8  -- how many members of the player's group to look at
local LOOK_MS = 500  -- how often to look who is in the crew

local M = {}
local crew, lastLook, checked = {}, nil, nil

local function player() return vh.native("PLAYER::PLAYER_PED_ID") end
local function coords(e) return vh.native("ENTITY::GET_ENTITY_COORDS", e, true) end

local function lookForCrew()
  local me, list, seen = player(), {}, {}
  local function add(ped)
    if not bags.there(ped) or ped == me or seen[tostring(ped)] or vh.native("ENTITY::IS_ENTITY_DEAD", ped) then return end
    seen[tostring(ped)] = true
    list[#list + 1] = {ped = ped}
  end
  add(vh.native("PLAYER::VI_GET_SECONDARY_PLAYER_PED"))
  local group = vh.native("PED::GET_PED_GROUP_INDEX", me)
  if group then
    for i = 0, GROUP_MAX - 1 do add(vh.native("PED::GET_PED_AS_GROUP_MEMBER", group, i)) end
  end
  return list
end

-- Everyone who can catch and carry: a list of {ped}
function M.crew()
  local now = vh.ticks()
  if not lastLook or now - lastLook >= LOOK_MS then
    local before = #crew
    crew, lastLook = lookForCrew(), now
    if #crew ~= before then log("crew: " .. #crew) end
    return crew
  end
  if checked == now then return crew end  -- asked several times a frame
  checked = now
  for i = #crew, 1, -1 do
    if not bags.there(crew[i].ped) then table.remove(crew, i) end
  end
  return crew
end

function M.peds()
  local list = {}
  for _, member in ipairs(M.crew()) do list[#list + 1] = member.ped end
  return list
end

-- The first of the crew
function M.partner()
  local first = M.crew()[1]
  return first and first.ped
end

-- The nearest of the crew who has a bag, and the bag
local function nearestCarrier(me)
  if mission.on then return nil end
  local at, best, bestBag, bestFar = coords(me), nil, nil, nil
  for _, ped in ipairs(M.peds()) do
    local far = bags.apart(at, coords(ped))
    if far <= TAKE_BACK_RANGE and not trunk.loading(ped) and (not bestFar or far < bestFar) then
      local bag = bags.of(ped)[1]
      if bag then best, bestBag, bestFar = ped, bag, far end
    end
  end
  return best, bestBag
end

local asked, someone = nil, false
local rides, ridesAt = false, nil
local ASK_MS = 100
-- Whether the button is the bag's
function M.canThrow()
  if throw.busy() then return true end  -- a second tap must not holster
  local me, now = player(), vh.ticks()
  if not ridesAt or now - ridesAt >= ASK_MS or now < ridesAt then ridesAt, rides = now, vh.native("PED::IS_PED_IN_ANY_VEHICLE", me, false, false, false) end
  if rides then return false end
  if bags.of(me)[1] ~= nil then return true end
  if not asked or now - asked >= ASK_MS or now < asked then asked, someone = now, nearestCarrier(me) ~= nil end
  return someone
end

-- For other mods: puts the bag of theirs that the player carries in the open trunk they stand at
function M.stow_own(now)
  local me = player()
  local bag, car = M.own_at_trunk(now)
  if not bag then return false end
  return throw.start(me, bag, nil, now, {car = car, point = boot.middle(car)})
end

-- That bag and the car, or nil when the player has none of them in hand or isn't at an open trunk with a free
-- place
function M.own_at_trunk(now, reach)
  if mission.on or throw.busy() or not trunk.near() then return nil end
  local me = player()
  for _, bag in ipairs(bags.of(me)) do
    if bags.owned(bag) then
      local car = trunk.at(me, now, reach)
      return car and bag, car
    end
  end
  return nil
end

function M.put_down(now)
  if mission.on or throw.busy() then return false end
  local bag = bags.of(player())[1]
  return bag ~= nil and throw.start(player(), bag, nil, now, nil, true)
end

-- Throws the player's bag, to the one of the crew the camera points at
function M.throw(now)
  if throw.busy() then return false end
  local me = player()
  local bag = bags.of(me)[1]
  if bag then
    local free = {}
    for _, ped in ipairs(M.peds()) do
      if not trunk.busy(ped) then free[#free + 1] = ped end
    end
    local help = not mission.on and bags.is_cargo(bag) and trunk.aimed(me, throw.aim(), bags.throw(bag))
    local friendly, cos = throw.target(me, free, bag)
    -- With both in view it goes to whichever is nearer the middle of it
    if help and friendly and help.off > trunk.SURE and math.cos(help.off) < cos then help = nil end
    if not help and not mission.on and bags.is_cargo(bag) then log("trunk: not aimed at a trunk. Cars: " .. trunk.describe_cars(me)) end
    return throw.start(me, bag, not help and friendly or nil, now, help or nil)
  end
  local ped
  ped, bag = nearestCarrier(me)
  if not ped then return false end
  trunk.call(ped, now)  -- on their way to a car or to another bag: this comes first
  return throw.start(ped, bag, me, now)
end

return M
