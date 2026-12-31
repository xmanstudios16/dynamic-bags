-- The throw: the bag itself leaves the thrower, flies
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local anims = require("anims")
local guns = require("guns")
local boot = require("boot")
local straps = require("straps")

local M = {}

-- Natives by id
local ATTACH = 0x7732FA1794976637  -- VI_ATTACH_CARRIABLE_TO_ENTITY(ped, bag, slot, mode, bool)
local IN_SLOT = 0x198C46E39DEC3567  -- (ped, slot) -> what the ped carries there
local HAS_ROOM = 0x350ECDB6FA14F4AE  -- VI_CAN_PED_CARRY_MORE_BAGS(ped) -> bool
local PICK_UP = 0x1379A0B8ED06694C  -- VI_TASK_PICK_UP_ENTITY(ped, bag, 1 for bags in the scripts, speed)

local ANY_SLOT = 0
local LOOT_BAG = -209647492  -- "duffle_bag_loot": how the game's scripts say a loot bag is carried

local GRAVITY = 9.81
local CATCH_RANGE = 15.0  -- metres: how far away a friend can be and still catch
local CATCH_CONE = math.cos(math.rad(35))  -- how far off the camera's direction they may be
local FREE_SPEED = 9.0  -- metres a second, for a throw at nobody
local FREE_LIFT = 3.0  -- added upwards
local AIR_MS, AIR_MS_METRE = 350, 70  -- how long a throw at a friend is in the air
local LET_GO_MS = 600  -- how long the game may take to detach the bag
local ATTACH_MS = 100  -- allow a few game frames for each native carry attempt
local ATTACH_LIMIT_MS = 400  -- past this the bag falls instead of staying suspended
local PICK_UP_MS = 10000  -- how long they get to pick it up when it couldn't be put in their hands
local AFTER_MS = 600  -- how long the thrower's animation goes on after the throw
local RUN = 3.0
local CATCH_BLEND_MS = 55  -- time for the receive clip to blend before the grip
local HELD_MS = 450
local FAR = 2.5  -- metres: nobody picks a bag up from further away than this
local WATCH_LONG_MS, WATCH_LOOK_MS = 3000, 250  -- after so long it lies there: a look now and then is enough
local WATCH_MS = 60000
local MOVES = {vh.joaat("INPUT_MOVE_LR"), vh.joaat("INPUT_MOVE_UD")}  -- off for the player until a bag they put down is out of their hands
local HELP_SPEED = 7.5  -- metres a second across the ground, for a throw into a trunk

local flight  -- the throw in progress: only one at a time
local thrownAt, thrownBag, thrownCar  -- the last bag thrown at nobody, when, and the car it was aimed at
local watched  -- {bag, since, at, speed}: that bag, until somebody takes it
local acts = {}  -- the animations that are running

-- Picking a dropped bag up can take a while and doesn't stop the next throw
function M.busy() return flight ~= nil and flight.phase ~= "picking up" end
-- Whether the bag that is being put down is no longer the game's
function M.apart() return flight ~= nil and flight.down == true and not flight.linked and flight.phase == "throwing" end
-- How fast a bag is that was just let go of, else nil
local FRESH_MS = 500
function M.speed(bag) return watched and watched.bag == bag and vh.ticks() - watched.since < FRESH_MS and watched.speed or nil end
function M.bag() return flight and flight.bag or watched and watched.back and watched.bag or nil end

local function native(...) return vh.native(...) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end
local function there(e) return e ~= nil and native("ENTITY::DOES_ENTITY_EXIST", e) == true end
local function attachedTo(bag)
  if native("ENTITY::IS_ENTITY_ATTACHED", bag) ~= true then return nil end
  return hold.holder(bag)
end

local function say(event, text)
  log(event .. (text and ": " .. text or ""))
end

local function aim()
  local r = native("CAM::GET_GAMEPLAY_CAM_ROT", 2)  -- radians
  return {x = -math.sin(r.z) * math.cos(r.x), y = math.cos(r.z) * math.cos(r.x), z = math.sin(r.x)}
