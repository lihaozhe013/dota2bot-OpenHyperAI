# Handoff: local-host bot game stutters (OpenHyperAI "Extreme Lite")

Written at the end of a long optimization session, for a new session to pick up
without re-reading anything else. Read this whole file first, then
[PERF_MEASURE.md](PERF_MEASURE.md) if more detail is needed.

---

## 0. STATUS (read first)

**The stutter is most likely solved, and it was not the bot scripts.**

The user was asked to launch with `-console -condebug` for measurement. That
flag mirrors **every** console line to disk synchronously, and a bot game
produces thousands of them (measured: 4746 lines during one 23 minute match, of
which 1222 were our own `[Perf]` output). After three measured matches that all
stuttered, the user removed `-condebug` (current launch options:
`-novid -perfectworld -console`) and launched a fresh session at 21:07; that run
felt "much better".

Timeline that supports this reading:

| Time | Event |
|---|---|
| 20:28-20:51 | match `9143013096` with `-condebug` and the buggy build -> stutter reported |
| 20:58 / 21:05 | commits that remove the call-count floor and add the jitter meter |
| 21:07 | Dota relaunched **without `-condebug`** -> "much better" |
| - | **no log file exists for that session**, which confirms `-condebug` was off |

Caveat to keep honest: two things changed at once (flag off, and the build that
removes the 5 second ability-recompute bug). The build change *adds* work
(ability usage went from about one recompute per 5 s back to 0.6 s per bot), so
it cannot explain a smoother game; the flag is the plausible cause.

To prove it in one game, deliberately re-add `-condebug` (and set
`Perf.Profile = true`) for a single match: if the lurch returns, it is proven.

Consequences now baked into the tree:

- `Perf.Profile = false` by default. Printing is only for measurement games.
- Measurement recipe: add `-condebug` **temporarily**, set `Perf.Profile = true`,
  play, read `console.<match_id>.log`, then remove both again. Expect the
  measurement itself to add some hitching; that is the thing being measured.
- Do not ship `-condebug` in the launch options of normal play.

### Follow-up optimization pass (post-`-condebug` residual hitch + Phantom Lancer)

After removing `-condebug`, normal matches improved substantially, while a
residual micro-stutter remained and a match with a human **Phantom Lancer**
dropped below 60 FPS (compared to smooth PL matches on ranked servers). Code
inspection uncovered four real script causes and fixed all of them:

1. **Per-team phase collision bug in `perf.lua`**: `local nPhase = nil` was a
   module-level singleton shared by all 4-5 bots in a team Lua VM, so every bot
   on a team inherited the first bot's phase and recomputed on the same tick.
   Now tracked per `GetPlayerID()`, plus a golden-ratio sub-phase per wrapper so
   modes and ability/item gates do not collide on one tick either.
2. **`Utils.GetCachedVars` false-miss bug + map-wide scans**: `not cachedVars[key]`
   missed the cache whenever a boolean helper (`J.WeAreStronger`,
   `IsTeamPushingSecondTierOrHighGround`) returned `false`. Fixed to check `== nil`,
   cached `IsModeTurbo()` and `GetEnemiesAroundAncient()`, guarded Lich Chain
   Frost and Warlock golem scans by enemy hero roster, memoized unit-name
   classification in `aba_special_units.lua`, and scanned `UNIT_LIST_ENEMY_HEROES`
   once in `CountEnemyHeroesOnHighGround`.
3. **Phantom Lancer illusion amplification**: `J.IsSuspiciousIllusion` previously
   cached `false` permanently if checked while unseen (e.g., fog/Doppelganger),
   causing bots to run full hero targeting and `HasForbiddenModifier` (`GetNearbyHeroes`)
   on illusions. Fixed the unseen-cache bug, moved `IsSuspiciousIllusion` ahead of
   `IsMagicImmune`/`IsInvulnerable`, moved `GetNearbyHeroes` behind undead-modifier
   checks in `HasForbiddenModifier`, dropped dead `GetHealthMultiplier()` on illusions
   in `WeAreStronger`, prevented illusions falling through into creep branches in
   `aba_defend`, and pre-filtered illusions in `override_generic/mode_attack_generic.lua`.
