# GRUS-41 — Playtest 4 fixes design

[Plane ticket GRUS-41: Playtest 4 fixes: lost Gates, idle workers, HUD facts and army spacing](https://app.plane.so/cwchanap/browse/GRUS-41/) · [Implementation plan](../plans/2026-12-24-grus-41-playtest-4-fixes.md)

## Goal and scope

Playtest 4 (main `b0495a3`, 2026-12-23) found five problems that a player meets in a normal match. One PR fixes all five.

| # | Problem today | After this PR |
| --- | --- | --- |
| 1 | A lost Gate stays lost until the player places a new one. | Workers rebuild it on its old cell without an order. |
| 2 | A worker whose deposit is crowded goes idle with a red message. | The worker moves on to the nearest deposit with room. |
| 3 | The heat popup, Coal Furnace card and Depot card leave out or misplace key facts. | They match the ticket's mockup. |
| 4 | The north attack glow starts 84 px down (at 1080p) with a hard edge. | It fades in from the screen edge. |
| 5 | Resting soldiers form one solid block. | They rest two cells apart. |

**Non-goals**

- Rebuilding Walls, or Gates outside the city.
- Deposit art, fog edges and music, which have their own tickets.
- A new command, setting, button, `RejectReason` or worker task.
- Changes to walking, fighting, worker or alien positions.
- Edge-case hardening beyond the cases below, or any compatibility layer.

## Architecture

The existing split stays. `grus-sim` owns every gameplay rule, `grus-godot` adds catalogue facts, and the HUD only draws them. The canonical tick order does not change.

### 1. Gate rebuilding (`grus-sim`: `buildings`, `combat`, `tick`)

`LostGates` is already the list of cells to rebuild, and `apply_place_building` already validates, charges, claims the cell and calls workers. The rebuild connects the two.

- **When.** On the existing whole-second sweep, each lost cell is tried once, after construction has advanced and before idle workers are assigned. If an attempt fails, the cell stays on the list and is tried again a second later. This order keeps the rule that a newly assigned worker makes no progress until a later tick.
- **Tick shape.** The sweep moves out of the construction step and becomes its own call right after it in `step_tick`. Only the sweep then needs a mutable map, and `step_construction` keeps its signature. The sweep checks for itself that the match is still being played, because combat earlier in the same tick can end it. After Defeat it spends nothing, clears no mark and assigns nobody.
- **Conditions.**
  - No unit of either team stands on the cell. This checks real positions. Ordinary placement ignores enemies hidden by fog and pushes them aside, which a rebuild must not do.
  - The normal placement checks pass, including the 30 Scrap price.
  - The cell is inside `starting_city_area()`, which is the outer wall ring and everything within it, so inner Gates count too. Workers may not leave the city for this, so a Gate placed outside it is not rebuilt.
- **Marker.** A rebuilt site carries a small marker component. It is attached before the site calls its first workers, because placement staffs the site at once. The player's command and the rebuild share one private placement function for this. The marker does two things:
  - Its builders use the confinement that repairs already use (`starting_wall_interior()`), for the worker, the approach cell and the route. This covers every automatic assignment. A worker the player sends there by hand is not confined, as today.
  - While it has no assigned builder, the sweep calls workers as a new placement does: idle ones first, then gatherers, up to the normal four. A new site calls gatherers only once, when it is placed, so without this rule a site placed while everybody was outside would wait for an idle worker.
- **Unfinished Gates.** `destroy_building` records a destroyed Team 1 Gate if it was finished or carries the marker. A rebuild that dies half built is therefore tried again. A new Gate that the player placed and lost half built still leaves no mark, because `LostGates` also draws the broken gatehouse picture.
- **Opting out.** Building anything else on the cell clears the mark, as today.

The rebuild has no cooldown and no toast. The painted Gate appearing is the feedback.

### 2. Moving on from a crowded deposit (`grus-sim`: `economy`)

`move_on_to_next_source` already picks the nearest explored, reachable deposit of the same kind with a free cell. It only runs when a deposit is used up, because it reads the kind from the depletion record.

- It also reads the kind of a live deposit, and skips that deposit as a candidate.
- When a worker can't get back to its deposit, it tries to move on first, whatever the reason. This applies after a drop-off, and when a worker was pushed off its cell.
- If nothing qualifies, the reason decides. The picker reports why the other deposits failed, using the existing reject values, because a used-up deposit always answers `Unreachable` and says nothing about the rest.
  - If its own deposit or any other known one is only full, the worker idles silently and the idle counter shows it.
  - If no deposit is merely full, the red message stays, because that worker is cut off or has nowhere left to go.
- Workers released by a finished building or repair use the same rule in `return_worker_to_source`, which is already silent. It keeps using the reservations of its own batch, so two workers released together can't pick the same cell.
- Direct Gather orders are untouched, so their refusal still shows.

### 3. HUD facts (`grus-godot` catalogue, `hover_card.gd`, `top_bar.gd`)

The mockup is `playtest4-cards-mockup.png` on the ticket (HTML in the `.zip` next to it).

- **Catalogue.** Building rows gain two optional facts, read from the simulation's own values: the coal burned per second (Coal Furnace) and the resources accepted at drop-off (Depot and Research Center). The simulation gets one shared "is a drop-off" helper, so the card and the game rule can't disagree.
- **Heat popup.** The Gather picture is replaced by the Barracks, Gun Turret and research pictures in front of the percentage.
- **Coal Furnace card.** Coal `−0.5/s` follows heat `+12`.
- **Depot card.** Health, time and heat share the first row. The second row is the Gather picture, an arrow, and Food, Scrap and Coal. The card draws two columns today, so it needs a layout of its own for this.
- `−%s/s` is a new text and needs Japanese and Traditional Chinese rows. No red is used.

### 4. North glow (`main.tscn`)

The `North` strip moves to the top edge and takes the same 130 px depth as the other three. The gradient itself is already right.

### 5. Soldier spacing (`grus-sim`: `commands`)

- **Rule.** A soldier's resting cell must be at least two cells from every other friendly soldier's resting cell, counting diagonals.
- **What counts as resting.** The goal of a soldier on the move, otherwise the cell it stands on. The cell a soldier is just walking through does not push others two cells away. Soldiers in the same order don't block each other with the cells they are about to leave, unless a soldier's order is refused and it stays put. The one-cell rule against sharing a cell stays as it is.
- **Why two cells.** A figure is 1.9 units tall on screen, and two rows are about 1.6 units apart at the camera's 54° pitch. Only the feet of the row behind are covered, so each body can be seen and clicked.
- **Where.** Player Move, Attack-move and rally orders share one slot picker. Rally matters because the pile in the playtest came from rallied soldiers. Rally shares `assign_move_toward` with combat today, so it gets its own path to the picker. Combat's pursuit and return keep today's one-cell rule, or a Guard could stop out of reach of its target.
- **City wall.** Spacing makes a group take four times the area. A spaced cell must therefore be on the same side of the city wall as the ordered cell, or soldiers sent just inside a Gate would end up outside it. An order inside stays inside, an order outside stays outside, and an order on the wall ring itself uses the ring and the inside.
- **Orders on a Gate.** Today a standing Gate can't be a destination: Move and Attack-move refuse it, and a rally on it leaves new soldiers at the Barracks. For soldiers, a Gate now works as the centre of the search. They stop on free cells near it, never in the opening. Walls and workers keep today's refusal.
- **Tight places.** The picker looks for spaced cells within 12 cells of the target, then falls back to today's cells in today's order. No order is refused because of spacing.
- **Search cost.** The 12-cell area holds up to 625 cells. The picker reuses the reachability cache that Attack-move already has, across the whole order and for both passes, the 12-cell search and the fallback. Move does not use the cache today and searches up to 120 cells for each of 30 soldiers, so without this an unreachable target would cost thousands of failed searches.
- A single soldier still goes exactly where ordered when no other soldier rests nearby.

## Balance: two values change

The ticket asks that the two slow balance test files keep their limits, and that the owner is asked if they fail. A throwaway version of parts 1 and 2 was run against them on 2026-12-24.

| Version | Research-focused win (38:00 to 45:00) | Fixed defense: Research Center lasts 45 s or more | Casual player reaches wave 16 |
| --- | --- | --- | --- |
| Main today | 39:17 | 47.0 s | yes |
| Part 2 only | 39:17 | 47.0 s | yes |
| Parts 1 and 2 | **loses at 37:34, 92% done** | **36.8 s** | yes |
| Parts 1 and 2, Research Center health 7,000, research target 33,500 | 38:26 | 54.8 s | yes |

- **Rules tried.** A 20 second cooldown and waiting for a clear 8-cell radius each still failed both tests. Keeping 300 Scrap in reserve and calling idle workers only each still failed at least one.
- **Research Center health alone** is not enough. The research-focused player still loses with 9,000.
- **Cause.** Not proven. Making the rebuild free and idle-only won the research test at 38:25, so the Scrap and the workers it uses are a likely part of it.

**Decided by the owner on 2026-12-24:** raise `ResearchCenter.max_health` from 3,000 to 7,000 and lower `RESEARCH_TARGET_POINTS` from 35,000 to 33,500. Every test limit stays as it is. The Flame Tower, Crystal Lance and stronger-wave thresholds are percentages, so they come about 4% earlier in points.

The scripted players train no soldiers, so part 5 does not affect these numbers. The trial came before the review settled the exact order of the sweep and which unfinished Gates count, so the first commit measures again.

## Key trade-offs

- **Reusing placement for rebuilds.** A rebuilt Gate blocks its cell at full health as soon as it is paid for, exactly like a Gate the player places. A separate, weaker rebuild state would be more code and a second rule to learn.
- **A distance rule instead of formations.** It needs no group state and works across separate orders. The cost is that groups look like a loose grid.
