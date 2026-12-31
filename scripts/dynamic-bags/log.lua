-- Writes a line to ViceHook.log, if settings.lua says so
if require("settings").log then return function(text) vh.log(text) end end
return function() end