end

M.aim = aim
function M.loose() return thrownBag, thrownAt, thrownCar end

function M.has_room(ped) return native(HAS_ROOM, ped) == true end

-- Who, of these peds, a throw from `from` would go to
function M.target(from, peds, bag)
  local range = CATCH_RANGE * bags.throw(bag)
  local dir, start = aim(), coords(from)
  local flat = math.max(math.sqrt(dir.x ^ 2 + dir.y ^ 2), 0.001)
  local best, bestCos
  for _, ped in ipairs(peds) do
    local at = coords(ped)
    local dx, dy = at.x - start.x, at.y - start.y
    local far = math.sqrt(dx * dx + dy * dy)
    local cos = far < 0.5 and 1 or (dx * dir.x + dy * dir.y) / (far * flat)
    if far <= range and cos >= CATCH_CONE and (not best or cos > bestCos) and M.has_room(ped) then
      best, bestCos = ped, cos
    end
  end
  return best, bestCos
end

-- The arc of a throw from one place to another that takes `ms`
local function rise(ms, k) return GRAVITY * (ms / 1000) ^ 2 / 2 * k * (1 - k) end

-- Throws `bag`, which `from` carries: at `to` when given, else where the camera points
local function occupied(ped)
  return native("PED::IS_PED_SHOOTING", ped) or native("PED::IS_PED_RELOADING", ped)
    or native("PED::IS_PED_IN_MELEE_COMBAT", ped) or native("PED::IS_PED_RAGDOLL", ped)
end

local function lookForBag(f, target)
  local ped = f.to
  if not ped or ped == native("PLAYER::PLAYER_PED_ID") or occupied(ped) then return end
  local at = native("ENTITY::GET_OFFSET_FROM_ENTITY_GIVEN_WORLD_COORDS", ped, target)
  native("PED::SET_IK_TARGET", ped, 1, ped, -1, at, 0, 75, 160)
end

