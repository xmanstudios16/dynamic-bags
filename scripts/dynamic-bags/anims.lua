-- The game's own animations of tossing a duffle bag to somebody and of catching one
local log = require("log")
local hold = require("hold")
local curves = require("curves")
local stows = require("stows")
local picks = require("picks")
local downs = require("downs")

local M = {}

-- Catching with the left hand on top of what they do
for way, from in pairs({front = "front", left = "right", right = "left"}) do
  local name, curve = "receive@partial@stand@hold@lh " .. way, curves["receive@partial@stand@hold@rh " .. from]
  if curve and not curves[name] then
    local rows = {}
    for i, r in ipairs(curve.rows) do rows[i] = {-r[1], r[2], r[3], r[4], -r[5], -r[6], r[7]} end
    curves[name] = {clip = way .. "_0", length = curve.length, from = curve.from, moment = curve.moment, to = curve.to, rows = rows,
      instead = "receive@default@stand@hold@lh " .. way}
  end
end

local DICT = "gameplay@interaction_ped@handover@med_duffle@toss@"
local LEFT = "gameplay@interaction_prop@pickup@med_duffle@default@stand@lh@ground"
-- The game's clips for a bag in the hand leave its strap standing straight up from it, right where the arm is
local HANDLE = {"gameplay@interaction_prop@carry@med_duffle@common", "idle_ground_duffle"}
local STEP = 1 / 15  -- seconds between the rows of a curve
local BLEND = 0.1  -- seconds a clip takes to blend in
local WHOLE_IN, WHOLE_OUT = 0.25, 0.5  -- the same for the whole body, as the game's scripts have it
local JOIN = 0.12  -- seconds the bag takes from where it was to the clip's path
local MOVING = 0.6
local TURN_MS = 220  -- how long a ped takes to turn to where they throw to or catch from
local SIDE = math.rad(85)  -- the "left" and "right" clips throw and catch this far off the front
local HANDS = {rh = 22798, lh = 34606}  -- SKEL_R_Hand and SKEL_L_Hand
local GRIP_DICT = "gameplay@interaction_prop@carry@med_duffle@default@"
local PICK_REACH = 0.5
local GRIP_REACH = 0.16  -- how far the bag body can hang below the live grip
local GRIP_FALLBACK_MS = 90
local OFF, OFF_MS = 0.3, 100  -- metres from the clip's path
local FAR_OFF, FAR_MS = 0.6, 30  -- so far off it is somewhere else altogether
local UNDER = -0.12
local DROP_SKIP, DROP_RATE = 200, 1.6  -- off the back: they stand still for the first 0.2 seconds of the clip
local SMALL, LEAST_MS = math.rad(45), 60
local DOWN_PART = 0.9  -- of the way down: the lift blends in from there
local GLIDE = 1.6
local START_MS = 150

local function native(...) return vh.native(...) end
local function offset(ped, at) return native("ENTITY::GET_OFFSET_FROM_ENTITY_GIVEN_WORLD_COORDS", ped, at) end

-- Where on the ped the bag is
function M.side(ped, bag)
  local o = offset(ped, native("ENTITY::GET_ENTITY_COORDS", bag, true))
  -- A second bag can sit high under the left arm
  if math.abs(o.x) < 0.23 and (o.z > -0.2 or o.y < -0.1 and o.z > -0.3)
    or o.y < -0.29 and o.z > -0.28 then return "back" end
  return o.x < 0 and "left" or "right"
end

-- Has the game load every clip
local ALL_MS = 4000  -- once all of them are there, it is enough to ask again so seldom
local loaded, picksLoaded
local function due(at, now) return not at or now < at or now - at >= ALL_MS end
function M.load()
  local now = vh.ticks()
  if not due(loaded, now) then return end
  local all, seen = true, {}
  local function ask(dict)
    if seen[dict] then return end
    seen[dict] = true
    all = vh.anim.request(dict) and all
  end
  for name, curve in pairs(curves) do
    if curve.instead then vh.anim.request(DICT .. name:match("^%S+")) else ask(DICT .. name:match("^%S+")) end
  end
  for _, down in pairs(downs) do ask(down.dict) end
  ask(HANDLE[1])
  for _, stow in pairs(stows) do ask(stow.dict) end
  loaded = all and now or nil
