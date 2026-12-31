-- Another mod says that its bag is empty
local log = require("log")
local bags = require("bags")
local hold = require("hold")
local straps = require("straps")
local throw = require("throw")
local pick = require("pick")

local M = {}

local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua
local NOT_CARRIABLE = 0xD6F67CB29840312D  -- MAKE_OBJECT_NOT_CARRIABLE(object)
local SET_ITEM_ID = 0x95D7E0D259589299  -- (object, item)
local SET_ICON = 0x945ACBE05BE60650  -- (entity, style): 0 takes the icon away
local LIGHT = 0x2142081B5B71B7FE  -- _SET_CARRIABLE_PICKUP_LIGHT(bag, bool)
local SET_FLAG = 0x30B8EEA2E700CEEF  -- _SET_ENTITY_CARRYING_FLAG(bag, flag, bool)
local FLAGS = {8, 4294967296}  -- the ones for the player, as in boot.lua
local FOCUS = 0xB8E55F715DD8ED17  -- _SET_OBJECT_TARGETTABLE_FOCUS(object, bool, bool)
local PROMPT_ON = 0xBEA341AD3E2DBFFF  -- (entity, 2, bool)
local SET_BLOCKED = 0x7B6D151AC33AA2EA  -- (entity, 0 to 2, bool, bool)
local LOOK_MS = 1000  -- so long after it was let go of its clip is looked after
local STILL, LONGEST_MS = 0.3, 3000

local tags = {}  -- tag -> true
local again = {}  -- tag -> when it was said to be full again
local REFILL_MS = 1500  -- the game may need so long until it is a loot bag again
local made  -- the bag that became a plain thing while it was still being let go of
local hidden  -- the bag that is just being let go of, once its icon is off
local DUE_MS = 200
local plain = {}  -- tostring(bag) -> {bag, tag, since, done}

local function native(...) return vh.native(...) end
local function tagOf(bag) return tostring(vh.entity_owner(bag)) end
local function carried(bag)
  local on = native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
  return on ~= nil and native("ENTITY::IS_ENTITY_A_PED", on) == true
end

local FALLS_MS, STILL_MS = 300, 250
local function still(it, now)
  if now - it.since < FALLS_MS or native("ENTITY::GET_ENTITY_SPEED", it.bag) > STILL then it.slow = nil return false end
  it.slow = it.slow or now
  return now - it.slow >= STILL_MS
end

local function prompt(bag, on)
  for _, flag in ipairs(FLAGS) do native(SET_FLAG, bag, flag, on) end
  native(FOCUS, bag, on, false)
  native(PROMPT_ON, bag, 2, on)
  if on then for part = 0, 2 do native(SET_BLOCKED, bag, part, false, false) end end
  native(LIGHT, bag, on)
end

-- Only a plain thing has no icon: the game keeps showing that of a loot bag
local function plainly(bag)
  local speed = throw.speed(bag)
  native(NOT_CARRIABLE, bag)
  native(SET_ICON, bag, 0)
  if speed then
    native("PHYSICS::ACTIVATE_PHYSICS", bag)
    native("ENTITY::SET_ENTITY_VELOCITY", bag, speed)
  end
end

local function fill(key, it)
  plain[key], bags.empty[key] = nil, nil
  if not bags.there(it.bag) then return end
  if it.done then
    native("TASK::TASK_CARRIABLE", it.bag, CONFIG, nil, 0, 0)
    native(SET_ITEM_ID, it.bag, bags.LOOT_BAG_ITEM)
  end
  prompt(it.bag, true)
  bags.fresh(it.bag)
  log("empty: a bag can be picked up again")
end

function M.is(tag) return tags[tag] == true end
function M.refilled(tag, now) return again[tag] ~= nil and now - again[tag] < REFILL_MS end

-- True when it is known from here on
function M.set(tag, on, now)
  if type(tag) ~= "string" or tag == "" then return false end
  if on then
    if not tags[tag] then
      tags[tag] = true
      -- Native focus is cleared while the bag is still worn, before it can briefly look pickable on release
      for _, bag in ipairs(vh.entities_owned(tag)) do
        if bags.there(bag) and carried(bag) then
          prompt(bag, false)
          native(SET_ICON, bag, 0)
        end
      end
    end
    M.update(now)
    return true
  end
  if tags[tag] then
    again[tag] = now
    for _, bag in ipairs(vh.entities_owned(tag)) do
      if bags.there(bag) and not plain[tostring(bag)] and bags.is_cargo(bag) then prompt(bag, true) end
    end
  end
  tags[tag] = nil
  for key, it in pairs(plain) do if it.tag == tag then it.due = now + DUE_MS end end
  return true
end

-- The nearest of them that lies near a place
function M.lying(tag, at, far)
  local best
  for _, it in pairs(plain) do
    if it.tag == tag and bags.there(it.bag) and not carried(it.bag) then
      local d = bags.apart(native("ENTITY::GET_ENTITY_COORDS", it.bag, true), at)
      if d <= far then best, far = it.bag, d end
    end
  end
  return best
end

function M.update(now)
  local moving = throw.bag()  -- being let go of: it is on their arm until the end of that
  local mine = moving and tags[tagOf(moving)] and moving or nil
  if mine then  -- the game shows its icon as soon as it is off their back
    if hidden ~= mine then prompt(mine, false) end
    native(SET_ICON, mine, 0)
    if made ~= mine and throw.apart() then
      made = mine
      plainly(mine)
      log("empty: a plain thing while they still let go of it")
    end
  elseif hidden and bags.there(hidden) and not bags.empty[tostring(hidden)] and (carried(hidden) or not tags[tagOf(hidden)]) then
    prompt(hidden, true)  -- it wasn't let go of after all
  end
  hidden = mine
  for tag in pairs(tags) do
    for _, bag in ipairs(vh.entities_owned(tag)) do
      local key = tostring(bag)
      if bags.there(bag) and bag ~= moving and not plain[key] and not bags.kept[key] and not carried(bag) and (bags.is_cargo(bag) or bag == made) then
        plain[key], bags.empty[key] = {bag = bag, tag = tag, since = now, done = true, look = now + LOOK_MS}, true
        prompt(bag, false)
        if bag ~= made then plainly(bag) end
        made = nil
        log("empty: it is only a thing now, without prompt and icon, a loot bag: " .. tostring(bags.is_cargo(bag)))
      end
    end
  end
  for key, it in pairs(plain) do
    if not bags.there(it.bag) then plain[key], bags.empty[key] = nil, nil
    elseif it.bag == pick.bag() then  -- the player takes it, without a prompt
      it.taken, it.look = true, nil
      native(SET_ICON, it.bag, 0)
    elseif carried(it.bag) then  -- somebody has it all the same
      it.done = nil
      fill(key, it)
      if not it.taken then tags[it.tag] = nil end
    elseif it.taken then  -- they didn't get it
      it.taken, it.done, it.since = nil, not bags.is_cargo(it.bag), now
    elseif it.due and now >= it.due then fill(key, it)
    elseif not it.done and (still(it, now) or now - it.since > LONGEST_MS) then
      it.done = true
      plainly(it.bag)
      log("empty: it is only a thing that lies there, a loot bag: " .. tostring(bags.is_cargo(it.bag)))
      it.look = now + 400
    elseif it.look and now >= it.look then
      it.look = nil
      straps.stays(it.bag)
    end
  end
end

function M.clear()
  for key, it in pairs(plain) do fill(key, it) end
  tags = {}
end

return M
