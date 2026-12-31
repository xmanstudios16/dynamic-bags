-- For other mods: the player picks up a bag that lies before them
local log = require("log")
local hold = require("hold")
local bags = require("bags")
local anims = require("anims")
local guns = require("guns")
local throw = require("throw")
local mission = require("mission_state")
local straps = require("straps")

local M = {}

local CONFIG = 4085319804  -- how a loot bag is carried, as in throw.lua
local SET_ITEM_ID = 0x95D7E0D259589299  -- (object, item)
local FAR = 3.0  -- metres
local BUTTON, PRESS_MS, PAUSE_MS, HEARD_MS = vh.joaat("ACTION_INTERACT"), 500, 100, 1700  -- what things are picked up with
                                           -- and let go of by turns: a button that was down before the game
                                           -- showed its prompt doesn't count
local TASK, PICK_UP = 0x1379A0B8ED06694C, 2
local STATUS, IS_TASK, NONE = 0x79CD772A880E4147, 0x91, 7  -- (ped, task, bool) -> how far it is, NONE when they don't have it
local BEGIN_MS, TASK_MS = 500, 5000  -- they have the task by then, and the bag
local IDLE_MS = 1500
local unheard, refused = 0, 0
local STILL, STILL_MS, FALL_MS = 0.3, 200, 2000  -- the bag lies when it is slower than this for so long
local SLACK, WALK_MS = 0.18, 2500  -- allowed distance from the clip's reach and time to walk there
local QUICK = 1.25  -- how fast the clips go when another mod waits for it
local TOO_FAR = 1.4  -- metres from the bag over the ground: from here it would fly to them
local MOVE = {vh.joaat("INPUT_MOVE_LR"), vh.joaat("INPUT_MOVE_UD")}  -- off for as long as another mod has them pick it up
local LOAD_MS = 1000  -- how long the game may take to load the clips
local CHECK_MS = 120  -- after this the bag's own clip has to show
local HANDS_MS = 700  -- for the game to take the bag

local job, act  -- the bag that is being picked up; the animation

local function native(...) return vh.native(...) end
local function player() return native("PLAYER::PLAYER_PED_ID") end
local function coords(e) return native("ENTITY::GET_ENTITY_COORDS", e, true) end
local function holder(bag)
  return native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
end
local function carries(ped, bag)
  for _, other in ipairs(bags.of(ped)) do
    if other == bag then return true end
  end
  return false
end

local function level(a, b)
  local p, q = coords(a), coords(b)
  return math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2)
end

-- Their own stick is off meanwhile, so it is the game that walks them there
local MOVES = 0.25  -- metres a second
local function moves(ped) return not job.pressed and native("ENTITY::GET_ENTITY_SPEED", ped) > MOVES end

function M.busy() return job ~= nil end
function M.bag() return job and job.bag end

-- quiet: it is a bag that another mod said is empty (empty.lua)
function M.start(bag, now, pressed, quiet, early)
  if job or mission.on or throw.busy() or not bags.there(bag) or not quiet and not bags.is_cargo(bag) then return false end
  local me = player()
  if native("PED::IS_PED_IN_ANY_VEHICLE", me, false, false, false) or not throw.has_room(me) then return false end
  if holder(bag) and native("ENTITY::IS_ENTITY_A_PED", holder(bag)) == true then return false end
  if bags.apart(coords(me), coords(bag)) > FAR then return false end
  anims.load_picks()
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, me)
  native("TASK::_REQUEST_CARRIABLE_CONFIG", CONFIG, bag)
  if holder(bag) then  -- it hangs on a car: it must not fall while they reach for it
    native("ENTITY::DETACH_ENTITY", bag, false, false)
    native("ENTITY::FREEZE_ENTITY_POSITION", bag, true)
  end
  guns.away(me, now)
  job = {bag = bag, me = me, phase = holder(bag) and "loading" or "falling", since = now, began = now, way = "the clip", pressed = pressed, quiet = quiet, early = early}
  return true
end

function M.nearest(tag, now)
  local bag = bags.lying(coords(player()), FAR, type(tag) == "string" and tag or nil)
  if not bag then log("pick up: no bag is near") return false end
  local ok = M.start(bag, now)
  if not ok then log("pick up: not now") end
  return ok
end

local function showPickup(bag)
  native("ENTITY::SET_ENTITY_VISIBLE", bag, true)
  native("ENTITY::RESET_ENTITY_ALPHA", bag)
end

local function finish(text, now)
  local games = job.phase == "task" or job.phase == "press"
  if games then refused = 0 end
  if games and bags.owned(job.bag) then straps.wear({[tostring(job.bag)] = job.bag}, job.me, now) end
  guns.back(job.me, now + 500)
  if bags.there(job.bag) then
    native("ENTITY::FREEZE_ENTITY_POSITION", job.bag, false)
    if job.quiet and job.early then showPickup(job.bag) end
  end
  if act then act.ends = act.ends or now + 100 end
  log("pick up: " .. text)
  job = nil
