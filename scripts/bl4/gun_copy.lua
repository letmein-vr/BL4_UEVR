-- A second mesh of a gun WITH ITS FITTED PARTS (Borderlands 4, 2026-12-22), for magazines lying on the floor.
--
-- A gun is one Gearbox gestalt mesh: the rig (GestaltSkeletalMesh) holds every part, the component's GestaltData
-- (SkinnedMeshComponent, struct GestaltDataContainer) says which are drawn. A component made from Lua has
-- bUsingDefaultParts = true and draws the rig's default parts (a drum magazine on a box-magazine gun). Copying only the
-- reflected arrays did not change that (2026-11-23): the draw ranges themselves are in an UNREFLECTED array behind them.
-- Layout (MCP 2026-12-22):
--   +0    LODModelData (reflected): per LOD the sections { NumFragments, IndirectArgsOffset }
--   +64   ReferencePoseBounds (56 bytes)
--   +120  bUsingDefaultParts
--   +128  resource array: vtable, then at +136 the TArray (data, count, max) of indexed indirect draw arguments. One
--         20-byte element per draw { index count, instances, first index, base vertex, first instance }; the count is
--         the fragments of all sections of all LODs (SK_MAL_SM: 3 LODs x 11 = 33), so ANY number is normal.
-- With LODModelData + the resource array of the real gun and bUsingDefaultParts = false, a PoseableMeshComponent draws
-- the gun's own parts (confirmed in game: same parts), and keeps drawing them after the arrays are taken away again:
-- they are only read when the render state is made.
--
-- So the copy BORROWS the gun's arrays for a few frames (link: headers copied, shown -> new render state) and gives them
-- back (unlink: headers zeroed, default flag back on). It never owns them: a copy that is destroyed while linked would
-- free the gun's memory, so every way out (destroy, script reset, level change) unlinks first. After the unlink nothing
-- may re-make the render state (visibility, materials): the copy would turn into the default parts. Moving, attaching
-- and bone writes are fine.

local uevrUtils = require('libs/uevr_utils')

local M = {}

local OFF_LOD_MODELS = 0
local OFF_BOUNDS = 64
local BOUNDS_DOUBLES = 7      -- origin, extent, radius
local OFF_DEFAULT_PARTS = 120
local OFF_RESOURCE = 128       -- vtable
local OFF_ARGS = 136           -- TArray<draw arguments>
local CONTAINER_SIZE = 168
local LINK_FRAMES = 5

M.log = nil                    -- function(text), set by the caller: rare events only

local linked = {}              -- { comp, frames }
local layoutError = nil

local function log(s) if M.log ~= nil then M.log(s) end end

local function exists(obj)
    if obj == nil then return false end
    local ok, r = pcall(function() return UEVR_UObjectHook.exists(obj) end)
    return ok and r == true
end

