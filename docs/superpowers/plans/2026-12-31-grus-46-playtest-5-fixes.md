# GRUS-46 — Playtest 5 fixes implementation plan

[Plane ticket GRUS-46](https://app.plane.so/cwchanap/browse/GRUS-46/) · [Design](../specs/2026-12-31-grus-46-playtest-5-fixes-design.md)

One draft PR, with one commit per section. The sections don't depend on each other. The Godot checks need the assets, so restore them first as `CLAUDE.md` describes.

## A. One reason per refused order (`grus-godot`, `godot/`)

- [ ] Add one pure helper that returns both the message and `last_reject_code` from the command result and a "the deposit is full" flag. It picks the most common reason, and among equally common ones the one that comes first in `rejected_units`.
- [ ] Set the flag where the command is applied: a Gather order in which every worker refused with `Crowded` is empty-handed.
- [ ] Word the message by the design's table. Keep every sentence a literal inside `Phrase::new(…)`, so that `i18n_coverage` still checks it.
- [ ] In `strings.csv`, add the two new rows in all three languages and delete the three old ones.
- [ ] Unit tests in `grus-godot`:
  - nine empty-handed workers sent to one deposit through the real command path: eight obey, and the message is "That deposit is full";
  - a full deposit where nobody obeys gives the same sentence;
  - a worker carrying Food is sent to an open Scrap deposit while every place at the drop-offs is taken: the message is "Can't do that: too many workers on that job" and the code is `Crowded`. With one empty-handed and one carrying worker refused as `Crowded`, the message doesn't name the deposit either. Both go through the real command path;
  - too many builders on a site still says "too many workers on that job";
  - the most common of several reasons wins, also when it isn't the first, and `last_reject_code` names the same one;
  - a tie takes the earliest of the tied reasons, also when the first refused unit has a rarer one: `NotWorker`, `Crowded`, `Crowded`, `Unreachable`, `Unreachable` gives `Crowded`;
  - a partly refused order says "Some units can't do that", and a fully refused one says "Can't do that".
- [ ] Update the existing expectations of the old texts in `grus-godot/src/lib.rs` and `smoke_test.gd`, including the comments that describe the old list. The blocked destination check in `smoke_test.gd` only waits for the word "unreachable", which the new sentence doesn't contain. Make it wait for "Can't do that: there's no route there".
- [ ] Economy smoke, at the end of the population leg, where there are ten workers and a deposit has eight places. A worker who carries something is sent to a drop-off and needs no place, so the workers must be empty-handed first:
  - after the existing check and capture of the 10/10 queue, because selecting a worker hides that queue, stop each of the three gathering workers at a moment when its `carry_amount` is 0;
  - before the order, check that all ten workers are idle with `carry_amount` 0;
  - box-select all ten with real input, through a small drag helper like the one in the combat lifecycle smoke, and check that ten are selected;
  - right-click a deposit whose eight surrounding cells are all free, such as `SALVAGE_ID`. Eight workers obey, the red chip says exactly "That deposit is full", and `last_reject_code` is `Crowded`.
- [ ] Languages smoke: show both new sentences in the refusal chip in all three languages. Send them through the HUD's `refuse()` in the bridge's own template and values form, not through `refuse_text()`, so that the reason inside the sentence is translated too. "Some units can't do that" carries "too many workers on that job", the longest reason a unit order can give in all three languages.

## B. Round vision circle (`grus-sim`)

- [ ] Put the new rule in a crate-private `in_vision_range` for two cells, use it in `reveal_circle`, and update the comment there.
- [ ] Unit test the shape around one unit away from the map edge: the tenth cell is visible in all four directions and the eleventh is not, the outermost row is seven cells wide, the shape is the same when mirrored or turned by 90°, and exactly 349 cells are visible. The count is a fixed number, so it also catches a cutoff that is slightly too wide.
- [ ] In `buildings` tests, move the worker in `unexplored_resource_on_the_only_perimeter_cell_keeps_preview_valid`. It relies on a cell just outside the old circle, at 10 across and 1 down, which is now visible. The four Bunkhouse cells must still be explored and the resource cell hidden. What the test proves doesn't change.
- [ ] Use `in_vision_range` for the vision check in `fixture/tests.rs` instead of its own copy of the old formula.

## C. Coal import id (`godot/`)

- [ ] Commit the short id in `coal.png.import`. Change nothing else in the file.

## D. Docs

- [ ] `README.md`: the vision radius sentence in the fog of war section, and the list of refusal sentences under "HUD clarity".

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Balance.** `survival_balance` and `match_pacing` pass in release with their current limits.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks from section A. CI skips them on pull requests, so run them locally or start the CI workflow by hand on the last commit.
- [ ] **Fog matches the mockup.** In a throwaway scene that is not committed, send one worker out through the east Gate and capture it at 1920×1080. Do the same for one finished building outside the wall that has no unit near it. Compare with `grus-46-mockup.jpg`: no point on any of the four sides.
- [ ] **Message matches the mockup.** Capture the red chip after a real order to a full deposit, set up as in the economy smoke, in English, Japanese and Traditional Chinese. Compare the text and look with the mockup, with nothing cut off.
- [ ] **No old list.** A search finds none of the three deleted texts outside `docs/`.
- [ ] **Clean import.** With the pinned Godot 4.7.2, delete `godot/.godot`, import twice, and check after each import that `git status --porcelain` is empty.
