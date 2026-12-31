// BagRoom: the part of Dynamic Bags that Lua cannot do (bag room, stowing, making bags, inventory, model loading)
#include <stddef.h>
#include <stdint.h>

#define API __declspec(dllimport)
typedef void* Module;
typedef void (*EventHandler)(const char* name, const char* json, void* ctx);
API void scriptRegister(Module module, void (*run)(void));
API void scriptUnregister(Module module);
API void scriptWait(unsigned long ms);
API int scriptList(uint32_t* ids, uint32_t* hashes, int cap);
API void* scriptStatics(uint32_t threadId, uint32_t module);
API int eventSubscribe(Module module, const char* name, EventHandler handler, void* ctx);
API int eventEmit(const char* name, const char* json);
API int hookInstall(Module module, void* target, void* detour, void** original, const void* expected, int expectedSize);
API void* getGameImage(size_t* size);
API int memRead(const void* address, void* out, size_t size);
API void logLine(const char* utf8);
API void nativeInit(uint64_t id);
API void nativePush64(uint64_t cell);
API uint64_t* nativeCall(void);
typedef struct { float x, y, z, w; } Place;
typedef struct { uint64_t a, b; } Handle;  // an entity, as the game's scripts hold it
API int spawnObject(uint64_t model, Place at, Handle* out);

enum { PROGRAM = 0x08D17348, ROOM_AT = 0xF18, FULL_AT = 0xF1C, GAME_ROOM = 100000, LEAST = 100, MOST_ROOM = 2000000, THREADS = 128, STEP_MS = 100, PATIENCE = 40,
       KEEP_STEPS = 15, KEEPS = 4, MAKE_STEPS = 60 };

static Module self;
static int wanted = GAME_ROOM;
static int silent;  // steps since the mod last wrote
static uint32_t ids[THREADS];

// The game's own pair is 100000 and 98800, so this gives exactly that back
static int fullFrom(int room) { return (int)((int64_t)room * 988 / 1000); }

static void onSet(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    int value = 0, digits = 0;
    for (; json && *json >= '0' && *json <= '9' && digits < 7; json++, digits++) value = value * 10 + (*json - '0');
    if (!digits || value < LEAST || value > MOST_ROOM) return;
    wanted = value;
    silent = 0;
}

typedef void (*Store)(const Handle* car, const Handle* thing, int how);
typedef void (*Remove)(void* object, unsigned char how);
typedef void (*DeleteEntity)(Handle* thing, unsigned char how);
typedef void (*DeleteObject)(Handle* thing);
typedef void* (*Find)(const Handle* thing);

// Four functions of the game's engine, from build 1.0.2.1, each checked by how it starts
static const unsigned char STORE_BYTES[] = {
    0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x60, 0x48, 0x8B, 0x01, 0x48, 0x8B, 0x49, 0x08, 0x48, 0x89, 0x44, 0x24, 0x50, 0x48, 0x89,
    0x4C, 0x24, 0x58, 0x48, 0x85, 0xC0, 0x0F, 0x84, 0xB0, 0x00, 0x00, 0x00, 0x48, 0x8D, 0x4C, 0x24, 0x50, 0x48 };
// The one that every removal of a bag that can be carried goes through, by a script or by the engine itself
static const unsigned char REMOVE_BYTES[] = {
    0x56, 0x53, 0x48, 0x83, 0xEC, 0x58, 0x48, 0x85, 0xC9, 0x74, 0x4C, 0x89, 0xD3, 0x48, 0x89, 0xCE, 0xE8, 0x5B, 0x9A, 0x5C, 0x04,
    0x84, 0xC0, 0x75, 0x3E, 0x48, 0x8D, 0x44, 0x24, 0x28, 0x48, 0x8D, 0x54, 0x24, 0x38, 0x4C, 0x8D, 0x05, 0x46, 0x52, 0x69, 0x02,
    0xB9, 0x04, 0x00, 0x00, 0x00 };
// The ones behind DELETE_ENTITY and DELETE_OBJECT, which go another way
static const unsigned char ENTITY_BYTES[] = {
    0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x30, 0x48, 0x89, 0xCE, 0x48, 0x8B, 0x01, 0x48, 0x8B, 0x49, 0x08, 0x48, 0x89, 0x44, 0x24,
    0x20, 0x48, 0x89, 0x4C, 0x24, 0x28, 0x48, 0x85, 0xC0, 0x74, 0x63, 0x48, 0x8D, 0x4C, 0x24, 0x20, 0x89, 0xD3, 0xE8 };
