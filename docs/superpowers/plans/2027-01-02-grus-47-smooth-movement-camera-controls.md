# GRUS-47 — Smooth movement, camera and controls plan

[Plane ticket GRUS-47](https://app.plane.so/cwchanap/browse/GRUS-47/) · [Design spec](../specs/2027-01-02-grus-47-smooth-movement-camera-controls-design.md)

One PR covers the whole ticket. It touches the Godot presentation layer, one number in the bridge, the run recipe and the tests. `grus-sim` does not change.

## Before the first change

- [ ] Add the tick-frame number to the benchmark scene (section G). Then record "before" with main's code and the library that `just run` builds there, on the machine that will also measure "after".

## A. Movement

- [ ] Turn off project-wide physics interpolation and set the jitter fix to 0.
- [ ] Delete the `reset_physics_interpolation()` calls in scripts and smokes.

## B. Camera rig

- [ ] Move camera speed, zoom, map limits and focus from the controller into `camera_rig.gd`.
- [ ] Add easing for keys, screen edge and wheel, with the zoom anchored to the pointer. Drags stay one to one.
- [ ] Add the two trackpad gestures, behind the same "may the camera move" check as all other camera input.
- [ ] Stop all camera movement at once when that check turns false.
- [ ] Send the minimap click and the idle worker button through the rig, and remove the minimap's own math.

## C. Selection box

- [ ] Add the box view to the HUD, below the other panels, and drive it from the existing drag state.
- [ ] Clear it on release, phase change, underground and reset.

## D. Order mark

- [ ] Add the number of units that obeyed to the bridge's command feedback, with Rust tests for accepted, partly refused and fully refused orders, and for a later path failure leaving it alone.
- [ ] Add the ring effect to `combat_fx.gd`.
- [ ] Draw it from the controller when the answer arrives. A reset forgets a waiting mark.

## E. View list

- [ ] Add the shared change counter to unit and building views, and rebuild the controller's list only when it changes or after a reset.

## F. Play build

- [ ] Switch `just run` to the release library.

## G. Tests

- [ ] New scene `motion_smoke_test.tscn`, run with `--fixed-fps 60`. It fails if the clock is not fixed. It covers even steps, the zoom anchor, easing in and out, both gestures, and no camera movement on Start, Pause, Result and underground.
- [ ] New leg in `smoke_test.tscn` for the box and the mark, with real mouse input: a drag below the threshold, a drag that selects, an accepted order and a refused one.
- [ ] `benchmark_200.tscn` also reports the median of frames in which the simulation ticked. Its current number covers all frames and hides them.
- [ ] Shared smoke helpers wait for the camera to settle after a zoom or a held key, instead of expecting the result in the next frame.
- [ ] Add the new scene to CI. Raise an existing time limit only if a measured run comes close to it: in the trial the combat smoke took 91 s in the cloud, and its CI limit is 90 s.

## H. Docs

- [ ] `CLAUDE.md` (`AGENTS.md` links to it): the smoothing rule (project interpolation stays off, the bridge is the only writer), the camera rig, the new bridge number, the release build, and the ninth smoke.
- [ ] `README.md`: trackpad and zoom in Controls, the build steps, the smoke list and the new benchmark numbers.

No new player-facing text is planned. If a text is added after all, it needs English, Japanese and Traditional Chinese in this PR. If GRUS-50 has merged first, also add the trackpad row to its Controls page, in all three languages.

## E2E acceptance criteria (MCP)

An agent runs every check with its own tools, on one platform. Each one must pass on the final commit.

**Movement**

- [ ] In `motion_smoke_test.tscn` at a fixed 60 fps, a unit walking in a straight line covers the same distance in every frame, within 5%. The same check fails when project-wide interpolation is switched back on.

**Camera**

- [ ] One wheel notch reaches its target size over several frames, and never in one. Away from the map edge, the ground point under the pointer moves less than 0.05 cells, both in and out.
- [ ] A held pan key speeds up, reaches today's top speed, and comes to rest after release. The camera never leaves the map, including with a middle drag.
- [ ] A simulated two-finger pan moves the camera, and a simulated pinch zooms it around the pointer.
- [ ] On Start, Pause, Result and underground, neither keys, wheel nor gestures move or zoom the camera. Pausing during a pan or zoom stops it at once.

**Box and mark**

- [ ] The new leg in `smoke_test.tscn` passes with real mouse events. The box shows only past the drag threshold, matches the units that get selected, and is gone after release. An accepted move, attack and gather each leave one mark that fades. A refused order leaves none.
- [ ] Visual parity: screenshots of a drag in progress and of a fresh order mark, at 1280×720 and 1920×1080, are compared with `8-movement-and-feedback.jpg` from the ticket. Colour, line weight, fill and ring size match, and the HUD stays above the box. The straight path in the mockup is not part of this check.

**Speed**

- [ ] In `benchmark_200.tscn` with the library from `just run`, the median tick frame is under 16.7 ms. The PR text shows before and after from the same machine.
- [ ] While nothing spawns, dies or gets built, the controller does not rebuild its view list.

**Whole game**

- [ ] `just run` starts the game with the release library and reaches the Start screen without errors.
- [ ] All eight existing Godot smokes and the new one pass. CI on a pull request skips the smokes, so run them by hand or start the CI workflow on the branch.
- [ ] `cargo fmt`, both clippy runs, `cargo test --workspace --locked`, the serialized e2e-feature unit tests and the 90% coverage gate pass.

Put the screenshots in the GRUS-47 folder on the shared Google Drive and link them on the Plane ticket. Don't commit them to Git.
