# GRUS-45 — Reinforced Walls and Gates design

[Plane ticket GRUS-45: Reinforced Walls and Gates](https://app.plane.so/cwchanap/browse/GRUS-45/) · [Implementation plan](../plans/2026-12-27-grus-45-reinforced-walls-gates.md)

## Goal and scope

Two problems from playtest 5 have one answer: let the player pay Scrap to make the city's Walls and Gates tougher.

| Problem today | After this PR |
| --- | --- |
| Scrap peaks between 9,500 and 15,700 in every match, with nothing worth buying. | Three steps cost 9,500 Scrap in total. |
| After minute 30, half of the rebuilt Gates fall again within 30 seconds. | A rebuilt Gate comes back with the toughness already paid for. |

The target look is `grus-45-mockup.jpg` on the ticket (HTML in the `.zip` next to it).

**Non-goals**

- Rebuilding lost Walls automatically.
- Upgrades for turrets or any other building.
- New art, a new sound, or a different look for a reinforced Wall.
- A build time or workers for a step, undoing a step, and refunds.

## Rules

| Step | Price | Wall health | Gate health |
| --- | --- | --- | --- |
| 0 (start) | | 2,400 | 600 |
| 1 | 1,500 Scrap | 3,600 | 900 |
| 2 | 3,000 Scrap | 4,800 | 1,200 |
| 3 (last) | 5,000 Scrap | 7,200 | 1,800 |

- **One upgrade for the whole city.** A step applies at once to every Team 1 Wall and Gate, finished or not, wherever it stands. Later ones are placed or rebuilt with the same health.
- **Damage keeps its share.** A Wall at half health stays at half health, so health bars don't jump and a step is not a free repair. The new health is `current × new max ÷ old max` in whole numbers, rounded down, so only an undamaged piece ends up full.
- **Repair doesn't change.** Workers restore 25 health a second each, and one Scrap still restores 240 health on a Wall and 20 on a Gate. A full repair at step 3 therefore costs up to three times the build price (30 Scrap for a Wall, 90 for a Gate), for three times the health. This drops the old rule that a repair never costs more than building.
- **Refusals cost nothing.** Too little Scrap answers `InsufficientResources`. A step past the last, or any team but Team 1, answers `Locked`. Outside play, the existing `SessionLocked` applies. All of these codes exist, so the numeric reject codes don't change.
- **A new match starts at step 0.** Restart and both fixture resets clear it.

## Architecture

### 1. Simulation (`grus-sim`)

- `catalog` owns the step table and one function that gives a kind's health at a step. Nothing else holds these numbers. Health factors are whole-number fractions (3/2, 2/1, 3/1), like the wave boost, and `repairable(kind)` decides which kinds they apply to.
- A new small module, `reinforcement`, holds the state (one step number as a resource) and applies the command. It follows the shape of Analyze: check, pay once, apply immediately. A missing resource reads as step 0, so the benchmark and the pure simulation tests are unchanged.
- Every building is created in one place, `spawn_building` in `buildings`. It asks the catalogue for health at the current step, which covers placed Walls and rebuilt Gates. Nothing else in `buildings` changes.
- `step_tick` and its order don't change, because nothing here runs over time.
- `clear_match_world` removes the state with the rest of the match.

### 2. Bridge (`grus-godot`)

- One new call, `reinforce()`, queues the command like `excavate()`.
- One new snapshot, `reinforcement_snapshot()`:

| Key | Value |
| --- | --- |
| `level`, `max_level` | The step bought, and the last one |
| `cost` | The next step's price as a normal cost row. Empty after the last step |
| `health` | `{Wall: {now, next}, Gate: {now, next}}`. `next` is left out after the last step |

`catalogue_snapshot()` keeps the health at step 0, because it is read once.

### 3. HUD (`godot/`)

- **Data.** The controller reads `reinforcement_snapshot()` when the tick or phase changes, like the underground snapshot. The HUD facade passes it to the tray and the hover card.
- **Button.** A round Wall button with a price chip sits above the left end of the Defense tray, and shows only while the Defense tab is open. It reuses `RoundButton` and `Chip`, as Analyze does. The ring fills by a third for each step, and the badge shows the step number. The green arrow is a small drawn child, like the growth warning on the research track, so `RoundButton` needs no change.
- **Position.** On the 1280×720 canvas the button is 60 px wide at (784, 496). With its ring and badge it spans x 775 to 854, which clears the hover card at x 862 and matches the mockup. The tray's `left_edge()` stays as it is.
- **States.** Grey with a red price when Scrap is short, and still clickable, so the refusal shows what is missing. After the last step the ring is full and green, the price is gone, and the button becomes `passive`, as the Research Center medallion is. `disabled` would grey out the finished button.
- **Hover card.** It shows Wall and Gate health now and after the step, and only the current health after the last one. It replaces Godot's plain tooltip through the button's existing `make_tip`. The Wall and Gate build cards also show the current health, not the one from step 0. An open card redraws when the snapshot changes, because the pointer is still on the button after a purchase.
- **Clicks.** The button joins the tray's double-click guard, so a double-click never buys two steps. The tray's covered area includes the button and its price chip, so the placement hint is never drawn over them. The controller issues the command; the view only emits a signal.
- **Text.** One new row in all three languages: "Reinforce Walls and Gates", 「城壁と城門を強化」, 「強化城牆與城門」.

## What the trial showed

Measured on 2026-12-27 with a throwaway version of these rules on main `8751925`. A scripted player bought each step as soon as it had 1,000 Scrap more than the price. Each row is one match, and match times vary by a few minutes between runs.

| Prices and health factors | Research-focused | Casual | Late Gates that fell within 30 s (casual) | Scrap peak (casual) |
| --- | --- | --- | --- | --- |
| No reinforcement | Win 34:50 | Loss 44:00 | 31 of 49 | 15,700 |
| **1,500 / 3,000 / 5,000 and ×1.5 / ×2 / ×3 (chosen)** | Win 33:28 | Win 45:49 | 6 of 40 | 6,800 |
| 1,000 / 2,000 / 4,000 and ×2 / ×3 / ×4 | Win 33:27 | Win 46:16 | 6 of 31 | 8,500 |
| 2,000 / 4,000 / 6,000 and ×1.5 / ×2 / ×2.5 | Win 33:44 | Loss 49:17, at 94% research | 32 of 73 | 6,900 |
| 2,000 / 4,000 / 6,000 and ×1.25 / ×1.5 / ×2 | Win 34:30 | Win 47:28 | 24 of 59 | 6,900 |

The chosen row uses the rules above. The other rows ran with an earlier repair rule, where one Scrap restored more health at each step. Under that rule the chosen prices gave almost the same casual match: a win at 46:02, with 5 of 41 late Gates.

With the chosen values, both `match_pacing` tests also pass with their current limits. The research-focused run there never has 1,500 Scrap to spare, so it wins at 38:26 exactly as before.

## Key trade-offs

- **A casual player can now win.** Without reinforcement the casual match was lost at 43 to 44 minutes. With all three steps it was won at 46 minutes, in both runs. That rewards spending the Scrap, but it does make the game easier. If it should stay a loss, 2,000 / 4,000 / 6,000 with ×1.5 / ×2 / ×2.5 is the closest tried, but Gates then keep falling almost as quickly as today.
- **Repair costs more in total, not per health.** Raising the health per Scrap with each step would keep a full repair at the build price. But one worker would then need 29 seconds before a step 3 Wall shows any repair, against 10 today, because health returns one paid Scrap at a time.
- **Instant, not built.** A step that needs workers would be more realistic, but it would add a job type, progress and a way to cancel. Paying is enough for the choice we want.
- **One number for the city.** Upgrading single Walls would need selection, a state for each Wall and many clicks on a wall of 392 pieces.
