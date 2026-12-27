# GRUS-45 — Reinforced Walls and Gates implementation plan

[Plane ticket GRUS-45](https://app.plane.so/cwchanap/browse/GRUS-45/) · [Design](../specs/2026-12-27-grus-45-reinforced-walls-gates-design.md)

One draft PR, with one commit per section. Section A needs no assets. The Godot checks need `dvc pull` first.

## A. The rules (`grus-sim`)

- [ ] Add the step table and the health-at-a-step function to `catalog`.
- [ ] Add the `reinforcement` module: the step resource, the command and its checks. Clear it with the match.
- [ ] Use the current step's health when a Team 1 Wall or Gate is placed or rebuilt. Leave repair as it is, and correct the comment in `catalog` that says a repair never costs more than building.
- [ ] Tests:
  - a step takes its exact price once and raises every Team 1 Wall and Gate, including an unfinished one, while other buildings and Team 2 stay the same;
  - a damaged Wall keeps its share of health, and one that is 1 health short of full is still short afterwards;
  - a Gate rebuilt by the workers, and a Wall placed by the player, start with the current step's health;
  - repair on a reinforced Wall restores the same health per Scrap as today and ends exactly at full health;
  - under the same attack, a step 3 Gate stands at least 2.5 times as long as a step 0 Gate;
  - too little Scrap, a step past the last, a Team 2 order and an order while paused are refused with the right code, and change nothing;
  - clearing the match goes back to step 0.
- [ ] In `match_pacing`, let the casual player buy steps from spare Scrap. It must keep enough for its next scheduled tower, or that purchase is refused and the test stops. Print each step's time and assert that it bought at least one. Keep all limits.

## B. The button (`grus-godot`, `godot/`)

- [ ] Add `reinforce()` and `reinforcement_snapshot()` to the bridge, as the design pins them. Split the snapshot like the underground one: a plain Rust read that needs no engine, and a dictionary conversion with no logic of its own.
- [ ] Test that read at all four levels for both kinds. Level 2 offers 5,000 Scrap. Level 3 shows 7,200 and 1,800 health and offers nothing. Both resets (fixture and benchmark) go from a bought step back to step 0.
- [ ] Add the button and its price chip to the build tray, visible only with the Defense tab, at the position the design pins. Add the button to the double-click guard, and both the button and the chip to the tray's covered area. The chip gets the hover name "Scrap". The controller issues the command and passes the price to the refusal message.
- [ ] Add the reinforcement page to the hover card, and show live health on the Wall and Gate cards. The open card must refresh when the snapshot changes, because today it only redraws when the pointer reaches another card. Its health values go into the card's `stats`, which is what the i18n smoke reads.
- [ ] Add the text in all three languages.
- [ ] Extend two existing smokes. No smoke match can earn the 9,500 Scrap for all steps, so only the first step is bought for real:
  - economy, in the used-up deposit leg, which starts at 300 Scrap and already gathers 1,300 at 20x speed:
    1. Before the workers leave, a click on the button shows the missing Scrap, and the stock and step stay the same.
    2. Once 1,500 Scrap is banked, go back to 1x speed, stop all four workers with the smoke's `_stop_unit` and wait until they are idle. A delivery would change the stock, and so would a repair, which idle workers start by themselves.
    3. Read the stock and the feedback revision again. Then send a click and a second click flagged as a double-click. Together they must cost exactly 1,500 Scrap and buy one step, and a standing Gate must show 900 maximum health.
    4. The feedback revision must rise by exactly 1, with `last_reject_code()` at -1 and no refusal on screen. The second step is not affordable then, so the stock alone would not catch a second order. The reject code matters most: the revision rises once per tick, so two orders in one tick would also count as 1.
    5. Without moving the pointer, the open hover card must show the next step. Then hover the Wall and Gate build cards: they must show 3,600 and 900 health.
    6. A fixture reset shows step 0 again. Raise the 120 s limit in CI only if the measured time needs it.
  - i18n, with staged snapshots like its late-game screen: the button at each step and its hover card in each language, not cut off, with a hover name. After the last step the price is gone and the button is passive.

## C. Docs

- [ ] `README.md`: the defenses section, and the Gate repair section with its repair price rule. `CLAUDE.md`: the module list, the bridge calls and snapshots, and the HUD section.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Balance.** `survival_balance` and `match_pacing` pass in release with their current limits. The research-focused win stays between 38 and 45 minutes, and the casual run buys at least one step. If a limit fails, stop and ask the owner with the measured times. Do not change the limits.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks above.
- [ ] **Matches the mockup.** Capture the Defense tab at 1280×720 and 1920×1080 in the mockup's four button states, and the hover card before and after the last step, with staged snapshots as in the i18n smoke. Compare each with `grus-45-mockup.jpg` for the same pictures, position, values and colours.
- [ ] **Nothing overlaps.** In those captures, the button and its price touch neither the hover card, the build cards, the tabs nor the selected units' orders. Repeat with a mixed group of three unit kinds selected.
- [ ] **Languages.** Capture the hover card in Japanese and Traditional Chinese. Nothing is cut off.
