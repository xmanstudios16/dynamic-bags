-- Adds a thing to an inventory or takes one out, as the game's own scripts do
local log = require("log")

local M = {}

local ANSWER_MS = 1500
local asked = {}  -- text -> when
local silent = false  -- the plugin that is there doesn't know this yet

local function send(text)
  asked[text] = vh.ticks()
  vh.emit("bagroom:item", text)
end

local function bits(v) return v & 0xFFFFFFFF end

vh.on("bagroom:item-done", function(_, value)
  local text, number = tostring(value):match("^(.*) (%x+)$")
  if not text or not asked[text] then return end
  asked[text] = nil
  if tonumber(number, 16) == 0 then log("items: the game refused: " .. text) end
end)

-- False once the plugin hasn't answered: then nothing can be added
function M.on()
  for text, since in pairs(asked) do
    if vh.ticks() - since > ANSWER_MS then
      asked[text] = nil
      if not silent then log("items: the BagRoom plugin doesn't answer") end
      silent = true
    end
  end
  return not silent
end

-- into: a buffer with the guid of the thing it goes in
function M.add(inventory, into, slot, item, count)
  send(string.format("add %X %X %X %X %X %X", bits(inventory), into:i64(0), into:i64(8), bits(slot), bits(item), count))
end

function M.remove(inventory, guid, item, count)
  send(string.format("remove %X %X %X 0 %X %X", bits(inventory), guid:i64(0), guid:i64(8), bits(item), count))
end

return M
