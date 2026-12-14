# Extreme Lite: what is simplified compared to upstream

This document is the maintenance reference for the Extreme Lite fork. It lists
**every** behavioural or performance change that was made relative to the
original `dota2bot-OpenHyperAI` scripts, where it lives, why it was made and how
to revert it.

If you change something here, update this file in the same commit.

---

## 1. Design rules

1. Framerate in a **local hosted lobby** (server and client on one machine) is
   the highest priority.
2. Bots are allowed to be dumber, slower and coarser. Losing tactical quality is
   accepted as long as the game still plays.
3. No Lua runtime errors. Everything cut must leave valid stubs, and all files
   must compile under **Lua 5.1** (the Dota 2 sandbox).
4. All performance knobs live in one file: `bots/FunLib/perf.lua`.

---

## 2. Why the scripts were expensive

Dota 2 calls into bot Lua from the server tick (~30 Hz) for every bot:

| Callback | Upstream behaviour |
|---|---|
| `GetDesire()` of every mode file | Re-evaluated every tick for all ~20 modes. `mode_farm_generic.lua` alone issues about 100 native queries per evaluation. |
| `Think()` of the active mode | Every tick. |
| `AbilityUsageThink()` / `ItemUsageThink()` | Every `frameProcessTime * (1 + ThinkLess)` (0.2 s default). |
| `ItemPurchaseThink()` | Every tick, no throttling. |
| `MinionThink()` per controlled unit | Every 0.3 s per unit. |
| `aba_global_overrides.lua` wrappers | `HasModifier`, `GetLocation`, `IsMagicImmune`, ... each added extra native calls on top of the engine call. |

Every one of those is a Lua → C++ crossing, and most of them allocate a
temporary table. With ten bots the totals reach tens of thousands of native
calls and thousands of table allocations per second.

---

## 3. Scheduling (`bots/FunLib/perf.lua`)

`perf.lua` provides three wrappers — `Perf.Desire`, `Perf.Think`, `Perf.Gate` —
that memoize an engine-called callback for an interval, plus a per-bot phase
offset.

### 3.1 Phase staggering

Each bot offsets its schedule by `playerID / 10` of the interval plus a
deterministic golden-ratio sub-phase per registered callback wrapper (`tBotSeq`).
Because all bots on a team share one Lua VM, computing the offset per bot ID
instead of caching one module-level phase prevents teammates from firing on the
same tick, and the per-wrapper sub-phase spreads a single bot's ~20 mode
desires, ability usage and item usage across the interval. Set
`Perf.StaggerPhase = false` to disable.

### 3.2 Intervals

| Knob | Value | Upstream | Applies to |
|---|---|---|---|
| `Perf.DesireInterval` | 1.00 s | every tick | farm, roam, team roam, assemble, attack |
| `Perf.SlowDesireInterval` | 2.50 s | every tick | push, defend, side/secret shop, roshan, rune, ward, outpost |
| `Perf.ThinkInterval` | 0.30 s | every tick | mode `Think()` bodies |
| laning `Think` | 0.10 s | every tick | last-hit / deny timing |
| retreat desire | 0.30 s | every tick | kept fastest, survival matters |
| `Perf.AbilityUsageInterval` | 0.60 s | 0.20 s | `AbilityUsageThink`, `ItemUsageThink` (closure gate, ignores `ThinkLess`) |
| `Perf.PurchaseInterval` | 2.00 s | every tick | `ItemPurchaseThink` |
| `Perf.CourierInterval` | 3.00 s | 0.50 s | `CourierUsageThink` |
| `Perf.LevelUpInterval` | 2.00 s | 1.00 s | `AbilityLevelUpThink` |
| `Perf.MinionThinkInterval` | 2.50 s | 0.30 s | only used if minion AI is enabled |
| `Perf.IntervalScale` | 1 | - | multiplies every interval above; 3-5 is the diagnostic preset used in [PERF_MEASURE.md](PERF_MEASURE.md) |

