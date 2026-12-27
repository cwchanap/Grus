# GRUS-45 — Reinforced Walls and Gates implementation plan

[Plane ticket GRUS-45](https://app.plane.so/cwchanap/browse/GRUS-45/) · [Design](../specs/2026-12-27-grus-45-reinforced-walls-gates-design.md)

One draft PR, with one commit per section. Section A needs no assets. The Godot checks need `dvc pull` first.

## A. The rules (`grus-sim`)

- [ ] Add the step table and the health-at-a-step function to `catalog`.
- [ ] Add the `reinforcement` module: the step resource, the command and its checks. Clear it with the match.
- [ ] Use the current step's health when a Team 1 Wall or Gate is placed or rebuilt. Leave repair as it is, and correct the comment in `catalog` that says a repair never costs more than building.
- [ ] Tests:
  - a step takes its exact price once and raises every Team 1 Wall and Gate, including an unfinished one, while other buildings and Team 2 stay the same;
  - a damaged Wall keeps its share of health;
  - a Gate rebuilt by the workers, and a Wall placed by the player, start with the current step's health;
  - repair on a reinforced Wall restores the same health per Scrap as today and ends exactly at full health;
  - under the same attack, a step 3 Gate stands at least 2.5 times as long as a step 0 Gate;
  - too little Scrap, a step past the last, a Team 2 order and an order while paused are refused with the right code, and change nothing;
  - restart and both resets go back to step 0.
- [ ] In `match_pacing`, let the casual player buy steps from spare Scrap. It must keep enough for its next scheduled tower, or that purchase is refused and the test stops. Print each step's time. Keep all limits.

## B. The button (`grus-godot`, `godot/`)

- [ ] Add `reinforce()` and `reinforcement_snapshot()` to the bridge, as the design pins them.
- [ ] Add the button and its price chip to the build tray, visible only with the Defense tab, and add it to the double-click guard and the tray's covered area. The controller issues the command and passes the price to the refusal message.
- [ ] Add the reinforcement page to the hover card, and show live health on the Wall and Gate cards. The open card must refresh after a purchase, because today it only redraws when the pointer reaches another card.
- [ ] Add the text in all three languages.
- [ ] Extend three existing smokes. No smoke match can earn the 9,500 Scrap for all steps, so only the first step is bought for real:
  - defenses, at the start with 300 Scrap: a click on the button shows the missing Scrap, and the stock and step stay the same;
  - economy, at the end of the used-up deposit leg: that leg already gathers 1,300 Scrap at 20x speed, so wait for 1,500. Then a real double-click buys exactly one step, the stock drops by 1,500, a standing Gate shows 900 health, and the open hover card shows the next step. A fixture reset shows step 0 again. Raise the 120 s limit in CI only if the measured time needs it;
  - i18n, with staged snapshots like its late-game screen: the button at each step and its hover card in each language, not cut off, with a hover name. After the last step the price is gone and the button is disabled.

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
