local widget = widget ---@type Widget

function widget:GetInfo()
	return {
		name = "Terraforming Pair UI",
		desc = "Construction-queue path drag (Mole trenches & Dredge Load Area / Unload Level Path) and 3D indicators",
		author = "Antigravity",
		date = "2026",
		license = "GNU GPL, v2 or later",
		layer = -999999,
		enabled = true,
	}
end

-- ModOption gate (ready for upstream BAR options_experimental PR):
-- Enabled by default in standalone mutator mode; exits cleanly if experimentaltrenchwarfare is explicitly disabled.
do
	local mo = Spring.GetModOptions and Spring.GetModOptions()
	local opt = mo and mo.experimentaltrenchwarfare
	if opt ~= nil and opt ~= true and opt ~= "1" and opt ~= 1 then
		return false
	end
end

local CMD_DRILL_CHARGE = 39101
local CMD_LOAD_AREA = 39104
local CMD_LEVEL_PATH = 39105

local TRENCH_SPACING = 84
local TRENCH_DEFAULT_HALF_LEN = 48
local TRENCH_HALF_WIDTH = 22
local TRENCH_BLAST_RADIUS = 72

local LEVEL_SPACING = 48
local LEVEL_NODE_RADIUS = 38
local TARGET_BEACH_HEIGHT = 14
local WATER_THRESHOLD = 2
local HOLE_ORIG_THRESHOLD = 5
local MAX_RAMP_SLOPE = 0.24
local HIGH_CLIFF_WATER_THRESHOLD = 28
local MAX_LEVEL_NODES = 40
local DEFAULT_ZONE_RADIUS = 120
local DRAG_THRESHOLD = 28

local MAP_SIZE_X = Game.mapSizeX
local MAP_SIZE_Z = Game.mapSizeZ
local MAP_DAMAGE_ENABLED = Game.mapDamage ~= false

local KEY_E = 101

local spGetActiveCommand = Spring.GetActiveCommand
local spGetAllUnits = Spring.GetAllUnits
local spGetCmdDescIndex = Spring.GetCmdDescIndex
local spGetGameFrame = Spring.GetGameFrame
local spGetGroundHeight = Spring.GetGroundHeight
local spGetGroundOrigHeight = Spring.GetGroundOrigHeight
local spGetModKeyState = Spring.GetModKeyState
local spGetMyAllyTeamID = Spring.GetMyAllyTeamID
local spGetMyTeamID = Spring.GetMyTeamID
local spGetSelectedUnits = Spring.GetSelectedUnits
local spGetSpectatingState = Spring.GetSpectatingState
local spGetUnitCommands = Spring.GetUnitCommands
local spGetUnitDefID = Spring.GetUnitDefID
local spGetUnitPosition = Spring.GetUnitPosition
local spGetUnitRulesParam = Spring.GetUnitRulesParam
local spGiveOrderToUnit = Spring.GiveOrderToUnit
local spIsUnitSelected = Spring.IsUnitSelected
local spSetActiveCommand = Spring.SetActiveCommand
local spSetWaterParams = Spring.SetWaterParams
local spTraceScreenRay = Spring.TraceScreenRay

local glBeginEnd = gl.BeginEnd
local glBillboard = gl.Billboard
local glColor = gl.Color
local glLineWidth = gl.LineWidth
local glLoadIdentity = gl.LoadIdentity
local glPopMatrix = gl.PopMatrix
local glPushMatrix = gl.PushMatrix
local glRect = gl.Rect
local glScale = gl.Scale
local glTranslate = gl.Translate
local glVertex = gl.Vertex

local GL_LINE_LOOP = GL.LINE_LOOP
local GL_LINE_STRIP = GL.LINE_STRIP
local GL_LINES = GL.LINES

local sin = math.sin
local cos = math.cos
local sqrt = math.sqrt
local abs = math.abs
local max = math.max
local min = math.min
local ceil = math.ceil
local pi = math.pi

local MOLE_DEFS = {}
local DREDGE_DEFS = {}
for udid, ud in pairs(UnitDefs) do
	local role = ud.customParams and ud.customParams.terraforming_role
	if role == "mole" then
		MOLE_DEFS[udid] = true
	elseif role == "dredge" then
		DREDGE_DEFS[udid] = true
	end
end

local charges = {}
local chargeByID = {}
local dirtZones = {}
local seismicRipples = {}
local SEISMIC_RIPPLE_FRAMES = 42

local SEISMIC_SENSOR_RANGE = {}
for udid, ud in pairs(UnitDefs) do
	if (ud.seismicDistance or 0) > 0 then
		SEISMIC_SENSOR_RANGE[udid] = ud.seismicDistance
	end
end

-- Debounced BumpWater coastmap rebuild state (fixes stale shoreline waves & horizontal UpdateCoastmap seams)
local waterDirty = false
local waterFirstDirtyFrame = -1000
local waterLastDirtyFrame = -1000
local waterLastRebuildFrame = -1000
local waterUrgent = false
local WATER_QUIET_DELAY_FRAMES = 36
local WATER_MAX_PERIOD_FRAMES = 360
local WATER_URGENT_DELAY_FRAMES = 20

-- Active drag state: nil | "trench" | "level" | "zone"
local dragKind = nil
local dragPoints = {}
local dragStartX, dragStartY, dragStartZ = nil, nil, nil
local dragCurX, dragCurY, dragCurZ = nil, nil, nil
local dragIsRect = false

