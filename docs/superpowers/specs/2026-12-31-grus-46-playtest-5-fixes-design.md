# GRUS-46 — Playtest 5 fixes design

[Plane ticket GRUS-46: Playtest 5 fixes: full-deposit message, fog edge spikes and coal import id](https://app.plane.so/cwchanap/browse/GRUS-46/) · [Implementation plan](../plans/2026-12-31-grus-46-playtest-5-fixes.md)

## Goal and scope

Playtest 5 (main `8751925`, 2026-12-27) found three small problems. One PR fixes all three.

| # | Problem today | After this PR |
| --- | --- | --- |
| 1 | A partly refused order shows "Command: 4 accepted, 0 unreachable, 0 not owned, 0 missing, 1 too many workers on that job". | One short sentence with one reason, such as "That deposit is full". |
| 2 | Each vision circle sticks out by one cell at its top, bottom, left and right. | The edge is round. |
| 3 | Godot rewrites the id in `coal.png.import` on every import, so Git always shows a changed file. | An import leaves Git clean. |

The target look is `grus-46-mockup.jpg` on the ticket (HTML next to it).

**Non-goals**

- A new `RejectReason`, a new reject code, or a change to which orders are refused.
- The wording of accepted orders. The player never sees it, and the smokes read it.
- The "Worker can't get there" and "Can't build there" messages, which are already one sentence.
- The fog drawing, its fade and the minimap code.
- A vision range per unit or building.

## Architecture

The existing split stays. `grus-sim` owns the vision rule, and `grus-godot` words the orders. The HUD code does not change.

### 1. One reason per refused order (`grus-godot`, `strings.csv`)

An order to several units can be refused for some of them, each with its own reason. The bridge picks one **main reason**: the most common one. If several are equally common, it takes the one of those that comes first in `rejected_units`. When every reason appears once, that is the first refused unit's reason, as `last_reject_code` reports today.

One pure helper works out both the message and `last_reject_code` from the command result and one flag, "the deposit is full", so the two can't disagree. The code that applies the command sets the flag. It is true when the order was a Gather order and every worker refused with `Crowded` was empty-handed. The order kind is noted before the command is handed to the simulation, which consumes it. A refused worker keeps what it carries, so that is read afterwards.

| Case | English | Japanese | Traditional Chinese |
| --- | --- | --- | --- |
| Main reason `Crowded` and the deposit is full, whether or not other workers obeyed | That deposit is full | その採集場所は満員です | 該採集點已滿 |
| Anything else, every unit refused | Can't do that: {reason} | existing row | existing row |
| Anything else, some units obeyed | Some units can't do that: {reason} | 一部のユニットは実行不可：{reason} | 部分單位無法執行：{reason} |

- **Why the flag.** `Crowded` has two other causes. Too many builders can be sent to a site. And a worker who already carries something goes to a drop-off first, so for that worker it means the drop-off is full, and picking another deposit wouldn't help. Both cases, and a mix of full deposit and full drop-off, keep the existing reason "too many workers on that job".
- **Why "Some units".** When four of five units obey, a plain "Can't do that" would be wrong.
- **Translation check.** Each sentence stays a literal inside its own `Phrase::new(…)` call, because the test that finds missing translations only sees literals there.
- **What goes away.** Three texts and their rows: the "Command: … accepted, …" list, the ", {count} {reason}" tail, and "Destination unreachable for {count} unit(s)". The last one becomes "Can't do that: there's no route there", because the ticket asks for no counts.

### 2. Round vision circle (`grus-sim`: `visibility`)

A cell is visible today when its centre is within 10 cells of the viewer's centre. Only one cell in each straight direction is exactly 10 away, and that single cell is the point.

The circle now reaches half a cell further, to 10.5. In whole numbers the rule is `dx² + dy² ≤ r × (r + 1)`, because no whole number lies between 110 and 10.5² = 110.25.

- **The range stays 10 cells.** The furthest visible cell in a straight line is still the tenth. The row there is now seven cells wide instead of one, so the circle grows from 317 to 349 cells, all of them at the edge.
- **One place.** `reveal_circle` serves units, buildings and newly arrived aliens, so fog, minimap, targeting and placement stay in agreement. The rule itself moves into a small crate-private check for two cells, `in_vision_range`, which `reveal_circle` and the fixture test share. `VISION_RADIUS_CELLS` stays 10.

**Alternatives rejected**

- Dropping the four points. That cuts the straight range to 9 cells.
- Smoothing only the fog picture. The screen would then hide cells that the game treats as visible.

### 3. Coal import id (`coal.png.import`)

Godot writes ids in base 34, where the letter `a` is the digit zero. The committed id, `uid://ayxe76e45nxd`, starts with that zero, and Godot drops it when it saves. The committed file therefore takes the short form, `uid://yxe76e45nxd`. It is the same number, nothing else in the project refers to it, and no other `.import` file starts with an `a`.

## What the trial showed

Measured on 2026-12-31 on main `f6670dc`, with a throwaway build of part 2.

| Check | Today | Round circle |
| --- | --- | --- |
| Point beside a lone worker at 1920×1080 | visible | gone |
| Research-focused player wins | 38:26 | 38:26 |
| Casual player loses | 44:04 | 44:04 |
| Fixed defense: Research Center lasts after the first hit | 54.8 s | 54.8 s |
| `cargo test --workspace` | not rerun | one failure, in a test's setup |

- The balance logs are identical line for line, so no balance value changes.
- The one failing test puts a hidden deposit on a cell that was just outside the old circle and is now visible. The plan moves its worker.
- One import with Godot 4.7.1 changed the coal id and no other tracked file. CI pins 4.7.2.
- Part 1 was not built. The mockup shows its texts on the real red chip, put there by hand.

## Key trade-offs

- **One reason hides the others.** A player who fixes the first problem may then meet the second. The ticket prefers that to a list.
- **Slightly more vision.** The 32 extra cells all lie at the edge, and none is further than the tenth row or column.
