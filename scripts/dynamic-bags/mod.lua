-- Dynamic Bags: throws the bag you carry
local log = require("log")
local hold = require("hold")
local companion = require("companion")
local throw = require("throw")
local bagInfo = require("bags")
local weight = require("weight")
local trunk = require("trunk")
local anims = require("anims")
local merge = require("merge")
local boot = require("boot")
local guns = require("guns")
local nearguns = require("nearguns")
local room = require("room")
local mission = require("mission_state")
local pick = require("pick")
local pickupCurves = require("picks")
local give = require("give")
local straps = require("straps")
local drop = require("drop")
local own = require("own")
local words = require("words")
local empty = require("empty")

local SCAN_MS = 1000  -- how often to look after the bags nearby
local PERF_MS = 30000  -- how often to write down how long the mod takes
local nextPerf = PERF_MS
local MAX_BAGS = 12
local STOW_NEAR = 3.0  -- metres from an open trunk
local bags, order = {}, {}  -- the bags being watched: tostring(entity) -> {entity}, and their order
local lastScan = -SCAN_MS

-- Natives by id
local CARRIABLE_TYPE = 0xB40DF5812D83D419  -- ENTITY::VI_GET_CARRIABLE_ENTITY_TYPE(entity) -> int

local failed = {}
local function call(name, ...)
  local ok, result = pcall(vh.native, name, ...)
  if ok then return result end
  if not failed[name] then
    failed[name] = true
    log("native failed: " .. tostring(name) .. ": " .. tostring(result))
  end
  return nil
end

local function exists(entity)
  return entity ~= nil and call("ENTITY::DOES_ENTITY_EXIST", entity) == true
end

