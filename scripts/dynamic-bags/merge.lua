-- Two loot bags become one: what is in a bag the player picks up goes into the one they already carry
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local mission = require("mission_state")

local M = {}

-- Natives by id
local MOVE = 0x7145869C1D7EF209
local SET_MONEY = 0xBBBABB267446647A  -- VI_SET_LOOT_MONEY_FOR_ENTITY(entity, amount) -> bool

local EMPTY = -207439807  -- the item the game keeps in a bag without loot
local NO_SLOT = -1591664384  -- what the game answers for an item that doesn't go in a bag
local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua
local FULL = 2  -- the bags a player can carry
local READ_MS = 3000
local TRY_MS = 200
local CHECK_MS = 40
local SETTLE_MS = 1500  -- how long the loot may take to show up in the other bag
local DROP_MS = 1500
local REACH = 1.3  -- metres from a bag on the ground, with two carried
local STAND_MS = 400
local QUIET_MS = 3000  -- after a bag was put back on the player: it is not a new one
local AWAY = 4.0

local job  -- {from, into, other, phase, since}: one at a time
local quiet = 0  -- no new job for a bag picked up before this
local carried = {}  -- tostring(bag) -> bag: the loot bags the player had last frame
local first  -- the bag they have had longest
local avoid = {}  -- tostring(bag) -> bag: emptied already, or put down by the player
local pending  -- a bag that just came into their hands, until its turn comes
local near, lastLook = nil, 0  -- {bag, since}: the one they stand at
local onlyApart = false
local known = false  -- whether that is sure: loot has been moved one way or the other
local slotsLogged = {}

local function native(...) return vh.native(...) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end
local function holder(bag)
  if native("ENTITY::IS_ENTITY_ATTACHED", bag) ~= true then return nil end
  return hold.holder(bag)
end