static const unsigned char OBJECT_BYTES[] = {
    0x56, 0x57, 0x53, 0x48, 0x83, 0xEC, 0x30, 0x48, 0x8B, 0x01, 0x48, 0x8B, 0x51, 0x08, 0x48, 0x89, 0x44, 0x24, 0x20, 0x48, 0x89,
    0x54, 0x24, 0x28, 0x48, 0x85, 0xC0, 0x75, 0x10, 0xC5, 0xF8, 0x57, 0xC0, 0xC5, 0xF8, 0x11, 0x01, 0x48, 0x83, 0xC4, 0x30, 0x5B,
    0x5F, 0x5E, 0xC3, 0x48 };
// The one behind the native that deletes a carriable
static const unsigned char CARRIABLE_BYTES[] = {
    0x56, 0x57, 0x48, 0x83, 0xEC, 0x38, 0x48, 0x89, 0xCE, 0x48, 0x8B, 0x01, 0x48, 0x8B, 0x49, 0x08, 0x48, 0x89, 0x44, 0x24, 0x28,
    0x48, 0x89, 0x4C, 0x24, 0x30, 0x48, 0x85, 0xC0, 0x74, 0x5F, 0x48, 0x8D, 0x4C, 0x24, 0x28 };
// Where they begin in the game's image
enum { STORE_AT = 0x3C38C90, REMOVE_AT = 0x99C860, ENTITY_AT = 0x5ABEE50, OBJECT_AT = 0x19BAF90, CARRIABLE_AT = 0x3C35470 };

static Store store;
static Remove removeThing;
static DeleteEntity deleteEntity;
static DeleteObject deleteObject;
static Find find;
static const char* removeCode;  // where removeThing begins
static Handle keepCar, keepBags[KEEPS];
static void* volatile keepObjects[KEEPS];  // the same bags, as the engine holds them
static int volatile keeping;  // how many of keepBags count
static int volatile keepLeft;  // steps until the list no longer counts
static int told;  // whether the log says that a bag is watched

static char* put(char* to, const char* text);

// What the game's natives get
typedef struct { uint64_t* args; uint64_t* result; uint64_t count; } Call;
typedef void (*Native)(Call* call);

// The native that makes an object from a model
static const unsigned char OBJECT_MAKER_BYTES[] = {
    0x41, 0x56, 0x56, 0x57, 0x55, 0x53, 0x48, 0x83, 0xEC, 0x60, 0x83, 0x79, 0x10, 0x00, 0x48, 0x89, 0xCE, 0x0F, 0x88, 0x80, 0x00,
    0x00, 0x00, 0x48, 0x8D, 0x3D, 0x02, 0x1B, 0xEC, 0x05, 0x48, 0x89, 0xF9, 0xE8, 0x5A, 0x21, 0x3F, 0xFB, 0x48, 0x8B, 0x06 };
// The one that the game's scripts make a bag with
static const unsigned char OUTFIT_MAKER_BYTES[] = {
    0x56, 0x57, 0x48, 0x83, 0xEC, 0x58, 0x83, 0x79, 0x10, 0x00, 0x48, 0x89, 0xCE, 0x78, 0x65, 0x48, 0x8D, 0x3D, 0xDA, 0x0B, 0xC5,
    0x06, 0x48, 0x89, 0xF9, 0xE8, 0x32, 0x12, 0x18, 0xFC, 0x48, 0x8B, 0x06, 0x4C, 0x8D, 0x44, 0x24, 0x40 };
enum { OBJECT_MAKER_AT = 0x4C129C0, OUTFIT_MAKER_AT = 0x3E838F0 };
#define BAG_MODEL 0xCC8B2EC5037E818DULL

static Native makeObject, makeOutfit;
static uint32_t makeWhat, makeWhere[3];  // the outfit, and the place as the bits of three floats
static int volatile makeLeft;  // steps until it no longer counts
static int makeAsked;  // the loop below has one to make
static char makeText[80];  // what the mod wrote, for the answer

static const char* hex(const char* at, uint64_t* out) {
    int digits = 0;
    *out = 0;
    for (; digits < 16; at++, digits++) {
        char c = *at;
        int v = c >= '0' && c <= '9' ? c - '0' : c >= 'A' && c <= 'F' ? c - 'A' + 10 : c >= 'a' && c <= 'f' ? c - 'a' + 10 : -1;
        if (v < 0) break;
        *out = *out << 4 | (uint64_t)v;
    }
    return digits ? at : 0;
}

static const char* handle(const char* at, Handle* out) {
    at = hex(at, &out->a);
    if (!at || *at != ':') return 0;
    return hex(at + 1, &out->b);
}