### 3.3 Hard-cut switches

| Knob | Default | Effect when enabled |
|---|---|---|
| `Perf.DisableMinionThink` | `true` | Summons and illusions use the engine default minion AI. `bot_generic.lua` returns early before loading `BotLib` or `aba_minion.lua`. |
| `Perf.DisableWardMode` | `true` | Ward mode never activates; `FunLib/aba_ward_utility.lua` is never loaded. Supports stop placing wards. |
| `Perf.DisableOutpostMode` | `true` | Outpost capture is skipped (it only grants XP). |

---

## 4. Mode scripts (`bots/mode_*_generic.lua`)

Every mode now follows the same shape:

```lua
local function GetDesireRaw() ... original body ... end
GetDesire = Perf.Desire(GetDesireRaw, Perf.DesireInterval)

local function ThinkRaw() ... original body ... end
Think = Perf.Think(ThinkRaw, Perf.ThinkInterval)
```

Nothing inside the bodies was changed, so the decision logic is identical to
upstream; only the call rate changed. `GetDesireHelper`, `Think` side effects and
globals shared with `Think` are untouched.

Disabled modes (stub `GetDesire` returning `BOT_MODE_DESIRE_NONE`, empty
`Think`/`OnStart`/`OnEnd`, heavy module not loaded):

- `mode_ward_generic.lua` — `Perf.DisableWardMode`
- `mode_outpost_generic.lua` — `Perf.DisableOutpostMode`

Shop modes (`mode_side_shop_generic.lua`, `mode_secret_shop_generic.lua`) are
**not** disabled on purpose: bots need them to reach shops for components that
the base shop does not sell. They are only throttled.

---

## 5. Item and ability callbacks

| File | Change |
|---|---|
| `item_purchase_generic.lua` | `ItemPurchaseThink` runs at 0.5 Hz (`Perf.PurchaseInterval = 2.00` s) through `Perf.Gate(Perf.PurchaseInterval)` instead of every tick. |
| `ability_item_usage_generic.lua` | `AbilityUsageThink` / `ItemUsageThink` are limited by closure gates (`Perf.Gate`) instead of the per-bot `lastAbilityFrameProcessTime` fields, and `Perf.Gate` runs before `RefreshBotHandle()` / `IsInvulnerable()` / `IsIllusion()` when `Perf.Profile` is false so gated ticks cost no extra native calls. `CourierUsageThink` 0.5 s → 3 s. `AbilityLevelUpThink` 1 s → 2 s. |

---

## 6. Hero pool (`bots/Customize/general.lua`, `bots/hero_selection.lua`)

`Customize.NoMultiUnitHeroes = true` removes the heroes in
`Customize.MultiUnitHeroes` (Meepo, Arc Warden, Lone Druid, Chen, Enchantress,
Visage, Lycan, Beastmaster, Broodmother, Nature's Prophet, Venomancer, Warlock,
Undying, Wraith King, Invoker, Naga Siren, Phantom Lancer, Terrorblade, Shadow
Demon, Dark Seer, Vengeful Spirit, Morphling, Techies) from the pick pool.

Why: each extra controlled unit is a per-unit AI callback, and hero-type units
(clones, illusions) also show up in every `GetNearbyHeroes` and
`UNIT_LIST_*_HEROES` result, which makes targeting, threat evaluation and
ability checks more expensive **for all ten bots**.

Details:

- The heroes are removed from the `HeroPositionMap` copy used for pool building,
  so role pools and matchup scoring never consider them.
- `X.CanPickHero()` also rejects them.
- Heroes explicitly listed in `Customize.Radiant_Heros` / `Dire_Heros` are kept
  (an explicit setup is never silently replaced by Random).
- Empty role pools fall back to the full hero list, and the small-pool re-merge
  pass is depth limited, so `RandomInt(1, 0)` can never raise an error.

