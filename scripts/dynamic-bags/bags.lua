-- What the game knows about bags
local log = require("log")
local hold = require("hold")
local items = require("items")
local PIECES = require("loot")  -- how much fits in a bag, by kind

local M = {}

-- Natives by id
local CARRIABLE_TYPE = 0xB40DF5812D83D419  -- VI_GET_CARRIABLE_ENTITY_TYPE(entity) -> int
local ITEM_ID = 0x5EBD4F93250CD485  -- VI_GET_OBJECT_ITEM_ID(object) -> hash
local LOOT_MONEY = 0xFAEE8DE190FD4A1A  -- VI_GET_ENTITY_LOOT_MONEY(entity) -> int
local IN_STORAGE = 0x633C38B091D470EE  -- VI_IS_ENTITY_IN_INVISIBLE_STORAGE(entity) -> bool
local IN_SLOT = 0x198C46E39DEC3567  -- (ped, slot) -> what the ped carries there
local CARRIED = 0x0A39FD3BB0CC7794  -- VI_GET_NUMBER_OF_CARRIED_BAGS(ped) -> int

M.LOOT = 1  -- the carriable type of a loot bag
M.KINDS = {[1] = "LootBag", [9] = "GenericBag", [10] = "Parachute"}  -- the kinds the game's own bag handover looks for
M.SLOTS = {-2095170587, -914080701, -458109080, -1407026444}  -- the carry slots the game's scripts use

-- What one piece of each kind weighs, in kilograms, and the money that weighs one
local KG = {jewelry = 0.15, drugs = 0.5, gold = 12, valuables = 1, bills = 1}
local MONEY_PER_KG = 10000
local UNKNOWN_KG = 17  -- for a bag whose contents the game doesn't tell

-- What the load does
local BAG_SLOWS, KG_SLOWS, MOST_KG = 0.03, 0.006, 40
local EMPTY_THROW, KG_SHORTENS, WORST_THROW = 1.15, 0.0135, 0.6

-- Items whose kind the game's own tags don't say, by item id
local GOLD = 0xB6FB86ED - 0x100000000  -- "commodity_bag_gold"
local BY_ITEM = {[GOLD] = "gold"}

-- What a stack of marked bills is worth
local BILLS = {[0xFAEF2A6A - 0x100000000] = 180, [0x4D394EFD] = 360, [0x0E75D177] = 900, [0x38AA25DF] = 1800, [0x20B875FC] = 3600, [0x661B9048] = 36}

M.BILLS = BILLS
M.SMALLEST = 0x661B9048  -- of these the game has shown no price: none are given

-- The game sorts the loot in a bag by these: an item's category, else its tags
local CATEGORIES = {[-1344229168] = "jewelry", [-814941434] = "bills", [-134790064] = "drugs", [-829303394] = "money"}
local TAG_LOOT = -1773547108
local TAG_DRUG = 1626492383  -- "ci_tag_item_drug"
local TAG_JEWELRY = 2124486780  -- "ci_tag_sellable_jewellery"

-- How full a loot bag is, as the game's own scripts count it
M.ROOM = 100000
local ALMOST_FULL = 98800  -- from here on the game calls the bag full
local TAKES = {[1478663537] = 100, [-998019517] = 130, [-1570098689] = 200, [1053616834] = 400, [-1926540821] = 1000,
  [1060227424] = 1900, [-1572242393] = 2000, [874192844] = 3000, [1471014641] = 5000, [1683502314] = 6250, [-390723325] = 8000,
  [1052056620] = 8333, [608605155] = 8500, [-1870790024] = 10000, [1774273152] = 12500, [483138326] = 15000,
  [1502352741] = 20000, [-986224222] = 30000, [-967388596] = 100000}

local OTHERS_LOOK = M.ROOM / 2  -- how full a bag of another mod looks: one thing in it, not stuffed

local ITEM_OF = 0x55B7A478431ADA8F  -- VI_GET_INVENTORY_ITEM_FOR_ENTITY(entity, &inventory, &guid)
local CAR_INVENTORY = 0xE4281958371DFEEC  -- VI_INVENTORY_GET_INVENTORY_ID_FROM_VEHICLE(vehicle) -> int
local MAKE_INVENTORY = 0x3BA6786D32DAC86E
local OWN_INVENTORY = 0x406BB357E4B54984  -- VI_INVENTORY_GET_INVENTORY_ID_FROM_ENTITY(entity) -> int
local READ_MS = 1000  -- how often to look again, as bags get fuller
local MAX_ITEMS = 100
local LOOT_BAG_ITEM = -1938803596
M.LOOT_BAG_ITEM = LOOT_BAG_ITEM

local function native(...) return vh.native(...) end
local function there(e) return e ~= nil and native("ENTITY::DOES_ENTITY_EXIST", e) == true end
M.there = there

-- What sort of carriable a thing is
local types = {}  -- tostring(entity) -> that, for this frame
local function typeOf(e)
  local key = tostring(e)
  local is = types[key]
  if is == nil then
    is = native(CARRIABLE_TYPE, e)
    types[key] = is
  end
  return is
end
function M.kind(e) return M.KINDS[typeOf(e)] end

-- A bag of another mod, which tags it with vh.entity_owner(bag, "dynamicbags:own:<its weight in kg>")
local OWNED_MS = 300
local owned, asked = {}, {}
local others = {}  -- tostring(entity) -> such a bag
function M.owned(e)
  local key, now = tostring(e), vh.ticks()
  if owned[key] then return owned[key] end
  if asked[key] and now - asked[key] < OWNED_MS then return nil end
  asked[key] = now
  local tag = vh.entity_owner(e)
  owned[key] = tonumber(tostring(tag):match("^dynamicbags:own:(%d+%.?%d*)$"))
  others[key] = owned[key] and e or nil
  return owned[key]
