-- At a trunk the game names each bag with what its loot is worth
local log = require("log")
local bags = require("bags")
local own = require("own")
local mission = require("mission_state")

local M = {}

local ROW = 0x6304C051  -- " ~1~ (~2$~)": the words and the value
local VALUE = "~2$~"
local NAME = "DYNAMICBAGS_ROW"
local SAY_MS = 500  -- the plugin forgets it after 1.5 s

local named  -- the name that the words have now
local said, on = -SAY_MS, false

vh.on("bagroom:row-used", function() log("words: a line at the trunk has the name of the bag") end)

local function stop()
  if on then vh.emit("bagroom:row", "0") end
  on = false
end

function M.update(now)
  if now - said < SAY_MS then return end
  said = now
  local name = own.name()
  if mission.on or not name or not bags.any_others() then return stop() end
  if named ~= name then
    local row = vh.text_label_get(ROW)
    local from, to = (row or ""):find(VALUE, 1, true)
    if not from or not vh.text_label(NAME, row:sub(1, from - 1) .. name .. row:sub(to + 1)) then return stop() end
    named = name
    log("words: " .. row:sub(1, from - 1) .. name .. row:sub(to + 1))
  end
  vh.emit("bagroom:row", string.format("%X", vh.joaat(NAME) & 0xFFFFFFFF))
  on = true
end

function M.clear()
  stop()
  if named then vh.text_label_clear(NAME) end
  named = nil
end

return M