Revert: `Customize.NoMultiUnitHeroes = false`.

---

## 7. Engine method wrappers (`bots/FunLib/aba_global_overrides.lua`)

| Method | Change |
|---|---|
| `HasModifier` | Wrapper removed entirely. It added a `CanBeSeen()` call to the most frequently called method of the whole code base. |
| `GetUnitName` | Lone Druid bear name fixup is memoized in a table keyed by the raw name instead of running `string.find` on every call. |
| `GetUnitToUnitDistance` | Null-handle guard checks `unit1:IsNull()` / `unit2:IsNull()` directly instead of calling `unit2:GetLocation()` and allocating a temporary `Vector` on every distance query. |
| `GetHealth` / `GetMaxHealth` / `GetMana` / `GetMaxMana` | Special-case `GetUnitName()` checks for Medusa (Mana Shield EHP) and Huskar (zero mana) are skipped after game start when neither hero (nor Morphling) is in the match (in non-ARDM modes). |
| `IsMagicImmune` | Probes 4 immunity sources instead of 11 modifier names (still includes the original engine check and BKB). |
| `GetNearbyHeroes` | `CanBeSeen()` guard removed: it cost one native call per query and returned `nil` while the bot was invisible, which made callers that index the result raise a runtime error. The engine already filters by vision. |

Not changed on purpose: `GetLocation`, `IsInvulnerable`, `GetHealth` (unseen
fallback), `IsIllusion`, `GetAttackTarget`, `GetAttackRange` guards. They protect
against engine quirks (nil locations, invisible-unit health) and are worth their
cost.

---

## 8. Core helpers (`bots/FunLib/jmz_func.lua`, `utils.lua`, `aba_special_units.lua`)

| Function | Change |
|---|---|
| `J.GetNearbyHeroes` | The Tempest Double modifier check is hoisted out of the per-hero loop (it was re-queried for every hero in range), hero validation is inlined to avoid double validation through `IsMeepoClone`, and results are appended by index instead of `table.insert`. |
| `J.IsMeepoClone` | Checks the unit name first, so the common non-Meepo case costs one native call instead of six. |
| `J.CheckLoneDruid` | Cached for 2 s, only Lone Druid units run the illusion scan (previously every unit on the map did), and `mode_farm` calls it after its cheap early exits. |
| `J.WeAreStronger` | Iterates the allied + enemy hero lists instead of every unit on the map, skips `GetHealthMultiplier()` for illusions (which used `fMul_Illusion` anyway), and avoids redundant validity/name re-checks in `GetUnitAttackDamage`. |
| `J.IsSuspiciousIllusion` / `CanCast*` / `HasForbiddenModifier` | `IsSuspiciousIllusion` no longer caches `false` while a unit is unseen (preventing fog-spawned illusions from staying flagged as real heroes); `CanCast*` checks `IsSuspiciousIllusion` before `IsMagicImmune`/`IsInvulnerable`; `HasForbiddenModifier` checks undead modifiers before scanning nearby heroes. |
| `J.GetEnemyList` / `J.GetAllyList` / `J.GetEnemiesNearLoc` | Filter out cached illusions before distance/clone checks, memoize `IsIllusion()` on allied handles, and append by index. |
| `J.IsModeTurbo` / `Utils.IsModeTurbo` | Memoizes Turbo detection (`GetGameMode() == 23` or courier speed `1100`) instead of scanning `UNIT_LIST_ALLIES` on every call. |
| `J.GetEnemiesAroundAncient` | Caches ancient enemy count for 0.5 s per radius; `J.GetEnemiesAroundLoc` reuses `unit:GetUnitName()`. |
| `Utils.GetCachedVars` / `CountEnemyHeroesOnHighGround` | Fixes `not cachedVars[key]` treating cached `false` as a cache miss (`== nil`); `CountEnemyHeroesOnHighGround` fetches `UNIT_LIST_ENEMY_HEROES` once per call instead of up to 9 times. |
| Hero-gated map scans | Lich Chain Frost checks (`mode_roam_generic`, `HasEnemyIceSpireNearby`, `AnyAllyAffectedByChainFrost`) and Warlock golem debuff scan (`mode_retreat_generic`) are skipped when the relevant heroes (or Rubick/Morphling) are absent in non-ARDM matches. |
| `aba_special_units` / `aba_defend` / `aba_push` / `global_cache` / `override_generic/mode_attack_generic` | `aba_special_units` memoizes unit-name classification and lazy-loads hero context; `aba_defend`/`aba_push`/`global_cache` share `J.GetValidEnemyHeroes()` / `J.GetEnemyCreeps()` and prevent illusions from falling through into creep/modifier branches; `mode_attack_generic` pre-filters illusions once outside its nested hero loops. |

