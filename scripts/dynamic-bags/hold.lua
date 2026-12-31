-- Moves a bag along with somebody, or through the air, frame by frame
local log = require("log")

local M = {}

local MODEL = "prop_am_cigarette_01a"
local TAG = "dynamicbags:hold"
local SPARE = 2  -- so many lie ready: a throw and a stow can go on at once
local AGAIN_MS = 3000
local ZERO = {x = 0.0, y = 0.0, z = 0.0}

local free, used = {}, {}  -- the ones that wait; tostring(bag) -> {thing, bag, key}
local things = {}  -- tostring(thing) -> its entry in used
local model, asked, making
local nextTry = 0

local function native(...) return vh.native(...) end
local function there(e) return e ~= nil and native("ENTITY::DOES_ENTITY_EXIST", e) == true end

-- What an entity is attached to
function M.holder(e)
  local on = native("ENTITY::GET_ENTITY_ATTACHED_TO", e)
  local entry = on and things[tostring(on)]
  if entry then return native("ENTITY::IS_ENTITY_ATTACHED", entry.thing) == true and native("ENTITY::GET_ENTITY_ATTACHED_TO", entry.thing) or nil end
  return on
end

local function on(e, parent, bone, at, turn)
  native("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, parent, bone, at, turn, false, false, false, false, 2)
end

-- Puts the bag at a place next to `parent`, for this frame
function M.put(bag, parent, bone, at, turn)
  local key = tostring(bag)
  local entry = used[key]
  if entry and not there(entry.thing) then
    things[tostring(entry.thing)], used[key], entry = nil, nil, nil
  end
  if not entry then
    while free[1] and not there(free[1]) do table.remove(free, 1) end
    local thing = table.remove(free, 1)
    if not thing then return on(bag, parent, bone, at, turn) end
    entry = {thing = thing, bag = bag}
    used[key], things[tostring(thing)] = entry, entry
    native("ENTITY::FREEZE_ENTITY_POSITION", thing, false)
  end
  on(entry.thing, parent, bone, at, turn)
  if not entry.seen then  -- inside the bag nobody sees it
    entry.seen = true
    native("ENTITY::SET_ENTITY_VISIBLE", entry.thing, true)
  end
  if native("ENTITY::IS_ENTITY_ATTACHED", bag) ~= true or native("ENTITY::GET_ENTITY_ATTACHED_TO", bag) ~= entry.thing then
    on(bag, entry.thing, -1, ZERO, ZERO)
    if not entry.told then
      entry.told = true
      log("hold: the bag is attached once: " .. tostring(native("ENTITY::GET_ENTITY_ATTACHED_TO", bag) == entry.thing))
    end
  end
end

local function rest(thing)
  native("ENTITY::DETACH_ENTITY", thing, false, false)
  native("ENTITY::SET_ENTITY_VISIBLE", thing, false)
  native("ENTITY::SET_ENTITY_COLLISION", thing, false, false, false)
  native("ENTITY::FREEZE_ENTITY_POSITION", thing, true)
end

-- Each frame
function M.update(now, me, wanted)
  for key, entry in pairs(used) do
    local has = there(entry.bag) and native("ENTITY::IS_ENTITY_ATTACHED", entry.bag) == true and native("ENTITY::GET_ENTITY_ATTACHED_TO", entry.bag) == entry.thing
    if not has then
      used[key], things[tostring(entry.thing)] = nil, nil
      if there(entry.thing) then
        rest(entry.thing)
        free[#free + 1] = entry.thing
      end
    end
  end
  if not wanted or making or #free >= SPARE or now < nextTry then return end
  for i = #free, 1, -1 do if not there(free[i]) then table.remove(free, i) end end
  if not model then
    model = vh.find_model(MODEL)
    if not model then
      nextTry = math.huge
      return log("hold: the game has no " .. MODEL)
    end
  end
  if not asked then
    asked, nextTry = true, now + 1000
    vh.emit("bagroom:load", string.format("%X", model))
    return
  end
  making, nextTry = true, now + AGAIN_MS
  vh.after(0, function()
    local at = native("ENTITY::GET_ENTITY_COORDS", me, true)
    local ok, thing = pcall(vh.spawn_object, model, {x = at.x, y = at.y, z = at.z - 3.0})
    making = nil
    if not ok or not there(thing) then return log("hold: none was made") end
    vh.entity_owner(thing, TAG)
    rest(thing)
    free[#free + 1] = thing
    nextTry = vh.ticks() + 1000  -- the next one not at once: making one takes the game a moment
    log("hold: one lies ready")
  end)
end

function M.clear()
  for _, entry in pairs(used) do
    if there(entry.bag) and native("ENTITY::IS_ENTITY_ATTACHED", entry.bag) == true and native("ENTITY::GET_ENTITY_ATTACHED_TO", entry.bag) == entry.thing then
      native("ENTITY::DETACH_ENTITY", entry.bag, true, true)
      native("PHYSICS::ACTIVATE_PHYSICS", entry.bag)
    end
    if there(entry.thing) then vh.delete_entity(entry.thing) end
  end
  for _, thing in ipairs(free) do if there(thing) then vh.delete_entity(thing) end end
  free, used, things = {}, {}, {}
end

-- What an earlier run of the mod left behind
for _, thing in ipairs(vh.entities_owned and vh.entities_owned(TAG) or {}) do if there(thing) then vh.delete_entity(thing) end end

return M
