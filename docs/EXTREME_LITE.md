# Extreme Lite Mode

A CPU-focused fork of the bot scripts for players who host a **local lobby**
(server + client on the same machine) and care about framerate more than bot
intelligence.

Bots are slower to react, farm worse, skip wards and talk less. In exchange the
Lua main thread does an order of magnitude less work per server tick, which is
what used to turn 30-50 minute games into a slideshow.

Everything here is plain Lua 5.1 and was verified with `luac5.1 -p`.

---

## 1. What consumes CPU in a local lobby

Dota 2 calls into the bot scripts from the server tick (~30 Hz). Per bot, per
tick:

| Callback | Original behaviour |
|---|---|
| `GetDesire()` of **every** mode file | Re-evaluated every tick, all ~20 modes. `mode_farm_generic.lua` alone issues about 100 native queries per evaluation. |
| `Think()` of the winning mode | Every tick. Farm/roam/rune thinking issues dozens to hundreds of native queries. |
| `ItemPurchaseThink()` | Every tick, no throttling at all, walks the buy list and inventory. |
| `AbilityUsageThink()` / `ItemUsageThink()` | Every `frameProcessTime * (1 + ThinkLess)` (0.2 s by default). |
| `MinionThink()` | Every 0.3 s per summoned unit. |

On top of that, `FunLib/aba_global_overrides.lua` wraps the most frequently
called engine methods (`HasModifier`, `GetLocation`, `IsMagicImmune`, ...) with
extra native calls.

Every one of those calls is a Lua to C++ crossing plus, very often, a temporary
table allocation. Hundreds of tables per tick per bot is what drives the garbage
collector spikes.

---

## 2. What this fork changes

### Mode throttling (`bots/FunLib/perf.lua`)

`perf.lua` memoizes engine called callbacks for a short interval:

| Knob | Default | Meaning |
|---|---|---|
| `Perf.DesireInterval` | `0.50` | Recompute interval of a normal mode desire |
| `Perf.SlowDesireInterval` | `0.90` | Push / defend / shop / roshan / rune desires |
| `Perf.ThinkInterval` | `0.25` | Active mode `Think()` (laning uses `0.10`) |
| `Perf.AbilityUsageInterval` | `0.60` | Ability + item usage recalculation floor |
| `Perf.PurchaseInterval` | `1.00` | Item purchase state machine |
| `Perf.CourierInterval` | `2.00` | Courier management |
| `Perf.LevelUpInterval` | `2.00` | Ability level up |
| `Perf.DisableMinionThink` | `true` | Summons/illusions use the engine default AI |
| `Perf.DisableWardMode` | `true` | Supports never place wards, ward spot database is never loaded |
| `Perf.DisableOutpostMode` | `true` | Outpost capture is skipped |
| `Perf.StaggerPhase` | `true` | Spread each bot's schedule over the interval |
| `Perf.IntervalScale` | `1` | Multiplies every interval (3-5 = diagnostic preset) |
| `Perf.Profile` | `true` | Print a `[Perf]` cost report every 30 s |

Raising an interval makes bots dumber and slower but cheaper. Lowering it moves
back toward vanilla behaviour.

### Other changes

- All `mode_*_generic.lua` files: `GetDesire` and `Think` are throttled through
  `perf.lua`. Game logic, side effects and decision code are untouched.
- `item_purchase_generic.lua`: purchase state machine runs at 2 Hz.
- `ability_item_usage_generic.lua`: ability/item scans can never run more often
  than `Perf.AbilityUsageInterval`, regardless of `Customize.ThinkLess`.
- `FunLib/jmz_func.lua`:
  - `GetNearbyHeroes` no longer evaluates a bot-wide modifier once per hero.
  - `IsMeepoClone` checks the unit name before the full validation chain.
  - `CheckLoneDruid` is cached for 2 s and only inspects Lone Druid units
    instead of running an illusion scan over every unit on the map.
- `FunLib/aba_global_overrides.lua`:
  - `HasModifier` is no longer wrapped (it was adding a `CanBeSeen()` call to
    the hottest method of the whole code base).
  - `GetUnitName` memoizes the Lone Druid bear name fixup.
  - `IsMagicImmune` probes four immunity sources instead of eleven.
- `Customize/general.lua`: trash talk, GPT chat and FretBots sounds are off.

### Fixed along the way

`mode_roam_generic.lua` and `FretBots/RoleDetermination.lua` used Lua 5.2
`goto` statements, which are a syntax error in the Lua 5.1 sandbox Dota 2 uses.
Both files failed to compile, so roam mode never actually loaded. Rewritten
with plain control flow.

---

## 3. Deploy

```powershell
powershell -ExecutionPolicy Bypass -File tools/deploy-local.ps1
# or with a custom install path:
powershell -ExecutionPolicy Bypass -File tools/deploy-local.ps1 -DotaPath "D:\Steam\steamapps\common\dota 2 beta"
```

The script copies `bots/` and the engine glue files into

```
<Dota 2>/game/dota/scripts/vscripts/bots
<Dota 2>/game/dota/scripts/vscripts/game/{botsinit,gameinit,dkjson}.lua
```

and renames any previous `bots` folder instead of deleting it.

## 4. Load the scripts in game

1. Start Dota 2 and pick **Play**.
2. **Create a Custom Lobby**.
3. In the lobby settings, set **Server Location** to **Local Host**.
4. Add bots to both teams.
5. Start the game.

The scripts are loaded when bot names end with **`.OHA`** (for example
`Bot 1.OHA`). If you see plain `Bot 1`, the scripts were not picked up.

To see Lua errors, start Dota 2 with `-console` in launch options and open the
console. With Extreme Lite there should be no runtime error output at all.

## 5. Tuning after a test game

All knobs live in `bots/FunLib/perf.lua`. Edit, then re-run the deploy script
(or copy the single file) and start a new lobby - scripts are only read when a
game starts.

Order of impact if you still drop frames:

1. Raise `Perf.DesireInterval` / `Perf.SlowDesireInterval` to 0.8 / 1.2.
2. Raise `Perf.ThinkInterval` to 0.35.
3. Raise `Perf.AbilityUsageInterval` to 0.9.
4. Raise `Perf.PurchaseInterval` to 2.0.
5. Reduce the lobby size (e.g. 4v4): engine-side bot simulation is a large part
   of the local host cost and cannot be reduced from Lua.

The complete list of behavioural changes is in
[SIMPLIFICATIONS.md](SIMPLIFICATIONS.md). To find out whether the scripts are the
bottleneck at all, follow [PERF_MEASURE.md](PERF_MEASURE.md).

If bots feel too passive, move the intervals back down in small steps.

---

## Do not launch with `-condebug`

`-console` is fine and is what lets you open the console. **`-condebug` is not**:
it mirrors every console line to disk synchronously, and a bot game generates
thousands of them (one measured match produced 4746 lines in 23 minutes). In a
local hosted lobby the server tick and the client render thread share one
process, so those writes show up as periodic hitches that feel like the server
lurching.

Only add `-condebug` when you deliberately want a measurement game, and remove it
afterwards. Re-enable `Perf.Profile` in `bots/FunLib/perf.lua` for those matches
too, and set it back to `false` for normal play.