static char* write(char* to, uint64_t v) {
    for (int shift = 60; shift >= 0; shift -= 4) *to++ = "0123456789ABCDEF"[v >> shift & 15];
    return to;
}

// The mod writes a handle as ViceLua prints it: its first half, then its second
static int same(const Handle* x, const Handle* y) { return x->a == y->a && x->b == y->b; }

// "<car> <bag> <bag>...", or "" for none
static void onKeep(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    Handle car, bag;
    int n = 0, found = 0;
    keeping = 0;
    if (!json || *json != '"') return;
    const char* at = handle(json + 1, &car);
    if (!at) return;
    while (n < KEEPS && *at == ' ' && (at = handle(at + 1, &bag)) != 0) {
        keepBags[n] = bag;
        keepObjects[n] = find ? find(&bag) : 0;
        if (keepObjects[n]) found++;
        n++;
    }
    keepCar = car;
    keepLeft = KEEP_STEPS;
    keeping = n;
    if (n && !told) {
        told = 1;
        logLine(found == n ? "BagRoom: watching the bag in the player's hands" : "BagRoom: the bag in the player's hands isn't found");
    }
}

// Tells the mod that a bag was kept, and from what
static int kept(int i, const char* from, uint64_t place) {
    char text[80], *end = put(text, "\"");
    end = write(end, keepBags[i].a);
    *end++ = ':';
    end = write(end, keepBags[i].b);
    *end++ = ' ';
    end = put(end, from);
    if (place) end = write(end, place);
    end = put(end, "\"");
    *end = 0;
    return eventEmit("bagroom:kept", text);
}

static int watched(const Handle* thing) {
    int n = keepLeft > 0 ? keeping : 0;
    for (int i = 0; i < n; i++) if (same(thing, &keepBags[i])) return i;
    return -1;
}

static void onStore(const Handle* car, const Handle* thing, int how) {
    int i = watched(thing);
    if (i >= 0 && same(car, &keepCar) && kept(i, "store", 0)) return;
    store(car, thing, how);
}

static void onRemove(void* object, unsigned char how) {
    int n = object && keepLeft > 0 ? keeping : 0;
    for (int i = 0; i < n; i++)
        if (keepObjects[i] == object && kept(i, "remove ", (uint64_t)((const char*)__builtin_return_address(0) - removeCode + REMOVE_AT))) return;
    removeThing(object, how);
}

// Both of these empty the handle they are given, for the script to see that it is done
static void onDeleteEntity(Handle* thing, unsigned char how) {
    int i = watched(thing);
    if (i >= 0 && kept(i, "entity", 0)) { thing->a = thing->b = 0; return; }
    deleteEntity(thing, how);
}

static void onDeleteObject(Handle* thing) {
    int i = watched(thing);
    if (i >= 0 && kept(i, "object", 0)) { thing->a = thing->b = 0; return; }
    deleteObject(thing);
}

// The place `at` in the game's image
static const unsigned char* place(size_t at, const unsigned char* bytes, int size) {
    unsigned char there[64];
    size_t most = 0;
    const char* image = getGameImage(&most);
    if (!image || size > (int)sizeof there || at + sizeof there > most || !memRead(image + at, there, (size_t)size)) return 0;
    for (int i = 0; i < size; i++) if (there[i] != bytes[i]) return 0;
    return (const unsigned char*)image + at;
}

enum { REST_MS = 600 };  // each change of the game's code holds the game up for a moment
static int hook(size_t where, const unsigned char* bytes, int size, void* detour, void** original) {
    const unsigned char* at = place(where, bytes, size);
    if (!at || !hookInstall(self, (void*)at, detour, original, bytes, size)) return 0;
    scriptWait(REST_MS);
    return 1;
}

static void startKeeping(void) {
    const unsigned char* carriable = place(CARRIABLE_AT, CARRIABLE_BYTES, sizeof CARRIABLE_BYTES);
    if (carriable && carriable[sizeof CARRIABLE_BYTES] == 0xE8) {
        const unsigned char* call = carriable + sizeof CARRIABLE_BYTES;
        int32_t far = (int32_t)(call[1] | call[2] << 8 | call[3] << 16 | (uint32_t)call[4] << 24);
        find = (Find)(void*)(call + 5 + far);
    }
    removeCode = (const char*)place(REMOVE_AT, REMOVE_BYTES, sizeof REMOVE_BYTES);
    int on = eventSubscribe(self, "bagroom:keep", onKeep, 0) != 0;
    int stores = on && hook(STORE_AT, STORE_BYTES, sizeof STORE_BYTES, (void*)onStore, (void**)&store);
    int removes = on && find && hook(REMOVE_AT, REMOVE_BYTES, sizeof REMOVE_BYTES, (void*)onRemove, (void**)&removeThing);
    int deletes = on && hook(ENTITY_AT, ENTITY_BYTES, sizeof ENTITY_BYTES, (void*)onDeleteEntity, (void**)&deleteEntity)
        && hook(OBJECT_AT, OBJECT_BYTES, sizeof OBJECT_BYTES, (void*)onDeleteObject, (void**)&deleteObject);
    char line[128], *end = put(line, "BagRoom: keeping stowed bags: ");
    end = put(end, stores ? "storing on, " : "storing OFF, ");
    end = put(end, removes ? "removing on, " : "removing OFF, ");
    end = put(end, deletes ? "deleting on" : "deleting OFF");
    *end = 0;
    logLine(line);
}

