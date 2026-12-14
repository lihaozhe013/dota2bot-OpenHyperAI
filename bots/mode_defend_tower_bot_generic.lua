local Defend = require( GetScriptDirectory()..'/FunLib/aba_defend')

local bot = GetBot()
local botName = bot:GetUnitName()

if bot:IsInvulnerable() or not bot:IsHero() or not string.find(botName, "hero") or bot:IsIllusion() then
	return
end

local Perf = require( GetScriptDirectory()..'/FunLib/perf' )

local function GetDesireRaw() return Defend.GetDefendDesire(bot, LANE_BOT) end
local function ThinkRaw() Defend.DefendThink(bot, LANE_BOT) end

GetDesire = Perf.Desire(GetDesireRaw, Perf.SlowDesireInterval, 'des_defend_tower_bot')
Think = Perf.Think(ThinkRaw, Perf.ThinkInterval, 'thk_defend_tower_bot')