-- offset of GestaltData in the component (from the game's own reflection, so an engine update moves it with us)
local function containerOffset(comp)
    local p = comp:get_class():find_property("GestaltData")
    if p == nil then return nil end
    return p:get_offset()
end

local function readArray(comp, off)
    local counts = comp:read_qword(off + 8)
    return comp:read_qword(off), counts & 0xFFFFFFFF, (counts >> 32) & 0xFFFFFFFF
end

-- The unreflected part is checked before it is used. nil = fine, else the reason (the caller falls back).
-- gun side: may differ per gun, so a failure only counts for this one
local function checkGun(gun, gOff)
    if gun:read_qword(gOff + OFF_RESOURCE) == 0 then return "no resource array" end
    local data, n, max = readArray(gun, gOff + OFF_ARGS)
    if data == 0 or n == 0 or n > max or n > 4096 then return string.format("draw arguments: %d / %d", n, max) end
    local lods, nLod, maxLod = readArray(gun, gOff + OFF_LOD_MODELS)
    if lods == 0 or nLod == 0 or nLod > maxLod or nLod > 16 then return string.format("LOD models: %d / %d", nLod, maxLod) end
    if (gun:read_byte(gOff + OFF_DEFAULT_PARTS) & 1) ~= 0 then return "the gun draws default parts" end
    return nil
end

-- copy side: both carry the same resource vtable and a fresh copy has no parts. Anything else = the game changed its layout
local function checkCopy(gun, comp, gOff, cOff)
    if gun:read_qword(gOff + OFF_RESOURCE) ~= comp:read_qword(cOff + OFF_RESOURCE) then return "resource array not where expected" end
    local _, own = readArray(comp, cOff + OFF_ARGS)
    local _, ownLods = readArray(comp, cOff + OFF_LOD_MODELS)
    if own ~= 0 or ownLods ~= 0 then return "the new component has its own parts" end
    return nil
end

local function unlink(comp)
    local off = containerOffset(comp)
    for i = 0, 1 do
        comp:write_qword(off + OFF_ARGS + i * 8, 0)
        comp:write_qword(off + OFF_LOD_MODELS + i * 8, 0)
    end
    comp:write_byte(off + OFF_DEFAULT_PARTS, 1)
end

-- A hidden copy of the gun in its current pose, on its own helper actor. nil + reason if it cannot be made.
function M.create(gun)
    if layoutError ~= nil then return nil, layoutError end
    local comp = nil
    local ok, err = pcall(function()
        local gOff = containerOffset(gun)
        if gOff == nil then error("no GestaltData") end
        local badGun = checkGun(gun, gOff)
        if badGun ~= nil then error(badGun) end
        comp = uevrUtils.create_component_of_class("Class /Script/Engine.PoseableMeshComponent", true, nil, false, nil, "bl4_gun_copy")
        if comp == nil then error("component not created") end
        comp:SetVisibility(false, true)
        comp:SetCollisionEnabled(0)
        comp:SetSkinnedAssetAndUpdate(gun.SkeletalMesh, false)
        comp:CopyPoseFromSkeletalComponent(gun)
        for i = 0, gun:GetNumMaterials() - 1 do comp:SetMaterial(i, gun:GetMaterial(i)) end
        local cOff = containerOffset(comp)
        if cOff == nil then error("no GestaltData in the copy") end
        local bad = checkCopy(gun, comp, gOff, cOff)
        if bad ~= nil then
            layoutError = "gestalt layout: " .. bad
            error(layoutError)
        end
    end)
    if not ok then
        if comp ~= nil then pcall(function() uevrUtils.destroyComponent(comp, true, false) end) end
        return nil, tostring(err)
    end
    return comp
end

-- Shows the copy with the gun's parts (from the next frame on).
function M.show(comp, gun)
    local ok, err = pcall(function()
        local gOff, cOff = containerOffset(gun), containerOffset(comp)
        local bad = checkGun(gun, gOff) or checkCopy(gun, comp, gOff, cOff)
        if bad ~= nil then error(bad) end
        -- (as doubles: a negative double read as a qword does not fit a Lua integer)
        for i = 0, BOUNDS_DOUBLES - 1 do
            comp:write_double(cOff + OFF_BOUNDS + i * 8, gun:read_double(gOff + OFF_BOUNDS + i * 8))
        end
        linked[#linked + 1] = { comp = comp, frames = LINK_FRAMES } -- first: whatever fails below gets unlinked
        for i = 0, 1 do
            comp:write_qword(cOff + OFF_LOD_MODELS + i * 8, gun:read_qword(gOff + OFF_LOD_MODELS + i * 8))
            comp:write_qword(cOff + OFF_ARGS + i * 8, gun:read_qword(gOff + OFF_ARGS + i * 8))
        end
        comp:write_byte(cOff + OFF_DEFAULT_PARTS, 0)
        comp:SetVisibility(true, true)
    end)
    return ok, err ~= nil and tostring(err) or nil
end

local function unlinkEntry(i)
    local e = table.remove(linked, i)
    if e == nil then return end
    local ok, err = pcall(unlink, e.comp)
    if not ok then log("gun copy: unlink failed: " .. tostring(err)) end
end

-- once per engine tick
function M.tick()
    for i = #linked, 1, -1 do
        linked[i].frames = linked[i].frames - 1
        if linked[i].frames <= 0 then unlinkEntry(i) end
    end
end

function M.unlinkAll()
    for i = #linked, 1, -1 do unlinkEntry(i) end
end

function M.destroy(comp)
    if comp == nil then return end
    for i = #linked, 1, -1 do
        if linked[i].comp == comp then unlinkEntry(i) end
    end
    if exists(comp) then pcall(function() uevrUtils.destroyComponent(comp, true, false) end) end
end

return M