local function registerTranslations()
	if not BAR or not BAR.I18N or not BAR.I18N.set then
		return
	end
	local entries = {
		["en.commands.drillcharge"] = "Plant Trench",
		["en.commands.drillcharge_tooltip"] = "Click or drag a path to tunnel underground and plant linked trench explosives (35M / 350E each). Timer starts on surfacing.",
		["en.commands.detonatecharges"] = "Detonate",
		["en.commands.detonatecharges_tooltip"] = "Immediately detonate all planted charges in a chain cascade (can blow partial paths mid-tunnel).",
		["en.commands.autodetonate"] = "Fuse Mode",
		["en.commands.autodetonate_tooltip"] = "Toggle Surface Timer (auto-detonates after surfacing) vs Manual Remote detonation only.",
		["en.commands.detonateremote"] = "Manual Fuse",
		["en.commands.detonatetimed"] = "Surface Timer",
		["en.commands.dredgeloadarea"] = "Load Area",
		["en.commands.dredgeloadarea_tooltip"] = "Set dirt extraction area (click, drag circle, or Alt+drag box). Dredge smoothly excavates dirt here and auto-shuttles back while filling.",
		["en.commands.dredgelevelpath"] = "Level Path",
		["en.commands.dredgelevelpath_tooltip"] = "Click or drag a path to raise trenches, craters, or water with excavated earth (never lowers higher terrain).",
		["en.units.names.armseism"] = "Seismic Sensor",
		["en.units.descriptions.armseism"] = "T1 Seismic Detector (Spots Burrowers)",
		["en.units.names.corseism"] = "Seismic Sensor",
		["en.units.descriptions.corseism"] = "T1 Seismic Detector (Spots Burrowers)",
		["en.units.names.legseism"] = "Seismic Sensor",
		["en.units.descriptions.legseism"] = "T1 Seismic Detector (Spots Burrowers)",
		["en.units.names.cormole"] = "Mole",
		["en.units.descriptions.cormole"] = "Subterranean Trench Sapper",
		["en.units.names.legmole"] = "Mole",
		["en.units.descriptions.legmole"] = "Subterranean Trench Sapper",
		["en.units.names.cordredge"] = "Dredge",
		["en.units.descriptions.cordredge"] = "Amphibious Earthmover (Loads & Fills)",
		["en.units.names.legdredge"] = "Dredge",
		["en.units.descriptions.legdredge"] = "Amphibious Earthmover (Loads & Fills)",
	}
	for key, val in pairs(entries) do
		BAR.I18N.set(key, val)
	end
end

-- Mirror the player's loadunits / unloadunits keybindings (default J / U) onto Mole & Dredge
-- custom actions so buttons display proper labels ("Plant Trench", "Detonate", "Load Area", "Level Path")
-- while keeping the exact same hotkeys and Order Menu hotkey badges.
local MIRROR_ACTIONS = {
	loadunits = { "drillcharge", "dredgeloadarea" },
	unloadunits = { "detonatecharges", "dredgelevelpath" },
}
local addedBindings = {}
local syncingBindings = false

local function syncTerraformingKeybinds()
	if syncingBindings or not Spring.GetKeyBindings or not Spring.SendCommands then
		return
	end
	syncingBindings = true
	local bindings = Spring.GetKeyBindings() or {}
	local existing = {}
	for i = 1, #bindings do
		local kb = bindings[i]
		if kb.command and kb.boundWith then
			existing[kb.boundWith .. "|" .. kb.command] = true
		end
	end
	local changed = false
	for i = 1, #bindings do
		local kb = bindings[i]
		local targets = kb.command and MIRROR_ACTIONS[kb.command]
		if targets and kb.boundWith and kb.boundWith ~= "" then
			for t = 1, #targets do
				local act = targets[t]
				local sig = kb.boundWith .. "|" .. act
				if not existing[sig] then
					Spring.SendCommands("bind " .. kb.boundWith .. " " .. act)
					existing[sig] = true
					addedBindings[sig] = { key = kb.boundWith, action = act }
					changed = true
				end
			end
		end
	end
	if changed then
		if package and package.loaded then
			package.loaded["luaui/Include/action_hotkeys"] = nil
		end
		if WG and WG.ordermenu and WG.ordermenu.reloadBindings then
			WG.ordermenu.reloadBindings()
		end
	end
	syncingBindings = false
end

local function unbindTerraformingKeybinds()
	if not Spring.SendCommands then
		return
	end
	for sig, info in pairs(addedBindings) do
		Spring.SendCommands("unbind " .. info.key .. " " .. info.action)
		addedBindings[sig] = nil
	end
end

local function onChargesUpdate(newCharges)
	charges = newCharges or {}
	chargeByID = {}
	for i = 1, #charges do
		local c = charges[i]
		chargeByID[c.id] = c
	end
end

local function onZonesUpdate(newZones)
	dirtZones = newZones or {}
end

local function onWaterDirty(urgent)
	local frame = spGetGameFrame()
	if not waterDirty then
		waterFirstDirtyFrame = frame
	end
	waterDirty = true
	waterLastDirtyFrame = frame
	if urgent then
		waterUrgent = true
	end
end

local function onSeismicUpdate(contacts)
	if not contacts or #contacts == 0 then
		return
	end
	local spec, fullView = spGetSpectatingState()
	local myAlly = spGetMyAllyTeamID()
	local now = spGetGameFrame()
	for i = 1, #contacts do
		local c = contacts[i]
		if (spec and fullView) or c.allyTeam == myAlly then
			seismicRipples[#seismicRipples + 1] = {
				x = c.x,
				z = c.z,
				startFrame = now,
			}
		end
	end
end

function widget:Initialize()
	registerTranslations()
	syncTerraformingKeybinds()
	widgetHandler:RegisterGlobal("TerraformingChargesUpdate", onChargesUpdate)
	widgetHandler:RegisterGlobal("TerraformingZonesUpdate", onZonesUpdate)
	widgetHandler:RegisterGlobal("TerraformingWaterDirty", onWaterDirty)
	widgetHandler:RegisterGlobal("TerraformingSeismicUpdate", onSeismicUpdate)
end

function widget:KeyBindingsChanged()
	syncTerraformingKeybinds()
end

function widget:Shutdown()
	unbindTerraformingKeybinds()
	widgetHandler:DeregisterGlobal("TerraformingChargesUpdate")
	widgetHandler:DeregisterGlobal("TerraformingZonesUpdate")
	widgetHandler:DeregisterGlobal("TerraformingWaterDirty")
	widgetHandler:DeregisterGlobal("TerraformingSeismicUpdate")
end

function widget:GameFrame(frame)
	if not waterDirty or not spSetWaterParams then
		return
	end
	local sinceDirty = frame - waterLastDirtyFrame
	local dirtyDuration = frame - waterFirstDirtyFrame
	local sinceRebuild = frame - waterLastRebuildFrame
	local shouldRebuild = false
	if waterUrgent and sinceDirty >= WATER_URGENT_DELAY_FRAMES then
		shouldRebuild = true
	elseif sinceDirty >= WATER_QUIET_DELAY_FRAMES then
		shouldRebuild = true
	elseif dirtyDuration >= WATER_MAX_PERIOD_FRAMES and sinceRebuild >= WATER_MAX_PERIOD_FRAMES then
		shouldRebuild = true
	end
	if shouldRebuild then
		waterDirty = false
		waterUrgent = false
		waterLastRebuildFrame = frame
		spSetWaterParams({})
	end
