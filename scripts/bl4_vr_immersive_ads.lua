-- Gun at the eye (Borderlands 4, 2026-12-22): two options that share one test.
--   * Immersive ADS (bl4_ads_immersive): any gun brought up to the eye aims down its sights - the left trigger is held
--     for the player until the gun leaves the eye.
--   * PiP scope at the eye (bl4_pip_at_eye, read by bl4_vr_pip_scope.lua through _G.bl4GunAtEye): the scope picture also
--     shows without the left trigger.
--
-- The test: every gun carries the point where the flat game puts the camera when aiming - "ScopeSocket" with a scope
-- fitted, "EyeSocket" with iron sights (gestalt-resolved; MCP 2026-12-22, 9 guns: X -9..-30, Y 0, Z 10..16 in gun space,
-- the axis runs along the gun's +X). At the eye = one of the two eyes is close to that sight line, not too far behind (or
-- in front of) that point, and the head looks along the barrel. A socket a gun does not have comes back as the origin.
-- It must hold for a moment before it counts, and lets go later and further out than it started, so recoil and small
-- movements do not flicker the aim.

local uevrUtils = require('libs/uevr_utils')
local configui = require('libs/configui')
local controllers = require('libs/controllers')

local HALF_IPD = 3.2           -- cm: the HMD position is between the eyes
local FRONT_CM = 20.0          -- cm: the eye may be this far in front of the game's eye point
local LOOK_IN, LOOK_OUT = 0.90, 0.80 -- cos of the angle between the look direction and the barrel (26 / 37 deg)
local EXIT_SIDE_CM, EXIT_BACK_CM = 3.0, 8.0 -- extra room before it lets go
local ENTER_S, EXIT_S = 0.10, 0.25
local SOCKET_REFRESH_S = 0.5

_G.BL4_SECTIONS = _G.BL4_SECTIONS or {}
table.insert(_G.BL4_SECTIONS, { order = 2.2, label = "Gun at the Eye", layout = {
	{ widgetType = "checkbox", id = "bl4_ads_immersive", label = "Immersive ADS: bring any gun to your eye to aim down its sights (no left trigger needed)", initialValue = true },
	{ widgetType = "checkbox", id = "bl4_pip_at_eye", label = "Scopes also show their picture when held to your eye (without the left trigger)", initialValue = true },
	{ widgetType = "slider_float", id = "bl4_eye_back", label = "Distance: how far from the eye the gun may be (cm, higher = starts sooner)", initialValue = 11.2, range = { 5.0, 60.0 } },
	{ widgetType = "slider_float", id = "bl4_eye_side", label = "Precision: how far off the sight line the eye may be (cm)", initialValue = 4.5, range = { 1.5, 12.0 } },
	{ widgetType = "text", id = "bl4_eye_status", label = "Gun at the eye: -" },
}})

local function on(id) return configui.getValue(id) == true end

local function cfgNum(id, default)
	local v = configui.getValue(id)
	return type(v) == "number" and v or default
end

local loggedErrors = {}
local function logError(text)
	if loggedErrors[text] then return end
	loggedErrors[text] = true
	pcall(function() uevr.params.functions.log_error("[bl4 eye] " .. text) end)
end

local atEye = false            -- the gun is at the eye (both options read this)
local aiming = false           -- the left trigger is held for the player
local changeSince = nil
local nextStatus = 0

-- unit axes of a UE rotator: forward (X), right (Y), up (Z)
local function axes(r)
	local p, y, l = math.rad(r.Pitch), math.rad(r.Yaw), math.rad(r.Roll)
	local cp, sp, cy, sy, cr, sr = math.cos(p), math.sin(p), math.cos(y), math.sin(y), math.cos(l), math.sin(l)
	return { X = cp * cy, Y = cp * sy, Z = sp },
		{ X = sr * sp * cy - cr * sy, Y = sr * sp * sy + cr * cy, Z = -sr * cp },
		{ X = -(cr * sp * cy + sr * sy), Y = cy * sr - cr * sp * sy, Z = cr * cp }
end

local function dot(a, b) return a.X * b.X + a.Y * b.Y + a.Z * b.Z end