end

-- The same for the ones of picking a bag up: with empty hands nobody else asks for them
function M.load_picks()
  local now = vh.ticks()
  if not due(picksLoaded, now) then return end
  local all = true
  for _, pick in pairs(picks) do all = vh.anim.request(pick.dict) and all end
  picksLoaded = all and now or nil
end

-- Whether the game itself has them play one of those
function M.picking(ped)
  for _, pick in pairs(picks) do
    for _, clip in ipairs({"base", "rf_base", "lf_base", "rf_enter", "lf_enter", "enter_rf", "enter_lf"}) do
      if vh.anim.playing(ped, pick.dict, clip) then return true end
    end
  end
  for _, clip in ipairs({"base", "enter_rf", "enter_lf"}) do  -- with the left hand: only the game does that
    if vh.anim.playing(ped, LEFT, clip) then return true end
  end
  return false
end

-- How far a point is off the ped's front, in radians: to the right is positive
local function bearing(ped, at)
  local o = offset(ped, at)
  return math.atan(o.x, o.y)
end

local function wrap(angle) return (angle + math.pi) % (2 * math.pi) - math.pi end

-- Turns a ped by a part of what is missing
local function turn(ped, at, off, last, now, ends)
  local missing = wrap(bearing(ped, at) - off)
  local part = now >= ends and 1 or math.min(1, math.max(now - last, 0) / math.max(ends - last, 1))
  native("ENTITY::SET_ENTITY_HEADING", ped, wrap(native("ENTITY::GET_ENTITY_HEADING", ped) - missing * part))
end

function M.moving(ped) return native("ENTITY::GET_ENTITY_SPEED", ped) > MOVING end

-- A ped who turns to face a point and does nothing else
local Facing = {}
Facing.__index = Facing
function M.face(ped, target, now)
  return setmetatable({ped = ped, target = target, last = now, turned = now + TURN_MS, ends = now + 1500}, Facing)
end
function Facing:update(now)
  turn(self.ped, self.target(), 0, self.last, now, self.turned)
  self.last = now
  if now >= self.ends then self.over = true end
end

-- Starts a clip on top of what the ped is doing
local function play(entity, dict, clip, phase, loop, whole, rate)
  local b = vh.buffer(256)  -- as vh.anim.play fills it: the native reads it from 8 on
  b:set_u32(8, vh.joaat(dict))
  b:set_u32(12, vh.joaat(clip))
  b:set_f32(16, phase)  -- where in the clip to start, 0 to 1
  b:set_f32(20, rate or 1.0)
  b:set_f32(24, 1.0)
  b:set_f32(32, whole and WHOLE_IN or BLEND)
  b:set_f32(36, whole and WHOLE_OUT or BLEND)
  b:set_i32(40, -1)
  b:set_i32(56, loop and 1 or 0)
  b:set_i32(64, whole and 0 or 1)
  b:set_i32(72, whole and 0 or 0x8000)
  b:set_f32(80, -1.0)
  native("TASK::PLAY_ENTITY_SCRIPTED_ANIM", entity, b)
end

-- One that goes on until it is stopped
function M.loop(entity, dict, clip) play(entity, dict, clip, 0.0, true) end

local Act = {}
Act.__index = Act

