local Push = require( GetScriptDirectory()..'/FunLib/aba_push')
local bot = GetBot()
local botName = bot:GetUnitName()
if bot == nil or bot:IsInvulnerable() or not bot:IsHero() or not bot:IsAlive() or not string.find(botName, "hero") or bot:IsIllusion() then return end
if bot.PushLaneDesire == nil then bot.PushLaneDesire = {0, 0, 0} end

local Perf = require( GetScriptDirectory()..'/FunLib/perf' )

local function GetDesireRaw()
    bot.PushLaneDesire[LANE_BOT] = Push.GetPushDesire(bot, LANE_BOT)
    return bot.PushLaneDesire[LANE_BOT]
end
local function ThinkRaw() Push.PushThink(bot, LANE_BOT) end

GetDesire = Perf.Desire(GetDesireRaw, Perf.SlowDesireInterval, 'des_push_tower_bot')
Think = Perf.Think(ThinkRaw, Perf.ThinkInterval, 'thk_push_tower_bot')
