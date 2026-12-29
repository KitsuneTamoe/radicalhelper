script_name("WHWINTER ESP")
script_description("ESP for SAMP pickups/objects by model id list with GitHub auto-update")
script_author("ENCORE STUDIA | TG: @encorestudia")
script_version("1.3.0")
script_dependencies("imgui")

local imgui = require 'imgui'
local ffi = require 'ffi'
local bit = require 'bit'
local moonloader = require 'moonloader'
local json = require 'json'

local SCRIPT_VERSION = tostring(thisScript().version or "1.3.0")
local UPDATE_CHECK_URL = 'https://raw.githubusercontent.com/KitsuneTamoe/radicalhelper/refs/heads/main/listwhupdate.json'
local UPDATE_SCRIPT_URL = 'https://raw.githubusercontent.com/KitsuneTamoe/radicalhelper/refs/heads/main/WHWINTER.lua'
local CONTACT_TG = '@encorestudia'
local CONTACT_DS = ''
local CONTACT_AUTHOR = 'ENCORE STUDIA'

local VK_F8 = 0x77
local VK_ESCAPE = 0x1B
local MAX_OBJECTS = 1000
local MAX_PICKUPS = 4096
local OBJECT_POOL_SIZE = 0x1F44
local PICKUP_POOL_SIZE = 0x23004
local SCAN_INTERVAL = 0.25

local fontFlag = moonloader.font_flag

ffi.cdef[[
typedef struct ies_vec { float x, y, z; } ies_vec;

typedef struct ies_mbi {
    void* base_address;
    void* allocation_base;
    unsigned long allocation_protect;
    unsigned long region_size;
    unsigned long state;
    unsigned long protect;
    unsigned long type;
} ies_mbi;

unsigned long VirtualQuery(const void* address, ies_mbi* buffer, unsigned long length);

#pragma pack(push, 1)
typedef struct ies_object {
    unsigned char pad0[0x4E];
    int model;
    unsigned char pad1[0x0A];
    ies_vec pos;
} ies_object;

typedef struct ies_object_pool {
    int largest_id;
    int not_empty[1000];
    void* objects[1000];
} ies_object_pool;

typedef struct ies_pickup {
    int model;
    int type;
    ies_vec pos;
} ies_pickup;

typedef struct ies_pickup_pool {
    int count;
    unsigned int handle[4096];
    int id[4096];
    unsigned long timer[4096];
    unsigned char weapon[12288];
    ies_pickup objects[4096];
} ies_pickup_pool;
#pragma pack(pop)
]]

local layoutOk = ffi.sizeof('ies_object_pool') == OBJECT_POOL_SIZE
    and ffi.sizeof('ies_pickup_pool') == PICKUP_POOL_SIZE
    and ffi.offsetof('ies_object', 'model') == 0x4E
    and ffi.offsetof('ies_object', 'pos') == 0x5C
    and ffi.offsetof('ies_pickup_pool', 'objects') == 0xF004

local kernel32
pcall(function() kernel32 = ffi.load('kernel32') end)
local mbi = ffi.new('ies_mbi[1]')

local menu = imgui.ImBool(false)
local espEnabled = imgui.ImBool(true)
local scanObjectsOn = imgui.ImBool(true)
local scanPickupsOn = imgui.ImBool(true)
local SUGGESTED_IDS = '1030,1031,1033,1034,1035,15663'
local modelBuf = imgui.ImBuffer(256)
modelBuf.v = SUGGESTED_IDS
local modelInputActive = false
local espRadius = imgui.ImInt(300)
local showLines = imgui.ImBool(true)
local showDist = imgui.ImBool(true)
local lineWidth = imgui.ImInt(2)
local colorR = imgui.ImInt(255)
local colorG = imgui.ImInt(200)
local colorB = imgui.ImInt(0)

local snapshot = {}
local lastScan = -1000
local lastModelKey = nil
local lastRadius = -1
local lastWantObjects = nil
local lastWantPickups = nil
local espFont = nil
local fontTried = false

local status = {
    objectSource = nil,
    pickupSource = nil,
    activeObjects = 0,
    activePickups = 0,
    version = nil,
    lastError = nil,
}

local SAMP_VERSIONS = {
    [0x31DF13] = { name = '0.3.7-R1', netgame = 0x21A0F8, pools = 0x3CD, object_pool = 0x04, pickup_pool = 0x20 },
    [0xCC4D0] = { name = '0.3.7-R3', netgame = 0x26E8DC, pools = 0x3DE, object_pool = 0x14, pickup_pool = 0x10 },
    [0xCBC90] = { name = '0.3.7-R5', netgame = 0x26EB94, pools = 0x3DE, object_pool = 0x0C, pickup_pool = 0x08 },
}

local function toAddr(v)
    if v == nil then return nil end
    local t = type(v)
    if t == 'number' then
        if v < 0 then v = v + 0x100000000 end
        return v
    end
    if t == 'cdata' or t == 'userdata' then
        local ok, n = pcall(function() return tonumber(ffi.cast('uintptr_t', v)) end)
        if ok then return n end
    end
    return nil