-- What to play for a ped
function M.prepare(kind, ped, hold, target)
  local way, off = "front", 0
  local receive = kind == "receive"
  local playerCatch = receive and ped == native("PLAYER::PLAYER_PED_ID")
  local moving = M.moving(ped)
  local side = hold:match("(%a%a)$")
  local grip = side == "lh" and "lh" or "rh"
  if moving and not playerCatch then
    local side = bearing(ped, target())
    if math.abs(side) > math.pi / 4 then way, off = side < 0 and "left" or "right", side < 0 and -SIDE or SIDE end
  end
  -- "partial" is for the arms and the chest alone, as they are played here
  local name = string.format("%s@partial@stand@%s %s", kind, hold, way)
  if not curves[name] or curves[name].missing then name = string.format("%s@default@stand@%s %s", kind, hold, way) end
  local curve = curves[name]
  if not curve then return nil, "no clip " .. name end
  local dict = DICT .. name:match("^%S+")
  local ready = vh.anim.request(dict)
  if not ready and curve.instead then
    name = curve.instead
    curve, dict = curves[name], DICT .. name:match("^%S+")
    ready = vh.anim.request(dict)
  end
  if not ready then return nil, "not loaded: " .. name end
  return setmetatable({ped = ped, dict = dict, curve = curve, name = name, target = target, off = off,
    grip = grip, both = side == nil, shoulder = hold:match("^back@") ~= nil,
    handle = not receive and hold:match("^hold@") ~= nil,
    receive = receive, rate = 1.0, skip = 0, keep = receive and not playerCatch and not moving,
    lead = math.floor((curve.moment - curve.from) * 1000)}, Act)  -- ms from the start to the throw or the catch
end

-- Somebody picks up a bag that lies in front of them
local MID = -0.6
-- From standing down to the bag
local ENTER = {["back ground"] = {"rf_enter", 800}, ["hand ground"] = {"enter_rf", 700}}
local function pickupCurve(ped, bag, where)
  local name = where .. (offset(ped, native("ENTITY::GET_ENTITY_COORDS", bag, true)).z > MID and " mid" or " ground")
  return name, picks[name]
end

local function pickupGrip(curve)
  local row = curve.rows[math.floor((curve.moment-curve.from)/STEP+0.5)+1]
  return math.sqrt(row[1]^2+row[2]^2), math.atan(row[1], row[2])
end

function M.pick_reach(ped, bag, where)
  local _, curve = pickupCurve(ped, bag, where)
  return pickupGrip(curve)
end

function M.pick(ped, bag, where, target, rate)
  local name, curve = pickupCurve(ped, bag, where)
  if not vh.anim.request(curve.dict) then return nil, "not loaded: " .. name end
  local _, beside = pickupGrip(curve)
  return setmetatable({ped = ped, dict = curve.dict, curve = curve, name = "pick up " .. name, target = target, off = beside,
    enter = ENTER[name], whole = ENTER[name] ~= nil, pickup = true, rate = rate or 1.0,
    hand = where == "hand" and HANDS.rh or nil, lead = math.floor((curve.moment - curve.from) * 1000)}, Act)
end

-- They let the bag they have drop next to them
function M.down(ped, side, blocked, bag)
  local function lands(name)
    local p = downs[name].lands
    return native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", ped, {x = p[1] * 1.5, y = p[2], z = -0.4})
  end
  local name = side
  if side == "back" and blocked(lands("back")) and not blocked(lands("back right")) then name = "back right" end
  -- Under the arm it is as high as their belly
  if side ~= "back" and bag and offset(ped, native("ENTITY::GET_ENTITY_COORDS", bag, true)).z > UNDER then name = side .. " under" end
  local curve = downs[name]
  if not vh.anim.request(curve.dict) then return nil, "not loaded: drop " .. name end
  return setmetatable({ped = ped, dict = curve.dict, curve = curve, name = "drop " .. name, off = 0, handle = side ~= "back",
    skip = side == "back" and DROP_SKIP or 0, rate = side == "back" and DROP_RATE or 1.0,
    target = function() return native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", ped, {x = 0.0, y = 5.0, z = 0.0}) end,
    lead = math.floor(curve.moment * 1000)}, Act)
end

