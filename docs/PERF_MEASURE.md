# Measuring where the frame time actually goes

The point of this document is to answer one question with data instead of
guesses: **is the remaining lag caused by the bot Lua scripts, or by something
else?**

Everything below is done from the player side. It takes about 10 minutes of
playing and no code changes beyond the switches listed.

---

## 0. Prerequisites

Start Dota 2 with the console enabled:

```
Steam -> Dota 2 -> Properties -> Launch Options -> add:  -console
```

In game, open the console (default key: `\``) and run:

```
net_graph 1
```

`net_graph` shows, among other things:

| Field | Meaning |
|---|---|
| `FPS` | client frames per second |
| `SV` | server frame time in **milliseconds** (cost of one server tick) |
| `var` | frame time variance |

In a local hosted lobby `SV` is the number we care about: it is the time the
server side (game simulation + all ten bots, engine AI **and** Lua) needs for one
tick. A healthy value is 1-4 ms. If `SV` climbs to 10 ms and beyond, the server
side is what limits the frame rate.

---

## 1. Baseline (our scripts, normal settings)

Play a normal game, note at ~5, ~20 and ~40 minutes:

- `FPS`
- `SV`
- the `[Perf]` lines from the console (see section 4)
- Task Manager: CPU usage of `dota2.exe`, GPU usage

## 2. Control test: stock Valve bots

This is the decisive experiment. It separates "our scripts" from "engine + ten
bots on a local host".

1. Quit Dota 2.
2. Rename the folder
   `<Dota 2>/game/dota/scripts/vscripts/bots` to `bots_ours`.
3. Start the same lobby (Custom Lobby, Local Host, same bot count) and play to
   the same game times, watching `FPS` and `SV`.
4. Rename `bots_ours` back to `bots`.

Interpretation:

- **Still laggy, similar `SV`** -> the scripts are not the cause. The cost is the
  engine side of a local hosted bot game. Stop cutting Lua and look at section 6.
- **Smooth, much lower `SV`** -> the scripts are a major part of it. Continue
  with section 3 and 4.

## 3. Lua-off test

With our scripts installed, set in `bots/FunLib/perf.lua`:

```lua
Perf.IntervalScale = 5
```

and redeploy. Every throttled callback then runs 5x less often (desires every
2.5-4.5 s, mode thinking every 1.25 s, ability usage every 3 s). Bots become very
dumb, but this isolates the Lua cost:

- **FPS barely changes vs. section 1** -> Lua is no longer the bottleneck, and
  further script cuts will not help.
- **FPS improves a lot** -> Lua is still worth cutting; send the `[Perf]` lines
  and we cut the top entries.

Set it back to `1` afterwards.

---

## 4. Reading the `[Perf]` output

`Perf.Profile` is enabled by default in this build. Every 30 seconds of game
time a block like this is printed to the console:

```
[Perf] bot5 t=602s window=30.0s lua=0ms calls=9587 bots=5 tick=30.0/s procCpu=0.0s
[Perf]   ability_calls                   0.0ms n=4509   0us/call
[Perf]   item_calls                      0.0ms n=4509   0us/call
[Perf]   ticks                           0.0ms n=4509   0us/call
[Perf]   des_retreat                     0.0ms n=139    0us/call
[Perf]   des_farm                        0.0ms n=131    0us/call
[Perf]   thk_farm                        0.0ms n=63     0us/call
```

| Field | Meaning |
|---|---|
| `botN` | player id used to label the block (see the caveat below, it is only a label) |
| `t=` | game time in seconds |
| `window=` | length of the measurement window |
| `bots=` | how many bots registered in this Lua state |
| `tick=` | **derived server tick rate**: `ability_calls / (bots * window)`. 30/s means the server keeps its tick budget; lower means the server is over budget. This is the closest thing to SV available to bot Lua. |
| `lua=` | time accumulated inside the throttled callbacks, always 0 here (`os.clock` does not exist in the bot sandbox) |
| `calls=` | number of profiled callback executions in the window (exact) |
| `procCpu=` | always 0 for the same reason |
| per row | label, (always zero) time, call count, (always zero) average |

### Critical: the counters cover a whole team, not one bot

All bot scripts of one team run in one Lua state. `perf.lua` is `require`d once
per state, so its counters are **sums over every bot of that team** (4-5 bots),
while the `[Perf]` block is labelled with whichever bot happened to be current
when the report fired. Two blocks with different `botN` at the same `t=` are the
two team states.

Do not compare a counter against a per-bot expectation without dividing by
`bots=`. This misreading produced a whole round of wrong conclusions: `n=192`
looked like 6.4 recomputations per second against a 0.6 s interval, but it was
192 per team, i.e. 1.28 per bot per second, which is exactly the configured
0.60 s interval.

Sanity checks that make the reading unambiguous:

