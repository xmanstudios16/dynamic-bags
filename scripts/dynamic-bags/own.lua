-- Bags for other mods: the game's own duffel bag, straps and all
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local boot = require("boot")
local anims = require("anims")
local throw = require("throw")
local pick = require("pick")
local give = require("give")
local mission = require("mission_state")
local lying_bag = require("lying")
local straps = require("straps")
local empty = require("empty")

local M = {}

local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua
local SET_ITEM_ID = 0x95D7E0D259589299  -- (object, item): what the game's scripts call on a bag they have made
local NOT_CARRIABLE = 0xD6F67CB29840312D  -- MAKE_OBJECT_NOT_CARRIABLE(object)
local SET_LABEL = 0xC04F27725C76C9D0  -- (entity, part, label): the words of its prompt
local PICK_UP = 2
local LOAD_MS, HANDS_MS = 1500, 4000
local BEGIN_MS = 1500  -- the game needs a moment before a new bag is one that can be picked up
local LOOK_MS = 250
local WEAR_MS = 400
local SETTLE_MS = 1200
local GROUND = {"gameplay@interaction_prop@carry@med_duffle@common", "idle_ground_duffle"}

local state = "done"
local waits  -- the bag that should come into their hands: {bag, me, since}
local labels = {}  -- tag -> label
local called
local lying = {}  -- tostring(bag) -> since when
local looked, quiet = 0, 0

local function native(...) return vh.native(...) end
local function player() return native("PLAYER::PLAYER_PED_ID") end
local function holder(bag)
  return native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
end

function M.state() return state end
-- What the newest bag is called, for the trunk (words.lua)
function M.name() return called end

local function placeOf(place)
  if type(place) ~= "table" then return nil end
  local x, y, z = tonumber(place.x), tonumber(place.y), tonumber(place.z)
  return x and y and z and {x = x + 0.0, y = y + 0.0, z = z + 0.0}, (tonumber(place.h) or 0) + 0.0
end

-- The game's own red one: the same bag in the same cloth as a character's
local RED = -448930026
local function made(at, red)
  if red then
    local bag, why = boot.make_bag(RED, at)
    if bag then return bag end
    log("own: no red bag: " .. tostring(why))
  end
  local outfit = bags.outfit_for(bags.item_for(player()))
  if not outfit then return nil, "no outfit" end
  return boot.make_bag(outfit, at)
end

local function finish(how, text)
  log("own: " .. text)
  state, waits = how, nil
end

function M.give(kg, label, place, now)
  kg = tonumber(kg)
  if state == "busy" or not kg or kg < 0 or mission.on or throw.busy() or pick.busy() or give.busy() then return false end
  local me = player()
  if native("PED::IS_PED_IN_ANY_VEHICLE", me, false, false, false) then return false end
  local at, heading = placeOf(place)
  if place and not at or not at and not throw.has_room(me) then return false end
  if at then anims.load_picks() end
  state = "busy"
  local tag = "dynamicbags:own:" .. string.format("%g", kg)
  if type(label) == "string" and label ~= "" then
    called = label:gsub("^[Pp]ick [Uu]p ", ""):gsub("[~()]", ""):gsub("(%a)([%w']*)", function(a, b) return a:upper() .. b end)
    local name = "DYNAMICBAGS_" .. label:upper():gsub("[^%w]", "_")
    if vh.text_label(name, label) then labels[tag] = vh.joaat(name) else log("own: the game takes no words") end
  end
  empty.set(tag, false, now)
  vh.after(0, function()
    local ok, why = pcall(function()
      local bag, no = made(at or native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", me, {x = 0.35, y = 0.15, z = -0.3}), true)
      if not bag then return finish("failed", "no bag: " .. tostring(no)) end
      if not bags.there(me) then
        bags.delete(bag)
        return finish("failed", "the player is gone")
      end
      if not bags.adopt(bag, kg) then
        bags.delete(bag)
        return finish("failed", "it takes no tag")
      end
      native(SET_ITEM_ID, bag, bags.LOOT_BAG_ITEM)
      native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, me)
      native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, bag)
      local since = vh.ticks()
      while bags.there(bag) and native("TASK::_HAS_REQUESTED_CARRIABLE_CONFIG_LOADED", CONFIG, bag) ~= true and vh.ticks() - since < LOAD_MS do vh.wait(50) end
      if not bags.there(bag) or not bags.there(me) then return finish("failed", "the bag or the player is gone") end
      bags.meet(bag)
      native("TASK::TASK_CARRIABLE", bag, CONFIG, nil, 0, 0)
      if at then
        native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", bag, at, false, false, false, 0.0)
        native("ENTITY::SET_ENTITY_HEADING", bag, heading)
      end
      native("ENTITY::FREEZE_ENTITY_POSITION", bag, false)
      native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
      native("ENTITY::RESET_ENTITY_ALPHA", bag)
      waits = {bag = bag, me = me, since = vh.ticks()}
      if at then
        native("PHYSICS::ACTIVATE_PHYSICS", bag)
        waits.pick = true
      else native("TASK::TASK_CARRIABLE", bag, CONFIG, me, 0, 0) end
    end)
    if not ok then finish("failed", tostring(why)) end
  end)
  return true
end

