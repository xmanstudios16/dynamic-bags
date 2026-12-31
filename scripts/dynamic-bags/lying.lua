-- A bag of another mod that lies on the ground
local log = require("log")
local bags = require("bags")
local anims = require("anims")
local pick = require("pick")
local throw = require("throw")
local give = require("give")
local mission = require("mission_state")
local empty = require("empty")

local M = {}

local NEAR = 1.7  -- metres: a press counts for a bag this near
local NAMED = 6.0  -- and the button is kept on from here, as it shows from afar
local STILL = 0.3  -- metres a second: slower than this it lies there
local LOOK_MS = 200
local TAKES_MS, AFTER_MS = 500, 100  -- the game has so long to begin with the bag
local MOVES = 0.25  -- metres a second: the player is on the way to it
local LONGEST_MS = 3000  -- and has it by then
local TELL_MS = 400  -- the plugin forgets the bags when it hears nothing for 1.5 seconds

local calm = {}  -- tostring(bag) -> since when it lies still
local looked = -LOOK_MS
local useless = false  -- the game did nothing after a press
local named, namedAt = "", -TELL_MS
local told = {}  -- tostring(bag) -> what the log says of it
local theirs, press  -- the nearest bag; {bag, at}: its button was pressed
local wasDown = true
local otherUntil = 0  -- another mod has taken the press for something of its own
local OTHER_MS = 500

local function native(...) return vh.native(...) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end

-- An entity the way the plugin reads it, as in keep.lua
local function text(e) return tostring(e):match("%x+:%x+") end

-- The bags whose button the plugin has to look after
local function tell(now, me, list)
  local line = #list > 0 and text(me) .. " " .. table.concat(list, " ") or ""
  if line == named and (line == "" or now - namedAt < TELL_MS) then return end
  named, namedAt = line, now
  vh.emit("bagroom:loose", line)
end

vh.on("bagroom:pick", function(_, value)
  local button, take, why, found = tostring(value):match("^%x+:%x+ (%x+) (%x+) (%x+) (%x+)$")
  if not button then return end
  log(string.format("lying: the game's button: %d, taking it up: %d, kept from fading for reason %d, bag known: %d", tonumber(button, 16),
    tonumber(take, 16), tonumber(why, 16), tonumber(found, 16)))
end)

-- Notes the bags of other mods that lie still near the player, and which is the nearest
local function look(now, me, labels)
  local mine, space, list, best = coords(me), throw.has_room(me), {}, NEAR
  local dropping = throw.bag()
  theirs = nil
  for tag in pairs(labels) do
    -- A heist bag is marked empty before the player lets go of it
    for _, bag in ipairs(not empty.is(tag) and vh.entities_owned(tag) or {}) do
      local key = tostring(bag)
      local lies = bag ~= dropping and bags.there(bag) and bags.is_cargo(bag) and not bags.kept[key]
        and not bags.empty[key] and not bags.shells[key] and not bags.stored(bag)
        and native("ENTITY::IS_ENTITY_ATTACHED", bag) ~= true
      if lies and native("ENTITY::GET_ENTITY_SPEED", bag) <= STILL then calm[key] = calm[key] or now else calm[key] = nil end
      local off = calm[key] and not mission.on and bags.apart(mine, coords(bag)) or math.huge
      if off <= NAMED and space then
        if #list < 4 then list[#list + 1] = text(bag) end
        if off <= best then theirs, best = bag, off end
        if not told[key] then
          told[key] = true
          log(string.format("lying: %.1f m away, %s", off, bags.passport(bag)))
        end
      end
    end
  end
  if theirs then anims.load_picks() end
  tell(now, me, list)
  for key in pairs(told) do if not calm[key] then told[key] = nil end end
end

local STICK = 0.25  -- of the way out
local function steered(pad)
  if pad and (math.abs(pad.lx or 0) > STICK or math.abs(pad.ly or 0) > STICK) then return true end
  for _, name in ipairs({"W", "A", "S", "D"}) do if vh.key_down(name) then return true end end
  return false
end

-- Whether they take some small thing off the ground, such as a keycard
local SMALL = "gameplay@interaction_prop@pickup@sml_item_generic@default@%s@rh@pocket@ground"
local function takes_small(me)
  for _, pose in ipairs({"stand", "crouch"}) do
    for _, clip in ipairs({"rf_enter", "rf_base"}) do if vh.anim.playing(me, SMALL:format(pose), clip) then return true end end
  end
  return false
end

-- Whether the game's own button does what it says
local function watch(now, me)
  local pad = vh.pad()
  local down = pad and pad.y or vh.key_down("E") or false
  if down and not wasDown and theirs and not press and not pick.busy() and not throw.busy() and not give.busy() then press = {bag = theirs, at = now} end
  wasDown = down
  if press and now < otherUntil then
    log("lying: the press was for something else")
    press = nil
  end
  if not press then return end
  local bag = press.bag
  if not bags.there(bag) or pick.busy() or throw.bag() == bag or empty.is(tostring(vh.entity_owner(bag))) then press = nil
  elseif native("ENTITY::IS_ENTITY_ATTACHED", bag) == true then
    log(string.format("lying: the game's own button: it is taken after %d ms", now - press.at))
    press, useless = nil, false
  elseif native("PED::IS_PED_GETTING_INTO_A_VEHICLE", me) == true then press = nil  -- the same button gets into a car
  else
    -- On the way to it without being steered: the game has begun
    if not press.moved and now - press.at >= (useless and AFTER_MS or TAKES_MS) then
      press.moved = pick.game_does(me) or not useless and not steered(pad) and native("ENTITY::GET_ENTITY_SPEED", me) > MOVES
    end
    press.clip = press.clip or anims.picking(me) or takes_small(me)
    local ends = press.moved and LONGEST_MS or useless and AFTER_MS or TAKES_MS
    if now - press.at >= ends and press.clip then  -- they bent down for another thing, so the press wasn't for the bag
      log("lying: they picked something else up")
      press = nil
    elseif now - press.at >= ends then
      local ok = pick.start(bag, now, true, nil, true)
      log(string.format("lying: %d ms after the press the game hasn't taken it: %s", now - press.at, ok and "this mod goes on" or "they can't now"))
      useless, press = true, nil
    end
  end
end

-- labels: tag -> label, of the bags that other mods asked for (own.lua)
function M.update(now, me, labels)
  if next(labels) == nil then return end
  watch(now, me)
  if now - looked >= LOOK_MS then
    looked = now
    look(now, me, labels)
  end
end

function M.other(now) otherUntil = now + OTHER_MS end

function M.clear()
  if named ~= "" then vh.emit("bagroom:loose", "") end
  named, theirs, press = "", nil, nil
end

return M