// "<outfit> <x> <y> <z>", all in hex
static void onMake(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    uint64_t v[4];
    if (makeAsked || !json || *json != '"') return;
    const char* at = json;
    for (int i = 0; i < 4; i++) {
        at = hex(at + 1, &v[i]);
        if (!at || v[i] > 0xFFFFFFFFu || *at != (i < 3 ? ' ' : '"')) return;
    }
    makeWhat = (uint32_t)v[0];
    for (int i = 0; i < 3; i++) makeWhere[i] = (uint32_t)v[i + 1];
    if (!makeWhat) return;
    int n = 0;
    for (; json[n + 1] != '"'; n++) makeText[n] = json[n + 1];
    makeText[n] = 0;
    makeAsked = 1;
}

#define SET_VISIBLE 0x37B27ED0E86B4B03ULL
#define SET_COLLISION 0xF6BAC47309907DF6ULL
#define DELETE_ENTITY 0x42E65B68B32C7387ULL

static void call(uint64_t native, const uint64_t* cells, int count) {
    nativeInit(native);
    for (int i = 0; i < count; i++) nativePush64(cells[i]);
    nativeCall();
}

// Makes the bag that was asked for, out of sight and with nothing it can bump into
static void make(void) {
    union { uint32_t bits[4]; Place at; } where = {{makeWhere[0], makeWhere[1], makeWhere[2], 0}};
    Handle bag = {0, 0};
    makeLeft = MAKE_STEPS;
    int made = spawnObject(BAG_MODEL, where.at, &bag);
    makeLeft = 0;
    if (!made) bag.a = bag.b = 0;
    if (made) {
        const uint64_t hide[] = {bag.a, bag.b, 0}, through[] = {bag.a, bag.b, 0, 0, 0};
        call(SET_VISIBLE, hide, 3);
        call(SET_COLLISION, through, 5);
    }
    char text[128], *end = put(put(text, "\""), makeText);
    *end++ = ' ';
    end = write(end, bag.a);
    *end++ = ':';
    end = write(end, bag.b);
    end = put(end, "\"");
    *end = 0;
    makeAsked = 0;
    if (!eventEmit("bagroom:made", text) && made) {  // nobody hears of it, so nobody would ever take it away
        uint64_t held[] = {bag.a, bag.b};
        const uint64_t gone = (uint64_t)held;
        call(DELETE_ENTITY, &gone, 1);
    }
}

// The game's scripts call this one too, on several threads
static void onMakeObject(Call* call) {
    const uint64_t* a = call->args;
    if (makeLeft > 0 && (int32_t)call->count == 11 && a[0] == BAG_MODEL && a[1] == ((uint64_t)makeWhere[1] << 32 | makeWhere[0]) && (uint32_t)a[2] == makeWhere[2]) {
        uint64_t args[8] = {makeWhat, a[1], a[2], 0, 0, 1, a[9], a[10]};
        Call other = {args, call->result, (call->count & ~0xFFFFFFFFULL) | 8};
        makeLeft = 0;
        makeOutfit(&other);
        return;
    }
    makeObject(call);
}

static void startMaking(void) {
    makeOutfit = (Native)(void*)place(OUTFIT_MAKER_AT, OUTFIT_MAKER_BYTES, sizeof OUTFIT_MAKER_BYTES);
    int on = makeOutfit && hook(OBJECT_MAKER_AT, OBJECT_MAKER_BYTES, sizeof OBJECT_MAKER_BYTES, (void*)onMakeObject, (void**)&makeObject)
        && eventSubscribe(self, "bagroom:make", onMake, 0) != 0;
    logLine(on ? "BagRoom: making bags on" : "BagRoom: making bags OFF");
}

