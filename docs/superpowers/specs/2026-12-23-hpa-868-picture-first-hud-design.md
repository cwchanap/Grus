# HPA-868: Picture-first HUD

The player reads the game from pictures instead of text. Presentation only: no
rule, cost or balance change. One PR.

The approved mockups are the visual contract. They are attached to HPA-868
(`all_boards.html` holds all 15 boards) and are drawn on the game's own
1280×720 canvas, so their coordinates are HUD coordinates.

## Decisions

- **Names only on hover.** No name, sentence or label sits permanently on the
  in-match screen except numbers, key caps and the status pill for refusals.
  Every icon has a translated hover name, which is also its `accessibility_name`.
- **Red** means "you can't afford it" or "the order was refused". Defense cards
  are blue, City cards are brown. The quit and cancel icons and the enemy frame
  are red in the mockups and stay so.
- **Refusals.** Missing resources show as resource picture + `−N` for each short
  resource, a full population as picture + `30/30`. Every other reason keeps its
  sentence. Accepted orders, armed orders and placement say nothing in words:
  the glowing button, the ghost and the mouse pill say it.
- **Underground is a screen,** not a drawer. The game keeps running. Opening it
  cancels placement and any armed order. While it is open the camera, control
  groups, Q/E and every city order are off. Tab or Esc returns. A minimap click
  returns to the city at that spot.
- **Tab does nothing outside Playing.** Start, Pause and Result own the whole
  screen now. Pausing from the underground lays Pause over it.
- **Esc order:** confirmation → resume from pause → close underground → cancel
  placement → disarm order → back from a build tab to the training cards → pause.
- **Pause:** resume, restart, quit. Restart and quit ask with a check and a
  cross; Esc is the cross. Restart lands on Start. Result asks nothing.
- **Orders that fit:** workers get Gather and Stop, soldiers Attack-move and
  Stop, a mix gets all three, a producer gets Rally. Move and Cancel buttons are
  gone: right-click moves, right-click or Esc cancels.
- **Build tray:** City and Defense tabs, City first. The last tab is remembered.
  A selected producer shows its training cards instead, with City and Defense as
  round buttons beside them. Pressing one opens that tab; pressing the open tab
  again or Esc returns to the training cards.
- **Enemy selection** is new: a left click on a visible alien that hits no
  friendly unit or building shows it with a red frame and no orders.
- `Range N` in the world is gone; the ring and the hover card say it.

## Architecture

The controller (`battlefield_controller.gd`) stays the only owner of selection,
session and commands. It reads each snapshot once per frame and hands it to
views. Views never call the bridge for live data and never issue commands; they
emit signals or expose Buttons.

`frostline_hud.gd` (1,400 lines, one flat scene) is replaced by small views,
each its own scene in `godot/scenes/hud/` with its script in
`godot/scripts/hud/`:

| View | Owns |
| -- | -- |
| `top_bar` | resources, population, furnace gauge, research track with Analyze and the Research Center ring, wave medallion with arrows and next wave, pause button |
| `bottom_bar` | minimap frame, underground and idle buttons, alien count, portraits, task pictures, site, queue, orders, enemy facts |
| `build_tray` | tabs, build cards, training cards |
| `hover_card` | the one rich hover card (name + picture + numbers) |
| `refusal_toast` | the refusal picture or sentence |
| `underground_cutaway` | the full-screen underground (replaces `underground_drawer.gd`) |
| `session_screens` | Start, Pause with controls, Victory, Defeat, confirmation, language button |

`frostline_hud.gd` stays on the `HUD` CanvasLayer as a thin facade that forwards
the controller's per-frame data. Shared widgets live in `godot/scripts/hud/`:

| Widget | Use |
| -- | -- |
| `round_button.gd` (`Button`) | medallion: frame art, icon, colour family, optional progress ring, count badge, key cap, glow, greyed state |
| `picture_card.gd` (`Button`) | build, training and room cards: art, costs, state normal / selected / unaffordable / locked with badge, counter picture |
| `chip.gd` | icon + number pill, normal / refused / cold / amber |
| `key_cap.gd` | keyboard key |
| `ring.gd` | progress ring (replaces `wave_ring.gd`) |
| `hud_style.gd` | the mockups' colours, gradients and StyleBoxes, one place |

Static catalogue facts are read once at `_ready`. Text built in code is rebuilt
on `NOTIFICATION_TRANSLATION_CHANGED`.

## Bridge data

Three additions, all computed in Rust:

- `wave_snapshot().next_roster`: `[{kind, count}]`, weakest first, only kinds
  that come. It uses the same function as the launch, so it includes the late
  research boost and the live-alien cap and equals what would spawn now.
- `unit_stats_snapshot(unit_id)`: `{kind, team_id, health, max_health, damage}`
  for one visible unit, empty otherwise. Read per unit, because crowded late
  waves raise health per spawn.
- Room output as `output: {kind, amount}` on `catalogue_snapshot().underground.
  rooms[*]` (at the room's first level) and on each `underground_snapshot()`
  slot (at its real level, also while building). `kind` is one of `Population`,
  `Food`, `Scrap`, `Coal`, `Heat`, `Research`. The finished English strings
  `effect`/`benefit` and their messages are removed.

## Underground screen

Sky, surface strip and top bar are fixed. Below the surface line (y 222) one
scroll area holds the shaft with level numbers, one row of four rooms per level
and the dig row, 121 px per row. Three levels plus the dig row fit exactly;
deeper cities scroll with the wheel and open at the bottom. Room cards (right),
minimap and the city button (left) do not scroll. An armed room lights every slot
it can use with a plus; a room that is too shallow shows its level on the card.

## Tests

- Rust: the preview equals the launched wave at normal, boosted and capped
  points; unit stats of scaled and fog-hidden aliens; room output per kind and
  Tap level.
- Smokes drive the new layout through real input. Old assertions about removed
  text and tile geometry are deleted, not ported. New ones: every icon button has
  a hover name; hover card content; next wave arrows and faces; refusal pictures;
  nine levels reachable by scrolling; no camera or orders while underground;
  minimap return; Pause confirmation and Esc; restart from Pause gives a clean
  match.
- `i18n_smoke_test` walks every new screen in three languages at 1280×720 and,
  with a renderer, saves 1080p screenshots for the PR.

## Not included

Sounds, balance, the story intro, a settings screen.
