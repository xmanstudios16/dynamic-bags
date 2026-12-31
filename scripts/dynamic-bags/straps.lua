-- The straps of a loot bag only show while the bag plays a clip
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local anims = require("anims")

local M = {}

local CARRY = "gameplay@interaction_prop@carry@med_duffle@"
local GROUND = {CARRY .. "common", "idle_ground_duffle"}  -- the game's own, for a bag that lies somewhere
local BACK = {CARRY .. "default@back", "grip_duffle"}  -- and for one that is worn, by its strap
local GRIP = {back = BACK, left = {CARRY.."default@lh", "grip_duffle"}, right = {CARRY.."default@rh", "grip_duffle"}}
local GRIP_CHECK_MS = 100
local CHECK_MS = 120  -- after this a thrown bag has to have moved
local MOVES = 0.3  -- of the way it should have come by then
local LOOK_MS, LIES_LOOK_MS = 250, 100
local REST_MS = 100  -- between the end of one clip and the start of the next
local LONGEST_MS = 600000
local SIDE_MS, GONE_MS = 500, 600  -- the game moves the bag itself when it is stowed or changes hands

local worn = {}
local loose  -- the last bag thrown at nobody
local held = {}  -- tostring(bag) -> the strap transition for that caught bag

local function native(...) return vh.native(...) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end
local function holder(bag)
  return native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
end

function M.load()
  vh.anim.request(GROUND[1])
  for _, grip in pairs(GRIP) do vh.anim.request(grip[1]) end
end

local function clearHeld(key)
  local h = held[key]
  if not h then return end
  held[key] = nil
  if not bags.there(h.bag) then return end
  if h.act then h.act:still(h.bag)
  elseif h.dict then vh.anim.stop(h.bag, h.dict, h.clip, 0.1) end
end

function M.thrown(bag, speed, now)
  clearHeld(tostring(bag))
  if loose and loose.bag == bag then M.quit(bag) end
  local dict, clip = GROUND[1], GROUND[2]
  local around = false  -- whatever it still has from being carried ends first
  for _, c in pairs(GRIP) do
    if c[1] ~= dict and vh.anim.playing(bag, c[1], c[2]) then
      vh.anim.stop(bag, c[1], c[2], 0.0)
      around = true
    end
  end
  worn[tostring(bag)] = nil
  if not vh.anim.request(dict) then return end
  if not around then anims.loop(bag, dict, clip) end
  log("straps: thrown, outfit " .. bags.outfit_of(bag))
  local fast = math.sqrt(speed.x ^ 2 + speed.y ^ 2 + speed.z ^ 2)
  loose = {bag = bag, dict = dict, clip = clip, speed = speed, far = fast * CHECK_MS / 1000 * MOVES, since = now, at = coords(bag), look = now + CHECK_MS,
    start = around and now + REST_MS or nil}
end

-- A scripted throw keeps the bag on a pivot
function M.inFlight(bag, on)
  local dict, clip = GROUND[1], GROUND[2]
  if on then
    clearHeld(tostring(bag))
    if vh.anim.request(dict) then anims.loop(bag, dict, clip) end
  elseif vh.anim.playing(bag, dict, clip) then
    vh.anim.stop(bag, dict, clip, 0.06)
  end
end

-- One that lies on the ground, for as long as nobody has it
function M.lies(bag)
  if loose and loose.bag == bag or not vh.anim.request(GROUND[1]) then return end
  if loose and bags.there(loose.bag) then vh.anim.stop(loose.bag, loose.dict, loose.clip, 0.1) end
  local now = vh.ticks()
  anims.loop(bag, GROUND[1], GROUND[2])
  loose = {bag = bag, dict = GROUND[1], clip = GROUND[2], since = now, look = now, checked = true}
end

-- One that became a plain thing where it lies: it keeps the clip for that
function M.stays(bag)
  if vh.anim.playing(bag, GROUND[1], GROUND[2]) or not vh.anim.request(GROUND[1]) then return end
  if loose and loose.bag == bag then loose = nil end
  log("straps: the bag that lies there gets its clip again")
  M.lies(bag)
end

-- It is about to get another clip: what it has from here ends first
function M.quit(bag)
  if not loose or loose.bag ~= bag then return end
  vh.anim.stop(bag, loose.dict, loose.clip, 0.0)
  loose = nil
end