// The records of the game's scripts for these two natives
#define ADD_ITEM 0x89A26B655BE4EE2CULL  // (inventory, record) -> the number of the change, or 0
#define REMOVE_ITEM 0x57630A15EAAA0AC4ULL  // the same
static const uint64_t ADD_TYPE[8] = {0, 0, 0xD21B3990DF027728ULL}, REMOVE_TYPE[8] = {0, 0, 0x5C1D1191FBC36CF7ULL};
enum { REASON = 658337391, ITEMS = 8 };  // the reason the scripts give when the player gets a bag as an item

typedef struct { int add; uint32_t inventory; uint64_t a, b; uint32_t slot, item, count; char text[120]; } Change;
static Change changes[ITEMS];
static int changeFrom, changeCount;

// "add <inventory> <guid, first half> <second half> <slot> <item> <count>"
static void onItem(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    if (changeCount >= ITEMS || !json || *json != '"') return;
    Change* c = &changes[(changeFrom + changeCount) % ITEMS];
    const char* at = json + 1;
    c->add = *at == 'a';
    for (const char* word = c->add ? "add" : "remove"; *word; word++, at++) if (*at != *word) return;
    uint64_t v[6];
    for (int i = 0; i < 6; i++) {
        if (*at != ' ') return;
        at = hex(at + 1, &v[i]);
        if (!at || (i != 1 && i != 2 && v[i] > 0xFFFFFFFFu)) return;
    }
    if (*at != '"' || at - json >= (int)sizeof c->text || !v[4] || !v[5]) return;
    c->inventory = (uint32_t)v[0]; c->a = v[1]; c->b = v[2]; c->slot = (uint32_t)v[3]; c->item = (uint32_t)v[4]; c->count = (uint32_t)v[5];
    int n = 0;
    for (const char* from = json + 1; from < at; from++) c->text[n++] = *from;
    c->text[n] = 0;
    changeCount++;
}

static void copy64(unsigned char* to, uint64_t v) { for (int i = 0; i < 8; i++) to[i] = (unsigned char)(v >> 8 * i); }
static void copy32(unsigned char* to, uint32_t v) { for (int i = 0; i < 4; i++) to[i] = (unsigned char)(v >> 8 * i); }

static void change(void) {
    static __attribute__((aligned(16))) unsigned char record[96];
    Change* c = &changes[changeFrom];
    for (int i = 0; i < (int)sizeof record; i++) ((volatile unsigned char*)record)[i] = 0;
    copy64(record, (uint64_t)(c->add ? ADD_TYPE : REMOVE_TYPE));
    unsigned char* field = record + 8;  // the offsets are those of the scripts, which leave the type out
    copy32(field, REASON);
    if (c->add) {
        copy32(field + 0x1C, c->item); copy32(field + 0x20, c->count);
        copy64(field + 0x24, c->a); copy64(field + 0x2C, c->b);
        copy32(field + 0x34, c->slot); copy32(field + 0x38, 0xFFFFFFFFu);
    } else {
        copy32(field + 0x0C, c->item); copy64(field + 0x10, c->a); copy64(field + 0x18, c->b); copy32(field + 0x20, c->count);
    }
    nativeInit(c->add ? ADD_ITEM : REMOVE_ITEM);
    nativePush64((uint64_t)(int64_t)(int32_t)c->inventory);
    nativePush64((uint64_t)record);
    const uint64_t* result = nativeCall();
    char text[160], *end = put(put(text, "\""), c->text);
    *end++ = ' ';
    end = write(end, result ? (uint32_t)*result : 0);
    end = put(end, "\"");
    *end = 0;
    changeFrom = (changeFrom + 1) % ITEMS;
    changeCount--;
    eventEmit("bagroom:item-done", text);
}

// Whether the game's code for both reads the record as described
static int knowsRecords(void) {
    static const unsigned char ADDS[] = {0x48, 0xBA, 0x28, 0x77, 0x02, 0xDF, 0x90, 0x39, 0x1B, 0xD2, 0x48, 0x39, 0x51, 0x10};
    static const unsigned char REMOVES[] = {0x48, 0xB9, 0xF7, 0x6C, 0xC3, 0xFB, 0x91, 0x11, 0x1D, 0x5C, 0x48, 0x39, 0x4A, 0x10};
    return place(0x3EAE9EB, ADDS, sizeof ADDS) && place(0x3EA4A83, REMOVES, sizeof REMOVES);
}

static void startItems(void) {
    int on = knowsRecords() && eventSubscribe(self, "bagroom:item", onItem, 0) != 0;
    logLine(on ? "BagRoom: items on" : "BagRoom: items OFF");
}

