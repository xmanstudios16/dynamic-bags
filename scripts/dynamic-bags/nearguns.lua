-- Guns on the ground, whose own prompt is on the button that throws a bag
local log = require("log")
local bags = require("bags")
local LOGS = require("settings").log == true
local M = {}

local NEAR, HEIGHT = 2.45, 1.8
local REACH = math.sqrt(NEAR ^ 2 + HEIGHT ^ 2) + 0.05  -- everything within both
local PEDS, OBJECTS, MOST = 1, 3, 250
local BODY = 5.0  -- metres: a gun is seldom further from whoever had it
local LOOK = 4.5  -- when looking again they may have gone on
local SAME = 0.3  -- a gun this near to where one lay is that one
M.WAIT_MS = 900  -- from the press on
local ITEM_ID = 0x5EBD4F93250CD485
local PICKUP_TASK = 0x91

-- The game's guns, by model
local NAMES = {
  "ar_adb_01", "ar_duke_01", "ar_hillinger_01", "ar_kozlov_01", "ar_vomfeuer_01", "lr_deever_01", "lr_flaregun_01", "lr_hauners_01",
  "lr_hauners_02", "lr_hillinger_01", "me_baseballbat_01", "me_baseballbat_02", "me_baton_01", "me_golfclub_01", "me_knife_01", "me_knife_02",
  "me_knife_03", "me_knife_04", "me_knife_05", "me_knife_06", "me_knife_07", "me_knuckle_01", "me_machete_01", "me_poolcue_01", "mg_adb_01",
  "mg_goodwin_01", "pi_duke_01", "pi_fairview_01", "pi_girardi_01", "pi_klose_01", "pi_schlamm_01", "pi_scorpio_01", "rv_duke_01",
  "rv_hawklittle_01", "rv_hawklittle_02", "rv_scorpio_01", "rv_wortham_01", "sg_fortune_01", "sg_girardi_01", "sg_goodwin_01", "sg_kozlov_01",
  "sg_masonkeen_01", "sg_shrewsbury_01", "smg_adb_01", "smg_bzi_01", "smg_deever_01", "smg_schlamm_01", "smg_vomfeuer_01", "smg_wortham_01",
  "smg_zhangwu_01", "sr_fairview_01", "sr_fairview_02", "sr_fortune_01", "sr_shrewsbury_01", "tr_hawklittle_01", "tr_hillinger_01",
  "tr_wortham_01", "tr_wortham_02", "ex_flashbang_01", "ex_grenade_01", "ex_molotov_01", "ex_remote_01"}
local models, reported = {}, nil
local known = {}  -- model -> whether it is a gun, as the same things lie around everywhere
local GONE_MS = 80  -- how often to look whether a gun is gone
local left = {}  -- places of guns that the game didn't take
local weapon, interaction = vh.buffer(16), vh.buffer(16)
local function native(...) return vh.native(...) end

