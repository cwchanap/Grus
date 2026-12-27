# GRUS-45 — Reinforced Walls and Gates implementation plan

[Plane ticket GRUS-45](https://app.plane.so/cwchanap/browse/GRUS-45/) · [Design](../specs/2026-12-27-grus-45-reinforced-walls-gates-design.md)

One draft PR, with one commit per section. Section A needs no assets. The Godot checks need `dvc pull` first.

## A. The rules (`grus-sim`)

- [ ] Add the step table and the health-at-a-step function to `catalog`.
- [ ] Add the `reinforcement` module: the step resource, the command and its checks. Clear it with the match.
- [ ] Use the current step's health when a Team 1 Wall or Gate is placed or rebuilt, and scale health per Scrap in repair.
- [ ] Tests:
  - a step takes its exact price once and raises every Team 1 Wall and Gate, including an unfinished one, while other buildings and Team 2 stay the same;
  - a damaged Wall keeps its share of health, and a piece with 1 health never drops to 0;
  - a Gate rebuilt by the workers, and a Wall placed by the player, start with the current step's health;
  - a full repair at each step costs no more than the build price and ends exactly at full health;
  - too little Scrap, a step past the last, a Team 2 order and an order while paused are refused with the right code, and change nothing;
  - restart and both resets go back to step 0.
- [ ] In `match_pacing`, let the casual player buy steps from spare Scrap. It must keep enough for its next scheduled tower, or that purchase is refused and the test stops. Print each step's time. Keep all limits.

## B. The button (`grus-godot`, `godot/`)

- [ ] Add `reinforce()` and `reinforcement_snapshot()` to the bridge, as the design pins them.
- [ ] Add the button and its price chip to the build tray, visible only with the Defense tab, and add it to the double-click guard and the tray's covered area. The controller issues the command and passes the price to the refusal message.
- [ ] Add the reinforcement page to the hover card, and show live health on the Wall and Gate cards.
- [ ] Add the text in all three languages.
- [ ] Extend the existing smokes with real clicks:
  - defenses: a press without enough Scrap shows the missing amount and changes nothing. With enough Scrap, a double-click buys exactly one step, the stock drops by the price, and a standing Gate shows its new health. A Gate rebuilt afterwards has it too. After the last step the price chip is gone and a press does nothing. Restart shows step 0;
  - i18n: the button and its hover card in each language, not cut off, with a hover name.

## C. Docs

- [ ] `README.md`: the defenses and Gate repair sections. `CLAUDE.md`: the module list, the bridge calls and snapshots, and the HUD section.

## E2E acceptance criteria (MCP)

An agent runs every check with its shell, browser and image tools, on Linux only, because nothing here is platform-specific. Screenshots go on the PR or the ticket, not into Git.

- [ ] **Code checks.** Every lint and test command in `CLAUDE.md` passes: format, both clippy runs, `cargo test --workspace --locked`, the serialized `e2e` library tests and the 90% coverage gate.
- [ ] **Balance.** `survival_balance` and `match_pacing` pass in release with their current limits. The research-focused win stays between 38 and 45 minutes, and the casual run buys at least one step. If a limit fails, stop and ask the owner with the measured times. Do not change the limits.
- [ ] **Game flow.** All eight headless Godot smokes listed in `CLAUDE.md` pass, including the new checks above.
- [ ] **Matches the mockup.** Capture the Defense tab at 1280×720 and 1920×1080 in the mockup's four button states, and the hover card before and after the last step. Compare each with `grus-45-mockup.jpg` for the same pictures, position, values and colours.
- [ ] **Nothing overlaps.** In those captures, the button and its price touch neither the hover card, the build cards, the tabs nor the selected units' orders. Repeat with a mixed group of three unit kinds selected.
- [ ] **Languages.** Capture the hover card in Japanese and Traditional Chinese. Nothing is cut off.
- [ ] **Late Gates last longer.** Run two headless casual matches with a scripted player, one that buys steps and one that doesn't. After minute 30, a smaller share of rebuilt Gates falls within 30 seconds when steps are bought.
