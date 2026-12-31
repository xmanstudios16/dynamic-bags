-- Whether a mission is going on
local log = require("log")

local M = {on = true}  -- until the game says otherwise
local LOOK_MS, SOON_MS = 5000, 1000
local DEAR, DEAR_MS = 0.004, 20000
local SURE = 2  -- "no mission" has to be seen this often in a row

local nextLook, free, last = 0, 0, nil

local function change(on, why)
  if M.on == on and last then return end
  M.on = on
  log("mission: " .. (on and "the game's own bags" or "none, our bags") .. ": " .. why)
end

-- "free" when there is no mission, else what there is
local function read()
  local ok, flow = pcall(vh.flow_state)
  if not ok or type(flow) ~= "table" then return "unknown" end
  if flow.busy then return "the story is moving on" end
  if flow.ticking then return "free" end
  return flow.running and "a mission holds the story" or "the story stands still"
end

function M.update(now)
  if now < nextLook then return end
  local began = os.clock()
  local what = read()
  local took = os.clock() - began
  if what ~= last then log(string.format("mission: the game says: %s (%.1f ms to look)", what, took * 1000)) end
  if what == "free" then
    free = free + 1
    if free >= SURE then change(false, what) end
  else
    free = 0
    change(true, what)
  end
  last = what
  nextLook = now + (M.on and (what == "free" or what == "unknown") and SOON_MS or took > DEAR and DEAR_MS or LOOK_MS)
end

vh.on("mission_started", function()
  free, last, nextLook = 0, "a mission starts", vh.ticks() + SOON_MS
  change(true, last)
end)
vh.on("mission_ended", function() free, nextLook = 0, vh.ticks() + SOON_MS end)

return M
