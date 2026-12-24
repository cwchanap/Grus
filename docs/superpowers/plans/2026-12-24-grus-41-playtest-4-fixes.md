# GRUS-41 — Playtest 4 fixes implementation plan

[Plane ticket GRUS-41](https://app.plane.so/cwchanap/browse/GRUS-41/) · [Design](../specs/2026-12-24-grus-41-playtest-4-fixes-design.md)

One draft PR, with one commit per section. Sections A to C need no assets. Section D and the Godot checks need `dvc pull` first.

**After every section:** format, clippy and `cargo test --workspace --locked` pass before the next one starts. After A and again after B, `survival_balance` and `match_pacing` also pass in release. If they fail with the chosen values, stop and ask the owner with the measured times.

**Balance values:** the owner chose Research Center health 7,000 (now 3,000) and research target 33,500 (now 35,000) on 2026-12-24. The design has the reasons.

## A. Gates come back (`grus-sim`)

- [ ] Move the whole-second sweep out of the construction step into its own call right after it, with no change in behaviour.
- [ ] Add the rebuild pass at the start of the sweep. Share one private placement function with the player's command, so the marker is on the site before it calls workers.
- [ ] Confine automatic builders of marked sites to the city interior, next to the repair rule. While a site has no builder, call idle workers and then gatherers, up to four. Gatherers keep their remembered deposit.
- [ ] Record a destroyed Team 1 Gate as lost if it was finished or marked.
- [ ] Set the two balance values in `catalog`, and update every check that pins the old ones: the `grus-sim` tests (`catalog`, `research`, `waves`), the research tests in `grus-godot/src/lib.rs`, `smoke_test.gd` and `economy_smoke_test.gd`. Outside the catalogue's own test, derive the numbers instead of copying them.
- [ ] In `match_pacing`, include rebuild builders in the "never leaves the city" check, and follow Gates by cell instead of by ID.
- [ ] Tests:
  - a lost Gate returns for 30 Scrap with idle workers, and with gatherers only;
  - it waits for Scrap and for a unit in the opening, including an alien hidden by fog;
  - it is retried after its replacement dies half built;
  - a site placed while every worker is outside gets a builder once one is inside;
  - builders never leave the interior, also when an outside worker is nearest on the tick the site is placed;
  - a worker standing beside the site makes no progress on that tick;
  - an inner Gate is rebuilt and a Gate outside the city is not;
  - another building on the cell cancels the rebuild, and a player's unfinished Gate still leaves no mark.

## B. Workers move on (`grus-sim`)

- [ ] Let the "next deposit" pick start from a live deposit, and skip that deposit.
- [ ] Use it for every failed return to a deposit. Released builders pick with their batch's own reservations.
- [ ] Idle silently when the reason is `Crowded`, and keep the message for `Unreachable`.
- [ ] Tests:
  - a crowded deposit sends the worker to the nearest one with room;
  - two builders released on the same tick get different cells;
  - all deposits full means idle with no message;
  - a cut-off worker still reports;
  - a direct Gather order on a full deposit is still refused.

## C. Soldiers rest apart (`grus-sim`)

- [ ] Add one spaced slot picker, backed by the reachability cache, and use it for the player's soldiers in Move, Attack-move and rally. Workers, aliens and combat pathing keep the current one.
- [ ] Measure spacing against resting cells only, and leave out the old cells of soldiers in the same order.
- [ ] Keep resting cells on the ordered side of the city wall, with the 12-cell search and the fallback to today's picker.
- [ ] Tests:
  - 30 soldiers rest at least two cells apart after a Move, an Attack-move and a rally;
  - two separate orders to neighbouring cells also stay apart;
  - a group sent just inside a Gate, or onto the Gate, does not end up outside;
  - a soldier walking past does not push a resting cell away;
  - two Guards still reach the same enemy;
  - 30 soldiers sent to an unreachable place stay within a small, fixed number of path searches;
  - a tight pocket falls back without refusing anyone;
  - a mixed group leaves its workers on today's spacing.

## D. HUD and glow (`grus-godot`, `godot/`)

- [ ] Add coal burn and drop-off resources to the building catalogue, from the simulation's values.
- [ ] Update the hover card and heat popup to the mockup, and add the `−%s/s` row in all three languages.
- [ ] Move the north glow strip to the screen edge at the common depth.
- [ ] Extend the existing smokes:
  - economy: the heat popup pictures, and both cards' facts against the catalogue;
  - wave: all four glow strips touch their screen edge and share one depth;
  - defenses: a destroyed inner Gate comes back without an order;
  - combat lifecycle: after a group move, a click on each Guard's body selects that Guard.
- [ ] Combat lifecycle also expects a lost Gate on the Defeat screen. Spend Scrap below 30 through normal placement before the last wave, so that the Gate stays lost. Do not weaken the check.
- [ ] In combat lifecycle, check two existing limits against the new rules: the 45 second wait for Defeat, now that the Research Center has more health, and the three Guards that must stand within 3 cells of their staging point. If one no longer fits, change how the scene is set up, not what it proves.

## E. Docs

- [ ] Update `README.md` (Gate repair, pacing numbers, group movement, hover cards) and the affected lines of `CLAUDE.md`.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Balance.** `survival_balance` and `match_pacing` pass in release with their current limits. If they fail with the chosen values, stop and ask the owner with the measured times. Do not change the limits.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks from section D.
- [ ] **Cards match the mockup.** Capture the heat popup, Coal Furnace card and Depot card at 1280×720 and 1920×1080. Compare each with `playtest4-cards-mockup.png` for the same pictures, order, values and rows. Capture them in Japanese and Traditional Chinese too, with nothing cut off.
- [ ] **North glow.** Capture a north attack warning at 1280×720 and 1920×1080. In a column clear of other HUD art, the glow is strongest in the first pixel row and fades with no step.
- [ ] **Resting army.** In a throwaway scene that is not committed, train 30 soldiers through the bridge and send them to one place. At the normal zoom, a click on each body selects that soldier. Compare the capture with `army-pile.jpg` on the ticket and check that every figure can be told apart.
- [ ] **Rebuilt Gate.** Capture the same Gate cell while it is lost, during the rebuild, and when finished, in a rendered match with every worker gathering and no player order.
