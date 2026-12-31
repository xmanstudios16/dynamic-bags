-- Allies put the loot bags they carry in a car's open trunk, in a gunfight too
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local nav = require("nav")
local throw = require("throw")
local boot = require("boot")
local anims = require("anims")
local guns = require("guns")
local merge = require("merge")
local keep = require("keep")
local mission = require("mission_state")
local straps = require("straps")

local M = {}
local PICK_UP = 0x1379A0B8ED06694C  -- VI_TASK_PICK_UP_ENTITY(ped, bag, 1 for bags in the scripts, speed)
local HAS_DOOR = 0x668E1BDBC2DA5019  -- VI_DOES_VEHICLE_HAVE_DOOR(vehicle, door)

local TRUNK = 5  -- the door's number
local OPEN = 0.3  -- how far open counts, 0 to 1
local CAR_RANGE = 25.0  -- metres from the player to the car
local AT_TRUNK, NEAR_TRUNK = 0.5, 1.2
local TURN_MS = 450  -- to turn to the car
local PUT_MS, THROWN_MS = 600, 180  -- how long a bag takes from their hands without the animation
local LOAD_MS = 1500  -- how long to wait for the animation
local HANDS_MS = 600  -- how long they take their hands back
local BAG_RANGE = 10.0  -- how near an ally, or with an open trunk the player, a bag has to be
local LEASH = 25.0  -- an ally further from the player than this doesn't go for bags
local LIES_MS = 1500  -- how long a bag has to lie before somebody goes for it
local MINE = 1.8
local GRAB, GRAB_HEIGHT = 2.2, 1.8  -- metres across the ground, and up or down
local NEAR_ENOUGH = 4.5  -- with something in between, like a counter, from here after LAST_MS
local LAST_MS = 8000
local STALL_MS, STALL = 2000, 0.6
local STEP_UP_MS = 1500  -- how long they get for the last steps to where they bend down for it
local UP_TO = 0.3  -- metres they may be off that place
local LIFT_FAR = 1.45
local LIFT_RATE = 1.25  -- how fast they pick it up, as the player does when it has to be quick
local LINK_MS, TAKE_MS = 200, 900  -- how long the game may take to have the bag on them
local FIGHT_RANGE = 7.0  -- how near a bag has to be for somebody to fetch it in a gunfight
local LOOK_MS = 500
local FETCH_MS = 15000
local RUN, WALK = 3.0, 1.5
local SLIDE_MS = 350  -- how long they take for the last bit to their place behind the car
local SLIDE = 1.0  -- metres, at most
local WHY_MS = 5000
local AGAIN_MS = 8000  -- after something didn't work
local FIGHT_MS = 4000  -- how long they only shoot before they try for the trunk
local FIGHT_RUN_MS = 12000
local FIGHT_SPEED, FIGHT_SLACK, FIGHT_A, FIGHT_B, FIGHT_FIRE = 2.0, 0.5, 2, 68, -687903391  -- as the game's scripts call the task below
local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua

local AIM_RANGE = require("settings").trunk_help or 4.0  -- metres to the end of the car
local AIM_CONE, AIM_BESIDE = math.rad(22), 1.0  -- how far off the trunk a throw may point and still go in
M.SURE = math.rad(10)
local AIR_MS_METRE = 133  -- how long a throw into a trunk is in the air (HELP_SPEED in throw.lua)
local FALL_MS = 3000  -- how long a thrown bag can still end up in a trunk

local lifts = {}  -- the movements of picking one up, until they have faded out
local jobs = {}  -- tostring(ped) -> {ped, bag, car, phase, since}
local resting = {}  -- tostring(ped) -> when they may try again
local refused = {}  -- tostring(car) -> true for one that wouldn't take a bag
local lying = {}  -- tostring(bag) -> since when it lies there
local fighting = {}  -- tostring(ped) -> since when
local whyNot = {}  -- tostring(ped) -> {text, at}: why they left a bag lying, for the log
local putThrow  -- when the last bag that went in a trunk was thrown: once is enough
local lastLook = -LOOK_MS

local function native(...) return vh.native(...) end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end
local function riding(ped) return native("PED::IS_PED_IN_ANY_VEHICLE", ped, false, false, false) end