local function lootOf(ped)
  local list = {}
  for _, bag in ipairs(bags.of(ped)) do
    if bags.is_loot(bag) then list[#list + 1] = bag end
  end
  return list
end

-- The loot in an open bag, and how many pieces that is
local function loot(open)
  local list, pieces = {}, 0
  for _, item in ipairs(open.items) do
    if bags.loot_kind(item.id) then
      list[#list + 1] = item
      pieces = pieces + item.amount
    end
  end
  return list, pieces
end

-- What the game says a kind of bag can hold, once in the log
local function logSlots(bag)
  local id = bags.item_id(bag)
  if not id or slotsLogged[id] then return end
  slotsLogged[id] = true
  local info, text = vh.buffer(64), {}
  if native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", id, info, 0) ~= true then return end
  local category = info:i32(4)
  for i = 0, math.min(native("ITEMDATABASE::_ITEMDATABASE_GET_HAS_SLOT_COUNT", category, 0) or 0, 20) - 1 do
    local slot = vh.buffer(16)
    if native("ITEMDATABASE::_ITEMDATABASE_GET_HAS_SLOT_INFO", category, i, slot, 0) == true then
      text[#text + 1] = string.format("%d (%d, %d)", slot:i32(0), slot:i32(4), slot:i32(8))
    end
  end
  log(string.format("merge: slots of bag %d: %s", id, table.concat(text, ", ")))
end

-- How many of an item still fit in a bag with `used` of its room taken
local function room(item, into, open, used)
  local each = bags.takes(item.id)
  local fits = each and math.max(math.floor((bags.ROOM - used) / each + 0.001), 0) or 0
  local slot = native("INVENTORY::_GET_DEFAULT_ITEM_SLOT_INFO", item.id, bags.item_id(into), 0)
  if not slot or slot == NO_SLOT or slot == 0 then slot = item.slot end
  local most = native("INVENTORY::_GET_ITEM_SLOT_MAX_COUNT", item.id, slot, 0) or -1
  if most < 0 then return math.min(fits, item.amount), slot end  -- no other limit
  for _, other in ipairs(open.items) do
    if other.id == item.id then most = most - other.amount end
  end
  return math.max(math.min(most, fits, item.amount), 0), slot
end

-- Moves what fits
local function pour(from, into, source, target)
  local moved, refused, cash = 0, false, false
  local used = bags.used(target.items, bags.money(into))
  for _, item in ipairs((loot(source))) do
    local left, slot = room(item, into, target, used)
    local size = left
    while left > 0 and size > 0 do
      size = math.min(size, left)
      if native(MOVE, source.inventory, target.inventory, item.guid, size, target.guid, slot, vh.buffer(32)) == true then
        moved, left, used = moved + size, left - size, used + size * bags.takes(item.id)
      else
        refused = true
        size = size // 2
      end
    end
  end
  local money = bags.money(from)
  if money > 0 then
    local had = bags.money(into)
    if native(SET_MONEY, into, had + money) == true then
      if native(SET_MONEY, from, 0) == true then cash = true else native(SET_MONEY, into, had) end
    end
  end
  return moved, refused, cash
end

local function finish(why)
  log("merge: " .. why)
  bags.emptying[tostring(job.from)] = nil
  job = nil
end

local function goTo(phase, now) job.phase, job.since, job.tried = phase, now, nil end

-- `other`: the second bag to try when this one is full, for a bag on the ground
local function start(from, into, other, onGround, now)
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, from)
  logSlots(into)
  job = {from = from, into = into, other = other, onGround = onGround, phase = "reading", since = now}
end

-- What couldn't be moved goes back on the player, in the second slot
local function putBack(me, why, now)
  local from, other = job.from, job.other
  if job.apart then
    quiet = now + QUIET_MS
    if holder(from) == nil and bags.count(me) < FULL then native("TASK::TASK_CARRIABLE", from, CONFIG, me, 0, 0) end
  end
  finish(why)
  if other then return start(from, other, nil, true, now) end
  avoid[tostring(from)] = from
end

-- Whether everybody is where they were: the player may throw either bag at any moment
local function asExpected(me, inAir)
  if not bags.there(job.from) or not bags.there(job.into) or holder(job.into) ~= me then return false end
  if inAir and (inAir == job.from or inAir == job.into) then return false end
  local has = holder(job.from)
  if job.onGround or job.apart then return has == nil or (job.phase == "putting down" and has == me) end
  return has == me
end

local function work(now, me, inAir)
  if job.phase == "checking" and (not bags.there(job.from) or not job.onGround and not job.apart and holder(job.from) == nil) and bags.there(job.into) then
    known = true  -- the game takes an emptied bag away by itself
    finish("two bags became one")
    return
  end
  if not asExpected(me, inAir) then
    if bags.there(job.from) and job.from ~= inAir and job.apart and bags.there(me) then job.other = nil return putBack(me, "called off", now) end
    return finish("called off")
  end
  if job.phase == "putting down" then
    if holder(job.from) == nil then goTo("reading", now)
    elseif now - job.since > DROP_MS then putBack(me, "the bag wouldn't come off", now) end
    return
  end
  if job.tried and now - job.tried < (job.phase == "checking" and CHECK_MS or TRY_MS) then return end
  job.tried = now
  local source, target = bags.open(job.from), bags.open(job.into)

  if job.phase == "reading" then
    local pieces = source and select(2, loot(source)) or 0
    local ready = source and target and target.guid and (pieces > 0 or bags.money(job.from) > 0)
    if not ready then
      if now - job.since > READ_MS then putBack(me, "no loot found in the new bag", now) end
      return
    end
    local together = source.inventory == target.inventory
    if together and onlyApart and not job.apart then
      job.apart = true
      goTo("putting down", now)
      native("PED::DETACH_CARRIABLE_ENTITY", job.from, false, false)
      return
    end
    bags.emptying[tostring(job.from)] = true
    if bags.unname then bags.unname(job.from) end
    local moved, refused, cash = pour(job.from, job.into, source, target)
    log(string.format("merge: %d of %d pieces, inventory %d to %d%s", moved, pieces, source.inventory, target.inventory, refused and ", some refused" or ""))
    if moved > 0 and (job.apart or refused) then known = true end  -- else see if it is really there
    if moved > 0 or cash then
      job.moved, job.left, job.grown = moved, pieces - moved, select(2, loot(target)) + moved
      goTo("checking", now)
      job.tried = now
    elseif refused and together and not job.apart and not known then
      onlyApart = true
    else
      if job.apart and not known then onlyApart = false end  -- it was just full
      putBack(me, "no room in the bag", now)
    end
  elseif job.phase == "checking" then
    if not source or not target then return end
    local pieces, others = select(2, loot(source)), 0
    for _, item in ipairs(source.items) do
      if item.id ~= EMPTY then others = others + 1 end
    end
    if others == 0 and bags.money(job.from) == 0 and select(2, loot(target)) >= job.grown then
      known = true
      bags.delete(job.from)
      finish("two bags became one")
    elseif now - job.since > SETTLE_MS and job.moved > 0 and pieces >= job.left + job.moved and source.inventory == target.inventory and not job.apart then
      onlyApart, known = true, false  -- it said yes and did nothing
      goTo("reading", now)
    elseif pieces > 0 and pieces <= job.left or now - job.since > SETTLE_MS then
      putBack(me, string.format("%d pieces and %d things in all stay in the new bag", pieces, others), now)
    end
  end
end

-- The same for the two bags of one of the crew
local ABSORB_MS = 2600
local tidying = {}
local TIDY_AFTER_MS, TIDY_AGAIN_MS = 2500, 10000
local TIDY_TRIES = 3
local TIDY_LONGEST_MS = 6000  -- how long they wait with a car for their bags to become one
local UNSEEN_MS = 1500
-- Each frame: nil while it is at it, "all" when everything is in their bags and the caught one is gone,
-- "rest" when it isn't
function M.absorbing(a, now)
  if not bags.there(a.bag) then
    log("merge: a bag went into theirs")
    return "all"
  end
  if now - a.since > ABSORB_MS then
    log(string.format("merge: %d pieces of a bag went into theirs, the rest stays in it: %s", a.moved or 0,
      a.refused and "the game refused" or a.seen and "it isn't empty yet" or a.read and "the game says it is empty" or "the game didn't say what is in it"))
    return "rest"
  end
  if now - a.tried < 60 then return nil end
  a.tried = now
  local source = bags.open(a.bag)
  if not source then return nil end
  a.read = true
  local list, pieces = loot(source)
  if pieces > 0 or bags.money(a.bag) > 0 then
    a.seen, a.empty = true, nil
    local into = a.into[1]
    if not into then
      log(string.format("merge: %d pieces of a bag went into theirs, their bags are full", a.moved or 0))
      return "rest"
    end
    local target = bags.there(into) and bags.open(into)
    if target and target.guid then
      local moved, refused, cash = pour(a.bag, into, source, target)
      a.refused = a.refused or refused
      if moved > 0 or cash then
        a.moved = (a.moved or 0) + moved
        a.last, a.expect = into, select(2, loot(target)) + moved
        return nil  -- look again what is left
      end
      if refused then return nil end  -- it may still be settling: again, until the time is up
    end
    table.remove(a.into, 1)
    return nil
  end
  local others, said = 0, false
  for _, item in ipairs(source.items) do
    if item.id ~= EMPTY then others = others + 1 else said = true end
  end
  -- No items at all means the game hasn't said yet what is in it
  if not a.seen and not said or others > 0 then return nil end
  if a.last then  -- gone from one bag, but is it in the other?
    local target = bags.there(a.last) and bags.open(a.last)
    if not target or select(2, loot(target)) < a.expect then return nil end
  end
  -- All of it is in the other bag
  if not a.last and not a.empty then
    a.empty = now  -- seen empty twice before it goes
    return nil
  end
  if not a.seen and now - a.empty < UNSEEN_MS then return nil end
  log(string.format("merge: %d pieces of a bag went into theirs", a.moved or 0))
  bags.delete(a.bag)
  return "all"
end

local function samePair(t, list)
  return t.one == list[1] and t.other == list[2] or t.one == list[2] and t.other == list[1]
end

-- Whether somebody has two bags that this hasn't dealt with yet
function M.has_to_tidy(ped, now)
  local list = lootOf(ped)
  if not list[2] then return false end
  local t = tidying[tostring(ped)]
  if not t or not samePair(t, list) then return true end
  return not t.done and (not t.since or now - t.since < TIDY_LONGEST_MS)
end

-- One of the crew with two bags fills up one of them from the other
local CREW_MS, lastCrew = 150, -1000
function M.crew(now, peds, inAir, busy)
  local working = false
  for _, t in pairs(tidying) do working = working or t.job ~= nil end
  if not working and now - lastCrew < CREW_MS then return end
  lastCrew = now
  for _, ped in ipairs(peds) do
    local key = tostring(ped)
    local list = lootOf(ped)
    local t = tidying[key]
    if not list[2] or inAir == list[1] or inAir == list[2] or busy(ped) then
      if t and t.job and not bags.there(t.job.bag) then log("merge: two bags of an ally became one") end
      if t then t.job, t.since = nil, nil end
    else
      if not t then
        t = {ped = ped, rest = 0}
        tidying[key] = t
      end
      if not samePair(t, list) then
        t.one, t.other, t.since, t.rest, t.job, t.done = list[1], list[2], nil, 0, nil, nil
      end
      t.since = t.since or now
      if t.job then
        local how = M.absorbing(t.job, now)
        if how then t.job, t.rest, t.done = nil, now + TIDY_AGAIN_MS, true end
      elseif not mission.on and now >= t.rest and now - t.since >= TIDY_AFTER_MS then
        t.rest = now + TIDY_AGAIN_MS
        local a, b = bags.open(list[1]), bags.open(list[2])
        if a and b and a.guid and b.guid then
          local first, second = bags.used(a.items, bags.money(list[1])), bags.used(b.items, bags.money(list[2]))
          local from, into = list[2], list[1]
          if first < second then from, into = into, from end
          -- What doesn't fit stays in the other bag
          local pair = string.format("%s %d %s %d", tostring(list[1]), first // 1, tostring(list[2]), second // 1)
          if pair ~= t.pair then
            t.pair, t.tries = pair, 0
            log(string.format("merge: an ally has two bags, %.0f%% and %.0f%% full%s", first * 100 / bags.ROOM, second * 100 / bags.ROOM,
              math.max(first, second) >= bags.ROOM and ": nothing more fits" or ""))
          end
          if math.max(first, second) >= bags.ROOM or t.tries >= TIDY_TRIES then t.done = true
          else
            t.tries = t.tries + 1
            t.job = {ped = ped, bag = from, into = {into}, since = now, tried = -TRY_MS}
          end
        end
      end
    end
  end
  for key, t in pairs(tidying) do
    if not bags.there(t.ped) then tidying[key] = nil end
  end
end

-- A bag on the ground that the player stands at, for when they can't pick it up
local function standingAt(now, me)
  if now - lastLook < TRY_MS then return nil end
  lastLook = now
  local at = coords(me)
  for key, bag in pairs(avoid) do
    if not bags.there(bag) or holder(bag) == nil and bags.apart(at, coords(bag)) > AWAY then avoid[key] = nil end
  end
  for _, bag in ipairs(bags.loose(at, REACH)) do
    if not avoid[tostring(bag)] then
      if not near or near.bag ~= bag then near = {bag = bag, since = now} end
      return now - near.since >= STAND_MS and bag or nil
    end
  end
  near = nil
  return nil
end

-- The game knows one size for all bags
local LEVEL_MS, LEVEL_TRIES = 300, 3
local lastLevel, levelFails = 0, 0
local function level(now, mine)
  if now - lastLevel < LEVEL_MS or levelFails >= LEVEL_TRIES then return end
  lastLevel = now
  local function state(bag)
    local open = bags.open(bag)
    return open and open.guid and {bag = bag, open = open, share = bags.share(open.items, bags.money(bag))} or nil
  end
  local a, b = state(mine[1]), state(mine[2])
  if not a or not b then return end
  if a.share < b.share then a, b = b, a end
  local over = a.share - 1
  if over <= 0.001 or b.share >= 1 then return end
  for _, item in ipairs((loot(a.open))) do
    local each = bags.takes(item.id)
    if each then
      local fits, slot = room(item, b.bag, b.open, b.share * bags.ROOM)
      local n = math.min(item.amount, fits, math.ceil(over * bags.ROOM / each - 0.001))
      if n > 0 then
        local ok = native(MOVE, a.open.inventory, b.open.inventory, item.guid, n, b.open.guid, slot, vh.buffer(32)) == true
        levelFails = ok and 0 or levelFails + 1
        log(string.format("merge: a bag was %.0f%% full: %d of %d go to the other, %.0f%% full: %s", a.share * 100, n, item.id, b.share * 100, ok and "done" or "the game refused"))
        return
      end
    end
  end
end

-- inAir: a bag being thrown, or nil
local CALM_MS, lastCalm = 100, -1000  -- with no bags being made one, a look now and then is enough
function M.update(now, me, inAir)
  if not job then
    if now - lastCalm < CALM_MS then return end
    lastCalm = now
  end
  local mine, nowCarried, new = lootOf(me), {}, nil
  if job and pending == job.from then pending = nil end
  for _, bag in ipairs(mine) do
    local key = tostring(bag)
    nowCarried[key] = bag
    if not carried[key] then new = bag end
  end
  if not (job and job.apart) then
    for key, bag in pairs(carried) do
      if not nowCarried[key] then avoid[key] = bag end  -- they threw or dropped it
    end
  end
  if not first or not nowCarried[tostring(first)] then
    first = nil
    for _, bag in ipairs(mine) do
      if bag ~= new or #mine == 1 then first = bag end
    end
  end
  carried = nowCarried
  if new and new ~= first and now >= quiet then pending = new end
  if pending and (not nowCarried[tostring(pending)] or pending == first) then pending = nil end
  if #mine < 2 then levelFails = 0 end

  if job then return work(now, me, inAir) end  -- one that has begun is finished, also when a mission starts
  if mission.on then
    pending, near = nil, nil
    return
  end
  if inAir or not first then return end
  if pending then
    start(pending, first, nil, false, now)
  elseif #mine >= FULL then
    level(now, mine)
    local bag = standingAt(now, me)
    if bag then start(bag, first, mine[1] ~= first and mine[1] or mine[2], true, now) end
  end
end

return M