local function watch(entity)
  local key = tostring(entity)
  if bags[key] or #order >= MAX_BAGS then return end
  if not bagInfo.KINDS[call(CARRIABLE_TYPE, entity)] then return end
  bagInfo.meet(entity)
  bags[key] = {entity = entity}
  order[#order + 1] = key
end

local function forgetGone()
  local kept = {}
  for _, key in ipairs(order) do
    if exists(bags[key].entity) then kept[#kept + 1] = key else bags[key] = nil end
  end
  order = kept
end

-- Lets go of a bag that is stuck on somebody
local GHOST_MS = 3000
local function dropGhosts(now)
  for _, key in ipairs(order) do
    local bag = bags[key]
    local e = bag.entity
    local ghost = false
    if exists(e) and e ~= throw.bag() and call("ENTITY::IS_ENTITY_ATTACHED", e) == true then
      local holder = hold.holder(e)
      if holder and call("ENTITY::IS_ENTITY_A_PED", holder) == true then
        local theirs = bagInfo.of(holder)
        ghost = bagInfo.count(holder) <= #theirs  -- else there is one we don't know the slot of
        for _, other in ipairs(theirs) do ghost = ghost and other ~= e end
      end
    end
    bag.ghost = ghost and (bag.ghost or now) or nil
    if ghost and now - bag.ghost >= GHOST_MS then
      bag.ghost = nil
      log("a bag was stuck on somebody: " .. key)
      call("ENTITY::DETACH_ENTITY", e, true, true)
      call("PHYSICS::ACTIVATE_PHYSICS", e)
    end
  end
end

vh.on_unload(function() throw.drop() straps.stop() drop.clear() pick.clear() give.clear() boot.clear() guns.clear() words.clear() own.clear() hold.clear() end)  -- a new version of the mod must not leave a bag hanging on somebody
local function throwNow()
  if pick.busy() or give.busy() then return end
  local ok, handlingBankGear = pcall(function() return vh.import("scores-of-leonida").hands_busy() end)
  if ok and handlingBankGear then return end
  companion.throw(vh.ticks())
end
vh.hotkey("PAGEDOWN", throwNow)
vh.hotkey("G", function() if companion.canThrow() then throwNow() end end)

-- A tap on L1 throws, unless the game uses it to pick something up
local TAP_MS, PICKUP_GRACE_MS = 220, 175
local HOLSTER = vh.joaat("INPUT_TOGGLE_HOLSTER")
local l1, released, wasL1Down, l1Player
local heldOff = false
local anybody = false  -- somebody has a bag: one may be moved soon
local READY_MS, ready, readyAt = 100, false, nil
local nextLoad = 0  -- when to ask for the throwing animations again

-- Whether the button of the game's wheel is held
local wheelSince, pressed
local function wheelHeld(now)
  local pad = pressed  -- as readPad saw it in this frame
  if not (pad and pad.lb or vh.key_down("TAB")) then wheelSince = nil return false end
  wheelSince = wheelSince or now
  return now - wheelSince >= TAP_MS
end

local function readPad(now, me)
  local pad = vh.pad()
  pressed = pad
  if not readyAt or now - readyAt >= READY_MS or l1 or released or l1Player ~= me or pad and pad.lb or throw.busy() then
    readyAt, ready = now, companion.canThrow()
  end
  if l1Player ~= me then
    l1Player = me
    l1, released, wasL1Down = nil, nil, pad and pad.lb == true
  end
  if ready then vh.block_input("G") end
  if ready ~= heldOff then
    heldOff = ready
    log(ready and "L1 bag action available" or "L1 is the game's")
  end
  if not pad then
    l1, released, wasL1Down = nil, nil, false
    return
  end

  -- A tap that is over: with a gun near, the bag waits for what the game does with it
  if released then
    local near = released.near
    if not ready or nearguns.started(me, released.weapons) or near and nearguns.gone(me, near) then
      log("L1 was the game's: something was picked up")
      released = nil
    elseif not pad.lb and now >= released.after then
      released = nil
      if near and near.what == "gun" then
        nearguns.not_taken(near)
        log("L1 was for a gun, but the game took none")
      else throwNow() end
    end
  end

  local waiting = released and released.near and released.near.what == "maybe"
  if pad.lb and not wasL1Down and ready and not waiting then  -- a second tap while a throw waits doesn't put it off
    released = nil
    l1 = {since=now, spoilt=pad.rb == true, weapons=nearguns.snapshot(me), near=not throw.busy() and nearguns.at_press(me) or nil}
  elseif pad.lb and l1 then
    l1.spoilt = l1.spoilt or pad.rb or not ready or nearguns.started(me, l1.weapons)
  elseif not pad.lb and l1 then
    if ready and not l1.spoilt and now-l1.since < TAP_MS then
      released = {after=l1.near and l1.since+nearguns.WAIT_MS or now+PICKUP_GRACE_MS, weapons=l1.weapons, near=l1.near}
    end
    l1 = nil
  end
  wasL1Down = pad.lb == true

  -- Keep the game's pickup and weapon-swap controls live, even when a throw is available
  if ready then
    call("PAD::DISABLE_CONTROL_ACTION", 0, HOLSTER, true)
  end
end

-- An error in one part must not turn off the whole mod: a bag would stay where it hangs
local errors = 0
local timed = require("settings").log == true
local spent, frames = {}, 0  -- part -> seconds, for the log
local function run(clear, part, ...)
  local began = timed and os.clock()
  local ok, why = pcall(part, ...)
  if began then spent[part] = (spent[part] or 0) + os.clock() - began end
  if ok then return end
  errors = errors + 1
  if errors <= 5 then vh.log("error, the mod goes on: " .. tostring(why)) end
  if clear then pcall(clear) end
end

-- For the log: how long each part takes in a frame, the longest first
local PARTS = {[hold.update] = "hold", [mission.update] = "mission", [readPad] = "button", [throw.update] = "throw", [pick.update] = "pick",
  [give.update] = "give", [weight.update] = "weight", [room.update] = "room", [trunk.update] = "trunk", [drop.update] = "drop",
  [own.update] = "own", [words.update] = "words", [merge.update] = "merge", [merge.crew] = "crew's bags"}
local function parts()
  local list, sum = {}, 0
  for part, took in pairs(spent) do
    list[#list + 1] = {PARTS[part] or "?", took * 1000 / math.max(frames, 1)}
    sum = sum + list[#list][2]
  end
  table.sort(list, function(a, b) return a[2] > b[2] end)
  local text = {}
  for i = 1, math.min(#list, 8) do text[i] = string.format("%s %.2f", list[i][1], list[i][2]) end
  spent, frames = {}, 0
  return string.format("%.2f in its parts: %s", sum, table.concat(text, ", "))
end

-- ViceLua shows a notice on the screen when a mod's average time goes over 5 ms
local CALM, PART = 2.0, 30  -- ms, and ViceLua adds the PARTth part of each frame to its average
local mean, took, counted, longest = 0.0, 0.0, 0, 0.0
local function calm()
  if not vh.perf then return end
  local average = vh.perf()
  local last = math.max((average - mean) * PART + mean, 0)
  took, counted, longest = took + last, counted + 1, math.max(longest, last)
  mean = average
  if average > CALM or counted == 1 then
    vh.perf("reset")
    mean = 0.0
  end
end

PARTS[calm] = "time"
local WATCH_MS, lastWatch = 250, -1000
vh.on_frame(function()
  run(nil, calm)
  local me = call("PLAYER::PLAYER_PED_ID")
  if not exists(me) then return end
  local now = vh.ticks()
  nearguns.prepare(now)
  bagInfo.new_frame()
  frames = frames + 1
  run(nil, hold.update, now, me, anybody)
  run(nil, mission.update, now)
  run(nil, readPad, now, me)
  run(throw.reset, throw.update, now)
  run(pick.clear, pick.update, now)
  run(give.clear, give.update, now)
  local everyone = companion.peds()
  everyone[#everyone + 1] = me
  if now >= nextLoad then
    nextLoad = now + 1000
    anybody = false
    for _, ped in ipairs(everyone) do
      if bagInfo.of(ped)[1] then
        anybody = true
        anims.load()
        straps.load()
        break
      end
    end
  end
  run(nil, weight.update, now, mission.on and {} or everyone)
  run(nil, room.update, now, me)
  run(nil, trunk.update, now, me, companion.crew(), throw.bag())
  if bagInfo.any_others() or drop.busy() then run(drop.clear, drop.update, now, me, wheelHeld(now) or companion.own_at_trunk(now, STOW_NEAR) ~= nil) end
  run(nil, own.update, now, me)
  run(nil, words.update, now, me)
  run(nil, merge.update, now, me, throw.bag() or give.bag())
  run(nil, merge.crew, now, companion.peds(), throw.bag(), trunk.busy)
  if now - lastWatch >= WATCH_MS then
    lastWatch = now
    local partner = companion.partner()
    for _, bag in ipairs(bagInfo.of(me)) do watch(bag) end
    for _, bag in ipairs(partner and bagInfo.of(partner) or {}) do watch(bag) end
  end
  if throw.bag() then watch(throw.bag()) end
  if now - lastScan >= SCAN_MS then
    lastScan = now
    forgetGone()
    if not mission.on then dropGhosts(now) end  -- a mission may hang one on somebody itself
  end
  if now >= nextPerf then
    nextPerf = now + PERF_MS
    if vh.perf then log(string.format("time: %.2f ms a frame, %.2f at most", took / math.max(counted, 1), longest) .. ", " .. parts()) end
    took, counted, longest = 0.0, 0, 0.0
  end
end)

-- Other mods can ask for this: bags they have tagged are left alone (bags.lua, M.owned)
vh.exports.own_bags = function() return 15 end
-- They count in the trunk like the others
vh.exports.can_stow = function() return companion.own_at_trunk(vh.ticks()) ~= nil end
vh.exports.stowed_own = boot.own_in_trunks  -- how many of them lie in trunks now
vh.exports.stow = function() return companion.stow_own(vh.ticks()) end

-- The player picks up the bag that lies before them
vh.exports.pick_up = function(tag, waits) return own.pick_up(tag, vh.ticks(), waits == true) end
-- Whether the player has a bag with this tag and the movement of picking it up is over
vh.exports.is_up = function(tag) return own.up(tag) end
vh.exports.pick_pending = own.pick_pending
-- For a mod whose own prompt was just answered with the pick-up button
vh.exports.not_for_bag = function() own.not_for_bag(vh.ticks()) end
-- What was in that mod's bags with this tag is in use
vh.exports.set_empty = function(tag, on) return empty.set(tag, on ~= false, vh.ticks()) end
-- Whether a bag with this tag was let go of and lies still
vh.exports.is_down = function(tag) return own.down(tag, vh.ticks()) end
-- Whether the player's hands have a place for one more bag
vh.exports.has_place = function() return throw.has_room(vh.native("PLAYER::PLAYER_PED_ID")) end
-- The player lets the bag they carry drop next to them, with what is in it
vh.exports.put_down = function() return not pick.busy() and not give.busy() and companion.put_down(vh.ticks()) end
-- Money, at most a full bag of it, at once
vh.exports.give_full = function(value, handoff, display) return give.start(value, vh.ticks(), handoff == true, display) end
vh.exports.give_commit = function() return give.commit(vh.ticks()) end
vh.exports.give_state = give.state
vh.exports.give_value = give.value
vh.exports.give_receipt = give.receipt
vh.exports.cash_wear_curve = function(inHand)
  local curve = pickupCurves[inHand and "hand mid" or "back mid"]
  return {rows = curve.rows, first = curve.from, last = curve.to}
end
vh.exports.give_release = give.release
vh.exports.has_carried_bag = function() return bagInfo.of(vh.native("PLAYER::PLAYER_PED_ID"))[1] ~= nil end
-- The game loads these models ahead
local loads = false
vh.on("bagroom:loads", function() loads = true end)
vh.emit("bagroom:load", "0")  -- whether it is there: it says so with the event above
vh.exports.load_models = function(names)
  if type(names) ~= "table" or not names[1] then return false end
  if not loads then
    log("models: the BagRoom plugin doesn't load any")
    return false
  end
  for _, name in ipairs(names) do
    local model = type(name) == "string" and vh.find_model(name)
    if model then vh.emit("bagroom:load", string.format("%X", model))
    else log("models: there is none called " .. tostring(name)) end
  end
  log("models: " .. #names .. " to load ahead")
  return true
end

-- A bag that looks like the character's own, for another mod
vh.exports.give_own = function(kg, label, place) return own.give(kg, label, place, vh.ticks()) end
vh.exports.own_state = own.state
-- The same bag as a plain thing that nobody can pick up, fixed at `place`
vh.exports.make_prop = function(tag, place, free) return own.prop(tag, place, free == true) end

log("ready: L1 or G throws your bag")
