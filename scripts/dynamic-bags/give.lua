-- For other mods: money that fills a bag at once, like a cart in a vault
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local boot = require("boot")
local items = require("items")
local throw = require("throw")
local pick = require("pick")
local mission = require("mission_state")
local PIECES = require("loot")

local M = {}

local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua
local ITEM_MS, BILLS_MS = 2000, 2000  -- how long the game may take to add things
local GAME_MS = 150  -- how long it may take to give the player a bag for the item by itself
local MADE_MS, LINK_MS = 6000, 2000
local AGAIN_MS = 200
local VISUAL_MS = 4500
local EMPTY_MS = 500  -- for the bills to be gone before the bag they were in goes

local job
local state, resultBag, resultValue = "done", nil, nil

local function native(...) return vh.native(...) end
local function player() return native("PLAYER::PLAYER_PED_ID") end

function M.state() return state end
function M.value() return state == "done" and resultValue or nil end

function M.receipt()
  if state ~= "done" or not resultBag or not bags.there(resultBag) then return nil end
  local handle = vh.buffer(16)
  handle:set_entity(0, resultBag)
  return string.format("%016X%016X", handle:i64(0), handle:i64(8))
end
function M.busy() return job ~= nil or resultBag ~= nil end

function M.release()
  if resultBag and bags.there(resultBag) then
    native("ENTITY::SET_ENTITY_VISIBLE", resultBag, true)
    native("ENTITY::RESET_ENTITY_ALPHA", resultBag)
  end
  resultBag = nil
end
-- A bag that is not yet the one with the money: nobody may empty it into another
function M.bag() return job and job.bag or resultBag end

-- The fewest bills that are worth `value`
local function billsFor(value)
  local kinds, list = {}, {}
  for item in pairs(bags.BILLS) do if item ~= bags.SMALLEST then kinds[#kinds + 1] = {item = item, worth = bags.price(item)} end end
  table.sort(kinds, function(a, b) return a.worth > b.worth end)
  for i, kind in ipairs(kinds) do
    local n = i < #kinds and value // kind.worth or -(-value // kind.worth)
    if n > 0 then list[#list + 1] = {kind.item, n} end
    value = value - n * kind.worth
  end
  return list
end

local function phase(name, now) job.phase, job.since = name, now end

local function worth() return bags.bills(bags.items_of(job.inventory, job.guid) or {}) end

local function addBills(now)
  job.before = worth()
  for _, bill in ipairs(job.bills) do items.add(job.inventory, job.guid, bags.IN_BAG, bill[1], bill[2]) end
  phase("bills", now)
end

local function done(text, bag)
  log("give: " .. text)
  resultBag = job.handoff and bag or nil
  resultValue = job.gained
  if resultBag then
    if resultBag ~= job.adopted then native("ENTITY::SET_ENTITY_ALPHA", resultBag, 0, false) end
    local hidden = resultBag
    vh.after(1800, function()
      if resultBag == hidden then M.release() end
    end)
  end
  state, job = "done", nil
end

local function fail(text)
  log("give: failed: " .. text)
  -- What was put in the inventory for a new bag goes again
  if job.new and job.guid then
    local inventory, guid, id = job.inventory, job.guid, job.item
    for _, item in ipairs(bags.items_of(inventory, guid) or {}) do items.remove(inventory, item.guid, item.id, item.amount) end
    vh.after(EMPTY_MS, function()
      if #(bags.items_of(inventory, guid) or {1}) == 0 then items.remove(inventory, guid, id, 1) end
    end)
  end
  if job.bag and bags.there(job.bag) then bags.delete(job.bag) end
  state, job, resultBag = "failed", nil, nil
end

local function displayOf(ticket)
  if type(ticket) ~= "string" or #ticket ~= 32 or not ticket:match("^%x+$") then return nil end
  local handle = vh.buffer(16)
  handle:set_i64(0, tonumber("0x"..ticket:sub(1,16)))
  handle:set_i64(8, tonumber("0x"..ticket:sub(17,32)))
  local bag = handle:entity(0)
  if not bag or not bags.there(bag) or not tostring(vh.entity_owner(bag)):match(":prop$") then return nil end
  return bag
end

function M.start(value, now, handoff, display)
  value = math.type(value) == "integer" and value or math.tointeger(tonumber(value) or 0) or 0
  local bills = value > 0 and value <= PIECES.cash and billsFor(value)
  if M.busy() or not bills or mission.on or throw.busy() or pick.busy() or not items.on() then return false end
  local me = player()
  if native("PED::IS_PED_IN_ANY_VEHICLE", me, false, false, false) then return false end
  resultBag, resultValue = nil, nil
  for _, bag in ipairs(bags.of(me)) do
    local open = not handoff and bags.is_loot(bag) and bags.open(bag)
    if open and open.guid and bags.share(open.items, bags.money(bag)) + value / PIECES.cash <= 1.001 then
      state, job = "busy", {me = me, value = value, bills = bills, inventory = open.inventory, guid = open.guid, carried = bag}
      addBills(now)
      return true
    end
  end
  if not throw.has_room(me) then return false end
  local item = bags.item_for(me)
  local to = bags.home_of(me, item)
  if not to then
    log("give: the place of a carried bag isn't known")
    return false
  end
  local had, carried = bags.in_hands(to), {}
  for _, bag in ipairs(bags.of(me)) do carried[tostring(bag)] = true end
  state, job = "busy", {me = me, value = value, bills = bills, new = true, item = item, inventory = to.inventory, to = to, had = had, carried_before = carried, handoff = handoff}
  if handoff then job.visual = displayOf(display) end
  items.add(to.inventory, to.parent, to.slot, item, 1)
  phase("item", now)
  log(string.format("give: $%d in a new bag, item %d, inventory %d, slot %d", value, item, to.inventory, to.slot))
  return true
end

-- The bag in the player's hands that stands for the new item: one the game has made
local function gamesBag()
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  for _, bag in ipairs(bags.of(job.me)) do
    if not job.carried_before[tostring(bag)] and bag ~= job.bag then
      native(bags.ITEM_OF, bag, inventory, guid)
      if bags.key(guid) == bags.key(job.guid) then return bag end
    end
  end
  return nil
end

local function attachBag(bag, now, show)
  job.bag = bag
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, job.me)
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, bag)
  native("ENTITY::FREEZE_ENTITY_POSITION", bag, false)
  bags.look_full(bag, bags.looks(bags.items_of(job.inventory, job.guid)))
  native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
  if job.handoff and not show then native("ENTITY::SET_ENTITY_ALPHA", bag, 0, false)
  else native("ENTITY::RESET_ENTITY_ALPHA", bag) end
  native("TASK::TASK_CARRIABLE", bag, CONFIG, job.me, 0, 0)
  phase("hands", now)
