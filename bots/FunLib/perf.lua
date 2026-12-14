--[[
    Extreme Lite performance helpers.

    Why this exists:
    Dota 2 calls GetDesire() of *every* mode script once per frame for every bot
    (roughly 20 modes x 10 bots), and Think() of the winning mode once per frame.
    Several of those functions issue dozens of native C++ queries per call
    (mode_farm_generic.lua alone has ~100 inside GetDesire) and allocate many
    temporary tables, which is the main source of main-thread spikes and GC
    churn in a local hosted lobby.

    Two mechanisms are used:

    1. Time throttling - a callback is recomputed at most once per interval and
       the previous result is returned in between.
    2. Phase staggering - each bot offsets its own schedule by playerID/10 of
       the interval, so ten bots do not all recompute on the same server tick.
       This turns a periodic spike into a smooth trickle.

    All intervals are in seconds of game time. Keep the file Lua 5.1 compatible
    (no goto, no bitwise operators, no 5.2+ stdlib calls).
]]

local Perf = {}

--============================================================================
-- Intervals (tuning knobs)
--============================================================================

-- Recompute interval of a normal mode desire (farm, roam, laning, team roam).
Perf.DesireInterval = 1.00

-- Recompute interval of modes whose desire is expensive and not urgent:
-- push, defend, shop, roshan, outpost, rune.
Perf.SlowDesireInterval = 2.50

-- Minimum time between two Think() executions of the active mode.
-- Actions (move/attack/cast orders) persist until replaced, so a lower rate only
-- makes reactions later, not movement choppier.
Perf.ThinkInterval = 0.30

-- Minimum time between two recalculations of ability / item usage.
-- Hero SkillsComplement runs dozens of native queries per invocation.
Perf.AbilityUsageInterval = 0.60

-- Minimum time between two item purchase state machine steps.
Perf.PurchaseInterval = 2.00

-- Courier management and ability level up are not time critical at all.
Perf.CourierInterval = 3.00
Perf.LevelUpInterval = 2.00

-- Minimum time between two minion AI executions (only used when
-- DisableMinionThink is false).
Perf.MinionThinkInterval = 2.50

--============================================================================
-- Extreme Lite hard cuts (set any of these to false to restore the feature)
--============================================================================

-- Summoned units and illusions are left to the engine's default minion AI.
-- Each controlled unit otherwise costs a full Lua Think callback.
Perf.DisableMinionThink = true

-- Supports never place wards. Ward spot selection is the most expensive
-- remaining decision (hundreds of candidates, each with passability / vision /
-- enemy ward queries) and skipping it also keeps the ward spot database out of
-- memory.
Perf.DisableWardMode = true

-- Bots no longer walk to outposts. Outpost capture only grants XP.
Perf.DisableOutpostMode = true

-- Spread callback schedules across the interval instead of aligning them.
Perf.StaggerPhase = true

-- Multiplies every interval above. 1 = the values written here. Use 3-5 as a
-- quick diagnostic preset ("is the Lua work the bottleneck at all?") or for a
-- permanently calmer lobby.
Perf.IntervalScale = 1

--============================================================================
-- Diagnostics (see docs/PERF_MEASURE.md)
--============================================================================

-- Collect per-callback cost and print a "[Perf]" line to the console every
-- Perf.ProfileReportEvery seconds of game time. Leave it off for normal play.
--
-- Note on the timing: Dota 2 exposes no high resolution wall clock to bot Lua,
-- so os.clock() (process CPU time) is used. The client and the server share one
-- process, so a measurement window also collects CPU burned by other threads.
-- Treat the reported total as an UPPER BOUND; the call counts are exact.
-- Left off for normal play: printing costs console work, and with -condebug on
-- every printed line also hits the disk. Set it to true (and launch with
-- -condebug) only for a dedicated measurement game.
Perf.Profile = false
Perf.ProfileReportEvery = 30

--============================================================================
-- Internal helpers
--============================================================================

-- Per-bot phase in [0, 1) plus a deterministic per-wrapper sub-phase.
-- Derived from GetPlayerID() at wrapper creation time so every bot in the
-- shared team Lua VM gets its own slot offset (never cached in a module global),
-- and multiple callbacks of the same bot spread across the interval instead of
-- colliding on the same server tick.
local tBotSeq = {}
local function GetBotId()
	local ok, value = pcall(function() return GetBot():GetPlayerID() end)
	if ok and type(value) == 'number' and value >= 0 then
		return value
	end
	return 0
end

