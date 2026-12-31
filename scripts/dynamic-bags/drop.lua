-- The game drops a bag from the Items page of its wheel
local log = require("log")
local bags = require("bags")
local items = require("items")
local throw = require("throw")
local pick = require("pick")
local mission = require("mission_state")

local M = {}

local ADD_MS, LINK_MS = 1500, 200
local AFTER_MS = 1500  -- how long after the wheel closes the drop may still begin
local GONE_MS = 400  -- the bag is out of their hands for so long: dropped
local AGAIN_MS = 3000  -- after it didn't work
local TIDY_MS, tidied = 250, 0
local LEFT_MS = 1500  -- how long the game may have made such a bag an item by itself

local job
local quiet = 0
local left  -- such a bag: {bag, since}

local function native(...) return vh.native(...) end

local function itemOf(bag)
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  native(bags.ITEM_OF, bag, inventory, guid)
  return guid:i64(0) ~= 0 or guid:i64(8) ~= 0, bags.key(guid)
end

local function carries(ped, bag)
  for _, other in ipairs(bags.of(ped)) do
    if other == bag then return true end
  end
  return false
end

-- Takes the item away again
local function clean()
  if not job.guid or bags.shells[tostring(job.bag)] then return end  -- it is on its way into a trunk
  local mine = bags.in_hands(job.to)[bags.key(job.guid)]
  if not mine then return end
  if #(bags.items_of(job.to.inventory, job.guid) or {1}) > 0 then
    log("drop: something is in the bag's item: it stays")
    return
  end
  if bags.there(job.bag) then
    local has, key = itemOf(job.bag)
    if has and key == bags.key(job.guid) then native(bags.LINK, 0, job.bag, vh.buffer(16)) end
  end
  items.remove(job.to.inventory, job.guid, job.item, 1)
end

local function finish(text, now, wait)
  log("drop: " .. text)
  clean()
  job, quiet = nil, now + (wait or 0)
end

local function start(me, now)
  for _, bag in ipairs(bags.of(me)) do
    if bags.owned(bag) and not itemOf(bag) then
      local item = bags.item_for(me)
      local to = bags.home_of(me, item)
      if not to then
        quiet = now + AGAIN_MS
        return
      end
      job = {bag = bag, me = me, item = item, to = to, had = bags.in_hands(to), since = now}
      items.add(to.inventory, to.parent, to.slot, item, 1)
      return
    end
  end
end

-- Nobody needs the item that the game has made of such a bag
local function tidy(now, me)
  for _, bag in ipairs(bags.of(me)) do
    if bags.owned(bag) and not bags.shells[tostring(bag)] and itemOf(bag) then
      if not left or left.bag ~= bag then left = {bag = bag, since = now} end
      if now - left.since >= LEFT_MS then
        left = nil
        quiet = now + AGAIN_MS
        log("drop: the game had made another mod's bag an item: " .. (bags.no_item(bag) and "no longer" or "it stays, as something is in it"))
      end
      return
    end
  end
  left = nil
end

-- wheel: the button that opens the game's wheel is held
function M.update(now, me, wheel)
  if wheel then left = nil end
  if not job then
    if not wheel and now - tidied >= TIDY_MS and now >= quiet and not mission.on and not throw.busy() and not pick.busy() and items.on() then
      tidied = now
      tidy(now, me)
    end
    if wheel and now >= quiet and not mission.on and not throw.busy() and not pick.busy() and items.on() then start(me, now) end
    return
  end
  if not job.guid then
    for key, item in pairs(bags.in_hands(job.to)) do
      if not job.had[key] then job.guid = item.guid end
    end
    if not job.guid then
      if now - job.since > ADD_MS then finish("the game added no item", now, AGAIN_MS) end
      return
    end
  end
  if not bags.there(job.bag) then return finish("the bag is gone", now) end
  if carries(me, job.bag) then
    job.out = nil
    if not job.linked then
      local has, key = itemOf(job.bag)
      if has and key == bags.key(job.guid) then
        job.linked = true
        log(string.format("drop: another mod's bag is on the wheel after %d ms", now - job.since))
      elseif not job.asked or now - job.asked >= LINK_MS then
        if not bags.in_hands(job.to)[bags.key(job.guid)] then return finish("its item is gone", now, AGAIN_MS) end
        job.asked = now
        native(bags.LINK, job.to.inventory, job.bag, job.guid)
        bags.look_full(job.bag, bags.ROOM)
      end
    end
    job.closed = not wheel and (job.closed or now) or nil
    if job.closed and now - job.closed >= AFTER_MS then finish("the wheel closed, it is still carried", now) end
  else
    job.out = job.out or now
    if now - job.out >= GONE_MS then finish("another mod's bag left the player's hands", now) end
  end
end

function M.busy() return job ~= nil end

function M.clear()
  if job then clean() end
  job, left = nil, nil
end

return M
