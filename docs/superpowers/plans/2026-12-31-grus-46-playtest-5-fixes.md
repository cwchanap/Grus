# GRUS-46 — Playtest 5 fixes implementation plan

[Plane ticket GRUS-46](https://app.plane.so/cwchanap/browse/GRUS-46/) · [Design](../specs/2026-12-31-grus-46-playtest-5-fixes-design.md)

One draft PR, with one commit per section. The sections don't depend on each other. The Godot checks need the assets, so restore them first as `CLAUDE.md` describes.

## A. One reason per refused order (`grus-godot`, `godot/`)

- [ ] Pick one main reason per refused order: the most common one, or the first refused unit's on a tie. Use it for both the message and `last_reject_code`.
- [ ] Word the message by the design's table. A Gather order with the main reason `Crowded` gets its own sentence.
- [ ] In `strings.csv`, add the two new rows in all three languages and delete the three old ones.
- [ ] Unit tests in `grus-godot`:
  - nine workers sent to one deposit through the real command path: eight obey, and the message is "That deposit is full";
  - a full deposit where nobody obeys gives the same sentence;
  - too many builders on a site still says "too many workers on that job";
  - the most common of several reasons wins, also when it isn't the first, and `last_reject_code` names the same one;
  - a tie takes the first refused unit's reason;
  - a partly refused order says "Some units can't do that", and a fully refused one says "Can't do that".
- [ ] Update the existing expectations of the old texts in `grus-godot/src/lib.rs` and `smoke_test.gd`, including the comments that describe the old list.
- [ ] Economy smoke: at the end of the population leg there are ten workers and a deposit has eight places. Select all ten and right-click one deposit with real input. The red chip says exactly "That deposit is full" and `last_reject_code` is `Crowded`.
- [ ] Languages smoke: show both new sentences in the refusal chip in all three languages, with "Some units can't do that" carrying its longest reason that a unit order can give.

## B. Round vision circle (`grus-sim`)

- [ ] Change the rule in `reveal_circle` as the design says, and its comment.
- [ ] Unit test the shape around one unit away from the map edge: the tenth cell is visible in all four directions and the eleventh is not, the outermost row is seven cells wide, and the shape is the same when mirrored or turned by 90°.
- [ ] In `buildings` tests, move the worker in `unexplored_resource_on_the_only_perimeter_cell_keeps_preview_valid`. It relies on a cell just outside the old circle, at 10 across and 1 down, which is now visible. The four Bunkhouse cells must still be explored and the resource cell hidden. What the test proves doesn't change.
- [ ] Point the vision check in `fixture/tests.rs` at the real rule instead of its own copy of the old formula.

## C. Coal import id (`godot/`)

- [ ] Commit the short id in `coal.png.import`. Change nothing else in the file.

## D. Docs

- [ ] `README.md`: the vision radius sentence in the fog of war section.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Balance.** `survival_balance` and `match_pacing` pass in release with their current limits.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks from section A. CI skips them on pull requests, so run them locally or start the CI workflow by hand on the last commit.
- [ ] **Fog matches the mockup.** In a throwaway scene that is not committed, send one worker out through the east Gate and capture it at 1920×1080. Do the same for one finished building outside the wall that has no unit near it. Compare with `grus-46-mockup.jpg`: no point on any of the four sides.
- [ ] **Message matches the mockup.** Capture the red chip after a real order to a full deposit, in English, Japanese and Traditional Chinese. Compare the text and look with the mockup, with nothing cut off.
- [ ] **No old list.** A search finds none of the three deleted texts outside `docs/`.
- [ ] **Clean import.** With the pinned Godot 4.7.2, delete `godot/.godot`, import twice, and check after each import that `git status --porcelain` is empty.