local LISTS_MS, lastLists = 1000, 0  -- how often the log looks at what the game has for the open car
local SOON_MS, HURRY_MS = 100, 2000  -- and how often, and how long, once the player's bag has left them
local hadBag, hurry, lastStowed = false, 0, 0

local NEAR_MS, lastNear, nearCar = 200, -1000, nil  -- how often the nearest open trunk is looked for, and the car it is on

local function openTrunk(car)
  return bags.there(car) and native(HAS_DOOR, car, TRUNK) == true and native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", car, TRUNK) >= OPEN
end

-- The cars around: the last one driven, the one the game calls the nearest
local CARS_MS, NONE_MS = 500, 1500
local KINDS = {0, 70, 127}  -- which vehicles the game's search may name
local LOOKS = {0, 14, -14, 35, -35}  -- degrees beside the view
local SEEN_FROM, SEEN_AS_FAR = 0.15, 14.0
local around, lastCars = {}, -1000  -- tostring(car) -> car
local function carsNear(me, now, always)
  if not always and now - lastCars < (next(around) and CARS_MS or NONE_MS) then return around end
  lastCars = now
  local at = coords(me)
  local function add(car)
    if car and bags.there(car) then around[tostring(car)] = car end
  end
  add(native("PLAYER::GET_PLAYERS_LAST_VEHICLE"))
  for _, kind in ipairs(KINDS) do add(native("VEHICLE::GET_CLOSEST_VEHICLE", at, CAR_RANGE, 0, kind)) end
  if not riding(me) then
    local dir = throw.aim()
    local yaw = math.atan(dir.y, dir.x)
    for _, beside in ipairs(LOOKS) do
      local a = yaw + math.rad(beside)
      local hit = boot.look(me, {x = at.x, y = at.y, z = at.z - SEEN_FROM}, {x = at.x + math.cos(a) * SEEN_AS_FAR, y = at.y + math.sin(a) * SEEN_AS_FAR, z = at.z - SEEN_FROM})
      if hit and native("ENTITY::IS_ENTITY_A_VEHICLE", hit) == true then add(hit) end
    end
  end
  for key, car in pairs(around) do
    if not bags.there(car) or bags.apart(coords(car), at) > CAR_RANGE then around[key] = nil end
  end
  return around
end

-- The cars nearby, as they were found last
function M.around() return around end

-- The nearest car with an open trunk
local function findCar(me, always)
  local at = coords(me)
  local best, least
  for _, car in pairs(carsNear(me, vh.ticks(), always)) do
    if openTrunk(car) and not refused[tostring(car)] then
      local far = bags.apart(coords(car), at)
      if far <= CAR_RANGE and (not best or far < least) then best, least = car, far end
    end
  end
  return best
end

-- Bags that are in a trunk already
local STOWED_MS, EACH_MS, AGAIN_SOON_MS = 150, 1500, 400
local lastClosed, nextLook = 0, {}  -- nextLook: tostring(car) -> when it is this car's turn again
local function behindLids(me, now)
  if now - lastClosed < STOWED_MS then return end
  lastClosed = now
  local best, due
  for key, car in pairs(carsNear(me, now)) do
    local at = nextLook[key] or 0
    if at <= now and (not best or at < due) then best, due = car, at end
  end
  if not best or not bags.there(best) then return end
  for key, at in pairs(nextLook) do
    if now - at > 60000 then nextLook[key] = nil end
  end
  nextLook[tostring(best)] = now + EACH_MS
  if native(HAS_DOOR, best, TRUNK) == true and not openTrunk(best) and boot.show_stowed(best, now, true) then
    nextLook[tostring(best)] = now + AGAIN_SOON_MS
  end
end

-- For the log: why a throw at nobody wasn't one at a trunk
function M.describe_cars(me)
  local at, text = coords(me), {}
  for _, car in pairs(carsNear(me, vh.ticks(), true)) do
    if bags.there(car) and #text < 4 then
      text[#text + 1] = string.format("%.1f m, trunk %s, open %.2f%s%s", bags.apart(coords(car), at), tostring(native(HAS_DOOR, car, TRUNK)),
        native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", car, TRUNK) or -1, refused[tostring(car)] and ", refused" or "",
        openTrunk(car) and (boot.full(car) and ", full" or boot.behind(car, at) and ", behind it" or ", beside it") or "")
    end
  end
  return #text > 0 and table.concat(text, "; ") or "no car near"