local function carryStrap(h, now)
  local side = anims.side(h.ped, h.bag)
  h.look = now+GRIP_CHECK_MS
  if h.side and side ~= h.side then
    if h.candidate ~= side then h.candidate, h.since = side, now; return end
    if now-h.since < 145 then return end
  end
  h.candidate = nil
  local dict, clip = GRIP[side][1], GRIP[side][2]
  if not vh.anim.request(dict) then return end
  if h.act then
    if h.act.gripLoop == dict then h.act.gripLoop = nil end
    h.act:still(h.bag)
    h.act = nil
  end
  if h.dict and h.dict ~= dict then vh.anim.stop(h.bag, h.dict, h.clip, 0.12) end
  if side ~= h.side then
    h.retries = 0
    log("straps: caught into the " .. side .. " carry clip")
  end
  if not vh.anim.playing(h.bag, dict, clip) and h.retries < 3 then
    anims.loop(h.bag, dict, clip)
    h.retries = h.retries+1
  end
  h.dict, h.clip, h.side = dict, clip, side
end

-- Switch when the carry task attaches the bag, for the player and companions
function M.caught(bag, ped, act, now)
  local key = tostring(bag)
  held[key] = {bag=bag, ped=ped, act=act, look=now, till=now+LONGEST_MS}
  carryStrap(held[key], now)
end

-- A bag of another mod isn't always one that was caught
function M.wear(others, me, now)
  for key, bag in pairs(others) do
    local w = worn[key]
    if bags.there(bag) and holder(bag) == me then
      local side = anims.side(me, bag)
      local caught = held[key]
      if w then
        w.other = w.side ~= side and (w.other or now) or nil
        local plays = vh.anim.playing(bag, w.dict, w.clip)
        w.gone = not plays and (w.gone or now) or nil
        if w.check and now >= w.check then
          if w.again <= 3 then log("straps: the clip on another mod's bag plays: " .. tostring(plays)) end
          w.check = nil
        end
      end
      local due = not w or w.other and now - w.other >= SIDE_MS or w.gone and now - w.gone >= GONE_MS
      if not caught and due and vh.anim.request(GRIP[side][1]) then
        if w and w.dict ~= GRIP[side][1] then vh.anim.stop(bag, w.dict, w.clip, 0.1) end
        if not w then log("straps: " .. side .. ", on another mod's bag") end
        worn[key] = {bag = bag, dict = GRIP[side][1], clip = GRIP[side][2], side = side, check = now + CHECK_MS, again = (w and w.again or 0) + 1}
        anims.loop(bag, GRIP[side][1], GRIP[side][2])
      end
    elseif w then
      if bags.there(bag) and not (loose and loose.bag == bag) then vh.anim.stop(bag, w.dict, w.clip, 0.1) end
      worn[key] = nil
    end
  end
end

local function watchLoose(now)
  local t = loose
  if t.checked and now < (t.next or 0) then return end
  t.next = now + LIES_LOOK_MS
  if not bags.there(t.bag) then loose = nil return end
  if holder(t.bag) or now - t.since > LONGEST_MS then
    vh.anim.stop(t.bag, t.dict, t.clip, 0.1)
    loose = nil
  elseif t.start then
    if now < t.start then return end
    anims.loop(t.bag, t.dict, t.clip)
    t.start, t.at, t.look = nil, coords(t.bag), now + CHECK_MS
  elseif not t.checked and now >= t.look then
    t.checked = true
    if bags.apart(coords(t.bag), t.at) < t.far then
      loose = nil
      log("straps: the bag doesn't fly with a clip on: it goes without")
      vh.anim.stop(t.bag, t.dict, t.clip, 0.0)
      native("PHYSICS::ACTIVATE_PHYSICS", t.bag)
      native("ENTITY::SET_ENTITY_VELOCITY", t.bag, t.speed)
    else log("straps: the thrown bag has its clip: " .. tostring(vh.anim.playing(t.bag, t.dict, t.clip))) end
  elseif t.checked and now >= t.look then
    t.look = now + LOOK_MS
    if vh.anim.playing(t.bag, BACK[1], BACK[2]) then
      log("straps: the strap was still around somebody: it comes off")
      vh.anim.stop(t.bag, BACK[1], BACK[2], 0.0)
    elseif not vh.anim.playing(t.bag, t.dict, t.clip) then
      t.again = (t.again or 0) + 1
      if t.again <= 5 then anims.loop(t.bag, t.dict, t.clip) end
    end
  end
end

function M.update(now)
  if loose then watchLoose(now) end
  for key, h in pairs(held) do
    if now >= h.look then
      if not bags.there(h.bag) or not bags.there(h.ped) or now > h.till or holder(h.bag) ~= h.ped then
        held[key] = nil
      else carryStrap(h, now) end
    end
  end
end

function M.clear()
  if loose and bags.there(loose.bag) then vh.anim.stop(loose.bag, loose.dict, loose.clip, 0.1) end
  loose = nil
  for key in pairs(held) do clearHeld(key) end
end

-- The mod is reloaded
function M.stop()
  M.clear()
  for _, w in pairs(worn) do if bags.there(w.bag) then vh.anim.stop(w.bag, w.dict, w.clip, 0.1) end end
  worn = {}
end

return M