end

function widget:LanguageChanged()
	registerTranslations()
end

local function getSelectedByDef(defSet)
	local sel = spGetSelectedUnits()
	if not sel or #sel == 0 then
		return nil
	end
	local list = {}
	for i = 1, #sel do
		if defSet[spGetUnitDefID(sel[i])] then
			list[#list + 1] = sel[i]
		end
	end
	return #list > 0 and list or nil
end

local function allSelectedAreDredges()
	local sel = spGetSelectedUnits()
	if not sel or #sel == 0 then
		return false
	end
	for i = 1, #sel do
		if not DREDGE_DEFS[spGetUnitDefID(sel[i])] then
			return false
		end
	end
	return true
end

-- Allow E (reclaim hotkey) in addition to Air Transport Load hotkey to activate Load Area on Dredges
function widget:KeyPress(key, mods, isRepeat)
	if isRepeat or key ~= KEY_E or mods.ctrl then
		return false
	end
	if allSelectedAreDredges() then
		local idx = spGetCmdDescIndex(CMD_LOAD_AREA)
		if idx then
			spSetActiveCommand(idx)
			return true
		end
	end
	return false
end

local function traceGround(mx, my)
	local kind, pos = spTraceScreenRay(mx, my, true)
	if kind == "ground" and pos then
		return pos[1], pos[2], pos[3]
	end
	return nil
end

local function clampX(x)
	return max(32, min(MAP_SIZE_X - 32, x))
end

local function clampZ(z)
	return max(32, min(MAP_SIZE_Z - 32, z))
end

local function buildStraightLevelLine(sx, sz, ex, ez, startH)
	local pts = {}
	local dx = ex - sx
	local dz = ez - sz
	local dist = sqrt(dx * dx + dz * dz)
	if dist < DRAG_THRESHOLD then
		pts[1] = { x = sx, y = startH, z = sz, targetH = nil }
		return pts
	end

	local dirX = dx / dist
	local dirZ = dz / dist
	local perpX = -dirZ
	local perpZ = dirX
	local origStartH = spGetGroundOrigHeight(sx, sz)
	local endH = spGetGroundHeight(ex, ez)
	local origEndH = spGetGroundOrigHeight(ex, ez)

	local startInWater = startH <= WATER_THRESHOLD
	local endInWater = endH <= WATER_THRESHOLD
	local startInHole = (origStartH - startH) >= HOLE_ORIG_THRESHOLD
	local endInHole = (origEndH - endH) >= HOLE_ORIG_THRESHOLD

	-- Sample maximum terrain height across the road width around a point so cliff lips and rock ridges are never undercut
	local function sampleCorridorCrestH(px, pz)
		local best = spGetGroundHeight(px, pz)
		for _, lat in ipairs({ -16, 16 }) do
			local h = spGetGroundHeight(clampX(px + perpX * lat), clampZ(pz + perpZ * lat))
			if h > best then
				best = h
			end
		end
		return best
	end

	-- Sample stations along the drag line at uniform spacing
	local steps = max(1, min(MAX_LEVEL_NODES, ceil(dist / LEVEL_SPACING)))
	local stepLen = dist / steps
	local stations = {}
	for i = 0, steps do
		local s = i * stepLen
		local px = clampX(sx + dirX * s)
		local pz = clampZ(sz + dirZ * s)
		local gH = spGetGroundHeight(px, pz)
		local origH = spGetGroundOrigHeight(px, pz)
		local crestH = sampleCorridorCrestH(px, pz)
		-- Also sample midway to next station so sharp cliff lips between stations aren't missed
		if i < steps then
			local mx = clampX(px + dirX * (stepLen * 0.5))
			local mz = clampZ(pz + dirZ * (stepLen * 0.5))
			local midCrest = sampleCorridorCrestH(mx, mz)
			if midCrest > crestH then
				crestH = midCrest
			end
		end
		stations[i + 1] = {
			x = px,
			z = pz,
			gH = gH,
			origH = origH,
			crestH = crestH,
		}
	end

	-- Determine base target height at each station before terrain-envelope smoothing
	local n = #stations
	local baseStartH = startInWater and TARGET_BEACH_HEIGHT or (startInHole and max(origStartH, TARGET_BEACH_HEIGHT) or startH)
	local baseEndH = endInWater and TARGET_BEACH_HEIGHT or (endInHole and max(origEndH, TARGET_BEACH_HEIGHT) or endH)

	-- If either land endpoint sits partway down a steep cliff, peek slightly uphill to connect cleanly to the plateau lip
	if not startInWater then
		local peekX = clampX(sx - dirX * 32)
		local peekZ = clampZ(sz - dirZ * 32)
		local peekH = sampleCorridorCrestH(peekX, peekZ)
		if peekH > baseStartH + 8 then
			stations[1].crestH = max(stations[1].crestH, peekH - MAX_RAMP_SLOPE * 32)
		end
	end
	if not endInWater then
		local peekX = clampX(ex + dirX * 32)
		local peekZ = clampZ(ez + dirZ * 32)
		local peekH = sampleCorridorCrestH(peekX, peekZ)
		if peekH > baseEndH + 8 then
			stations[n].crestH = max(stations[n].crestH, peekH - MAX_RAMP_SLOPE * 32)
		end
	end

	local envH = {}
	local maxDelta = MAX_RAMP_SLOPE * stepLen
	if startInWater and endInWater then
		for i = 1, n do
			envH[i] = max(TARGET_BEACH_HEIGHT, stations[i].crestH)
		end
	elseif startInWater and baseEndH <= HIGH_CLIFF_WATER_THRESHOLD then
		local flatH = max(baseEndH, TARGET_BEACH_HEIGHT)
		for i = 1, n do
			envH[i] = max(flatH, stations[i].crestH)
		end
	elseif endInWater and baseStartH <= HIGH_CLIFF_WATER_THRESHOLD then
		local flatH = max(baseStartH, TARGET_BEACH_HEIGHT)
		for i = 1, n do
			envH[i] = max(flatH, stations[i].crestH)
		end
	elseif (not startInWater) and (not endInWater) and abs(baseEndH - baseStartH) <= 4 then
		-- Flat-to-flat land crossing (trench/crater fill): keep uniform level across endpoints
		local flatH = max(TARGET_BEACH_HEIGHT, baseStartH, baseEndH)
		for i = 1, n do
			envH[i] = max(flatH, stations[i].crestH)
		end
		for i = 2, n do
			if envH[i - 1] - maxDelta > envH[i] then
				envH[i] = envH[i - 1] - maxDelta
			end
		end
		for i = n - 1, 1, -1 do
			if envH[i + 1] - maxDelta > envH[i] then
				envH[i] = envH[i + 1] - maxDelta
			end
		end
	else
		-- Sloped ramp: pre-compute and distribute the elevation change evenly across the ENTIRE
		-- highlighted path right from the low endpoint so highlighting a long flat approach prior
		-- to a cliff begins climbing gently at the very first location (never creating a tall wall
		-- at the low endpoint if the drag is shorter than the full cliff height).
		local ascending = baseEndH > baseStartH
		local lowBase = max(TARGET_BEACH_HEIGHT, ascending and baseStartH or baseEndH)
		local highBase = max(lowBase, ascending and baseEndH or baseStartH)
		local totalRun = max(1, (n - 1) * stepLen)
		local effGrade = min(MAX_RAMP_SLOPE, (highBase - lowBase) / totalRun)

		if ascending then
			envH[1] = max(lowBase, stations[1].crestH)
			for i = 2, n do
				local linH = lowBase + effGrade * ((i - 1) * stepLen)
				local wantH = max(linH, stations[i].crestH)
				-- Never jump steeper than MAX_RAMP_SLOPE upward from the anchored low approach
				local maxClimb = envH[i - 1] + maxDelta
				envH[i] = min(wantH, maxClimb)
			end
			-- Smooth gentle descents over intermediate ridges while keeping start anchored near ground
			for i = 2, n do
				if envH[i - 1] - maxDelta > envH[i] then
					envH[i] = envH[i - 1] - maxDelta
				end
			end
			-- If an intermediate cliff lip is just slightly ahead and within +12 elmos of anchoring low end, blend smoothly up to it
			local lowAnchorCap = envH[1] + 12
			for i = n - 1, 1, -1 do
				local pull = envH[i + 1] - maxDelta
				if pull > envH[i] then
					local capHere = lowAnchorCap + maxDelta * (i - 1)
					envH[i] = min(pull, capHere)
				end
			end
		else
			envH[n] = max(lowBase, stations[n].crestH)
			for i = n - 1, 1, -1 do
				local linH = lowBase + effGrade * ((n - i) * stepLen)
				local wantH = max(linH, stations[i].crestH)
				local maxClimb = envH[i + 1] + maxDelta
				envH[i] = min(wantH, maxClimb)
			end
			for i = n - 1, 1, -1 do
				if envH[i + 1] - maxDelta > envH[i] then
					envH[i] = envH[i + 1] - maxDelta
				end
			end
			local lowAnchorCap = envH[n] + 12
			for i = 2, n do
				local pull = envH[i - 1] - maxDelta
				if pull > envH[i] then
					local capHere = lowAnchorCap + maxDelta * (n - i)
					envH[i] = min(pull, capHere)
				end
			end
		end
	end

	-- Emit C0-continuous piecewise-linear ramp segments at the midpoint of each station pair [i, i+1]
	-- so crests, toes, and neighboring segments join with ZERO step discontinuities!
	for i = 1, n - 1 do
		local a, b = stations[i], stations[i + 1]
		local ha, hb = envH[i], envH[i + 1]
		local sdx = b.x - a.x
		local sdz = b.z - a.z
		local segLen = sqrt(sdx * sdx + sdz * sdz)
		if segLen > 1 then
			local segDirX = sdx / segLen
			local segDirZ = sdz / segLen
			local mx = (a.x + b.x) * 0.5
			local mz = (a.z + b.z) * 0.5
			local midH = (ha + hb) * 0.5
			local grade = max(-MAX_RAMP_SLOPE, min(MAX_RAMP_SLOPE, (hb - ha) / segLen))
			local halfLen = max(18, min(32, segLen * 0.54))
			pts[#pts + 1] = {
				x = mx,
				y = spGetGroundHeight(mx, mz),
				z = mz,
				targetH = midH,
				dirX = segDirX,
				dirZ = segDirZ,
				grade = grade,
				halfLen = halfLen,
			}
		end
	end

	return pts
end

function widget:MousePress(mx, my, button)
	if button ~= 1 then
		if dragKind then
			dragKind = nil
			dragPoints = {}
			return true
		end
		return false
	end

	local _, cmdID = spGetActiveCommand()
	if cmdID ~= CMD_DRILL_CHARGE and cmdID ~= CMD_LEVEL_PATH and cmdID ~= CMD_LOAD_AREA then
		return false
	end

	local gx, gy, gz = traceGround(mx, my)
	if not gx then
		return false
	end

	local alt = spGetModKeyState()

	if cmdID == CMD_DRILL_CHARGE and getSelectedByDef(MOLE_DEFS) then
		dragKind = "trench"
		dragStartX, dragStartY, dragStartZ = gx, gy, gz
		dragCurX, dragCurY, dragCurZ = gx, gy, gz
		dragPoints = { { x = gx, y = gy, z = gz } }
		return true
	elseif cmdID == CMD_LEVEL_PATH and getSelectedByDef(DREDGE_DEFS) then
		dragKind = "level"
		local startH = spGetGroundHeight(gx, gz)
		dragStartX, dragStartY, dragStartZ = gx, startH, gz
		dragCurX, dragCurY, dragCurZ = gx, startH, gz
		dragPoints = { { x = gx, y = startH, z = gz, targetH = nil } }
		return true
	elseif cmdID == CMD_LOAD_AREA and getSelectedByDef(DREDGE_DEFS) then
		dragKind = "zone"
		dragIsRect = alt == true
		dragStartX, dragStartY, dragStartZ = gx, gy, gz
		dragCurX, dragCurY, dragCurZ = gx, gy, gz
		return true
	end

	return false
end

function widget:MouseMove(mx, my)
	if not dragKind then
		return false
	end
	local gx, gy, gz = traceGround(mx, my)
	if not gx then
		return true
	end
	dragCurX, dragCurY, dragCurZ = gx, gy, gz

	if dragKind == "trench" then
		local last = dragPoints[#dragPoints]
		local dx = gx - last.x
		local dz = gz - last.z
		local dist = sqrt(dx * dx + dz * dz)
		while dist >= TRENCH_SPACING and #dragPoints < 24 do
			local nx = dx / dist
			local nz = dz / dist
			local px = last.x + nx * TRENCH_SPACING
			local pz = last.z + nz * TRENCH_SPACING
			local py = spGetGroundHeight(px, pz)
			last = { x = px, y = py, z = pz }
			dragPoints[#dragPoints + 1] = last
			dx = gx - last.x
			dz = gz - last.z
			dist = sqrt(dx * dx + dz * dz)
		end
	elseif dragKind == "level" then
		dragPoints = buildStraightLevelLine(dragStartX, dragStartZ, gx, gz, dragStartY)
	elseif dragKind == "zone" then
		local alt = spGetModKeyState()
		if alt then
			dragIsRect = true
		end
	end

	return true
end

function widget:MouseRelease(mx, my, button)
	if not dragKind or button ~= 1 then
		return false
	end

	local kind = dragKind
	dragKind = nil

	local _, _, _, shift = spGetModKeyState()

	if kind == "trench" then
		local moles = getSelectedByDef(MOLE_DEFS)
		if moles and #dragPoints > 0 then
			for m = 1, #moles do
				local unitID = moles[m]
				for i = 1, #dragPoints do
					local pt = dragPoints[i]
					local opts = (i == 1 and not shift) and 0 or { "shift" }
					spGiveOrderToUnit(unitID, CMD_DRILL_CHARGE, { pt.x, pt.y, pt.z }, opts)
				end
			end
		end
		dragPoints = {}
		if not shift then
			spSetActiveCommand(0)
		end
		return true
	elseif kind == "level" then
		local dredges = getSelectedByDef(DREDGE_DEFS)
		if dredges and #dragPoints > 0 then
			local leadID = dredges[1]
			-- Order path nodes starting from the end nearest the Lead Dredge (or last queued node if Shift-chaining)
			-- so Dredges build ramps bottom-up from accessible ground rather than fighting up an unbuilt cliff!
			if #dragPoints >= 2 then
				local refX, refZ = nil, nil
				if shift then
					local cmds = spGetUnitCommands(leadID, 40)
					if cmds then
						for i = #cmds, 1, -1 do
							if cmds[i].id == CMD_LEVEL_PATH and cmds[i].params and #cmds[i].params >= 3 then
								refX, refZ = cmds[i].params[1], cmds[i].params[3]
								break
							end
						end
					end
				end
				if not refX then
					local ux, _, uz = spGetUnitPosition(leadID)
					refX, refZ = ux, uz
				end
				if refX then
					local pFirst = dragPoints[1]
					local pLast = dragPoints[#dragPoints]
					local dFirst = (pFirst.x - refX) * (pFirst.x - refX) + (pFirst.z - refZ) * (pFirst.z - refZ)
					local dLast = (pLast.x - refX) * (pLast.x - refX) + (pLast.z - refZ) * (pLast.z - refZ)
					if dLast < dFirst then
						local n = #dragPoints
						for i = 1, math.floor(n / 2) do
							dragPoints[i], dragPoints[n - i + 1] = dragPoints[n - i + 1], dragPoints[i]
						end
					end
				end
			end
			for i = 1, #dragPoints do
				local pt = dragPoints[i]
				local opts = (i == 1 and not shift) and 0 or { "shift" }
				local params
				if pt.targetH ~= nil and pt.dirX ~= nil then
					params = { pt.x, pt.y, pt.z, pt.targetH, pt.dirX, pt.dirZ, pt.grade or 0, pt.halfLen or 0 }
				elseif pt.targetH ~= nil then
					params = { pt.x, pt.y, pt.z, pt.targetH }
				else
					params = { pt.x, pt.y, pt.z }
				end
				spGiveOrderToUnit(leadID, CMD_LEVEL_PATH, params, opts)
			end
			for d = 2, #dredges do
				spGiveOrderToUnit(dredges[d], CMD.GUARD, { leadID }, shift and { "shift" } or 0)
			end
		end
		dragPoints = {}
		if not shift then
			spSetActiveCommand(0)
		end
		return true
	elseif kind == "zone" then
		local dredges = getSelectedByDef(DREDGE_DEFS)
		if dredges then
			local dx = dragCurX - dragStartX
			local dz = dragCurZ - dragStartZ
			local dist = sqrt(dx * dx + dz * dz)
			local params
			if dragIsRect and dist >= DRAG_THRESHOLD then
				local cx = (dragStartX + dragCurX) * 0.5
				local cz = (dragStartZ + dragCurZ) * 0.5
				local halfW = max(48, abs(dx) * 0.5)
				local halfH = max(48, abs(dz) * 0.5)
				params = { cx, spGetGroundHeight(cx, cz), cz, halfW, halfH, 1 }
			else
				local radius = dist >= DRAG_THRESHOLD and dist or DEFAULT_ZONE_RADIUS
				params = { dragStartX, spGetGroundHeight(dragStartX, dragStartZ), dragStartZ, radius }
			end
			local opts = shift and { "shift" } or 0
			for d = 1, #dredges do
				spGiveOrderToUnit(dredges[d], CMD_LOAD_AREA, params, opts)
			end
		end
		if not shift then
			spSetActiveCommand(0)
		end
		return true
	end

	return false
end

local TRENCH_END_CAP_LEN = 20
local TERRAIN_LINE_STEP = 12

local function emitGroundLine(x1, z1, x2, z2, yOffset, includeStart)
	local dx = x2 - x1
	local dz = z2 - z1
	local dist = sqrt(dx * dx + dz * dz)
	local steps = max(1, ceil(dist / TERRAIN_LINE_STEP))
	local startIdx = includeStart and 0 or 1
	for i = startIdx, steps do
		local t = i / steps
		local x = x1 + dx * t
		local z = z1 + dz * t
		local y = max(0, spGetGroundHeight(x, z)) + yOffset
		glVertex(x, y, z)
	end
end

local function drawTrenchOutline(cx, cz, dirX, dirZ, halfLen)
	halfLen = halfLen or TRENCH_DEFAULT_HALF_LEN
	local perpX = -dirZ
	local perpZ = dirX
	local c1x, c1z = cx - dirX * halfLen - perpX * TRENCH_HALF_WIDTH, cz - dirZ * halfLen - perpZ * TRENCH_HALF_WIDTH
	local c2x, c2z = cx + dirX * halfLen - perpX * TRENCH_HALF_WIDTH, cz + dirZ * halfLen - perpZ * TRENCH_HALF_WIDTH
	local c3x, c3z = cx + dirX * halfLen + perpX * TRENCH_HALF_WIDTH, cz + dirZ * halfLen + perpZ * TRENCH_HALF_WIDTH
	local c4x, c4z = cx - dirX * halfLen + perpX * TRENCH_HALF_WIDTH, cz - dirZ * halfLen + perpZ * TRENCH_HALF_WIDTH
	emitGroundLine(c1x, c1z, c2x, c2z, 4, true)
	emitGroundLine(c2x, c2z, c3x, c3z, 4, false)
	emitGroundLine(c3x, c3z, c4x, c4z, 4, false)
	emitGroundLine(c4x, c4z, c1x, c1z, 4, false)
end

-- Draw a continuous, terrain-conforming outer trench ribbon + centerline along an ordered point chain
-- so steep cliffs and bent corners never produce overlapping skewed boxes or lines clipping through rock.
local function drawTrenchChainRibbon(pts, drawCenterline)
	local n = #pts
	if n == 0 then
		return
	end
	if n == 1 then
		local p = pts[1]
		glBeginEnd(GL_LINE_LOOP, drawTrenchOutline, p.x, p.z, p.dirX or 1, p.dirZ or 0, p.halfLen or TRENCH_DEFAULT_HALF_LEN)
		return
	end

	-- Extend start and end slightly by TRENCH_END_CAP_LEN to match carveTrench's exact polyline caps
	local segDirs = {}
	for i = 1, n - 1 do
		local dx = pts[i + 1].x - pts[i].x
		local dz = pts[i + 1].z - pts[i].z
		local d = sqrt(dx * dx + dz * dz)
		if d > 0.1 then
			segDirs[i] = { dx / d, dz / d }
		else
			segDirs[i] = { 1, 0 }
		end
	end

	local spine = {}
	spine[1] = {
		x = clampX(pts[1].x - segDirs[1][1] * TRENCH_END_CAP_LEN),
		z = clampZ(pts[1].z - segDirs[1][2] * TRENCH_END_CAP_LEN),
	}
	for i = 1, n do
		spine[#spine + 1] = { x = pts[i].x, z = pts[i].z }
	end
	spine[#spine + 1] = {
		x = clampX(pts[n].x + segDirs[n - 1][1] * TRENCH_END_CAP_LEN),
		z = clampZ(pts[n].z + segDirs[n - 1][2] * TRENCH_END_CAP_LEN),
	}

	local m = #spine
	local leftPts = {}
	local rightPts = {}
	for i = 1, m do
		local dPrev = i > 1 and segDirs[min(n - 1, max(1, i - 2))] or segDirs[1]
		local dNext = i < m and segDirs[min(n - 1, max(1, i - 1))] or segDirs[n - 1]
		if i == 1 then
			dPrev = segDirs[1]
			dNext = segDirs[1]
		elseif i == m then
			dPrev = segDirs[n - 1]
			dNext = segDirs[n - 1]
		end
		local n1x, n1z = -dPrev[2], dPrev[1]
		local n2x, n2z = -dNext[2], dNext[1]
		local mx, mz = n1x + n2x, n1z + n2z
		local mLen = sqrt(mx * mx + mz * mz)
		local offX, offZ
		if mLen < 0.15 then
			offX, offZ = n1x * TRENCH_HALF_WIDTH, n1z * TRENCH_HALF_WIDTH
		else
			mx, mz = mx / mLen, mz / mLen
			local dot = max(0.65, mx * n1x + mz * n1z)
			local miter = min(TRENCH_HALF_WIDTH * 1.45, TRENCH_HALF_WIDTH / dot)
			offX, offZ = mx * miter, mz * miter
		end
		leftPts[i] = { x = spine[i].x + offX, z = spine[i].z + offZ }
		rightPts[i] = { x = spine[i].x - offX, z = spine[i].z - offZ }
	end

	-- Outer perimeter loop (left wall forward -> end cap -> right wall backward -> start cap), subdivided along terrain
	glBeginEnd(GL_LINE_LOOP, function()
		for i = 1, m - 1 do
			emitGroundLine(leftPts[i].x, leftPts[i].z, leftPts[i + 1].x, leftPts[i + 1].z, 4, i == 1)
		end
		emitGroundLine(leftPts[m].x, leftPts[m].z, rightPts[m].x, rightPts[m].z, 4, false)
		for i = m, 2, -1 do
			emitGroundLine(rightPts[i].x, rightPts[i].z, rightPts[i - 1].x, rightPts[i - 1].z, 4, false)
		end
		emitGroundLine(rightPts[1].x, rightPts[1].z, leftPts[1].x, leftPts[1].z, 4, false)
	end)

	if drawCenterline then
		glBeginEnd(GL_LINE_STRIP, function()
			for i = 1, n - 1 do
				emitGroundLine(pts[i].x, pts[i].z, pts[i + 1].x, pts[i + 1].z, 6, i == 1)
			end
		end)
	end
end

local function drawCircle(cx, cz, radius, segments)
	for i = 0, segments - 1 do
		local a = (i / segments) * 2 * pi
		local x = cx + cos(a) * radius
		local z = cz + sin(a) * radius
		local y = max(0, spGetGroundHeight(x, z)) + 4
		glVertex(x, y, z)
	end
end

local function drawRectOnGround(cx, cz, halfW, halfH)
	local pts = {
		{ cx - halfW, cz - halfH },
		{ cx + halfW, cz - halfH },
		{ cx + halfW, cz + halfH },
		{ cx - halfW, cz + halfH },
	}
	for i = 1, 4 do
		local x, z = pts[i][1], pts[i][2]
		glVertex(x, max(0, spGetGroundHeight(x, z)) + 5, z)
	end
end

local function drawTrenchPointPath(pts)
	drawTrenchChainRibbon(pts, true)
end

local function drawLevelPointPath(pts, alpha)
	local n = #pts
	if n == 0 then
		return
	end
	if n >= 2 then
		glColor(0.95, 0.95, 0.4, alpha)
		glBeginEnd(GL_LINE_STRIP, function()
			for i = 1, n do
				local p = pts[i]
				local lineY = max(0, max(p.targetH or 0, spGetGroundHeight(p.x, p.z))) + 6
				glVertex(p.x, lineY, p.z)
			end
		end)
	end
	for i = 1, n do
		local p = pts[i]
		local curH = spGetGroundHeight(p.x, p.z)
		local targetH = p.targetH or curH
		local diff = targetH - curH
		if diff > 2 or (p.targetH == nil and curH <= 2) then
			glColor(0.25, 0.95, 0.4, alpha)
		else
			glColor(0.95, 0.9, 0.4, alpha * 0.45)
		end
		glBeginEnd(GL_LINE_LOOP, drawCircle, p.x, p.z, LEVEL_NODE_RADIUS, 18)
	end
end

function widget:DrawWorld()
	local frame = spGetGameFrame()
	local myTeam = spGetMyTeamID()
	local isSpec = spGetSpectatingState()

	-- 1. Live drag previews
	if dragKind == "trench" and #dragPoints > 0 then
		glLineWidth(2.5)
		glColor(0.3, 0.95, 1.0, 0.85)
		drawTrenchPointPath(dragPoints)
	elseif dragKind == "level" and #dragPoints > 0 then
		glLineWidth(2.5)
		drawLevelPointPath(dragPoints, 0.85)
	elseif dragKind == "zone" then
		glLineWidth(2.5)
		glColor(0.95, 0.72, 0.25, 0.9)
		local dx = dragCurX - dragStartX
		local dz = dragCurZ - dragStartZ
		local dist = sqrt(dx * dx + dz * dz)
		if dragIsRect and dist >= DRAG_THRESHOLD then
			local cx = (dragStartX + dragCurX) * 0.5
			local cz = (dragStartZ + dragCurZ) * 0.5
			glBeginEnd(GL_LINE_LOOP, drawRectOnGround, cx, cz, max(48, abs(dx) * 0.5), max(48, abs(dz) * 0.5))
		else
			local radius = dist >= DRAG_THRESHOLD and dist or DEFAULT_ZONE_RADIUS
			glBeginEnd(GL_LINE_LOOP, drawCircle, dragStartX, dragStartZ, radius, 28)
		end
	end

	-- 2. Queued trench paths for selected Moles
	local selMoles = getSelectedByDef(MOLE_DEFS)
	if selMoles then
		glLineWidth(2.0)
		glColor(0.95, 0.85, 0.25, 0.45)
		for m = 1, #selMoles do
			local cmds = spGetUnitCommands(selMoles[m], 30)
			if cmds and #cmds > 0 then
				local qPts = {}
				for i = 1, #cmds do
					local cmd = cmds[i]
					if cmd.id == CMD_DRILL_CHARGE and cmd.params and #cmd.params >= 3 then
						qPts[#qPts + 1] = { x = cmd.params[1], z = cmd.params[3] }
					end
				end
				if #qPts > 0 then
					drawTrenchPointPath(qPts)
				end
			end
		end
	end

	-- 3. Queued Level Paths for selected Dredges
	local selDredges = getSelectedByDef(DREDGE_DEFS)
	if selDredges then
		glLineWidth(2.0)
		for d = 1, #selDredges do
			local cmds = spGetUnitCommands(selDredges[d], 40)
			if cmds and #cmds > 0 then
				local lPts = {}
				for i = 1, #cmds do
					local cmd = cmds[i]
					if cmd.id == CMD_LEVEL_PATH and cmd.params and #cmd.params >= 3 then
						lPts[#lPts + 1] = {
							x = cmd.params[1],
							z = cmd.params[3],
							targetH = cmd.params[4],
						}
					end
				end
				if #lPts > 0 then
					drawLevelPointPath(lPts, 0.55)
				end
			end
		end
	end

	-- 4. Assigned Loading / Deposition Areas (Dirt Zones) - visible only for selected Dredges
	if selDredges and #dirtZones > 0 then
		glLineWidth(2.2)
		glColor(0.9, 0.65, 0.22, 0.85)
		for i = 1, #dirtZones do
			local z = dirtZones[i]
			if (isSpec or z.teamID == myTeam) and spIsUnitSelected(z.unitID) then
				if z.isRect then
					glBeginEnd(GL_LINE_LOOP, drawRectOnGround, z.cx, z.cz, z.halfW, z.halfH)
				else
					glBeginEnd(GL_LINE_LOOP, drawCircle, z.cx, z.cz, z.radius, 28)
				end
			end
		end
	end

	-- 5. Planted subterranean charges and continuous terrain-conforming trench ribbons
	glLineWidth(2.5)
	local chains = {}
	local chainOrder = {}
	for i = 1, #charges do
		local c = charges[i]
		if isSpec or c.teamID == myTeam then
			local key = (c.chainID and c.chainID > 0) and c.chainID or (-c.id)
			local grp = chains[key]
			if not grp then
				grp = {}
				chains[key] = grp
				chainOrder[#chainOrder + 1] = key
			end
			grp[#grp + 1] = c
		end
	end
	for k = 1, #chainOrder do
		local grp = chains[chainOrder[k]]
		local anyArmed = false
		for j = 1, #grp do
			if grp[j].detonateFrame and grp[j].detonateFrame > 0 then
				anyArmed = true
				break
			end
		end
		local pulse = 0.55 + 0.45 * sin(frame * (anyArmed and 0.45 or 0.14))
		if anyArmed then
			glColor(1.0, 0.22, 0.1, pulse)
		else
			glColor(1.0, 0.72, 0.15, pulse)
		end
		drawTrenchChainRibbon(grp, true)
		for j = 1, #grp do
			local c = grp[j]
			local armed = c.detonateFrame and c.detonateFrame > 0
			if armed then
				glColor(1.0, 0.22, 0.1, pulse)
			else
				glColor(1.0, 0.72, 0.15, pulse)
			end
			glBeginEnd(GL_LINE_LOOP, drawCircle, c.x, c.z, armed and 14 or 9, 16)
			if armed then
				glColor(1.0, 0.2, 0.1, 0.25)
				glBeginEnd(GL_LINE_LOOP, drawCircle, c.x, c.z, TRENCH_BLAST_RADIUS, 24)
			end
		end
	end

	-- 6. Earthmover cargo gauges and active submerged Mole burrow indicators
	local allUnits = spGetAllUnits()
	for i = 1, #allUnits do
		local unitID = allUnits[i]
		local defID = spGetUnitDefID(unitID)
		if DREDGE_DEFS[defID] then
			local cargo = spGetUnitRulesParam(unitID, "earth_cargo") or 0
			local maxCargo = spGetUnitRulesParam(unitID, "earth_cargo_max") or 100
			if cargo > 0 or spIsUnitSelected(unitID) then
				local ux, uy, uz = spGetUnitPosition(unitID)
				if ux then
					local frac = max(0, min(1, cargo / maxCargo))
					glPushMatrix()
					glTranslate(ux, uy + 42, uz)
					glBillboard()
					glColor(0.1, 0.08, 0.06, 0.75)
					glRect(-20, -4, 20, 4)
					glColor(0.76, 0.55, 0.28, 0.95)
					glRect(-19, -3, -19 + 38 * frac, 3)
					glPopMatrix()
				end
			end
		elseif MOLE_DEFS[defID] then
			local drilling = spGetUnitRulesParam(unitID, "mole_drilling") or 0
			if drilling == 1 then
				local prog = spGetUnitRulesParam(unitID, "mole_progress") or 0
				local ux, _, uz = spGetUnitPosition(unitID)
				if ux then
					local gy = max(0, spGetGroundHeight(ux, uz))
					glColor(1.0, 0.55, 0.1, 0.9)
					if prog >= 0 then
						glBeginEnd(GL_LINE_LOOP, drawCircle, ux, uz, 18 + 8 * prog, 18)
						glPushMatrix()
						glTranslate(ux, gy + 36, uz)
						glBillboard()
						glColor(0.1, 0.1, 0.1, 0.75)
						glRect(-20, -4, 20, 4)
						glColor(1.0, 0.55, 0.1, 0.95)
						glRect(-19, -3, -19 + 38 * prog, 3)
						glPopMatrix()
					else
						glBeginEnd(GL_LINE_LOOP, drawCircle, ux, uz, 20 + 3 * sin(frame * 0.25), 18)
					end
				end
			end
		end
	end

	-- 7. Selected Seismic Sensor coverage rings & detected enemy burrowing Mole seismic pings
	local selUnits = spGetSelectedUnits()
	if selUnits and #selUnits > 0 then
		glLineWidth(1.5)
		glColor(1.0, 0.45, 0.2, 0.45)
		for i = 1, #selUnits do
			local uid = selUnits[i]
			local sRange = SEISMIC_SENSOR_RANGE[spGetUnitDefID(uid)]
			if sRange then
				local sx, _, sz = spGetUnitPosition(uid)
				if sx then
					glBeginEnd(GL_LINE_LOOP, drawCircle, sx, sz, sRange, 64)
				end
			end
		end
	end

	if #seismicRipples > 0 then
		glLineWidth(2.4)
		local i = 1
		while i <= #seismicRipples do
			local rp = seismicRipples[i]
			local age = frame - rp.startFrame
			if age > SEISMIC_RIPPLE_FRAMES then
				seismicRipples[i] = seismicRipples[#seismicRipples]
				seismicRipples[#seismicRipples] = nil
			else
				local prog = max(0, age / SEISMIC_RIPPLE_FRAMES)
				local alpha = (1 - prog) * 0.92
				local r1 = 18 + 68 * prog
				local r2 = 8 + 38 * prog
				glColor(1.0, 0.22, 0.12, alpha)
				glBeginEnd(GL_LINE_LOOP, drawCircle, rp.x, rp.z, r1, 24)
				glColor(1.0, 0.55, 0.18, alpha * 0.85)
				glBeginEnd(GL_LINE_LOOP, drawCircle, rp.x, rp.z, r2, 18)
				i = i + 1
			end
		end
	end

	glLineWidth(1.0)
	glColor(1, 1, 1, 1)
end

function widget:DrawInMiniMap()
	if #seismicRipples == 0 then
		return
	end
	local frame = spGetGameFrame()
	glPushMatrix()
	glLoadIdentity()
	glTranslate(0, 1, 0)
	glScale(1 / MAP_SIZE_X, -1 / MAP_SIZE_Z, 1)
	glLineWidth(2.0)
	for i = 1, #seismicRipples do
		local rp = seismicRipples[i]
		local age = frame - rp.startFrame
		if age >= 0 and age <= SEISMIC_RIPPLE_FRAMES then
			local prog = age / SEISMIC_RIPPLE_FRAMES
			local alpha = (1 - prog) * 0.95
			local rad = 80 + 220 * prog
			glColor(1.0, 0.2, 0.1, alpha)
			glBeginEnd(GL_LINE_LOOP, function()
				for s = 0, 15 do
					local a = (s / 16) * 2 * pi
					glVertex(rp.x + cos(a) * rad, rp.z + sin(a) * rad)
				end
			end)
		end
	end
	glLineWidth(1.0)
	glColor(1, 1, 1, 1)
	glPopMatrix()
end

function widget:DrawScreen()
	if MAP_DAMAGE_ENABLED then
		return
	end
	local show = spGetGameFrame() < 300
	if not show then
		local sel = spGetSelectedUnits()
		for i = 1, #sel do
			local udid = spGetUnitDefID(sel[i])
			if MOLE_DEFS[udid] or DREDGE_DEFS[udid] then
				show = true
				break
			end
		end
	end
	if not show then
		return
	end
	local vsx, vsy = Spring.GetViewGeometry()
	if not vsx or not vsy then
		return
	end
	local msg = "Trench Warfare: Terrain deformation is disabled on this map (notDeformable / Disable Map Deformation)"
	local cx = vsx * 0.5
	local cy = vsy * 0.86
	local padX = 16
	local halfW = math.max(300, #msg * 4.3) + padX
	glColor(0.12, 0.06, 0.02, 0.82)
	gl.Rect(cx - halfW, cy - 16, cx + halfW, cy + 16)
	glColor(1.0, 0.72, 0.22, 0.95)
	gl.Text(msg, cx, cy, 14, "ocv")
	glColor(1, 1, 1, 1)
end