local function GetPhaseOffset(step)
	if not Perf.StaggerPhase then
		return 0
	end
	local nId = GetBotId()
	local nSeq = (tBotSeq[nId] or 0) + 1
	tBotSeq[nId] = nSeq
	local fFrac = ((nId % 10) / 10 + ((nSeq - 1) * 0.6180339887) % 1) % 1
	return fFrac * step
end

--============================================================================
-- Profiler implementation
--============================================================================

-- One Lua state hosts every bot of one team (measured: 4-5 bots per VM sharing
-- one instance of this module). All counters below are therefore sums over that
-- team, NOT per bot values. RegisterBot lets the report print the divisor and
-- derive the server tick rate, which is the closest thing to SV available to
-- bot Lua.
Perf.nBots = 0
Perf.tBots = {}
function Perf.RegisterBot(nPlayerId)
	if nPlayerId == nil or Perf.tBots[nPlayerId] then return end
	Perf.tBots[nPlayerId] = true
	Perf.nBots = Perf.nBots + 1
end

-- Tick jitter histogram.
--
-- A 30 s average tick rate cannot show a stutter: one 100 ms hitch every two
-- seconds barely moves the average, but it is exactly what a player feels as
-- 'the server is stuttering'. The engine calls AbilityUsageThink once per bot
-- per server tick, so the gap between two consecutive calls of the same bot is
-- the server tick interval. A healthy local server gives ~33.3 ms every time.
--
-- Buckets are in milliseconds. Gaps above one second are dropped: they are
-- respawns and hero swaps, not hitches.
Perf.tJitter = { 0, 0, 0, 0, 0, 0 }
Perf.tJitterEdge = { 45, 70, 100, 150, 250, 1000 }
Perf.tJitterName = { '<=45', '45-70', '70-100', '100-150', '150-250', '250-1000' }

function Perf.Jitter(fDelta)
	if fDelta == nil or fDelta <= 0 or fDelta > 1.0 then return end
	local fMs = fDelta * 1000
	for i = 1, 6 do
		if fMs <= Perf.tJitterEdge[i] then
			Perf.tJitter[i] = Perf.tJitter[i] + 1
			return
		end
	end
end

local bHasClock = (type(os) == 'table' and type(os.clock) == 'function')
local tStat = {}
local fStatTotal = 0
local fWindowStart = nil
local fProcessCpuStart = 0
local tLabelCache = {}

-- Stable label per wrapped function: file name plus the line the raw function
-- is defined on. Computed once per callback at first use.
local function LabelOf(fn)
	local label = tLabelCache[fn]
	if label ~= nil then return label end
	label = 'callback'
	if type(debug) == 'table' and type(debug.getinfo) == 'function' then
		local ok, info = pcall(debug.getinfo, fn, 'S')
		if ok and type(info) == 'table' then
			local sSrc = info.short_src or '?'
			local sName = string.match(sSrc, '([%w_%-]+)%.lua$') or sSrc
			label = sName .. ':' .. tostring(info.linedefined or 0)
		end
	end
	tLabelCache[fn] = label
	return label
end

local function StatAdd(label, dt)
	local st = tStat[label]
	if st == nil then
		st = { n = 0, t = 0 }
		tStat[label] = st
	end
	st.n = st.n + 1
	if dt ~= nil then
		st.t = st.t + dt
		fStatTotal = fStatTotal + dt
	end
end