end

-- For the log: how far the bag jumps, seen from the player
local traced
local TRACE_MS = 600
local function seen(t) return native("ENTITY::GET_OFFSET_FROM_ENTITY_GIVEN_WORLD_COORDS", t.me, native("ENTITY::GET_ENTITY_COORDS", t.bag, true)) end
function M.trace(bag, me, now)
  traced = {bag = bag, me = me, since = now, most = 0, when = 0}
  traced.at = seen(traced)
  traced.first = traced.at
end
local function watch(now)
  local t = traced
  if not bags.there(t.bag) or not bags.there(t.me) then traced = nil return end
  local at = seen(t)
  local step = bags.apart(at, t.at)
  if step > t.most then t.most, t.when = step, now - t.since end
  t.at = at
  if now - t.since >= TRACE_MS then
    log(string.format("give: handed over at %.2f %.2f %.2f, then at %.2f %.2f %.2f, biggest step %.2f m after %d ms", t.first.x, t.first.y, t.first.z, at.x, at.y, at.z, t.most, t.when))
    traced = nil
  end
end

-- Called at the carry clip's contact frame, after the display bag has reached its slot
function M.commit(now)
  if not job or job.phase ~= "visual" or not bags.there(job.visual) then return false end
  local bag = job.visual
  job.adopted = bag
  M.trace(bag, job.me, now)
  native("ENTITY::DETACH_ENTITY", bag, true, true)
  attachBag(bag, now, true)
  return true
end