#define REQUEST_MODEL 0x9DB903CF05D701C5ULL  // (model, bool)
enum { MODELS = 32, AT_ONCE = 2 };
static uint64_t models[MODELS];
static int modelCount, modelsAsked, tell = 1;  // tell: the mod has to hear that this can be done

// The number of a model in hex
static void onLoad(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    uint64_t model;
    if (!json || *json != '"') return;
    const char* end = hex(json + 1, &model);
    if (!end || *end != '"') return;
    if (!model) tell = 1;
    if (!model || modelCount >= MODELS) return;
    for (int i = 0; i < modelCount; i++) if (models[i] == model) return;
    models[modelCount++] = model;
}

static void load(void) {
    if (tell) tell = !eventEmit("bagroom:loads", "true");
    for (int i = 0; i < AT_ONCE && modelsAsked < modelCount; i++) {
        const uint64_t cells[] = {models[modelsAsked++], 0};
        call(REQUEST_MODEL, cells, 2);
    }
}

// What the native calls that the scripts make a text with
static const unsigned char TEXT_BYTES[] = {
    0x48, 0x83, 0xEC, 0x28, 0x4C, 0x89, 0x4C, 0x24, 0x20, 0x45, 0x31, 0xC9, 0xE8, 0x0F, 0x00, 0x00, 0x00, 0x90, 0x48, 0x83, 0xC4, 0x28, 0xC3 };
enum { TEXT_AT = 0x3758AE0, INT_KIND = (int)0x8000000B, ROW_LABEL = 0x6304C051, ROW_STEPS = 15 };
typedef void (*TextOf)(void* text, uint32_t zero, uint32_t label, void* values);
static TextOf textOf;
static uint32_t volatile rowLabel;  // the words for a line about a bag worth nothing
static int volatile rowLeft;  // steps until they no longer count
static int volatile rowUsed;  // 1: such a line was made, 2: the log says so

// The number of a label in hex, or 0 for the game's own words
static void onRow(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    uint64_t label;
    if (!json || *json != '"') return;
    const char* end = hex(json + 1, &label);
    if (!end || *end != '"' || label > 0xFFFFFFFFu) return;
    rowLeft = 0;
    rowLabel = (uint32_t)label;
    if (label) rowLeft = ROW_STEPS;
}

static int worthNothing(uint64_t array) {
    int32_t length = 0, apart = 0, kind = 0, value = 1;
    uint64_t second = 0, type = 0;
    return array && memRead((const char*)array + 8, &length, 4) && length == 2
        && memRead((const char*)array + 16, &apart, 4) && apart >= 8 && apart <= 64
        && memRead((const char*)array + 40 + apart, &second, 8) && second && memRead((const void*)second, &type, 8) && type
        && memRead((const char*)type + 28, &kind, 4) && kind == INT_KIND && memRead((const char*)second + 8, &value, 4) && value == 0;
}

static void onText(void* text, uint32_t zero, uint32_t label, void* values) {
    if (label == ROW_LABEL && rowLeft > 0 && worthNothing((uint64_t)values)) {
        label = rowLabel;
        if (!rowUsed) rowUsed = 1;
    }
    textOf(text, zero, label, values);
}

static void startRows(void) {
    int on = hook(TEXT_AT, TEXT_BYTES, sizeof TEXT_BYTES, (void*)onText, (void**)&textOf) && eventSubscribe(self, "bagroom:row", onRow, 0) != 0;
    if (on) { logLine("BagRoom: words at the trunk on"); return; }
    // What is there instead tells whether another mod has changed the place
    size_t most = 0;
    uint64_t there = 0;
    const char* image = getGameImage(&most);
    char line[80], *end = put(line, "BagRoom: words at the trunk OFF, there is ");
    if (image && TEXT_AT + sizeof there <= most) memRead(image + TEXT_AT, &there, sizeof there);
    end = write(end, there);
    *end = 0;
    logLine(line);
}

// The game's check whether a ped can use the button of a thing
static const unsigned char BUTTON_BYTES[] = {
    0x41, 0x57, 0x41, 0x56, 0x41, 0x55, 0x41, 0x54, 0x56, 0x57, 0x55, 0x53, 0x48, 0x81, 0xEC, 0xB8, 0x00, 0x00, 0x00, 0x48, 0x89, 0xD7,
    0x48, 0x8B, 0x12, 0x48, 0x89, 0xCE };
static const unsigned char TAKE_BYTES[] = {
    0x48, 0x83, 0xEC, 0x38, 0x48, 0x8B, 0x44, 0x24, 0x60, 0x83, 0xF9, 0x02, 0x75, 0x35, 0x48, 0x8B, 0x4C, 0x24, 0x78, 0x4C, 0x8B, 0x54,
    0x24, 0x70, 0x44, 0x8A, 0x5C, 0x24, 0x68 };
