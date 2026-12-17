local gadget = gadget ---@type Gadget

function gadget:GetInfo()
	return {
		name = "Terraforming Unit Pair",
		desc = "Subterranean Trench Sapper (Mole) and Amphibious Earthmover (Dredge) terrain-shaping mechanics",
		author = "Antigravity",
		date = "2026",
		license = "GNU GPL, v2 or later",
		layer = 10,
		enabled = true,
	}
end

-- ModOption gate (ready for upstream BAR options_experimental PR):
-- - Enabled by default when running as a standalone mutator (modOption unset/nil).
-- - Exits cleanly with zero footprint when experimentaltrenchwarfare is explicitly false/"0"/0.
do
	local mo = Spring.GetModOptions and Spring.GetModOptions()
	local opt = mo and mo.experimentaltrenchwarfare
	if opt ~= nil and opt ~= true and opt ~= "1" and opt ~= 1 then
		return false
	end
end

local CMD_DRILL_CHARGE = 39101
local CMD_DETONATE_CHARGES = 39102
local CMD_AUTO_DETONATE = 39103
local CMD_LOAD_AREA = 39104 -- Load / Excavation-Deposition Area (Air Transport Load hotkey + E hotkey)
local CMD_LEVEL_PATH = 39105 -- Unload / Level Path (Air Transport Unload hotkey)
local CMD_ASSIST_DREDGE = 39108 -- Internal assist command mapped transparently from CMD.GUARD on friendly Dredges

local SYNC_CHARGES = "TerraformingChargesUpdate"
local SYNC_ZONES = "TerraformingZonesUpdate"
local SYNC_WATER_DIRTY = "TerraformingWaterDirty"
local SYNC_SEISMIC = "TerraformingSeismicUpdate"