---

## 9. Extras that are switched off (`bots/Customize/general.lua`)

| Setting | Value | Effect |
|---|---|---|
| `Allow_Trash_Talk` | `false` | No kill taunts, no chat replies. |
| `Allow_AI_GPT_Response` | `false` | No GPT chat. |
| `Customize.Fretbots.Play_Sounds` | `false` | No FretBots sound playback. |
| `Customize.Fretbots.Player_Death_Sound` | `false` | No death taunt sound. |

---

## 10. Bugs fixed along the way

These were pre-existing defects that produced runtime errors or dead code:

1. `mode_roam_generic.lua` and `FretBots/RoleDetermination.lua` used Lua 5.2
   `goto`, which is a **syntax error** in the Lua 5.1 sandbox. Both files failed
   to compile, so roam mode never loaded at all.
2. `GetNearbyHeroes` could return `nil` while the bot was invisible (see §7),
   which made `list[1]` / `#list` raise errors.
3. `mode_retreat_generic.buildContext` had a dead tower-threat branch: towers are
   buildings and `J.IsValid()` rejects buildings, so it never ran.

---

## 11. What was deliberately not changed

- Hero ability logic (`BotLib/hero_*.lua`), skill builds, item builds, talents.
- Item purchase order and shop routing.
- Push / defend / retreat decision logic.
- `aba_site` farm camp logic, `aba_item`, `aba_skill`, `aba_role`.
- Chat/localization data files (still loaded, only unused because chat is off).

---

## 12. How to tune further

Everything is in `bots/FunLib/perf.lua`. Order of impact when frames are still
low:

1. `Perf.IntervalScale` 1 → 3 (scales every interval at once, see [PERF_MEASURE.md](PERF_MEASURE.md))
2. `Perf.DesireInterval` 1.00 → 2.00, `Perf.SlowDesireInterval` 2.50 → 5.00
3. `Perf.ThinkInterval` 0.50 → 1.00
4. `Perf.AbilityUsageInterval` 1.20 → 2.00 (bots cast noticeably late)
5. `Perf.PurchaseInterval` 2.00 → 4.00
5. Reduce lobby size (e.g. 4v4). Engine-side bot simulation is a large part of
   local host cost and cannot be reduced from Lua.

If bots feel too passive, move the same knobs back down in small steps.

### Verifying a change

- Syntax: every file must pass `luac5.1 -p` (Lua 5.1, not 5.2+).
- In game: start a Custom Lobby with **Local Host**, confirm bot names end with
  `.OHA`, and check the console (launch option `-console`) for Lua errors.

### Diagnostics

`bots/FunLib/perf.lua` contains an opt-in profiler (`Perf.Profile`) that prints a
`[Perf]` block per bot every 30 s with per-callback CPU time and exact call
counts. [PERF_MEASURE.md](PERF_MEASURE.md) documents how to use it together with
`net_graph` and a stock-bot control test to decide whether the remaining frame
time is caused by these scripts at all.