-- How fast the bag is at the end of its rows, in the world
function Act:speed()
  local rows = self.curve.rows
  local a, b, here = rows[#rows - 1], rows[#rows], native("ENTITY::GET_ENTITY_COORDS", self.ped, true)
  local to = native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", self.ped, {x = (b[1] - a[1]) / STEP, y = (b[2] - a[2]) / STEP, z = (b[3] - a[3]) / STEP})
  local r = self.rate or 1.0
  return {x = (to.x - here.x) * r, y = (to.y - here.y) * r, z = (to.z - here.z) * r}
end

function Act:start(now)
  self.began, self.tries, self.last = now, 1, now
  self.turned = now + math.max(math.min(TURN_MS, self.lead), 1)
  if self.enter then
    local missing = math.abs(wrap(bearing(self.ped, self.target()) - self.off))
    self.turned = now + math.floor(math.max(LEAST_MS, TURN_MS * math.min(1, missing / SMALL)))
    self.began, self.bends = self.turned + math.floor(self.enter[2] * DOWN_PART / (self.rate or 1.0)), true
    log("animation: " .. self.name .. ", bending down for it")
    return
  end
  play(self.ped, self.dict, self.curve.clip, self:phase(now), false, self.whole, self.rate)
  log("animation: " .. self.name)
end

-- How far into its rows it is, in ms
function Act:age(now)
  local age = self.began and now - self.began or 0
  if self.gliding then return math.floor(self.shown_at + (now - self.gliding) * (self.rate or 1.0) * GLIDE) end
  if self.pickup then
    if self.at ~= now and self.shown and vh.anim.playing(self.ped, self.dict, self.curve.clip) then
      self.at = now
      local phase = native("ENTITY::GET_ENTITY_ANIM_CURRENT_TIME", self.ped, vh.joaat(self.dict), vh.joaat(self.curve.clip))
      if type(phase) == "number" and phase >= 0 and phase <= 1 then
        self.shown_at = math.max(self.shown_at or 0, math.floor((phase*self.curve.length-self.curve.from)*1000+0.5))
      end
    end
    return self.shown_at or 0
  end
  if not self.rate or not self.began then return age end
  if self.at == now then return self.shown_at end
  local guess = age * self.rate + self.skip
  -- Where the game really has the clip: it may not take the speed as it is asked for
  if self.shown and vh.anim.playing(self.ped, self.dict, self.curve.clip) then
    local part = native("ENTITY::GET_ENTITY_ANIM_CURRENT_TIME", self.ped, vh.joaat(self.dict), vh.joaat(self.curve.clip))
    if type(part) == "number" and part > 0 then guess = math.max((part * self.curve.length - self.curve.from) * 1000, self.shown_at or 0) end
  end
  self.at, self.shown_at = now, math.floor(guess + 0.5)  -- whole ms, as everywhere else
  return self.shown_at
end
function Act:phase(now) return math.min((self.curve.from + self:age(now) / 1000) / self.curve.length, 1) end
function Act:past_moment(now) return self:age(now) >= self.lead end
-- A place next to the ped as the clip has it, in the world, once the ped has turned as far as they will
function Act:place(p)
  local a = self.began and vh.ticks() >= self.turned and 0 or wrap(bearing(self.ped, self.target()) - self.off)
  return native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", self.ped,
    {x = p.x * math.cos(a) + p.y * math.sin(a), y = p.y * math.cos(a) - p.x * math.sin(a), z = p.z})
end
-- `longest`: how long after the throw or the catch it counts as done, else it is when the clip has the bag in
-- its place
function Act:done(now, longest)
  local all = (self.curve.to - self.curve.from) * 1000
  return self:age(now) >= (longest and math.min(all, self.lead + longest) or all)
end
-- Whether the game has stopped playing it before its end
function Act:broken() return self.shown == true and not self.over and not self.gliding and not vh.anim.playing(self.ped, self.dict, self.curve.clip) end

-- The clip is over for them
function Act:glide(now)
  self:age(now)
  self.shown_at = self.shown_at or 0
  self.gliding = now
end

function Act:resume_pickup(now)
  if self.resumed or not self.shown_at or native("PED::IS_PED_RAGDOLL", self.ped)
    or native("ENTITY::IS_ENTITY_DEAD", self.ped) then return false end
  self.resumed, self.shown, self.tries = true, false, 1
  self.baseAsked = now
  play(self.ped, self.dict, self.curve.clip, self:phase(now), false, self.whole, self.rate)
  return true
end