local function Report()
	if not Perf.Profile then return end
	local now = DotaTime()
	if fWindowStart == nil then
		fWindowStart = now
		fProcessCpuStart = bHasClock and os.clock() or 0
		return
	end
	local fWindow = now - fWindowStart
	if fWindow < Perf.ProfileReportEvery then return end

	local nBot = 0
	local okBot, hBot = pcall(GetBot)
	if okBot and hBot ~= nil then
		local okId, nId = pcall(function() return hBot:GetPlayerID() end)
		if okId and type(nId) == 'number' then nBot = nId end
	end

	local fProcCpu = 0
	if bHasClock then
		fProcCpu = os.clock() - fProcessCpuStart
	end

	local tKeys = {}
	for k in pairs(tStat) do tKeys[#tKeys + 1] = k end
	-- Sort by call count: os.clock is not available to bot Lua, so time is
	-- always zero and the call count is the only real signal.
	table.sort(tKeys, function(a, b) return tStat[a].n > tStat[b].n end)

	local nCalls = 0
	for i = 1, #tKeys do nCalls = nCalls + tStat[tKeys[i]].n end

	-- ability_calls is the number of engine invocations of AbilityUsageThink,
	-- which is exactly one per bot per server tick. Dividing it by the bots in
	-- this VM and by the window gives the server tick rate: 30/s means the
	-- server keeps its tick budget, anything lower means SV is over budget.
	local sTick = '?'
	local stCalls = tStat['ability_calls']
	if stCalls ~= nil and Perf.nBots > 0 and fWindow > 0 then
		sTick = string.format('%.1f/s', stCalls.n / (Perf.nBots * fWindow))
	end

	print(string.format('[Perf] bot%d t=%.0fs window=%.1fs lua=%.0fms calls=%d bots=%d tick=%s procCpu=%.1fs',
		nBot, now, fWindow, fStatTotal * 1000, nCalls, Perf.nBots, sTick, fProcCpu))

	for i = 1, #tKeys do
		if i > 12 then break end
		local st = tStat[tKeys[i]]
		print(string.format('[Perf]   %-32s %7.1fms n=%-6d %.0fus/call',
			tKeys[i], st.t * 1000, st.n, (st.n > 0) and (st.t * 1000000 / st.n) or 0))
	end

	-- One line for the tick jitter histogram.
	local sJit = ''
	local nJit = 0
	for i = 1, 6 do nJit = nJit + Perf.tJitter[i] end
	for i = 1, 6 do
		if Perf.tJitter[i] > 0 then
			sJit = sJit .. string.format('%s:%d(%.1f%%) ', Perf.tJitterName[i], Perf.tJitter[i], 100 * Perf.tJitter[i] / nJit)
		end
	end
	if nJit > 0 then
		print('[Perf] jitter ms ' .. sJit)
	end
	for i = 1, 6 do Perf.tJitter[i] = 0 end

	for i = 1, #tKeys do
		tStat[tKeys[i]].n = 0
		tStat[tKeys[i]].t = 0
	end
	fStatTotal = 0
	fWindowStart = now
	fProcessCpuStart = bHasClock and os.clock() or 0
end

-- Computes fn() under the profiler, or plainly when profiling is off.
local function Compute(label, fn)
	if not Perf.Profile then
		return fn()
	end
	local t0 = bHasClock and os.clock() or nil
	local value = fn()
	StatAdd(label, (t0 ~= nil) and (os.clock() - t0) or nil)
	Report()
	return value
end

-- Public sampling helper for callbacks that are not wrapped by this module.
-- fn is called with no arguments; the first return value is forwarded.
function Perf.Run(label, fn)
	return Compute(label, fn)
end

-- Counts a callback invocation without measuring it. Used to compare how often
-- the engine calls a callback against how often the throttle lets it through.
function Perf.Count(label)
	if not Perf.Profile then return end
	StatAdd(label, nil)
end

--============================================================================
-- Wrappers
--============================================================================

--[[
    Wraps a desire function into a time-throttled one.

    local function GetDesireRaw() ... end
    GetDesire = Perf.Desire(GetDesireRaw)
]]
function Perf.Desire(fn, interval, sLabel)
	local step = (interval or Perf.DesireInterval) * Perf.IntervalScale
	local phase = GetPhaseOffset(step)
	local nextTime = nil
	local lastValue = nil
	local label = sLabel

	return function()
		local now = DotaTime()
		if nextTime ~= nil and now < nextTime then
			return lastValue
		end
		if Perf.Profile then
			if label == nil then label = LabelOf(fn) end
			lastValue = Compute(label, fn)
		else
			lastValue = fn()
		end
		-- First evaluation shortens the interval by the bot phase, which shifts
		-- this bot's whole schedule away from the other bots.
		nextTime = now + step - phase
		phase = 0
		return lastValue
	end
end

--[[
    Wraps a Think function into a time-throttled one.
]]
function Perf.Think(fn, interval, sLabel)
	local step = (interval or Perf.ThinkInterval) * Perf.IntervalScale
	local phase = GetPhaseOffset(step)
	local nextTime = nil
	local label = sLabel

	return function()
		local now = DotaTime()
		if nextTime ~= nil and now < nextTime then
			return
		end
		if Perf.Profile then
			if label == nil then label = LabelOf(fn) end
			Compute(label, fn)
		else
			fn()
		end
		nextTime = now + step - phase
		phase = 0
	end
end

--[[
    Returns a gate function that yields true at most once per interval.
    Useful as an early exit at the top of an engine-called Think function.

    local ready = Perf.Gate(Perf.PurchaseInterval)
    function ItemPurchaseThink()
        if not ready() then return end
        ...
    end
]]
function Perf.Gate(interval)
	local step = interval * Perf.IntervalScale
	local phase = GetPhaseOffset(step)
	local nextTime = nil

	return function()
		local now = DotaTime()
		if nextTime ~= nil and now < nextTime then
			return false
		end
		nextTime = now + step - phase
		phase = 0
		return true
	end
end

return Perf
