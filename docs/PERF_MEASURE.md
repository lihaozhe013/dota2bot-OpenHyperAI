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

`Perf.Profile` is enabled by default in this build. Every 30 seconds of game time
each bot prints a block like:

```
[Perf] bot3 t=1240s window=30.0s lua=182ms calls=514 procCpu=21.4s
[Perf]   mode_farm_generic:61          74.1ms n=64    1158us/call
[Perf]   hero_skills                    61.0ms n=51    1196us/call
[Perf]   item_usage                     31.2ms n=51     612us/call
[Perf]   mode_roam_generic:58           12.4ms n=33     376us/call
```

| Field | Meaning |
|---|---|
| `botN` | player id of the bot that printed the block |
| `t=` | game time in seconds |
| `window=` | length of the measurement window |
| `lua=` | CPU time accumulated inside the throttled callbacks during the window |
| `calls=` | number of throttled callback executions in the window (exact) |
| `procCpu=` | CPU seconds consumed by the whole Dota process during the window (client + server, all threads) |
| per row | label, accumulated time, call count, average per call |

Caveats:

- Dota 2 gives bot Lua no high resolution wall clock, so `os.clock()` (process
  CPU time) is used. On Windows its resolution is about 1 ms, so sub-millisecond
  callbacks are rounded. **`lua=` is an order-of-magnitude indicator, not a
  precise number.** `calls=` is exact.
- The client and the server share one process, so the measurement window also
  collects CPU burned by other threads. Treat `lua=` as an upper bound.
- `procCpu=` is the more robust number: it tells how many cores the Dota process
  used on average (`procCpu / window`). On a 16 core CPU a value of 30 s per 30 s
  window (1 core) is not saturation; a value of 120 s (4 cores) still is not, but
  a single hot thread can still limit the frame rate.

If the `lua=` total per bot is small (say well under 100 ms per 30 s window, i.e.
under 0.3 % of one core) then bot Lua is **not** what is eating the frame time.

To stop the reports, set `Perf.Profile = false`.

---

## 5. What we already ruled out

Checked during the second optimization round, all clean:

- FretBots mode is **not** loaded by the bot scripts (only its matchup data is
  read at hero selection), so its `entity_hurt` / `entity_killed` listeners are
  not active.
- No unbounded cache growth over game time:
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

---

## 7. Reporting back

When sending results, the useful pieces are:

1. `FPS` + `SV` at ~5 / ~20 / ~40 minutes (section 1).
2. The same numbers for the stock-bot control (section 2).
3. One `[Perf]` block from a mid or late game (copy 10 lines from the console).

With those three we can tell whether to keep cutting Lua, and if so, exactly
which callback.