function M.start(from, bag, to, now, help, down)
  if M.busy() then return false end
  flight = {bag = bag, from = from, to = to, phase = "letting go", since = now, dir = aim(), power = bags.throw(bag), help = not to and help or nil}
  watched = nil
  local f = flight
  if down then
    local at, front = coords(from), native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", from, {x = 0.0, y = 1.0, z = 0.0})
    f.dir = {x = front.x - at.x, y = front.y - at.y, z = 0.0}
    f.down = true
  end
  say("asked", string.format("%.1f kg, %s", bags.kg(bag), to and "at a friend" or help and "at a trunk" or "at nobody"))
  if to then
    -- The catcher needs these loaded before the bag can be attached to them
    local own = native("ENTITY::_GET_OPTIMAL_CARRY_CONFIG", bag, 0)
    f.configs = {LOOT_BAG}
    if math.type(own) == "integer" and own ~= 0 and own ~= LOOT_BAG then table.insert(f.configs, 1, own) end
    for _, config in ipairs(f.configs) do
      native("TASK::_REQUEST_CARRIABLE_CONFIG", config, to)
      native("TASK::_REQUEST_CARRIABLE_CONFIG", config, bag)
    end
  end
  guns.away(from, now)
  if to and not occupied(to) then guns.away(to, now) end
  local at, why = coords(from), nil
  local target = {x = at.x + f.dir.x * 50, y = at.y + f.dir.y * 50, z = at.z}
  local side = anims.side(from, bag)
  f.goal = function() return there(to) and coords(to) or target end
  f.origin = function() return there(from) and coords(from) or at end
  if down then f.give, why = anims.down(from, side, function(place) return boot.in_the_way(from, {at, place}, {bag}) ~= nil end, bag)
  else f.give, why = anims.prepare("give", from, side == "back" and "back@2h" or side == "left" and "hold@lh" or "hold@rh", f.goal) end
  if to and to ~= native("PLAYER::PLAYER_PED_ID") and not occupied(to) and not anims.moving(to) then
    f.facing = anims.face(to, f.origin, now)  -- the catcher looks at who throws
    acts[#acts + 1] = f.facing
  end
  if f.help then boot.count(bag, f.help.car, now) end
  -- The strap is only around somebody for as long as the game has the bag on them
  if down and side == "back" and f.give and attachedTo(bag) == from then
    f.linked, f.phase = true, "throwing"
  else native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false) end
  if f.give then
    f.give:start(now)
    acts[#acts + 1] = f.give
  else
    log("no throwing animation, " .. why)
  end
  return true
end

-- How a bag that is thrown at nobody flies
function M.free(from, dir, power)
  local at, n = coords(from), math.max(math.sqrt(dir.x ^ 2 + dir.y ^ 2), 0.001)
  return {x = at.x + dir.x / n * 0.6, y = at.y + dir.y / n * 0.6, z = at.z + 0.4},
      {x = dir.x * FREE_SPEED * power, y = dir.y * FREE_SPEED * power, z = (dir.z * FREE_SPEED + FREE_LIFT) * power}
end

-- For this frame the bag doesn't bump into the thrower or the catcher
local function passThrough(f)
  native("ENTITY::SET_ENTITY_NO_COLLISION_ENTITY", f.bag, f.from, true)
  if f.to then native("ENTITY::SET_ENTITY_NO_COLLISION_ENTITY", f.bag, f.to, true) end
end

-- Where the bag has to get to
local function hands(f, grip, contact)
  if f.catch then
    local at = f.catch:place((f.catch:path(f.catch.lead)))
    if not grip then return at end
    local live = f.catch:contact(grip)
    return {x=at.x+(live.x-at.x)*contact, y=at.y+(live.y-at.y)*contact, z=at.z+(live.z-at.z)*contact}
  end
  local at = coords(f.to)
  return {x = at.x, y = at.y, z = at.z + 0.2}
end

local function on_way(f, a, b, ms, k, bend)
  local dx, dy = b.x-a.x, b.y-a.y
  local flat = math.max(math.sqrt(dx*dx+dy*dy), 0.01)
  local arc = (bend or 0)*4*k*(1-k)/flat
  return {x=a.x+dx*k+dy*arc, y=a.y+dy*k-dx*arc, z=a.z+(b.z-a.z)*k+rise(ms,k)*f.height}
end

-- At both ends it is close to somebody, their hands and what they stand at
local THICK_FROM, THICK_TO = 0.1, 0.8
local function met(f, a, b, k)
  if k > THICK_FROM and k < THICK_TO then return boot.strikes(f.from, a, b, {f.bag, f.to}) end
  return boot.in_the_way(f.from, {a, b}, {f.bag, f.to})
end

-- Nudge the arc through an open doorway when its edge clips the direct route
local function opening(f, finish)
  local ms = f.lands-f.left_at
  local function clear(bend)
    local last = f.start
    for i = 1, 5 do
      local at = on_way(f, f.start, finish, ms, i/5, bend)
      if met(f, last, at, (i-0.5)/5) then return false end
      last = at
    end
    return true
  end
  if clear(0) then return end
  for _, bend in ipairs({0.22,-0.22,0.36,-0.36}) do
    if clear(bend) then f.bend = bend; return end
  end
end

-- Reflect part of the velocity after running into the surface
local BOUNCE, RUB = 0.35, 0.75
local function bounce(v, normal)
  local n = normal and math.sqrt(normal.x ^ 2 + normal.y ^ 2 + normal.z ^ 2) or 0
  if n < 0.5 then
    n = math.max(math.sqrt(v.x ^ 2 + v.y ^ 2 + v.z ^ 2), 0.001)
    normal = {x = -v.x, y = -v.y, z = -v.z}
  end
  local x, y, z = normal.x / n, normal.y / n, normal.z / n
  local into = v.x * x + v.y * y + v.z * z
  if into > 0 then x, y, z, into = -x, -y, -z, -into end
  local function one(speed, axis) return (speed - into * axis) * RUB - into * axis * BOUNCE end
  return {x = one(v.x, x), y = one(v.y, y), z = one(v.z, z)}, {x = x, y = y, z = z}
end

-- A bag on its way to somebody is moved by this mod, in the arc a thrown thing makes
local function fly(f, now, grip, contact)
  local ms = f.lands - f.left_at
  local k = math.max(0, math.min(1, (now - f.left_at) / ms))
  local a, b = f.start, hands(f, grip, contact)
  local spin = f.spin
  if f.catch then
    local turn = f.catch:turned_at(grip or f.catch.lead)
    spin = anims.between(spin, {x = turn.x, y = turn.y, z = turn.z + native("ENTITY::GET_ENTITY_HEADING", f.to)}, k)
  end
  local at = on_way(f, a, b, ms, k, f.bend)
  local before = f.last or a
  if now > (f.last_at or f.left_at) then
    local s = (now - (f.last_at or f.left_at)) / 1000
    f.speed = {x = (at.x - before.x) / s, y = (at.y - before.y) / s, z = (at.z - before.z) / s}
  end
  local what, where = met(f, before, at, k)
  if what then return false, where end
  f.last, f.last_at = at, now
  anims.hang(f.bag, f.to, at, spin)
  return true
end

-- Something came between them while the bag was in the air
local function fall(f, now, where)
  if f.facing then f.facing.over = true end
  if f.catch then
    if f.catch.began then f.catch.ends = now end
    f.catch:still(f.bag)
  end
  if f.give then f.give:still(f.bag) end
  native("ENTITY::DETACH_ENTITY", f.bag, true, true)
  local speed = f.speed or {x = 0.0, y = 0.0, z = -0.7}
  if where then
    local away
    speed, away = bounce(speed, where.normal)
    local at = f.last or f.start
    local clearance = f.atReleaseWall and 0.24 or 0.05
    native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", f.bag, {x = at.x + away.x * clearance, y = at.y + away.y * clearance, z = at.z + away.z * clearance}, false, false, false, 0.0)
  end
  native("PHYSICS::ACTIVATE_PHYSICS", f.bag)
  native("ENTITY::FREEZE_ENTITY_POSITION", f.bag, false)
  native("ENTITY::SET_ENTITY_COLLISION", f.bag, true, true, false)
  native("ENTITY::SET_ENTITY_VELOCITY", f.bag, speed)
  straps.inFlight(f.bag, false)
  straps.thrown(f.bag, speed, now)
  watched = {bag = f.bag, since = now, last = now, at = coords(f.bag), speed = speed, times = 0}
  if where then
    say("released", string.format("it met something: it bounces off at %.1f m/s", math.sqrt(speed.x ^ 2 + speed.y ^ 2 + speed.z ^ 2)))
  else say("dropped", "the catch did not complete") end
  flight = nil
end

-- The bag leaves the thrower's hands
local function release(f, now)
  local at = coords(f.from)
  local side = f.to and coords(f.to) or {x = at.x + f.dir.x, y = at.y + f.dir.y}
  local dx, dy = side.x - at.x, side.y - at.y
  local n = math.max(math.sqrt(dx * dx + dy * dy), 0.001)
  if f.to and f.to ~= native("PLAYER::PLAYER_PED_ID") and not M.has_room(f.to) then  -- they took another bag meanwhile
    log("their hands are full by now: they let it fly")
    f.to = nil
  end
  passThrough(f)
  guns.back(f.from, now + AFTER_MS + 100)
  if f.give then
    f.give:let_go(f.bag)
    f.give.ends = now + AFTER_MS
  else
    native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", f.bag, {x = at.x + dx / n * 0.6, y = at.y + dy / n * 0.6, z = at.z + 0.4}, false, false, false, 0.0)
  end
  -- Into a trunk it goes in one arc, from the hand to where it will lie
  if not f.to and f.help and there(f.help.car) and not boot.full(f.help.car, f.bag) then
    say("released", string.format("into a trunk, %.1f m", bags.apart(coords(f.bag), f.help.point)))
    boot.put(f.bag, f.help.car, now, 0, function(ok)
      log(ok and "trunk: the thrown bag is in the car" or "trunk: the car didn't take the thrown bag")
    end, nil, true, nil, HELP_SPEED)
    flight = nil
    return
  end
  f.since = now
  if not f.to then
    if f.give and not (f.down and f.give.handle) then f.give:still(f.bag) end  -- else it goes on with the same clip
    native("PHYSICS::ACTIVATE_PHYSICS", f.bag)
    local _, speed = M.free(f.from, f.dir, f.power)
    -- The hand can be on the other side of a wall that they stand at
    if not f.down then
      local a, b = {x = at.x, y = at.y, z = at.z + 0.4}, coords(f.bag)
      local what, where = boot.in_the_way(f.from, {a, b}, {f.bag})
      if what then
        log("a wall is right before them: it comes back from it")
        local away
        speed, away = bounce(speed, where.normal)
        native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", f.bag, {x = where.at.x + away.x * 0.25, y = where.at.y + away.y * 0.25, z = where.at.z + away.z * 0.25}, false, false, false, 0.0)
      end
    end
    native("ENTITY::FREEZE_ENTITY_POSITION", f.bag, false)  -- another mod may have fixed it meanwhile: it would hang in the air
    native("ENTITY::SET_ENTITY_COLLISION", f.bag, true, true, false)
    if f.down then speed = f.give and f.give:speed() or {x = 0.0, y = 0.0, z = -1.0} end
    native("ENTITY::SET_ENTITY_VELOCITY", f.bag, speed)
    straps.thrown(f.bag, speed, now)
    say("released", f.down and "it drops" or "free throw")
    if not f.down then
      thrownBag, thrownAt, thrownCar = f.bag, now, f.help and f.help.car  -- the car it was meant for, if it is full
    end
    watched = {bag = f.bag, since = now, last = now, at = coords(f.bag), speed = speed, car = f.help and f.help.car, times = 0}
    flight = nil
    return
  end
  local why
  -- Worn on the back like the game does, unless there is one already
  local first = bags.of(f.to)[1]
  -- A friend catches it in the hand
  local player = f.to == native("PLAYER::PLAYER_PED_ID")
  f.friend = not player
  local carriedSide = first and anims.side(f.to, first)
  local hold = player and not first and "back@rh"
    or (carriedSide == "back" or carriedSide == "right") and "hold@lh" or "hold@rh"
  -- Reserve the quick handoff for a partner who is actively using their hands
  if f.friend and occupied(f.to) then
    log("the catcher is firing, reloading or off balance: direct handoff")
  else
    guns.away(f.to, now)
    f.catch, why = anims.prepare("receive", f.to, hold, f.origin)
  end
  if why then log("no catching animation, " .. why) end
  if f.give then f.give:still(f.bag) end
  f.phase = "flying"
  local finish = hands(f)
  local far = bags.apart(coords(f.bag), finish)
  f.height = math.max(0.55, math.min(1, far/2.5))
  f.lands = now + math.floor(math.max(math.min(1500, AIR_MS + AIR_MS_METRE * far), f.catch and f.catch.lead+CATCH_BLEND_MS or 0))
  f.left_at, f.start, f.spin = now, coords(f.bag), native("ENTITY::GET_ENTITY_ROTATION", f.bag, 2)
  local chest = {x=at.x, y=at.y, z=at.z+0.40}
  local wall, hit = boot.in_the_way(f.from, {chest, f.start}, {f.bag, f.to})
  if wall and hit and hit.at then
    -- A close wall can be between the toss clip's hand and the thrower's body
    f.last, f.atReleaseWall = hit.at, true
    f.speed = {x=dx/n*FREE_SPEED*f.power, y=dy/n*FREE_SPEED*f.power, z=0.80}
    return fall(f, now, hit)
  end
  if far > 1 and far < 6 then opening(f, finish) end
  local ok, where = fly(f, now)
  if not ok then return fall(f, now, where) end
  straps.inFlight(f.bag, true)
  say("released", string.format("%.1f m to go, %d ms", far, f.lands - now))
end

-- The ways to have the catcher carry the bag, best first
local function ways(f)
  local list = {}
  for _, config in ipairs(f.configs) do
    list[#list + 1] = {string.format("carry task, config %d", config), function() native("TASK::TASK_CARRIABLE", f.bag, config, f.to, ANY_SLOT, 0) end}
  end
  for _, mode in ipairs{0, 2} do
    list[#list + 1] = {"attach, mode " .. mode, function() native(ATTACH, f.to, f.bag, ANY_SLOT, mode, false) end}
  end
  return list
end

local function tryNext(f, now)
  local way = table.remove(f.ways, 1)
  f.since = now
  if way then
    f.way = way[1]
    way[2]()
  else
    f.speed = nil  -- no longer in flight, so let it drop from the grip
    fall(f, now)
    if f.to ~= native("PLAYER::PLAYER_PED_ID") and M.has_room(f.to) then
      say("missed", "asking them to pick it up")
      f.phase, f.way = "picking up", "picked up"
      flight = f
      native(PICK_UP, f.to, f.bag, 1, RUN)
    end
  end
end

-- A bag that the game still has on them while they throw it or let it drop
local function linked(f, now)
  local has = attachedTo(f.bag) == f.from
  if f.parting then
    if not has then
      f.linked = nil
      return true
    elseif now - f.parting > LET_GO_MS then
      say("stuck", "the game did not detach the bag")
      f.give.ends = now
      flight = nil
    end
  elseif not has then
    log("the game let go of it early: this mod moves it")
    f.linked, f.taken = nil, now
  elseif not f.give:follow(f.bag, now) then
    log(string.format("the bag doesn't go along, %.2f m off at %.0f ms: this mod moves it", f.give.most, f.give:age(now)))
    f.linked, f.phase, f.since = nil, "letting go", now
    native("PED::DETACH_CARRIABLE_ENTITY", f.bag, false, false)
  elseif f.give:past_moment(now) then
    log(string.format("the game had the bag all the way, at most %.2f m off, let go after %d ms", f.give.most, now - f.give.began))
    f.parting = now
    native("PED::DETACH_CARRIABLE_ENTITY", f.bag, false, false)
    if attachedTo(f.bag) == nil then
      f.linked = nil
      return true
    end
  end
  return false
end

local function configsLoaded(f)
  local text = {}
  for _, config in ipairs(f.configs) do
    text[#text + 1] = string.format("%d %s/%s", config, tostring(native("TASK::_HAS_REQUESTED_CARRIABLE_CONFIG_LOADED", config, f.to)),
      tostring(native("TASK::_HAS_REQUESTED_CARRIABLE_CONFIG_LOADED", config, f.bag)))
  end
  return table.concat(text, ", ")
end

-- The catching animation has put the bag where it is carried
local function handToGame(f, now)
  native("ENTITY::DETACH_ENTITY", f.bag, true, true)
  if not f.catch then straps.inFlight(f.bag, false) end
  f.phase, f.ways, f.attaching = "catching", ways(f), now
  f.rest = native("ENTITY::GET_OFFSET_FROM_ENTITY_GIVEN_WORLD_COORDS", f.to, coords(f.bag))
  say("arrived", "loaded: " .. configsLoaded(f))
  tryNext(f, now)
end

-- The game counts a thrown bag as the player's for a while
local function watch(now)
  local w = watched
  if not w or not w.back and now - w.since > WATCH_LONG_MS and now - w.last < WATCH_LOOK_MS then return end
  if not there(w.bag) or now - w.since > WATCH_MS or bags.stored(w.bag) then
    watched = nil
    return
  end
  local holder, me = attachedTo(w.bag), native("PLAYER::PLAYER_PED_ID")
  if holder == nil then
    if w.back then
      w.back = nil
      native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", w.bag, w.at, false, false, false, 0.0)
      native("PHYSICS::ACTIVATE_PHYSICS", w.bag)
      native("ENTITY::SET_ENTITY_VELOCITY", w.bag, w.speed)
      log("the thrown bag is back where it was")
    else
      local at, ms = coords(w.bag), now - w.last
      if ms > 0 then w.speed = {x = (at.x - w.at.x) * 1000 / ms, y = (at.y - w.at.y) * 1000 / ms, z = (at.z - w.at.z) * 1000 / ms} end
      w.at, w.last = at, now
      if w.car and now - w.since < 1500 and there(w.car) then native("ENTITY::SET_ENTITY_NO_COLLISION_ENTITY", w.bag, w.car, true) end
    end
  elseif w.back then
    if now - w.back > LET_GO_MS then
      log("the game keeps the thrown bag on the player")
      watched = nil
    end
  elseif holder == me and bags.apart(coords(me), w.at) > FAR and w.times < 4 then
    w.back, w.last, w.times = now, now, w.times + 1
    log(string.format("the game took the thrown bag back from %.1f m away: it goes there again", bags.apart(coords(me), w.at)))
    native("PED::DETACH_CARRIABLE_ENTITY", w.bag, false, false)
  else
    watched = nil  -- somebody picked it up, or it lies in a car
  end
end

-- Lets go of the bag wherever it is
function M.drop()
  local f = flight
  if f and there(f.bag) and (f.phase == "throwing" or f.phase == "flying" or f.phase == "in their hands"
      or f.phase == "catching" and attachedTo(f.bag) == nil) then
    local act = f.phase == "throwing" and f.give or f.catch or f.give
    if act then act:still(f.bag) end
    straps.inFlight(f.bag, false)
    if f.linked then native("PED::DETACH_CARRIABLE_ENTITY", f.bag, false, false) end
    native("ENTITY::DETACH_ENTITY", f.bag, true, true)
    native("PHYSICS::ACTIVATE_PHYSICS", f.bag)
    native("ENTITY::FREEZE_ENTITY_POSITION", f.bag, false)
    native("ENTITY::SET_ENTITY_COLLISION", f.bag, true, true, false)
  end
  flight = nil
end

-- After an error: whatever it was in is over, else it would come back in every frame
function M.reset()
  pcall(M.drop)
  acts, watched, flight = {}, nil, nil
end

function M.update(now)
  watch(now)
  straps.update(now)
  guns.update(now)
  if flight and flight.to then guns.back(flight.to, now + 700) end  -- the catcher's gun stays away until the throw is over
  for i = #acts, 1, -1 do
    if there(acts[i].ped) then acts[i]:update(now) else acts[i].over = true end
    if acts[i].over then table.remove(acts, i) end
  end
  local f = flight
  if not f then return end
  if not there(f.bag) or not there(f.from) or (f.to and not there(f.to)) then
    say("lost", "the bag or somebody is gone")
    M.drop()
    for _, act in ipairs(acts) do act.ends = now end
    flight = nil
  elseif f.phase == "letting go" then
    if attachedTo(f.bag) == nil then
      if f.give then f.phase, f.taken = "throwing", now else release(f, now) end
    elseif now - f.since > LET_GO_MS then
      say("stuck", "the game did not detach the bag")
      if f.give then f.give.ends = now end
      flight = nil
    end
  end
  if flight ~= f then return end
  if f.down and f.from == native("PLAYER::PLAYER_PED_ID") then
    for _, control in ipairs(MOVES) do native("PAD::DISABLE_CONTROL_ACTION", 0, control, true) end
  end
  if f.to and (f.phase == "letting go" or f.phase == "throwing" or f.phase == "flying" and not (f.catch and f.catch.began)) then
    lookForBag(f, coords(f.bag))
  end
  if f.phase == "throwing" and f.linked then
    if linked(f, now) then release(f, now) end
  elseif f.phase == "throwing" then
    f.give:carry(f.bag, now, f.taken)
    if f.give:past_moment(now) then release(f, now) end
  elseif f.phase == "flying" then
    local left = (f.lands - now) / 1000
    local holder = attachedTo(f.bag)
    if holder ~= nil and holder ~= f.to then  -- as in watch(): the game wants it back on the player
      if not f.back then log("the game took the bag back in mid-air") end
      f.back = true
      native("PED::DETACH_CARRIABLE_ENTITY", f.bag, false, false)
      if now - f.lands > LET_GO_MS then
        say("lost", "it stays on whoever has it")
        if f.catch then f.catch.ends = now end
        flight = nil
      end
      return
    end
    f.back = nil
    if f.catch and not f.catch.began and left * 1000 <= f.catch.lead+CATCH_BLEND_MS then
      if f.facing then f.facing.over = true end
      f.catch:start(now)
      acts[#acts + 1] = f.catch
    end
    -- Check the last part of the arc before handing it over, even when a frame crosses the catch time and
    -- there is a wall immediately in front of them
    local arriving = left <= 0.03
    local grip = left <= 0.15 and f.catch and f.catch.began and f.catch:age(now) or nil
    local contact = arriving and 1 or math.max(0, math.min(1, (0.15-left)/0.12))
    local ok, where = fly(f, arriving and f.lands or now, grip, contact)
    if not ok then fall(f, now, where)
    elseif arriving then
      if grip and f.catch.shown and not f.catch.failed and grip >= f.catch.lead-75 then
        straps.inFlight(f.bag, false)
        f.phase, f.taken = "in their hands", now
        say("in hands")
        f.catch:carry(f.bag, now, now)
      elseif f.catch and not f.friend then
        -- A missed receive must fall, never wait in front of the player for a clip
        fall(f, now)
      else handToGame(f, now) end
    end
  elseif f.phase == "in their hands" then
    if f.catch:broken() then
      if native("PED::IS_PED_RAGDOLL", f.to) == true or native("ENTITY::IS_ENTITY_DEAD", f.to) == true then
        f.speed = nil
        fall(f, now)
      else
        log(string.format("the game ended the catch %d ms after it, at %.0f ms of the clip", now - f.taken, f.catch:age(now)))
        handToGame(f, now)
      end
    else
      f.catch:carry(f.bag, now, f.taken)
      if f.catch:done(now, f.friend and HELD_MS) or f.friend and now - f.taken >= HELD_MS then handToGame(f, now) end
    end
  elseif f.phase == "catching" then
    local holder = attachedTo(f.bag)
    if holder == f.to then
      say("caught", f.way)
      if f.catch then f.catch.ends = now+100 end
      straps.caught(f.bag, f.to, f.catch or f.give, now)
      flight = nil
    elseif holder then
      -- A native action took the bag first
      if f.catch then f.catch.ends = now end
      flight = nil
    elseif now - f.attaching >= ATTACH_LIMIT_MS then
      f.ways = {}
      tryNext(f, now)
    elseif now - f.since >= ATTACH_MS then
      tryNext(f, now)
    else
      local at = f.catch and f.catch:contact(f.catch:age(now))
        or native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", f.to, f.rest)
      native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", f.bag, at, false, false, false, 0.0)
      passThrough(f)
    end
  elseif f.phase == "picking up" then
    local holder = attachedTo(f.bag)
    if holder then
      say(holder == f.to and "caught" or "taken", f.way)
      if holder == f.to then straps.caught(f.bag, holder, nil, now) end
      flight = nil
    elseif now - f.since > PICK_UP_MS then
      say("dropped", "they didn't pick it up either")
      flight = nil
    end
  end
end

return M