end

function M.is_loot(e) return typeOf(e) == M.LOOT and not M.owned(e) end
-- The game's own trunk option gave a new bag for one of another mod's
function M.adopt(bag, kg)
  owned[tostring(bag)] = vh.entity_owner(bag, "dynamicbags:own:" .. string.format("%g", kg)) and kg or nil
  others[tostring(bag)] = owned[tostring(bag)] and bag or nil
  if others[tostring(bag)] then M.look_full(bag, OTHERS_LOOK) end
  return owned[tostring(bag)] ~= nil
end

-- A bag that may lie in a trunk
function M.is_cargo(e) return typeOf(e) == M.LOOT end
function M.stored(e) return native(IN_STORAGE, e) == true end

local known = {}  -- tostring(bag) -> {bag, kg, what, read}
local models = {}  -- the models of loot bags seen so far
M.models = models

local function signed(hash) return hash > 0x7FFFFFFF and hash - 0x100000000 or hash end

local function kindOf(item)
  if BY_ITEM[item] then return BY_ITEM[item] end
  if native("ITEMDATABASE::_ITEMDATABASE_IS_KEY_VALID", item, 0) ~= true then return nil end
  local info = vh.buffer(64)  -- the game writes 40 bytes
  if native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", item, info, 0) == true then
    local kind = CATEGORIES[info:i32(4)]
    if kind then return kind end
  end
  local function tagged(tag) return native("ITEMDATABASE::_ITEMDATABASE_DOES_ITEM_HAVE_TAG", item, tag, 0) == true end
  if not tagged(TAG_LOOT) then return nil end
  return tagged(TAG_DRUG) and "drugs" or tagged(TAG_JEWELRY) and "jewelry" or "valuables"
end

local PARTS = {[-157026552] = true, [600127678] = true, [2089498572] = true}

local gameTakes = {}  -- item id -> what one takes up by the game's count, once looked up

-- How much of a bag's room one piece of an item takes in the game
function M.game_takes(item)
  if gameTakes[item] == nil then
    gameTakes[item] = false
    for tag, amount in pairs(TAKES) do
      if native("ITEMDATABASE::_ITEMDATABASE_DOES_ITEM_HAVE_TAG", item, tag, 0) == true then gameTakes[item] = amount end
    end
  end
  return gameTakes[item] or nil
end

-- What a stack of marked bills is worth, as the game shows it, or nil for anything else
function M.price(item) return BILLS[item] end

local takes = {}  -- item id -> what one takes up in this mod

-- The same with the amounts in loot.lua
function M.takes(item)
  if takes[item] == nil then
    local kind, game = kindOf(item), M.game_takes(item)
    if kind == "money" then takes[item] = math.max(M.ROOM / PIECES.cash, game or 0)
    elseif not game then takes[item] = false
    -- By what they are worth, and not by the game's size
    elseif kind == "bills" then takes[item] = BILLS[item] and M.ROOM * M.price(item) / PIECES.cash or game
    else takes[item] = math.max(M.ROOM / (PIECES[kind] or M.ROOM), game) end
  end
  return takes[item] or nil
end

-- What the marked bills among these items are worth
function M.bills(items)
  local worth = 0
  for _, item in ipairs(items) do worth = worth + (M.price(item.id) or 0) * item.amount end
  return worth
end

-- What part of a bag its items and loose money take up: 1 is full, and it can be more
function M.share(items, money)
  local sum = math.max(money or 0, 0) / PIECES.cash
  for _, item in ipairs(items) do sum = sum + (M.takes(item.id) or 0) * item.amount / M.ROOM end
  return sum
end

-- How full a bag looks with these in it
function M.looks(items)
  local sum = 0
  for _, item in ipairs(items or {}) do sum = sum + (M.game_takes(item.id) or 0) * item.amount end
  return math.min(sum, M.ROOM)
end

-- How much of a bag's room that is, of M.ROOM
function M.used(items, money)
  local used = M.share(items, money) * M.ROOM
  return used >= ALMOST_FULL and M.ROOM or used
end