-- The names are looked up one by one after the start
local SOME, looked, nextSome = 1, 0, 0
local function lookUp(count)
  for i = looked + 1, math.min(looked + count, #NAMES) do
    looked = i
    local model = "w_" .. NAMES[i]
    models[vh.joaat(model) & 0xFFFFFFFF] = true
    local ok, key = pcall(vh.find_model, model)
    if ok and key then models[key] = true end
  end
end
function M.prepare(now)
  if looked >= #NAMES or now < nextSome then return end
  nextSome = now + 100
  lookUp(SOME)
end

local function askWeapon(e)
  local key, short = vh.model_key(e), native("ENTITY::GET_ENTITY_MODEL", e)
  if key and models[key] or short and models[short & 0xFFFFFFFF] then return true end
  local name = key and vh.model_name(key)
  if type(name) == "string" and name:match("^w_[a-z]+_") and not name:match("^w_ammo_") then return true end
  local item = native(ITEM_ID, e)
  return type(item) == "number" and item ~= 0 and item ~= -1 and native("WEAPON::IS_WEAPON_VALID", item) == true
end

local function isWeapon(e)
  lookUp(#NAMES)
  local model = native("ENTITY::GET_ENTITY_MODEL", e)
  if not model or model == 0 then return askWeapon(e) end
  if known[model] == nil then known[model] = askWeapon(e) end
  return known[model]
end

local function apart(a, b) return math.sqrt((a.x-b.x)^2 + (a.y-b.y)^2 + (a.z-b.z)^2) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end

-- Everything of a kind near a point, handed to `see`. The game lets go of these handles in the next moment
local function each(at, range, kind, see)
  local set = native("ITEMSET::CREATE_ITEMSET", true)
  if not set or set == 0 then return end
  local ok, why = pcall(function()
    local count = native("ENTITY::_GET_ENTITIES_NEAR_POINT", at, range, set, kind) or 0
    for i = 0, math.min(count, MOST)-1 do
      local e = native("MISC::_GET_ENTITY_FROM_ITEM", native("ITEMSET::GET_INDEXED_ITEM_IN_ITEMSET", i, set))
      if e and bags.there(e) then see(e) end
    end
  end)
  native("ITEMSET::DESTROY_ITEMSET", set)
  if not ok then error(why, 0) end
end

-- A gun that nobody alive holds: one can still hang on a body
local function loose(e)
  if native("ENTITY::IS_ENTITY_ATTACHED", e) ~= true then return true end
  local holder = native("ENTITY::GET_ENTITY_ATTACHED_TO", e)
  return holder ~= nil and bags.there(holder) and native("ENTITY::IS_ENTITY_A_PED", holder) == true and native("ENTITY::IS_ENTITY_DEAD", holder) == true
end

-- The places of the guns within `range`. `other` gets what else lies there, for the log
local function guns(at, range, other)
  local found = {}
  each(at, range, OBJECTS, function(e)
    if isWeapon(e) then
      if not bags.kind(e) and loose(e) then
        local p = coords(e)
        found[#found+1] = {x = p.x, y = p.y, z = p.z}
      end
    elseif other and #other < 10 and native("ENTITY::IS_ENTITY_ATTACHED", e) ~= true and not bags.kind(e) then
      local key = LOGS and vh.model_key(e)
      other[#other+1] = string.format("%s%s", LOGS and tostring(key and vh.model_name(key) or key) or "", native("OBJECT::DOES_PICKUP_OBJECT_EXIST", e) == true and "*" or "")
    end
  end)
  return found
end

local function among(list, p)
  for _, q in ipairs(list) do if apart(p, q) <= SAME then return true end end
  return false
end

-- What the game itself says that they are about to take
local function target(me, at)
  for _, player in ipairs({255, 0}) do
    local ok, present = pcall(native, "PLAYER::GET_PLAYER_INTERACTION_TARGET_ENTITY", player, interaction, false, false)
    local e = ok and present == true and interaction:entity(0) or nil
    if e and bags.there(e) and native("ENTITY::IS_ENTITY_AN_OBJECT", e) == true and not bags.kind(e) and isWeapon(e) then return true end
  end
  return false
end

local function near(me)
  local at = coords(me)
  local other, spots, new, pickup = {}, {}, false, false
  for _, p in ipairs(guns(at, REACH, other)) do
    if (p.x-at.x)^2 + (p.y-at.y)^2 <= NEAR^2 and math.abs(p.z-at.z) <= HEIGHT then
      spots[#spots+1] = p
      new = new or not among(left, p)
    end
  end
  for _, name in ipairs(other) do pickup = pickup or name:sub(-1) == "*" end
  local body = false
  each(at, BODY, PEDS, function(e) body = body or e ~= me and native("ENTITY::IS_ENTITY_DEAD", e) == true end)
  local what = (new or target(me, at)) and "gun" or (spots[1] or body or pickup) and "maybe" or nil
  log(string.format("L1: %s, %d guns near, a body: %s, else: %s", tostring(what or "no gun"), #spots, tostring(body), table.concat(other, " ")))
  return what, spots
end

-- At the press of the button
function M.at_press(me)
  local ok, what, spots = pcall(near, me)
  if ok then return what and {what = what, spots = spots} or nil end
  if not reported then
    reported = true
    log("L1 pickup check: " .. tostring(what))
  end
  return {what = "maybe", spots = {}}
end

-- Whether one of those guns is gone from its place
function M.gone(me, press)
  if not press or not press.spots[1] then return false end
  local now = vh.ticks()
  if press.asked and now - press.asked < GONE_MS then return false end
  press.asked = now
  local ok, found = pcall(guns, coords(me), LOOK)
  if not ok then return false end
  for _, p in ipairs(press.spots) do if not among(found, p) then return true end end
  return false
end

-- The game took none of them: the next tap waits for it and then throws
function M.not_taken(press)
  if #left > 30 then left = {} end
  for _, p in ipairs(press.spots) do if not among(left, p) then left[#left+1] = p end end
end

local function inHand(me, hand)
  return native("WEAPON::GET_CURRENT_PED_WEAPON", me, weapon, hand, false) == true and weapon:u32(0) or 0
end

function M.snapshot(me)
  return {main=inHand(me, 0), off=inHand(me, 1)}
end

-- A native pickup can begin one or two frames after the button edge
function M.started(me, before)
  if not before then return false end
  if inHand(me, 0) ~= before.main or inHand(me, 1) ~= before.off then return true end
  local task = native("TASK::GET_SCRIPT_TASK_STATUS", me, PICKUP_TASK, false)
  return task == 0 or task == 1
end

return M