- `ability_calls` equals one engine invocation per bot per server tick, so
  `ability_calls / (bots * window)` must come out at the server tick rate
  (30/s for a default local lobby). If it does, the throttle and the counters
  are trustworthy.
- `des_<mode>` runs ~`bots * window / interval` times; for `interval = 1.0` and
  5 bots that is 150 per window. Slightly less is normal (dead or respawning
  bots skip the callback).
- `thk_<mode>` is much lower than `bots * window / interval` because only the
  selected modes are thinking at any moment.
- The console log drops lines when the engine writes faster than it flushes, so
  missing blocks are normal; each block is still internally consistent.

### The jitter line is the one that detects stutter

An average tick rate cannot show a stutter: one 100 ms hitch every two seconds
barely moves a 30 s average, yet it is exactly what a player feels. The engine
calls `AbilityUsageThink` once per bot per server tick, so the gap between two
consecutive calls of the same bot is that bot's tick interval. Every block also
prints its histogram:

```
[Perf] jitter ms <=45:2901(99.6%) 45-70:8(0.3%) 70-100:2(0.1%) 150-250:1(0.0%)
```

| Reading | Conclusion |
|---|---|
| `<=45` at 99 % or more, nothing above 100 | the server does not hitch; look at the client |
| a visible share in `70-100` / `100-150` / `150-250` during fights | the server hitches, keep cutting server side cost |
| jitter only while `Perf.Profile` is on | the profiler printing itself is the cost |
| jitter only while `-condebug` is on | console mirroring to disk is the cost |

Buckets are milliseconds; gaps above one second are dropped because they are
respawns.

To stop the reports, set `Perf.Profile = false`.

---

## 5. What we already ruled out

Checked during the second optimization round, all clean:

- FretBots mode is **not** loaded by the bot scripts (only its matchup data is
  read at hero selection), so its `entity_hurt` / `entity_killed` listeners are
  not active.
- Server tick rate stays at 30/s for whole matches (measured through
  `tick=` in the `[Perf]` blocks, matches 9141103351 / 9142930258 / 9143013096),
  including during large fights. A saturated bot Lua would show up here first:
  the server would drop below 30 ticks per second.
- Lua runtime errors: 38 in the first measured match, 0 after the guard fixes.
- Throttle correctness: with the per-team divisor applied, every measured rate
  matches its configured interval (`des_*`, `thk_*`, `item_usage`).

No unbounded cache growth over game time:
  - `aba_defend` `pathEnemies_*` / `ancientEnemies_*` keys are purged on every
    refresh.
  - `global_cache.getCachedData` entries are purged every 30 s.
  - `J.Utils.GameStates.cachedVars` keys are all bounded (fixed strings plus
    player id / radius).
  - `IsSuspiciousIllusion` caches one field per entity, and only for units that
    are actually scanned (heroes).

---

## 6. Non-script factors worth checking

These are independent of the bot scripts and can dominate on a laptop:

| Check | Why |
|---|---|
| Laptop plugged in + Windows power plan = High performance | A 14650HX throttles hard on battery or in "balanced" mode; the effect grows with session length. |
| GPU actually used | RTX 4060 laptop + Intel UHD: make sure Dota runs on the 4060 (NVIDIA control panel / Windows graphics settings). Online play being smooth suggests it is fine, but verify. |
| Memory pressure | 16 GB total: Dota late game + Windows + Steam + browser can push into the page file, which shows up exactly as "gets worse over time". Watch commit charge in Task Manager. |
| Thermals | Sustained 40 minute sessions on a laptop: check CPU package temperature and clock frequency. |
| Steam overlay / recording software | Adds client-side frame time. |
| Render settings | In a local bot game the server thread competes with rendering; lowering shadows/effects can buy frames. |
| Frame pacing vs peak FPS | Uncapped FPS that swings between 120 and 80 feels worse than a locked 60. `fps_max 60` (or the monitor refresh) usually removes the perceived stutter without changing the average frame time. |

Client side evidence collected from the measured matches, independent of the
scripts:

- `[SceneSystem] Too many non-culled draws (... need 2822)` grows from 515 to
  2822 through a match: the number of visible drawables keeps climbing, which is
  a client render load signal.
- `[WorldRenderer] CWorldRendererMgr::ServiceWorldRequests long frame: 10-57ms`
  appears during map load.
- `avg_ping_ms` 64-66 with `ping_deviation` ~22 in all three matches while packet
  loss is 0 %: identical across games, so not a regression, but not a sign of a
  saturated server either (see `tick=`).
- `num_slow_frames` 2-7 per match.

---

## 7. Reporting back

When sending results, the useful pieces are:

1. `FPS` + `SV` at ~5 / ~20 / ~40 minutes (section 1).
2. The same numbers for the stock-bot control (section 2).
3. One `[Perf]` block from a mid or late game (copy 10 lines from the console).

With those three we can tell whether to keep cutting Lua, and if so, exactly
which callback.