-- The items of an inventory
local function itemsOf(inventory, inside, parts, most)
  local filter, count, list = vh.buffer(64), vh.buffer(16), {}
  for at = 0, 32, 4 do filter:set_i32(at, -1) end  -- -1: any
  if inside then
    for at = 0, 12, 4 do filter:set_i32(36 + at, inside:i32(at)) end
  end
  filter:set_i32(52, -1)
  local found = native("INVENTORY::_INVENTORY_CREATE_ITEM_COLLECTION_WITH_FILTER", inventory, filter, count)
  if not found or found < 0 then return nil end
  local item = vh.buffer(96)  -- the game writes 64 bytes
  for i = 0, math.min(count:i32(0), most or MAX_ITEMS) - 1 do
    if native("INVENTORY::_INVENTORY_GET_ITEM_FROM_COLLECTION_INDEX", found, i, item) == true then
      local slot, guid = item:i32(36), vh.buffer(16)
      if parts or not PARTS[slot] then
        for at = 0, 12, 4 do guid:set_i32(at, item:i32(at)) end
        list[#list + 1] = {id = signed(item:u32(16)), amount = math.max(item:i32(48), 1), slot = slot, guid = guid}
      end
    end
  end
  native("INVENTORY::_INVENTORY_RELEASE_ITEM_COLLECTION", found)  -- the game has room for only five of these
  return list
end

-- How many loot bags an inventory has, or nil when the game doesn't say
function M.count_in(inventory)
  local items = inventory and inventory ~= -1 and itemsOf(inventory)
  if not items then return nil end
  local n = 0
  for _, item in ipairs(items) do
    if item.id == LOOT_BAG_ITEM then n = n + item.amount end
  end
  return n
end

local IN_BAG = -487490504  -- the slot that loot has in a bag
local TRUNK_PART = 600127678  -- "slotid_trunk"
local TRUNK_PLACES = {[1096906910] = true, [860609651] = true, [1459364819] = true, [1215399614] = true, [2049370664] = true,
  [1775585669] = true, [8582882] = true, [-222766258] = true, [-1527398455] = true, [-1251549013] = true}  -- "slotid_trunk_slot_0" to 9
local MOST_PLACES = 10
local NO_SLOT = -1591664384  -- what the game answers for an item that doesn't go there
local CONTAINER = 1583833504  -- an item category

local function isContainer(id)
  local info = vh.buffer(64)
  return native("ITEMDATABASE::_ITEMDATABASE_IS_KEY_VALID", id, 0) == true
    and native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", id, info, 0) == true and info:i32(4) == CONTAINER
end

-- What a stowed bag looks like when it is carried
local OUTFIT_OF = 0x24F3F576C9731D15  -- (pointer to the object) -> its outfit
function M.outfit_for(id)
  local info = vh.buffer(64)  -- the game writes 40 bytes
  if native("ITEMDATABASE::_ITEMDATABASE_IS_KEY_VALID", id, 0) ~= true or native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", id, info, 0) ~= true then return nil end
  local outfit = info:i32(4) == CONTAINER and info:i32(24) or 0
  return outfit ~= 0 and outfit or nil
end
function M.outfit_of(bag)
  local handle = vh.buffer(16)
  handle:set_entity(0, bag)
  return signed(native(OUTFIT_OF, handle) or 0)
end

local function key(guid) return guid:i64(0) .. ":" .. guid:i64(8) end
local function noGuid(guid) return guid:i64(0) == 0 and guid:i64(8) == 0 end

-- The trunk that the game itself counts in for a car
function M.trunk(car, look)
  local own = native(CAR_INVENTORY, car)
  if not look and (not own or own == -1) and native(MAKE_INVENTORY, car) == true then own = native(CAR_INVENTORY, car) end
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  native(ITEM_OF, car, inventory, guid)
  local trunk, id
  if not noGuid(guid) and inventory:i32(0) ~= -1 and inventory:i32(0) ~= own then
    id = inventory:i32(0)
    trunk = M.trunk_slots(id, guid)
  end
  if not trunk then id, trunk = own, M.trunk_slots(own) end
  if not trunk or trunk.most <= 0 or trunk.most > MOST_PLACES then return nil, own end
  trunk.inventory, trunk.own, trunk.taken = id, id == own, 0
  for _, item in ipairs(itemsOf(id, trunk.part.guid, true) or {}) do
    if isContainer(item.id) then trunk.taken = trunk.taken + 1 end
  end
  return trunk, own
end

-- The slots of the trunk itself
function M.trunk_slots(inventory, inside)
  for _, item in ipairs(inventory and inventory ~= -1 and itemsOf(inventory, inside, true) or {}) do
    if item.slot == TRUNK_PART then
      local info, list = vh.buffer(64), {}
      if native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", item.id, info, 0) ~= true then return nil end
      local category = info:i32(4)
      local most = native("ITEMDATABASE::_ITEMDATABASE_GET_HAS_SLOT_COUNT", category, 0) or 0
      for i = 0, math.min(most, 20) - 1 do
        local slot = vh.buffer(16)
        if native("ITEMDATABASE::_ITEMDATABASE_GET_HAS_SLOT_INFO", category, i, slot, 0) == true then
          local id = slot:i32(0)
          list[#list + 1] = {id = id, held = native("INVENTORY::INVENTORY_GET_CHILDREN_IN_SLOT_COUNT", inventory, item.guid, id) or 0,
            place = TRUNK_PLACES[id] == true, text = string.format("%d (%d, %d)", id, slot:i32(4), slot:i32(8))}
        end
      end
      local places = 0
      for _, slot in ipairs(list) do places = places + (slot.place and 1 or 0) end
      return {part = item, most = places, slots = list, bag = native("INVENTORY::_GET_DEFAULT_ITEM_SLOT_INFO", LOOT_BAG_ITEM, item.id, 0)}
    end
  end
  return nil
end

-- Everything in an inventory in a few words
function M.describe(inventory)
  if not inventory or inventory == -1 then return "no inventory" end
  local text = {"inventory " .. inventory}
  local function add(list, before)
    for i, item in ipairs(list or {}) do
      if i > 24 then break end
      local info = vh.buffer(64)
      native("ITEMDATABASE::ITEMDATABASE_FILLOUT_ITEM_INFO", item.id, info, 0)
      text[#text + 1] = string.format("%s%d x %d in slot %d, category %d", before, item.amount, item.id, item.slot, info:i32(4))
      if #before < 6 and (item.slot == TRUNK_PART or info:i32(4) == CONTAINER) then add(itemsOf(inventory, item.guid, true), before .. "> ") end
    end
  end
  add(itemsOf(inventory, nil, true), "")
  local trunk = M.trunk_slots(inventory)
  if trunk then
    local slots = {}
    for _, slot in ipairs(trunk.slots) do slots[#slots + 1] = slot.text .. " holds " .. slot.held end
    text[#text + 1] = "the trunk's slots, " .. trunk.most .. " for bags: " .. table.concat(slots, ", ") .. ", for a bag " .. tostring(trunk.bag)
  end
  return table.concat(text, "; ")
end

-- What the game has for a car in the inventory that the car itself is an item of
function M.describe_owned(car)
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  native(ITEM_OF, car, inventory, guid)
  if guid:i64(0) == 0 and guid:i64(8) == 0 then return "the car is no item of an inventory" end
  local id, text = inventory:i32(0), {}
  local function add(inside, before)
    for i, item in ipairs(itemsOf(id, inside, true) or {}) do
      if i > 12 then break end
      text[#text + 1] = string.format("%s%d x %d in slot %d", before, item.amount, item.id, item.slot)
      if #before < 4 then add(item.guid, before .. "> ") end
    end
  end
  add(guid, "")
  return string.format("the car is an item of inventory %d: %s", id, #text > 0 and table.concat(text, "; ") or "nothing in it")
end

-- Where an item is in its inventory
local function placeOf(inventory, guid)
  local item, parent = vh.buffer(96), vh.buffer(16)
  if native("INVENTORY::INVENTORY_GET_INVENTORY_ITEM", inventory, guid, item, 0) ~= true then return nil end
  for at = 0, 12, 4 do parent:set_i32(at, item:i32(20 + at)) end
  return {parent = parent, slot = item:i32(36)}
end

-- What is in a bag: {inventory, guid, items}. The bag is an item of that inventory with that guid
function M.open(bag)
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  native(ITEM_OF, bag, inventory, guid)
  if guid:i64(0) ~= 0 or guid:i64(8) ~= 0 then
    local items = itemsOf(inventory:i32(0), guid)
    return items and {inventory = inventory:i32(0), guid = guid, items = items}
  end
  local own = native(OWN_INVENTORY, bag)
  local items = own and own ~= -1 and itemsOf(own)
  return items and {inventory = own, items = items} or nil
end

function M.item_id(bag) return native(ITEM_ID, bag) end
function M.money(bag) return math.max(native(LOOT_MONEY, bag) or 0, 0) end
M.loot_kind = kindOf

local function weigh(bag)
  local money = native(LOOT_MONEY, bag) or 0
  local open = M.open(bag)
  local items = open and open.items
  if not items and money <= 0 then return nil, "contents unknown" end
  local kg, parts = math.max(money, 0) / MONEY_PER_KG, {"$" .. money}
  for _, item in ipairs(items or {}) do
    local kind = kindOf(item.id)
    if kind == "money" then
      if money <= 0 then kg = kg + item.amount / MONEY_PER_KG end
    elseif kind == "bills" and BILLS[item.id] then kg = kg + item.amount * M.price(item.id) / MONEY_PER_KG
    elseif kind then kg = kg + KG[kind] * item.amount end
    parts[#parts + 1] = string.format("%d x %d %s (takes %s, %s in the game)", item.amount, item.id, kind or "not loot",
      tostring(M.takes(item.id)), tostring(M.game_takes(item.id)))
  end
  local bills = M.bills(items or {})
  if bills > 0 then parts[#parts + 1] = "$" .. bills .. " in marked bills" end
  parts[#parts + 1] = string.format("%.1f%% full", M.share(items or {}, money) * 100)
  return kg, table.concat(parts, ", "), items and items[1] and M.used(items, money) or nil, M.looks(items)
end

-- How full a loot bag looks
local SET_SHAPE = 0x95D8CC32BFAFCE0B  -- (bag, group, name, how much: 1 is flat, 0 is stuffed)
local SET_OTHER = 0xF96D5A8E41EFEA9D  -- (bag, group, name, bool): the scripts call it right after
local SHAPES, FLAT, OTHER = 770636509, 1812207888, -601584479

local function flatness(used)
  local part, look = used / M.ROOM, nil
  if part < 0.1 then look = part * 3
  elseif part < 0.95 then look = 0.3 + (part - 0.1) * 0.55 / 0.85
  else look = 0.85 + (part - 0.95) * 3 end
  return 1.0 - math.max(0.0, math.min(1.0, look))
end

local function lookFull(bag, used)
  native(SET_SHAPE, bag, SHAPES, FLAT, flatness(used))
  native(SET_OTHER, bag, SHAPES, OTHER, false)
end

-- A bag of another mod holds none of the game's loot
local SET_ICON = 0x945ACBE05BE60650  -- ENTITY::VI_SET_ENTITY_INTERACTION_BLIP(entity, style)
local BAG_ICON = -2028143563  -- "blip_style_ambient_bag", what the map calls "Stash Bags"
local ICON_MS = 1200  -- so long, as the game may set its own
local lies = {}  -- tostring(entity) -> {how it lies, since when}
M.empty = {}
function M.fresh(bag) lies[tostring(bag)] = nil end
function M.fill_others(now)
  for key, bag in pairs(others) do
    if M.empty[key] then lies[key] = nil
    elseif there(bag) then
      lookFull(bag, OTHERS_LOOK)
      local to = native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag) or nil
      local how = to and native("ENTITY::IS_ENTITY_A_PED", to) == true and "held" or (to or M.kept[key] or M.shells[key]) and "kept" or "loose"
      if not lies[key] or lies[key].how ~= how then lies[key] = {how = how, since = now} end
      if how ~= "held" and now - lies[key].since <= ICON_MS then native(SET_ICON, bag, BAG_ICON) end
    else others[key], lies[key] = nil, nil end
  end
end

function M.any_others() return next(others) ~= nil end
function M.others() return others end

-- How much of its room the loot in a bag took up when it was last seen, or nil
function M.last_used(bag)
  local entry = known[tostring(bag)]
  return entry and entry.used
end

local LINK = 0x9B10D2F10DC7C11E  -- (inventory, entity, &guid)
local MOVE = 0x7145869C1D7EF209  -- VI_INVENTORY_TRANSFER_ITEM, as in merge.lua

local function countLoot(items)
  local n = 0
  for _, item in ipairs(items or {}) do n = n + (M.takes(item.id) and item.amount or 0) end
  return n
end

-- How many pieces of loot are in a bag
function M.pieces(bag)
  local open, own = M.open(bag), native(OWN_INVENTORY, bag)
  return math.max(countLoot(open and open.items), countLoot(own and own ~= -1 and itemsOf(own)))
end

-- Deletes a bag
local LET_GO_MS = 800
local going = {}  -- tostring(bag) -> true: about to be deleted, so it counts for nobody
function M.delete(bag)
  local key, since = tostring(bag), vh.ticks()
  if going[key] then return end
  M.look_again()
  local named = M.unname and M.unname(bag)
  local holder = native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and hold.holder(bag)
  local held = holder and native("ENTITY::IS_ENTITY_A_PED", holder) == true
  if not named and not held then return vh.delete_entity(bag) end
  going[key] = true
  native("ENTITY::SET_ENTITY_VISIBLE", bag, false)
  if held then
    native("PED::DETACH_CARRIABLE_ENTITY", bag, false, false)
    native("ENTITY::SET_ENTITY_COLLISION", bag, false, false, false)
  end
  local function go()
    if there(bag) then
      if native("ENTITY::IS_ENTITY_ATTACHED", bag) == true and vh.ticks() - since < LET_GO_MS then return vh.after(50, go) end
      vh.delete_entity(bag)
    end
    going[key] = nil
  end
  vh.after(named and 150 or 50, go)
end

-- After its own stow the game has the bag stand for its item in the trunk
function M.unlink(bag)
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  native(ITEM_OF, bag, inventory, guid)
  if guid:i64(0) == 0 and guid:i64(8) == 0 then return false end
  native(LINK, 0, bag, vh.buffer(16))
  return true
end

-- tostring(bag) -> true for a bag whose loot the game now has in a car's trunk
M.shells = {}

-- tostring(bag) -> true for one that merge.lua is emptying
M.emptying = {}

-- Asks the game to move the item that a carried bag is
function M.stow(bag, car, except)
  local open, trunk = M.open(bag), M.trunk(car)
  if not trunk then return nil, "this car has no trunk that counts bags" end
  local known = open and open.guid and placeOf(open.inventory, open.guid)
  -- One that another mod made is no item
  local own = M.owned(bag) ~= nil
  local added = not known and own and items.on()
  if not known and not added then return nil, "the bag is no item of an inventory" end
  local pieces, money = added and 0 or countLoot(open.items), M.money(bag)
  if pieces <= 0 and not M.owned(bag) or money > 0 then return nil, string.format("%d pieces and $%d in it: that can't be moved safely", pieces, money) end
  local place
  for _, slot in ipairs(trunk.slots) do
    if slot.place and slot.held <= 0 and not except[slot.id] and (not place or slot.id == trunk.bag) then place = slot.id end
  end
  if not place then return nil, "no free place in the trunk" end
  local had = {}
  for _, item in ipairs(itemsOf(trunk.inventory, trunk.part.guid, true) or {}) do had[key(item.guid)] = true end
  local ticket = {bag = bag, car = car, inventory = trunk.inventory, part = trunk.part.guid, slot = place, had = had, pieces = pieces, from = not added and open.inventory or nil,
    added = own or nil}  -- drop.lua may have made it an item already: that one is empty too
  M.shells[tostring(bag)] = true
  if added then
    -- Of the kind that the player's own bag is
    items.add(trunk.inventory, trunk.part.guid, place, M.item_for(native("PLAYER::PLAYER_PED_ID")), 1)
    return ticket, string.format("another mod's bag, so an empty one is added in place %d of inventory %d", place, trunk.inventory)
  end
  native(MOVE, open.inventory, trunk.inventory, open.guid, 1, trunk.part.guid, place, vh.buffer(32))
  return ticket, string.format("%d pieces from inventory %d to place %d of %s inventory %d", pieces, open.inventory, place, trunk.own and "the car's own" or "its owner's", trunk.inventory)
end

-- The same for a bag that the game itself is putting in the trunk
function M.expect(bag, car, known, pieces)
  local trunk = M.trunk(car)
  if not trunk then return nil end
  M.shells[tostring(bag)] = true
  return {bag = bag, car = car, inventory = trunk.inventory, part = trunk.part.guid, had = known, pieces = math.max(pieces or 0, M.owned(bag) and 0 or 1), from = -1}
end

-- Whether a ticket's bag has arrived in the trunk, with all of its loot
function M.landed(ticket)
  if ticket.guid then return true end
  for _, item in ipairs(itemsOf(ticket.inventory, ticket.part, true) or {}) do
    if not ticket.guid and (not ticket.slot or item.slot == ticket.slot) and not ticket.had[key(item.guid)] and isContainer(item.id) then
      ticket.there = countLoot(itemsOf(ticket.inventory, item.guid))
      if ticket.there >= ticket.pieces then ticket.guid, ticket.slot, ticket.item = item.guid, item.slot, item.id end
    end
  end
  return ticket.guid ~= nil
end

-- The empty bag that was added for another mod's goes out of the trunk again
function M.unbook(ticket)
  if not ticket.added then return end
  ticket.over = true
  if not ticket.guid or ticket.gone then return end
  ticket.gone = true
  if placeOf(ticket.inventory, ticket.guid) then items.remove(ticket.inventory, ticket.guid, ticket.item or LOOT_BAG_ITEM, 1) end
end

-- What is left of such a one after a save was loaded
function M.is_left_over(ticket)
  return ticket.item == LOOT_BAG_ITEM and #(itemsOf(ticket.inventory, ticket.guid, true) or {1}) == 0
end
function M.remove_left_over(ticket) items.remove(ticket.inventory, ticket.guid, LOOT_BAG_ITEM, 1) end

-- Another mod's bag is no item of the player's, else an empty bag stays behind when that mod takes it away
function M.no_item(bag)
  local inventory, guid, item = vh.buffer(16), vh.buffer(16), vh.buffer(96)
  native(ITEM_OF, bag, inventory, guid)
  if noGuid(guid) or not items.on() then return false end
  local id = inventory:i32(0)
  if native("INVENTORY::INVENTORY_GET_INVENTORY_ITEM", id, guid, item, 0) ~= true or #(itemsOf(id, guid, true) or {1}) > 0 then return false end
  native(LINK, 0, bag, vh.buffer(16))
  items.remove(id, guid, signed(item:u32(16)), 1)
  return true
end

-- Whether it is still there: the game's own trunk option moves it to whoever takes it
function M.in_trunk(ticket)
  local place = placeOf(ticket.inventory, ticket.guid)
  if place and place.slot == ticket.slot and key(place.parent) == key(ticket.part) then return true end
  -- The game may only have given it another guid
  for _, item in ipairs(itemsOf(ticket.inventory, ticket.part, true) or {}) do
    if item.slot == ticket.slot and isContainer(item.id) and countLoot(itemsOf(ticket.inventory, item.guid)) >= ticket.pieces then
      ticket.guid = item.guid
      return true
    end
  end
  return false
end

-- Where the bags that the player carries are in their inventory
local HANDS, HANDS_SLOT = -1378534867, 1579268175
local SEARCH_MOST, SEARCH_DEEP, SEARCH_MS = 1000, 3, 5000
local SEARCH_ALL = 60  -- in a list this short, what isn't a container is looked into too
local nextSearch = 0
local PED_INVENTORY = "INVENTORY::_INVENTORY_GET_INVENTORY_ID_FROM_PED"
local LINK_MS = 200
local home  -- {inventory, parent, slot}, once a carried bag was seen as an item

function M.learn_home(bag)
  if home then return end
  local open = M.open(bag)
  local place = open and open.guid and placeOf(open.inventory, open.guid)
  if place and not noGuid(place.parent) then home = {inventory = open.inventory, parent = place.parent, slot = place.slot} else return end
  local parent = vh.buffer(96)
  native("INVENTORY::INVENTORY_GET_INVENTORY_ITEM", home.inventory, home.parent, parent, 0)
  log(string.format("bag: a carried one is in slot %d of item %d, inventory %d", home.slot, signed(parent:u32(16)), home.inventory))
end

-- The game takes no second bag in a place that has one
local HAND_PLACES = {1122834608, 705554166}
local function freePlace(to)
  local function free(slot) return (native("INVENTORY::INVENTORY_GET_CHILDREN_IN_SLOT_COUNT", to.inventory, to.parent, slot) or 0) <= 0 end
  if free(to.slot) then return to end
  for _, slot in ipairs(HAND_PLACES) do
    if slot ~= to.slot and free(slot) then return {inventory = to.inventory, parent = to.parent, slot = slot} end
  end
  return to
end

local function childrenIn(inventory, guid, slot) return native("INVENTORY::INVENTORY_GET_CHILDREN_IN_SLOT_COUNT", inventory, guid, slot) or 0 end

-- The guid of HANDS, for when no carried bag was an item yet
local function findHands(inventory)
  local level, seen, looked = itemsOf(inventory, nil, true, SEARCH_MOST) or {}, {}, 0
  for deep = 1, SEARCH_DEEP do
    for _, item in ipairs(level) do
      if item.id == HANDS then return item.guid, deep, looked end
    end
    local following = {}
    for _, item in ipairs(level) do
      local k = key(item.guid)
      if not seen[k] and looked < SEARCH_MOST then
        seen[k], looked = true, looked + 1
        if childrenIn(inventory, item.guid, HANDS_SLOT) > 0 then
          for _, child in ipairs(itemsOf(inventory, item.guid, true, SEARCH_MOST) or {}) do
            if child.id == HANDS then return child.guid, deep, looked end
          end
        end
        if deep < SEARCH_DEEP and not PARTS[item.slot] and (#level <= SEARCH_ALL or isContainer(item.id)) then
          for _, child in ipairs(itemsOf(inventory, item.guid, true) or {}) do following[#following + 1] = child end
        end
      end
    end
    level = following
  end
  return nil, SEARCH_DEEP, looked
end

local function homeOf(me, id)
  local inventory = native(PED_INVENTORY, me)
  if home and home.inventory == inventory and placeOf(home.inventory, home.parent) then return freePlace(home) end
  local now = vh.ticks()
  if now < nextSearch then return nil end
  if not inventory or inventory == -1 then return nil end
  local guid, deep, looked = findHands(inventory)
  log(string.format("bag: the item for the player's hands: %s, %d items looked at, %d deep, inventory %d", guid and "found" or "NOT found", looked, deep, inventory))
  if not guid then
    nextSearch = now + SEARCH_MS
    return nil
  end
  local slot = native("INVENTORY::_GET_DEFAULT_ITEM_SLOT_INFO", id, HANDS, 0)
  if slot ~= HAND_PLACES[1] and slot ~= HAND_PLACES[2] then slot = HAND_PLACES[1] end
  home = {inventory = inventory, parent = guid, slot = slot}
  return freePlace(home)
end

local function inHands(to)
  local list = {}
  for _, item in ipairs(itemsOf(to.inventory, to.parent, true) or {}) do
    if isContainer(item.id) then list[key(item.guid)] = item end
  end
  return list
end

-- The item that a character's own loot bag is, by the inventory they have
local BAG_OF = {[-1073741821] = -1760736850, [-1073741822] = 260782756}
function M.item_for(ped) return BAG_OF[native(PED_INVENTORY, ped)] or LOOT_BAG_ITEM end

-- What give.lua and drop.lua need to put a new bag among the things in the player's hands
M.IN_BAG, M.home_of, M.in_hands, M.items_of, M.look_full, M.key, M.LINK, M.ITEM_OF = IN_BAG, homeOf, inHands, itemsOf, lookFull, key, LINK, ITEM_OF

-- Asks the game to move a stowed bag's item
function M.take(ticket, me)
  local place = placeOf(ticket.inventory, ticket.guid)
  if not place then return nil, "it isn't in the trunk" end
  local item = vh.buffer(96)
  native("INVENTORY::INVENTORY_GET_INVENTORY_ITEM", ticket.inventory, ticket.guid, item, 0)
  local to = homeOf(me, signed(item:u32(16)))
  if not to then return nil, "the place of a carried bag isn't known" end
  to = {inventory = to.inventory, parent = to.parent, slot = to.slot}
  to.had = inHands(to)
  native(MOVE, ticket.inventory, to.inventory, ticket.guid, 1, to.parent, to.slot, vh.buffer(32))
  return to, string.format("to inventory %d, slot %d", to.inventory, to.slot)
end

-- Once it is there the bag in their hands is made to stand for it
function M.taken(to, bag, ticket, me)
  if not to.guid then
    for k, item in pairs(inHands(to)) do
      if not to.had[k] and countLoot(itemsOf(to.inventory, item.guid)) >= ticket.pieces then to.guid = item.guid end
    end
    if not to.guid then return false end
  end
  local inventory, guid = vh.buffer(16), vh.buffer(16)
  for _, other in ipairs(M.of(me)) do
    if other ~= bag then
      native(ITEM_OF, other, inventory, guid)
      if key(guid) == key(to.guid) then
        to.other = other
        return true
      end
    end
  end
  native(ITEM_OF, bag, inventory, guid)
  if key(guid) == key(to.guid) then return M.pieces(bag) >= ticket.pieces end
  local now = vh.ticks()
  if not to.linked or now - to.linked >= LINK_MS then
    to.linked = now
    native(LINK, to.inventory, bag, to.guid)
  end
  return false
end

-- It didn't work out: the item goes back into the trunk
function M.untake(to, ticket)
  if to.guid then native(MOVE, to.inventory, ticket.inventory, to.guid, 1, ticket.part, ticket.slot, vh.buffer(32)) end
end

-- The bags that a trunk's own list holds, as tickets, and the trunk itself
function M.stowed(car, look)
  local trunk, list = M.trunk(car, look), {}
  for _, item in ipairs(trunk and itemsOf(trunk.inventory, trunk.part.guid, true) or {}) do
    if isContainer(item.id) then
      list[#list + 1] = {car = car, inventory = trunk.inventory, part = trunk.part.guid, slot = item.slot, guid = item.guid, key = key(item.guid), item = item.id,
        pieces = countLoot(itemsOf(trunk.inventory, item.guid))}
    end
  end
  return list
end
function M.key_of(ticket) return ticket.guid and key(ticket.guid) end

-- How full a bag looks with a number of a trunk's things in it
function M.look_like_stowed(bag, ticket)
  lookFull(bag, M.owned(bag) and OTHERS_LOOK or M.looks(itemsOf(ticket.inventory, ticket.guid)))
end

-- The pieces of loot that the game has in the trunk for a ticket
function M.left_in(ticket) return countLoot(itemsOf(ticket.inventory, ticket.guid)) end

-- Somebody carries the bag that was in sight, so its loot follows
function M.refill(bag, ticket)
  local open = M.open(bag)
  if not open or not open.guid or not placeOf(open.inventory, open.guid) then return false end
  for _, item in ipairs(itemsOf(ticket.inventory, ticket.guid) or {}) do
    if M.takes(item.id) then native(MOVE, ticket.inventory, open.inventory, item.guid, item.amount, open.guid, IN_BAG, vh.buffer(32)) end
  end
  return true
end

-- Remembers a loot bag seen somewhere, so that M.loose finds it and others like it
function M.meet(bag)
  local key = tostring(bag)
  if known[key] then return known[key] end
  known[key] = {bag = bag}
  local model = native("ENTITY::GET_ENTITY_MODEL", bag)
  if M.is_loot(bag) and model then
    models[model] = true
  end
  return known[key]
end

-- How many kilograms of loot are in a bag
function M.kg(bag)
  local key, now = tostring(bag), vh.ticks()
  if M.owned(bag) then return M.owned(bag) end
  local entry = M.meet(bag)
  if M.shells[key] then return entry.kg or UNKNOWN_KG end  -- it keeps the look and the weight of what was in it
  if not entry.read or now - entry.read >= READ_MS then
    entry.read = now
    local kg, what, used, looks = weigh(bag)
    if kg then entry.kg = kg end  -- else what it was before
    if used and used ~= entry.used and M.is_loot(bag) then
      entry.used = used
      lookFull(bag, looks)
    end
    if what ~= entry.what then
      entry.what = what
      log(string.format("bag: %s %s, item %s, %.1f kg: %s", key, tostring(M.kind(bag)), tostring(native(ITEM_ID, bag)), entry.kg or UNKNOWN_KG, what))
    end
  end
  return entry.kg or UNKNOWN_KG
end

-- Both multiply the normal value
function M.speed(bag) return 1 - BAG_SLOWS - KG_SLOWS * math.min(M.kg(bag), MOST_KG) end
function M.throw(bag) return math.max(EMPTY_THROW - KG_SHORTENS * M.kg(bag), WORST_THROW) end
M.UNKNOWN_SPEED = 1 - BAG_SLOWS - KG_SLOWS * UNKNOWN_KG

-- The mod asks several times a frame what somebody carries: the game is asked once
local frame, carried = nil, {}
local NOTHING_MS, nothing = 100, {}  -- tostring(ped) -> when they were seen to carry nothing at all
local held = {}  -- tostring(ped) -> the bag they carried last
function M.new_frame()
  frame, carried, types = true, {}, {}
end
local SAME_MS, last = 150, {}  -- tostring(ped) -> {first, count, list, at}
function M.look_again() last = {} end

-- The bags a ped carries
function M.of(ped)
  local key = tostring(ped)
  if frame and carried[key] then return carried[key] end
  local list, seen = {}, {}
  local function add(e)
    if e and not seen[tostring(e)] and not going[tostring(e)] and M.kind(e) then
      seen[tostring(e)] = true
      list[#list + 1] = e
    end
  end
  local first = native("PED::_GET_FIRST_ENTITY_PED_IS_CARRYING", ped)
  local now, before = vh.ticks(), last[key]
  local count = before and native(CARRIED, ped)
  if before and before.first == first and before.count == count and now >= before.at and now - before.at < SAME_MS then
    carried[key] = before.list
    return before.list
  end
  add(first)
  -- With nothing in their hands the places on the body are looked at a few times a second only
  if first or not nothing[key] or now - nothing[key] >= NOTHING_MS or now < nothing[key] then
    for _, slot in ipairs(M.SLOTS) do add(native(IN_SLOT, ped, slot)) end
    nothing[key] = not first and not list[1] and now or nil
  end
  carried[key] = list
  last[key] = list[1] and {first = first, count = count or native(CARRIED, ped), list = list, at = now} or nil
  if list[1] then held[key] = list[1] end
  return list
end

-- The bag a ped carried last, which may be gone by now
function M.last_of(ped) return held[tostring(ped)] end

-- For the log: what the game says about a bag, to compare two of them
function M.passport(bag)
  if not there(bag) then return "gone" end
  return string.format("%s, item %s, outfit %s, model %s, tint %s, %s%s", tostring(M.kind(bag)), tostring(native(ITEM_ID, bag)), M.outfit_of(bag), tostring(vh.model_key(bag)),
    tostring(native("OBJECT::GET_OBJECT_TINT_INDEX", bag)), native("ENTITY::IS_ENTITY_VISIBLE", bag) == true and "visible" or "hidden", M.stored(bag) and ", stored by the game" or "")
end

function M.count(ped) return native(CARRIED, ped) or 0 end

-- tostring(bag) -> true for the ones that lie in a trunk: they are nobody's to fetch
M.kept = {}

-- Loot bags that lie around within `range` of a place
function M.loose(at, range)
  local list, seen = {}, {}
  local function add(e)
    if not there(e) or seen[tostring(e)] or not M.is_loot(e) then return end
    seen[tostring(e)] = true
    if M.kept[tostring(e)] or M.empty[tostring(e)] or going[tostring(e)] or native("ENTITY::IS_ENTITY_ATTACHED", e) == true or M.stored(e) then return end
    if M.apart(native("ENTITY::GET_ENTITY_COORDS", e, true), at) <= range then list[#list + 1] = e end
  end
  for key, entry in pairs(known) do
    if there(entry.bag) then add(entry.bag) else known[key] = nil end
  end
  for model in pairs(models) do add(native("OBJECT::GET_CLOSEST_OBJECT_OF_TYPE", at, range, model, false, false, false)) end
  return list
end

-- The nearest bag that nobody has and that lies in no trunk
function M.lying(at, range, tag)
  local best, least
  local function look(e)
    local key = tostring(e)
    if not there(e) or not M.is_cargo(e) or M.kept[key] or M.empty[key] or going[key] or M.stored(e) or native("ENTITY::IS_ENTITY_ATTACHED", e) == true then return end
    local far = M.apart(native("ENTITY::GET_ENTITY_COORDS", e, true), at)
    if far <= range and (not best or far < least) then best, least = e, far end
  end
  if tag then
    for _, e in ipairs(vh.entities_owned(tag)) do look(e) end
  else
    for _, entry in pairs(known) do look(entry.bag) end
  end
  return best
end

function M.apart(p, q) return math.sqrt((p.x - q.x) ^ 2 + (p.y - q.y) ^ 2 + (p.z - q.z) ^ 2) end

return M