-- Each frame
function Act:update(now)
  if self.over then return end
  if self.last < self.turned then
    turn(self.ped, self.target(), self.off, self.last, now, self.turned)
    self.last = now
    if self.bends then return end
  end
  -- Only the arms catch, so what else somebody of the crew does could turn them away from the bag meanwhile
  if self.keep and not self.ends and now >= self.turned and not M.moving(self.ped) then turn(self.ped, self.target(), self.off, self.last, now, now) end
  if self.bends and not self.ends then  -- on the way down
    if self.bends == true then
      self.bends = now
      native("TASK::CLEAR_PED_TASKS", self.ped, true, false)
      play(self.ped, self.dict, self.enter[1], 0.0, false, true, self.rate)
    elseif now >= self.began then
      self.bends, self.baseAsked = nil, now
      play(self.ped, self.dict, self.curve.clip, self.curve.from / self.curve.length, false, true, self.rate)
    elseif not self.down and vh.anim.playing(self.ped, self.dict, self.enter[1]) then
      self.down = true
      log(string.format("they bend down after %d ms", now - self.bends))
    end
    return
  end
  if self.ends and now >= self.ends then
    self.over = true
    vh.anim.stop(self.ped, self.dict, self.bends and self.enter[1] or self.curve.clip, self.whole and WHOLE_OUT or 0.25)
  elseif not self.shown then
    if vh.anim.playing(self.ped, self.dict, self.curve.clip) then
      self.shown = true
      log(string.format("it shows after %d ms, at %.2f of the clip", self:age(now),
        native("ENTITY::GET_ENTITY_ANIM_CURRENT_TIME", self.ped, vh.joaat(self.dict), vh.joaat(self.curve.clip))))
    elseif now - (self.baseAsked or self.began) > START_MS * self.tries then
      if self.tries == 2 then
        self.shown, self.failed = true, true
        log("the animation did not start")
      else
        self.tries = 2
        local other = self.curve.instead and curves[self.curve.instead]
        if other then
          log("the game has no " .. self.name .. ": " .. self.curve.instead)
          self.curve.missing = true
          self.curve, self.name, self.dict = other, self.curve.instead, DICT .. self.curve.instead:match("^%S+")
        end
        if self.pickup then
          play(self.ped, self.dict, self.curve.clip, self:phase(now), false, self.whole, self.rate)
        elseif self.whole then
          native("TASK::CLEAR_PED_TASKS", self.ped, true, false)
          play(self.ped, self.dict, self.curve.clip, self:age(now) / 1000 / self.curve.length, false, true)
        elseif self.grip then
          play(self.ped, self.dict, self.curve.clip, self:phase(now), false, false, self.rate)
        else vh.anim.play(self.ped, self.dict, self.curve.clip, {blend_in = BLEND, blend_out = BLEND}) end
      end
    end
  end
end