end

local function carriedLoot(ped)
  for _, bag in ipairs(bags.of(ped)) do
    if bags.is_loot(bag) then return bag end
  end
  return nil
end

local function finish(job, why, rest, now)
  jobs[tostring(job.ped)] = nil
  guns.back(job.ped, now + 400)
  if job.trip then
    local trip = job.trip
    job.trip = nil
    trip:stop()
  end
  if job.lift then job.lift.ends = job.lift.ends or now + 100 end
  if (job.phase == "fetching" or job.fight) and rest and bags.there(job.ped) then native("TASK::CLEAR_PED_TASKS", job.ped, true, false) end
  if rest then resting[tostring(job.ped)] = now + AGAIN_MS end
  log("trunk: " .. why)
end

local function stow(member, bag, car, now, me, fight)
  local job = {ped = member.ped, bag = bag, car = car, phase = "walking", since = now, fight = fight}
  jobs[tostring(member.ped)] = job
  local spot = boot.stand(car)
  job.spot = spot
  if fight then
    native("TASK::TASK_GO_TO_COORD_AND_AIM_AT_HATED_ENTITIES_NEAR_COORD", member.ped, spot, coords(me), FIGHT_SPEED, FIGHT_SLACK, FIGHT_A, FIGHT_B, FIGHT_FIRE)
    log("trunk: an ally takes a bag to the car while shooting")
    return
  end
  local trip, why = nav.walk(member.ped, spot, {run = true, radius = AT_TRUNK, timeout_ms = 20000, on_end = function(_, state, reason)
    if jobs[tostring(job.ped)] ~= job then return end
    job.trip = nil
    job.ended = (state == "arrived" or bags.there(job.ped) and bags.apart(coords(job.ped), job.spot) <= NEAR_TRUNK) and "arrived" or tostring(reason or state)
  end})
  if not trip then return finish(job, "no way there: " .. tostring(why), true, now) end
  job.trip = trip
  log("trunk: an ally takes a bag to the car")
end

local function endTrip(job)
  local trip = job.trip
  job.trip = nil
  if trip then trip:stop() end
end

local function walkTo(job)
  local trip, why
  trip, why = nav.walk(job.ped, coords(job.bag), {run = true, radius = 1.0, timeout_ms = FETCH_MS, on_end = function(t)
    if job.trip == t then job.trip = nil end
  end})
  job.trip = trip
  if not trip then log("trunk: no way to the bag: " .. tostring(why)) end
end

-- One of the crew goes to a bag and picks it up
local function fetch(member, bag, now, me, fight)
  local ped = member.ped
  local job = {ped = ped, bag = bag, phase = "fetching", since = now, fight = fight, spot = coords(bag)}
  jobs[tostring(ped)] = job
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, ped)
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, bag)
  if fight then
    native("TASK::TASK_GO_TO_COORD_AND_AIM_AT_HATED_ENTITIES_NEAR_COORD", ped, job.spot, coords(me), FIGHT_SPEED, FIGHT_SLACK, FIGHT_A, FIGHT_B, FIGHT_FIRE)
  else
    walkTo(job)
  end
  log(fight and "trunk: an ally goes for a bag while shooting" or "trunk: an ally goes for a bag")
end

-- They pick the bag up with the game's own clips, as the player does
local function hasIt(job) return native("ENTITY::IS_ENTITY_ATTACHED", job.bag) == true and native("ENTITY::GET_ENTITY_ATTACHED_TO", job.bag) == job.ped end
local function toGame(job) native("TASK::TASK_CARRIABLE", job.bag, CONFIG, job.ped, 0, 0) end

