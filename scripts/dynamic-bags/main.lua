-- Reads the files a few per frame, so that the start does not stutter
local FILES = {"log", "loot", "items", "curves", "stows", "picks", "downs", "hold", "bags", "places", "measure", "mission_state", "boot",
  "anims", "guns", "straps", "throw", "merge", "keep", "trunk", "companion", "weight", "nearguns", "room", "pick", "give", "empty", "lying",
  "own", "words", "drop", "mod"}
local AT_ONCE = 0.01  -- seconds: when a frame took so long, the rest waits for the next one
local read = 0

vh.on_frame(function()
  if read >= #FILES then return end
  if vh.perf then vh.perf("reset") end
  local began = os.clock()
  repeat
    read = read + 1
    require(FILES[read])
  until read >= #FILES or os.clock() - began >= AT_ONCE
end)
