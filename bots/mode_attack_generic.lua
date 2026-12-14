local bot = GetBot()
local botName = bot:GetUnitName()
if bot == nil or bot:IsInvulnerable() or not bot:IsHero() or not bot:IsAlive() or not string.find(botName, "hero") or bot:IsIllusion() then return end

local Utils = require( GetScriptDirectory()..'/FunLib/utils')
local Perf = require( GetScriptDirectory()..'/FunLib/perf' )

local local_mode_attack_generic
if bot:IsInvulnerable() or not bot:IsHero() or not string.find(botName, "hero") or bot:IsIllusion() then
	return
end

if Utils.BuggyHeroesDueToValveTooLazy[botName] then
	local_mode_attack_generic = dofile( GetScriptDirectory().."/FunLib/override_generic/mode_attack_generic" )
end

if local_mode_attack_generic ~= nil then
	local function GetDesireRaw() return local_mode_attack_generic.GetDesire() end
	local function ThinkRaw() return local_mode_attack_generic.Think() end
	GetDesire = Perf.Desire(GetDesireRaw, Perf.DesireInterval, 'des_attack')
	Think = Perf.Think(ThinkRaw, Perf.ThinkInterval, 'thk_attack')
	function OnStart() return local_mode_attack_generic.OnStart() end
	function OnEnd() return local_mode_attack_generic.OnEnd() end
end