local function startLift(job, now)
  local ped, bag = job.ped, job.bag
  local at = coords(bag)
  local act = anims.pick(ped, bag, bags.of(ped)[1] and "hand" or "back", function() return at end, LIFT_RATE)
  if not act then return false end
  endTrip(job)
  native("TASK::CLEAR_PED_TASKS", ped, true, false)
  guns.away(ped, now)
  job.lift, job.phase, job.since, job.from = act, "lifting", now, at
  lifts[#lifts + 1] = act
  act:start(now)
  return true
end

local function dropIt(job)
  if job.linked then native("PED::DETACH_CARRIABLE_ENTITY", job.bag, false, false)
  elseif job.taken then
    job.lift:let_go(job.bag)
    job.lift:still(job.bag)
  end
  native("PHYSICS::ACTIVATE_PHYSICS", job.bag)
end

-- The movement is over: from here on the bag is the game's
local function lifted(job, now)
  if job.taken and not job.linked then job.lift:let_go(job.bag) end
  if job.linked and hasIt(job) then log(string.format("trunk: the game had the bag all the way, at most %.2f m off", job.lift.most or 0))
  else toGame(job) end
  straps.caught(job.bag, job.ped, job.lift, now)
  job.lift.ends = job.lift.ends or now + 100
  job.phase, job.since = "taking", now
end

local function lifting(job, now)
  local act, ped, bag = job.lift, job.ped, job.bag
  if native("PED::IS_PED_RAGDOLL", ped) == true then
    dropIt(job)
    return finish(job, "they fell, the bag drops", true, now)
  end
  if not job.taken and (native("ENTITY::IS_ENTITY_ATTACHED", bag) == true or bags.apart(coords(bag), job.from) > 0.5) then
    return finish(job, "somebody else took the bag", false, now)
  end
  if act.over or act:broken() then
    log(string.format("trunk: the game ended the movement at %.0f ms", act:age(now)))
    return lifted(job, now)
  end
  if act:past_moment(now) then
    if not job.taken then
      job.taken = now
      straps.quit(bag)
      native("ENTITY::FREEZE_ENTITY_POSITION", bag, false)
      if act.name == "pick up back ground" then  -- its strap only shows on the game's own hold
        job.linked = now
        toGame(job)
      end
    end
    if job.linked then
      if hasIt(job) then
        if act:follow(bag, now) then job.had = true
        else
          log(string.format("trunk: the bag doesn't go along, %.2f m off: this mod moves it", act.most))
          native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
          job.linked, job.taken = nil, now
        end
      elseif job.had or now - job.linked >= LINK_MS then job.linked, job.taken = nil, now end
    end
    if not job.linked then act:carry(bag, now, job.taken) end
  end
  if act:done(now) then lifted(job, now) end
end

local function stored(job, now)
  finish(job, "a bag is in the car", false, now)
end

local function work(job, now, me)
  if not bags.there(job.ped) or native("ENTITY::IS_ENTITY_DEAD", job.ped) or not job.asked and not bags.there(job.bag) then
    if job.phase == "lifting" and bags.there(job.bag) then dropIt(job) end
    return finish(job, "the ally or the bag is gone", false, now)
  end
  if job.phase ~= "storing" and job.phase ~= "turning" and job.phase ~= "lifting" and job.phase ~= "taking" and (riding(me) or not job.fight and guns.fighting(job.ped)) then
    return finish(job, "called off", true, now)
  end
  if job.phase == "walking" then
    if not openTrunk(job.car) then return finish(job, "the trunk was closed", false, now) end
    if job.fight then
      if bags.apart(coords(job.ped), job.spot) <= AT_TRUNK + 0.8 then job.ended = "arrived"
      elseif now - job.since > FIGHT_RUN_MS then job.ended = "too long under fire" end
    end
    if job.ended == "arrived" then
      job.phase, job.since = "turning", now
      guns.away(job.ped, now)  -- the animation is for empty hands
      local from = coords(job.ped)
      if bags.apart(from, {x = job.spot.x, y = job.spot.y, z = from.z}) <= SLIDE + 0.5 then job.from = from end
      if not job.fight then native("TASK::TASK_ACHIEVE_HEADING", job.ped, boot.heading(job.car), TURN_MS) end
    elseif job.ended then
      finish(job, "didn't get there: " .. job.ended, true, now)
    end
  elseif job.phase == "turning" then
    if job.from then  -- the last bit to where the animation has them stand
      local k = math.min(1, (now - job.since) / SLIDE_MS)
      local a, b = job.from, job.spot
      native("ENTITY::SET_ENTITY_COORDS_NO_OFFSET", job.ped, {x = a.x + (b.x - a.x) * k, y = a.y + (b.y - a.y) * k, z = coords(job.ped).z}, false, false, false, 0.0)
      if k >= 1 then job.from = nil end
    end
    job.act = job.act or anims.stow(job.ped, anims.side(job.ped, job.bag), boot.shape(job.car).open, function() return boot.middle(job.car) end)
    if now - job.since >= TURN_MS and (job.act or now - job.since >= LOAD_MS) then
      if boot.full(job.car) then return finish(job, "the trunk is full by now", true, now) end
      if not job.act then log("trunk: the animation didn't load") end
      boot.count(job.bag, job.car, now)
      native("PED::DETACH_CARRIABLE_ENTITY", job.bag, false, false)
      job.phase, job.since = "storing", now
    end
  elseif job.phase == "storing" then
    if job.act then job.act:update(now) end
    if job.stored then
      if job.act and not job.act.over then
        job.act.ends = job.act.ends or now + HANDS_MS
      else stored(job, now) end
    elseif job.stored == false then
      refused[tostring(job.car)] = true
      if job.act then
        job.act.ends = now
        job.act:update(now)
      end
      finish(job, "the car didn't take the bag", true, now)
    elseif not job.asked and native("ENTITY::IS_ENTITY_ATTACHED", job.bag) ~= true then
      job.asked = true
      if job.act then
        job.act:start(now, job.bag)
        job.act:update(now)
      end
      boot.put(job.bag, job.car, now, job.act and job.act.ms or PUT_MS, function(ok) job.stored = ok end, job.act)
    elseif not job.asked and now - job.since > 1500 then
      finish(job, "the bag wouldn't come off", true, now)
    end
  elseif job.phase == "fetching" then
    if native("ENTITY::IS_ENTITY_ATTACHED", job.bag) == true then
      return finish(job, hold.holder(job.bag) == job.ped and "an ally has the bag" or "somebody else took the bag", false, now)
    end
    local at, to = coords(job.ped), coords(job.bag)
    local far, age = math.sqrt((at.x - to.x) ^ 2 + (at.y - to.y) ^ 2), now - job.since
    local level = math.abs(at.z - to.z) <= GRAB_HEIGHT
    if job.there or level and (far <= GRAB or far <= NEAR_ENOUGH and age > LAST_MS) then
      if not job.there then
        job.there = now
        endTrip(job)
        anims.load_picks()
        -- The last steps, as near as the movement wants them
        job.reach = anims.pick_reach(job.ped, job.bag, bags.of(job.ped)[1] and "hand" or "back")
        if far > job.reach + UP_TO then native("TASK::TASK_GO_TO_ENTITY", job.ped, job.bag, STEP_UP_MS, job.reach, WALK) end
      end
      local waited = now - job.there
      if far <= job.reach + UP_TO or waited > STEP_UP_MS and far <= LIFT_FAR then
        if startLift(job, now) then return end
      end
      if waited > STEP_UP_MS + LOAD_MS and (not job.grabbed or now - job.grabbed > 1000) then
        if not job.grabbed then log(string.format("trunk: no movement for it, %.1f m from the bag", far)) end
        guns.away(job.ped, now)
        job.grabbed = now
        toGame(job)
      end
      if waited > FETCH_MS then finish(job, "the bag wouldn't come along", true, now) end
    elseif age > FETCH_MS then
      finish(job, string.format("didn't pick the bag up, still %.1f m from it", far), true, now)
    elseif not job.best or far < job.best - STALL then
      job.best, job.moved = far, now
    elseif now - job.moved > STALL_MS and not job.fight then
      job.best, job.moved, job.way = far, now, (job.way or 1) % 3 + 1
      log(string.format("trunk: an ally gets no nearer to a bag, %.1f m: another way, %d", far, job.way))
      endTrip(job)
      if job.way == 1 then walkTo(job)
      elseif job.way == 2 then native("TASK::TASK_GO_TO_ENTITY", job.ped, job.bag, -1, 1.0, RUN)
      else native(PICK_UP, job.ped, job.bag, 1, RUN) end
    end
  elseif job.phase == "lifting" then lifting(job, now)
  elseif job.phase == "taking" then
    if hasIt(job) then finish(job, "an ally has the bag", false, now)
    elseif now - job.since > TAKE_MS then
      if native("ENTITY::IS_ENTITY_ATTACHED", job.bag) ~= true then native("PHYSICS::ACTIVATE_PHYSICS", job.bag) end
      finish(job, "the game didn't take the bag", true, now)
    end
  end
end

-- Whether this ped is at the trunk or on the way
function M.busy(ped) return jobs[tostring(ped)] ~= nil end

-- Whether they are just putting a bag in a car or picking one up
function M.loading(ped)
  local job = jobs[tostring(ped)]
  return job ~= nil and (job.phase == "turning" or job.phase == "storing" or job.phase == "lifting" or job.phase == "taking")
end

-- The player wants the bag they carry
function M.call(ped, now)
  local job = jobs[tostring(ped)]
  if job and not M.loading(ped) then finish(job, "the player calls for the bag", true, now) end
end

-- reach: how near is near enough, in metres
local AT, ROOM_MS = 1.6, 400  -- metres to the end of the car, and how often the room is looked at
local roomAt, roomy = -1000, false
function M.near() return nearCar ~= nil end  -- whether an open trunk is around
function M.at(me, now, reach)
  local car = nearCar
  if not car or not openTrunk(car) or refused[tostring(car)] or riding(me) then return nil end
  local from = coords(me)
  if not boot.behind(car, from) or boot.away(car, from) > (reach or AT) then return nil end
  if now - roomAt >= ROOM_MS then roomAt, roomy = now, boot.has_place(car) and not boot.full(car) end
  return roomy and car or nil
end

-- Whether a point of view is about on an open trunk near the player
function M.aimed(me, dir, power)
  local car = findCar(me, true)
  if not car then return nil end
  local from = coords(me)
  if not boot.behind(car, from) or boot.full(car) then return nil end  -- it can't go in through the side
  local to = boot.middle(car)
  local x, y = to.x - from.x, to.y - from.y
  local far = math.sqrt(x * x + y * y)
  local start, speed = throw.free(me, dir, power or 1)
  -- From afar it only counts as one at the trunk when it falls in there by itself
  if boot.away(car, from) > AIM_RANGE and not boot.falls_in(car, start, speed) then return nil end
  local off = math.abs((math.atan(y, x) - math.atan(dir.y, dir.x) + math.pi) % (2 * math.pi) - math.pi)
  if boot.away(car, from) <= AIM_RANGE and off > math.max(AIM_CONE, math.atan(AIM_BESIDE, far)) then return nil end
  local ms, points = AIR_MS_METRE * far, {}
  for i = 0, 4 do
    local k = i / 4
    points[#points + 1] = {x = start.x + (to.x - start.x) * k, y = start.y + (to.y - start.y) * k, z = start.z + (to.z - start.z) * k + 9.81 * (ms / 1000) ^ 2 / 2 * k * (1 - k)}
  end
  if boot.in_the_way(me, points, {car}) then
    log("trunk: something is before it: no help with the aim")
    return nil
  end
  return {car = car, point = to, off = off}
end

-- Each frame: a bag that was thrown at nobody goes in the trunk it falls into
local function catchThrown(now)
  local bag, since, aimedAt = throw.loose()
  if not bag or since == putThrow or now - since > FALL_MS or not bags.there(bag) or not bags.is_cargo(bag) or native("ENTITY::IS_ENTITY_ATTACHED", bag) == true then return end
  local at = coords(bag)
  local car
  local function try(one)
    if one and not car and openTrunk(one) and not refused[tostring(one)] and boot.inside(one, at) then car = one end
  end
  try(aimedAt)
  for _, one in pairs(carsNear(native("PLAYER::PLAYER_PED_ID"), now)) do try(one) end
  if car then
    putThrow = since
    if boot.full(car, bag) then
      log("trunk: no place for the thrown bag")
      return
    end
    boot.put(bag, car, now, THROWN_MS, function(ok)
      if not ok then refused[tostring(car)] = true end
      log(ok and "trunk: the thrown bag is in the car" or "trunk: the car didn't take the thrown bag")
    end, nil, true)
  end
end

-- A bag for an ally with free hands
local function bagFor(ped, me, car, taken, now, range)
  local at, mine = coords(ped), coords(me)
  if bags.apart(at, mine) > LEASH then return nil end
  local best, bestFar, why
  local function look(list)
    for _, bag in ipairs(list) do
      local key = tostring(bag)
      lying[key] = lying[key] or now
      local far = bags.apart(at, coords(bag))
      local players = bags.apart(mine, coords(bag)) <= MINE and throw.has_room(me)
      if taken[key] then why = "somebody else is on it" elseif players then why = "the player is at it"
      elseif now - lying[key] >= LIES_MS and (not best or far < bestFar) then best, bestFar = bag, far end
    end
  end
  look(bags.loose(at, range))
  if car and range == BAG_RANGE then look(bags.loose(mine, range)) end
  return best, why
end

-- Writes down why somebody leaves a bag lying, when that changes
local function leaves(key, why, now)
  local last = whyNot[key]
  if last and (last.text == why or now - last.at < WHY_MS) then return end
  whyNot[key] = {text = why, at = now}
  log("trunk: an ally leaves a bag lying: " .. why)
end

-- crew: a list of {ped}. inAir: a bag being thrown, or nil
local HAS_MS, lastHas = 100, -1000
function M.update(now, me, crew, inAir)
  for i = #lifts, 1, -1 do
    local act = lifts[i]
    if bags.there(act.ped) then act:update(now) else act.over = true end
    if act.over then table.remove(lifts, i) end
  end
  local order = {}
  for _, job in pairs(jobs) do order[#order + 1] = job end
  for _, job in ipairs(order) do
    if mission.on and (job.phase == "walking" or job.phase == "fetching") then finish(job, "a mission is on", true, now) else work(job, now, me) end
  end
  -- An open trunk near the player is measured before a bag comes
  if now - lastNear >= NEAR_MS then
    lastNear = now
    local before = nearCar
    nearCar = not riding(me) and findCar(me) or nil
    if nearCar and nearCar ~= before then lastStowed = -LISTS_MS end  -- one that was just opened: at once
  end
  if nearCar and bags.there(nearCar) then boot.prepare(nearCar, now) end
  if not mission.on then catchThrown(now) end
  boot.update(now, me)
  -- The player no longer has the bag they had
  if now - lastHas >= HAS_MS then
    lastHas = now
    local has = bags.of(me)[1] ~= nil
    if hadBag and not has then hurry = now + HURRY_MS end
    hadBag = has
  end
  keep.update(now, me, function() return findCar(me) end)
  if now - lastStowed >= (now < hurry and SOON_MS or LISTS_MS) then
    lastStowed = now
    local near = findCar(me)
    if near and now - lastLists >= LISTS_MS then
      lastLists = now
      boot.watch_lists(near)
    end
    if near then boot.show_stowed(near, now) end
  end
  behindLids(me, now)
  if now - lastLook < LOOK_MS then return end
  lastLook = now
  for key, since in pairs(lying) do
    if now - since > 60000 then lying[key] = nil end
  end
  if #crew == 0 or mission.on or riding(me) then return end
  local car = findCar(me)

  local taken, underFire = {}, false
  if inAir then
    taken[tostring(inAir)] = true
    lying[tostring(inAir)] = nil
  end
  for _, job in pairs(jobs) do
    taken[tostring(job.bag)] = true
    underFire = underFire or job.fight == true
  end
  for _, member in ipairs(crew) do
    local ped = member.ped
    local key = tostring(ped)
    local fight = native("PED::IS_PED_IN_COMBAT", ped, nil) == true
    fighting[key] = fight and (fighting[key] or now) or nil
    if not jobs[key] and now >= (resting[key] or 0) and not riding(ped) then
      local mine = carriedLoot(ped)
      if mine then
        lying[tostring(mine)] = nil
        -- In a fight one goes at a time, and the others keep shooting
        local ready = not fight or not underFire and now - fighting[key] >= FIGHT_MS
        if car and ready and not taken[tostring(mine)] and not merge.has_to_tidy(ped, now) and not boot.full(car) then
          stow(member, mine, car, now, me, fight)
          underFire = underFire or fight
        end
      end
      -- Room for one more: they take what lies near them, in a fight only what is close and one at a time
      if not jobs[key] and (not fight or not underFire and now - fighting[key] >= FIGHT_MS) then
        local range = fight and FIGHT_RANGE or BAG_RANGE
        if throw.has_room(ped) then
          local bag, why = bagFor(ped, me, car, taken, now, range)
          if bag then
            taken[tostring(bag)] = true
            fetch(member, bag, now, me, fight)
            underFire = underFire or fight
          elseif why then leaves(key, why, now) end
        elseif bags.loose(coords(ped), range)[1] then leaves(key, "their hands are full", now) end
      end
    end
  end
end

return M