-- the gun's eye points (gun space)
local eyePoints = { mesh = nil, at = 0, list = {} }
local socketNames = nil
local function eyePointsOf(mesh, now)
	local address = mesh:get_address()
	if eyePoints.mesh == address and now < eyePoints.at then return eyePoints.list end
	if socketNames == nil then
		socketNames = { uevrUtils.fname_from_string("ScopeSocket"), uevrUtils.fname_from_string("EyeSocket") }
	end
	local list = {}
	for _, name in ipairs(socketNames) do
		if mesh:DoesSocketExist(name) == true then
			local t = mesh:GetSocketTransform(name, 2).Translation -- RTS_Component
			local p = { X = t.X, Y = t.Y, Z = t.Z }
			if dot(p, p) > 9.0 then list[#list + 1] = p end
		end
	end
	eyePoints.mesh, eyePoints.at, eyePoints.list = address, now + SOCKET_REFRESH_S, list
	return list
end

-- best eye: distance off the sight line, distance behind the eye point (negative = in front), look alignment
local function measure(now)
	local pawn = _G.bl4 ~= nil and _G.bl4.getPlayerCharacter() or nil
	local weapon = pawn ~= nil and _G.bl4.getHeldWeapon(pawn) or nil
	local mesh = weapon ~= nil and _G.bl4.getFirstPersonWeaponMesh(weapon) or nil
	if mesh == nil then return nil end
	local head, headRot = controllers.getControllerLocation(2), controllers.getControllerRotation(2)
	if head == nil or headRot == nil then return nil end
	local points = eyePointsOf(mesh, now)
	if #points == 0 then return nil end
	local gun = mesh:K2_GetComponentLocation()
	local gx, gy, gz = axes(mesh:K2_GetComponentRotation())
	local hx, hy = axes(headRot)
	local side, back = nil, nil
	for _, eye in ipairs({ -HALF_IPD, HALF_IPD }) do
		local d = { X = head.X + hy.X * eye - gun.X, Y = head.Y + hy.Y * eye - gun.Y, Z = head.Z + hy.Z * eye - gun.Z }
		local e = { X = dot(d, gx), Y = dot(d, gy), Z = dot(d, gz) }
		for _, p in ipairs(points) do
			local s = math.sqrt((e.Y - p.Y) ^ 2 + (e.Z - p.Z) ^ 2)
			if side == nil or s < side then side, back = s, p.X - e.X end
		end
	end
	return side, back, dot(hx, gx), pawn
end

-- the trigger means something else, or nothing should be pressed
local function triggerBlocked(pawn)
	if _G.bl4ManualReloadBusy == true then return true end
	if _G.bl4.getCarriedRoot ~= nil and _G.bl4.getCarriedRoot(pawn) ~= nil then return true end -- LT throws it
	if _G.bl4.getHeldOrdnanceMesh ~= nil and _G.bl4.getHeldOrdnanceMesh(pawn) ~= nil then return true end
	if uevrUtils.executeUEVRCallbacksWithPriorityBooleanResult("is_input_disabled") == true then return true end
	local world = uevrUtils.get_world()
	return world ~= nil and Statics ~= nil and Statics:IsGamePaused(world) == true
end

local function off()
	atEye, aiming, changeSince = false, false, nil
end

local function update()
	local immersive = on("bl4_ads_immersive")
	if not immersive and not on("bl4_pip_at_eye") then
		if atEye or aiming then off() end
		return
	end
	local now = os.clock()
	local side, back, look, pawn = measure(now)
	if side == nil then
		off()
	else
		local maxSide, maxBack, minLook = cfgNum("bl4_eye_side", 4.5), cfgNum("bl4_eye_back", 20.0), LOOK_IN
		if atEye then maxSide, maxBack, minLook = maxSide + EXIT_SIDE_CM, maxBack + EXIT_BACK_CM, LOOK_OUT end
		local inside = side <= maxSide and back <= maxBack and back >= -FRONT_CM and look >= minLook
		if inside == atEye then
			changeSince = nil
		else
			changeSince = changeSince or now
			if now - changeSince >= (inside and ENTER_S or EXIT_S) then atEye, changeSince = inside, nil end
		end
		aiming = atEye and immersive and not triggerBlocked(pawn)
	end
	if now >= nextStatus then
		nextStatus = now + 0.2
		configui.setLabel("bl4_eye_status", side == nil and "Gun at the eye: no gun" or string.format(
			"Gun at the eye: %s (%.1f cm off the sight line, %.0f cm behind the eye point)", atEye and "YES" or "no", side, back))
	end
end

_G.bl4GunAtEye = function() return atEye end

-- once per tick from the post-stereo callback, where the controller and gun transforms are valid (as two-handing does)
local ranThisTick = false
uevr.sdk.callbacks.on_pre_engine_tick(function(engine, delta) ranThisTick = false end)
uevrUtils.registerPostCalculateStereoViewCallback(function(device, view_index, world_to_meters, position, rotation, is_double)
	if ranThisTick then return end
	ranThisTick = true
	local ok, err = pcall(update)
	if not ok then
		off()
		logError(tostring(err))
	end
end)

-- after every other script has read the pads: the hand animation and two-handing never see this press. The holsters'
-- key delivery keeps the triggers quiet for a moment and wins.
uevrUtils.registerOnPostInputGetStateCallback(function(retval, user_index, state)
	if user_index ~= 0 or state == nil or not aiming then return end
	if _G.bl4HolsterQuiet ~= nil and _G.bl4HolsterQuiet() then return end
	state.Gamepad.bLeftTrigger = 255
end)

uevrUtils.registerPreLevelChangeCallback(function(level)
	off()
	eyePoints.mesh = nil
end)