4. **Hot overrides, pre-gate checks, and minion memory**: `GetUnitToUnitDistance`
   now guards `IsNull()` without allocating a `Vector` via `GetLocation()`;
   `GetHealth`/`GetMaxHealth`/`GetMana`/`GetMaxMana` skip `GetUnitName()` after
   game start when Medusa/Huskar/Morphling are absent; `ability_item_usage_generic`
   checks `Perf.Gate` before `RefreshBotHandle()`/`IsInvulnerable()`/`IsIllusion()`
   when `Perf.Profile` is false; `bot_generic.lua` returns early before loading
   `BotLib` and `aba_minion.lua` when `Perf.DisableMinionThink` is true.

Note: the stock Valve bot control test (`Rename-Item bots bots_ours`) and
dedicated-server lobby check in Section 8 remain valuable if any subtle hitch
persists after these fixes, because Local Host still lacks the 100-200 ms
client interpolation buffer of official servers.

---

## 1. What the user wants

Turn `dota2bot-OpenHyperAI` into a very cheap bot script set so that a **local
hosted** Dota 2 bot lobby runs smoothly. Their priority order is explicit:

1. Framerate / no stutter, above everything.
2. Bot intelligence is expendable: they accept dumb, slow, passive bots.
3. Zero Lua runtime errors is a hard red line.

The user is a native Chinese speaker and expects Chinese replies. All
repository content (code, comments, docs, commits) must stay English.

---

## 2. The actual complaint (this is the important part)

> 打官方服务器人机和对局都完全不卡，也会团战掉到 80 但是绝不会有这种晕眩卡顿感，
> 这个绝对是服务器卡顿的感觉，不是渲染卡顿掉帧

Translation of the facts:

