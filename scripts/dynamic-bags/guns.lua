-- The game's bag animations are all for empty hands
local log = require("log")
local M = {}

local GUNS = 4  -- the kind of weapon IS_PED_ARMED asks about
local LONGEST_MS = 8000  -- a gun is back in the hand after this long, whatever happened

local kept = {}

local function native(...) return vh.native(...) end
local function there(e) return e ~= nil and native("ENTITY::DOES_ENTITY_EXIST", e) == true end

function M.fighting(ped) return native("PED::IS_PED_IN_COMBAT", ped, nil) == true end

-- Puts the gun in this ped's hand away, if there is one
function M.away(ped, now)
  local key = tostring(ped)
  if kept[key] then
    kept[key].at = now + LONGEST_MS
    return
  end
  if native("WEAPON::IS_PED_ARMED", ped, GUNS) ~= true or native("WEAPON::_IS_PED_CURRENT_WEAPON_HOLSTERED", ped) == true then return end
  local weapon = vh.buffer(16)
  if native("WEAPON::GET_CURRENT_PED_WEAPON", ped, weapon, 0, false) ~= true then return end
  kept[key] = {ped = ped, weapon = weapon:u32(0), at = now + LONGEST_MS}
  native("WEAPON::_HIDE_PED_WEAPONS", ped, 2, true)
  log("gun: put away for the bag")
end

-- Gives it back at `at`
function M.back(ped, at)
  local k = kept[tostring(ped)]
  if k then k.at = at end
end

local function otherModBusy(ped)
  if ped ~= native("PLAYER::PLAYER_PED_ID") then return false end
  local ok, busy = pcall(function() return vh.import("scores-of-leonida").hands_busy() end)
  return ok and busy == true
end

function M.update(now, clearing)
  for key, k in pairs(kept) do
    if now >= k.at and not clearing and otherModBusy(k.ped) then
      k.at = now + 250
    elseif now >= k.at then
      kept[key] = nil
      if there(k.ped) and native("ENTITY::IS_ENTITY_DEAD", k.ped) ~= true and native("WEAPON::IS_PED_ARMED", k.ped, GUNS) ~= true then
        native("WEAPON::SET_CURRENT_PED_WEAPON", k.ped, k.weapon, false, 0, false, false, 4)
      end
    end
  end
end

function M.clear()
  for _, k in pairs(kept) do k.at = 0 end
  M.update(1, true)
end

return M
