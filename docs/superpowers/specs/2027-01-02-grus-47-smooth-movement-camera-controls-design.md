# GRUS-47 — Smooth movement, camera and controls design

[Plane ticket GRUS-47: Smooth movement, camera and controls](https://app.plane.so/cwchanap/browse/GRUS-47/) · [Implementation plan](../plans/2027-01-02-grus-47-smooth-movement-camera-controls.md)

## Goal and scope

Make the game feel smooth and make it answer the player's hand. Nothing in the simulation changes, so match length and balance stay as they are.

| Problem today | After this PR |
| --- | --- |
| Units lurch 20 times a second, because their positions are smoothed twice. | Each unit covers the same distance in every frame. |
| Key and edge panning starts and stops dead. | The camera eases in and out. |
| One wheel notch jumps from size 27 to 36 in a single frame, towards the screen centre. | The zoom eases over about 0.3 s and keeps the point under the pointer in place. |
| A trackpad does nothing: two fingers don't pan, a pinch doesn't zoom. | Both work. |
| Dragging to select shows no box. An order shows no sign of where it landed. | A cyan box while dragging, and a short green mark for each accepted order. |
| `just run` plays the slow debug library. | `just run` plays the optimized one. |

The target look for the box and the mark is `8-movement-and-feedback.jpg` on the ticket. The straight green path in that picture belongs to GRUS-54.

**Non-goals**

- Straight paths and walking poses (GRUS-54).
- New keys, key rebinding, or a sensitivity setting.
- A trackpad row on the Controls page. That page ships with GRUS-50, which then adds the row.
- A mark or sound for a refused order. The refusal message already covers it.
- Touch screens.
- Rebuilding the controller's view list only when a view changes. The ticket asks for it, but the rebuild costs about 0.6 ms a frame and skipping it made no measurable difference to the tick frame. If a later profile does flag it, the signal should come from the bridge, which stamps the views after they are ready.

## Architecture

### 1. One place smooths movement

The bridge already works out each unit's position for every frame. Godot then smooths that result again, because `physics_interpolation` is on for the whole project. This PR turns the project setting off and leaves the bridge as the only smoother. It also sets `physics_jitter_fix` to 0, which [Godot's documentation](https://docs.godotengine.org/en/stable/classes/class_projectsettings.html#class-projectsettings-property-physics-common-physics-jitter-fix) asks for when a game does its own smoothing.

Nothing else in the game needs Godot's smoothing: buildings don't move, and effects and the camera already run per frame. The existing `reset_physics_interpolation()` calls then do nothing and are deleted.

### 2. Camera rig

A new script on the camera node, `camera_rig.gd`, owns everything about how the camera moves: speed, easing, zoom limits, keeping the view on the map, and jumping to a point. `battlefield_controller.gd` keeps the input and decides only whether the camera may move now.

| Input | Behaviour |
| --- | --- |
| Keys and screen edge | Ease to full speed and back to rest. Top speed stays at 0.9 camera heights a second. |
| Right drag, middle drag | The ground point under the pointer stays under it, with no easing. |
| Wheel | Each notch moves a target size by the current step, and the camera eases to it. Quick notches add up. The ground under the pointer stays put. |
| Two fingers | Pan like a drag of the same length on screen. |
| Pinch | Zooms at once by the gesture's factor, around the pointer. |
| Minimap click, idle worker button | Jump at once, as today. |

- **The map edge wins.** After every move the camera is kept on the map, so near an edge the point under the pointer may shift.
- **One to one means on screen.** The camera looks down at an angle, so ground distances look shorter up and down than sideways. Today's drag ignores that: a 100 px vertical drag moves the ground by only 81 px. Drags and two-finger pans now use the ground points under the start and end of the movement, which is right on both axes. Key and edge speed stay as they are.
- **One rule for when it may move.** On Start, Pause, Result and underground nothing moves, and a movement still easing stops at once. The gestures and the minimap jump obey the same check.
- **The check uses the phase of this frame.** Today the controller scrolls first and reads the new phase afterwards, so an easing camera would take one more step on the frame that pauses. The phase is now read first. Nothing left over from before the pause continues after it.
- **A minimap click underground closes that screen first** and then jumps, so the click still leads back to the city.
- **Middle drag now stops at the map edge**, like every other input. Today it can leave the map.
- **Gestures also work over HUD panels**, because Godot passes them through. The wheel over a panel still doesn't zoom. Underground keeps its own two-finger scroll.
- **The minimap only reports the clicked point.** Its own copy of the "centre on this point" math goes away, and the controller passes the point to the rig, as it does for every other HUD view.
- **The rig holds no size or position of its own at rest.** It keeps a zoom target only while a zoom is easing. A test or the benchmark that sets the camera directly is therefore never pulled back. `stop()` ends a movement first, and `is_settled()` tells when one has ended.
- **Easing is the same at any frame rate.** It uses exponential smoothing on the normal frame time, as panning does today. Players always run at normal speed. Only tests speed the game up, and there the camera settles faster without overshooting.
- **Gesture units.** In the pinned Godot 4.7, one unit of a pan gesture is a scroll step, worth about 32 px, and a pinch factor above 1 zooms in. Godot's development branch has changed the pan unit to pixels, so this one constant, and the underground scroll that uses the same event, need a look at the next engine upgrade.

### 3. Selection box

A small HUD view, `hud/drag_box.gd`, draws a 2 px `CYAN_BRIGHT` border with a light fill. It never takes mouse input. It is the first child of the city HUD, so every panel draws over it and it hides together with the city HUD. The controller drives it through the HUD facade. It appears once the drag passes the 6 px that already separates a click from a drag, so the box always shows exactly what the release will select.

The controller follows the drag in `_input`, as it already does for the right drag, because HUD panels swallow mouse movement. The box then keeps up over a panel, and releasing there still selects. One helper ends the drag on release, when the button turns out to be up, and when the phase changes, underground opens, the fixture resets or the game quits. Today a pause in the middle of a drag leaves it active.

### 4. Order mark

Two green rings on the ground, about two cells wide, that shrink and fade in about 0.6 s of real time. It is a new effect in `combat_fx.gd`, which already owns short ground effects and clears them on reset. No image asset is needed.

| Order | Where the mark lands |
| --- | --- |
| Move, attack-move | The point clicked |
| Attack, gather, resume a building site | The target |
| Rally point | No mark, because it has its own flag |

**The mark waits for the answer.** An order is checked on the next simulation tick, so the controller can't know at the click whether it was accepted. Each order from the table's first two rows therefore carries its spot into the bridge's queue. When the tick applies an order and at least one unit obeys, the bridge puts that spot on a short list. The controller empties the list once per frame and draws a mark for each spot, at most one tick (0.05 s) after the click. If some units were refused, the mark still shows. If all were, it doesn't. A reset clears the list with the other staged effects.

This is the pattern combat effects already use. Several orders in one tick each keep their own result, and the controller has nothing to remember.

The existing command feedback can't carry this. It is one slot that every command, reset and later path failure overwrites, so a Train click or a Stop in the same tick could hide a mark or confirm a refused order.

### 5. Optimized build for play

`just run` builds with `--release` and copies that library. Tests and CI keep the debug build, which is quicker to compile.

## What the trial showed

Measured on 2027-01-02 with a throwaway version of this design on main `0c8226c`, in the cloud (4 CPUs, no graphics card).

| Check | Main | Trial |
| --- | --- | --- |
| Distance a walking unit covers per frame, fixed 60 fps, 1080p | 6.67, 1.33, 4.00 px, repeating | 4.00 px in every frame |
| One wheel notch, 27 to 36 | 1 frame | 20 frames |
| Shift of the ground point under the pointer, away from the edge | Zoom ignores the pointer | 0.0000 cells in and out |
| Frames from an accepted order to its mark | No mark | 3 |
| Marks after a refused order | No mark | 0 |
| Median tick frame, 200 units, library from `just run` | 28.9 ms (debug) | 9.5 ms (release) |

- All eight Godot smokes passed with the trial, after the tests learned to wait for the camera to settle.
- The trial differs from this design in three ways. It read the order's answer from the shared command feedback, it still used the same drag scale on both axes, and it skipped idle list rebuilds, which this design leaves out.
- Nearly all of the tick-frame gain comes from the release build. Main built with `--release` also measured 9.5 ms.
- After the first build, which took 2 min 39 s, a release rebuild took 5 to 10 s, against about 3 s for debug.
- The trial sent made-up gesture events. It did not use a real trackpad. Godot sends gestures on macOS. On Linux with X11, two fingers arrive as wheel notches and therefore zoom.

## Key trade-offs

- **Smoothing off for the project, not only for units.** Turning it off on the unit view alone gives the same even steps, but keeps two systems and about 35 reset calls that only exist to work around the second one.
- **The mark waits for the simulation.** Drawing it at the click would be up to 0.05 s faster, but it would also confirm orders that are then refused.
- **A camera rig rather than more controller code.** The controller is already over 2,000 lines, and the later tickets in this series add to it. The camera is a clean part to move out while its behaviour changes anyway.
- **Every rebuild for `just run` takes a few seconds longer.** In return, play shows the real speed of the game.
