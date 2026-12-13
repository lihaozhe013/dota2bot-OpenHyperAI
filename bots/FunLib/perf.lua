--[[
    Extreme Lite performance helpers.

    Why this exists:
    Dota 2 calls GetDesire() of *every* mode script once per frame for every bot
    (roughly 20 modes x 10 bots), and Think() of the winning mode once per frame.
    Several of those functions issue dozens of native C++ queries per call
    (mode_farm_generic.lua alone has ~100 inside GetDesire) and allocate many
    temporary tables, which is the main source of main-thread spikes and GC
    churn in a local hosted lobby.

    These helpers memoize a result for a short interval. Bots react a bit later
    and look slightly dumber, but the number of native calls and temporary
    tables drops by an order of magnitude.

    All intervals are in seconds of game time. Keep the file Lua 5.1 compatible
    (no goto, no bitwise operators, no 5.2+ stdlib calls).
]]

local Perf = {}

-- Recompute interval of a normal mode desire.
Perf.DesireInterval = 0.30

-- Recompute interval of modes whose desire is expensive to evaluate but does
-- not need fast reactions (push, defend, shop, roshan, ward).
Perf.SlowDesireInterval = 0.50

-- Minimum time between two Think() executions of the active mode.
Perf.ThinkInterval = 0.15

-- Minimum time between two recalculations of ability / item usage.
-- Hero SkillsComplement runs dozens of native queries per invocation, so this is
-- the main per-hero cost left after the mode throttling above.
Perf.AbilityUsageInterval = 0.40

-- Minimum time between two item purchase state machine steps.
Perf.PurchaseInterval = 0.50

-- Minimum time between two minion AI executions.
Perf.MinionThinkInterval = 1.50

--[[
    Extreme Lite hard cuts. Set any of these to false to restore the feature.

    DisableWardMode: supports never place wards. Ward spot selection is by far
    the most expensive remaining decision (hundreds of spot candidates, each
    with passability / vision / enemy ward queries) and it also keeps the ward
    spot database out of memory when the mode never runs.
]]
Perf.DisableWardMode = true

--[[
    Wraps a desire function into a time-throttled one.

    local function GetDesireRaw() ... end
    GetDesire = Perf.Desire(GetDesireRaw)
]]
function Perf.Desire(fn, interval)
	local step = interval or Perf.DesireInterval
	local lastTime = -1000
	local lastValue = nil
	return function()
		local now = DotaTime()
		if now - lastTime < step then
			return lastValue
		end
		lastTime = now
		local value = fn()
		lastValue = value
		return value
	end
end

--[[
    Wraps a Think function into a time-throttled one.
]]
function Perf.Think(fn, interval)
	local step = interval or Perf.ThinkInterval
	local lastTime = -1000
	return function()
		local now = DotaTime()
		if now - lastTime < step then
			return
		end
		lastTime = now
		fn()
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
	local lastTime = -1000
	return function()
		local now = DotaTime()
		if now - lastTime < step then
			return false
		end
		lastTime = now
		return true
	end
end

return Perf
