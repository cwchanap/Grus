# GRUS-47 — Smooth movement, camera and controls plan

[Plane ticket GRUS-47](https://app.plane.so/cwchanap/browse/GRUS-47/) · [Design spec](../specs/2027-01-02-grus-47-smooth-movement-camera-controls-design.md)

One PR covers the whole ticket. It touches the Godot presentation layer, one short list in the bridge, the run recipe and the tests. `grus-sim` does not change.

## Before the first change

- [ ] Add the tick-frame number to the benchmark scene (section F). Then record "before" with main's code and the library that `just run` builds there, on the machine that will also measure "after".

## A. Movement

- [ ] Turn off project-wide physics interpolation and set the jitter fix to 0.
- [ ] Delete the `reset_physics_interpolation()` calls in scripts and smokes.

## B. Camera rig

- [ ] Move camera speed, zoom, map limits and focus from the controller into `camera_rig.gd`.
- [ ] Add easing for keys, screen edge and wheel, with the zoom anchored to the pointer. Drags and two-finger pans follow the ground under the pointer on both axes.
- [ ] Add the two trackpad gestures, behind the same "may the camera move" check as all other camera input.
- [ ] Read the current phase before moving the camera in a frame. Stop all movement at once when the check turns false, and keep nothing for later.
- [ ] Send the idle worker button through the rig. The minimap only reports the clicked point to the controller, and its own math goes. The controller closes the underground screen before it jumps.
- [ ] Leave the camera alone while nothing is easing, so the benchmark and tests can still set it directly. Give them a way to stop a movement and to ask whether it has ended.
- [ ] Update every test that relies on the old camera in this same step, so that the branch never breaks:
  - the shared "camera settled" helper, which would otherwise pass at once in the middle of an ease
  - the WASD leg in the combat smoke, which reads the controller's constants and measures speed over four frames
  - the wheel checks in the main smoke and the shared helpers, which expect the new size in the next frame
  - the framing restore in the economy smoke, which assumes the same drag scale on both axes and should work from the projected ground point instead

## C. Selection box

- [ ] Add the box view as the first child of the city HUD and drive it through the HUD facade.
- [ ] Follow the left drag in `_input`, as the right drag does, and end it with one helper on release, a lost button, phase change, underground, reset and quit.

## D. Order mark

- [ ] Let move, attack-move, attack, gather and resume carry their spot through the bridge's queue, and list the spots that at least one unit accepted. A reset clears the list. Rust tests cover:
  - accepted, partly refused and fully refused orders
  - two orders in one tick with different spots, both accepted and one refused
  - a Stop, a Train or a path failure in the same tick, which changes nothing
  - a second read, which is empty
- [ ] Add the ring effect to `combat_fx.gd`.
- [ ] Empty the list once per frame in the controller and draw a mark for each spot.

## E. Play build

- [ ] Switch `just run` to the release library.

## F. Tests

- [ ] New scene `motion_smoke_test.tscn`, run with `--fixed-fps 60`. It fails if the clock is not fixed. It covers even steps, the zoom anchor, easing in and out, diagonal drags, both gestures, and no camera movement on Start, Pause, Result and underground.
- [ ] New leg in `smoke_test.tscn` for the box and the mark, with real mouse input: a drag below the threshold, a drag that selects, an accepted order and a refused one.
- [ ] `benchmark_200.tscn` also reports the median of frames in which the simulation ticked. Its current number covers all frames and hides them.
- [ ] Add the new scene to CI, with `--fixed-fps 60` both in its own step and in the crash-diagnostics loop. Raise an existing time limit only if a measured run comes close to it: in the trial the combat smoke took 91 s in the cloud, and its CI limit is 90 s.

## G. Docs

- [ ] `CLAUDE.md` (`AGENTS.md` links to it): the smoothing rule (project interpolation stays off, the bridge is the only writer), the camera rig, the list of accepted order spots, the release build, and the ninth smoke.
- [ ] `README.md`: trackpad and zoom in Controls, the build steps, the smoke list and the new benchmark numbers.

No new player-facing text is planned. If a text is added after all, it needs English, Japanese and Traditional Chinese in this PR. If GRUS-50 has merged first, also add the trackpad row to its Controls page, in all three languages.

## E2E acceptance criteria (MCP)

An agent runs every check with its own tools, on one platform. Each one must pass on the final commit.

**Movement**

- [ ] In `motion_smoke_test.tscn` at a fixed 60 fps, a unit walking in a straight line covers the same distance in every frame, within 5%. The same check fails when project-wide interpolation is switched back on.

**Camera**

- [ ] One wheel notch reaches its target size over several frames, and never in one. Away from the map edge, the ground point under the pointer moves less than 0.05 cells, both in and out.
- [ ] A held pan key speeds up, reaches today's top speed, and comes to rest after release. The camera never leaves the map, including with a middle drag.
- [ ] Away from the map edge, the ground point under the pointer at the start of a diagonal drag is still under it at the end, within 1 px on both axes.
- [ ] A simulated two-finger pan moves the camera the right way and by the right distance on both axes, in Godot 4.7's units. A simulated pinch with a factor above 1 zooms in around the pointer.
- [ ] On Start, Pause, Result and underground, neither keys, wheel nor gestures move or zoom the camera. With a pan or zoom still easing, position and size taken just before the pause are unchanged on the first paused frame, and again after resuming with no input.
- [ ] A minimap click underground returns to the city at the clicked cell.

**Box and mark**

- [ ] The new leg in `smoke_test.tscn` passes with real mouse events. The box shows only past the drag threshold, matches the units that get selected, and is gone after release. It keeps following the pointer over a HUD panel, where the release still selects. Pausing during a drag removes it and ends the drag. An accepted move, attack and gather each leave one mark that fades. A refused order leaves none, even with a Stop in the same tick.
- [ ] Visual parity: screenshots of a drag in progress and of a fresh order mark, at 1280×720 and 1920×1080, are compared with `8-movement-and-feedback.jpg` from the ticket. Colour, line weight, fill and ring size match, and the HUD stays above the box. The straight path in the mockup is not part of this check.

**Speed**

- [ ] In `benchmark_200.tscn` with the library from `just run`, the median tick frame is under 16.7 ms. The PR text shows before and after from the same machine.

**Whole game**

- [ ] `just run` starts the game with the release library and reaches the Start screen without errors.
- [ ] All eight existing Godot smokes and the new one pass. CI on a pull request skips the smokes, so run them by hand or start the CI workflow on the branch.
- [ ] `cargo fmt`, both clippy runs, `cargo test --workspace --locked`, the serialized e2e-feature unit tests and the 90% coverage gate pass.

## Before marking the PR ready

This is a quick look by the owner, not an acceptance criterion, because no agent can use a real trackpad. Play on the Mac and check that two fingers pan the right way at a comfortable speed, and that a pinch zooms the right way around the pointer. If the speed is off, one constant in the camera rig changes it.

## Evidence

Put the screenshots in the GRUS-47 folder on the shared Google Drive and link them on the Plane ticket. Don't commit them to Git.