static const unsigned char THING_BYTES[] = {  // (a thing's button) -> the thing
    0x56, 0x48, 0x83, 0xEC, 0x20, 0x48, 0x89, 0xCE, 0x48, 0x81, 0xC1, 0x80, 0x09, 0x00, 0x00, 0xE8, 0x1C, 0x00, 0x00, 0x00, 0x48, 0x85, 0xC0 };
enum { BUTTON_AT = 0x191FEB0, TAKE_AT = 0x1BC8E40, THING_AT = 0x4FA45A0, KIND_AT = 0x988, TAKE_UP = 2, LOOSE_STEPS = 15 };
typedef int (*ButtonOf)(void* button, void** who);
typedef int (*TakeOf)(int kind, void* ped, void* thing, void* rules, int* more, uint64_t a, void* b, void* c);
typedef void* (*ThingOf)(void* button);
// What notes for a part of a thing why its button is faded
static const unsigned char FADE_BYTES[] = {
    0x8B, 0x81, 0x0C, 0x0D, 0x00, 0x00, 0xFF, 0xC8, 0x39, 0xD0, 0x72, 0x0A, 0x89, 0xD0, 0x44, 0x89, 0x84, 0x81, 0x10, 0x0D, 0x00, 0x00, 0xC3 };
enum { FADE_AT = 0x40BFF10 };
typedef void (*Fade)(void* buttons, uint32_t part, uint32_t reason);
static Fade fade;
static ButtonOf buttonOf;
static TakeOf takeOf;
static ThingOf thingOf;
static Handle looseBags[KEEPS];
static void* volatile looseObjects[KEEPS];
static void* volatile loosePed;
static int volatile looseCount, looseLeft;  // how many count, and for how many steps
static int volatile looseButton[KEEPS], looseTake[KEEPS], looseFade[KEEPS];  // what the game said last, 0 for nothing yet
static int looseTold[KEEPS][4];

// "<player> <bag> <bag>...", or "" for none
static void onLoose(const char* name, const char* json, void* ctx) {
    (void)name; (void)ctx;
    Handle ped, bag;
    int n = 0;
    looseCount = 0;
    const char* at = json && *json == '"' && find ? handle(json + 1, &ped) : 0;
    if (!at) { looseBags[0].a = looseBags[0].b = 0; return; }  // the next list begins anew
    loosePed = find(&ped);
    while (n < KEEPS && *at == ' ' && (at = handle(at + 1, &bag)) != 0) {
        if (!same(&bag, &looseBags[n])) {
            looseBags[n] = bag;
            looseButton[n] = looseTake[n] = looseFade[n] = 0;
            for (int i = 0; i < 4; i++) looseTold[n][i] = -1;
        }
        looseObjects[n++] = find(&bag);
    }
    for (int i = n; i < KEEPS; i++) looseBags[i].a = looseBags[i].b = 0;
    looseLeft = LOOSE_STEPS;
    looseCount = n;
}

static int loose(const void* ped, const void* thing) {
    int n = thing && ped && ped == loosePed && looseLeft > 0 ? looseCount : 0;
    for (int i = 0; i < n; i++) if (looseObjects[i] == thing) return i;
    return -1;
}

static int onTake(int kind, void* ped, void* thing, void* rules, int* more, uint64_t a, void* b, void* c) {
    int says = takeOf(kind, ped, thing, rules, more, a, b, c);
    int i = kind == TAKE_UP ? loose(ped, thing) : -1;
    if (i < 0) return says;
    looseTake[i] = says;
    if (says != 1 && more) *more = 0;  // as it leaves it for a thing it lets the ped take
    return 1;
}

static int onButton(void* button, void** who) {
    int says = buttonOf(button, who);
    if (looseCount > 0 && looseLeft > 0 && *who == loosePed && *(const int*)((const char*)button + KIND_AT) == TAKE_UP) {
        int i = loose(*who, thingOf(button));
        if (i >= 0) looseButton[i] = says;
    }
    return says;
}

static void onFade(void* buttons, uint32_t part, uint32_t reason) {
    if (part == TAKE_UP && reason != 1 && looseCount > 0 && looseLeft > 0) {
        const void* thing = (const void*)(*(const uint64_t*)((const char*)buttons + 8) & ~15ULL);
        for (int i = 0; thing && i < looseCount; i++) if (looseObjects[i] == thing) { looseFade[i] = (int)reason; return; }
    }
    fade(buttons, part, reason);
}