if gadgetHandler:IsSyncedCode() then
	local spAddUnitDamage = Spring.AddUnitDamage
	local spAreTeamsAllied = Spring.AreTeamsAllied
	local spEcho = Spring.Echo
	local spEditUnitCmdDesc = Spring.EditUnitCmdDesc
	local spFindUnitCmdDesc = Spring.FindUnitCmdDesc
	local spGetGameFrame = Spring.GetGameFrame
	local spGetGroundHeight = Spring.GetGroundHeight
	local spGetGroundOrigHeight = Spring.GetGroundOrigHeight
	local spGetTeamResources = Spring.GetTeamResources
	local spGetUnitCommandCount = Spring.GetUnitCommandCount
	local spGetUnitCommands = Spring.GetUnitCommands
	local spGetUnitCurrentCommand = Spring.GetUnitCurrentCommand
	local spGetUnitDefID = Spring.GetUnitDefID
	local spGetUnitHeading = Spring.GetUnitHeading
	local spGetUnitIsDead = Spring.GetUnitIsDead
	local spGetUnitPosition = Spring.GetUnitPosition
	local spGetUnitTeam = Spring.GetUnitTeam
	local spGetUnitTransporter = Spring.GetUnitTransporter
	local spGetUnitVelocity = Spring.GetUnitVelocity
	local spGetUnitsInCylinder = Spring.GetUnitsInCylinder
	local spGiveOrderToUnit = Spring.GiveOrderToUnit
	local spInsertUnitCmdDesc = Spring.InsertUnitCmdDesc
	local spPlaySoundFile = Spring.PlaySoundFile
	local spSetHeightMap = Spring.SetHeightMap
	local spSetHeightMapFunc = Spring.SetHeightMapFunc
	local spSetUnitCloak = Spring.SetUnitCloak
	local spSetUnitMoveGoal = Spring.SetUnitMoveGoal
	local spSetUnitPosition = Spring.SetUnitPosition
	local spSetUnitRulesParam = Spring.SetUnitRulesParam
	local spSetUnitStealth = Spring.SetUnitStealth
	local spSetUnitVelocity = Spring.SetUnitVelocity
	local spSpawnCEG = Spring.SpawnCEG
	local spTestMoveOrder = Spring.TestMoveOrder
	local spUnitFinishCommand = Spring.UnitFinishCommand
	local spUseTeamResource = Spring.UseTeamResource
	local spValidUnitID = Spring.ValidUnitID
	local mcEnable = Spring.MoveCtrl.Enable
	local mcDisable = Spring.MoveCtrl.Disable
	local mcSetPosition = Spring.MoveCtrl.SetPosition
	local mcSetRotation = Spring.MoveCtrl.SetRotation

	local floor = math.floor
	local ceil = math.ceil
	local max = math.max
	local min = math.min
	local abs = math.abs
	local sqrt = math.sqrt
	local cos = math.cos
	local sin = math.sin
	local atan2 = math.atan2
	local pi = math.pi
	local random = math.random

	local SQUARE_SIZE = Game.squareSize or 8
	local MAP_SIZE_X = Game.mapSizeX
	local MAP_SIZE_Z = Game.mapSizeZ
	local MAP_DAMAGE_ENABLED = Game.mapDamage ~= false

	local MOLE_DEFS = {}
	local DREDGE_DEFS = {}
	local SEISM_DEFS = {}
	local blastReveal = {
		defName = "trench_blast_reveal",
		defID = nil,
		holdFrames = 10,
		removeDelay = 2,
		hiddenMask = { los = true, radar = true, prevLos = true, contRadar = true },
		hiddenState = { los = false, radar = false, prevLos = false, contRadar = false },
		entries = {},
	}
	for udid, ud in pairs(UnitDefs) do
		local role = ud.customParams and ud.customParams.terraforming_role
		if role == "mole" then
			MOLE_DEFS[udid] = true
		elseif role == "dredge" then
			DREDGE_DEFS[udid] = true
		elseif role == "seismic_sensor" then
			SEISM_DEFS[udid] = true
		elseif role == "blast_reveal" then
			blastReveal.defID = udid
		end
	end

	function blastReveal.spawn(teamID, cx, cz)
		if not blastReveal.defID or teamID == nil then
			return nil
		end
		local _, _, isDead = Spring.GetTeamInfo(teamID, false)
		if isDead ~= false then
			return nil
		end
		local gy = max(0, spGetGroundHeight(cx, cz))
		local uid = Spring.CreateUnit(blastReveal.defName, cx, gy, cz, 0, teamID, false, false)
		if not uid then
			return nil
		end
		Spring.SetUnitNeutral(uid, true)
		Spring.SetUnitNoSelect(uid, true)
		Spring.SetUnitNoDraw(uid, true)
		Spring.SetUnitNoMinimap(uid, true)
		Spring.SetUnitIconDraw(uid, false)
		Spring.SetUnitBlocking(uid, false, false, false, false, false, false, false)
		Spring.SetUnitArmored(uid, true, 0)
		local allyList = Spring.GetAllyTeamList()
		for i = 1, #allyList do
			local allyID = allyList[i]
			Spring.SetUnitLosMask(uid, allyID, blastReveal.hiddenMask)
			Spring.SetUnitLosState(uid, allyID, blastReveal.hiddenState)
		end
		local frame = spGetGameFrame()
		blastReveal.entries[uid] = {
			clearFrame = frame + blastReveal.holdFrames,
			destroyFrame = frame + blastReveal.holdFrames + blastReveal.removeDelay,
			cleared = false,
		}
		return uid
	end

	function blastReveal.update(frame)
		if next(blastReveal.entries) == nil then
			return
		end
		local dueDestroy = nil
		for uid, entry in pairs(blastReveal.entries) do
			if not spValidUnitID(uid) then
				blastReveal.entries[uid] = nil
			elseif frame >= entry.destroyFrame then
				dueDestroy = dueDestroy or {}
				dueDestroy[#dueDestroy + 1] = uid
			elseif not entry.cleared and frame >= entry.clearFrame then
				entry.cleared = true
				if GG.UnitAttributes and GG.UnitAttributes.SetUnitAttribute then
					GG.UnitAttributes.SetUnitAttribute(uid, "losRadius", 0, "trench_reveal")
				end
				Spring.SetUnitSensorRadius(uid, "los", 0)
			end
		end
		if dueDestroy then
			for i = 1, #dueDestroy do
				local uid = dueDestroy[i]
				blastReveal.entries[uid] = nil
				if spValidUnitID(uid) then
					Spring.DestroyUnit(uid, false, true)
				end
			end
		end
	end

	function blastReveal.cleanupAll()
		local toKill = {}
		for uid in pairs(blastReveal.entries) do
			toKill[#toKill + 1] = uid
		end
		blastReveal.entries = {}
		for i = 1, #toKill do
			if spValidUnitID(toKill[i]) then
				Spring.DestroyUnit(toKill[i], false, true)
			end
		end
	end

	-- Counter-Mole systems (mine lethality/extended trigger range, seismic sensor tracking, subterranean concussion)
	local counter = {
		mineDefs = {},
		mineWeaponDefs = {},
		seismicDefs = {},
		burrowExplosiveDefs = {},
		activeMines = {},
		activeSensors = {},
		seismicContacts = {},
		hadSeismicContacts = false,
		burrowedCount = 0,
		lastBlastSoundFrame = -100,
		batchPendingH = {},
		MINE_MOLE_RANGE_MULT = 2.0,
		MINE_MOLE_MIN_RANGE = 128,
		MINE_MOLE_LETHAL_DAMAGE = 2500,
		MAX_MINE_SCAN_RANGE = 192,
		BURROW_CONCUSSION_MULT = 0.40,
	}
	for udid, ud in pairs(UnitDefs) do
		local cp = ud.customParams
		if cp and cp.mine then
			counter.mineDefs[udid] = tonumber(cp.detonaterange) or 64
			local dExp = ud.deathExplosion and WeaponDefNames[string.lower(ud.deathExplosion)]
			if dExp then
				counter.mineWeaponDefs[dExp.id] = true
			end
			local sExp = ud.selfDExplosion and WeaponDefNames[string.lower(ud.selfDExplosion)]
			if sExp then
				counter.mineWeaponDefs[sExp.id] = true
			end
		end
		if (ud.seismicDistance or 0) > 0 then
			counter.seismicDefs[udid] = ud.seismicDistance
		end
	end
	for wdid, wd in pairs(WeaponDefs) do
		local wType = wd.type
		if
			(wType == "Cannon" or wType == "MissileLauncher" or wType == "StarburstLauncher" or wType == "AircraftBomb")
			and not wd.paralyzer
			and not counter.mineWeaponDefs[wdid]
		then
			local baseDmg = wd.damages and wd.damages[0] or 0
			local aoe = wd.damageAreaOfEffect or 0
			if baseDmg >= 25 and aoe >= 16 then
				counter.burrowExplosiveDefs[wdid] = {
					aoe = aoe,
					dmg = baseDmg,
				}
			end
		end
	end

	local FACTION_BUILD_SPECS = {
		{ factories = { "armvp", "armavp" }, radar = "armrad", mole = "armmole", dredge = "armdredge", seism = "armseism" },
		{ factories = { "corvp", "coravp" }, radar = "corrad", mole = "cormole", dredge = "cordredge", seism = "corseism" },
		{ factories = { "legvp", "legavp" }, radar = "legrad", mole = "legmole", dredge = "legdredge", seism = "legseism" },
	}

	-- Mole (Subterranean Sapper) tuning
	local MOLE = {
		DRILL_WORK_RANGE = 64,
		SUBMERGE_FRAMES = 22,
		PLANT_FRAMES = 26,
		RESURFACE_FRAMES = 22,
		TUNNEL_SPEED = 1.8,
		DRILL_BURROW_DEPTH = 26,
		CHARGE_METAL_COST = 35,
		CHARGE_ENERGY_COST = 350,
		MAX_CHARGES_PER_MOLE = 24,
		SURFACE_FUSE_DELAY = 120,
		SURFACE_CASCADE_STEP = 14,
		MANUAL_CASCADE_BASE = 10,
		MANUAL_CASCADE_STEP = 12,
		CHAIN_LINK_MAX_DIST = 140,
		AUTO_CLEAR_DIST = 96,
	}

	-- Trench blast geometry
	local TRENCH = {
		DEFAULT_HALF_LEN = 44,
		END_CAP_LEN = 20,
		MAX_HALF_LEN = 72,
		FLOOR_HALF_WIDTH = 12,
		WALL_HALF_WIDTH = 22,
		RIM_HALF_WIDTH = 46,
		DEPTH = 60,
		BERM_HEIGHT = 4.0,
		MIN_HEIGHT = -96,
		BLAST_RADIUS = 72,
		BLAST_CORE_RADIUS = 36,
		BLAST_DAMAGE = 950,
	}

	-- Dredge (Amphibious Earthmover) tuning
	local MAX_CARGO = 100
	local DIG_WORK_RANGE = 112
	local FILL_WORK_RANGE = 116
	local WORK_INTERVAL = 5
	local DIG_CARGO_PER_TICK = 12
	local DIG_TARGET_VOLUME_PER_TICK = 480
	local DUMP_TARGET_VOLUME_PER_TICK = 480
	local MAX_DIG_DEPTH_PER_TICK = 1.6
	local MAX_DIG_WALL_SLOPE = 0.38
	local MAX_DUMP_STEP_PER_TICK = 2.4
	local MAX_FULL_ZONE_GRADE = 200
	local WIDE_DIG_RADIUS = 144
	local FALLBACK_DIG_RADIUS = 96
	local MIN_DIG_HEIGHT = -48
	local MAX_DUMP_RAISE = 48

	local FILL_RADIUS = 64
	local FILL_RIM_RADIUS = 80
	local LEVEL_RADIUS = 76
	local LEVEL_INNER_RADIUS = 36
	local LEVEL_RESTORE_RADIUS = 64
	local LEVEL_MAX_SKIRT = 76
	local LEVEL_MAX_RADIUS = 132
	local LAND_EMBANKMENT_SLOPE = 0.32
	local TALL_SIDE_EMBANKMENT_SLOPE = 1.30
	local WATER_EMBANKMENT_SLOPE = 0.68
	local MAX_RAMP_GRADE = 0.30
	local LEVEL_STEP_PER_TICK = 9.5
	local LEVEL_TOLERANCE = 2.0
	local TARGET_BEACH_HEIGHT = 14
	local HOLE_ORIG_THRESHOLD = 5
	local HOLE_RIM_THRESHOLD = 6
	local WATER_THRESHOLD = 2
	local VERTEX_ELMOS_PER_CARGO = 40
	local DEFAULT_ZONE_RADIUS = 120

	local FX = {
		DUST_CEGS = { "dust_cloud", "dust_cloud_dirt_light", "dust_cloud_dirt", "dirtpoof" },
		SPLASH_CEGS = { "splash-medium", "splash-large", "watersplash_small" },
		RUMBLE_SOUNDS = {
			"sounds/atmos/lavarumbleshort1.wav",
			"sounds/atmos/lavarumbleshort2.wav",
			"sounds/atmos/lavarumbleshort3.wav",
		},
		WATER_SOUNDS = { "sounds/replies/waterex1.wav", "sounds/replies/waterex2.wav" },
	}

	local CMD_DESC = {
		-- Dedicated action names keep custom Order Menu labels/tooltips ("Plant Trench", "Detonate"),
		-- while gui_terraforming_pair.lua mirrors the player's loadunits/unloadunits hotkeys (J / U) onto them:
		DRILL = {
			id = CMD_DRILL_CHARGE,
			type = CMDTYPE.ICON_MAP,
			name = "Plant Trench",
			action = "drillcharge",
			cursor = "cursorattack",
			tooltip = "Click or drag a path to tunnel underground and plant linked trench explosives (35M / 350E each). Timer starts on surfacing.",
		},
		DETONATE = {
			id = CMD_DETONATE_CHARGES,
			type = CMDTYPE.ICON,
			name = "Detonate",
			action = "detonatecharges",
			tooltip = "Immediately detonate all already-planted charges (can blow partial paths mid-tunnel; hazard if Mole is within blast radius).",
		},
		AUTO_DET = {
			id = CMD_AUTO_DETONATE,
			type = CMDTYPE.ICON_MODE,
			name = "Detonation",
			action = "autodetonate",
			params = { 1, "detonateremote", "detonatetimed" },
			tooltip = "Toggle Surface Timer (charges arm automatically on surfacing) vs Manual Remote detonation only.",
		},
		-- Dedicated action names keep custom Order Menu labels/tooltips ("Load Area", "Level Path"),
		-- while gui_terraforming_pair.lua mirrors loadunits/unloadunits hotkeys (J / U) + E onto them:
		LOAD_AREA = {
			id = CMD_LOAD_AREA,
			type = CMDTYPE.ICON_AREA,
			name = "Load Area",
			action = "dredgeloadarea",
			cursor = "cursorload",
			tooltip = "Set dirt Loading Area (Load hotkey or E; click, drag circle, or Alt+drag box). Dredge smoothly excavates dirt here and auto-shuttles back while filling.",
		},
		LEVEL_PATH = {
			id = CMD_LEVEL_PATH,
			type = CMDTYPE.ICON_MAP,
			name = "Level Path",
			action = "dredgelevelpath",
			cursor = "cursorunload",
			tooltip = "Unload / Fill Path (Unload hotkey): drag a line to raise water, trenches, and low ground up to target elevation (never lowers higher terrain), auto-shuttling to Load Area until done.",
		},
	}

	local moleStates = {}
	local dredgeStates = {}
	local plantedCharges = {}
	local chainCarvedVerts = {}
	local nextChargeID = 1
	local nextChainID = 1
	local factoriesRegistered = false

	-- Reusable flat buffer for SetHeightMapFunc: x1, z1, h1, x2, z2, h2, ...
	local heightBuf = {}
	local heightBufCount = 0
	local batchTouchedWaterline = false
	-- Reusable flat buffer for smooth zone grading: x1, z1, h1, w1, ...
	local gradeBuf = {}
	local HOVER_CLASS = Game.speedModClasses and Game.speedModClasses.Hover
	local SHIP_CLASS = Game.speedModClasses and (Game.speedModClasses.Ship or Game.speedModClasses.Boat)

	local function applyHeightBufferWorker()
		for i = 0, heightBufCount - 1 do
			local base = i * 3
			local h = heightBuf[base + 3]
			if h == h then
				spSetHeightMap(heightBuf[base + 1], heightBuf[base + 2], h)
			end
		end
	end

	local function flushHeightBuffer(urgentWaterRefresh)
		if heightBufCount <= 0 then
			batchTouchedWaterline = false
			return
		end
		spSetHeightMapFunc(applyHeightBufferWorker)
		heightBufCount = 0
		if batchTouchedWaterline then
			batchTouchedWaterline = false
			SendToUnsynced(SYNC_WATER_DIRTY, urgentWaterRefresh and 1 or 0)
		end
	end

	local function pushHeightVertex(gx, gz, newH, prevH)
		local base = heightBufCount * 3
		heightBuf[base + 1] = gx
		heightBuf[base + 2] = gz
		heightBuf[base + 3] = newH
		heightBufCount = heightBufCount + 1
		if not batchTouchedWaterline then
			if prevH then
				if (prevH <= 8 and newH >= -8) or (prevH >= -8 and newH <= 8) then
					batchTouchedWaterline = true
				end
			elseif newH >= -12 and newH <= 12 then
				batchTouchedWaterline = true
			end
		end
	end

	local function clampMapX(x)
		return max(0, min(MAP_SIZE_X, x))
	end

	local function clampMapZ(z)
		return max(0, min(MAP_SIZE_Z, z))
	end

	local function gridBounds(cx, cz, radius)
		local x0 = floor(clampMapX(cx - radius) / SQUARE_SIZE) * SQUARE_SIZE
		local x1 = ceil(clampMapX(cx + radius) / SQUARE_SIZE) * SQUARE_SIZE
		local z0 = floor(clampMapZ(cz - radius) / SQUARE_SIZE) * SQUARE_SIZE
		local z1 = ceil(clampMapZ(cz + radius) / SQUARE_SIZE) * SQUARE_SIZE
		return x0, x1, z0, z1
	end

	function counter.sortedKeys(tbl)
		local keys = {}
		local n = 0
		for k in pairs(tbl) do
			n = n + 1
			keys[n] = k
		end
		if n > 1 then
			table.sort(keys)
		end
		return keys, n
	end

	local function broadcastCharges()
		local payload = {}
		local idx = 0
		local chargeIDs, nCharges = counter.sortedKeys(plantedCharges)
		for i = 1, nCharges do
			local c = plantedCharges[chargeIDs[i]]
			if c then
				idx = idx + 1
				payload[idx] = {
					id = c.id,
					chainID = c.chainID,
					prevChargeID = c.prevChargeID or 0,
					teamID = c.teamID,
					ownerID = c.ownerID,
					x = c.x,
					z = c.z,
					dirX = c.dirX,
					dirZ = c.dirZ,
					halfLen = c.halfLen,
					detonateFrame = c.detonateFrame or 0,
				}
			end
		end
		_G.TerraformingChargesSnapshot = payload
		SendToUnsynced(SYNC_CHARGES)
	end

	local function broadcastZones()
		local payload = {}
		local idx = 0
		local dredgeIDs, nDredges = counter.sortedKeys(dredgeStates)
		for i = 1, nDredges do
			local unitID = dredgeIDs[i]
			local st = dredgeStates[unitID]
			if st and st.dirtZone and spValidUnitID(unitID) then
				local z = st.dirtZone
				idx = idx + 1
				payload[idx] = {
					unitID = unitID,
					teamID = spGetUnitTeam(unitID),
					cx = z.cx,
					cz = z.cz,
					isRect = z.isRect and 1 or 0,
					halfW = z.halfW or z.radius,
					halfH = z.halfH or z.radius,
					radius = z.radius,
				}
			end
		end
		_G.TerraformingZonesSnapshot = payload
		SendToUnsynced(SYNC_ZONES)
	end

	local function registerFactoryBuildOptions()
		if factoriesRegistered or not GG.DynamicBuildOptions then
			return
		end
		-- Register faction-matched Mole & Dredge in T1/T2 Vehicle Plants, and Seismic Sensor on T1 Radar builders
		local radarToSeism = {}
		for _, spec in ipairs(FACTION_BUILD_SPECS) do
			local moleDef = UnitDefNames[spec.mole]
			local dredgeDef = UnitDefNames[spec.dredge]
			local seismDef = UnitDefNames[spec.seism]
			local radarDef = UnitDefNames[spec.radar]
			for _, factoryName in ipairs(spec.factories) do
				local fDef = UnitDefNames[factoryName]
				if fDef then
					if moleDef then
						GG.DynamicBuildOptions.Add(moleDef.id, fDef.id)
					end
					if dredgeDef then
						GG.DynamicBuildOptions.Add(dredgeDef.id, fDef.id)
					end
				end
			end
			if radarDef and seismDef then
				radarToSeism[radarDef.id] = seismDef.id
			end
		end
		local udIDs, nUD = counter.sortedKeys(UnitDefs)
		for u = 1, nUD do
			local udid = udIDs[u]
			local ud = UnitDefs[udid]
			if ud and ud.buildOptions then
				for i = 1, #ud.buildOptions do
					local seismID = radarToSeism[ud.buildOptions[i]]
					if seismID then
						GG.DynamicBuildOptions.Add(seismID, udid)
						break
					end
				end
			end
		end
		factoriesRegistered = true
	end

	function counter.registerUnit(unitID, unitDefID)
		if counter.mineDefs[unitDefID] then
			counter.activeMines[unitID] = {
				allyTeam = Spring.GetUnitAllyTeam(unitID),
				triggerRange = counter.mineDefs[unitDefID],
			}
		end
		if counter.seismicDefs[unitDefID] then
			counter.activeSensors[unitID] = {
				allyTeam = Spring.GetUnitAllyTeam(unitID),
				range = counter.seismicDefs[unitDefID],
			}
		end
	end

	function counter.updateMinesVsMoles()
		local moleIDs, nMoles = counter.sortedKeys(moleStates)
		for m = 1, nMoles do
			local moleID = moleIDs[m]
			local mState = moleStates[moleID]
			if mState and spValidUnitID(moleID) and not spGetUnitIsDead(moleID) then
				local mx, mz
				if mState.tunnel then
					mx, mz = mState.tunnel.x, mState.tunnel.z
				else
					local ux, _, uz = spGetUnitPosition(moleID)
					mx, mz = ux, uz
				end
				if mx then
					local moleAlly = Spring.GetUnitAllyTeam(moleID)
					local nearby = spGetUnitsInCylinder(mx, mz, counter.MAX_MINE_SCAN_RANGE)
					for i = 1, #nearby do
						local mineID = nearby[i]
						local mine = counter.activeMines[mineID]
						if mine and mine.allyTeam ~= moleAlly and spValidUnitID(mineID) and not spGetUnitIsDead(mineID) then
							local stunned = Spring.GetUnitIsStunned(mineID)
							local states = Spring.GetUnitStates(mineID)
							if not stunned and states and states.firestate == 2 then
								local minex, _, minez = spGetUnitPosition(mineID)
								if minex then
									local dx = mx - minex
									local dz = mz - minez
									local trigRange = max(counter.MINE_MOLE_MIN_RANGE, mine.triggerRange * counter.MINE_MOLE_RANGE_MULT)
									if dx * dx + dz * dz <= trigRange * trigRange then
										counter.activeMines[mineID] = nil
										Spring.DestroyUnit(mineID, false, false)
										if spValidUnitID(moleID) and not spGetUnitIsDead(moleID) then
											spAddUnitDamage(moleID, counter.MINE_MOLE_LETHAL_DAMAGE, 0, mineID)
										end
										break
									end
								end
							end
						end
					end
				end
			end
		end
	end

	function counter.updateSeismicSensors(frame)
		local contacts = {}
		local idx = 0
		local moleIDs, nMoles = counter.sortedKeys(moleStates)
		local sensorIDs, nSensors = counter.sortedKeys(counter.activeSensors)
		for m = 1, nMoles do
			local moleID = moleIDs[m]
			local mState = moleStates[moleID]
			if mState and mState.tunnel and spValidUnitID(moleID) and not spGetUnitIsDead(moleID) then
				local mx, mz = mState.tunnel.x, mState.tunnel.z
				local moleAlly = Spring.GetUnitAllyTeam(moleID)
				local detectedByAlly = {}
				for s = 1, nSensors do
					local sensorID = sensorIDs[s]
					local sensor = counter.activeSensors[sensorID]
					if sensor and sensor.allyTeam ~= moleAlly and not detectedByAlly[sensor.allyTeam] then
						if spValidUnitID(sensorID) and not spGetUnitIsDead(sensorID) then
							local stunned = Spring.GetUnitIsStunned(sensorID)
							local states = Spring.GetUnitStates(sensorID)
							if not stunned and states and states.active ~= false then
								local sTeam = spGetUnitTeam(sensorID)
								local curE = spGetTeamResources(sTeam, "energy") or 0
								if curE >= 1 then
									local sx, _, sz = spGetUnitPosition(sensorID)
									if sx then
										local dx = mx - sx
										local dz = mz - sz
										if dx * dx + dz * dz <= sensor.range * sensor.range then
											detectedByAlly[sensor.allyTeam] = true
											idx = idx + 1
											contacts[idx] = {
												x = mx,
												z = mz,
												allyTeam = sensor.allyTeam,
												moleID = moleID,
												mode = mState.tunnel.mode,
												frame = frame,
											}
										end
									end
								end
							end
						else
							counter.activeSensors[sensorID] = nil
						end
					end
				end
			end
		end

		counter.seismicContacts = contacts
		if idx > 0 or counter.hadSeismicContacts then
			counter.hadSeismicContacts = (idx > 0)
			_G.TerraformingSeismicSnapshot = contacts
			SendToUnsynced(SYNC_SEISMIC)
		end
	end

	local function spawnDirtOrWaterFX(cx, cz, radius, count, playSound)
		local centerH = spGetGroundHeight(cx, cz)
		local isWater = centerH <= 0
		for _ = 1, count do
			local angle = random() * 2 * pi
			local dist = random() * radius * 0.85
			local fx = clampMapX(cx + cos(angle) * dist)
			local fz = clampMapZ(cz + sin(angle) * dist)
			local fy = spGetGroundHeight(fx, fz)
			if isWater or fy <= 0 then
				local ceg = FX.SPLASH_CEGS[random(1, #FX.SPLASH_CEGS)]
				local scale = radius * (0.0008 + random() * 0.0014)
				spSpawnCEG(ceg, fx, max(0, fy) + 2, fz, 0, 0.35 + random() * 0.35, 0, scale, 0)
			else
				local ceg = FX.DUST_CEGS[random(1, #FX.DUST_CEGS)]
				local scale = radius * (0.012 + random() * 0.025)
				spSpawnCEG(ceg, fx, fy + 2, fz, 0, 0.5 + random() * 0.7, 0, scale, 0)
			end
		end
		if playSound then
			if isWater then
				spPlaySoundFile(FX.WATER_SOUNDS[random(1, #FX.WATER_SOUNDS)], 1.2, cx, 0, cz, "sfx")
			else
				spPlaySoundFile(FX.RUMBLE_SOUNDS[random(1, #FX.RUMBLE_SOUNDS)], 1.2, cx, max(0, centerH), cz, "sfx")
			end
		end
	end

	----------------------------------------------------------------------------
	-- MOLE (SUBTERRANEAN TRENCH SAPPER)
	----------------------------------------------------------------------------

	local function getUnitChargeCount(unitID)
		local state = moleStates[unitID]
		if not state then
			return 0
		end
		local count = 0
		for chargeID in pairs(state.charges) do
			if plantedCharges[chargeID] then
				count = count + 1
			else
				state.charges[chargeID] = nil
			end
		end
		return count
	end

	local function syncMoleRulesParams(unitID)
		local state = moleStates[unitID]
		if not state or not spValidUnitID(unitID) then
			return
		end
		spSetUnitRulesParam(unitID, "mole_charges", getUnitChargeCount(unitID))
		spSetUnitRulesParam(unitID, "mole_drilling", state.tunnel and 1 or 0)
		spSetUnitRulesParam(unitID, "mole_progress", state.tunnel and state.tunnel.progress or 0)
	end

	local function syncDredgeRulesParams(unitID)
		local state = dredgeStates[unitID]
		if not state or not spValidUnitID(unitID) then
			return
		end
		spSetUnitRulesParam(unitID, "earth_cargo", floor(state.cargo + 0.5))
		spSetUnitRulesParam(unitID, "earth_cargo_max", MAX_CARGO)
		spSetUnitRulesParam(unitID, "has_dirt_zone", state.dirtZone and 1 or 0)
	end

	local function armMoleCharges(unitID, baseDelay, stepDelay, onlyUnarmed)
		local state = moleStates[unitID]
		if not state then
			return 0
		end
		local list = {}
		for chargeID in pairs(state.charges) do
			local c = plantedCharges[chargeID]
			if c then
				if (not onlyUnarmed) or (not c.detonateFrame) then
					list[#list + 1] = c
				end
			else
				state.charges[chargeID] = nil
			end
		end
		table.sort(list, function(a, b)
			return a.id < b.id
		end)
		local frame = spGetGameFrame()
		-- Chain one charge at a time at a dramatic, steady cadence (spreads RecalcArea & CEG load cleanly over time)
		for i = 1, #list do
			local targetFrame = frame + baseDelay + (i - 1) * stepDelay
			if not list[i].detonateFrame or targetFrame < list[i].detonateFrame then
				list[i].detonateFrame = targetFrame
			end
		end
		if #list > 0 then
			broadcastCharges()
		end
		return #list
	end

	function counter.distToSegment(px, pz, x1, z1, x2, z2)
		local vx = x2 - x1
		local vz = z2 - z1
		local lenSq = vx * vx + vz * vz
		if lenSq <= 1e-4 then
			local dx = px - x1
			local dz = pz - z1
			return sqrt(dx * dx + dz * dz)
		end
		local t = ((px - x1) * vx + (pz - z1) * vz) / lenSq
		if t < 0 then
			t = 0
		elseif t > 1 then
			t = 1
		end
		local rx = px - (x1 + vx * t)
		local rz = pz - (z1 + vz * t)
		return sqrt(rx * rx + rz * rz)
	end

	-- Computes the exact 2-segment polyline joint (ax,az) -> (cx,cz) -> (bx,bz) owned by a charge
	-- Linked segments meet collinearly at mid(prev,C) and mid(C,next) with zero corner stubs or jagged overlaps.
	function counter.getChargePolyline(charge)
		local cx, cz = charge.x, charge.z
		local hasPrev = charge.prevX ~= nil and charge.prevZ ~= nil
		local hasNext = charge.nextX ~= nil and charge.nextZ ~= nil
		local ax, az, bx, bz

		if hasPrev and hasNext then
			ax = (charge.prevX + cx) * 0.5
			az = (charge.prevZ + cz) * 0.5
			bx = (cx + charge.nextX) * 0.5
			bz = (cz + charge.nextZ) * 0.5
		elseif hasNext then
			local dx = charge.nextX - cx
			local dz = charge.nextZ - cz
			local d = sqrt(dx * dx + dz * dz)
			local ux = d > 0.1 and (dx / d) or (charge.dirX or 1)
			local uz = d > 0.1 and (dz / d) or (charge.dirZ or 0)
			ax = clampMapX(cx - ux * TRENCH.END_CAP_LEN)
			az = clampMapZ(cz - uz * TRENCH.END_CAP_LEN)
			bx = (cx + charge.nextX) * 0.5
			bz = (cz + charge.nextZ) * 0.5
		elseif hasPrev then
			local dx = cx - charge.prevX
			local dz = cz - charge.prevZ
			local d = sqrt(dx * dx + dz * dz)
			local ux = d > 0.1 and (dx / d) or (charge.dirX or 1)
			local uz = d > 0.1 and (dz / d) or (charge.dirZ or 0)
			ax = (charge.prevX + cx) * 0.5
			az = (charge.prevZ + cz) * 0.5
			bx = clampMapX(cx + ux * TRENCH.END_CAP_LEN)
			bz = clampMapZ(cz + uz * TRENCH.END_CAP_LEN)
		else
			local halfLen = charge.halfLen or TRENCH.DEFAULT_HALF_LEN
			local ux = charge.dirX or 1
			local uz = charge.dirZ or 0
			ax = clampMapX(cx - ux * halfLen)
			az = clampMapZ(cz - uz * halfLen)
			bx = clampMapX(cx + ux * halfLen)
			bz = clampMapZ(cz + uz * halfLen)
		end
		return ax, az, bx, bz
	end

	local function carveTrench(cx, cz, ax, az, bx, bz, chainID, deferFlush)
		if not MAP_DAMAGE_ENABLED then
			local frame = spGetGameFrame()
			if not counter.lastMapDamageWarnFrame or (frame - counter.lastMapDamageWarnFrame) >= 90 then
				counter.lastMapDamageWarnFrame = frame
				spEcho("[Trench Warfare] Terrain deformation is disabled on this map (map is notDeformable or Disable Map Deformation is enabled).")
			end
			return false
		end

		local chainCache = nil
		if chainID then
			chainCache = chainCarvedVerts[chainID]
			if not chainCache then
				chainCache = {}
				chainCarvedVerts[chainID] = chainCache
			end
		end

		local maxRim = TRENCH.RIM_HALF_WIDTH + 5
		local pad = maxRim + SQUARE_SIZE
		local x0 = floor(clampMapX(min(ax, cx, bx) - pad) / SQUARE_SIZE) * SQUARE_SIZE
		local x1 = ceil(clampMapX(max(ax, cx, bx) + pad) / SQUARE_SIZE) * SQUARE_SIZE
		local z0 = floor(clampMapZ(min(az, cz, bz) - pad) / SQUARE_SIZE) * SQUARE_SIZE
		local z1 = ceil(clampMapZ(max(az, cz, bz) + pad) / SQUARE_SIZE) * SQUARE_SIZE
		if not deferFlush then
			heightBufCount = 0
			counter.batchPendingH = {}
		end

		local distToSeg = counter.distToSegment
		local pendingH = counter.batchPendingH
		for gz = z0, z1, SQUARE_SIZE do
			local pendingRow = pendingH[gz]
			local chainRow = chainCache and chainCache[gz]
			for gx = x0, x1, SQUARE_SIZE do
				local d1 = distToSeg(gx, gz, ax, az, cx, cz)
				local d2 = distToSeg(gx, gz, cx, cz, bx, bz)
				local dist = d1 < d2 and d1 or d2

				if dist <= maxRim then
					-- Smooth deterministic world-space noise for slightly raised, naturally irregular earthen rims
					local n1 = sin(gx * 0.055 + gz * 0.041) * cos(gx * 0.037 - gz * 0.063)
					local n2 = sin(gx * 0.113 - gz * 0.097)
					local edgeNoise = n1 * 0.65 + n2 * 0.35
					local wallW = TRENCH.WALL_HALF_WIDTH + edgeNoise * 1.8
					local rimW = TRENCH.RIM_HALF_WIDTH + edgeNoise * 4.0

					if dist <= rimW then
						local curH = pendingRow and pendingRow[gx]
						if curH == nil then
							curH = spGetGroundHeight(gx, gz)
						end
						local baseH = curH
						if chainCache then
							if not chainRow then
								chainRow = {}
								chainCache[gz] = chainRow
							end
							if chainRow[gx] == nil then
								chainRow[gx] = curH
							else
								baseH = chainRow[gx]
							end
						end

						local newH = curH
						if dist <= TRENCH.FLOOR_HALF_WIDTH then
							local target = max(TRENCH.MIN_HEIGHT, baseH - TRENCH.DEPTH)
							newH = min(curH, target)
						elseif dist < wallW then
							local t = (dist - TRENCH.FLOOR_HALF_WIDTH) / (wallW - TRENCH.FLOOR_HALF_WIDTH)
							local drop = TRENCH.DEPTH * (1 - t)
							local target = max(TRENCH.MIN_HEIGHT, baseH - drop)
							newH = min(curH, target)
						elseif baseH > 2 and curH >= baseH - 1 then
							local t = (dist - wallW) / (rimW - wallW)
							local s = sin(pi * t)
							local bermScale = 0.62 + 0.46 * (0.5 + 0.5 * (n1 * 0.7 - n2 * 0.3))
							local berm = s * s * TRENCH.BERM_HEIGHT * bermScale
							newH = max(curH, baseH + berm)
						end
						if abs(newH - curH) > 0.25 then
							if not pendingRow then
								pendingRow = {}
								pendingH[gz] = pendingRow
							end
							pendingRow[gx] = newH
							pushHeightVertex(gx, gz, newH, curH)
						end
					end
				end
			end
		end

		if not deferFlush then
			flushHeightBuffer(false)
		end
		return true
	end

	local function detonateCharge(chargeID, deferFlush, batchIndex)
		local charge = plantedCharges[chargeID]
		if not charge then
			return false
		end
		plantedCharges[chargeID] = nil

		local ownerState = moleStates[charge.ownerID]
		if ownerState then
			ownerState.charges[chargeID] = nil
			if ownerState.lastChargeID == chargeID then
				ownerState.lastChargeID = nil
			end
			syncMoleRulesParams(charge.ownerID)
		end

		local cx, cz = charge.x, charge.z
		local preH = spGetGroundHeight(cx, cz)
		local ax, az, bx, bz = counter.getChargePolyline(charge)

		carveTrench(cx, cz, ax, az, bx, bz, charge.chainID, deferFlush)

		if charge.chainID and chainCarvedVerts[charge.chainID] then
			local anyLeft = false
			for _, other in pairs(plantedCharges) do
				if other.chainID == charge.chainID then
					anyLeft = true
					break
				end
			end
			if not anyLeft then
				chainCarvedVerts[charge.chainID] = nil
			end
		end

		-- Dramatic demolition visuals along the actual polyline (high impact, without heavy dust_cloud overdraw)
		local postH = preH - TRENCH.DEPTH
		local fxY = max(0, preH) + 6
		spSpawnCEG("genericshellexplosion-large-bomb", cx, fxY, cz, 0, 1, 0, 16, 0)
		local flankPts = {
			{ (ax + cx) * 0.5, (az + cz) * 0.5 },
			{ (cx + bx) * 0.5, (cz + bz) * 0.5 },
		}
		for i = 1, 2 do
			local ex = clampMapX(flankPts[i][1])
			local ez = clampMapZ(flankPts[i][2])
			local ey = spGetGroundHeight(ex, ez)
			spSpawnCEG("genericshellexplosion-medium", ex, max(0, ey) + 4, ez, 0, 1, 0, 12, 0)
			if ey <= 0 or postH <= 0 then
				spSpawnCEG("splash-medium", ex, max(0, ey) + 2, ez, 0, 0.5, 0, 0.05, 0)
			else
				spSpawnCEG("dirtpopup", ex, ey + 2, ez, 0, 0.8, 0, 0.65, 0)
			end
		end

		local frame = spGetGameFrame()
		if frame - counter.lastBlastSoundFrame >= 8 then
			counter.lastBlastSoundFrame = frame
			spPlaySoundFile(FX.RUMBLE_SOUNDS[random(1, #FX.RUMBLE_SOUNDS)], 2.5, cx, max(0, preH), cz, "sfx")
			if postH <= 0 then
				spPlaySoundFile(FX.WATER_SOUNDS[random(1, #FX.WATER_SOUNDS)], 2.0, cx, 0, cz, "sfx")
			end
		end

		local hitUnits = {}
		local function applyBlastToUnit(victimID, ux, uz)
			if hitUnits[victimID] or blastReveal.entries[victimID] or not spValidUnitID(victimID) then
				return
			end
			local dx = ux - cx
			local dz = uz - cz
			local d = sqrt(dx * dx + dz * dz)
			if d <= TRENCH.BLAST_RADIUS then
				hitUnits[victimID] = true
				local dmg
				if d <= TRENCH.BLAST_CORE_RADIUS then
					dmg = TRENCH.BLAST_DAMAGE
				else
					local t = (d - TRENCH.BLAST_CORE_RADIUS) / (TRENCH.BLAST_RADIUS - TRENCH.BLAST_CORE_RADIUS)
					dmg = TRENCH.BLAST_DAMAGE * max(0.2, 1 - t * 0.8)
				end
				local attackerID = (charge.ownerID and spValidUnitID(charge.ownerID)) and charge.ownerID or nil
				spAddUnitDamage(victimID, dmg, 0, attackerID)
			end
		end

		local nearbyUnits = spGetUnitsInCylinder(cx, cz, TRENCH.BLAST_RADIUS)
		for i = 1, #nearbyUnits do
			local victimID = nearbyUnits[i]
			if spValidUnitID(victimID) then
				local ux, _, uz = spGetUnitPosition(victimID)
				if ux then
					applyBlastToUnit(victimID, ux, uz)
				end
			end
		end

		local moleIDs, nMoles = counter.sortedKeys(moleStates)
		for m = 1, nMoles do
			local moleID = moleIDs[m]
			local mState = moleStates[moleID]
			if mState and mState.tunnel and not hitUnits[moleID] and spValidUnitID(moleID) then
				applyBlastToUnit(moleID, mState.tunnel.x, mState.tunnel.z)
			end
		end

		-- Brief overhead LOS flash over the carved trench segment so Recoil's LOS-gated
		-- heightmap renderer immediately updates the visual terrain mesh for the owning
		-- alliance even on steep cliffs or outside the Mole's current sight radius.
		blastReveal.spawn(charge.teamID, cx, cz)

		if not deferFlush then
			broadcastCharges()
		end
		return true
	end

	local function plantChargeAtCurrentPoint(unitID, cx, cz)
		local state = moleStates[unitID]
		if not state or not state.tunnel then
			return nil
		end
		if getUnitChargeCount(unitID) >= MOLE.MAX_CHARGES_PER_MOLE then
			spEcho("[Mole] Maximum planted charges reached (" .. MOLE.MAX_CHARGES_PER_MOLE .. ").")
			return nil
		end

		local teamID = spGetUnitTeam(unitID)
		local curMetal = spGetTeamResources(teamID, "metal") or 0
		local curEnergy = spGetTeamResources(teamID, "energy") or 0
		if curMetal < MOLE.CHARGE_METAL_COST or curEnergy < MOLE.CHARGE_ENERGY_COST then
			spEcho("[Mole] Insufficient resources to plant charge (need 35M / 350E).")
			return nil
		end
		spUseTeamResource(teamID, "metal", MOLE.CHARGE_METAL_COST)
		spUseTeamResource(teamID, "energy", MOLE.CHARGE_ENERGY_COST)

		local tunnel = state.tunnel
		local dirX, dirZ
		local halfLen = TRENCH.DEFAULT_HALF_LEN
		local prevChargeID = nil
		local prevX, prevZ = nil, nil

		local prevCharge = state.lastChargeID and plantedCharges[state.lastChargeID]
		if prevCharge and prevCharge.chainID == tunnel.chainID then
			local dx = cx - prevCharge.x
			local dz = cz - prevCharge.z
			local dist = sqrt(dx * dx + dz * dz)
			if dist >= 16 and dist <= MOLE.CHAIN_LINK_MAX_DIST then
				dirX = dx / dist
				dirZ = dz / dist
				prevChargeID = prevCharge.id
				prevX, prevZ = prevCharge.x, prevCharge.z
				local linkedHalfLen = max(TRENCH.DEFAULT_HALF_LEN, min(TRENCH.MAX_HALF_LEN, dist * 0.56))
				halfLen = linkedHalfLen
				prevCharge.nextX = cx
				prevCharge.nextZ = cz
				prevCharge.halfLen = max(prevCharge.halfLen or TRENCH.DEFAULT_HALF_LEN, linkedHalfLen)
			end
		end

		if not dirX then
			local cmds = spGetUnitCommands(unitID, 2)
			local nextCmd = cmds and cmds[2]
			if nextCmd and nextCmd.id == CMD_DRILL_CHARGE and nextCmd.params and #nextCmd.params >= 3 then
				local dx = nextCmd.params[1] - cx
				local dz = nextCmd.params[3] - cz
				local dist = sqrt(dx * dx + dz * dz)
				if dist >= 16 and dist <= MOLE.CHAIN_LINK_MAX_DIST then
					dirX = dx / dist
					dirZ = dz / dist
					halfLen = max(TRENCH.DEFAULT_HALF_LEN, min(TRENCH.MAX_HALF_LEN, dist * 0.56))
				end
			end
		end

		if not dirX then
			local heading = spGetUnitHeading(unitID) or 0
			local rad = heading * pi / 32768
			dirX = cos(rad)
			dirZ = -sin(rad)
		end

		tunnel.lastDirX = dirX
		tunnel.lastDirZ = dirZ

		local frame = spGetGameFrame()
		local chargeID = nextChargeID
		nextChargeID = nextChargeID + 1

		plantedCharges[chargeID] = {
			id = chargeID,
			chainID = tunnel.chainID,
			prevChargeID = prevChargeID,
			prevX = prevX,
			prevZ = prevZ,
			nextX = nil,
			nextZ = nil,
			ownerID = unitID,
			teamID = teamID,
			x = cx,
			z = cz,
			dirX = dirX,
			dirZ = dirZ,
			halfLen = halfLen,
			plantedFrame = frame,
			detonateFrame = nil,
		}
		if prevCharge and prevChargeID then
			prevCharge.nextChargeID = chargeID
		end
		state.charges[chargeID] = true
		state.lastChargeID = chargeID

		syncMoleRulesParams(unitID)
		broadcastCharges()
		return chargeID
	end

	local function beginSurfacing(unitID, state, frame, finishOrderOnSurface)
		local tunnel = state.tunnel
		if not tunnel or tunnel.mode == "resurfacing" then
			return
		end
		tunnel.mode = "resurfacing"
		tunnel.phaseStartFrame = frame
		tunnel.finishOrderOnSurface = finishOrderOnSurface
		tunnel.progress = 0
		spawnDirtOrWaterFX(tunnel.x, tunnel.z, 20, 4, false)
		syncMoleRulesParams(unitID)
	end

	local function finishSurfacing(unitID, state)
		local tunnel = state.tunnel
		if not tunnel then
			return
		end
		local sx, sz = tunnel.x, tunnel.z
		local exitDirX, exitDirZ = tunnel.lastDirX, tunnel.lastDirZ
		local finishOrder = tunnel.finishOrderOnSurface
		state.tunnel = nil

		if not spValidUnitID(unitID) then
			return
		end

		local groundY = spGetGroundHeight(sx, sz)
		mcSetPosition(unitID, sx, groundY, sz)
		mcDisable(unitID)
		spSetUnitCloak(unitID, false)
		spSetUnitStealth(unitID, false)
		spawnDirtOrWaterFX(sx, sz, 22, 5, false)

		if finishOrder then
			spUnitFinishCommand(unitID)
		end

		if state.autoDetonate then
			local armedCount = armMoleCharges(unitID, MOLE.SURFACE_FUSE_DELAY, MOLE.SURFACE_CASCADE_STEP, true)
			if armedCount > 0 and (spGetUnitCommandCount(unitID) or 0) == 0 then
				local rx = exitDirX or 1
				local rz = exitDirZ or 0
				local clearX = clampMapX(sx + rx * MOLE.AUTO_CLEAR_DIST)
				local clearZ = clampMapZ(sz + rz * MOLE.AUTO_CLEAR_DIST)
				spGiveOrderToUnit(unitID, CMD.MOVE, { clearX, spGetGroundHeight(clearX, clearZ), clearZ }, 0)
			end
		end

		syncMoleRulesParams(unitID)
	end

	local function startSubmerging(unitID, tx, tz, cmdTag)
		local state = moleStates[unitID]
		if not state then
			return false
		end
		if getUnitChargeCount(unitID) >= MOLE.MAX_CHARGES_PER_MOLE then
			spEcho("[Mole] Maximum planted charges reached (" .. MOLE.MAX_CHARGES_PER_MOLE .. "). Detonate existing charges first.")
			return false
		end
		local teamID = spGetUnitTeam(unitID)
		local curMetal = spGetTeamResources(teamID, "metal") or 0
		local curEnergy = spGetTeamResources(teamID, "energy") or 0
		if curMetal < MOLE.CHARGE_METAL_COST or curEnergy < MOLE.CHARGE_ENERGY_COST then
			return false
		end

		local groundY = spGetGroundHeight(tx, tz)
		local frame = spGetGameFrame()
		local chainID = nextChainID
		nextChainID = nextChainID + 1

		mcEnable(unitID)
		mcSetPosition(unitID, tx, groundY, tz)
		spSetUnitStealth(unitID, true)
		spSetUnitCloak(unitID, 2)

		state.tunnel = {
			mode = "submerging",
			x = tx,
			z = tz,
			targetX = tx,
			targetZ = tz,
			cmdTag = cmdTag,
			phaseStartFrame = frame,
			progress = 0,
			chainID = chainID,
			lastDirX = nil,
			lastDirZ = nil,
			finishOrderOnSurface = true,
		}
		spawnDirtOrWaterFX(tx, tz, 22, 6, true)
		syncMoleRulesParams(unitID)
		return true
	end

	local function updateMoleTunnel(unitID, state, frame)
		local tunnel = state.tunnel
		if not tunnel then
			return
		end

		if tunnel.mode ~= "resurfacing" then
			local curCmdID, _, curTag = spGetUnitCurrentCommand(unitID)
			if curCmdID ~= CMD_DRILL_CHARGE or (tunnel.cmdTag and curTag ~= tunnel.cmdTag) then
				beginSurfacing(unitID, state, frame, false)
				return
			end
		end

		if tunnel.mode == "submerging" then
			local elapsed = frame - tunnel.phaseStartFrame
			local frac = min(1, max(0, elapsed / MOLE.SUBMERGE_FRAMES))
			tunnel.progress = frac
			local gy = spGetGroundHeight(tunnel.x, tunnel.z)
			mcSetPosition(unitID, tunnel.x, gy - MOLE.DRILL_BURROW_DEPTH * frac, tunnel.z)
			if elapsed > 0 and elapsed % 11 == 0 then
				spawnDirtOrWaterFX(tunnel.x, tunnel.z, 18, 3, false)
			end
			if elapsed >= MOLE.SUBMERGE_FRAMES then
				tunnel.mode = "planting"
				tunnel.phaseStartFrame = frame
				tunnel.progress = 0
			end
			syncMoleRulesParams(unitID)
			return
		end

		if tunnel.mode == "planting" then
			local elapsed = frame - tunnel.phaseStartFrame
			tunnel.progress = min(1, max(0, elapsed / MOLE.PLANT_FRAMES))
			local gy = spGetGroundHeight(tunnel.x, tunnel.z)
			mcSetPosition(unitID, tunnel.x, gy - MOLE.DRILL_BURROW_DEPTH, tunnel.z)
			if elapsed > 0 and elapsed < MOLE.PLANT_FRAMES and elapsed % 13 == 0 then
				spawnDirtOrWaterFX(tunnel.x, tunnel.z, 18, 3, true)
			end
			if elapsed >= MOLE.PLANT_FRAMES then
				local teamID = spGetUnitTeam(unitID)
				local curMetal = spGetTeamResources(teamID, "metal") or 0
				local curEnergy = spGetTeamResources(teamID, "energy") or 0
				if curMetal < MOLE.CHARGE_METAL_COST or curEnergy < MOLE.CHARGE_ENERGY_COST then
					-- Hold underground until enough M/E arrives so resource stalls never skip nodes or break the trench chain
					tunnel.progress = 1
					if not tunnel.lastStallWarnFrame or (frame - tunnel.lastStallWarnFrame) >= 150 then
						tunnel.lastStallWarnFrame = frame
						spEcho("[Mole] Waiting for resources to plant charge (need " .. MOLE.CHARGE_METAL_COST .. "M / " .. MOLE.CHARGE_ENERGY_COST .. "E)...")
					end
					syncMoleRulesParams(unitID)
					return
				end
				tunnel.lastStallWarnFrame = nil
				local plantedID = plantChargeAtCurrentPoint(unitID, tunnel.x, tunnel.z)
				local cmds = spGetUnitCommands(unitID, 2)
				local nextCmd = cmds and cmds[2]
				if
					plantedID
					and nextCmd
					and nextCmd.id == CMD_DRILL_CHARGE
					and nextCmd.params
					and #nextCmd.params >= 3
					and getUnitChargeCount(unitID) < MOLE.MAX_CHARGES_PER_MOLE
				then
					local nx = clampMapX(nextCmd.params[1])
					local nz = clampMapZ(nextCmd.params[3])
					spUnitFinishCommand(unitID)
					local newCmdID, _, newTag = spGetUnitCurrentCommand(unitID)
					if newCmdID == CMD_DRILL_CHARGE then
						tunnel.mode = "tunneling"
						tunnel.targetX = nx
						tunnel.targetZ = nz
						tunnel.cmdTag = newTag
						tunnel.phaseStartFrame = frame
						tunnel.progress = -1
						syncMoleRulesParams(unitID)
						return
					end
				end
				beginSurfacing(unitID, state, frame, true)
			else
				syncMoleRulesParams(unitID)
			end
			return
		end

		if tunnel.mode == "tunneling" then
			local dx = tunnel.targetX - tunnel.x
			local dz = tunnel.targetZ - tunnel.z
			local dist = sqrt(dx * dx + dz * dz)

			if dist <= MOLE.TUNNEL_SPEED then
				tunnel.x = tunnel.targetX
				tunnel.z = tunnel.targetZ
				local gy = spGetGroundHeight(tunnel.x, tunnel.z)
				mcSetPosition(unitID, tunnel.x, gy - MOLE.DRILL_BURROW_DEPTH, tunnel.z)
				tunnel.mode = "planting"
				tunnel.phaseStartFrame = frame
				tunnel.progress = 0
				syncMoleRulesParams(unitID)
				return
			end

			local nx = dx / dist
			local nz = dz / dist
			tunnel.x = clampMapX(tunnel.x + nx * MOLE.TUNNEL_SPEED)
			tunnel.z = clampMapZ(tunnel.z + nz * MOLE.TUNNEL_SPEED)
			tunnel.lastDirX = nx
			tunnel.lastDirZ = nz
			local gy = spGetGroundHeight(tunnel.x, tunnel.z)
			mcSetPosition(unitID, tunnel.x, gy - MOLE.DRILL_BURROW_DEPTH, tunnel.z)
			mcSetRotation(unitID, 0, atan2(nx, nz), 0)

			local elapsed = frame - tunnel.phaseStartFrame
			tunnel.progress = -1
			if elapsed > 0 and elapsed % 12 == 0 then
				spawnDirtOrWaterFX(tunnel.x, tunnel.z, 16, 3, elapsed % 36 == 0)
			end
			syncMoleRulesParams(unitID)
			return
		end

		if tunnel.mode == "resurfacing" then
			local elapsed = frame - tunnel.phaseStartFrame
			local frac = min(1, max(0, elapsed / MOLE.RESURFACE_FRAMES))
			tunnel.progress = frac
			local gy = spGetGroundHeight(tunnel.x, tunnel.z)
			mcSetPosition(unitID, tunnel.x, gy - MOLE.DRILL_BURROW_DEPTH * (1 - frac), tunnel.z)
			if elapsed >= MOLE.RESURFACE_FRAMES then
				finishSurfacing(unitID, state)
			else
				syncMoleRulesParams(unitID)
			end
		end
	end

	----------------------------------------------------------------------------
	-- DREDGE: UNIFIED LOAD AREA <-> UNLOAD / LEVEL PATH SHUTTLE + ASSIST
	----------------------------------------------------------------------------

	local function isHoverUnitDef(ud)
		if not ud or not ud.canMove or ud.canFly then
			return false
		end
		if ud.moveDef and HOVER_CLASS and ud.moveDef.smClass == HOVER_CLASS then
			return true
		end
		return ud.canHover == true
	end

	local function isNavalUnitDef(ud)
		if not ud or not ud.canMove or ud.canFly or isHoverUnitDef(ud) then
			return false
		end
		if ud.moveDef and SHIP_CLASS and ud.moveDef.smClass == SHIP_CLASS then
			return true
		end
		if ud.isSubmarine or (ud.moveDef and ud.moveDef.isSubmarine) then
			return true
		end
		return (ud.minWaterDepth or 0) > 0
	end

	local function findSafeSpotForUnit(uDefID, ud, ux, uz, focusX, focusZ, isNaval)
		local curGY = spGetGroundHeight(ux, uz)
		local outX = ux - (focusX or ux)
		local outZ = uz - (focusZ or uz)
		local outLen = sqrt(outX * outX + outZ * outZ)
		if outLen > 0.1 then
			outX = outX / outLen
			outZ = outZ / outLen
		else
			outX, outZ = 1, 0
		end

		local reqDepth = isNaval and max(ud.minWaterDepth or 8, 8) or nil
		local rings = isNaval and { 20, 36, 56, 80, 108, 140, 176, 216 } or { 16, 28, 44, 64, 88, 116, 148 }
		local numAngles = 16
		local margin = 32
		-- Ground/amphibious rescue must never teleport a unit up a sheer cliff or mesa
		local MAX_RESCUE_CLIMB = 28
		local MAX_STEP_JUMP = 24

		for rIdx = 1, #rings do
			local dist = rings[rIdx]
			local bestX, bestZ, bestGY = nil, nil, nil
			local bestScore = 1e9
			for aIdx = 0, numAngles - 1 do
				local angle = (aIdx / numAngles) * 2 * pi
				local dx = cos(angle)
				local dz = sin(angle)
				local nx = ux + dx * dist
				local nz = uz + dz * dist
				if nx >= margin and nx <= MAP_SIZE_X - margin and nz >= margin and nz <= MAP_SIZE_Z - margin then
					local gy = spGetGroundHeight(nx, nz)
					local ok
					if isNaval then
						ok = (gy <= -reqDepth) and spTestMoveOrder(uDefID, nx, gy, nz)
					else
						ok = (gy <= curGY + MAX_RESCUE_CLIMB) and spTestMoveOrder(uDefID, nx, gy, nz)
						if ok and dist > 20 then
							-- Reject destinations separated by a sheer cliff wall
							local h1 = spGetGroundHeight(ux + dx * dist * 0.35, uz + dz * dist * 0.35)
							local h2 = spGetGroundHeight(ux + dx * dist * 0.70, uz + dz * dist * 0.70)
							if
								(h1 - curGY) > MAX_STEP_JUMP
								or (h2 - h1) > MAX_STEP_JUMP
								or (gy - h2) > MAX_STEP_JUMP
								or (h1 - max(curGY, gy)) > MAX_STEP_JUMP
								or (h2 - max(curGY, gy)) > MAX_STEP_JUMP
							then
								ok = false
							end
						end
					end
					if ok then
						local score = dist
						if isNaval then
							-- Prefer pushing naval units outward away from the raised fill center
							score = score - (dx * outX + dz * outZ) * 14
						else
							-- Prefer staying near current elevation; only nudge onto dry ground when escaping water
							score = score + abs(gy - curGY) * 0.6
							if curGY <= 2 and gy > 2 then
								score = score - 10
							end
						end
						if score < bestScore then
							bestScore = score
							bestX, bestZ, bestGY = nx, nz, gy
						end
					end
				end
			end
			if bestX then
				return bestX, bestZ, bestGY
			end
		end
		return nil
	end

	local function rescueSingleUnit(uid, focusX, focusZ)
		if not spValidUnitID(uid) or spGetUnitIsDead(uid) then
			return false
		end
		if spGetUnitTransporter(uid) then
			return false
		end
		local mState = moleStates[uid]
		if mState and mState.tunnel then
			return false
		end
		local uDefID = spGetUnitDefID(uid)
		local ud = uDefID and UnitDefs[uDefID]
		if not ud or not ud.canMove or ud.canFly then
			return false
		end

		local ux, uy, uz = spGetUnitPosition(uid)
		if not ux then
			return false
		end
		local gy = spGetGroundHeight(ux, uz)
		local isNaval = isNavalUnitDef(ud)
		local isHover = isHoverUnitDef(ud)

		if isNaval then
			local reqDepth = max(ud.minWaterDepth or 8, 8)
			if gy > -reqDepth or not spTestMoveOrder(uDefID, ux, gy, uz) then
				local bx, bz, bgy = findSafeSpotForUnit(uDefID, ud, ux, uz, focusX, focusZ, true)
				if bx then
					local isSub = ud.isSubmarine or (ud.moveDef and ud.moveDef.isSubmarine)
					local by = isSub and min(-4, max(bgy + 4, uy)) or 0
					spSetUnitPosition(uid, bx, by, bz)
					spSetUnitVelocity(uid, 0, 0, 0)
					return true
				elseif uy < gy then
					spSetUnitPosition(uid, ux, max(0, gy), uz)
					spSetUnitVelocity(uid, 0, 0, 0)
					return true
				end
			end
			return false
		end

		local floats = isHover or ud.floatOnWater
		local safeY = floats and max(0, gy) or gy
		local passable = spTestMoveOrder(uDefID, ux, gy, uz)

		if not passable then
			local bx, bz, bgy = findSafeSpotForUnit(uDefID, ud, ux, uz, focusX, focusZ, false)
			if bx then
				local by = floats and max(0, bgy) or bgy
				spSetUnitPosition(uid, bx, by, bz)
				spSetUnitVelocity(uid, 0, 0, 0)
				return true
			end
		end

		if uy < safeY - 0.4 then
			spSetUnitPosition(uid, ux, safeY, uz)
			local vx, vy, vz = spGetUnitVelocity(uid)
			if vx and vy and vy < 0 then
				spSetUnitVelocity(uid, vx, 0, vz)
			end
			return true
		end

		return false
	end

	local function rescueUnitsInArea(cx, cz, radius)
		local units = spGetUnitsInCylinder(cx, cz, radius + 48)
		if not units or #units == 0 then
			return
		end
		for i = 1, #units do
			rescueSingleUnit(units[i], cx, cz)
		end
	end

	local function getEmbankmentSlope(origH, rise, isLateralSide)
		local baseSlope
		if origH >= 0 then
			baseSlope = LAND_EMBANKMENT_SLOPE
		elseif origH <= -24 then
			baseSlope = WATER_EMBANKMENT_SLOPE
		else
			local t = -origH / 24
			baseSlope = LAND_EMBANKMENT_SLOPE + (WATER_EMBANKMENT_SLOPE - LAND_EMBANKMENT_SLOPE) * t
		end
		-- Keep low fills, beaches, and ramp entry/exit ends gentle and fast to climb (0.32 = 17.7 deg).
		-- For elevated ramp lateral sides (rise > 34), transition sharply past ATANK3's 36 deg maxslope
		-- to crisp 52 deg+ retaining walls so pathfinding cleanly routes Dredges to the smooth ramp entrance
		-- instead of jamming them sideways into a sketchy 25-36 deg flank crease!
		if rise and rise > 34 then
			if isLateralSide then
				local tallT = min(1, (rise - 34) / 14)
				baseSlope = baseSlope + (TALL_SIDE_EMBANKMENT_SLOPE - baseSlope) * tallT
				local minCleanSlope = rise / LEVEL_MAX_SKIRT
				if minCleanSlope > baseSlope then
					baseSlope = minCleanSlope
				end
			elseif rise > 52 then
				local tallT = min(1, (rise - 52) / 64)
				baseSlope = baseSlope + (0.95 - baseSlope) * tallT
			end
		end
		return baseSlope
	end

	function counter.recordPathNode(state, tx, tz, ramp, targetH)
		if not state then
			return
		end
		local hist = state.pathHistory
		if not hist then
			hist = {}
			state.pathHistory = hist
		end
		local n = #hist
		if n > 0 then
			local last = hist[n]
			local dx = tx - last.x
			local dz = tz - last.z
			if dx * dx + dz * dz < 64 then
				last.ramp = ramp or last.ramp
				last.targetH = targetH or last.targetH
				return
			end
		end
		hist[n + 1] = { x = tx, z = tz, ramp = ramp, targetH = targetH }
		if #hist > 16 then
			table.remove(hist, 1)
		end
	end

	-- Strictly raise-only alternating Gauss-Seidel slope-limit relaxation over a worked road corridor & its back-checked history.
	-- Guarantees smooth, easily traversable inclines/declines (<= maxSlope) along the road while:
	--   1. Never pulling height down off untouched natural cliffs higher than the ramp ceiling (zero cliff avalanche bleed)
	--   2. Respecting compact tall-ramp lateral flanks and an optional dirt-volume budget (true dirt conservation).
	function counter.smoothTraversableCorridor(nodes, maxSlope, passes, maxRisePerVertex, roadOnly, maxVolBudget, maxReachH)
		if not MAP_DAMAGE_ENABLED or not nodes or #nodes == 0 then
			return 0
		end
		if maxVolBudget ~= nil and maxVolBudget <= 0.5 then
			return 0
		end
		maxSlope = maxSlope or 0.34
		passes = passes or 4
		maxRisePerVertex = maxRisePerVertex or 8

		local useNodes = nodes
		local minX, maxX = 1e9, -1e9
		local minZ, maxZ = 1e9, -1e9
		local skirtPad = roadOnly and 16 or (LEVEL_MAX_SKIRT + 8)
		for i = 1, #useNodes do
			local nd = useNodes[i]
			local reach = LEVEL_INNER_RADIUS + (nd.ramp and nd.ramp.halfLen or 0) + skirtPad
			if nd.x - reach < minX then minX = nd.x - reach end
			if nd.x + reach > maxX then maxX = nd.x + reach end
			if nd.z - reach < minZ then minZ = nd.z - reach end
			if nd.z + reach > maxZ then maxZ = nd.z + reach end
		end
		if (maxX - minX) > 480 or (maxZ - minZ) > 480 then
			local trimmed = {}
			local startIdx = max(1, #useNodes - 2)
			for i = startIdx, #useNodes do
				trimmed[#trimmed + 1] = useNodes[i]
			end
			useNodes = trimmed
			minX, maxX, minZ, maxZ = 1e9, -1e9, 1e9, -1e9
			for i = 1, #useNodes do
				local nd = useNodes[i]
				local reach = LEVEL_INNER_RADIUS + (nd.ramp and nd.ramp.halfLen or 0) + skirtPad
				if nd.x - reach < minX then minX = nd.x - reach end
				if nd.x + reach > maxX then maxX = nd.x + reach end
				if nd.z - reach < minZ then minZ = nd.z - reach end
				if nd.z + reach > maxZ then maxZ = nd.z + reach end
			end
		end

		local x0 = floor(clampMapX(minX) / SQUARE_SIZE) * SQUARE_SIZE
		local x1 = ceil(clampMapX(maxX) / SQUARE_SIZE) * SQUARE_SIZE
		local z0 = floor(clampMapZ(minZ) / SQUARE_SIZE) * SQUARE_SIZE
		local z1 = ceil(clampMapZ(maxZ) / SQUARE_SIZE) * SQUARE_SIZE

		local hGrid = {}
		local baseGrid = {}
		local zoneGrid = {}
		local slopeGrid = {}
		local ceilGrid = {}
		local numNodes = #useNodes

		for gz = z0, z1, SQUARE_SIZE do
			local hRow = {}
			local bRow = {}
			local zRow = {}
			local sRow = {}
			local cRow = {}
			hGrid[gz] = hRow
			baseGrid[gz] = bRow
			zoneGrid[gz] = zRow
			slopeGrid[gz] = sRow
			ceilGrid[gz] = cRow
			for gx = x0, x1, SQUARE_SIZE do
				local curH = spGetGroundHeight(gx, gz)
				hRow[gx] = curH
				bRow[gx] = curH

				local minSkirt = 1e9
				local bestCeil = -1e9
				local bestLateral = false
				for i = 1, numNodes do
					local nd = useNodes[i]
					local dx = gx - nd.x
					local dz = gz - nd.z
					local sd, isLat
					local r = nd.ramp
					local nodeCeil = nd.targetH
					if r and r.halfLen and r.halfLen > 0.5 then
						local along = dx * r.dirX + dz * r.dirZ
						local across = abs(-dx * r.dirZ + dz * r.dirX)
						local clampedAlong = max(-r.halfLen, min(r.halfLen, along))
						local endDist = abs(along - clampedAlong)
						local sideDist = max(0, across - LEVEL_INNER_RADIUS)
						sd = sqrt(endDist * endDist + sideDist * sideDist)
						isLat = sideDist > endDist
						if nodeCeil then
							nodeCeil = nodeCeil + clampedAlong * (r.grade or 0)
						end
					else
						sd = max(0, sqrt(dx * dx + dz * dz) - LEVEL_INNER_RADIUS)
						isLat = false
					end
					if sd < minSkirt then
						minSkirt = sd
						bestLateral = isLat
						bestCeil = nodeCeil or (curH + maxRisePerVertex)
					elseif sd <= LEVEL_MAX_SKIRT and nodeCeil and nodeCeil > bestCeil then
						bestCeil = nodeCeil
					end
				end

				if maxReachH and bestCeil > maxReachH then
					bestCeil = maxReachH
				end
				cRow[gx] = bestCeil

				-- Freeze untouched natural cliffs that stand significantly higher than the ramp target ceiling
				-- so they can NEVER bleed an avalanche of free dirt outward into the corridor or skirt!
				local origH = spGetGroundOrigHeight(gx, gz)
				local isNaturalHighCliff = (origH > bestCeil + 6) and (curH >= origH - 2)
				if isNaturalHighCliff then
					zRow[gx] = 0
					sRow[gx] = maxSlope
				elseif minSkirt <= 8 then
					zRow[gx] = 2
					sRow[gx] = maxSlope
				elseif (not roadOnly) and minSkirt <= 56 then
					local localRise = max(0, bestCeil - origH)
					zRow[gx] = 1
					sRow[gx] = getEmbankmentSlope(origH, localRise, bestLateral)
				else
					zRow[gx] = 0
					sRow[gx] = maxSlope
				end
			end
		end

		for p = 1, passes do
			local zStart, zEnd, zStep, xStart, xEnd, xStep
			if p % 2 == 1 then
				zStart, zEnd, zStep = z0 + SQUARE_SIZE, z1 - SQUARE_SIZE, SQUARE_SIZE
				xStart, xEnd, xStep = x0 + SQUARE_SIZE, x1 - SQUARE_SIZE, SQUARE_SIZE
			else
				zStart, zEnd, zStep = z1 - SQUARE_SIZE, z0 + SQUARE_SIZE, -SQUARE_SIZE
				xStart, xEnd, xStep = x1 - SQUARE_SIZE, x0 + SQUARE_SIZE, -SQUARE_SIZE
			end
			for gz = zStart, zEnd, zStep do
				local hRow = hGrid[gz]
				local hPrev = hGrid[gz - SQUARE_SIZE]
				local hNext = hGrid[gz + SQUARE_SIZE]
				local bRow = baseGrid[gz]
				local zRow = zoneGrid[gz]
				local zPrev = zoneGrid[gz - SQUARE_SIZE]
				local zNext = zoneGrid[gz + SQUARE_SIZE]
				local sRow = slopeGrid[gz]
				local cRow = ceilGrid[gz]
				for gx = xStart, xEnd, xStep do
					local zt = zRow[gx]
					if zt >= 1 then
						local hC = hRow[gx]
						local cStep = sRow[gx] * SQUARE_SIZE
						local dStep = cStep * 1.4142135
						local bestH = hC
						local xl = gx - SQUARE_SIZE
						local xr = gx + SQUARE_SIZE
						-- Road cells (zt==2) relax strictly within the road corridor (zt==2);
						-- skirt cells (zt==1) taper downward from worked road/skirt cells (zt>=1, never frozen natural cliffs zt==0).
						local minNZ = (zt == 2) and 2 or 1

						if zRow[xl] >= minNZ then
							local v = hRow[xl] - cStep
							if v > bestH then bestH = v end
						end
						if zRow[xr] >= minNZ then
							local v = hRow[xr] - cStep
							if v > bestH then bestH = v end
						end
						if zPrev[gx] >= minNZ then
							local v = hPrev[gx] - cStep
							if v > bestH then bestH = v end
						end
						if zNext[gx] >= minNZ then
							local v = hNext[gx] - cStep
							if v > bestH then bestH = v end
						end

						if zPrev[xl] >= minNZ then
							local v = hPrev[xl] - dStep
							if v > bestH then bestH = v end
						end
						if zPrev[xr] >= minNZ then
							local v = hPrev[xr] - dStep
							if v > bestH then bestH = v end
						end
						if zNext[xl] >= minNZ then
							local v = hNext[xl] - dStep
							if v > bestH then bestH = v end
						end
						if zNext[xr] >= minNZ then
							local v = hNext[xr] - dStep
							if v > bestH then bestH = v end
						end

						if bestH > hC then
							local cap = min(bRow[gx] + maxRisePerVertex, cRow[gx] + 2)
							if cap > hC then
								hRow[gx] = bestH < cap and bestH or cap
							end
						end
					end
				end
			end
		end

		-- Collect raise-only delta and enforce dirt-volume budget if supplied
		local candCount = 0
		local totalCandVol = 0
		for gz = z0 + SQUARE_SIZE, z1 - SQUARE_SIZE, SQUARE_SIZE do
			local hRow = hGrid[gz]
			local hPrev = hGrid[gz - SQUARE_SIZE]
			local hNext = hGrid[gz + SQUARE_SIZE]
			local bRow = baseGrid[gz]
			local zRow = zoneGrid[gz]
			local cRow = ceilGrid[gz]
			for gx = x0 + SQUARE_SIZE, x1 - SQUARE_SIZE, SQUARE_SIZE do
				local zt = zRow[gx]
				if zt >= 1 then
					local hC = hRow[gx]
					if zt == 2 then
						local avg = (hC * 2 + hRow[gx - SQUARE_SIZE] + hRow[gx + SQUARE_SIZE] + hPrev[gx] + hNext[gx]) / 6
						if avg > hC then
							hC = min(cRow[gx] + 2, hC + (avg - hC) * 0.35)
						end
					end
					local origC = bRow[gx]
					local delta = hC - origC
					if delta > 0.15 then
						local base = candCount * 4
						gradeBuf[base + 1] = gx
						gradeBuf[base + 2] = gz
						gradeBuf[base + 3] = origC
						gradeBuf[base + 4] = delta
						candCount = candCount + 1
						totalCandVol = totalCandVol + delta
					end
				end
			end
		end

		if candCount == 0 or totalCandVol <= 0.15 then
			return 0
		end

		local volScale = 1
		if maxVolBudget ~= nil and totalCandVol > maxVolBudget then
			volScale = maxVolBudget / totalCandVol
		end

		heightBufCount = 0
		local raisedVol = 0
		for i = 0, candCount - 1 do
			local base = i * 4
			local gx = gradeBuf[base + 1]
			local gz = gradeBuf[base + 2]
			local origC = gradeBuf[base + 3]
			local delta = gradeBuf[base + 4] * volScale
			if delta > 0.1 then
				pushHeightVertex(gx, gz, origC + delta, origC)
				raisedVol = raisedVol + delta
			end
		end

		if heightBufCount > 0 then
			flushHeightBuffer(false)
			rescueUnitsInArea((x0 + x1) * 0.5, (z0 + z1) * 0.5, max(x1 - x0, z1 - z0) * 0.5)
		end
		return raisedVol
	end

	function counter.backCheckPathNodes(state, tx, tz, ramp, targetH, historyCount, passes, maxRise, roadOnly, maxVolBudget, maxReachH)
		local nodes = {}
		if state and state.pathHistory then
			local hist = state.pathHistory
			local startIdx = max(1, #hist - (historyCount or 2) + 1)
			for i = startIdx, #hist do
				nodes[#nodes + 1] = hist[i]
			end
		end
		if tx and tz then
			nodes[#nodes + 1] = { x = tx, z = tz, ramp = ramp, targetH = targetH }
		end
		if #nodes > 0 then
			return counter.smoothTraversableCorridor(nodes, 0.28, passes or 4, maxRise or 8, roadOnly, maxVolBudget, maxReachH)
		end
		return 0
	end

	local function sampleRimHeight(cx, cz)
		local samples = {}
		local numSamples = 16
		for i = 0, numSamples - 1 do
			local angle = (i / numSamples) * 2 * pi
			local sx = clampMapX(cx + cos(angle) * FILL_RIM_RADIUS)
			local sz = clampMapZ(cz + sin(angle) * FILL_RIM_RADIUS)
			samples[#samples + 1] = spGetGroundHeight(sx, sz)
		end
		table.sort(samples)
		return samples[ceil(#samples * 0.75)]
	end

	local function analyzeFillTarget(cx, cz)
		local rimH = sampleRimHeight(cx, cz)
		local x0, x1, z0, z1 = gridBounds(cx, cz, FILL_RADIUS)
		local hasWater = false
		local hasHole = false
		local maxDeficit = 0

		for gz = z0, z1, SQUARE_SIZE do
			local dz = gz - cz
			for gx = x0, x1, SQUARE_SIZE do
				local dx = gx - cx
				local r = sqrt(dx * dx + dz * dz)
				if r <= FILL_RADIUS then
					local curH = spGetGroundHeight(gx, gz)
					local origH = spGetGroundOrigHeight(gx, gz)
					if curH <= WATER_THRESHOLD then
						hasWater = true
						local def = TARGET_BEACH_HEIGHT - curH
						if def > maxDeficit then
							maxDeficit = def
						end
					else
						local origDeficit = origH - curH
						local rimDeficit = rimH - curH
						if origDeficit >= HOLE_ORIG_THRESHOLD or rimDeficit >= HOLE_RIM_THRESHOLD then
							hasHole = true
							local desired = max(origH, rimH)
							local def = desired - curH
							if def > maxDeficit then
								maxDeficit = def
							end
						end
					end
				end
			end
		end

		return hasWater, hasHole, rimH, maxDeficit
	end

	local function linearEdgeFalloff(dist, limit, feather)
		if dist >= limit then
			return 0
		end
		local inner = limit - feather
		if dist <= inner or feather <= 0.01 then
			return 1
		end
		local t = (dist - inner) / feather
		return 1 - t
	end

	local function evalZoneMask(zone, gx, gz)
		if zone.isRect then
			local featherX = max(44, zone.halfW * 0.45)
			local featherZ = max(44, zone.halfH * 0.45)
			local wx = linearEdgeFalloff(abs(gx - zone.cx), zone.halfW, featherX)
			if wx <= 0 then
				return 0
			end
			local wz = linearEdgeFalloff(abs(gz - zone.cz), zone.halfH, featherZ)
			return wx * wz
		else
			local dx = gx - zone.cx
			local dz = gz - zone.cz
			local r = sqrt(dx * dx + dz * dz)
			local feather = max(44, zone.radius * 0.45)
			return linearEdgeFalloff(r, zone.radius, feather)
		end
	end

	local function pickSpotInZone(zone, wantHighest, unitID)
		local bestX, bestZ = zone.cx, zone.cz
		local bestVal = wantHighest and -1e9 or 1e9
		local fallbackX, fallbackZ = zone.cx, zone.cz
		local fallbackVal = -1e9
		local halfW = zone.isRect and zone.halfW or zone.radius
		local halfH = zone.isRect and zone.halfH or zone.radius
		local uDefID = nil
		local unitH = nil
		if unitID and spValidUnitID(unitID) then
			uDefID = spGetUnitDefID(unitID)
			local ux, _, uz = spGetUnitPosition(unitID)
			if ux and uz then
				unitH = max(0, spGetGroundHeight(ux, uz))
			end
		end
		local steps = 4
		local seed = (unitID or 0) * 37
		for ix = -steps, steps do
			for iz = -steps, steps do
				local ox = (ix / steps) * halfW * 0.65
				local oz = (iz / steps) * halfH * 0.65
				local inside = zone.isRect or (ox * ox + oz * oz <= (zone.radius * 0.70) * (zone.radius * 0.70))
				if inside then
					local px = clampMapX(zone.cx + ox)
					local pz = clampMapZ(zone.cz + oz)
					local h = spGetGroundHeight(px, pz)
					-- Skip impassable cliff/mesa faces and towering plateaus far above the Dredge's current elevation
					local reachable = (not uDefID) or spTestMoveOrder(uDefID, px, h, pz)
					if reachable and unitH and (h - unitH) > 48 then
						reachable = false
					end
					if reachable then
						local jitter = (((seed + ix * 17 + iz * 29) % 13) - 6) * 0.08
						if wantHighest then
							if h > MIN_DIG_HEIGHT + 4 and (h + jitter) > bestVal then
								bestVal = h + jitter
								bestX, bestZ = px, pz
							elseif h <= 0 and (h + jitter * 12) > fallbackVal then
								fallbackVal = h + jitter * 12
								fallbackX, fallbackZ = px, pz
							end
						else
							local origH = spGetGroundOrigHeight(px, pz)
							local cap = max(origH + MAX_DUMP_RAISE, TARGET_BEACH_HEIGHT)
							if h < cap - 2 and (h + jitter) < bestVal then
								bestVal = h + jitter
								bestX, bestZ = px, pz
							end
						end
					end
				end
			end
		end
		if wantHighest and bestVal <= -1e8 and fallbackVal > -1e8 then
			return fallbackX, fallbackZ
		end
		return bestX, bestZ
	end

	local function computeGradeBounds(zone, tx, tz)
		if zone then
			local halfW = zone.isRect and zone.halfW or zone.radius
			local halfH = zone.isRect and zone.halfH or zone.radius
			if halfW <= MAX_FULL_ZONE_GRADE and halfH <= MAX_FULL_ZONE_GRADE then
				local x0 = floor(clampMapX(zone.cx - halfW) / SQUARE_SIZE) * SQUARE_SIZE
				local x1 = ceil(clampMapX(zone.cx + halfW) / SQUARE_SIZE) * SQUARE_SIZE
				local z0 = floor(clampMapZ(zone.cz - halfH) / SQUARE_SIZE) * SQUARE_SIZE
				local z1 = ceil(clampMapZ(zone.cz + halfH) / SQUARE_SIZE) * SQUARE_SIZE
				return x0, x1, z0, z1, true, zone.cx, zone.cz, max(halfW, halfH)
			end
			local x0, x1, z0, z1 = gridBounds(tx, tz, WIDE_DIG_RADIUS)
			return x0, x1, z0, z1, false, tx, tz, WIDE_DIG_RADIUS
		end
		local x0, x1, z0, z1 = gridBounds(tx, tz, FALLBACK_DIG_RADIUS)
		return x0, x1, z0, z1, false, tx, tz, FALLBACK_DIG_RADIUS
	end

	local function performDigTick(unitID, state, tx, tz)
		if not MAP_DAMAGE_ENABLED then
			return true
		end
		if state.cargo >= MAX_CARGO then
			return true
		end

		local zone = state.dirtZone
		local x0, x1, z0, z1, fullZone, rescueX, rescueZ, rescueRad = computeGradeBounds(zone, tx, tz)
		local brushRad = zone and WIDE_DIG_RADIUS or FALLBACK_DIG_RADIUS
		local brushFeather = max(44, brushRad * 0.45)

		-- Pass 1: collect diggable vertices and mask-weighted average height so peaks shave down smoothly first,
		-- enforcing a maximum wall slope (MAX_DIG_WALL_SLOPE) inside the zone plus a gentle angle-of-repose
		-- rim feather on natural ground (never cutting into built ramps/fills) so Dredges NEVER dig a trap pit!
		local maxCardDrop = MAX_DIG_WALL_SLOPE * SQUARE_SIZE
		local maxDiagDrop = maxCardDrop * 1.4142135
		-- Trigger gentle natural-ground rim repose at 0.25 (14.0 deg) within 40 elmos of the Load Area rim,
		-- keeping deep quarries silky-smooth to exit (even on curved/diagonal rims < 18 deg TANK3)
		-- while never undercutting adjacent built ramp toes!
		local reposeCardDrop = 0.25 * SQUARE_SIZE
		local reposeDiagDrop = reposeCardDrop * 1.4142135
		local reposePad = 40
		local sx0 = floor(clampMapX(x0 - reposePad) / SQUARE_SIZE) * SQUARE_SIZE
		local sx1 = ceil(clampMapX(x1 + reposePad) / SQUARE_SIZE) * SQUARE_SIZE
		local sz0 = floor(clampMapZ(z0 - reposePad) / SQUARE_SIZE) * SQUARE_SIZE
		local sz1 = ceil(clampMapZ(z1 + reposePad) / SQUARE_SIZE) * SQUARE_SIZE
		local zoneRefH = spGetGroundOrigHeight(rescueX, rescueZ)
		local count = 0
		local weightSum = 0
		local weightedHSum = 0
		local sawUnderwater = (spGetGroundHeight(tx, tz) <= 0) or (zone ~= nil and spGetGroundHeight(zone.cx, zone.cz) <= 0)

		for gz = sz0, sz1, SQUARE_SIZE do
			local dz = gz - tz
			for gx = sx0, sx1, SQUARE_SIZE do
				local mask
				if fullZone then
					mask = evalZoneMask(zone, gx, gz)
				else
					local dx = gx - tx
					local r = sqrt(dx * dx + dz * dz)
					mask = linearEdgeFalloff(r, brushRad, brushFeather)
					if zone and mask > 0 then
						mask = min(mask, evalZoneMask(zone, gx, gz))
					end
				end
				local curH = spGetGroundHeight(gx, gz)
				local xl = clampMapX(gx - SQUARE_SIZE)
				local xr = clampMapX(gx + SQUARE_SIZE)
				local zu = clampMapZ(gz - SQUARE_SIZE)
				local zd = clampMapZ(gz + SQUARE_SIZE)
				local hL, hR, hU, hD = spGetGroundHeight(xl, gz), spGetGroundHeight(xr, gz), spGetGroundHeight(gx, zu), spGetGroundHeight(gx, zd)
				local hLU, hRU, hLD, hRD = spGetGroundHeight(xl, zu), spGetGroundHeight(xr, zu), spGetGroundHeight(xl, zd), spGetGroundHeight(xr, zd)
				if mask > 0.01 then
					if curH <= 0 then
						sawUnderwater = true
					end
					local maxCardH = max(hL, hR, hU, hD)
					local maxDiagH = max(hLU, hRU, hLD, hRD)
					local safeFloor = max(MIN_DIG_HEIGHT, maxCardH - maxCardDrop, maxDiagH - maxDiagDrop)
					local avail = curH - safeFloor
					if avail > 0.12 then
						local base = count * 5
						gradeBuf[base + 1] = gx
						gradeBuf[base + 2] = gz
						gradeBuf[base + 3] = curH
						gradeBuf[base + 4] = mask
						gradeBuf[base + 5] = safeFloor
						count = count + 1
						weightSum = weightSum + mask
						weightedHSum = weightedHSum + curH * mask
					end
				else
					-- Angle-of-repose rim slump: if the outer lip of a deep pit exceeds repose slope,
					-- gently feather untouched natural ground (never cutting into built ramps/fills or their feathered toes!)
					local origH = spGetGroundOrigHeight(gx, gz)
					if curH <= origH + 1.5 and curH <= zoneRefH + 28 and curH > MIN_DIG_HEIGHT + 0.5 then
						local nearRaised = (hL > spGetGroundOrigHeight(xl, gz) + 1.5)
							or (hR > spGetGroundOrigHeight(xr, gz) + 1.5)
							or (hU > spGetGroundOrigHeight(gx, zu) + 1.5)
							or (hD > spGetGroundOrigHeight(gx, zd) + 1.5)
						if not nearRaised then
							local minCardH = min(hL, hR, hU, hD)
							local minDiagH = min(hLU, hRU, hLD, hRD)
							local maxCardH = max(hL, hR, hU, hD)
							local maxDiagH = max(hLU, hRU, hLD, hRD)
							-- Universal wall-slope invariant: outer repose softens the pit rim toward 0.28 (15.6 deg)
							-- while NEVER dropping steeper than MAX_DIG_WALL_SLOPE (0.38 = 20.8 deg < TANK3 27 deg)
							-- below any higher neighbor (including frozen ramp toes), eliminating ramp-seam cliffs!
							local safeFloor = max(MIN_DIG_HEIGHT, maxCardH - maxCardDrop, maxDiagH - maxDiagDrop)
							local reposeTarget = max(safeFloor, min(minCardH + reposeCardDrop, minDiagH + reposeDiagDrop))
							if curH - reposeTarget > 0.15 then
								local base = count * 5
								gradeBuf[base + 1] = gx
								gradeBuf[base + 2] = gz
								gradeBuf[base + 3] = curH
								gradeBuf[base + 4] = 0.75
								gradeBuf[base + 5] = reposeTarget
								count = count + 1
								weightSum = weightSum + 0.75
								weightedHSum = weightedHSum + curH * 0.75
							end
						end
					end
				end
			end
		end

		if count == 0 or weightSum <= 0.1 then
			if sawUnderwater then
				-- Deep seabed cannot be lowered further, but underwater dredging can still pump sediment into the hopper
				state.cargo = min(MAX_CARGO, state.cargo + DIG_CARGO_PER_TICK)
				syncDredgeRulesParams(unitID)
				local ux, _, uz = spGetUnitPosition(unitID)
				spawnDirtOrWaterFX(ux or tx, uz or tz, 44, 3, random() < 0.35)
				return state.cargo >= MAX_CARGO
			end
			if not state.warnedExhaustedZone then
				spEcho("[Dredge] Load Area reached max safe excavation slope — place a wider or new Load Area for more dirt.")
				state.warnedExhaustedZone = true
			end
			return true
		end
		state.warnedExhaustedZone = false

		local avgH = weightedHSum / weightSum
		local baseDepth = min(MAX_DIG_DEPTH_PER_TICK, DIG_TARGET_VOLUME_PER_TICK / weightSum)

		-- Pass 2: smoothly and gradually lower the entire area, shaving higher spots slightly faster,
		-- capped to safeFloor (never creates steep pit walls) and exact remaining hopper capacity (1:1 conservation).
		local maxDigVol = (MAX_CARGO - state.cargo) * VERTEX_ELMOS_PER_CARGO
		local plannedVol = 0
		for i = 0, count - 1 do
			local base = i * 5
			local curH = gradeBuf[base + 3]
			local mask = gradeBuf[base + 4]
			local safeFloor = gradeBuf[base + 5]
			local peakBias = max(0.35, min(1.85, 1.0 + (curH - avgH) * 0.08))
			local delta = min(curH - safeFloor, baseDepth * mask * peakBias)
			if delta > 0.01 then
				plannedVol = plannedVol + delta
			end
		end
		local digScale = (maxDigVol > 0 and plannedVol > maxDigVol) and (maxDigVol / plannedVol) or 1

		heightBufCount = 0
		local movedVolume = 0
		for i = 0, count - 1 do
			local base = i * 5
			local gx = gradeBuf[base + 1]
			local gz = gradeBuf[base + 2]
			local curH = gradeBuf[base + 3]
			local mask = gradeBuf[base + 4]
			local safeFloor = gradeBuf[base + 5]
			local peakBias = max(0.35, min(1.85, 1.0 + (curH - avgH) * 0.08))
			local delta = min(curH - safeFloor, baseDepth * mask * peakBias) * digScale
			local newH = max(safeFloor, curH - delta)
			if curH - newH > 0.01 then
				pushHeightVertex(gx, gz, newH, curH)
				movedVolume = movedVolume + (curH - newH)
			end
		end

		flushHeightBuffer(false)

		if movedVolume <= 0.1 and not sawUnderwater then
			return true
		end

		if movedVolume > 0.1 then
			rescueUnitsInArea(rescueX, rescueZ, rescueRad)
		end

		-- Exact 1:1 excavated volume -> cargo conversion (with underwater seabed sediment fallback)
		local cargoGain = movedVolume / VERTEX_ELMOS_PER_CARGO
		if sawUnderwater and cargoGain < DIG_CARGO_PER_TICK then
			cargoGain = DIG_CARGO_PER_TICK
		end
		state.cargo = min(MAX_CARGO, state.cargo + cargoGain)
		if state.cargo >= MAX_CARGO - 0.1 then
			state.cargo = MAX_CARGO
		end
		syncDredgeRulesParams(unitID)
		local ux, _, uz = spGetUnitPosition(unitID)
		spawnDirtOrWaterFX(ux or tx, uz or tz, 44, 3, random() < 0.35)

		return state.cargo >= MAX_CARGO
	end

	local function performZoneDumpTick(unitID, state, tx, tz)
		if not MAP_DAMAGE_ENABLED or state.cargo <= 0 then
			return true
		end

		local zone = state.dirtZone
		local x0, x1, z0, z1, fullZone, rescueX, rescueZ, rescueRad = computeGradeBounds(zone, tx, tz)
		local brushRad = zone and WIDE_DIG_RADIUS or FALLBACK_DIG_RADIUS
		local brushFeather = max(44, brushRad * 0.45)

		-- Pass 1: collect fillable vertices and mask-weighted average height so low spots fill smoothly first
		local count = 0
		local weightSum = 0
		local weightedHSum = 0

		for gz = z0, z1, SQUARE_SIZE do
			local dz = gz - tz
			for gx = x0, x1, SQUARE_SIZE do
				local mask
				if fullZone then
					mask = evalZoneMask(zone, gx, gz)
				else
					local dx = gx - tx
					local r = sqrt(dx * dx + dz * dz)
					mask = linearEdgeFalloff(r, brushRad, brushFeather)
					if zone and mask > 0 then
						mask = min(mask, evalZoneMask(zone, gx, gz))
					end
				end
				if mask > 0.01 then
					local curH = spGetGroundHeight(gx, gz)
					local origH = spGetGroundOrigHeight(gx, gz)
					local cap = max(origH + MAX_DUMP_RAISE, TARGET_BEACH_HEIGHT)
					if curH < cap - 0.5 then
						local base = count * 4
						gradeBuf[base + 1] = gx
						gradeBuf[base + 2] = gz
						gradeBuf[base + 3] = curH
						gradeBuf[base + 4] = mask
						count = count + 1
						weightSum = weightSum + mask
						weightedHSum = weightedHSum + curH * mask
					end
				end
			end
		end

		if count == 0 or weightSum <= 0.1 then
			return true
		end

		local avgH = weightedHSum / weightSum
		local baseStep = min(MAX_DUMP_STEP_PER_TICK, DUMP_TARGET_VOLUME_PER_TICK / weightSum)

		-- Pass 2: smoothly deposit dirt, filling valleys slightly faster, capped to exact hopper cargo
		local maxDumpVol = state.cargo * VERTEX_ELMOS_PER_CARGO
		local plannedDump = 0
		for i = 0, count - 1 do
			local base = i * 4
			local gx = gradeBuf[base + 1]
			local gz = gradeBuf[base + 2]
			local curH = gradeBuf[base + 3]
			local mask = gradeBuf[base + 4]
			local origH = spGetGroundOrigHeight(gx, gz)
			local cap = max(origH + MAX_DUMP_RAISE, TARGET_BEACH_HEIGHT)
			local valleyBias = max(0.35, min(1.85, 1.0 + (avgH - curH) * 0.08))
			local step = min(cap - curH, baseStep * mask * valleyBias)
			if step > 0.05 then
				plannedDump = plannedDump + step
			end
		end
		local dumpScale = (maxDumpVol > 0 and plannedDump > maxDumpVol) and (maxDumpVol / plannedDump) or 1

		heightBufCount = 0
		local addedVolume = 0
		for i = 0, count - 1 do
			local base = i * 4
			local gx = gradeBuf[base + 1]
			local gz = gradeBuf[base + 2]
			local curH = gradeBuf[base + 3]
			local mask = gradeBuf[base + 4]
			local origH = spGetGroundOrigHeight(gx, gz)
			local cap = max(origH + MAX_DUMP_RAISE, TARGET_BEACH_HEIGHT)
			local valleyBias = max(0.35, min(1.85, 1.0 + (avgH - curH) * 0.08))
			local step = min(cap - curH, baseStep * mask * valleyBias) * dumpScale
			if step > 0.05 then
				pushHeightVertex(gx, gz, curH + step, curH)
				addedVolume = addedVolume + step
			end
		end

		flushHeightBuffer(false)

		if addedVolume <= 0.1 then
			return true
		end

		rescueUnitsInArea(rescueX, rescueZ, rescueRad)

		local cargoCost = addedVolume / VERTEX_ELMOS_PER_CARGO
		state.cargo = max(0, state.cargo - cargoCost)
		if state.cargo < 0.1 then
			state.cargo = 0
		end
		syncDredgeRulesParams(unitID)
		local ux, _, uz = spGetUnitPosition(unitID)
		spawnDirtOrWaterFX(ux or tx, uz or tz, 44, 3, random() < 0.35)

		return state.cargo <= 0
	end

	local function extractRampSpec(cmdParams)
		if cmdParams and #cmdParams >= 8 then
			local dirX = cmdParams[5]
			local dirZ = cmdParams[6]
			local len = sqrt(dirX * dirX + dirZ * dirZ)
			if len > 0.01 then
				local grade = max(-MAX_RAMP_GRADE, min(MAX_RAMP_GRADE, cmdParams[7] or 0))
				local halfLen = max(0, min(48, cmdParams[8] or 0))
				return {
					dirX = dirX / len,
					dirZ = dirZ / len,
					grade = grade,
					halfLen = halfLen,
				}
			end
		end
		return nil
	end

	local function evalRampGeometry(tx, tz, targetH, ramp, gx, gz)
		local dx = gx - tx
		local dz = gz - tz
		if ramp and ramp.halfLen > 0.5 then
			local along = dx * ramp.dirX + dz * ramp.dirZ
			local across = abs(-dx * ramp.dirZ + dz * ramp.dirX)
			local clampedAlong = max(-ramp.halfLen, min(ramp.halfLen, along))
			local endDist = abs(along - clampedAlong)
			local sideDist = max(0, across - LEVEL_INNER_RADIUS)
			local skirtDist = sqrt(endDist * endDist + sideDist * sideDist)
			local rampH = targetH + clampedAlong * ramp.grade
			return skirtDist, rampH, (sideDist > endDist)
		end
		local r = sqrt(dx * dx + dz * dz)
		return max(0, r - LEVEL_INNER_RADIUS), targetH, false
	end

	local function computeLevelScanRadius(tx, tz, targetH, ramp)
		local halfLen = ramp and ramp.halfLen or 0
		local topH = targetH + abs(ramp and ramp.grade or 0) * halfLen
		local minOrig = spGetGroundOrigHeight(tx, tz)
		local sampleRad = 56 + halfLen
		for i = 0, 7 do
			local a = (i / 8) * 2 * pi
			local sx = clampMapX(tx + cos(a) * sampleRad)
			local sz = clampMapZ(tz + sin(a) * sampleRad)
			local oh = spGetGroundOrigHeight(sx, sz)
			if oh < minOrig then
				minOrig = oh
			end
		end
		local maxRise = max(0, topH - minOrig)
		local slope = getEmbankmentSlope(minOrig, maxRise, ramp ~= nil and halfLen > 0.5)
		local skirtNeed = maxRise > 2 and min(LEVEL_MAX_SKIRT, ceil(maxRise / slope)) or (LEVEL_RESTORE_RADIUS - LEVEL_INNER_RADIUS)
		local raiseRad = LEVEL_INNER_RADIUS + halfLen + skirtNeed
		return min(LEVEL_MAX_RADIUS + halfLen, max(LEVEL_RESTORE_RADIUS + halfLen, raiseRad))
	end

	-- Analyze whether an Unload / Fill Path node needs raising (guardrail: unload NEVER lowers terrain)
	local function analyzeLevelNode(tx, tz, targetH, ramp)
		local scanRad = computeLevelScanRadius(tx, tz, targetH, ramp)
		local x0, x1, z0, z1 = gridBounds(tx, tz, scanRad)
		local maxDeficit = 0
		local maxSkirtCheck = min(LEVEL_MAX_SKIRT, max(0, scanRad - LEVEL_INNER_RADIUS - (ramp and ramp.halfLen or 0) - SQUARE_SIZE))
		for gz = z0, z1, SQUARE_SIZE do
			for gx = x0, x1, SQUARE_SIZE do
				local skirtDist, rampH, isLateral = evalRampGeometry(tx, tz, targetH, ramp, gx, gz)
				if skirtDist <= 0.01 then
					local curH = spGetGroundHeight(gx, gz)
					local diff = rampH - curH
					if diff > maxDeficit then
						maxDeficit = diff
					end
				elseif skirtDist <= maxSkirtCheck then
					local origH = spGetGroundOrigHeight(gx, gz)
					local rise = rampH - origH
					if rise > 2.0 then
						local embSlope = getEmbankmentSlope(origH, rise, isLateral)
						local coneH = rampH - skirtDist * embSlope
						if coneH > origH + 2.0 then
							local curH = spGetGroundHeight(gx, gz)
							local skirtDef = (coneH - curH) - 2.0
							if skirtDef > maxDeficit then
								maxDeficit = skirtDef
							end
						end
					end
				end
			end
		end
		return maxDeficit, 0
	end

	-- Returns status: "done" | "working" | "need_dirt" | "too_high"
	-- Guardrail: Unload strictly raises low terrain/water toward targetH (or sloped ramp plane) and NEVER lowers terrain.
	-- Conservation: Every tick strictly scales to actual hopper cargo so dirt deposited matches dirt excavated (~1:1).
	local function performLevelTick(unitID, state, tx, tz, targetH, ramp)
		if not MAP_DAMAGE_ENABLED then
			return "done"
		end

		local maxDeficit = analyzeLevelNode(tx, tz, targetH, ramp)
		if maxDeficit <= LEVEL_TOLERANCE then
			return "done"
		end

		if state.cargo <= 0.05 then
			state.cargo = 0
			return "need_dirt"
		end

		local ux, _, uz = spGetUnitPosition(unitID)
		-- Amphibious dredges work from sea level upward when submerged, so deep seabeds (-60) can always raise bridges to dry land (+14)
		local maxReachH = (ux and uz) and (max(0, spGetGroundHeight(ux, uz)) + 42) or targetH
		local scanRad = computeLevelScanRadius(tx, tz, targetH, ramp)
		local maxSkirtRad = min(LEVEL_MAX_SKIRT, max(0, scanRad - LEVEL_INNER_RADIUS))
		local restoreSkirtWidth = LEVEL_RESTORE_RADIUS - LEVEL_INNER_RADIUS
		local x0, x1, z0, z1 = gridBounds(tx, tz, scanRad)
		local hitWater = false
		local clampedByReach = false

		-- Pass 1: compute candidate vertex raises into gradeBuf so we can enforce exact hopper volume budget
		local candCount = 0
		local totalPlannedVol = 0
		for gz = z0, z1, SQUARE_SIZE do
			for gx = x0, x1, SQUARE_SIZE do
				local skirtDist, rampH, isLateral = evalRampGeometry(tx, tz, targetH, ramp, gx, gz)
				local rawRampH = rampH
				if rampH > maxReachH then
					rampH = maxReachH
				end
				if skirtDist <= maxSkirtRad then
					local curH = spGetGroundHeight(gx, gz)
					if rawRampH > maxReachH and skirtDist <= 0.01 and curH < rawRampH - LEVEL_TOLERANCE then
						clampedByReach = true
					end
					local diff = 0
					local stepCap = LEVEL_STEP_PER_TICK
					if skirtDist <= 0.01 then
						if curH < rampH then
							diff = rampH - curH
						end
					else
						local origH = spGetGroundOrigHeight(gx, gz)
						local rise = rampH - origH
						if rise > 2.0 then
							-- Gentle climbable sides on low fills/beaches (0.38), compact steep retaining flanks on tall cliff ramps (up to 1.30)
							local embSlope = getEmbankmentSlope(origH, rise, isLateral)
							local coneH = rampH - skirtDist * embSlope
							if coneH > origH and curH < coneH then
								diff = coneH - curH
								stepCap = LEVEL_STEP_PER_TICK * 1.15
							end
						elseif skirtDist <= restoreSkirtWidth and curH < rampH then
							-- Restoring disturbed terrain (trench/crater) back up to target height without lowering rims
							local t = skirtDist / restoreSkirtWidth
							diff = (rampH - curH) * max(0.4, 1 - t)
						end
					end

					if diff > 0.15 then
						local step = min(diff, stepCap)
						local base = candCount * 4
						gradeBuf[base + 1] = gx
						gradeBuf[base + 2] = gz
						gradeBuf[base + 3] = curH
						gradeBuf[base + 4] = step
						candCount = candCount + 1
						totalPlannedVol = totalPlannedVol + step
					end
				end
			end
		end

		if candCount == 0 or totalPlannedVol <= 0.1 then
			-- Never stall forever playing phantom dirt FX when no terrain could be raised
			if clampedByReach then
				return "too_high"
			end
			return "done"
		end

		-- Enforce exact hopper dirt budget so a near-empty Dredge never dumps a giant free slab
		local maxBudgetVol = state.cargo * VERTEX_ELMOS_PER_CARGO
		local volScale = (totalPlannedVol > maxBudgetVol) and (maxBudgetVol / totalPlannedVol) or 1

		heightBufCount = 0
		local raisedVol = 0
		for i = 0, candCount - 1 do
			local base = i * 4
			local gx = gradeBuf[base + 1]
			local gz = gradeBuf[base + 2]
			local curH = gradeBuf[base + 3]
			local step = gradeBuf[base + 4] * volScale
			if step > 0.08 then
				if curH <= 0 then
					hitWater = true
				end
				pushHeightVertex(gx, gz, curH + step, curH)
				raisedVol = raisedVol + step
			end
		end

		flushHeightBuffer(false)

		if raisedVol <= 0.1 then
			if volScale < 1 then
				state.cargo = 0
				syncDredgeRulesParams(unitID)
				return "need_dirt"
			end
			if clampedByReach then
				return "too_high"
			end
			return "done"
		end

		state.cargo = max(0, state.cargo - (raisedVol / VERTEX_ELMOS_PER_CARGO))

		counter.recordPathNode(state, tx, tz, ramp, targetH)
		local smoothBudget = state.cargo * VERTEX_ELMOS_PER_CARGO
		if smoothBudget > 4 then
			local smoothVol = counter.backCheckPathNodes(state, tx, tz, ramp, targetH, 2, 4, 8, false, smoothBudget, maxReachH)
			if smoothVol > 0 then
				state.cargo = max(0, state.cargo - (smoothVol / VERTEX_ELMOS_PER_CARGO))
			end
		end

		if state.cargo < 0.1 then
			state.cargo = 0
		end
		rescueUnitsInArea(tx, tz, scanRad)
		syncDredgeRulesParams(unitID)

		if hitWater then
			spSpawnCEG("mistycloud", tx, 5, tz, 0, 0.08, 0, 0.008, 0)
		end
		spawnDirtOrWaterFX(tx, tz, LEVEL_RADIUS * 0.55, 3, random() < 0.35)

		local remDef = analyzeLevelNode(tx, tz, targetH, ramp)
		if remDef <= LEVEL_TOLERANCE then
			-- Road-only micro-polish across recent nodes to remove tiny seam kinks without generating free cliff dirt
			local polishBudget = max(24, state.cargo * VERTEX_ELMOS_PER_CARGO)
			local polishVol = counter.backCheckPathNodes(state, tx, tz, ramp, targetH, 4, 4, 6, true, polishBudget, maxReachH)
			if polishVol > 0 then
				state.cargo = max(0, state.cargo - (polishVol / VERTEX_ELMOS_PER_CARGO))
				if state.cargo < 0.1 then
					state.cargo = 0
				end
				syncDredgeRulesParams(unitID)
			end
			return "done"
		end
		if state.cargo <= 0 then
			return "need_dirt"
		end
		return "working"
	end

	local function moveOrWork(unitID, gx, gz, workRange, frame, task)
		local ux, uy, uz = spGetUnitPosition(unitID)
		if not ux then
			return false
		end
		local dx = gx - ux
		local dz = gz - uz
		local horizDist = sqrt(dx * dx + dz * dz)
		local goalGroundH = spGetGroundHeight(gx, gz)
		-- Amphibious dredges operating on deep seabeds use sea level (0) as vertical baseline so deep-water bridges are always reachable
		local unitGroundH = max(0, spGetGroundHeight(ux, uz))
		-- Cannot reach up across a sheer cliff/mesa (>48 elmos vertically above current treads/waterline)
		local tooHighAbove = (goalGroundH - unitGroundH) > 48
		if tooHighAbove then
			task.tooHighChecks = (task.tooHighChecks or 0) + 1
			if horizDist <= workRange + 40 and task.tooHighChecks >= 3 then
				-- Already parked at the base of an unclimbable sheer bank/cliff — let caller advance to next reachable node
				task.tooHighChecks = 0
				return false, "unreachable"
			end
		else
			task.tooHighChecks = 0
		end
		if horizDist > workRange or tooHighAbove then
			-- Detect if a Dredge got hung up on a steep incline/decline while en route:
			-- back-check & smooth the corridor directly ahead first (raise-only), then rescue if still stuck
			if task.lastMoveX then
				local mdx = ux - task.lastMoveX
				local mdz = uz - task.lastMoveZ
				if mdx * mdx + mdz * mdz < 36 then
					task.stuckChecks = (task.stuckChecks or 0) + 1
					local dState = dredgeStates[unitID]
					local isLevelShuttle = dState and (task.cmdID == CMD_LEVEL_PATH or dState.assistTask == task)
					if
						isLevelShuttle
						and task.stuckChecks >= 2
						and task.stuckChecks <= 3
						and (task.inTransitSmooths or 0) < 2
						and dState.pathHistory
						and #dState.pathHistory > 0
					then
						-- Only back-check smooth when stuck on the Dredge's OWN worked corridor (never extrude a free ramp up a natural cliff/mesa!)
						local nearWorked = false
						local hist = dState.pathHistory
						for i = 1, #hist do
							local hdx = ux - hist[i].x
							local hdz = uz - hist[i].z
							if hdx * hdx + hdz * hdz <= 96 * 96 then
								nearWorked = true
								break
							end
						end
						if nearWorked then
							task.inTransitSmooths = (task.inTransitSmooths or 0) + 1
							counter.smoothTraversableCorridor(hist, 0.28, 4, 8, true, 480, unitGroundH + 42)
						end
					end
					if task.stuckChecks >= 5 then
						rescueSingleUnit(unitID, gx, gz)
						task.stuckChecks = 0
					end
				else
					task.stuckChecks = 0
				end
			end
			task.lastMoveX, task.lastMoveZ = ux, uz
			task.wasMoving = true
			-- When approaching an elevated ramp node from far below, use a tighter goal radius so QTPFS routes
			-- onto the smooth ramp centerline instead of stopping in the ditch alongside the steep retaining flank!
			local goalRadius = (goalGroundH - unitGroundH > 26) and min(workRange * 0.85, 36) or (workRange * 0.85)
			spSetUnitMoveGoal(unitID, gx, goalGroundH, gz, goalRadius)
			task.nextWorkFrame = frame + 10
			return false
		end
		task.inTransitSmooths = 0
		-- Stop cleanly at working distance so the Dredge does not roll directly into active fill water/pits
		if task.wasMoving then
			task.wasMoving = false
			task.stuckChecks = 0
			task.lastMoveX, task.lastMoveZ = nil, nil
			spSetUnitMoveGoal(unitID, ux, spGetGroundHeight(ux, uz), uz, 16)
		end
		return true
	end

	-- Resolve target elevation for a CMD_LEVEL_PATH command:
	-- Dragged lines pass explicit targetH in cmdParams[4] (clamped above water so unload never targets underwater);
	-- single clicks auto-target hole rim or dry beach height.
	local function resolveLevelTargetH(tx, tz, cmdParams)
		if cmdParams[4] ~= nil then
			local targetH = cmdParams[4]
			if targetH <= WATER_THRESHOLD then
				targetH = TARGET_BEACH_HEIGHT
			end
			return targetH, true
		end
		local hasWater, hasHole, rimH = analyzeFillTarget(tx, tz)
		if hasWater then
			return max(spGetGroundOrigHeight(tx, tz), TARGET_BEACH_HEIGHT), true
		elseif hasHole then
			return max(spGetGroundOrigHeight(tx, tz), rimH), true
		end
		return nil, false
	end

	local function unitHasQueuedLevelPath(unitID)
		local cmds = spGetUnitCommands(unitID, 20)
		if not cmds then
			return false
		end
		for i = 1, #cmds do
			if cmds[i].id == CMD_LEVEL_PATH then
				return true
			end
		end
		return false
	end

	local function pickAssistLevelNode(leadID, assistUnitID)
		local cmds = spGetUnitCommands(leadID, 40)
		if not cmds or #cmds == 0 then
			return nil
		end
		local candidates = {}
		for i = 1, #cmds do
			local cmd = cmds[i]
			if cmd.id == CMD_LEVEL_PATH and cmd.params and #cmd.params >= 3 then
				local tx = clampMapX(cmd.params[1])
				local tz = clampMapZ(cmd.params[3])
				local targetH, valid = resolveLevelTargetH(tx, tz, cmd.params)
				if valid and targetH then
					local ramp = extractRampSpec(cmd.params)
					local def, exc = analyzeLevelNode(tx, tz, targetH, ramp)
					if def > LEVEL_TOLERANCE or exc > LEVEL_TOLERANCE then
						candidates[#candidates + 1] = { x = tx, z = tz, targetH = targetH, ramp = ramp, idx = i }
					end
				end
			end
		end
		if #candidates == 0 then
			return nil
		end
		-- Work contiguously on the leading 2 overlapping front nodes (never jump ahead to create detached islands!)
		if #candidates >= 2 then
			local frontIndex = (assistUnitID % 2 == 0) and 2 or 1
			if frontIndex == 1 and #candidates >= 2 then
				-- Still give the first assistant node 2 when only 1 assistant is present so it spreads cleanly from the lead
				local otherAssistOnTwo = false
				for uid, st in pairs(dredgeStates) do
					if uid ~= assistUnitID and st.assistTask and st.assistTask.node then
						local n = st.assistTask.node
						if abs(n.x - candidates[2].x) < 4 and abs(n.z - candidates[2].z) < 4 then
							otherAssistOnTwo = true
							break
						end
					end
				end
				if not otherAssistOnTwo then
					frontIndex = 2
				end
			end
			return candidates[frontIndex]
		end
		return candidates[1]
	end

	local function handleShuttleSubtask(unitID, state, task, frame)
		local zone = state.dirtZone
		if not zone then
			task.subMode = nil
			return false
		end
		if task.subMode == "fetch_dirt" then
			if state.cargo >= MAX_CARGO then
				task.subMode = nil
				task.zoneX, task.zoneZ = nil, nil
				task.nextWorkFrame = frame + 1
				return false
			end
			if not task.zoneX then
				task.zoneX, task.zoneZ = pickSpotInZone(zone, true, unitID)
			end
			if moveOrWork(unitID, task.zoneX, task.zoneZ, DIG_WORK_RANGE, frame, task) then
				local full = performDigTick(unitID, state, task.zoneX, task.zoneZ)
				if full then
					if state.cargo <= 0.1 then
						-- Load Area exhausted at safe excavation slope; wait cleanly for player to relocate/widen it
						task.nextWorkFrame = frame + 45
					else
						task.subMode = nil
						task.zoneX, task.zoneZ = nil, nil
						task.nextWorkFrame = frame + 1
					end
				else
					task.nextWorkFrame = frame + WORK_INTERVAL
				end
			end
			return true
		elseif task.subMode == "dump_dirt" then
			if state.cargo <= 0 then
				task.subMode = nil
				task.zoneX, task.zoneZ = nil, nil
				task.nextWorkFrame = frame + 1
				return false
			end
			if not task.zoneX then
				task.zoneX, task.zoneZ = pickSpotInZone(zone, false, unitID)
			end
			if moveOrWork(unitID, task.zoneX, task.zoneZ, FILL_WORK_RANGE, frame, task) then
				local empty = performZoneDumpTick(unitID, state, task.zoneX, task.zoneZ)
				if empty then
					task.subMode = nil
					task.zoneX, task.zoneZ = nil, nil
					task.nextWorkFrame = frame + 1
				else
					task.nextWorkFrame = frame + WORK_INTERVAL
				end
			end
			return true
		end
		return false
	end

	local function updateDredgeAssist(unitID, state, leadID, frame)
		local leadState = dredgeStates[leadID]
		if not leadState or not spValidUnitID(leadID) then
			state.assistTask = nil
			return true
		end

		-- Inherit Lead Dredge's Loading Area live
		if leadState.dirtZone ~= state.dirtZone then
			state.dirtZone = leadState.dirtZone
			syncDredgeRulesParams(unitID)
		end

		local task = state.assistTask
		if not task then
			task = { nextWorkFrame = frame, subMode = nil, node = nil }
			state.assistTask = task
		end

		if frame < task.nextWorkFrame then
			return false
		end

		-- Complete active Load Area gather/dump shuttle first
		if handleShuttleSubtask(unitID, state, task, frame) then
			return false
		end

		-- 1. Work on Lead Dredge's Level Path queue, shuttling back to shared Load Area repeatedly until finished
		local node = task.node
		if node then
			local def, exc = analyzeLevelNode(node.x, node.z, node.targetH, node.ramp)
			if def <= LEVEL_TOLERANCE and exc <= LEVEL_TOLERANCE then
				node = nil
				task.node = nil
			end
		end
		if not node then
			node = pickAssistLevelNode(leadID, unitID)
			task.node = node
		end

		if node then
			local def, exc = analyzeLevelNode(node.x, node.z, node.targetH, node.ramp)
			if def > LEVEL_TOLERANCE and exc <= LEVEL_TOLERANCE and state.cargo <= 0 and state.dirtZone then
				task.subMode = "fetch_dirt"
				task.zoneX, task.zoneZ = nil, nil
				handleShuttleSubtask(unitID, state, task, frame)
				return false
			elseif exc > LEVEL_TOLERANCE and def <= LEVEL_TOLERANCE and state.cargo >= MAX_CARGO and state.dirtZone then
				task.subMode = "dump_dirt"
				task.zoneX, task.zoneZ = nil, nil
				handleShuttleSubtask(unitID, state, task, frame)
				return false
			end

			local effRange = task.creepRange or FILL_WORK_RANGE
			local inRange, moveStatus = moveOrWork(unitID, node.x, node.z, effRange, frame, task)
			if moveStatus == "unreachable" then
				task.node = nil
				task.creepRange = nil
				task.tooHighTries = 0
				task.nextWorkFrame = frame + 10
			elseif inRange then
				local status = performLevelTick(unitID, state, node.x, node.z, node.targetH, node.ramp)
				if status == "done" then
					task.node = nil
					task.creepRange = nil
					task.tooHighTries = 0
					task.nextWorkFrame = frame + 1
				elseif status == "too_high" then
					task.tooHighTries = (task.tooHighTries or 0) + 1
					if task.tooHighTries <= 2 and effRange > 44 then
						task.creepRange = max(36, effRange - 38)
						task.nextWorkFrame = frame + 1
					else
						task.node = nil
						task.creepRange = nil
						task.tooHighTries = 0
						task.nextWorkFrame = frame + 10
					end
				elseif status == "need_dirt" then
					task.creepRange = nil
					task.tooHighTries = 0
					if state.dirtZone then
						task.subMode = "fetch_dirt"
						task.zoneX, task.zoneZ = nil, nil
						task.nextWorkFrame = frame + 1
					else
						task.nextWorkFrame = frame + WORK_INTERVAL
					end
				elseif status == "need_dump" then
					task.creepRange = nil
					task.tooHighTries = 0
					if state.dirtZone then
						task.subMode = "dump_dirt"
						task.zoneX, task.zoneZ = nil, nil
						task.nextWorkFrame = frame + 1
					else
						task.nextWorkFrame = frame + WORK_INTERVAL
					end
				else
					task.creepRange = nil
					task.tooHighTries = 0
					task.nextWorkFrame = frame + WORK_INTERVAL
				end
			end
			return false
		end

		-- 2. If Lead Dredge is filling up at its Load Area (pre-loading before a path), fill up alongside it!
		if state.dirtZone and state.cargo < MAX_CARGO and leadState.activeTask and leadState.activeTask.cmdID == CMD_LOAD_AREA then
			task.subMode = "fetch_dirt"
			task.zoneX, task.zoneZ = nil, nil
			handleShuttleSubtask(unitID, state, task, frame)
			return false
		end

		-- 3. Idle follow near Lead Dredge
		local lx, _, lz = spGetUnitPosition(leadID)
		if lx then
			moveOrWork(unitID, lx, lz, 120, frame, task)
		end
		task.nextWorkFrame = frame + 15
		return false
	end

	local function updateDredgeTask(unitID, state, frame)
		local curCmdID, _, curTag, p1 = spGetUnitCurrentCommand(unitID)
		if curCmdID == CMD_ASSIST_DREDGE and p1 then
			state.activeTask = nil
			local finished = updateDredgeAssist(unitID, state, p1, frame)
			if finished then
				spUnitFinishCommand(unitID)
			end
			return
		else
			state.assistTask = nil
		end

		local task = state.activeTask
		if not task then
			return
		end

		if curCmdID ~= task.cmdID or (task.cmdTag and curTag ~= task.cmdTag) then
			state.activeTask = nil
			state.warnedInvalidFill = false
			return
		end

		if frame < task.nextWorkFrame then
			return
		end

		-- Handle active Load Area gather/dump shuttle while executing a Level Path
		if handleShuttleSubtask(unitID, state, task, frame) then
			return
		end

		-- Standalone Load Area order: drive to Load Area and fill hopper to 100%
		if task.cmdID == CMD_LOAD_AREA then
			if state.cargo >= MAX_CARGO then
				state.activeTask = nil
				spUnitFinishCommand(unitID)
				return
			end
			if not task.workX then
				if state.dirtZone then
					task.workX, task.workZ = pickSpotInZone(state.dirtZone, true, unitID)
				else
					task.workX, task.workZ = task.x, task.z
				end
			end
			if moveOrWork(unitID, task.workX, task.workZ, DIG_WORK_RANGE, frame, task) then
				local done = performDigTick(unitID, state, task.workX, task.workZ)
				if done then
					state.activeTask = nil
					spUnitFinishCommand(unitID)
				else
					task.nextWorkFrame = frame + WORK_INTERVAL
				end
			end
			return
		end

		-- Unload / Level Path order: raise to targetH (or ramp plane), immediately returning to Load Area whenever empty!
		if task.cmdID == CMD_LEVEL_PATH then
			local def, exc = analyzeLevelNode(task.x, task.z, task.targetH, task.ramp)
			if def <= LEVEL_TOLERANCE and exc <= LEVEL_TOLERANCE then
				state.activeTask = nil
				state.warnedNeedsZone = false
				spUnitFinishCommand(unitID)
				return
			elseif def > LEVEL_TOLERANCE and exc <= LEVEL_TOLERANCE and state.cargo <= 0 and state.dirtZone then
				task.subMode = "fetch_dirt"
				task.zoneX, task.zoneZ = nil, nil
				handleShuttleSubtask(unitID, state, task, frame)
				return
			elseif exc > LEVEL_TOLERANCE and def <= LEVEL_TOLERANCE and state.cargo >= MAX_CARGO and state.dirtZone then
				task.subMode = "dump_dirt"
				task.zoneX, task.zoneZ = nil, nil
				handleShuttleSubtask(unitID, state, task, frame)
				return
			end

			local effRange = task.creepRange or FILL_WORK_RANGE
			local inRange, moveStatus = moveOrWork(unitID, task.x, task.z, effRange, frame, task)
			if moveStatus == "unreachable" then
				state.activeTask = nil
				state.warnedNeedsZone = false
				spUnitFinishCommand(unitID)
				return
			elseif inRange then
				local status = performLevelTick(unitID, state, task.x, task.z, task.targetH, task.ramp)
				if status == "done" then
					state.activeTask = nil
					state.warnedNeedsZone = false
					spUnitFinishCommand(unitID)
				elseif status == "too_high" then
					task.tooHighTries = (task.tooHighTries or 0) + 1
					if task.tooHighTries <= 2 and effRange > 44 then
						-- Creep closer onto the ramp/shore already raised so unitH rises with the fill
						task.creepRange = max(36, effRange - 38)
						task.nextWorkFrame = frame + 1
					else
						-- Cannot reach higher on this steep cliff node — advance to the next bridge node instead of locking up
						state.activeTask = nil
						state.warnedNeedsZone = false
						spUnitFinishCommand(unitID)
					end
				elseif status == "need_dirt" then
					task.creepRange = nil
					task.tooHighTries = 0
					if state.dirtZone then
						-- Immediately turn around to refill at Load Area on next frame
						task.subMode = "fetch_dirt"
						task.zoneX, task.zoneZ = nil, nil
						task.nextWorkFrame = frame + 1
					else
						if not state.warnedNeedsZone then
							spEcho("[Dredge] Out of dirt — set a Loading Area (Load hotkey or E) so it can refill and repeat.")
							state.warnedNeedsZone = true
						end
						task.nextWorkFrame = frame + 30
					end
				elseif status == "need_dump" then
					task.creepRange = nil
					task.tooHighTries = 0
					if state.dirtZone then
						task.subMode = "dump_dirt"
						task.zoneX, task.zoneZ = nil, nil
						task.nextWorkFrame = frame + 1
					else
						if not state.warnedNeedsZone then
							spEcho("[Dredge] Hopper full while cutting — set a Loading/Deposition Area (Load hotkey or E) to dump excess dirt.")
							state.warnedNeedsZone = true
						end
						task.nextWorkFrame = frame + 30
					end
				else
					task.creepRange = nil
					task.tooHighTries = 0
					task.nextWorkFrame = frame + WORK_INTERVAL
				end
			end
		end
	end

	local function setDredgeDirtZone(unitID, cmdParams)
		local state = dredgeStates[unitID]
		if not state or #cmdParams < 3 then
			return
		end
		local cx = clampMapX(cmdParams[1])
		local cz = clampMapZ(cmdParams[3])
		local zone
		if #cmdParams >= 6 and cmdParams[6] == 1 then
			local halfW = max(48, min(600, abs(cmdParams[4] or DEFAULT_ZONE_RADIUS)))
			local halfH = max(48, min(600, abs(cmdParams[5] or DEFAULT_ZONE_RADIUS)))
			zone = {
				cx = cx,
				cz = cz,
				isRect = true,
				halfW = halfW,
				halfH = halfH,
				radius = max(halfW, halfH),
			}
		else
			local radius = max(56, min(600, cmdParams[4] or DEFAULT_ZONE_RADIUS))
			zone = {
				cx = cx,
				cz = cz,
				isRect = false,
				halfW = radius,
				halfH = radius,
				radius = radius,
			}
		end
		state.dirtZone = zone
		state.warnedNeedsZone = false
		state.warnedExhaustedZone = false
		if state.activeTask then
			state.activeTask.zoneX, state.activeTask.zoneZ = nil, nil
		end
		syncDredgeRulesParams(unitID)
		broadcastZones()
	end

	function gadget:Initialize()
		gadgetHandler:RegisterCMDID(CMD_DRILL_CHARGE)
		gadgetHandler:RegisterCMDID(CMD_DETONATE_CHARGES)
		gadgetHandler:RegisterCMDID(CMD_AUTO_DETONATE)
		gadgetHandler:RegisterCMDID(CMD_LOAD_AREA)
		gadgetHandler:RegisterCMDID(CMD_LEVEL_PATH)
		gadgetHandler:RegisterCMDID(CMD_ASSIST_DREDGE)

		gadgetHandler:RegisterAllowCommand(CMD_DRILL_CHARGE)
		gadgetHandler:RegisterAllowCommand(CMD_DETONATE_CHARGES)
		gadgetHandler:RegisterAllowCommand(CMD_AUTO_DETONATE)
		gadgetHandler:RegisterAllowCommand(CMD_LOAD_AREA)
		gadgetHandler:RegisterAllowCommand(CMD_LEVEL_PATH)
		gadgetHandler:RegisterAllowCommand(CMD_ASSIST_DREDGE)
		gadgetHandler:RegisterAllowCommand(CMD.GUARD)

		local expWDIDs, nExpWD = counter.sortedKeys(counter.burrowExplosiveDefs)
		for i = 1, nExpWD do
			gadgetHandler:RegisterExplosion(expWDIDs[i])
		end

		registerFactoryBuildOptions()

		-- Populate active mines & seismic sensors if reloaded mid-game
		local allUnits = Spring.GetAllUnits()
		for i = 1, #allUnits do
			local uid = allUnits[i]
			if not Spring.GetUnitIsBeingBuilt(uid) then
				counter.registerUnit(uid, spGetUnitDefID(uid))
			end
		end

		GG.TerraformingPair = {
			CMD_DRILL_CHARGE = CMD_DRILL_CHARGE,
			CMD_DETONATE_CHARGES = CMD_DETONATE_CHARGES,
			CMD_AUTO_DETONATE = CMD_AUTO_DETONATE,
			CMD_LOAD_AREA = CMD_LOAD_AREA,
			CMD_LEVEL_PATH = CMD_LEVEL_PATH,
			CMD_ASSIST_DREDGE = CMD_ASSIST_DREDGE,
			TRENCH_BLAST_RADIUS = TRENCH.BLAST_RADIUS,
			MINE_MOLE_MIN_RANGE = counter.MINE_MOLE_MIN_RANGE,
			GetPlantedCharges = function()
				return plantedCharges
			end,
			GetMoleState = function(unitID)
				return moleStates[unitID]
			end,
			GetDredgeState = function(unitID)
				return dredgeStates[unitID]
			end,
			GetSeismicContacts = function(allyTeamID)
				if allyTeamID == nil then
					return counter.seismicContacts
				end
				local out = {}
				for i = 1, #counter.seismicContacts do
					local c = counter.seismicContacts[i]
					if c.allyTeam == allyTeamID then
						out[#out + 1] = c
					end
				end
				return out
			end,
			AnalyzeFillTarget = analyzeFillTarget,
			AnalyzeLevelNode = analyzeLevelNode,
			DetonateCharge = detonateCharge,
		}
	end

	function gadget:Shutdown()
		blastReveal.cleanupAll()
		GG.TerraformingPair = nil
	end

	function gadget:AllowUnitTransfer(unitID, unitDefID)
		return unitDefID ~= blastReveal.defID
	end

	function gadget:GameFrame(frame)
		if not factoriesRegistered then
			registerFactoryBuildOptions()
		end

		local burrowed = 0
		local moleIDs, nMoles = counter.sortedKeys(moleStates)
		for m = 1, nMoles do
			local unitID = moleIDs[m]
			local state = moleStates[unitID]
			if state and state.tunnel then
				if spValidUnitID(unitID) then
					burrowed = burrowed + 1
					updateMoleTunnel(unitID, state, frame)
				else
					moleStates[unitID] = nil
				end
			end
		end
		counter.burrowedCount = burrowed

		local toDetonate = nil
		for chargeID, charge in pairs(plantedCharges) do
			if charge.detonateFrame and frame >= charge.detonateFrame then
				toDetonate = toDetonate or {}
				toDetonate[#toDetonate + 1] = chargeID
			end
		end
		if toDetonate then
			if #toDetonate > 1 then
				table.sort(toDetonate)
			end
			heightBufCount = 0
			counter.batchPendingH = {}
			for i = 1, #toDetonate do
				detonateCharge(toDetonate[i], true, i)
			end
			flushHeightBuffer(false)
			counter.batchPendingH = {}
			broadcastCharges()
		end

		local dredgeIDs, nDredges = counter.sortedKeys(dredgeStates)
		for d = 1, nDredges do
			local unitID = dredgeIDs[d]
			local state = dredgeStates[unitID]
			if state then
				if spValidUnitID(unitID) then
					updateDredgeTask(unitID, state, frame)
				else
					dredgeStates[unitID] = nil
				end
			end
		end

		if frame % 4 == 0 then
			counter.updateMinesVsMoles()
		end
		if frame % 15 == 0 then
			counter.updateSeismicSensors(frame)
		end
		blastReveal.update(frame)
	end

	function gadget:UnitFinished(unitID, unitDefID)
		counter.registerUnit(unitID, unitDefID)
	end

	function gadget:UnitGiven(unitID, unitDefID)
		if counter.activeMines[unitID] or counter.activeSensors[unitID] or not Spring.GetUnitIsBeingBuilt(unitID) then
			counter.registerUnit(unitID, unitDefID)
		end
	end

	function gadget:UnitPreDamaged(unitID, unitDefID, unitTeam, damage, paralyzer, weaponDefID)
		if MOLE_DEFS[unitDefID] and not paralyzer and damage and damage > 0 and weaponDefID and weaponDefID > 0 then
			if counter.mineWeaponDefs[weaponDefID] then
				return max(damage * 5.0, counter.MINE_MOLE_LETHAL_DAMAGE)
			end
			local mState = moleStates[unitID]
			if mState and mState.tunnel then
				-- Suppress native 3D splash for watched explosive ordnance (handled with decreased soil-attenuated concussion in Explosion)
				if counter.burrowExplosiveDefs[weaponDefID] then
					return 0
				end
				return damage * counter.BURROW_CONCUSSION_MULT
			end
		end
		return damage
	end

	function gadget:Explosion(weaponDefID, px, py, pz, attackerID)
		if counter.burrowedCount <= 0 then
			return false
		end
		local wInfo = counter.burrowExplosiveDefs[weaponDefID]
		if not wInfo then
			return false
		end
		-- Only surface/ground-level impacts transmit concussive shock into tunnels (ignore high-altitude AA bursts)
		local gy = spGetGroundHeight(px, pz)
		if py > max(0, gy) + 40 then
			return false
		end
		local concRad = max(40, min(140, wInfo.aoe * 0.9 + 16))
		local concRadSq = concRad * concRad
		local moleIDs, nMoles = counter.sortedKeys(moleStates)
		for m = 1, nMoles do
			local moleID = moleIDs[m]
			local mState = moleStates[moleID]
			if mState and mState.tunnel and moleID ~= attackerID and spValidUnitID(moleID) and not spGetUnitIsDead(moleID) then
				local dx = mState.tunnel.x - px
				local dz = mState.tunnel.z - pz
				local distSq = dx * dx + dz * dz
				if distSq <= concRadSq then
					local dist = sqrt(distSq)
					local falloff = 1 - (dist / concRad) * 0.75
					local concDmg = wInfo.dmg * counter.BURROW_CONCUSSION_MULT * falloff
					if concDmg > 1 then
						spAddUnitDamage(moleID, concDmg, 0, attackerID)
						spawnDirtOrWaterFX(mState.tunnel.x, mState.tunnel.z, 14, 2, false)
					end
				end
			end
		end
		return false
	end

	function gadget:UnitCreated(unitID, unitDefID)
		if MOLE_DEFS[unitDefID] then
			moleStates[unitID] = {
				autoDetonate = true,
				tunnel = nil,
				charges = {},
				lastChargeID = nil,
			}
			spInsertUnitCmdDesc(unitID, CMD_DESC.DRILL)
			spInsertUnitCmdDesc(unitID, CMD_DESC.DETONATE)
			spInsertUnitCmdDesc(unitID, CMD_DESC.AUTO_DET)
			syncMoleRulesParams(unitID)
		elseif DREDGE_DEFS[unitDefID] then
			dredgeStates[unitID] = {
				cargo = 0,
				dirtZone = nil,
				activeTask = nil,
				assistTask = nil,
				warnedInvalidFill = false,
				warnedNeedsZone = false,
			}
			spInsertUnitCmdDesc(unitID, CMD_DESC.LOAD_AREA)
			spInsertUnitCmdDesc(unitID, CMD_DESC.LEVEL_PATH)
			syncDredgeRulesParams(unitID)
		end
	end

	function gadget:UnitDestroyed(unitID, unitDefID)
		blastReveal.entries[unitID] = nil
		counter.activeMines[unitID] = nil
		counter.activeSensors[unitID] = nil
		if MOLE_DEFS[unitDefID] and moleStates[unitID] then
			local tunnel = moleStates[unitID].tunnel
			if tunnel then
				local gy = spGetGroundHeight(tunnel.x, tunnel.z)
				spSpawnCEG("genericshellexplosion-medium", tunnel.x, max(0, gy) + 4, tunnel.z, 0, 1, 0, 12, 0)
				spawnDirtOrWaterFX(tunnel.x, tunnel.z, 28, 6, true)
				mcDisable(unitID)
			end
			moleStates[unitID] = nil
		elseif DREDGE_DEFS[unitDefID] and dredgeStates[unitID] then
			local hadZone = dredgeStates[unitID].dirtZone ~= nil
			dredgeStates[unitID] = nil
			if hadZone then
				broadcastZones()
			end
		end
	end

	function gadget:AllowCommand(
		unitID,
		unitDefID,
		teamID,
		cmdID,
		cmdParams,
		cmdOptions,
		cmdTag,
		playerID,
		fromSynced,
		fromLua,
		fromInsert
	)
		if cmdID == CMD_DRILL_CHARGE then
			return MOLE_DEFS[unitDefID] == true and #cmdParams >= 3
		elseif cmdID == CMD_DETONATE_CHARGES then
			if MOLE_DEFS[unitDefID] and fromInsert == nil then
				armMoleCharges(unitID, MOLE.MANUAL_CASCADE_BASE, MOLE.MANUAL_CASCADE_STEP, false)
			end
			return false
		elseif cmdID == CMD_AUTO_DETONATE then
			if MOLE_DEFS[unitDefID] and fromInsert == nil then
				local state = moleStates[unitID]
				if state then
					local newMode = (cmdParams[1] and cmdParams[1] ~= 0) and 1 or 0
					state.autoDetonate = (newMode == 1)
					local idx = spFindUnitCmdDesc(unitID, CMD_AUTO_DETONATE)
					if idx then
						spEditUnitCmdDesc(unitID, idx, { params = { newMode, "detonateremote", "detonatetimed" } })
					end
				end
			end
			return false
		elseif cmdID == CMD_LOAD_AREA then
			if not DREDGE_DEFS[unitDefID] or #cmdParams < 3 then
				return false
			end
			if fromInsert == nil then
				-- Always persist the Loading / Deposition Area on the unit!
				setDredgeDirtZone(unitID, cmdParams)
				-- If the Dredge already has a Level Path queued, update its Load Area WITHOUT wiping the path queue!
				if unitHasQueuedLevelPath(unitID) then
					return false
				end
			end
			-- Otherwise queue it so the Dredge immediately drives to the Load Area and fills its hopper to 100%
			return true
		elseif cmdID == CMD_LEVEL_PATH then
			return DREDGE_DEFS[unitDefID] == true and #cmdParams >= 3
		elseif cmdID == CMD_ASSIST_DREDGE then
			return DREDGE_DEFS[unitDefID] == true and #cmdParams >= 1
		elseif cmdID == CMD.GUARD then
			if DREDGE_DEFS[unitDefID] and #cmdParams >= 1 and fromInsert == nil then
				local leadID = cmdParams[1]
				if leadID and leadID ~= unitID and dredgeStates[leadID] and spValidUnitID(leadID) then
					local leadTeam = spGetUnitTeam(leadID)
					if teamID == leadTeam or spAreTeamsAllied(teamID, leadTeam) then
						if dredgeStates[leadID].dirtZone then
							dredgeStates[unitID].dirtZone = dredgeStates[leadID].dirtZone
							syncDredgeRulesParams(unitID)
							broadcastZones()
						end
						spGiveOrderToUnit(unitID, CMD_ASSIST_DREDGE, { leadID }, cmdOptions and cmdOptions.coded or 0)
						return false
					end
				end
			end
			return true
		end
		return true
	end

	function gadget:CommandFallback(unitID, unitDefID, teamID, cmdID, cmdParams, cmdOptions, cmdTag)
		if cmdID == CMD_DRILL_CHARGE and MOLE_DEFS[unitDefID] then
			local state = moleStates[unitID]
			if not state then
				return true, true
			end
			if state.tunnel then
				return true, false
			end
			local tx = clampMapX(cmdParams[1])
			local tz = clampMapZ(cmdParams[3])
			local ux, _, uz = spGetUnitPosition(unitID)
			if not ux then
				return true, true
			end
			local dx = tx - ux
			local dz = tz - uz
			if sqrt(dx * dx + dz * dz) > MOLE.DRILL_WORK_RANGE then
				spSetUnitMoveGoal(unitID, tx, spGetGroundHeight(tx, tz), tz, MOLE.DRILL_WORK_RANGE * 0.6)
				return true, false
			end
			if startSubmerging(unitID, tx, tz, cmdTag) then
				return true, false
			end
			if getUnitChargeCount(unitID) >= MOLE.MAX_CHARGES_PER_MOLE then
				-- If existing charges are already armed to detonate, wait instead of dropping queued trench waypoints
				local hasArmed = false
				for cid in pairs(state.charges) do
					local c = plantedCharges[cid]
					if c and c.detonateFrame then
						hasArmed = true
						break
					end
				end
				if hasArmed then
					return true, false
				end
				return true, true
			end
			return true, false
		elseif cmdID == CMD_ASSIST_DREDGE and DREDGE_DEFS[unitDefID] then
			local leadID = cmdParams[1]
			if not leadID or not dredgeStates[leadID] or not spValidUnitID(leadID) then
				return true, true
			end
			return true, false
		elseif (cmdID == CMD_LOAD_AREA or cmdID == CMD_LEVEL_PATH) and DREDGE_DEFS[unitDefID] then
			local state = dredgeStates[unitID]
			if not state then
				return true, true
			end
			local tx = clampMapX(cmdParams[1])
			local tz = clampMapZ(cmdParams[3])
			if cmdID == CMD_LOAD_AREA and state.cargo >= MAX_CARGO then
				return true, true
			end
			local targetH = nil
			local ramp = nil
			if cmdID == CMD_LEVEL_PATH then
				local valid
				targetH, valid = resolveLevelTargetH(tx, tz, cmdParams)
				if not valid then
					if not state.warnedInvalidFill then
						spEcho("[Dredge] Drag a Level Path from start to destination, or click a trench/hole or water.")
						state.warnedInvalidFill = true
					end
					return true, true
				end
				ramp = extractRampSpec(cmdParams)
			end
			if not state.activeTask or state.activeTask.cmdTag ~= cmdTag then
				state.warnedInvalidFill = false
				state.warnedNeedsZone = false
				state.activeTask = {
					cmdID = cmdID,
					cmdTag = cmdTag,
					x = tx,
					z = tz,
					targetH = targetH,
					ramp = ramp,
					workX = nil,
					workZ = nil,
					subMode = nil,
					zoneX = nil,
					zoneZ = nil,
					nextWorkFrame = spGetGameFrame(),
				}
			end
			return true, false
		end
		return false, false
	end
else
	local function onChargesUpdate()
		local charges = {}
		local syncedList = SYNCED.TerraformingChargesSnapshot
		if syncedList then
			for i, c in spairs(syncedList) do
				charges[i] = {
					id = c.id,
					chainID = c.chainID,
					prevChargeID = c.prevChargeID,
					teamID = c.teamID,
					ownerID = c.ownerID,
					x = c.x,
					z = c.z,
					dirX = c.dirX,
					dirZ = c.dirZ,
					halfLen = c.halfLen,
					detonateFrame = c.detonateFrame,
				}
			end
		end
		if Script.LuaUI("TerraformingChargesUpdate") then
			Script.LuaUI.TerraformingChargesUpdate(charges)
		end
		return true
	end

	local function onZonesUpdate()
		local zones = {}
		local syncedList = SYNCED.TerraformingZonesSnapshot
		if syncedList then
			for i, z in spairs(syncedList) do
				zones[i] = {
					unitID = z.unitID,
					teamID = z.teamID,
					cx = z.cx,
					cz = z.cz,
					isRect = z.isRect == 1,
					halfW = z.halfW,
					halfH = z.halfH,
					radius = z.radius,
				}
			end
		end
		if Script.LuaUI("TerraformingZonesUpdate") then
			Script.LuaUI.TerraformingZonesUpdate(zones)
		end
		return true
	end

	local function onWaterDirty(_, urgent)
		if Script.LuaUI("TerraformingWaterDirty") then
			Script.LuaUI.TerraformingWaterDirty(urgent == 1)
		end
		return true
	end

	local function onSeismicUpdate()
		local contacts = {}
		local syncedList = SYNCED.TerraformingSeismicSnapshot
		if syncedList then
			for i, c in spairs(syncedList) do
				contacts[i] = {
					x = c.x,
					z = c.z,
					allyTeam = c.allyTeam,
					moleID = c.moleID,
					mode = c.mode,
					frame = c.frame,
				}
			end
		end
		if Script.LuaUI("TerraformingSeismicUpdate") then
			Script.LuaUI.TerraformingSeismicUpdate(contacts)
		end
		return true
	end

	function gadget:Initialize()
		gadgetHandler:AddSyncAction(SYNC_CHARGES, onChargesUpdate)
		gadgetHandler:AddSyncAction(SYNC_ZONES, onZonesUpdate)
		gadgetHandler:AddSyncAction(SYNC_WATER_DIRTY, onWaterDirty)
		gadgetHandler:AddSyncAction(SYNC_SEISMIC, onSeismicUpdate)
		if Spring.SetCustomCommandDrawData then
			-- Register custom queue draw data so Recoil's command-queue renderer tracks waypoint
			-- positions and draws Shift-queued Move/Patrol lines from the end of the trench/fill path.
			Spring.SetCustomCommandDrawData(CMD_DRILL_CHARGE, CMD.MOVE, { 1.0, 0.55, 0.12, 0.45 }, false)
			Spring.SetCustomCommandDrawData(CMD_LEVEL_PATH, CMD.MOVE, { 0.35, 0.9, 0.45, 0.40 }, false)
			Spring.SetCustomCommandDrawData(CMD_LOAD_AREA, CMD.LOAD_UNITS, { 0.95, 0.65, 0.18, 0.35 }, false)
		end
	end

	function gadget:Shutdown()
		gadgetHandler:RemoveSyncAction(SYNC_CHARGES)
		gadgetHandler:RemoveSyncAction(SYNC_ZONES)
		gadgetHandler:RemoveSyncAction(SYNC_WATER_DIRTY)
		gadgetHandler:RemoveSyncAction(SYNC_SEISMIC)
	end
end
