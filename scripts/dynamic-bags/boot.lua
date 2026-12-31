-- A car's trunk: where its floor is, where the bags lie in it
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local measure = require("measure")
local places = require("places")
local mission = require("mission_state")

local M = {}

-- Natives by id
local GET_FLAG = 0x87A9219D7F7F889B  -- _GET_ENTITY_CARRYING_FLAG(bag, flag) -> bool
local SET_FLAG = 0x30B8EEA2E700CEEF  -- _SET_ENTITY_CARRYING_FLAG(bag, flag, bool)
local PICKUP_LIGHT = 0x2142081B5B71B7FE  -- _SET_CARRIABLE_PICKUP_LIGHT(bag, bool)
local FOR_PLAYER = 8
local EVERYTHING, THROUGH_GLASS = -1, 7  -- for the game's rays
local ORIGIN = measure.ORIGIN  -- from the floor to its middle
local OFFER_LOOK_MS = 100
local STILL = 0.3  -- metres a second: a car slower than this stands
local REACH = 1.4
local ROOM_FOR_BAG = 0x350ECDB6FA14F4AE  -- VI_CAN_PED_CARRY_MORE_BAGS(ped) -> bool
local IS_BLOCKED = 0xBA0B3E22173F9FD0  -- VI_GET_ENTITY_INTERACTION_BLOCKED(entity, 0 to 2) -> bool
local SET_BLOCKED = 0x7B6D151AC33AA2EA  -- VI_SET_ENTITY_INTERACTION_BLOCKED(entity, 0 to 2, bool, bool)
local LAND_MS = 4000  -- how long the game may take to move the loot into the trunk
local MISS_MS = 3500  -- a counted bag that isn't in the car by then is put in
local REFILL_MS, REFILLS = 1000, 12
local USUAL = 2
local CAR_INVENTORY = 0xE4281958371DFEEC  -- VI_INVENTORY_GET_INVENTORY_ID_FROM_VEHICLE(vehicle) -> int
local DOOR_BROKEN = 0xFD52CBFD168644A9  -- _IS_VEHICLE_DOOR_BROKEN(vehicle, door) -> bool
local SLIT = 0.002  -- how far a lid is open at the least when a bag has to be in sight
local CLEARED_LOOKS = 15  -- of OFFER_LOOK_MS each
local LEFT_OVER_MS = 3000
local TRUNK, OPEN = 5, 0.3  -- the door's number, and how far open counts
local LOOK_MS = 250
local FOCUS = 0xB8E55F715DD8ED17  -- _SET_OBJECT_TARGETTABLE_FOCUS(object, bool, bool)
local PICKUP_FLAGS = {FOR_PLAYER, 4294967296}
local PROMPT_ON = 0xBEA341AD3E2DBFFF  -- (entity, 2, bool): whether there is a prompt to pick it up
local STAND = 0.35

local shapes = {}  -- tostring(car) -> what was measured
local lids = {}  -- tostring(car) -> how far its lid was open a frame ago
local loads = {}  -- tostring(car) -> {car, shape, list = {{bag, slot}}, most}
local moving = {}  -- bags on their way into a trunk
local lastLook, lastOffer = 0, 0
local NOT_CARRIABLE = 0xD6F67CB29840312D  -- MAKE_OBJECT_NOT_CARRIABLE(object)
local STOW_MS = 2000
local waiting = {}  -- such bags until then: {ticket, bag, car, since}
local KEEP_MS, NEWS_MS = 150, 350
local FLY_LEAST, ARC, ARC_METRE = 300, 0.15, 0.08
local LOOT_CONFIG = 4085319804  -- how a loot bag is carried
local SET_ITEM_ID = 0x95D7E0D259589299  -- (object, item): what the game's scripts call on a bag they have made
local ITEM_ID = 0x5EBD4F93250CD485  -- (object) -> that item
local counting = true  -- off for good once loot went missing
local early = {}  -- tostring(bag) -> the ticket of a bag that isn't in the car yet
local pending = {}  -- tickets whose loot isn't in the trunk yet
local refills = {}  -- bags in somebody's hands whose loot is still in a trunk

local function native(...) return vh.native(...) end
local function wrap(a) return (a + math.pi) % (2 * math.pi) - math.pi end
local function there(e) return bags.there(e) end
local function world(car, p) return native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", car, p) end
local function inCar(car, at) return native("ENTITY::GET_OFFSET_FROM_ENTITY_GIVEN_WORLD_COORDS", car, at) end

-- Lines from one place in a car to another, in the car's own metres
local THROUGH = 4  -- things that one line goes through at most
local struck, hitAt, normal, hitWhat = vh.buffer(32), vh.buffer(32), vh.buffer(32), vh.buffer(32)
local function caster(car)
  local o, x, y, z
  local function pose()
    o = world(car, {x = 0.0, y = 0.0, z = 0.0})
    local function axis(p)
      local q = world(car, p)
      return {x = q.x - o.x, y = q.y - o.y, z = q.z - o.z}
    end
    x, y, z = axis{x = 1.0, y = 0.0, z = 0.0}, axis{x = 0.0, y = 1.0, z = 0.0}, axis{x = 0.0, y = 0.0, z = 1.0}
  end
  local function out(p) return {x = o.x + x.x * p.x + y.x * p.y + z.x * p.z, y = o.y + x.y * p.x + y.y * p.y + z.y * p.z, z = o.z + x.z * p.x + y.z * p.y + z.z * p.z} end
  local function cast(from, to)
    local a, b = out(from), out(to)
    local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
    local long = math.sqrt(dx * dx + dy * dy + dz * dz)
    for _ = 1, THROUGH do
      local handle = native("SHAPETEST::START_EXPENSIVE_SYNCHRONOUS_SHAPE_TEST_LOS_PROBE", a, b, EVERYTHING, nil, THROUGH_GLASS)
      if not handle or handle == 0 or native("SHAPETEST::GET_SHAPE_TEST_RESULT", handle, struck, hitAt, normal, hitWhat, true) ~= 2 or struck:u32(0) == 0 then return nil end
      local p = hitAt:vector(0)
      if hitWhat:entity(0) == car then
        local d = {x = p.x - o.x, y = p.y - o.y, z = p.z - o.z}
        return {x = d.x * x.x + d.y * x.y + d.z * x.z, y = d.x * y.x + d.y * y.y + d.z * y.z, z = d.x * z.x + d.y * z.y + d.z * z.z}
      end
      a = {x = p.x + dx / long * 0.02, y = p.y + dy / long * 0.02, z = p.z + dz / long * 0.02}
      if (b.x - a.x) * dx + (b.y - a.y) * dy + (b.z - a.z) * dz <= 0 then return nil end
    end
    return nil
  end
  return cast, pose
end

-- What a line from one place in the world to another meets first, or nil
function M.look(from, a, b)
  local handle = native("SHAPETEST::START_EXPENSIVE_SYNCHRONOUS_SHAPE_TEST_LOS_PROBE", a, b, EVERYTHING, from, THROUGH_GLASS)
  if not handle or handle == 0 then return nil end
  local struck, at, normal, entity = vh.buffer(32), vh.buffer(32), vh.buffer(32), vh.buffer(32)
  local state = native("SHAPETEST::GET_SHAPE_TEST_RESULT", handle, struck, at, normal, entity, true)
  return state == 2 and struck:u32(0) ~= 0 and entity:entity(0) or nil
end