-- Where a bag is `ms` into its rows
local function along(rows, last, ms)
  local t = math.max(0, math.min(ms / 1000, last))
  local i = math.min(math.floor(t / STEP), #rows - 2)
  local step = math.min(STEP, last - i * STEP)  -- the last step can be shorter
  local k = step > 0 and math.min((t - i * STEP) / step, 1) or 1
  local a, b, r = rows[i + 1], rows[i + 2], {}
  for n = 1, 7 do r[n] = a[n] + (b[n] - a[n]) * k end
  return {x = r[1], y = r[2], z = r[3]}, {x = r[4], y = r[5], z = r[6], w = r[7]}
end

function Act:path(ms) return along(self.curve.rows, self.curve.to - self.curve.from, ms) end

-- As the game takes rotations: radians about x, y and z, in its order 2
local function euler(q)
  local n = math.sqrt(q.x ^ 2 + q.y ^ 2 + q.z ^ 2 + q.w ^ 2)
  local x, y, z, w = q.x / n, q.y / n, q.z / n, q.w / n
  return {x = math.asin(math.max(-1, math.min(1, 2 * (y * z + x * w)))),
    y = math.atan(-2 * (x * z - y * w), 1 - 2 * (x * x + y * y)),
    z = math.atan(-2 * (x * y - z * w), 1 - 2 * (x * x + z * z))}
end

-- The bag is no longer in this ped's hands
function Act:let_go(bag) native("ENTITY::DETACH_ENTITY", bag, true, true) end
function Act:bag_clip()
  if self.handle and vh.anim.request(HANDLE[1]) then return HANDLE[1], HANDLE[2] end
  return self.dict, self.curve.clip .. "_duffle"
end
function Act:still(bag)
  local dict, clip = self:bag_clip()
  vh.anim.stop(bag, dict, clip, BLEND)
  if self.gripLoop then
    vh.anim.stop(bag, self.gripLoop, "grip_duffle", BLEND)
    self.gripLoop = nil
  end
end

-- Whether the bag plays its own clip, the one that shows its straps
function Act:straps(bag)
  local dict, clip = self:bag_clip()
  return vh.anim.playing(bag, dict, clip)
end

-- How the bag is turned when it is thrown or caught, next to the ped
function Act:turned_at(ms)
  local _, turn = self:path(ms)
  return euler(turn)
end

-- How a bag is turned next to a ped, as a quaternion: the other way round than euler
local function lies(bag, ped)
  local r = native("ENTITY::GET_ENTITY_ROTATION", bag, 2)
  local x, y, z = r.x / 2, r.y / 2, wrap(r.z - native("ENTITY::GET_ENTITY_HEADING", ped)) / 2
  local sx, cx, sy, cy, sz, cz = math.sin(x), math.cos(x), math.sin(y), math.cos(y), math.sin(z), math.cos(z)
  return {x = sx * cy * cz - cx * sy * sz, y = cx * sy * cz + sx * cy * sz, z = cx * cy * sz + sx * sy * cz, w = cx * cy * cz - sx * sy * sz}
end

-- Holds a bag in the air at a place in the world, by attaching it to a ped
function M.hang(bag, ped, at, spin)
  hold.put(bag, ped, -1, offset(ped, at),
    {x = spin.x, y = spin.y, z = wrap(spin.z - native("ENTITY::GET_ENTITY_HEADING", ped))})
end

-- From one rotation to another, the short way round
function M.between(a, b, k)
  return {x = a.x + wrap(b.x - a.x) * k, y = a.y + wrap(b.y - a.y) * k, z = a.z + wrap(b.z - a.z) * k}
end

-- The bag has a clip of its own that goes with the ped's
function Act:bring(bag, now)
  local dict, clip = self:bag_clip()
  if clip == HANDLE[2] then play(bag, dict, clip, 0.0, true) else play(bag, dict, clip, self:phase(now), false, false, self.rate) end
end

-- Each frame, for a bag that the game itself still has on the ped
function Act:follow(bag, now)
  if not self.brought then
    self.brought = now
    self:bring(bag, now)
  end
  local off = self:off_path(bag, now)
  self.most = math.max(self.most or 0, off)
  if off <= OFF then self.strays = nil return true end
  self.strays = self.strays or now
  return now - self.strays < (off > FAR_OFF and FAR_MS or OFF_MS)
end
function Act:off_path(bag, now)
  local a, b = native("ENTITY::GET_ENTITY_COORDS", bag, true), self:place((self:path(self:age(now))))
  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2)
end

-- Puts the bag where the clip has it now
local function wrist(ped, side)
  return native("PED::GET_PED_BONE_COORDS", ped, HANDS[side], {x=0.0, y=0.0, z=0.0})
end

-- The recorded track drives the rotation and shoulder finish
function Act:gripped(at, age)
  local hand = wrist(self.ped, self.grip)
  if not hand then return at end
  if self.both then
    local other = wrist(self.ped, "lh")
    if other then hand = {x=(hand.x+other.x)/2, y=(hand.y+other.y)/2, z=(hand.z+other.z)/2} end
  end
  local atHand = offset(self.ped, hand)
  local dx, dy, dz = at.x-atHand.x, at.y-atHand.y, at.z-atHand.z
  local limit = self.both and 0.24 or GRIP_REACH
  local flat = math.max(math.sqrt(dx*dx+dy*dy), limit)
  local p = {x=atHand.x+dx*limit/flat, y=atHand.y+dy*limit/flat,
    z=atHand.z+math.max(-0.24, math.min(self.both and 0.06 or -0.08, dz))}
  if self.receive and self.shoulder then
    local endAt = (self.curve.to-self.curve.from)*1000
    -- As the strap reaches the shoulder, the game's matching track seats it
    local k = math.max(0, math.min(1, (age-endAt+395)/320))
    return {x=p.x+(at.x-p.x)*k, y=p.y+(at.y-p.y)*k, z=p.z+(at.z-p.z)*k}
  end
  return p
