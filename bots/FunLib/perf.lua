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
Perf.DesireInterval = 0.50

-- Recompute interval of modes whose desire is expensive and not urgent:
-- push, defend, shop, roshan, outpost, rune.
Perf.SlowDesireInterval = 0.90

-- Minimum time between two Think() executions of the active mode.
Perf.ThinkInterval = 0.20

-- Minimum time between two recalculations of ability / item usage.
-- Hero SkillsComplement runs dozens of native queries per invocation.
Perf.AbilityUsageInterval = 0.60

-- Minimum time between two item purchase state machine steps.
Perf.PurchaseInterval = 1.00

-- Courier management and ability level up are not time critical at all.
Perf.CourierInterval = 2.00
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

-- Bots no longer walk to the side shop / secret shop to buy components.
-- They keep using the courier and their normal purchase list.
Perf.DisableShopModes = true

-- Bots no longer walk to outposts. Outpost capture only grants XP.
Perf.DisableOutpostMode = true

-- Spread callback schedules across the interval instead of aligning them.
Perf.StaggerPhase = true

--============================================================================
-- Internal helpers
--============================================================================

-- Per bot phase in [0, 1). Derived from the player id so it is stable and
-- evenly distributed over the ten lobby slots without depending on math.random
-- being seeded differently per Lua state.
local nPhase = nil
local function GetPhase()
	if nPhase == nil then
		local nId = 0
		local ok, value = pcall(function() return GetBot():GetPlayerID() end)
		if ok and type(value) == 'number' and value >= 0 then
			nId = value
		end
		nPhase = (nId % 10) / 10
	end
	return nPhase
end

local function GetPhaseOffset(step)
	if not Perf.StaggerPhase then
		return 0
	end
	return GetPhase() * step
end

--[[
    Wraps a desire function into a time-throttled one.

    local function GetDesireRaw() ... end
    GetDesire = Perf.Desire(GetDesireRaw)
]]
function Perf.Desire(fn, interval)
	local step = interval or Perf.DesireInterval
	local phase = GetPhaseOffset(step)
	local nextTime = nil
	local lastValue = nil

	return function()
		local now = DotaTime()
		if nextTime ~= nil and now < nextTime then
			return lastValue
		end
		lastValue = fn()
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
function Perf.Think(fn, interval)
	local step = interval or Perf.ThinkInterval
	local phase = GetPhaseOffset(step)
	local nextTime = nil

	return function()
		local now = DotaTime()
		if nextTime ~= nil and now < nextTime then
			return
		end
		fn()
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
	local step = interval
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