end

-- To where the clip begins, on this side of the bag
local function walk(now)
  local at, mine = coords(job.bag), coords(job.me)
  local dx, dy = mine.x - at.x, mine.y - at.y
  local far = math.sqrt(dx * dx + dy * dy)
  local where = bags.of(job.me)[1] and "hand" or "back"
  local reach = anims.pick_reach(job.me, job.bag, where)
  job.since = now
  straps.lies(job.bag)
  if math.abs(far-reach) <= SLACK then
    job.phase = "loading"
    return
  end
  if far < 0.05 then
    local heading = native("ENTITY::GET_ENTITY_HEADING", job.me)
    dx, dy, far = math.sin(heading), -math.cos(heading), 1
  end
  job.phase, job.spot = "walking", {x = at.x + dx / far * reach, y = at.y + dy / far * reach, z = mine.z}
end

-- The stick is held towards the place
local function steer()
  local at, camera = coords(job.me), native("CAM::GET_GAMEPLAY_CAM_ROT", 2)
  if not camera then return end
  local dx, dy = job.spot.x - at.x, job.spot.y - at.y
  local left = math.max(math.sqrt(dx * dx + dy * dy), 0.01)
  local c, s, push = math.cos(camera.z), math.sin(camera.z), left > 0.5 and 0.85 or 0.6
  native("PAD::SET_CONTROL_VALUE_NEXT_FRAME", 0, MOVE[1], (dx * c + dy * s) / left * push)
  native("PAD::SET_CONTROL_VALUE_NEXT_FRAME", 0, MOVE[2], -(dy * c - dx * s) / left * push)
end

local function toGame()
  native("ENTITY::FREEZE_ENTITY_POSITION", job.bag, false)
  native("TASK::TASK_CARRIABLE", job.bag, CONFIG, job.me, 0, 0)
  if job.quiet and not bags.is_cargo(job.bag) then native(SET_ITEM_ID, job.bag, bags.LOOT_BAG_ITEM) end
end
local function games() return native("ENTITY::IS_ENTITY_ATTACHED", job.bag) == true and native("ENTITY::GET_ENTITY_ATTACHED_TO", job.bag) == job.me end

-- For this frame of the clip, with the bag the game's
local LINK_MS = 200  -- so long the game may take to have it on them
local function linked(now)
  if not games() then
    if now - job.linked < LINK_MS and not job.had then return true end
    log("pick up: the game " .. (job.had and "let go of it" or "didn't take it at once") .. ": this mod moves it")
  elseif act:follow(job.bag, now) then
    job.had = true
    return true
  else
    log(string.format("pick up: the bag doesn't go along, %.2f m off at %.0f ms: this mod moves it", act.most, act:age(now)))
    native("PED::DETACH_CARRIABLE_ENTITY", job.bag, false, false)
  end
  job.linked, job.taken = nil, now
  return false
end

local function toHands(now)
  if job.linked and games() then  -- the game has it already
    log(string.format("pick up: the game had the bag all the way, at most %.2f m off", act and act.most or 0))
    straps.caught(job.bag, job.me, act, now)
    job.phase, job.since, job.way = "hands", now, "the clip, on the game's own hold"
    return
  end
  if job.taken then
    act:let_go(job.bag)
    straps.caught(job.bag, job.me, act, now)
  end
  toGame()
  job.phase, job.since = "hands", now
end