-- Whether a bag with this tag was let go of and lies still
local slow = {}  -- tostring(bag) -> since when
local DOWN, DOWN_MS = 0.15, 200
function M.down(tag, now)
  if type(tag) ~= "string" then return false end
  local down = false
  for _, bag in ipairs(vh.entities_owned(tag)) do
    local key = tostring(bag)
    if bags.there(bag) and bag ~= throw.bag() and not holder(bag) and native("ENTITY::GET_ENTITY_SPEED", bag) <= DOWN then
      slow[key] = slow[key] or now
      down = down or now - slow[key] >= DOWN_MS
    else slow[key] = nil end
  end
  return down
end

-- The player picks up the nearest bag with this tag
local wants  -- {tag, till}

function M.pick_pending(tag)
  return (wants and wants.tag == tag) == true or pick.busy()
end

-- early: the other mod waits for M.up, not for the bag to be on them
function M.up(tag)
  if type(tag) ~= "string" or pick.busy() then return false end
  for _, bag in ipairs(vh.entities_owned(tag)) do
    if bags.there(bag) and holder(bag) == player() then return true end
  end
  return false
end

function M.pick_up(tag, now, early)
  if not empty.is(tag) and not empty.refilled(tag, now) then return pick.nearest(tag, now) end
  local bag = empty.lying(tag, native("ENTITY::GET_ENTITY_COORDS", player(), true), 3.0)
  if bag then return pick.start(bag, now, nil, true, early) end
  wants = {tag = tag, till = now + BEGIN_MS, early = early}
  return true
end

-- free: it isn't fixed there and has no clip, for a mod that moves it itself
function M.prop(tag, place, free)
  local at, heading = placeOf(place)
  if type(tag) ~= "string" or tag == "" or not at then return false end
  vh.after(0, function()
    local ok, why = pcall(function()
      local bag, no = made(at)
      if not bag then return log("own: no plain bag: " .. tostring(no)) end
      native("ENTITY::FREEZE_ENTITY_POSITION", bag, not free)
      native("ENTITY::SET_ENTITY_COLLISION", bag, false, false, false)
      native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", bag, at, false, false, false, 0.0)
      native("ENTITY::SET_ENTITY_HEADING", bag, heading)
      native(NOT_CARRIABLE, bag)
      vh.entity_owner(bag, tag)
      if not free and vh.anim.request(GROUND[1]) then anims.loop(bag, GROUND[1], GROUND[2]) end
      native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
      log("own: a plain bag for " .. tag .. ": " .. bags.passport(bag))
    end)
    if not ok then log("own: " .. tostring(why)) end
  end)
  return true
end

-- The game's prompt gets the words when the bag comes to lie somewhere
local function name(now)
  for tag, label in pairs(labels) do
    for _, bag in ipairs(vh.entities_owned(tag)) do
      local key = tostring(bag)
      if bags.there(bag) and bags.is_cargo(bag) and not bags.kept[key] and not bags.empty[key] and not holder(bag) then
        lying[key] = lying[key] or now
        if now - lying[key] <= SETTLE_MS then native(SET_LABEL, bag, PICK_UP, label) end
      else lying[key] = nil end
    end
  end
end

-- While one is let go of or picked up
local EMPTY_MS, AFTER_MS = 100, 1000
local lastEmpty, busyTill = -1000, 0
function M.update(now, me)
  if throw.busy() or pick.busy() then busyTill = now + AFTER_MS end
  if now < busyTill or now - lastEmpty >= EMPTY_MS then
    lastEmpty = now
    empty.update(now)
  end
  if wants and not throw.busy() then
    local at = native("ENTITY::GET_ENTITY_COORDS", me, true)
    local bag = empty.lying(wants.tag, at, 3.0)
    if bag or now >= wants.till or bags.lying(at, 3.0, wants.tag) then
      local tag, early = wants.tag, wants.early
      wants = nil
      if bag then pick.start(bag, now, nil, true, early) else pick.nearest(tag, now) end
    end
  end
  if throw.busy() or pick.busy() then quiet = now + WEAR_MS end
  if waits then
    if not bags.there(waits.bag) then finish("failed", "the bag is gone")
    elseif holder(waits.bag) == me and not pick.busy() then finish("done", "in their hands: " .. bags.passport(waits.bag))
    elseif pick.busy() then waits.since = now
    elseif waits.pick then
      if pick.start(waits.bag, now) then waits.pick, waits.began = nil, true
      elseif now - waits.since > BEGIN_MS then finish("done", "the bag lies there, they can't pick it up now") end
    elseif waits.began then finish("done", "the bag lies there, picking it up didn't work")
    elseif now - waits.since > HANDS_MS then
      if not holder(waits.bag) then native("PHYSICS::ACTIVATE_PHYSICS", waits.bag) end
      finish("done", "the game didn't put it in their hands: it lies there")
    end
  end
  if now - looked >= LOOK_MS then
    looked = now
    bags.fill_others(now)
    name(now)
    if now >= quiet and not mission.on then straps.wear(bags.others(), me, now) end
  end
  lying_bag.update(now, me, labels)
end

function M.clear()
  wants = nil
  empty.clear()
  lying_bag.clear()
end

M.not_for_bag = lying_bag.other

return M