static void tellLoose(void) {
    for (int i = 0; i < looseCount; i++) {
        const int now[4] = {looseButton[i], looseTake[i], looseFade[i], looseObjects[i] && loosePed ? 1 : 0};
        int news = 0;
        for (int k = 0; k < 4; k++) news |= now[k] != looseTold[i][k];
        if (!news) continue;
        char text[128], *end = put(text, "\"");
        end = write(end, looseBags[i].a);
        *end++ = ':';
        end = write(end, looseBags[i].b);
        for (int k = 0; k < 4; k++) { *end++ = ' '; end = write(end, (uint32_t)now[k]); }
        end = put(end, "\"");
        *end = 0;
        if (eventEmit("bagroom:pick", text)) for (int k = 0; k < 4; k++) looseTold[i][k] = now[k];
    }
}

static void startButtons(void) {
    thingOf = (ThingOf)(void*)place(THING_AT, THING_BYTES, sizeof THING_BYTES);
    int on = find && thingOf && hook(TAKE_AT, TAKE_BYTES, sizeof TAKE_BYTES, (void*)onTake, (void**)&takeOf)
        && hook(BUTTON_AT, BUTTON_BYTES, sizeof BUTTON_BYTES, (void*)onButton, (void**)&buttonOf)
        && eventSubscribe(self, "bagroom:loose", onLoose, 0) != 0;
    int bright = find && hook(FADE_AT, FADE_BYTES, sizeof FADE_BYTES, (void*)onFade, (void**)&fade);
    logLine(on && bright ? "BagRoom: the button of loose bags on" : on ? "BagRoom: the button of loose bags on, but it can fade" : "BagRoom: the button of loose bags OFF");
}

static char* put(char* to, const char* text) { while (*text) *to++ = *text++; return to; }
static char* number(char* to, int value) {
    char digits[12];
    int n = 0;
    do digits[n++] = (char)('0' + value % 10); while ((value /= 10) > 0);
    while (n) *to++ = digits[--n];
    return to;
}

// Sets the room in every running script that uses the program
static int apply(int room, int* odd) {
    int set = 0, n = scriptList(ids, 0, THREADS);
    *odd = 0;
    if (n > THREADS) n = THREADS;
    for (int i = 0; i < n; i++) {
        char* statics = scriptStatics(ids[i], PROGRAM);
        if (!statics) continue;
        volatile int32_t* most = (volatile int32_t*)(statics + ROOM_AT);
        volatile int32_t* full = (volatile int32_t*)(statics + FULL_AT);
        if (*most < LEAST || *most > MOST_ROOM || *full != fullFrom(*most)) { ++*odd; continue; }
        if (*most != room) { *most = room; *full = fullFrom(room); }
        set++;
    }
    return set;
}

static void run(void) {
    int lastRoom = 0, lastSet = -1, lastOdd = -1;
    if (!eventSubscribe(self, "bagroom:set", onSet, 0)) logLine("BagRoom: can't hear the bag mod");
    int loads = eventSubscribe(self, "bagroom:load", onLoad, 0) != 0;
    logLine(loads ? "BagRoom: loading models on" : "BagRoom: loading models OFF");
    if (loads) load();
    startItems();
    startKeeping();
    startMaking();
    startRows();
    startButtons();
    for (;;) {
        if (keepLeft > 0) keepLeft--;
        if (makeLeft > 0) makeLeft--;
        if (rowLeft > 0) rowLeft--;
        if (looseLeft > 0) looseLeft--; else looseCount = 0;
        tellLoose();
        if (rowUsed == 1 && eventEmit("bagroom:row-used", "true")) rowUsed = 2;
        if (silent < PATIENCE) silent++; else wanted = GAME_ROOM;
        int odd, set = apply(wanted, &odd);
        if (wanted != lastRoom || set != lastSet || odd != lastOdd) {
            char line[128], *end = put(line, "BagRoom: a bag has ");
            end = number(end, wanted);
            end = put(end, " room, set in ");
            end = number(end, set);
            end = put(end, " scripts, not recognised in ");
            end = number(end, odd);
            *end = 0;
            logLine(line);
            lastRoom = wanted; lastSet = set; lastOdd = odd;
        }
        if (makeAsked) make();
        while (changeCount > 0) change();
        if (loads) load();
        scriptWait(STEP_MS);
    }
}

__declspec(dllexport) int __stdcall DllMain(Module module, unsigned long reason, void* reserved) {
    (void)reserved;
    if (reason == 1) { self = module; scriptRegister(module, run); }
    if (reason == 0) scriptUnregister(module);
    return 1;
}