end

local function isReadable(addr, size)
    addr = tonumber(addr)
    if not addr or addr < 0x10000 then return false end
    if not kernel32 then return true end
    local cur = addr
    local left = size or 4
    while left > 0 do
        local ok = kernel32.VirtualQuery(ffi.cast('const void*', cur), mbi, ffi.sizeof(mbi))
        if ok == 0 then return false end
        local m = mbi[0]
        if tonumber(m.state) ~= 0x1000 then return false end
        local prot = tonumber(m.protect)
        if bit.band(prot, 0x100) ~= 0 then return false end
        if bit.band(prot, 0xEE) == 0 then return false end
        local regionBase = tonumber(ffi.cast('uintptr_t', m.base_address))
        local regionSize = tonumber(m.region_size)
        if not regionBase or not regionSize or regionSize == 0 then return false end
        local regionEnd = regionBase + regionSize
        if regionEnd <= cur then return false end
        left = left - (regionEnd - cur)
        cur = regionEnd
    end
    return true
end

local sampVer, sampBase = nil, nil

local function getSampVersion()
    if sampVer then return sampVer, sampBase end
    local base = tonumber(getModuleHandle('samp.dll'))
    if not base or base < 0x10000 then return nil end
    if not isReadable(base, 0x40) then return nil end
    local e_lfanew = ffi.cast('int32_t*', base + 0x3C)[0]
    if e_lfanew <= 0 then return nil end
    local nt = base + e_lfanew
    if not isReadable(nt, 0x30) then return nil end
    local ep = tonumber(ffi.cast('uint32_t*', nt + 0x28)[0])
    local ver = ep and SAMP_VERSIONS[ep] or nil
    if not ver then return nil end
    sampVer, sampBase = ver, base
    return ver, base
end

local function resolveViaSamp(offset, size)
    local ver, base = getSampVersion()
    if not ver then return nil end
    local slot = base + ver.netgame
    if not isReadable(slot, 4) then return nil end
    local ng = tonumber(ffi.cast('uintptr_t', ffi.cast('void**', slot)[0]))
    if not ng or ng < 0x10000 or not isReadable(ng + ver.pools, 4) then return nil end
    local pools = tonumber(ffi.cast('uintptr_t', ffi.cast('void**', ng + ver.pools)[0]))
    if not pools or pools < 0x10000 or not isReadable(pools + offset, 4) then return nil end
    local pool = tonumber(ffi.cast('uintptr_t', ffi.cast('void**', pools + offset)[0]))
    if not pool or pool < 0x10000 or not isReadable(pool, size) then return nil end
    return pool
end

local objectPoolPtr, objectPoolSource = nil, nil
local pickupPoolPtr, pickupPoolSource = nil, nil

local function resolveObjectPool()
    if not layoutOk then return nil, nil end
    if type(sampGetObjectPoolPtr) == 'function' then
        local ok, p = pcall(sampGetObjectPoolPtr)
        if ok then
            local addr = toAddr(p)
            if addr and addr >= 0x10000 and isReadable(addr, OBJECT_POOL_SIZE) then
                return addr, 'MoonLoader API'
            end
        end
    end
    local ver = getSampVersion()
    if ver then
        local pool = resolveViaSamp(ver.object_pool, OBJECT_POOL_SIZE)
        if pool then return pool, 'samp.dll ' .. ver.name end
    end
    return nil, nil
end

local function resolvePickupPool()
    if not layoutOk then return nil, nil end
    if type(sampGetPickupPoolPtr) == 'function' then
        local ok, p = pcall(sampGetPickupPoolPtr)
        if ok then
            local addr = toAddr(p)
            if addr and addr >= 0x10000 and isReadable(addr, PICKUP_POOL_SIZE) then
                return addr, 'MoonLoader API'
            end
        end
    end
    local ver = getSampVersion()
    if ver then
        local pool = resolveViaSamp(ver.pickup_pool, PICKUP_POOL_SIZE)
        if pool then return pool, 'samp.dll ' .. ver.name end
    end
    return nil, nil
end

local function getObjectPool()
    if objectPoolPtr and isReadable(objectPoolPtr, OBJECT_POOL_SIZE) then
        return objectPoolPtr, objectPoolSource
    end
    objectPoolPtr, objectPoolSource = resolveObjectPool()
    return objectPoolPtr, objectPoolSource
end

local function getPickupPool()
    if pickupPoolPtr and isReadable(pickupPoolPtr, PICKUP_POOL_SIZE) then
        return pickupPoolPtr, pickupPoolSource
    end
    pickupPoolPtr, pickupPoolSource = resolvePickupPool()
    return pickupPoolPtr, pickupPoolSource
end

local function validCoords(x, y, z)
    return type(x) == 'number' and type(y) == 'number' and type(z) == 'number'
        and x == x and y == y and z == z
        and math.abs(x) < 20000 and math.abs(y) < 20000 and math.abs(z) < 3000
end

