-- Makes the game's own looting follow the amounts in loot.lua
local log = require("log")
local bags = require("bags")
local mission = require("mission_state")

local M = {}
local LOOK_MS, SOON_MS = 400, 100
local GETS_FULL = 0.6
local AGAIN_MS = 1000
local GAME_ROOM, LEAST, MOST = 100000, 100, 2000000
local FULL = 0.988  -- as in the game's scripts
local PIECE, NEARLY = 5000, 0.96  -- what a stack of bills takes in the game

local looked, told, last, every = -LOOK_MS, -AGAIN_MS, nil, LOOK_MS

-- The game's number for one bag and what part of it is full
local function roomOf(bag)
  local open = bags.open(bag)
  if not open then return nil end
  local counted, share = 0, bags.share(open.items, bags.money(bag))
  for _, item in ipairs(open.items) do counted = counted + (bags.game_takes(item.id) or 0) * item.amount end
  if counted <= 0 or share <= 0 then return nil end
  local room = counted / share
  -- A bag of small things that is not quite full may have too little room by this number for a stack of bills
  -- that does fit
  if share <= NEARLY then room = math.max(room, counted + PIECE) end
  return math.max(LEAST, math.min(MOST, math.floor(room + 0.5))), share
end

function M.update(now, me)
  if now - looked < every then return end
  looked, every = now, LOOK_MS
  -- With two bags the one that still has room says it
  local open, full
  for _, bag in ipairs(mission.on and {} or bags.of(me)) do
    if bags.is_loot(bag) then
      local room, share = roomOf(bag)
      if not room then open = math.max(open or 0, GAME_ROOM)
      elseif share < FULL then open = math.max(open or 0, room)
      else full = math.min(full or MOST, room) end
      if share and share >= GETS_FULL and share < FULL then every = SOON_MS end
    end
  end
  local room = open or full or GAME_ROOM
  if room == last and now - told < AGAIN_MS then return end
  if room ~= last then log("room: the game's number for a bag is now " .. room) end
  last, told = room, now
  vh.emit("bagroom:set", room)
end

return M