- On **official Valve servers** (matchmaking PvP, and Valve's own bot games),
  framerate also drops to ~80 during team fights, but there is **no stutter**.
- On the **local hosted lobby** with these scripts, the same ~80 FPS in fights
  comes with a *dizzying, lurching* stutter that feels like the server hitching.
- So the user rejects the "it is just the renderer dropping frames" explanation,
  and they are probably right: see the mechanism in section 9.

Everything below was measured while chasing this.

---

## 3. Repository and environment

| Thing | Value |
|---|---|
| Repo | `E:\dev\dota2bot-OpenHyperAI` |
| Deployed to | `E:\SteamLibrary\steamapps\common\dota 2 beta\game\dota\scripts\vscripts\bots` |
| Deploy command | `powershell -ExecutionPolicy Bypass -File tools/deploy-local.ps1` |
| Verify deploy | `diff -r --strip-trailing-cr -q bots "<vscripts>/bots"` must print nothing |
| Lua syntax check | `/c/Users/Admin/tmp/lua51/luac5.1.exe -p <file>` (Lua 5.1.5, from bash) |
| Perf helper unit test | `/c/Users/Admin/tmp/lua51/lua5.1.exe /c/Users/Admin/tmp/lua51/test_perf2.lua` |
| Console log of the latest match | `E:\SteamLibrary\steamapps\common\dota 2 beta\game\dota\console.<match_id>.log` |
| Older/rotated log | `...\game\dota\console.log` |
| User's launch options | `-console -condebug` |
| Test lobby | Custom lobby, Local Host, 1 human + 9 bots |

Logs are rotated **per match** and named by match id. Use the newest mtime.

Rules that have bitten before:

- Scripts load **only at game start**. Any change needs a **new lobby**, and
  Dota 2 must be fully exited before changing launch options.
- Most Lua files in `bots/` are **CRLF**. When rewriting with Python use
  `newline='\r\n'` or the whole file shows as changed.
- `bots/FunLib/perf.lua` is LF. Keep it LF.
- One git commit per change (`git commit` messages in English, Conventional
  Commits). The user bisects.
- `docs/SIMPLIFICATIONS.md` must stay current: every simplification relative to
  upstream is listed there with how to revert it.

---

## 4. What has already been done (all deployed)

Chronological, all committed:

1. **`bots/FunLib/perf.lua`** (new): every engine-called callback is wrapped in
   a time throttle with per-bot phase staggering. Knobs at the top of the file.
2. Throttles applied to all 20 mode `GetDesire`/`Think` bodies, `AbilityUsageThink`,
   `ItemUsageThink`, `ItemPurchaseThink`, `CourierUsageThink`,
   `AbilityLevelUpThink`, `BuybackUsageThink`, minion think.
3. Hot helper optimizations in `FunLib/jmz_func.lua`, `FunLib/aba_global_overrides.lua`:
   `GetNearbyHeroes`, `IsMeepoClone`, `CheckLoneDruid`, `GetUnitName`
   memoization, `IsMagicImmune` probe count 11 to 4, `HasModifier` wrapper removed.
4. Hard cuts: `DisableMinionThink`, `DisableWardMode`, `DisableOutpostMode`,
   chat/GPT/sound disabled, 23 multi-unit heroes excluded from the hero pool
   (`Customize.NoMultiUnitHeroes`, list in `bots/Customize/general.lua`, mirrored
   in `bots/hero_selection.lua`).
5. Two `goto` statements (Lua 5.2 syntax, banned) fixed in
   `mode_roam_generic.lua:1070` and `FretBots/RoleDetermination.lua:144`; they
   had been silently breaking whole files.
6. **Guards for the 38 runtime errors** found in match `9141103351`:
   - `mode_farm_generic.lua:598` called `J.Site.IsCampDangerous`, which does not
     exist anywhere in `bots/`; now nil-guarded.
   - `CDOTA_Bot_Script:GetLocation` (override in `aba_global_overrides.lua`)
     returned **nil** for units that could not be seen (bot itself while smoked or
     invisible). Callers fed that into `GetUnitToLocationDistance`, raising
     "expected vectorws but got void". The override now only guards null handles,
     and the `J.Get*NearLoc` helpers return `{}` for a nil location.
   - `ability_item_usage_generic.lua:6154` (`item_metamorphic_mandible`) iterated
     an undefined global `nEnemyHeroes`; now queries it locally.
7. **Profiler** in `perf.lua`: `Perf.Profile`, `Perf.Count`, `Perf.Run`,
   `Perf.Jitter`, per-mode labels (`des_farm`, `thk_roam`, ...), report every
   `Perf.ProfileReportEvery = 30` s.
8. **Tick-rate and tick-jitter measurement** (see section 7) because the average
   tick rate alone cannot show a stutter.

Current knob values in `bots/FunLib/perf.lua`:

```
DesireInterval      1.00   SlowDesireInterval  2.50   ThinkInterval        0.30
AbilityUsageInterval 0.60  PurchaseInterval    2.00   CourierInterval      3.00
LevelUpInterval     2.00   MinionThinkInterval 2.50   IntervalScale        1
StaggerPhase        true   DisableMinionThink  true   DisableWardMode      true
DisableOutpostMode  true   Profile             true   ProfileReportEvery   30
```

Hard-coded in mode files: laning desire 1.00 / think 0.20, retreat desire 0.80.

---

## 5. Measured results (three matches)

| Match | Lua runtime errors | Notes |
|---|---|---|
| `9141103351` | **38** | 3 classes, all fixed in commit `e20edca` |
| `9142930258` | **0** | after the guards |
| `9143013096` | **0** | with per-mode labels, tick and jitter meters |

Server tick rate, derived from `ability_calls / (bots * window)`:

| Team | `ability_calls` per 30 s | Derived | Verdict |
|---|---|---|---|
| Dire (5 bots) | 4509 | **30.0 ticks/s** | full rate, whole match |
| Radiant (4 bots + human) | 3221 | 26.8 ticks/s | ~89 % uptime, dead bots skip the callback |

Throttles verified correct (this was misread for a while, see section 6):

| Counter | Measured | Per bot | Configured | Verdict |
|---|---|---|---|---|
| `item_usage` | n=240 / 30 s | 1.6 /s | 0.60 s | correct |
| `des_farm` | n=131 / 30 s | 0.87 /s | 1.00 s | correct |
| `des_defend_tower_*` | n=49 / 30 s | 0.33 /s | 2.50 s | correct |
| `thk_farm` | n=63-90 / 30 s | 0.4-0.6 /s | 0.30 s | only selected modes think |

Client-side observations from the same logs, unchanged across all three matches:

- `avg_ping_ms` 64-66, `ping_deviation` 21.7-22.3, packet loss 0 %, quality 100 %.
  Identical in every match, so not a regression, but not low either.
- `num_slow_frames` 2-7 per 18-26 minute match.
- `[SceneSystem] Too many non-culled draws (alloc 515 ... need 2822)` appears 11
  times per match; `need` grows through the match.
- `[WorldRenderer] CWorldRendererMgr::ServiceWorldRequests long frame: 10-57ms`
  during map load only.
- User-reported FPS: ~120 out of fights, ~80 in fights, **on the local lobby and
  on official servers alike**.

---

## 6. Traps that wasted hours (read before measuring anything)

1. **`[Perf]` counters are per Lua state, and one Lua state hosts a whole team.**
   `perf.lua` is `require`d once per state, so every counter is a **sum over the
   4-5 bots of that team**, labelled with whichever bot happened to be current
   when the report fired. Two blocks at the same `t=` with different `botN` are
   the two teams. **Always divide by the `bots=` field before comparing against a
   per-bot expectation.** Misreading this produced a bogus "throttles fire 3.8x
   too often" conclusion and a call-count floor that crippled ability casting
   (one recompute per bot per ~5 s). That floor was removed in commit `2430867`.
2. **The engine drops console log lines.** Only ~20-25 % of the `[Perf]` blocks
   reach the file, and reports can be 60-390 s apart while still saying
   `window=30.0s`. Missing blocks are normal. Each block is internally
   consistent, that is what matters.
3. **No clock in the bot sandbox.** `os.clock` does not exist (`clock=no` in the
   log load-time line), `debug` is nil too (`debug=nil`). So `lua=` and `procCpu=`
   are always 0 and useless. Only **counts** are trustworthy.
4. `DotaTime()` is a continuous clock (distinct value on every call), **not**
   quantized to the server tick, so "distinct DotaTime values" is useless as a
   tick counter. That is why `ability_calls / (bots * window)` is used instead.
5. `net_graph` does not exist in Dota 2 and there is **no SV readout**. The
   in-game overlay is `dota_hud_netgraph 1` (FPS, ping, loss, kbps only) or the
   Steam FPS overlay.
6. Phase staggering works: each bot's schedule keeps its `playerID % 10 / 10`
   offset for the whole game, so the ten bots do not all recompute on one tick.

---

## 7. The measurement added for the next session

A **tick jitter histogram**, because an average tick rate cannot show a stutter:
one 100 ms hitch every two seconds barely moves a 30 s average but is exactly
what a player feels as lurching.

The engine calls `AbilityUsageThink` once per bot per server tick, so the gap
between two consecutive calls **of the same bot** is that bot's server tick
interval. A healthy local server gives ~33.3 ms every time.

Expect a new line per `[Perf]` block:

```
[Perf] bot5 t=602s window=30.0s lua=0ms calls=9587 bots=5 tick=30.0/s procCpu=0.0s
[Perf] jitter ms <=45:2901(99.6%) 45-70:8(0.3%) 70-100:2(0.1%) 150-250:1(0.0%)
```

Buckets: `<=45`, `45-70`, `70-100`, `100-150`, `150-250`, `250-1000` ms. Gaps
above 1 s are dropped (respawns).

How to read it:

| Observation | Conclusion |
|---|---|
| `<=45` share ≥ 99 %, no bucket above 100 | the server is **not** hitching; the stutter is client side |
| `70-100` / `100-150` / `150-250` buckets with a meaningful share during fights | the server **is** hitching; keep working on server-side cost |
| Jitter appears with `Perf.Profile = true` only | the profiler printing itself is the cost (engine log writer) |
| Jitter appears with `-condebug` only | console-to-disk logging is the cost |

`tick=` is the average (still useful as a slow-burn check), `jitter` is the
sharp one. The two together separate "server hitching" from "client dropping
frames".

---

## 8. Where to look next, in priority order

**A. The control experiment that has never been run.** Rename the deployed
folder so our scripts are not loaded, play one local lobby with **stock Valve
bots**, same map and bot count:

```powershell
cd "E:\SteamLibrary\steamapps\common\dota 2 beta\game\dota\scripts\vscripts"
Rename-Item bots bots_ours
# play one match, then put it back
```

- Stock bots on local host **also stutter** -> the local host is the cause, not
  our scripts. Stop cutting Lua. Go to C, D and E.
- Stock bots are **smooth** -> our scripts cause it. Go to B, then hunt the
  spiky callback (see F).

**B. Turn off `-condebug` for one match.** In Source-family engines `-condebug`
mirrors every console line to disk synchronously, and a bot game produces a lot
of `[Server] PR:` traffic. Remove `-condebug`, set `Perf.Profile = false`, play.
If the stutter disappears, the cure is simply "do not ship `-condebug`".

**C. Host the lobby on a real dedicated server instead of Local Host.** This is
the closest thing to matchmaking conditions: the server then runs in its own
process on another machine, so the render thread can no longer steal the 33 ms
tick budget, and the client gets the interpolation buffer described in section 9.
Custom lobby server dropdown, pick a region instead of Local Host. If that is
smooth, it pins the cause on local-host process sharing and gives the user a
"just do this" workaround.

**D. Windows scheduling on this laptop.** i7-14650HX is a hybrid CPU
(P-cores + E-cores). If the server thread is scheduled on an E-core, a 33 ms
budget is tight and the result is exactly this lurch. Check with Task Manager:
Details -> `dota2.exe` -> Set affinity (P-cores only), Set priority High. Also
plugged in, Windows power plan = High performance, laptop raised for airflow.

**E. Lobby/engine settings worth a try.** `fps_max 60` (stable pacing hides a lot
of jitter; the user currently swings 120 to 80), and the Dota 2 setting that
reduces visual load in fights (shadows, effects) to buy back CPU for the shared
process.

**F. If it turns out to be our scripts, look for per-tick spikes, not averages.**
Candidates, in order of suspected worst-case cost:
- `BotBuild.SkillsComplement` / `ItemUsageComplement` (full inventory and ability
  scan, once per 0.60 s per bot)
- `mode_farm_generic` `GetDesire` (camp selection, ~100 native queries)
- `mode_attack/defend/push` `GetDesire` (tower and lane loops)
- `ItemPurchaseThink` (`GetItemComponents` chains)
Measure with the jitter histogram while toggling `Perf.IntervalScale` 1 -> 3 -> 10
(one line, scales every interval at once). If jitter is unchanged at scale 10, Lua
is definitively not the cause.

---

## 9. Hypothesis worth checking first, mechanism level

Why can official servers drop to 80 FPS in fights with no stutter while a local
host lurches?

- On **official servers** the client renders world state from a remote server
  with an interpolation buffer of roughly 100-200 ms. A 50-100 ms server hiccup
  is absorbed by that buffer: the client keeps interpolating smoothly and the
  player sees nothing. The FPS dip is a separate, purely client-side event.
- On a **local host** the server runs in the same process, with no meaningful
  interpolation buffer and no network smoothing to hide hitches. Any delay in
  finishing a tick (render thread grabbing the CPU, a slow tick, page faults,
  disk I/O from `-condebug`) becomes immediately visible as units freezing and
  then jumping. That is the "dizzying" feeling: not low FPS, but **uneven tick
  delivery**.

If this is right, then the fix is not "reduce average Lua cost" (already low) but
**make ticks even**: remove `-condebug`, keep the tick budget small, avoid
scheduling everything on the same tick (staggering already does this), and
prefer a dedicated server process, which restores the buffer the user is used to.

---

## 10. Current state of the tree

- Working tree clean, everything deployed and verified (`SYNC OK`).
- 275-ish Lua files, all pass `luac5.1 -p`.
- Latest commits at handoff: `2430867` (per-team counter fix, tick meter),
  then the jitter meter commit.
- `Perf.Profile = true` is left **on** so the next match produces data. Turn it
  off (`Perf.Profile = false`) for any "real feel" test, since it prints to the
  console and the console is being mirrored to disk by `-condebug`.
- Docs: `docs/SIMPLIFICATIONS.md` (what was simplified, how to revert),
  `docs/EXTREME_LITE.md` (install/load instructions),
  `docs/PERF_MEASURE.md` (measurement procedure and how to read the output),
  this file (handoff).