-- Whether something is in the way from one place to the next in `points`, seen from the ped `from`. Those in
-- `but`, what hangs on them and other bags are not
local PASSES = 5  -- things that aren't in the way, on one piece of it
local SOLID, NO_GHOSTS = 95, 4  -- the map, cars, people, things and glass
function M.in_the_way(from, points, but)
  local function passes(e)
    if not e or not there(e) then return false end
    local on = native("ENTITY::IS_ENTITY_ATTACHED", e) == true and hold.holder(e) or nil
    for _, one in ipairs(but) do
      if e == one or on == one then return true end
    end
    return e == from or on == from or bags.is_cargo(e)
  end
  for i = 1, #points - 1 do
    local a, b = points[i], points[i + 1]
    local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
    local long = math.sqrt(dx * dx + dy * dy + dz * dz)
    for _ = 1, long > 0.01 and PASSES or 0 do
      local handle = native("SHAPETEST::START_EXPENSIVE_SYNCHRONOUS_SHAPE_TEST_LOS_PROBE", a, b, SOLID, from, NO_GHOSTS)
      if not handle or handle == 0 or native("SHAPETEST::GET_SHAPE_TEST_RESULT", handle, struck, hitAt, normal, hitWhat, true) ~= 2 or struck:u32(0) == 0 then break end
      local e = hitWhat:entity(0)
      if not passes(e) then return e or true, {at = hitAt:vector(0), normal = normal:vector(0)} end
      local p = hitAt:vector(0)
      a = {x = p.x + dx / long * 0.05, y = p.y + dy / long * 0.05, z = p.z + dz / long * 0.05}
      if (b.x - a.x) * dx + (b.y - a.y) * dy + (b.z - a.z) * dz <= 0 then break end
    end
  end
  return nil
end

-- The same for a bag that moves from one place to another
local HALF_WIDE, HALF_HIGH, AHEAD = 0.22, 0.12, 0.15  -- metres
function M.strikes(from, a, b, but)
  local what, where = M.in_the_way(from, {a, b}, but)
  if what then return what, where end
  local dx, dy, dz = b.x - a.x, b.y - a.y, b.z - a.z
  local long, flat = math.sqrt(dx * dx + dy * dy + dz * dz), math.sqrt(dx * dx + dy * dy)
  if long < 0.01 or flat < 0.001 then return nil end
  local k = (long + AHEAD) / long
  local sx, sy = dy / flat * HALF_WIDE, -dx / flat * HALF_WIDE
  for _, side in ipairs({{sx, sy, 0.0}, {-sx, -sy, 0.0}, {0.0, 0.0, HALF_HIGH}, {0.0, 0.0, -HALF_HIGH}}) do
    local p = {x = a.x + side[1], y = a.y + side[2], z = a.z + side[3]}
    what, where = M.in_the_way(from, {p, {x = p.x + dx * k, y = p.y + dy * k, z = p.z + dz * k}}, but)
    if what then return what, where end
  end
  return nil
end

-- Bones of a car: the hinge of the lid, a back wheel
local BOOT, REAR_WHEEL, CARGO = vh.joaat("boot"), vh.joaat("wheel_lr"), vh.joaat("cargo_volume")
local SMALL_TURN = 0.03  -- bags don't lie quite straight

-- Where a bone of the car is, in the car's own metres, or nil
local function bone(car, name)
  local index = native("ENTITY::GET_ENTITY_BONE_INDEX_BY_NAME", car, name)
  if not index or index < 0 then return nil end
  local at = inCar(car, native("ENTITY::GET_WORLD_POSITION_OF_ENTITY_BONE", car, index))
  return (at.x ~= 0 or at.y ~= 0 or at.z ~= 0) and math.abs(at.x) < 3 and math.abs(at.y) < 8 and math.abs(at.z) < 4 and at or nil
end

-- The lowest and the highest corner of the car, in its own metres
local function corners(car)
  for _, model in ipairs{vh.model_key(car) or false, native("ENTITY::GET_ENTITY_MODEL", car) or false} do
    local low, high = vh.buffer(32), vh.buffer(32)
    if model and pcall(vh.native, "MISC::GET_MODEL_DIMENSIONS", model, low, high) then
      local a, b = low:vector(0), high:vector(0)
      if a and b and b.z - a.z > 0.8 and b.z - a.z < 6 and b.y - a.y > 2 then return a, b end
    end
  end
  return nil
end

local function text(p) return p and string.format("%.2f/%.2f/%.2f", p.x, p.y, p.z) or "none" end

local LINES = 14  -- at most in a frame while there is time
local AGAIN, TRIES = 1500, 3

-- Begins to measure a car's trunk
local function begin(car, last)
  local low, high = corners(car)
  local hinge, wheel, cargo = bone(car, BOOT), bone(car, REAR_WHEEL), bone(car, CARGO)
  local ground = low and low.z or wheel and wheel.z - 0.34 or -0.55
  local cast, pose = caster(car)
  pose()
  -- Some cars have their trunk in front
  local front = (cargo or hinge or {y = -1}).y > 0
  local side = front and 1 or -1
  local back
  for _, up in ipairs{0.4, 0.55, 0.7} do
    local hit = cast({x = 0.0, y = 8.0 * side, z = ground + up}, {x = 0.0, y = 0.0, z = ground + up})
    if hit and hit.y * side > 0.8 and (not back or hit.y * side > back * side) then back = hit.y end
  end
  back = back or low and (front and high.y - 0.05 or low.y + 0.05) or 2.2 * side
  return {car = car, pose = pose, side = side, back = back, slots = {}, tries = (last and last.tries or 0) + 1, ms = 0,
    bones = {cargo = cargo, hinge = hinge}, ground = ground,
    work = measure.start(cast, {cargo = cargo, hinge = hinge, back = {x = 0.0, y = back, z = ground}})}
end