local function makeCarrier(me, now)
  phase("making", now)
  local at = native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", me, {x = 0.35, y = 0.15, z = -0.3})
  local outfit = bags.outfit_for(job.item)
  local mine = job
  vh.after(0, function()
    local bag, why = nil, "no outfit"
    if outfit then bag, why = boot.make_bag(outfit, at) end
    if job ~= mine then
      if bag and bags.there(bag) then bags.delete(bag) end
      return
    end
    job.bag, job.why = bag, bag and "" or tostring(why)
  end)
end

function M.update(now)
  if traced then watch(now) end
  if not job then return end
  local me, age = job.me, now - job.since
  if not bags.there(me) then return fail("the player is gone") end
  if job.phase == "item" then
    for key, item in pairs(bags.in_hands(job.to)) do
      if not job.had[key] then job.guid = item.guid end
    end
    if job.guid then addBills(now) elseif age > ITEM_MS then fail("the game added no bag") end
  elseif job.phase == "bills" then
    job.gained = worth()-job.before
    if job.gained >= job.value then
      if job.carried then
        if bags.there(job.carried) then bags.look_full(job.carried, bags.looks(bags.items_of(job.inventory, job.guid))) end
        return done(string.format("$%d in the bag they carry", job.value))
      end
      phase("game", now)
    elseif age > BILLS_MS and job.new and job.gained > 0 then
      log(string.format("give: the game added only $%d of $%d", job.gained, job.value))
      phase("game", now)
    elseif age > BILLS_MS then
      fail(string.format("the game added $%d of $%d", worth() - job.before, job.value))
    end
  elseif job.phase == "game" then
    local bag = gamesBag()
    if bag then
      bags.look_full(bag, bags.looks(bags.items_of(job.inventory, job.guid)))
      return done("the game made the bag itself", bag)
    elseif job.visual and bags.there(job.visual) then
      phase("visual", now)
    elseif age > GAME_MS then
      makeCarrier(me, now)
    end
  elseif job.phase == "visual" then
    local bag = gamesBag()
    if bag then
      bags.look_full(bag, bags.looks(bags.items_of(job.inventory, job.guid)))
      return done("the game made the bag itself", bag)
    elseif not bags.there(job.visual) then makeCarrier(me, now)
    elseif age > VISUAL_MS then
      -- The cutscene did not release the display bag
      makeCarrier(me, now)
    end
  elseif job.phase == "making" then
    if job.bag then
      attachBag(job.bag, now, false)
    elseif job.why then fail("no bag: " .. job.why)
    elseif age > MADE_MS then fail("making the bag took too long") end
  elseif job.phase == "hands" then
    if not bags.there(job.bag) then return fail("the bag is gone") end
    if not job.handoff then native("ENTITY::RESET_ENTITY_ALPHA", job.bag) end
    local other = gamesBag()
    if other then
      bags.delete(job.bag)
      return done("the game made one too: that one stays", other)
    end
    local inventory, guid = vh.buffer(16), vh.buffer(16)
    native(bags.ITEM_OF, job.bag, inventory, guid)
    if bags.key(guid) == bags.key(job.guid) then
      if job.adopted then vh.entity_owner(job.adopted, "") end
      bags.meet(job.bag)
      -- Another mod may have hidden it while it was made
      local bag, seen, alpha = job.bag, native("ENTITY::IS_ENTITY_VISIBLE", job.bag), native("ENTITY::GET_ENTITY_ALPHA", job.bag)
      native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
      native("ENTITY::RESET_ENTITY_ALPHA", bag)
      return done(string.format("a new bag with $%d, in sight: %s, alpha %s", job.value, tostring(seen), tostring(alpha)), bag)
    end
    local held = native("ENTITY::IS_ENTITY_ATTACHED", job.bag) == true and hold.holder(job.bag) == me
    if held and (not job.linked or now - job.linked >= AGAIN_MS) then
      job.linked = now
      native(bags.LINK, job.inventory, job.bag, job.guid)
    end
    if age > LINK_MS and job.adopted then
      -- Some builds create a held representation only from a fresh bag
      bags.delete(job.bag)
      job.adopted, job.visual, job.bag = nil, nil, nil
      makeCarrier(me, now)
    elseif age > LINK_MS then fail("the bag didn't become the one with the money") end
  end
end

function M.clear()
  traced = nil
  if job then fail("the mod was reloaded") end
  M.release()
end

return M