end

function Act:contact(atAge)
  local at = self:path(atAge)
  at = self:gripped(at, atAge)
  return native("ENTITY::GET_OFFSET_FROM_ENTITY_IN_WORLD_COORDS", self.ped, at)
end

function Act:checkStrap(bag, now, since)
  if not self.receive or self.gripLoop or now-since < GRIP_FALLBACK_MS or self:straps(bag) then return end
  local dict = GRIP_DICT .. self.grip
  if vh.anim.request(dict) then
    M.loop(bag, dict, "grip_duffle")
    self.gripLoop = dict
  end
end

function Act:carry(bag, now, from)
  if self.joined ~= from then
    self.joined, self.start_at = from, offset(self.ped, native("ENTITY::GET_ENTITY_COORDS", bag, true))
    if self.pickup then
      local age = self:age(now)
      self.grip_age, self.grip_at = age, self:path(age)
      local half = wrap(native("ENTITY::GET_ENTITY_HEADING", bag) - native("ENTITY::GET_ENTITY_HEADING", self.ped)) / 2
      if math.abs(half) > math.pi / 4 then half = half - (half > 0 and 1 or -1) * math.pi / 2 end
      self.start_turn = {x = 0.0, y = 0.0, z = math.sin(half), w = math.cos(half)}
    elseif not self.receive then
      self.start_turn, self.join_ms = lies(bag, self.ped), JOIN * 1000
      if self.shoulder then  -- off the back it has a longer way
        self.grip_at = self:path(self:age(now))
        self.join_ms = math.max(self.join_ms, (self.lead - self:age(now)) * 0.85)
      end
    end
    self:bring(bag, now)
  end
  self:checkStrap(bag, now, from)
  local age = self:age(now)
  local at, turn = self:path(age)
  local k = self.receive and 1 or math.min(1, (now - from) / (self.join_ms or JOIN * 1000))
  local s, lay = self.start_at, self.start_turn
  if self.pickup then
    -- Preserve the lift in the recorded track
    local grip = self.grip_at
    k = math.min(1, (age-self.grip_age)/240)
    k = k*k*(3-2*k)
    at = {x=at.x+(s.x-grip.x)*(1-k), y=at.y+(s.y-grip.y)*(1-k), z=at.z+(s.z-grip.z)*(1-k)}
  elseif self.shoulder and self.grip_at then
    local g = self.grip_at
    k = k*k*(3-2*k)
    at = {x=at.x+(s.x-g.x)*(1-k), y=at.y+(s.y-g.y)*(1-k), z=at.z+(s.z-g.z)*(1-k)}
  else
    at = {x = s.x + (at.x - s.x) * k, y = s.y + (at.y - s.y) * k, z = s.z + (at.z - s.z) * k}
  end
  if lay then
    if turn.x * lay.x + turn.y * lay.y + turn.z * lay.z + turn.w * lay.w < 0 then lay = {x = 0.0, y = 0.0, z = -lay.z, w = -lay.w} end
    for n in pairs(turn) do turn[n] = lay[n] + (turn[n] - lay[n]) * k end
  end
  if self.grip then
    local p = self:gripped(at, age)
    at = {x=at.x+(p.x-at.x)*k, y=at.y+(p.y-at.y)*k, z=at.z+(p.z-at.z)*k}
  elseif self.hand then  -- pickup uses its own timed contact and recorded lift
    local hand = offset(self.ped, native("PED::GET_PED_BONE_COORDS", self.ped, self.hand, {x = 0.0, y = 0.0, z = 0.0}))
    local dx, dy, dz = at.x - hand.x, at.y - hand.y, at.z - hand.z
    local gap = math.sqrt(dx * dx + dy * dy + dz * dz)
    self.gap = math.max(self.gap or 0, gap)
    if gap > PICK_REACH then at = {x = hand.x + dx / gap * PICK_REACH, y = hand.y + dy / gap * PICK_REACH, z = hand.z + dz / gap * PICK_REACH} end
  end
  hold.put(bag, self.ped, -1, at, euler(turn))