-- Some more lines for a car, or all that are left
local function go(shape, lines)
  shape.pose()
  shape.frames = (shape.frames or 0) + 1
  local work = shape.work
  if not work:step(lines) then return end
  shape.done = vh.ticks()
  local cargo, side = shape.bones.cargo, shape.side
  shape.slots, shape.open = work.places, work.open == true
  shape.floor = work.floor or cargo and cargo.z or shape.ground + 0.5
  local a, b = work.low, work.high
  if not a or b - a < 0.3 then
    local middle = cargo and cargo.y or shape.back - side * 0.6
    a, b = middle - 0.35, middle + 0.35
  end
  shape.from, shape.to = side < 0 and a or b, side < 0 and b or a
  local list = {}
  for i, p in ipairs(shape.slots) do list[i] = string.format("%.2f/%.2f/%.2f%s", p.x, p.y, p.z, p.turn ~= 0 and " turned" or "") end
  log(string.format("trunk: measured %s in %d frames, %d lines: %s", tostring(vh.model_key(shape.car)), shape.frames, work.lines,
    #list > 0 and #list .. " places" or "NOT CLEAR, bags in it aren't shown: " .. tostring(work.why)))
  log(string.format("trunk: floor %s, %s wide, from %.2f to %.2f, the car ends at %.2f, ground %.2f, open %.2f%s. Hinge %s, cargo %s, wheel %s", work.floor and string.format("%.2f", work.floor) or "none",
    work.right_ and string.format("%.2f", work.right_ - work.left_) or "?", shape.from, shape.to, shape.back, shape.ground,
    native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", shape.car, TRUNK) or -1, shape.open and ", nothing over it" or "",
    text(shape.bones.hinge), text(cargo), text(bone(shape.car, REAR_WHEEL))))
  if #list > 0 then log("trunk: places " .. table.concat(list, ", ")) end
end

-- The game's own vehicles are in a list
local names
local function nameOf(car)
  if not names then
    names = {}
    for name in pairs(places) do
      local ok, key = pcall(vh.find_model, name)
      if ok and key then names[key] = name end
      names[vh.joaat(name)] = name
    end
  end
  local long, short = vh.model_key(car), native("ENTITY::GET_ENTITY_MODEL", car)
  return long and names[long] or short and names[short]
end

-- Takes a car's places from the list, or false
local SAME = 0.04
local function fromList(shape)
  local name = nameOf(shape.car)
  local known, cargo = name and places[name], shape.bones.cargo
  if not known then return false end
  local cy, cz, floor, from, to, open, list = table.unpack(known)
  if not cargo or math.abs(cargo.y - cy) > SAME or math.abs(cargo.z - cz) > SAME then
    log(string.format("trunk: this %s isn't the game's own, its trunk is at %s: it is measured", name, text(cargo)))
    return false
  end
  shape.floor, shape.from, shape.to, shape.open, shape.slots = floor, from, to, open, {}
  for i, p in ipairs(list) do shape.slots[i] = {x = p[1], y = p[2], z = p[3], turn = p[4] == 1 and math.pi / 2 or 0.0, layer = p[5]} end
  shape.done, shape.tries = vh.ticks(), TRIES
  log(string.format("trunk: %s is in the list: %s, floor %.2f, the car ends at %.2f", name, #list > 0 and #list .. " places" or "no room for a bag to be seen", floor, shape.back))
  return true
end

local function start(car, last)
  local shape = begin(car, last)
  if not fromList(shape) and not last then log("trunk: " .. tostring(vh.model_key(car)) .. " isn't in the list: it is measured") end
  return shape
end

-- A car with an open trunk is near: it is measured before it is needed
function M.prepare(car, now)
  local key = tostring(car)
  local shape = shapes[key]
  if shape and shape.done then
    -- Not clear: perhaps the lid was still moving, or somebody stood in it
    if #shape.slots > 0 or shape.tries >= TRIES or now - shape.done < AGAIN or loads[key] and loads[key].list[1] then return end
    shape = nil
  end
  if not shape then
    -- While the lid still moves it may be in the way
    local angle = native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", car, TRUNK) or 0
    local before = lids[key]
    lids[key] = angle
    if not before or math.abs(before - angle) > 0.002 then return end
    lids = {}
    for k, old in pairs(shapes) do
      if not there(old.car) then shapes[k] = nil end
    end
    shapes[key] = start(car, shapes[key])
    if loads[key] then loads[key].shape = shapes[key] end
    return
  end
  go(shape, LINES)
end

-- Measured once for each car
function M.shape(car)
  local key = tostring(car)
  local shape = shapes[key]
  if not shape then
    shape = start(car)
    shapes[key] = shape
  end
  if not shape.done then go(shape, math.huge) end
  return shape
end

-- The middle of the trunk, a bit above its floor: where a throw goes
function M.middle(car)
  local s = M.shape(car)
  return world(car, {x = 0.0, y = (s.from + s.to) / 2, z = s.floor + 0.3})
end

-- Where somebody stands to load it
function M.stand(car)
  local s = M.shape(car)
  return world(car, {x = 0.0, y = s.back + s.side * STAND, z = 0.0})
end
function M.heading(car)
  return wrap(native("ENTITY::GET_ENTITY_HEADING", car) + (M.shape(car).side > 0 and math.pi or 0.0))
end
function M.behind(car, at)
  local s = M.shape(car)
  return inCar(car, at).y * s.side > s.back * s.side - 0.6
end

-- Whether a loose bag is in the trunk: really in it, not just near it or over it
function M.inside(car, at)
  local s, o = M.shape(car), inCar(car, at)
  local deep = (s.from - o.y) * s.side
  return math.abs(o.x) <= 0.7 and deep >= -0.05 and deep <= math.abs(s.to - s.from) + 0.1 and o.z >= s.floor - 0.1 and o.z <= s.floor + 0.4
end

-- Metres across the ground from somebody to the end of the car that the trunk is at
function M.away(car, at)
  local s, o = M.shape(car), inCar(car, at)
  return math.sqrt(math.max(math.abs(o.x) - 0.6, 0) ^ 2 + math.max((o.y - s.back) * s.side, 0) ^ 2)
end

-- Whether something thrown from `at` at this speed falls into the trunk by itself
local GRAVITY, IN_X, OVER, FALLS_MS = 9.81, 0.6, 0.2, 2000
function M.falls_in(car, at, speed)
  local s = M.shape(car)
  for ms = 0, FALLS_MS, 20 do
    local t = ms / 1000
    local o = inCar(car, {x = at.x + speed.x * t, y = at.y + speed.y * t, z = at.z + speed.z * t - GRAVITY * t * t / 2})
    local deep = (s.from - o.y) * s.side  -- how far past the trunk's edge
    -- Low enough at the other end it stops there and drops down
    if deep > math.abs(s.to - s.from) then return o.z >= s.floor and o.z <= s.floor + 0.4 and math.abs(o.x) <= IN_X end
    if o.z <= s.floor + ORIGIN then return deep >= 0 and math.abs(o.x) <= IN_X end
    if deep < 0 and (s.back - o.y) * s.side >= 0 and o.z < s.floor + OVER then return false end  -- it hits the edge
  end
  return false
end

-- A place for a bag that isn't shown
local function hiddenPlace(shape) return {x = 0.0, y = (shape.from + shape.to) / 2, z = shape.floor + ORIGIN, turn = 0.0} end

local function loadOf(car)
  local key = tostring(car)
  loads[key] = loads[key] or {car = car, shape = M.shape(car), list = {}}
  return loads[key]
end

-- Whether the trunk has no place left for a bag
function M.full(car, but)
  local load = loadOf(car)
  local trunk, own = bags.trunk(car)
  local most, taken = trunk and trunk.most or USUAL, trunk and trunk.taken or bags.count_in(own) or 0
  if load.most ~= most or load.known ~= (trunk ~= nil) then
    load.most, load.known = most, trunk ~= nil
    log(trunk and string.format("trunk: the game gives this car %d places for bags, %d taken, in %s inventory", most, taken, trunk.own and "its own" or "its owner's")
      or string.format("trunk: the game names no places in this car, so %d. Its things: %s", most, bags.describe(own)))
  end
  -- What the game counts, and the bags in the car or on their way that it doesn't count
  local seen, key = {}, but and tostring(but)
  local function add(bag, ticket)
    local k = tostring(bag)
    if seen[k] then return end
    seen[k] = true
    if ticket and ticket.guid then
      if k == key then taken = taken - 1 end
    elseif k ~= key then taken = taken + 1 end
  end
  for _, item in ipairs(load.list) do add(item.bag, item.ticket) end
  for _, ticket in pairs(early) do
    if ticket.car == car then add(ticket.bag, ticket) end
  end
  return taken >= most
end

-- The deepest free place, or with `from` the one nearest to there
local function freeSlot(load, from)
  local used, best, least = {}, nil, nil
  for _, item in ipairs(load.list) do used[item.slot or 0] = true end
  for i, slot in ipairs(load.shape.slots) do
    if not used[i] then
      if not from then return i end
      local d = (slot.x - from.x) ^ 2 + (slot.y - from.y) ^ 2 + slot.layer * 100
      if not best or d < least then best, least = i, d end
    end
  end
  return best
end

-- How many bags of other mods lie in trunks, or are on their way into one
function M.own_in_trunks()
  local n = 0
  for _, load in pairs(loads) do
    for _, item in ipairs(load.list) do
      if there(load.car) and there(item.bag) and bags.owned(item.bag) then n = n + 1 end
    end
  end
  return n
end

-- How many bags of other mods the game counts in this car's trunk
function M.others(car)
  local load, n = loads[tostring(car)], 0
  for _, item in ipairs(load and load.list or {}) do
    if item.ticket and item.ticket.added then n = n + 1 end
  end
  return n
end

-- Whether a bag that the game doesn't count can lie in this car
function M.has_place(car) return freeSlot(loadOf(car)) ~= nil end

local function lay(e, car, at, turn)
  native("ENTITY::ATTACH_ENTITY_TO_ENTITY", e, car, 0, at, {x = 0.0, y = 0.0, z = turn}, false, false, false, false, 2)
end

-- A bag in a car can't be picked up by looking at it, only with the game's own trunk option
local function block(item, on)
  if item.plain or (item.blocked == true) == on or not there(item.bag) then return end
  if on then
    item.flags = {}
    for _, flag in ipairs(PICKUP_FLAGS) do item.flags[flag] = native(GET_FLAG, item.bag, flag) == true end
  end
  for flag, was in pairs(item.flags) do
    if was then native(SET_FLAG, item.bag, flag, not on) end
  end
  native(FOCUS, item.bag, not on, false)
  native(PROMPT_ON, item.bag, 2, not on)
  if not on then
    for part = 0, 2 do native(SET_BLOCKED, item.bag, part, false, false) end
  end
  if item.noTarget then native("OBJECT::SET_OBJECT_TARGETTABLE", item.bag, not on) end
  item.blocked = on or nil
end

-- Whether the game has a bag's loot in the trunk
local function counted(item)
  local t = item.ticket
  return t ~= nil and t.guid ~= nil and not t.failed
end

-- A bag that the game counts there only comes out with the trunk option
local function makePlain(item, car)
  if item.plain or not counted(item) or not (item.strict or mission.on or bags.owned(item.bag)) then return end
  if hold.holder(item.bag) ~= car then return end
  block(item, true)
  native(NOT_CARRIABLE, item.bag)
  item.plain = true
  log("trunk: a counted bag can no longer be picked up: " .. bags.passport(item.bag))
end
-- It is a bag again
local function unplain(item)
  if item.plain and there(item.bag) then native("TASK::TASK_CARRIABLE", item.bag, LOOT_CONFIG, nil, 0, 0) end
  item.plain = nil
end

-- What the player looks at, while they stand at the trunk
local function watchFocus(load)
  local out = vh.buffer(16)
  if native("PLAYER::GET_PLAYER_INTERACTION_TARGET_ENTITY", 255, out, false, false) ~= true then return end
  local at = tostring(out:entity(0))
  for _, item in ipairs(load.list) do
    if item.blocked and tostring(item.bag) == at then
      if not item.noTarget then
        item.noTarget = true
        native("OBJECT::SET_OBJECT_TARGETTABLE", item.bag, false)
        log("trunk: the player can still look at a bag in the car: it can't be targeted now")
        item.strict = true
      elseif not item.told then
        item.told = true
        log("trunk: the player can STILL look at a bag in the car")
      end
      item.looked = true
    end
  end
end

-- Under a closed lid nobody can see a bag
local function show(item, on)
  if (item.quiet ~= true) == on or not there(item.bag) then return end
  if not on then log(item.noPlace and "trunk: a counted bag without a place is out of sight" or "trunk: the lid is closed: a bag is out of sight") end
  native(PICKUP_LIGHT, item.bag, on)
  native("ENTITY::SET_ENTITY_VISIBLE", item.bag, on)
  item.quiet = not on or nil
end

-- Undoes what kept a bag fixed beside the car
local function unfix(item)
  if item.fixed and there(item.bag) then
    native("ENTITY::FREEZE_ENTITY_POSITION", item.bag, false)
    native("ENTITY::SET_ENTITY_COLLISION", item.bag, true, true, false)
  end
  item.fixed = nil
end

-- The bag is no longer this trunk's
local function letGo(item)
  unfix(item)
  unplain(item)  -- before the next one, which leaves plain things alone
  block(item, false)
  show(item, true)
  bags.kept[tostring(item.bag)] = nil
end

-- The loot is somebody's or gone with the car: the empty bag has nothing more to show
local function vanish(bag)
  bags.kept[tostring(bag)], bags.shells[tostring(bag)] = nil, nil
  if not there(bag) then return true end
  if bags.pieces(bag) > 0 then return false end
  native("ENTITY::SET_ENTITY_VISIBLE", bag, false)
  bags.delete(bag)
  return true
end

-- Just before somebody lets go of a bag that goes into a car
function M.count(bag, car, now)
  local k = tostring(bag)
  if not counting or early[k] or not bags.is_cargo(bag) then return end
  local except = {}
  for _, ticket in ipairs(pending) do
    if ticket.car == car then except[ticket.slot] = true end
  end
  local ticket, why = bags.stow(bag, car, except)
  log((ticket and "count: a bag goes to the game's trunk: " or "count: the bag isn't counted: ") .. why)
  if not ticket then return end
  ticket.since = now
  early[k], pending[#pending + 1] = ticket, ticket
end

-- Looks whether the game has moved the loot
local function land(now)
  for i = #pending, 1, -1 do
    local t = pending[i]
    if not there(t.car) and not t.added then
      table.remove(pending, i)
      log("count: the car went away before the loot was in it")
    elseif bags.landed(t) then
      table.remove(pending, i)
      if t.over or not there(t.car) then
        log("count: the bag is no longer in the car: what was added for it goes too")
        bags.unbook(t)
        goto next
      end
      local trunk = bags.trunk(t.car)
      log(string.format("count: the game counts the bag, %d ms later: %d of %d places taken, %d pieces of loot in it", now - t.since, trunk and trunk.taken or -1, trunk and trunk.most or -1, t.there))
    elseif now - t.since > LAND_MS then
      -- Not moved: then the loot is still in the bag, and it is a bag like any other
      local left = there(t.bag) and bags.pieces(t.bag) or 0
      if left > 0 or now - t.since > 3 * LAND_MS then
        table.remove(pending, i)
        t.failed = true
        bags.shells[tostring(t.bag)] = nil
        log(string.format("count: the game didn't take the bag: %d of %d pieces are still in it, %d in the trunk. The car: %s", left, t.pieces, t.there or 0, bags.describe(t.inventory)))
        if left < t.pieces then
          counting = false
          log("count: loot is missing: no more bags are counted")
        end
      end
    end
    ::next::
  end
end

-- The player took a counted bag from its place by looking at it
local grabs = {}  -- {bag, ticket, to, since}
local GRAB_MS, WATCH_MS = 1500, 3000
local swaps = {}  -- bags of other mods that the game gives a new one for: {kg, car, since}
local follow

local function endGrab(g, i)
  table.remove(grabs, i)
  bags.shells[tostring(g.bag)] = nil
end

local function watchGrabs(me, now)
  for i = #grabs, 1, -1 do
    local g = grabs[i]
    local mine = there(g.bag) and native("ENTITY::IS_ENTITY_ATTACHED", g.bag) == true and hold.holder(g.bag) == me
    if g.done then
      if not mine or now - g.done > WATCH_MS then table.remove(grabs, i)
      elseif bags.taken(g.to, g.bag, g.ticket, me) and g.to.other then
        table.remove(grabs, i)
        log("grab: the game made a bag of its own: the other one goes")
        if bags.owned(g.bag) then bags.adopt(g.to.other, bags.owned(g.bag)) end
        bags.unlink(g.bag)  -- first, else the loot goes away with it
        vanish(g.bag)
      end
    elseif not mine then
      endGrab(g, i)
      bags.untake(g.to, g.ticket)
      log("grab: the player let go of it too soon: the loot goes back into the trunk")
      if there(g.bag) and not bags.owned(g.bag) then vanish(g.bag) end
    elseif bags.taken(g.to, g.bag, g.ticket, me) then
      g.done = now
      bags.shells[tostring(g.bag)] = nil
      log(string.format("grab: the bag and its %d pieces are the player's, %d ms later", g.ticket.pieces, now - g.since))
      if g.to.other then g.done = now end
    elseif now - g.since > GRAB_MS then
      log("grab: the game didn't move the loot" .. (g.to.guid and ", the bag doesn't stand for it: it goes back into the trunk" or ""))
      bags.untake(g.to, g.ticket)
      endGrab(g, i)
      if not bags.owned(g.bag) then
        if g.to.guid then
          vanish(g.bag)
        else
          bags.shells[tostring(g.bag)] = true
          follow(g.bag, g.ticket, now)
        end
      end
    end
  end
end

local function grab(bag, ticket, me, now)
  if ticket.added then
    bags.shells[tostring(bag)] = nil
    bags.unbook(ticket)
    return log("grab: another mod's bag was taken out of the trunk")
  end
  if not ticket.guid or hold.holder(bag) ~= me then return follow(bag, ticket, now) end
  local ok, to, why = pcall(bags.take, ticket, me)
  if not ok then to, why = nil, to end
  log("grab: the player took a counted bag out by hand: " .. tostring(why))
  if not to then return follow(bag, ticket, now) end
  grabs[#grabs + 1] = {bag = bag, ticket = ticket, to = to, since = now}
end

-- The new bag for one of another mod's comes into the player's hands
local function watchSwaps(me, now)
  for i = #swaps, 1, -1 do
    local s = swaps[i]
    if now - s.since > WATCH_MS then
      table.remove(swaps, i)
      log("trunk: no new bag was seen for another mod's bag")
    else
      for _, bag in ipairs(bags.of(me)) do
        if bags.is_loot(bag) and bags.pieces(bag) == 0 and not bags.shells[tostring(bag)] then
          table.remove(swaps, i)
          log("trunk: another mod's bag came out as a new one: it has the tag " .. (bags.adopt(bag, s.kg) and "too" or "NOT"))
          break
        end
      end
    end
  end
end

-- Somebody has the bag that was in sight in their hands
function follow(bag, ticket, now)
  if ticket.added then
    bags.shells[tostring(bag)] = nil
    return bags.unbook(ticket)
  end
  for _, r in ipairs(refills) do
    if r.bag == bag then return end
  end
  refills[#refills + 1] = {bag = bag, ticket = ticket, since = now, at = -REFILL_MS, times = 0}
  log("count: the bag in sight was picked up: its loot follows")
end

local function pourBack(now)
  for i = #refills, 1, -1 do
    local r = refills[i]
    if now - r.at >= REFILL_MS then
      r.at = now
      local left = there(r.ticket.car) and r.ticket.guid and bags.left_in(r.ticket) or 0
      if not there(r.bag) or left <= 0 and r.ticket.guid or r.times >= REFILLS then
        table.remove(refills, i)
        bags.shells[tostring(r.bag)] = nil
        log(string.format("count: %d of %d pieces are in the bag that was picked up, %d still in the trunk", there(r.bag) and bags.pieces(r.bag) or 0, r.ticket.pieces, left))
        if left > 0 then
          -- The trunk has the loot, so the empty bag goes
          if there(r.bag) then vanish(r.bag) end
        elseif r.times == 0 and r.ticket.guid and there(r.bag) and not bags.owned(r.bag) and bags.pieces(r.bag) == 0 then
          vanish(r.bag)  -- the trunk option gave the loot in a new bag, so the empty one goes
        end
      elseif r.ticket.failed then
        table.remove(refills, i)
      elseif r.ticket.guid and bags.refill(r.bag, r.ticket) or now - r.since > 5000 then r.times = r.times + 1 end
    end
  end
end

-- Counted bags that didn't get into the car
local function missed(now)
  for k, t in pairs(early) do
    if t.failed or not there(t.bag) then early[k] = nil
    elseif now - t.since > MISS_MS then
      early[k] = nil
      if not there(t.car) then vanish(t.bag)
      elseif native("ENTITY::IS_ENTITY_ATTACHED", t.bag) == true then follow(t.bag, t, now)
      else
        early[k] = t
        log("count: a counted bag missed the trunk: it is laid in it")
        M.put(t.bag, t.car, now, 250, function() end, nil, true)
      end
    end
  end
end

-- Puts a bag that nobody holds in a car: it moves to its place in `ms` and lies there
function M.put(bag, car, now, ms, done, act, thrown, near, speed)
  local load = loadOf(car)
  local slot = freeSlot(load, near or thrown and inCar(car, native("ENTITY::GET_ENTITY_COORDS", bag, true)))
  local ticket = early[tostring(bag)]
  if ticket and ticket.car ~= car then ticket = nil end
  -- Without a place only a bag whose loot goes to the trunk can stay
  if not slot and not ticket then
    native("PHYSICS::ACTIVATE_PHYSICS", bag)
    return done(false)
  end
  if ticket then early[tostring(bag)] = nil end
  local place = slot and load.shape.slots[slot] or hiddenPlace(load.shape)
  if not slot then log("trunk: there is no place where this bag would look right: it goes out of sight in the trunk") end
  local item = {ticket = ticket, bag = bag, slot = slot, place = place, noPlace = not slot or nil,
    turn = place.turn + ((slot or 2) % 3 - 1) * SMALL_TURN + (act and act:flip(car) or 0)}
  load.list[#load.list + 1] = item
  moving[#moving + 1] = {item = item, load = load, since = now, ms = ms, done = done, act = act,
    from = inCar(car, native("ENTITY::GET_ENTITY_COORDS", bag, true)), to = item.place}
  if speed then
    local job = moving[#moving]
    local far = bags.apart(job.from, job.to)
    local r = native("ENTITY::GET_ENTITY_ROTATION", bag, 2)
    job.ms = math.floor(math.max(FLY_LEAST, far / speed * 1000))
    job.arc = ARC + ARC_METRE * far
    job.tilt = {x = r.x, y = r.y, z = wrap(r.z - native("ENTITY::GET_ENTITY_HEADING", car) - item.turn)}
    log(string.format("trunk: it flies %.1f m in %d ms", far, job.ms))
  end
end

local function drop(job)
  for i, item in ipairs(job.load.list) do
    if item == job.item then table.remove(job.load.list, i) break end
  end
end

local function describe(e, car)
  if not e or not there(e) then return "none" end
  local at = inCar(car, native("ENTITY::GET_ENTITY_COORDS", e, true))
  return string.format("%s at %.2f %.2f %.2f, model %s, tint %s", native("ENTITY::IS_ENTITY_VISIBLE", e) == true and "visible" or "hidden", at.x, at.y, at.z,
    tostring(vh.model_key(e)), tostring(native("OBJECT::GET_OBJECT_TINT_INDEX", e)))
end

-- The bag lies in its place
local function layBag(item, car)
  unfix(item)
  bags.kept[tostring(item.bag)] = true  -- nobody else fetches it
  lay(item.bag, car, item.place, item.turn)
  if not item.quiet then native("ENTITY::SET_ENTITY_VISIBLE", item.bag, true) end
  item.laid = true
end

local function move(job, now)
  local bag, car, item = job.item.bag, job.load.car, job.item
  if not there(car) or not there(bag) then
    drop(job)
    if item.ticket then bags.unbook(item.ticket) end
    if item.ticket and item.ticket.guid and not item.ticket.added then vanish(bag) end
    job.done(false)
    return true
  end
  local k = math.min(1, (now - job.since) / job.ms)
  local a, b, e = job.from, job.to, k * k * (3 - 2 * k)
  if job.act and there(job.act.ped) then
    job.act:carry(bag, now, world(car, b), native("ENTITY::GET_ENTITY_HEADING", car) + item.turn)
  elseif job.arc then
    -- As a thrown thing moves: the same speed all the way, up and down again
    local r = 1 - k
    hold.put(bag, car, 0, {x = a.x + (b.x - a.x) * k, y = a.y + (b.y - a.y) * k, z = a.z + (b.z - a.z) * k + 4 * job.arc * k * r},
      {x = job.tilt.x * r, y = job.tilt.y * r, z = item.turn + job.tilt.z * r})
  else hold.put(bag, car, 0, {x = a.x + (b.x - a.x) * e, y = a.y + (b.y - a.y) * e, z = a.z + (b.z - a.z) * e + 0.18 * math.sin(math.pi * k)}, {x = 0.0, y = 0.0, z = item.turn * k}) end
  if k >= 1 then
    layBag(item, car)
    makePlain(item, car)
    if item.noPlace and counted(item) then show(item, false) end
    log("trunk: the bag itself lies in the car: " .. describe(bag, car))
    job.done(true)
    return true
  end
  return false
end

-- Whether anybody could look into the trunk, if only through a slit
local function ajar(load)
  return load.shape.open or (native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", load.car, TRUNK) or 0) > SLIT
    or native(DOOR_BROKEN, load.car, TRUNK) == true
end

local function isOpen(car)
  return (native("VEHICLE::GET_VEHICLE_DOOR_ANGLE_RATIO", car, TRUNK) or 0) >= OPEN
end

-- The player stands at the trunk
local function float(item)
  if item.fixed then return false end
  native("ENTITY::DETACH_ENTITY", item.bag, false, false)
  native("ENTITY::FREEZE_ENTITY_POSITION", item.bag, true)
  native("ENTITY::SET_ENTITY_COLLISION", item.bag, false, false, false)
  item.fixed = true
  return true
end

-- One that the game doesn't count can only be taken out by looking at it
local function present(item)
  if not float(item) then return end
  -- One that the mod has made may lack what the game gives a bag that somebody has carried
  local text = {}
  for _, flag in ipairs(PICKUP_FLAGS) do
    local was = native(GET_FLAG, item.bag, flag) == true
    text[#text + 1] = "flag " .. flag .. " " .. tostring(was)
    if not was then native(SET_FLAG, item.bag, flag, true) end
  end
  for part = 0, 2 do
    local was = native(IS_BLOCKED, item.bag, part) == true
    if was then native(SET_BLOCKED, item.bag, part, false, false) end
    text[#text + 1] = "blocked " .. part .. " " .. tostring(was)
  end
  native(PICKUP_LIGHT, item.bag, true)
  if not item.offered then log("trunk: a bag can be picked up: " .. table.concat(text, ", ") .. ", " .. bags.passport(item.bag)) end
  item.offered = true
end

-- Now and then, for a bag that lies in the car
local function checkLaid(item, car, now, me, near, riding)
  local bag = item.bag
  if not there(bag) then
    log("trunk: a bag in the car is gone: the game has removed it" .. (item.ticket and item.ticket.guid and not item.ticket.added and ". Its loot is in the trunk" or ""))
    if item.ticket then bags.unbook(item.ticket) end
    return true
  end
  local holder = native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
  if holder == nil then
    if not (item.fixed and near) then layBag(item, car) end
  elseif holder ~= car then
    -- The game counts a bag as the player's for a while and may take it back from afar, to have one for new
    -- loot
    if holder == me and (riding or bags.apart(native("ENTITY::GET_ENTITY_COORDS", me, true), world(car, item.place)) > 4) then
      log("trunk: the game took a bag out of the car from afar: it goes in again")
      native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
      return false
    end
    if counted(item) and bags.in_trunk(item.ticket) then
      log("trunk: somebody picked up a counted bag: it goes back, as its loot is in the trunk")
      native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
      return false
    end
    log("trunk: a bag was taken out: it was attached to the car" .. (holder == me and ", the player has it" or ""))
    if item.ticket and not item.ticket.failed then grab(bag, item.ticket, me, now) end
    return true
  end
  if not item.quiet and native("ENTITY::IS_ENTITY_VISIBLE", bag) ~= true then
    if not item.unseen then log("trunk: a bag in the car was hidden: it is shown again") end
    item.unseen = true
    native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
  end
  if near and (not item.ticket or item.ticket.failed) then present(item)
  elseif near and counted(item) and not item.plain and not item.strict and not mission.on and not bags.owned(bag) then
    block(item, true)
    if float(item) then
      for part = 0, 2 do native(SET_BLOCKED, bag, part, true, false) end
    end
  end
  return false
end

-- Whether the player stands at the open trunk with room for one more bag
local function atTrunk(car, me)
  local at, spot = native("ENTITY::GET_ENTITY_COORDS", me, true), M.stand(car)
  return (at.x - spot.x) ^ 2 + (at.y - spot.y) ^ 2 <= REACH ^ 2 and native(ROOM_FOR_BAG, me) == true
end

-- Somebody who takes a bag from its place has it in their hands at once
local function watchOffers(me, now)
  for _, load in pairs(loads) do
    for i = #load.list, 1, -1 do
      local item = load.list[i]
      local t = item.ticket
      local left = item.laid and t ~= nil and t.guid ~= nil and there(load.car) and not bags.in_trunk(t)
      item.left = left and (item.left or 0) + 1 or nil
      if left and t.added then
        -- The trunk option gave a bag for the empty one: it becomes the other mod's
        local new
        for _, bag in ipairs(bags.of(me)) do
          if bags.is_loot(bag) and bags.pieces(bag) == 0 and not bags.shells[tostring(bag)] then new = bag end
        end
        if new then
          local kg = bags.owned(item.bag)
          log("trunk: another mod's bag came out with the trunk option: the new one has the tag " .. (kg and bags.adopt(new, kg) and "too" or "NOT"))
          bags.no_item(new)
          letGo(item)
          table.remove(load.list, i)
          vanish(item.bag)
        elseif item.left >= CLEARED_LOOKS then
          log("trunk: the game no longer counts another mod's bag")
          bags.shells[tostring(item.bag)] = nil
          unplain(item)
          item.ticket, item.left = nil, nil
        end
      elseif left and item.left >= 2 then  -- seen twice, in case the game was only busy
        local mine = there(item.bag) and native("ENTITY::IS_ENTITY_ATTACHED", item.bag) == true and hold.holder(item.bag) == me
        bags.shells[tostring(item.bag)] = nil
        if not mine and there(item.bag) and bags.pieces(item.bag) > 0 then
          -- Its loot went back into it
          log("trunk: a bag's loot left the trunk for the bag itself: " .. describe(item.bag, load.car))
          unplain(item)
          item.ticket, item.left = nil, nil
          block(item, false)
        else
          local kg = not mine and bags.owned(item.bag)
          if kg then swaps[#swaps + 1] = {kg = kg, since = now} end
          letGo(item)
          table.remove(load.list, i)
          log("trunk: a counted bag was taken out with the trunk option" .. (mine and ", the very one that was in sight" or ": the one in sight is gone"))
          if not mine then vanish(item.bag) end
        end
      elseif item.fixed and there(item.bag) and native("ENTITY::IS_ENTITY_ATTACHED", item.bag) == true and hold.holder(item.bag) ~= load.car then
        local mine = hold.holder(item.bag) == me
        if counted(item) and bags.in_trunk(t) then
          log("trunk: somebody picked up a counted bag that should only be looked at: it goes back")
          item.strict = true
          unfix(item)
          native("PED::DETACH_CARRIABLE_ENTITY", item.bag, false, false)
          goto next
        end
        log("trunk: a bag was taken out: it was fixed in its place" .. (mine and ", the player has it" or "") .. (item.blocked and (item.looked and ", though it was blocked" or ", with the trunk option") or ""))
        if t and not t.failed then grab(item.bag, t, me, now) end
        letGo(item)
        table.remove(load.list, i)
      end
      ::next::
    end
  end
end

-- For a bag in a trunk that the mod has no bag for
local news = {}  -- the same, for when it was seen first
local emptied = {}  -- the same, for an empty one
local making = nil  -- key of the trunk's item that one is being made for
local failed = {}  -- key -> how often that went wrong
local MOST_FAILS = 2
local MADE_MS, DRESS_MS = 6000, 2000
local asked = nil  -- {text = what the plugin was asked for, bag = what it answered with}

local function entityOf(text)
  local a, b = text:match("^(%x+):(%x+)$")
  if not a or tonumber(a, 16) == 0 then return nil end
  local handle = vh.buffer(16)
  handle:set_i64(0, math.tointeger(tonumber("0x" .. a)))
  handle:set_i64(8, math.tointeger(tonumber("0x" .. b)))
  return handle:entity(0)
end

vh.on("bagroom:made", function(_, value)
  local what, handle = tostring(value):match("^(.*) (%x+:%x+)$")
  if not what then return end
  if asked and what == asked.text then
    asked.bag = entityOf(handle) or false
    asked = nil
  else
    local late = entityOf(handle)  -- nobody waits for this one any more
    if there(late) then vh.delete_entity(late) end
  end
end)

-- A hidden bag with this outfit, or nil and why not
local function sameBag(outfit, at)
  local bits = vh.buffer(16)
  bits:set_f32(0, at.x) bits:set_f32(4, at.y) bits:set_f32(8, at.z)
  local text = string.format("%X %X %X %X", outfit & 0xFFFFFFFF, bits:u32(0), bits:u32(4), bits:u32(8))
  local since = vh.ticks()
  while asked do  -- one at a time
    if vh.ticks() - since > MADE_MS then return nil, "another bag is still being made" end
    vh.wait(0)
  end
  local mine = {text = text}
  asked, since = mine, vh.ticks()
  vh.emit("bagroom:make", text)
  while mine.bag == nil do
    if vh.ticks() - since > MADE_MS then
      if asked == mine then asked = nil end
      return nil, "the BagRoom plugin doesn't answer"
    end
    vh.wait(0)
  end
  local bag = mine.bag
  if not there(bag) then return nil, "the game made none" end
  native("ENTITY::SET_ENTITY_VISIBLE", bag, false)
  native("ENTITY::SET_ENTITY_COLLISION", bag, false, false, false)
  return bag
end

-- The same for a bag that goes in somebody's hands
function M.make_bag(outfit, at)
  local bag, why = sameBag(outfit, at)
  if not bag then return nil, why end
  native("TASK::_REQUEST_CARRIABLE_CONFIG", LOOT_CONFIG, bag)
  local since = vh.ticks()
  while there(bag) and bags.outfit_of(bag) ~= outfit and vh.ticks() - since < DRESS_MS do vh.wait(50) end
  if not there(bag) then return nil, "it is gone" end
  if bags.outfit_of(bag) ~= outfit then
    vh.delete_entity(bag)
    return nil, "its outfit is wrong"
  end
  native("ENTITY::SET_ENTITY_COLLISION", bag, true, true, false)
  return bag
end

local function makeOne(car, load, ticket)
  local k = ticket.key
  local rear = {x = 0.0, y = load.shape.from}  -- where a thrown one goes too: next to who puts it there
  local slot = freeSlot(load, rear)
  if not slot then return end
  making = k
  local prop
  local function wanted()
    return there(car) and loads[tostring(car)] == load and there(prop) and bags.in_trunk(ticket) and bags.left_in(ticket) > 0 and freeSlot(load, rear) ~= nil
  end
  local function drop(why)
    if there(prop) then
      bags.kept[tostring(prop)] = nil
      vh.delete_entity(prop)
    end
    if why then
      failed[k] = (failed[k] or 0) + 1
      log("trunk: no bag is shown for a stowed one, item " .. tostring(ticket.item) .. ": " .. why)
    end
  end
  local function make()
    local outfit = bags.outfit_for(ticket.item)
    if not outfit then return drop("its item has no outfit") end
    local why
    prop, why = sameBag(outfit, world(car, load.shape.slots[slot]))
    if not prop then return drop(why) end
    bags.kept[tostring(prop)] = true  -- nobody fetches it
    if not wanted() then return drop() end
    lay(prop, car, load.shape.slots[slot], 0.0)
    native("TASK::_REQUEST_CARRIABLE_CONFIG", LOOT_CONFIG, prop)
    local since = vh.ticks()
    while there(prop) and (bags.outfit_of(prop) ~= outfit or native("TASK::_HAS_REQUESTED_CARRIABLE_CONFIG_LOADED", LOOT_CONFIG, prop) ~= true)
      and vh.ticks() - since < DRESS_MS do vh.wait(50) end
    if not wanted() then return drop() end
    native("TASK::TASK_CARRIABLE", prop, LOOT_CONFIG, nil, 0, 0)
    if native(ITEM_ID, prop) ~= bags.LOOT_BAG_ITEM then native(SET_ITEM_ID, prop, bags.LOOT_BAG_ITEM) end
    vh.wait(100)  -- not seen before it looks right
    if not wanted() then return drop() end
    if bags.outfit_of(prop) ~= outfit then return drop("its outfit is " .. bags.outfit_of(prop) .. " and not " .. outfit) end
    local free = freeSlot(load, rear)  -- a thrown one may have got there meanwhile
    bags.look_like_stowed(prop, ticket)
    ticket.bag = prop
    bags.shells[tostring(prop)] = true
    local item = {ticket = ticket, bag = prop, slot = free, place = load.shape.slots[free],
      turn = load.shape.slots[free].turn + (free % 3 - 1) * SMALL_TURN}
    load.list[#load.list + 1] = item
    if not ajar(load) then show(item, false) end  -- it is there before the lid opens, and comes in sight with it
    layBag(item, car)
    block(item, true)
    local real = bags.last_of(native("PLAYER::PLAYER_PED_ID"))
    log(string.format("trunk: the same bag is made for a stowed one, %d pieces in it: %s, %s. The last one carried: %s", ticket.pieces,
      describe(prop, car), bags.passport(prop), bags.passport(real)))
  end
  vh.after(0, function()
    local ok, why = pcall(make)
    if not ok then drop(tostring(why)) end
    making = nil
  end)
end

-- The things in a trunk that a bag in sight stands for: key -> true
local function claimed(car)
  local shown = {}
  local function add(ticket)
    local k = ticket and bags.key_of(ticket)
    if k then shown[k] = true end
  end
  for _, item in ipairs(loadOf(car).list) do add(item.ticket) end
  for _, ticket in pairs(early) do add(ticket) end
  for _, r in ipairs(refills) do add(r.ticket) end  -- its loot is on its way to somebody
  for _, g in ipairs(grabs) do add(g.ticket) end
  return shown
end

-- The game wants a bag gone that the player just carried (keep.lua)
function M.keep(bag, car, now, pieces)
  if not there(bag) or not there(car) then return log("keep: the bag or the car is gone") end
  local holder = native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
  log(string.format("keep: a bag of %s pieces: %s, %s", tostring(pieces), describe(bag, car),
    holder == nil and "loose" or holder == car and "on the car" or "on somebody"))
  local ticket = bags.expect(bag, car, claimed(car), pieces)
  waiting[#waiting + 1] = {bag = bag, car = car, ticket = ticket, since = now}
  M.settle(now)
  if waiting[1] then native("ENTITY::SET_ENTITY_VISIBLE", bag, false) end
end

function M.settle(now)
  for i = #waiting, 1, -1 do
    local w = waiting[i]
    local bag, car, k = w.bag, w.car, tostring(w.bag)
    if not there(bag) or not there(car) then
      table.remove(waiting, i)
      log("keep: the bag is gone after all")
    elseif w.ticket and bags.landed(w.ticket) then
      table.remove(waiting, i)
      log(string.format("keep: its %d pieces are in the trunk %d ms later: the bag itself stays in sight", w.ticket.there, now - w.since))
      w.ticket.since = now
      w.ticket.added = bags.owned(bag) ~= nil or nil  -- what stands for it in the trunk is empty and goes when the bag does
      early[k] = w.ticket
      -- First this, then out of the hands: the other way round the loot leaves the trunk
      log("keep: the bag stood for its item in the trunk: " .. tostring(bags.unlink(bag)))
      for _, ms in ipairs{50, 150, 300, 600, 1200} do
        vh.after(ms, function()
          if there(bag) and there(car) and bags.in_trunk(w.ticket) and bags.unlink(bag) then log("keep: it stood for its item again") end
        end)
      end
      if native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) ~= car then
        native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
      end
      native("ENTITY::SET_ENTITY_VISIBLE", bag, freeSlot(loadOf(car)) ~= nil)
      M.put(bag, car, now, KEEP_MS, function() end, nil, true, {x = 0.0, y = loadOf(car).shape.from})
      for _, ms in ipairs{500, 3000} do
        vh.after(ms, function() log(string.format("keep: %.1f s later the bag is %s", ms / 1000, describe(bag, car))) end)
      end
    elseif now - w.since > STOW_MS then
      table.remove(waiting, i)
      bags.shells[k] = nil
      if bags.owned(bag) then
        log("keep: another mod's bag isn't counted in the trunk: it lies there as it is")
        bags.unlink(bag)
        native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
        native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
        M.put(bag, car, now, KEEP_MS, function() end, nil, true, {x = 0.0, y = loadOf(car).shape.from})
      else
        log("keep: its loot isn't in the trunk, so it was no stow: the bag goes")
        bags.delete(bag)
      end
    end
  end
end

-- closed: its lid is shut
local unlisted = {}  -- tostring(car) -> car: one that has to be measured with its trunk open
local function placesKnown(car)
  local key = tostring(car)
  if shapes[key] then return shapes[key].done ~= nil end
  if unlisted[key] then return false end
  local shape = nameOf(car) and begin(car)
  if shape and fromList(shape) then
    shapes[key] = shape
    return true
  end
  for k, old in pairs(unlisted) do
    if not there(old) then unlisted[k] = nil end
  end
  unlisted[key] = car
  return false
end

-- True while there is one that needs a bag
function M.show_stowed(car, now, closed)
  for _, t in ipairs(pending) do
    if t.car == car then return end  -- not known yet which of the bags is whose
  end
  if waiting[1] then return end
  if closed and making then return true end
  local stowed = bags.stowed(car, closed)
  if closed and (not stowed[1] or not placesKnown(car)) then return end
  local load, shown, wants = loadOf(car), claimed(car), false
  for _, ticket in ipairs(stowed) do
    if ticket.pieces == 0 and not shown[ticket.key] and bags.is_left_over(ticket) then
      emptied[ticket.key] = emptied[ticket.key] or now
      if now - emptied[ticket.key] >= LEFT_OVER_MS then
        emptied[ticket.key] = now
        log("trunk: an empty bag was left in it: it goes")
        bags.remove_left_over(ticket)
      end
    end
    -- An empty one is what is left of a bag that was picked up by looking at it
    if ticket.pieces > 0 and not shown[ticket.key] and not making and (failed[ticket.key] or 0) < MOST_FAILS then
      -- The bag itself may still be on its way (M.keep)
      news[ticket.key] = news[ticket.key] or now
      if now - news[ticket.key] >= NEWS_MS then makeOne(car, load, ticket) end
      wants = true
    end
  end
  return wants
end

-- For the log only: what the game's two lists for a car say, whenever that changes while its trunk is open
-- near the player
local listed, lines = {}, 0
function M.watch_lists(car)
  if lines >= 40 then return end
  local text = "own list: " .. bags.describe(native(CAR_INVENTORY, car)) .. " || other list: " .. bags.describe_owned(car)
  if listed[tostring(car)] == text then return end
  listed[tostring(car)], lines = text, lines + 1
  log("lists: " .. text)
end

-- Keeps the trunks as they should look
local function tidy(now, me)
  local riding = native("PED::IS_PED_IN_ANY_VEHICLE", me, false, false, false) == true
  for key, load in pairs(loads) do
    local car = load.car
    local gone = not there(car)
    local open = not gone and load.list[1] and isOpen(car)
    local near = open and not riding and atTrunk(car, me) and native("ENTITY::GET_ENTITY_SPEED", car) < STILL
    if near then watchFocus(load) end
    for i = #load.list, 1, -1 do
      local item = load.list[i]
      if gone then
        letGo(item)
        if item.ticket then bags.unbook(item.ticket) end
        if item.ticket and item.ticket.guid and not bags.owned(item.bag) and vanish(item.bag) then
          log("trunk: the car is gone, and the loot in its trunk with it")
        elseif item.laid and there(item.bag) then
          native("ENTITY::DETACH_ENTITY", item.bag, true, true)
          native("PHYSICS::ACTIVATE_PHYSICS", item.bag)
          log("trunk: the car is gone: its bag lies on the ground")
        end
      elseif item.laid then
        if checkLaid(item, car, now, me, near, riding) then
          letGo(item)
          table.remove(load.list, i)
        else
          show(item, ajar(load) and not (item.noPlace and counted(item)))
          block(item, item.ticket ~= nil and not item.ticket.failed)
          if item.strict and item.fixed then layBag(item, car) end
          makePlain(item, car)
        end
      end
    end
    if gone then loads[key], shapes[key] = nil, nil end
  end
end

function M.update(now, me)
  M.settle(now)
  if grabs[1] then watchGrabs(me, now) end
  if swaps[1] then watchSwaps(me, now) end
  for i = #moving, 1, -1 do
    if move(moving[i], now) then table.remove(moving, i) end
  end
  if now - lastOffer >= OFFER_LOOK_MS then
    lastOffer = now
    land(now)
    missed(now)
    pourBack(now)
    watchOffers(me, now)
  end
  -- Every frame, so that the bags are there before the lid is up
  for _, load in pairs(loads) do
    if load.list[1] and load.list[1].quiet and there(load.car) and ajar(load) then
      for _, item in ipairs(load.list) do
        if not item.noPlace then show(item, true) end
      end
    end
  end
  if now - lastLook >= LOOK_MS then
    lastLook = now
    if next(loads) ~= nil then tidy(now, me) end
  end
end

-- A bag that was still on its way is let go of
function M.clear()
  for _, job in ipairs(moving) do
    if there(job.item.bag) then
      native("ENTITY::DETACH_ENTITY", job.item.bag, true, true)
      native("PHYSICS::ACTIVATE_PHYSICS", job.item.bag)
    end
  end
  for _, load in pairs(loads) do
    for _, item in ipairs(load.list) do
      if item.laid and there(item.bag) and there(load.car) then layBag(item, load.car) end
      letGo(item)
      if item.ticket then bags.unbook(item.ticket) end
      if item.ticket and item.ticket.guid and not bags.owned(item.bag) then vanish(item.bag) end  -- the loot stays in the trunk, for the game's own option
    end
  end
  moving, loads, early, pending, refills, waiting, grabs, swaps = {}, {}, {}, {}, {}, {}, {}, {}
end

return M