local function unpackCoords(ok, a, b, c, d)
    if not ok then return nil end
    local x, y, z
    if type(a) == 'boolean' then
        if not a then return nil end
        x, y, z = b, c, d
    else
        x, y, z = a, b, c
    end
    if type(x) == 'number' and type(y) == 'number' and type(z) == 'number' then
        return x, y, z
    end
    return nil
end

local function parseModels(text)
    local set = {}
    local all = false
    for tok in string.gmatch(tostring(text or ''), '[^,%s;]+') do
        if tok == 'all' or tok == '*' then
            all = true
        else
            local n = tonumber(tok)
            if n and n >= 1 and n <= 65535 then
                set[math.floor(n)] = true
            end
        end
    end
    return set, all
end

local function countSet(set)
    local n = 0
    for _ in pairs(set) do n = n + 1 end
    return n
end

local function scanObjectPool(ptr, filter, out, counts)
    local pool = ffi.cast('ies_object_pool*', ptr)
    local active = 0
    for id = 0, MAX_OBJECTS - 1 do
        if pool.not_empty[id] ~= 0 then
            active = active + 1
            local obj = pool.objects[id]
            if obj ~= nil then
                local addr = toAddr(obj)
                if addr and addr >= 0x10000 and isReadable(addr + 0x4E, 0x1A) then
                    local o = ffi.cast('ies_object*', obj)
                    local m = o.model
                    local x, y, z = tonumber(o.pos.x), tonumber(o.pos.y), tonumber(o.pos.z)
                    if m and m > 0 and validCoords(x, y, z) then
                        if counts then counts[m] = (counts[m] or 0) + 1 end
                        if filter and filter(m) then
                            out[#out + 1] = { x = x, y = y, z = z, model = m }
                        end
                    end
                end
            end
        end
    end
    return active
end

local function scanPickupPool(ptr, filter, out, counts)
    local pool = ffi.cast('ies_pickup_pool*', ptr)
    local active = 0
    for id = 0, MAX_PICKUPS - 1 do
        local p = pool.objects[id]
        local m = p.model
        if m and m > 0 then
            local x, y, z = tonumber(p.pos.x), tonumber(p.pos.y), tonumber(p.pos.z)
            if validCoords(x, y, z) then
                active = active + 1
                if counts then counts[m] = (counts[m] or 0) + 1 end
                if filter and filter(m) then
                    out[#out + 1] = { x = x, y = y, z = z, model = m, ptype = p.type }
                end
            end
        end
    end
    return active
end

local function collectHandlesAllObjects()
    if type(getAllObjects) ~= 'function' then return nil end
    local ok, t = pcall(getAllObjects)
    if ok and type(t) == 'table' then return t end
    return nil
end

local function collectHandlesSampIds()
    if type(sampGetObjectHandleBySampId) ~= 'function' then return nil end
    local list = {}
    for id = 0, MAX_OBJECTS - 1 do
        local ok, h = pcall(sampGetObjectHandleBySampId, id)
        if ok and h ~= nil and (type(h) ~= 'number' or h >= 0) then
            list[#list + 1] = h
        end
    end
    return list
end

local function collectHandlesSphere(px, py, pz, radius)
    if type(findAllRandomObjectsInSphere) ~= 'function' then return nil end
    local list = {}
    local findNext = false
    for i = 1, MAX_OBJECTS do
        local ok, res, h = pcall(findAllRandomObjectsInSphere, px, py, pz, radius, findNext)
        if not ok or not res then break end
        if h ~= nil then list[#list + 1] = h end
        findNext = true
    end
    return list
end

local function collectHandlesAllPickups()
    if type(getAllPickups) ~= 'function' then return nil end
    local ok, t = pcall(getAllPickups)
    if ok and type(t) == 'table' then return t end
    return nil
end

local function scanObjectHandles(handles, filter, out, counts, px, py, pz, radius)
    local r2 = radius and radius * radius or nil
    for _, h in pairs(handles) do
        local okM, m = pcall(getObjectModel, h)
        if okM and type(m) == 'number' and m > 0 then
            local x, y, z = unpackCoords(pcall(getObjectCoordinates, h))
            if x and validCoords(x, y, z) then
                local inside = true
                if r2 then
                    local dx, dy, dz = x - px, y - py, z - pz
                    inside = dx * dx + dy * dy + dz * dz <= r2
                end
                if inside then
                    if counts then counts[m] = (counts[m] or 0) + 1 end
                    if filter and filter(m) then
                        out[#out + 1] = { x = x, y = y, z = z, model = m }
                    end
                end
            end
        end
    end
end

local function scanPickupHandles(handles, filter, out, counts, px, py, pz, radius)
    local r2 = radius and radius * radius or nil
    for _, h in pairs(handles) do
        local okM, m = pcall(getPickupModel, h)
        if okM and type(m) == 'number' and m > 0 then
            local x, y, z = unpackCoords(pcall(getPickupCoordinates, h))
            if x and validCoords(x, y, z) then
                local inside = true
                if r2 then
                    local dx, dy, dz = x - px, y - py, z - pz
                    inside = dx * dx + dy * dy + dz * dz <= r2
                end
                if inside then
                    if counts then counts[m] = (counts[m] or 0) + 1 end
                    if filter and filter(m) then
                        out[#out + 1] = { x = x, y = y, z = z, model = m }
                    end
                end
            end
        end
    end
end

local function scanObjectsNow(filter, px, py, pz, radius, counts)
    local out = {}
    local ptr, src = getObjectPool()
    if ptr then
        local ok, active = pcall(scanObjectPool, ptr, filter, out, counts)
        if ok then
            status.objectSource = src
            status.activeObjects = active
            return out
        end
        status.objectSource = src .. ' (read error)'
    end
    if type(getObjectModel) == 'function' and type(getObjectCoordinates) == 'function' then
        local paths = {
            { name = 'getAllObjects', get = collectHandlesAllObjects },
            { name = 'sampGetObjectHandleBySampId', get = collectHandlesSampIds },
            { name = 'findAllRandomObjectsInSphere', get = function() return collectHandlesSphere(px, py, pz, radius) end },
        }
        for i = 1, #paths do
            local ok, used = pcall(function()
                local handles = paths[i].get()
                if not handles then return false end
                scanObjectHandles(handles, filter, out, counts, px, py, pz, radius)
                return true
            end)
            if ok and used then
                status.objectSource = paths[i].name
                status.activeObjects = -1
                return out
            end
        end
    end
    status.objectSource = nil
    status.activeObjects = 0
    return out
end

local function scanPickupsNow(filter, px, py, pz, radius, counts)
    local out = {}
    local ptr, src = getPickupPool()
    if ptr then
        local ok, active = pcall(scanPickupPool, ptr, filter, out, counts)
        if ok then
            status.pickupSource = src
            status.activePickups = active
            return out
        end
        status.pickupSource = src .. ' (read error)'
    end
    if type(getPickupModel) == 'function' and type(getPickupCoordinates) == 'function' then
        local handles = collectHandlesAllPickups()
        if handles then
            local ok = pcall(scanPickupHandles, handles, filter, out, counts, px, py, pz, radius)
            if ok then
                status.pickupSource = 'getAllPickups'
                status.activePickups = -1
                return out
            end
        end
    end
    status.pickupSource = nil
    status.activePickups = 0
    return out
end

local function doScan(filter, px, py, pz, radius)
    local out = {}
    if scanObjectsOn.v then
        local list = scanObjectsNow(filter, px, py, pz, radius, nil)
        for i = 1, #list do out[#out + 1] = list[i] end
    else
        status.objectSource = nil
        status.activeObjects = 0
    end
    if scanPickupsOn.v then
        local list = scanPickupsNow(filter, px, py, pz, radius, nil)
        for i = 1, #list do out[#out + 1] = list[i] end
    else
        status.pickupSource = nil
        status.activePickups = 0
    end
    local ver = getSampVersion()
    status.version = ver and ver.name or nil
    return out
end

local function argb(r, g, b, a)
    a = a or 255
    return a * 0x1000000 + r * 0x10000 + g * 0x100 + b
end

local function clampRay(cx, cy, x, y, xmin, ymin, xmax, ymax)
    local dx, dy = x - cx, y - cy
    local t = 1
    if dx > 0 then
        local v = (xmax - cx) / dx
        if v < t then t = v end
    elseif dx < 0 then
        local v = (xmin - cx) / dx
        if v < t then t = v end
    end
    if dy > 0 then
        local v = (ymax - cy) / dy
        if v < t then t = v end
    elseif dy < 0 then
        local v = (ymin - cy) / dy
        if v < t then t = v end
    end
    if t < 0 then t = 0 end
    return cx + dx * t, cy + dy * t
end

local function getCamera()
    if type(getActiveCameraCoordinates) ~= 'function' or type(getActiveCameraPointAt) ~= 'function' then return nil end
    local ok, cx, cy, cz = pcall(getActiveCameraCoordinates)
    if not ok or type(cx) ~= 'number' then return nil end
    local ok2, tx, ty, tz = pcall(getActiveCameraPointAt)
    if not ok2 or type(tx) ~= 'number' then return nil end
    return cx, cy, cz, tx, ty, tz
end

local function getFont()
    if espFont == nil and not fontTried then
        fontTried = true
        local flags = fontFlag and (fontFlag.BOLD + fontFlag.SHADOW) or 0
        local ok, f = pcall(renderCreateFont, 'Arial', 9, flags)
        if ok then espFont = f end
    end
    return espFont
end

local function drawEsp(px, py, pz)
    local modelKey = tostring(modelBuf.v or '')
    local radius = espRadius.v
    local now = os.clock()
    local wantObjects, wantPickups = scanObjectsOn.v, scanPickupsOn.v
    if modelKey ~= lastModelKey or radius ~= lastRadius or wantObjects ~= lastWantObjects or wantPickups ~= lastWantPickups or now - lastScan >= SCAN_INTERVAL then
        lastScan = now
        lastModelKey = modelKey
        lastRadius = radius
        lastWantObjects = wantObjects
        lastWantPickups = wantPickups
        local set, all = parseModels(modelKey)
        if all or countSet(set) > 0 then
            local filter
            if all then
                filter = function() return true end
            else
                filter = function(m) return set[m] == true end
            end
            snapshot = doScan(filter, px, py, pz, radius) or {}
        else
            snapshot = {}
        end
    end
    if #snapshot == 0 then return end

    local sw, sh = getScreenResolution()
    local originX, originY = sw * 0.5, sh
    local lineColor = argb(colorR.v, colorG.v, colorB.v, 255)
    local textColor = argb(255, 255, 255, 255)
    local width = lineWidth.v
    local font = getFont()
    local camX, camY, camZ, camTX, camTY, camTZ = getCamera()
    local showL, showD = showLines.v, showDist.v
    local measure = type(renderGetFontDrawTextLength) == 'function' and renderGetFontDrawTextLength or nil
    local r2 = radius * radius

    local vx, vy, vz
    if camX then
        vx, vy, vz = camTX - camX, camTY - camY, camTZ - camZ
    end

    for i = 1, #snapshot do
        local o = snapshot[i]
        local dx, dy, dz = o.x - px, o.y - py, o.z - pz
        local d2 = dx * dx + dy * dy + dz * dz
        if d2 <= r2 then
            local infront = true
            if vx then
                local len = vx * vx + vy * vy + vz * vz
                if len > 0.0001 then
                    infront = (o.x - camX) * vx + (o.y - camY) * vy + (o.z - camZ) * vz > 0
                end
            end
            if infront then
                local sx, sy = convert3DCoordsToScreen(o.x, o.y, o.z)
                if type(sx) == 'number' and type(sy) == 'number' then
                    local onScreen = sx >= 0 and sx <= sw and sy >= 0 and sy <= sh
                    if not onScreen and camX then
                        sx, sy = clampRay(sw * 0.5, sh * 0.5, sx, sy, 24, 24, sw - 24, sh - 24)
                        onScreen = true
                    end
                    if onScreen then
                        if showL then
                            renderDrawLine(originX, originY, sx, sy, width, lineColor)
                        end
                        if showD and font then
                            local dist = math.sqrt(d2)
                            local text = string.format('%d m #%d', math.floor(dist + 0.5), o.model)
                            local tw = measure and measure(font, text) or (#text * 6)
                            local tx = sx - tw * 0.5
                            if tx < 2 then tx = 2 elseif tx + tw > sw - 2 then tx = sw - tw - 2 end
                            local ty = sy - 16
                            if ty < 2 then ty = sy + 4 end
                            renderFontDrawText(font, text, tx, ty, textColor, true)
                        end
                    end
                end
            end
        end
    end
end

local function sendModelList(counts, tag, color)
    local items = {}
    for m, c in pairs(counts) do
        items[#items + 1] = { m = m, c = c }
    end
    table.sort(items, function(a, b) return a.c > b.c end)
    local prefix = '[ESP] ' .. tag .. ':'
    local line = prefix
    for i = 1, #items do
        local piece = ' ' .. items[i].m .. ' x' .. items[i].c .. ','
        if #line + #piece > 110 and line ~= prefix then
            sampAddChatMessage(line:sub(1, -2), color)
            line = prefix
        end
        line = line .. piece
    end
    if line ~= prefix then
        sampAddChatMessage(line:sub(1, -2), color)
    end
    return #items
end

function dumpNearbyModels()
    if not isPlayerPlaying(PLAYER_PED) then
        sampAddChatMessage('[ESP] player is not in game', 0xFF4444)
        return
    end
    local px, py, pz = getCharCoordinates(PLAYER_PED)
    if not px then return end
    local radius = espRadius.v
    local objCounts, pckCounts = {}, {}
    scanObjectsNow(nil, px, py, pz, radius, objCounts)
    scanPickupsNow(nil, px, py, pz, radius, pckCounts)
    local objKinds = sendModelList(objCounts, 'objects', 0x66CCFF)
    local pckKinds = sendModelList(pckCounts, 'pickups', 0xFFCC66)
    sampAddChatMessage('[ESP] ' .. radius .. 'm: objects kinds=' .. objKinds
        .. ' [' .. tostring(status.objectSource or 'no source') .. '], pickups kinds=' .. pckKinds
        .. ' [' .. tostring(status.pickupSource or 'no source') .. ']', 0x66CCFF)
end

function applyModelPreset(text)
    local cleaned = text or ''
    local _, all = parseModels(cleaned)
    if all then
        scanObjectsOn.v = true
    end
    scanPickupsOn.v = true
    modelBuf.v = cleaned
    lastModelKey = nil
end

local updateUi = {
    show = false,
    checking = false,
    downloading = false,
    version = nil,
    description = '',
    downloadUrl = nil,
    error = nil,
}

local function isUrlConfigured(url)
    if type(url) ~= 'string' or url == '' then return false end
    if not url:match('^https?://') then return false end
    if url:find('YOUR_GITHUB', 1, true) then return false end
    return true
end

local function parseVersionParts(version)
    local parts = {}
    local normalized = tostring(version or ''):gsub('^%s*[vV]', '')
    for num in normalized:gmatch('%d+') do
        parts[#parts + 1] = tonumber(num) or 0
    end
    return parts
end

local function compareVersions(a, b)
    local pa, pb = parseVersionParts(a), parseVersionParts(b)
    local count = math.max(#pa, #pb)
    for i = 1, count do
        local x, y = pa[i] or 0, pb[i] or 0
        if x < y then return -1 end
        if x > y then return 1 end
    end
    return 0
end

local function normalizeDescription(value)
    if type(value) == 'table' then
        local lines = {}
        for _, item in ipairs(value) do
            if type(item) == 'string' then
                lines[#lines + 1] = item
            elseif type(item) == 'table' and item.text then
                lines[#lines + 1] = tostring(item.text)
            end
        end
        return table.concat(lines, '\n')
    elseif type(value) == 'string' then
        return value
    end
    return ''
end

local function wrapLines(text, maxLen)
    local out = {}
    for rawLine in tostring(text or ''):gmatch('[^\r\n]+') do
        local line = rawLine:gsub('^%s+', ''):gsub('%s+$', '')
        if line ~= '' then
            local current = ''
            for word in line:gmatch('%S+') do
                if current == '' then
                    current = word
                elseif #current + 1 + #word <= maxLen then
                    current = current .. ' ' .. word
                else
                    out[#out + 1] = current
                    current = word
                end
            end
            if current ~= '' then out[#out + 1] = current end
        end
    end
    return out
end

local function downloadTextFile(url, path, timeoutSec)
    if doesFileExist(path) then
        os.remove(path)
    end
    local finished = false
    local downloaded = false
    local started = pcall(downloadUrlToFile, url, path, function(id, status)
        if status == moonloader.download_status.STATUS_ENDDOWNLOADDATA then
            downloaded = true
            finished = true
        elseif status == moonloader.download_status.STATUSEX_ENDDOWNLOAD
            or status == moonloader.download_status.STATUSEX_LOWRESOURCE then
            finished = true
        end
    end)
    if not started then
        return false, 'Не удалось начать загрузку'
    end
    local deadline = os.clock() + (timeoutSec or 20)
    while not finished and os.clock() < deadline do
        wait(100)
    end
    if not finished then
        return false, 'Превышено время ожидания загрузки'
    end
    if not downloaded or not doesFileExist(path) then
        return false, 'Ошибка загрузки файла'
    end
    local f = io.open(path, 'rb')
    if not f then
        return false, 'Не удалось открыть загруженный файл'
    end
    local content = f:read('*a')
    f:close()
    os.remove(path)
    if not content or content == '' then
        return false, 'Загруженный файл пустой'
    end
    return true, content
end

local function writeAll(target, data)
    local f, err = io.open(target, 'wb')
    if not f then return false, err end
    local ok, res, werr = pcall(f.write, f, data)
    f:close()
    if not ok then return false, res end
    if not res then return false, werr or 'write failed' end
    return true
end

local function replaceScriptFile(content)
    local path = thisScript().path
    if not path or path == '' then
        return false, 'script path unknown'
    end
    local oldContent = nil
    local oldFile = io.open(path, 'rb')
    if oldFile then
        oldContent = oldFile:read('*a')
        oldFile:close()
    end
    local tmpPath = path .. '.new'
    local ok, err = writeAll(tmpPath, content)
    if not ok then
        return false, tostring(err)
    end
    if oldContent then
        writeAll(path .. '.bak', oldContent)
    end
    os.remove(path)
    local renamed, renameErr = os.rename(tmpPath, path)
    if not renamed then
        local writeOk, writeErr = writeAll(path, content)
        os.remove(tmpPath)
        if writeOk then return true end
        if oldContent then writeAll(path, oldContent) end
        return false, tostring(writeErr or renameErr)
    end
    return true
end

local function beginUpdateDownload()
    if updateUi.downloading then return end
    if not isUrlConfigured(updateUi.downloadUrl) then
        updateUi.error = 'не настроена ссылка download_url (замените YOUR_GITHUB_USER/YOUR_REPO)'
        return
    end
    updateUi.downloading = true
    updateUi.error = nil
    local targetVersion = updateUi.version
    lua_thread.create(function()
        local tmpPath = getWorkingDirectory() .. '/WHWINTER_update_download.lua'
        local ok, contentOrErr = downloadTextFile(updateUi.downloadUrl, tmpPath, 30)
        if ok then
            local content = contentOrErr
            local fileVersion = content:match("script_version%s*%(%s*[\34\39]([^\34\39]+)[\34\39]%s*%)")
            if not content:find('WHWINTER', 1, true) then
                ok = false
                contentOrErr = 'загруженный файл не является скриптом WHWINTER'
            elseif not fileVersion then
                ok = false
                contentOrErr = 'в загруженном скрипте не найдена script_version'
            elseif targetVersion and compareVersions(fileVersion, targetVersion) ~= 0 then
                ok = false
                contentOrErr = 'версия в файле (' .. tostring(fileVersion) .. ') не совпадает с listwhupdate.json (' .. tostring(targetVersion) .. ')'
            end
        end
        if ok then
            local replaced, replaceErr = replaceScriptFile(contentOrErr)
            if replaced then
                updateUi.downloading = false
                updateUi.show = false
                updateUi.error = nil
                sampAddChatMessage('[ESP] Update installed. Reloading script...', 0x00FF66)
                wait(500)
                local reloaded, reloadErr = pcall(function()
                    thisScript():reload()
                end)
                if not reloaded then
                    print('[WHWINTER] reload failed: ' .. tostring(reloadErr))
                end
                return
            end
            ok = false
            contentOrErr = tostring(replaceErr)
        end
        updateUi.downloading = false
        updateUi.error = tostring(contentOrErr)
    end)
end

local function checkForUpdates()
    if updateUi.checking or updateUi.show or updateUi.downloading then return end
    if not isUrlConfigured(UPDATE_CHECK_URL) then
        print('[WHWINTER] update URL is not configured')
        return
    end
    updateUi.checking = true
    local tmpPath = getWorkingDirectory() .. '/listwhupdate_check.json'
    local ok, contentOrErr = downloadTextFile(UPDATE_CHECK_URL, tmpPath, 15)
    updateUi.checking = false
    if not ok then
        print('[WHWINTER] update check failed: ' .. tostring(contentOrErr))
        return
    end
    local text = tostring(contentOrErr):gsub('^\239\187\191', '')
    local decodeOk, info = pcall(json.decode, text)
    if not decodeOk or type(info) ~= 'table' then
        print('[WHWINTER] update json parse failed: ' .. tostring(info))
        return
    end
    local remoteVersion = tostring(info.version or '')
    if remoteVersion == '' then
        print('[WHWINTER] update json has no version')
        return
    end
    if compareVersions(remoteVersion, SCRIPT_VERSION) > 0 then
        updateUi.version = remoteVersion
        updateUi.description = normalizeDescription(info.description or info.changelog or info.changes or info.whats_new)
        local dl = info.download_url or info.update_url or info.script_url
        if isUrlConfigured(dl) then
            updateUi.downloadUrl = dl
        else
            updateUi.downloadUrl = UPDATE_SCRIPT_URL
        end
        updateUi.error = nil
        updateUi.downloading = false
        updateUi.show = true
        print('[WHWINTER] update available: ' .. remoteVersion .. ' (current ' .. SCRIPT_VERSION .. ')')
    else
        print('[WHWINTER] up to date: ' .. SCRIPT_VERSION)
    end
end

local function drawMainMenu()
    local sw, sh = getScreenResolution()
    imgui.SetNextWindowPos(imgui.ImVec2(sw / 2, sh / 2), imgui.Cond.FirstUseEver, imgui.ImVec2(0.5, 0.5))
    imgui.Begin('WHWINTER ESP', menu)
    imgui.Separator()
    imgui.Checkbox('Enable ESP', espEnabled)
    imgui.Text('Model IDs (comma separated, or all):')
    imgui.PushItemWidth(260)
    imgui.InputText('##model_ids', modelBuf)
    modelInputActive = imgui.IsItemActive()
    imgui.PopItemWidth()
    if imgui.Button('Use ' .. SUGGESTED_IDS) then
        modelBuf.v = SUGGESTED_IDS
        scanObjectsOn.v = true
        scanPickupsOn.v = true
        lastModelKey = nil
    end
    imgui.SameLine()
    if imgui.Button('Clear') then
        modelBuf.v = ''
        lastModelKey = nil
    end
    imgui.PushItemWidth(170)
    imgui.SliderInt('Radius (m)', espRadius, 10, 1000)
    imgui.PopItemWidth()
    imgui.Checkbox('Scan objects', scanObjectsOn)
    imgui.Checkbox('Scan pickups', scanPickupsOn)
    imgui.Checkbox('Snap lines', showLines)
    imgui.Checkbox('Distance text', showDist)
    imgui.PushItemWidth(170)
    imgui.SliderInt('Line width', lineWidth, 1, 6)
    imgui.SliderInt('Color R', colorR, 0, 255)
    imgui.SliderInt('Color G', colorG, 0, 255)
    imgui.SliderInt('Color B', colorB, 0, 255)
    imgui.PopItemWidth()
    imgui.Separator()
    local set, all = parseModels(modelBuf.v)
    imgui.Text('Targets: ' .. (all and 'all' or tostring(countSet(set))))
    imgui.Text('Found: ' .. tostring(#snapshot))
    if status.activeObjects > 0 then
        imgui.Text('Objects: ' .. tostring(status.objectSource) .. ' [' .. status.activeObjects .. ']')
    else
        imgui.Text('Objects: ' .. tostring(status.objectSource or 'no source'))
    end
    if status.activePickups > 0 then
        imgui.Text('Pickups: ' .. tostring(status.pickupSource) .. ' [' .. status.activePickups .. ']')
    else
        imgui.Text('Pickups: ' .. tostring(status.pickupSource or 'no source'))
    end
    imgui.Text('SAMP: ' .. tostring(status.version or 'unknown'))
    if status.lastError then
        imgui.Text('Error: ' .. status.lastError)
    end
    if imgui.Button('Dump nearby models to chat', imgui.ImVec2(0, 0)) then
        local ok, err = pcall(dumpNearbyModels)
        if not ok then status.lastError = tostring(err) end
    end
    imgui.Text('F8 - menu, /items <ids> - set models')
    imgui.Separator()
    imgui.Text('Version: ' .. SCRIPT_VERSION .. ' | Author: ' .. CONTACT_AUTHOR)
    imgui.Text('Telegram: ' .. CONTACT_TG)
    if CONTACT_DS ~= '' then
        imgui.Text('Discord: ' .. CONTACT_DS)
    end
    imgui.End()
end

local function drawUpdateWindow()
    if not updateUi.show then return end
    local sw, sh = getScreenResolution()
    imgui.SetNextWindowPos(imgui.ImVec2(sw / 2, sh / 2), imgui.Cond.Always, imgui.ImVec2(0.5, 0.5))
    imgui.Begin('WHWINTER ESP - Обновление##whwinter_update', nil, imgui.WindowFlags.NoCollapse + imgui.WindowFlags.AlwaysAutoResize)
    imgui.Text('Доступна новая версия: ' .. tostring(updateUi.version))
    imgui.Text('Текущая версия: ' .. SCRIPT_VERSION)
    imgui.Separator()
    imgui.Text('Что нового:')
    local description = updateUi.description
    if description == '' then
        description = 'Описание изменений не указано.'
    end
    for _, line in ipairs(wrapLines(description, 72)) do
        imgui.Text('  ' .. line)
    end
    if not updateUi.downloading and updateUi.error then
        imgui.Spacing()
        imgui.TextColored(imgui.ImVec4(1.0, 0.35, 0.35, 1.0), 'Ошибка: ' .. updateUi.error)
    end
    imgui.Separator()
    if updateUi.downloading then
        imgui.Text('Скачивание обновления... Подождите.')
    else
        if imgui.Button('Обновить', imgui.ImVec2(250, 30)) then
            beginUpdateDownload()
        end
        imgui.SameLine()
        if imgui.Button('Позже', imgui.ImVec2(250, 30)) then
            updateUi.show = false
            updateUi.error = nil
        end
    end
    imgui.Separator()
    imgui.Text('Автор: ' .. CONTACT_AUTHOR)
    imgui.Text('Telegram: ' .. CONTACT_TG)
    if CONTACT_DS ~= '' then
        imgui.Text('Discord: ' .. CONTACT_DS)
    end
    imgui.End()
end

function imgui.OnDrawFrame()
    if menu.v then
        drawMainMenu()
    else
        modelInputActive = false
    end
    if updateUi.show then
        drawUpdateWindow()
    end
end

function toggleItemEspMenu()
    menu.v = not menu.v
end

function onItemsCommand(arg)
    if arg == nil or arg == '' then
        toggleItemEspMenu()
        return
    end
    local cleaned = tostring(arg):gsub('%s+', '')
    local set, all = parseModels(cleaned)
    if not all and countSet(set) == 0 then
        sampAddChatMessage('[ESP] usage: /items 1234 or /items 1234,5678 or /items all', 0xFFCC66)
        return
    end
    applyModelPreset(cleaned)
    sampAddChatMessage('[ESP] models set to: ' .. cleaned, 0x66CCFF)
end

function main()
    if not isSampLoaded() then return end
    while not isSampAvailable() do wait(100) end

    sampRegisterChatCommand('items', onItemsCommand)
    sampRegisterChatCommand('itemesp', onItemsCommand)
    sampAddChatMessage('[ESP] WHWINTER loaded. F8 = menu, /items <ids> = set model ids.', 0x00FF66)

    lua_thread.create(function()
        wait(1500)
        checkForUpdates()
    end)

    while true do
        wait(0)
        local needImgui = menu.v or updateUi.show
        if imgui.Process ~= needImgui then
            imgui.Process = needImgui
        end
        if not menu.v then
            modelInputActive = false
        end

        if isKeyJustPressed(VK_F8) and not modelInputActive and not sampIsChatInputActive() and not sampIsDialogActive() and not isPauseMenuActive() and not isSampfuncsConsoleActive() then
            toggleItemEspMenu()
        end
        if menu.v and isKeyJustPressed(VK_ESCAPE) and not modelInputActive and not sampIsChatInputActive() and not sampIsDialogActive() and not isPauseMenuActive() and not isSampfuncsConsoleActive() then
            menu.v = false
        end

        if espEnabled.v and isPlayerPlaying(PLAYER_PED) then
            local px, py, pz = getCharCoordinates(PLAYER_PED)
            if px then
                local ok, err = pcall(drawEsp, px, py, pz)
                if ok then
                    status.lastError = nil
                else
                    status.lastError = tostring(err)
                end
            end
        end
    end
end