end

-- Somebody at a car puts their bag in it, with the clips the game has for the player
local Stow = {}
Stow.__index = Stow
local FROM_CLIP = 0.65

-- side: where they have the bag, as M.side gives it
function M.stow(ped, side, bed, target)
  local name = (bed and "bed " or "car ") .. side
  local clip = stows[name]
  if not vh.anim.request(clip.dict) then return nil end
  return setmetatable({ped = ped, clip = clip, name = name, handle = side ~= "back", target = target, ms = math.floor(clip.moment * 1000)}, Stow)
end

function Stow:start(now, bag)
  self.began, self.last, self.part, self.start_at = now, now, 0, offset(self.ped, native("ENTITY::GET_ENTITY_COORDS", bag, true))
  log("animation: stow " .. self.name)
end

-- How a bag lies in the car when it ends as in the clip: 0 or pi, whichever is nearer
function Stow:flip(car)
  local q = self.clip.rows[#self.clip.rows]
  local yaw = euler({x = q[4], y = q[5], z = q[6], w = q[7]}).z + native("ENTITY::GET_ENTITY_HEADING", self.ped) - native("ENTITY::GET_ENTITY_HEADING", car)
  return math.abs(wrap(yaw)) > math.pi / 2 and math.pi or 0.0
end

-- Puts the bag where the clip has it
function Stow:carry(bag, now, at, heading)
  local rows, age = self.clip.rows, now - self.began
  local p, q = along(rows, self.clip.moment, age)
  local k = math.max(0, math.min(1, (age / self.ms - FROM_CLIP) / (1 - FROM_CLIP)))
  k = k * k * (3 - 2 * k)
  local final, to = rows[#rows], offset(self.ped, at)
  p = {x = p.x + (to.x - final[1]) * k, y = p.y + (to.y - final[2]) * k, z = p.z + (to.z - final[3]) * k}
  local half = wrap(heading - native("ENTITY::GET_ENTITY_HEADING", self.ped)) / 2
  local lies = {x = 0.0, y = 0.0, z = math.sin(half), w = math.cos(half)}
  if q.z * lies.z + q.w * lies.w < 0 then lies.z, lies.w = -lies.z, -lies.w end
  for n in pairs(lies) do q[n] = q[n] + (lies[n] - q[n]) * k end
  local j, s = math.min(1, age / (JOIN * 1000)), self.start_at
  p = {x = s.x + (p.x - s.x) * j, y = s.y + (p.y - s.y) * j, z = s.z + (p.z - s.z) * j}
  hold.put(bag, self.ped, -1, p, euler(q))
  if self.bagPart ~= self.part and self.part > 0 then  -- the bag's own clip moves its straps
    if not self.handle then play(bag, self.clip.dict, self.clip.parts[self.part][2], 0.0)
    elseif not self.bagPart and vh.anim.request(HANDLE[1]) then play(bag, HANDLE[1], HANDLE[2], 0.0, true) end
    self.bagPart = self.part
  end
end

-- Each frame
function Stow:update(now)
  if self.over or not self.began then return end
  if self.last < self.began + TURN_MS then
    turn(self.ped, self.target(), 0, self.last, now, self.began + TURN_MS)
    self.last = now
  end
  local parts, age = self.clip.parts, now - self.began
  if self.ends and now >= self.ends then
    self.over = true
    vh.anim.stop(self.ped, self.clip.dict, parts[self.part][1], 0.25)
    return
  end
  local following = parts[self.part + 1]
  if following and age >= following[4] * 1000 then
    self.part = self.part + 1
    play(self.ped, self.clip.dict, following[1], 0.0)
  elseif not self.shown and vh.anim.playing(self.ped, self.clip.dict, parts[self.part][1]) then
    self.shown = true
    log(string.format("it shows after %d ms", age))
  end
end

return M