function M.update(now)
  if act then
    if bags.there(act.ped) then act:update(now) else act.over = true end
    if act.over then act = nil end
  end
  if not job then return end
  local bag, me = job.bag, job.me
  if not bags.there(bag) or not bags.there(me) then return finish("the bag is gone", now) end
  if job.quiet and job.early then showPickup(bag) end
  if not job.pressed and job.phase ~= "walking" then
    for _, control in ipairs(MOVE) do native("PAD::DISABLE_CONTROL_ACTION", 0, control, true) end
  end
  if job.phase ~= "clip" and holder(bag) == me and carries(me, bag) then
    return finish(string.format("in hand after %d ms, by %s", now - job.began, job.way), now)
  end
  if job.phase == "falling" then
    if native("ENTITY::GET_ENTITY_SPEED", bag) > STILL then job.still = nil else job.still = job.still or now end
    if job.pressed or job.still and (job.quiet or now - job.still >= STILL_MS) or now - job.since >= FALL_MS then
      if job.quiet then walk(now)
      elseif not job.pressed and unheard < 2 then
        job.phase, job.since, job.way = "press", now, "the game's own button"
      elseif refused >= 2 then walk(now)
      else
        job.phase, job.since, job.way = "task", now, "the game's own task"
        native("TASK::CLEAR_PED_TASKS", me, true, false)
        native(TASK, me, bag, PICK_UP, 1.0)
      end
    end
  elseif job.phase == "press" then
    if M.game_does(me) or holder(bag) == me or now - job.since >= 200 and moves(me) then
      log(string.format("pick up: the game's own button works after %d ms", now - job.since))
      unheard, job.heard, job.phase, job.since = 0, true, "task", now
    elseif now - job.since >= HEARD_MS then
      log(string.format("pick up: the game's own button does nothing, %.2f m from the bag", level(me, bag)))
      unheard, job.pressed, job.phase = unheard + 1, true, "falling"
    elseif (now - job.since) % (PRESS_MS + PAUSE_MS) < PRESS_MS then native("PAD::SET_CONTROL_VALUE_NEXT_FRAME", 0, BUTTON, 1.0) end
  elseif job.phase == "task" then
    local age, has = now - job.since, holder(bag) == me
    if has or M.game_does(me) or moves(me) then job.idle = nil else job.idle = job.idle or now end
    local over = job.idle and age >= BEGIN_MS and now - job.idle >= (job.heard and IDLE_MS or 0)
    if over or age >= TASK_MS then
      log(string.format("pick up: %s: %s after %d ms, %.2f m from the bag, %.2f m below their middle", job.way,
        over and "over without the bag" or "takes too long", age, level(me, bag), coords(me).z - coords(bag).z))
      if not job.heard then refused = refused + 1 end
      job.heard, job.way = nil, "the clip"
      native("TASK::CLEAR_PED_TASKS", me, true, false)
      walk(now)
    end
  elseif job.phase == "walking" then
    local off = bags.apart(coords(me), job.spot)
    if off <= SLACK or now - job.since >= WALK_MS then
      log(string.format("pick up: %.2f m from the clip's place after %d ms", off, now - job.since))
      native("TASK::CLEAR_PED_TASKS", me, true, false)
      if level(me, bag) > TOO_FAR then return finish("they didn't get to it, it stays there", now) end
      job.phase, job.since = "loading", now
    else steer() end
  elseif job.phase == "loading" then
    local why
    local at = coords(bag)
    local rate = job.early and QUICK or math.max(0.72, 1.0-math.min(bags.kg(bag), 35)*0.008)
    act, why = anims.pick(me, bag, bags.of(me)[1] and "hand" or "back", function() return at end, rate)
    if act then
      job.phase = "clip"
      act:start(now)
    elseif now - job.since >= LOAD_MS then
      job.way = "the carry task, " .. why
      toHands(now)
    end
  elseif job.phase == "clip" then
    if not act or act.over then return finish("the pickup clip ended", now) end
    local done = act:done(now)
    if not done and act:broken() then
      if not job.taken and act:resume_pickup(now) then return end
      -- The game stopped the clip
      if native("PED::IS_PED_RAGDOLL", me) ~= true and native("ENTITY::IS_ENTITY_DEAD", me) ~= true then
        log(string.format("pick up: the game ended the clip at %.0f ms, the bag goes on them", act:age(now)))
        if not job.taken or job.linked then
          act.ends = now + 100
          return toHands(now)
        end
        act:glide(now)
        done = act:done(now)
      else
        if job.linked then native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false) end
        if job.taken then
          act:let_go(bag)
          act:still(bag)
          native("PHYSICS::ACTIVATE_PHYSICS", bag)
        end
        return finish("the grip was interrupted, the bag drops", now)
      end
    end
    if act:past_moment(now) then
      if not job.taken then
        straps.quit(bag)
        native("ENTITY::FREEZE_ENTITY_POSITION", bag, false)
        if job.early and act.name == "pick up back ground" then  -- its strap only shows on the game's own hold
          job.linked = now
          toGame()
        end
        job.taken = now
      end
      if not job.linked or not linked(now) then act:carry(bag, now, job.taken) end
      if not job.checked and now - job.taken >= CHECK_MS then
        job.checked = true
        local plays = act:straps(bag)
        log("pick up: the straps' clip plays: " .. tostring(plays))
        if not plays then act:bring(bag, now) end
      end
    end
    if done then
      act.ends = now + 100
      toHands(now)
    end
  elseif now - job.since >= HANDS_MS then
    finish("the game didn't take it", now)
  end
end

-- Whether the game is picking something up for them right now
function M.game_does(ped) return native(STATUS, ped, IS_TASK, false) ~= NONE or anims.picking(ped) end

function M.clear()
  if job and job.taken and bags.there(job.bag) then
    if job.linked then native("PED::DETACH_CARRIABLE_ENTITY", job.bag, false, false) end
    native("ENTITY::DETACH_ENTITY", job.bag, true, true)
    native("PHYSICS::ACTIVATE_PHYSICS", job.bag)
  end
  job, act = nil, nil
end

return M
