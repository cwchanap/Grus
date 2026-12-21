extends Node

## HPA-448 end-to-end economy smoke. Drives the real controller/UI paths —
## selection, contextual right-clicks, build buttons with the placement
## preview, production buttons, rally points, and idle-worker navigation —
## through a solvent script that stockpiles, builds, and trains one of each
## combat unit on the single Barracks producer. GrusBridge snapshots are used
## for assertions only; every gameplay write rides the UI.

## The 1280x720 CI default; an opt-in capture run may request native pixels
## through GRUS_CAPTURE_SIZE (see `_journey_viewport_size`).
const TEST_VIEWPORT_SIZE := Vector2i(1280, 720)

## RejectReason discriminant values (declaration order in
## crates/grus-sim/src/commands.rs); the bridge reports "no rejection" as -1.
const REJECT_OCCUPIED := 10
const REJECT_INSUFFICIENT := 8

## Authored fixture source ids (crates/grus-sim/src/fixture.rs).
const RATIONS_ID := 1
const SALVAGE_ID := 3
const COAL_ID := 6
## Northwest expansion salvage used for the Depot delivery proof.
const FAR_SALVAGE_ID := 14

## Solvency targets before any spending: deposit-driven, so reaching them
## proves real gather cycles (starts are 200 Food / 300 Scrap / 150 Coal).
const TARGET_SCRAP := 400
const TARGET_FOOD := 320
const TARGET_COAL := 160

## Post-reset heat leg solvency: the Barracks/Wall/Gate pre-spend (160)
## during the funding leg leaves Bunkhouse 50 + Depot 75 + Gun Turret 100 +
## Coal Furnace 80 + the 40-Scrap Rifleman queue = 345 to cover, so the
## reset's 300 starting Scrap forces at least 205 extra Scrap through real
## gather cycles before the remaining placements (the funding wait runs
## after the defense pre-charges). The Turret's 20 Coal comes out of the
## untouched 150 stockpile, leaving fuel for the Furnace burn proof.
const HEAT_FUNDING_SCRAP := 345

## Runtime-computed layout anchors (HPA-1351): one value per semantic
## target, derived in _compute_layout_anchors from the bridge's static
## layout snapshot — the Research Center footprint center plus the
## authored offsets that preserve the original 128x96 relative positions —
## so every caller and expected check shares the same cell at any map
## size. The Barracks slot and the Occupied probe cell still come from the
## live Research Center view at run time (SmokeHelpers).
var _bunkhouse_anchor := Vector2i(-1, -1)
var _depot_anchor := Vector2i(-1, -1)
## Open ground west of the city; workers parked here stay well outside the
## 20 px unit-priority click radius of every building origin.
var _staging_cell := Vector2i(-1, -1)
## Research Center rally cell for the rally-point proof.
var _rally_cell := Vector2i(-1, -1)
## Real-click deselection candidates: open cells clear of every pick.
var _deselect_cells: Array[Vector2i] = []
## Selection is a real click whose projected point goes stale while the
## click's confirm reads wait at 20x. Each attempt re-projects from the
## live view; the attempt count is a small fixed bound, not an extended
## timeout.
const STAGING_SELECT_ATTEMPTS := 4
## Far outside the controller's 20 px pick radius: an injected miss cannot
## accidentally select the intended unit.
const STAGING_MISS_OFFSET := Vector2(120.0, 0.0)

const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const UnitView := preload("res://scripts/unit_view.gd")

func _visible_text(control: Control) -> String:
	if control is RichTextLabel:
		return (control as RichTextLabel).get_parsed_text()
	return str(control.get("text"))

func _rich_text_has_icon(control: Control, resource_path: String) -> bool:
	return control is RichTextLabel and (control as RichTextLabel).text.contains(resource_path)

var _camera: Camera3D
## HPA-1198: set once any real Worker view reports the Rust-pushed working
## state (gathering or constructing), sampled every rendered frame.
var _saw_worker_working := false
var _saw_worker_swing := false
## The authored opening framing, captured at boot so the HPA-698 clearance
## probes prove they ran on the default view (no earlier zoom or pan).
var _authored_camera_transform := Transform3D()
var _authored_camera_size := 0.0
var _start_ms := 0
var _building_ids := {}
## Test-only failure injection for the staging interaction. Production paths
## never set these; the smoke still sends every click/key through real input.
var _staging_click_miss_remaining := 0
var _staging_click_miss_all := false
var _staging_miss_selection_cleared := false
var _staging_vanish_probe := false
var _staging_reject_interleave_remaining := 0
## Framing restore state for _world_click_screen_visible's real minimap
## jumps: the pre-jump view center and transform and whether a jump is
## outstanding.
var _view_jumped := false
var _view_jump_home := Vector2.ZERO
var _view_jump_saved := Transform3D()

## Fills the runtime layout anchors once per run: the snapshot's
## research_center_x/y is the footprint center in world units, which on the
## integer lattice doubles as the core cell the authored offsets were
## measured from. Bunkhouse (+2,+4), Depot (-24,-28), staging (-59,-1),
## rally (-44,+10) and the five deselection offsets all reproduce the
## original 128x96 cells exactly.
func _compute_layout_anchors() -> void:
	var rc := Vector2i(int(SmokeHelpers.research_center().x),
		int(SmokeHelpers.research_center().y))
	_bunkhouse_anchor = rc + Vector2i(2, 4)
	_depot_anchor = rc + Vector2i(-24, -28)
	_staging_cell = rc + Vector2i(-59, -1)
	_rally_cell = rc + Vector2i(-44, 10)
	_deselect_cells = [
		rc + Vector2i(-24, -42), rc + Vector2i(-58, -42),
		rc + Vector2i(-24, -1), rc + Vector2i(-59, -1),
		rc + Vector2i(-34, 10),
	]

func _ready() -> void:
	call_deferred("_run")

func _fail(message: String) -> void:
	push_error(message)
	# Best-effort restore on failure exits too; the process quits either way.
	GrusBridge.set_sim_speed(1.0)
	get_tree().quit(1)

## The pre-wave economy journey is authored against the 300 simulated-second
## wave preparation, and every wait budget is authored in simulated
## seconds. On a real renderer, input-dispatch and view-sync waits burn
## match time at 20x (each awaited frame ≈ 4 match-seconds under llvmpipe),
## which is how the click-heavy legs overran the preparation boundary while
## every assertion stayed green headless — so the windowed march rides 1x
## and keeps every budget exact (the premise legs already do this on every
## host). Headless CI keeps the 20x march.
func _march_speed() -> float:
	return 1.0 if DisplayServer.get_name() != "headless" else 20.0

func _gather_wait_details(elapsed_seconds: float) -> String:
	var economy: Dictionary = GrusBridge.economy_snapshot()
	var session: Dictionary = GrusBridge.session_snapshot()
	var wave: Dictionary = GrusBridge.wave_snapshot()
	var idle_ids: PackedInt32Array = economy.get("idle_worker_ids", PackedInt32Array())
	var worker_states := PackedStringArray()
	for worker_id in [1, 2, 3, 4]:
		var worker := _unit_view(worker_id)
		if worker == null:
			worker_states.append("%d:missing" % worker_id)
			continue
		var activity := "idle" if idle_ids.has(worker_id) else "ordered"
		worker_states.append("%d:%s@(%.1f,%.1f)" % [
			worker_id, activity, worker.global_position.x, worker.global_position.z])
	var summary := "elapsed=%.1fs stockpile=%d/%d/%d/%d phase=%s wave=%s countdown=%s workers=[%s] command_revision=%d feedback=%s" % [
		elapsed_seconds, int(economy.get("food", -1)), int(economy.get("scrap", -1)),
		int(economy.get("coal", -1)), int(economy.get("crystals", -1)),
		str(session.get("phase", "unknown")), str(wave.get("wave", "unknown")),
		str(wave.get("seconds_remaining", "unknown")), ",".join(worker_states),
		GrusBridge.command_feedback_revision(), GrusBridge.command_feedback()]
	return summary

## One input event through Viewport.push_input: the same Window->Viewport
## GUI/_input/_unhandled_input routing a real OS event takes, dispatched
## synchronously — when this returns, every handler has already run, so
## selection, orders and UI state are final and safe to read. This is the
## only dispatch guarantee Godot 4.7 offers: Input.parse_input_event only
## buffers (Input.flush_buffered_events does not flush to the viewport),
## and physics_frame signals batch several steps inside one rendered
## frame, so neither is a dispatch boundary. Input singleton button/key
## state is unaffected — every helper here sends press+release pairs whose
## net state is identical either way.
func _push_input(event: InputEvent) -> void:
	get_tree().root.push_input(event)

func _mouse_click(position: Vector2, button: int) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = position
	press.pressed = true
	_push_input(press)

	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = position
	release.pressed = false
	_push_input(release)

func _mouse_motion(position: Vector2) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = position
	_push_input(motion)

func _key_tap(keycode: int) -> void:
	var press := InputEventKey.new()
	press.keycode = keycode
	press.physical_keycode = keycode
	press.pressed = true
	_push_input(press)

	var release := InputEventKey.new()
	release.keycode = keycode
	release.physical_keycode = keycode
	release.pressed = false
	_push_input(release)

## Buffered-input speed. The construction journey halves it on slow
## renderers so the site's build window outlasts the click machinery; every
## other leg leaves it at 1x.
var _input_speed := 1.0

## Buffered input awaits burn match time at the active march speed: under
## the windowed renderer every awaited frame advances ~4 simulated seconds
## at 20x, which is how the click-heavy legs overran the 300 s wave
## preparation while every scripted wait stayed green. Real clicks, taps
## and tile presses therefore ride `_input_speed` (1x by default; each
## awaited frame then advances ~0.2 s) and restore the caller's march
## speed; long waits keep the march unchanged. Returns the march speed the
## caller must hand back.
func _slow_for_input() -> float:
	var march := Engine.time_scale
	if not is_equal_approx(march, _input_speed) and not GrusBridge.set_sim_speed(_input_speed):
		_fail("could not slow the sim for an input await")
	return march

func _restore_march(march: float) -> void:
	if not is_equal_approx(Engine.time_scale, march) \
			and not GrusBridge.set_sim_speed(march):
		_fail("could not restore the march speed after an input await")

## Waits whose condition is pushed by a rendered frame (view-state/model
## swaps, capture frames) must not poll at 20x under the windowed renderer:
## each awaited frame burns ~4 match-seconds there. The condition itself is
## unchanged; only the march speed during the wait drops to the input speed
## (1x outside the construction journey).
func _wait_until_at_1x(condition: Callable, timeout_s: float, message: String,
		details := Callable()) -> bool:
	var march := _slow_for_input()
	var ok := await _wait_until(condition, timeout_s, message, details)
	_restore_march(march)
	return ok

## A capture frame awaits one rendered frame; at 20x under the windowed
## renderer that is ~4 match-seconds of the wave-preparation budget.
func _capture_at_1x(file_name: String) -> String:
	var march := _slow_for_input()
	var error := await SmokeHelpers.capture_frame(get_tree(), file_name)
	_restore_march(march)
	return error

## The journey's content/window size: the 1280x720 CI baseline unless this is
## an opt-in capture run that also asks for native pixels with
## GRUS_CAPTURE_SIZE="1920x1080". The capture helper reads the root viewport,
## so an accepted size must be the real rendered content, never an upscale.
func _journey_viewport_size() -> Vector2i:
	var requested := OS.get_environment("GRUS_CAPTURE_SIZE")
	if requested.is_empty() or not SmokeHelpers.capture_enabled():
		return TEST_VIEWPORT_SIZE
	var parts := requested.split("x")
	if parts.size() == 2 and parts[0].is_valid_int() and parts[1].is_valid_int():
		var size := Vector2i(parts[0].to_int(), parts[1].to_int())
		if size.x > 0 and size.y > 0:
			return size
	_fail("GRUS_CAPTURE_SIZE must be a positive WxH size, got \"%s\"" % requested)
	return Vector2i.ZERO

func _click_view(view: Node3D, button: int, fog_settle := false) -> void:
	var march := _slow_for_input()
	_mouse_click(_camera.unproject_position(view.global_position), button)
	# _mouse_click dispatches synchronously; the process frames only sync
	# the view/selection state the click produced.
	await get_tree().process_frame
	await get_tree().process_frame
	# Extra frame only for fog-gated targets whose view was recently
	# revealed; plain clicks keep the original single-frame settle.
	if fog_settle:
		await get_tree().process_frame
	_restore_march(march)

func _click_world(point: Vector2, button: int) -> void:
	var march := _slow_for_input()
	_mouse_click(_camera.unproject_position(Vector3(point.x + 0.25, 0.0, point.y + 0.25)), button)
	# _mouse_click dispatches synchronously; the process frames only sync
	# the view/selection state the click produced.
	await get_tree().process_frame
	await get_tree().process_frame
	_restore_march(march)

## The world point under the camera's view axis at ground level — the cell
## a minimap recenter restores when a leg's framing must return to where it
## was. Same forward-ray math the minimap's own jump uses.
func _viewed_ground_point() -> Vector2:
	var forward := -_camera.global_transform.basis.z.normalized()
	var hit := _camera.global_position + forward * (-_camera.global_position.y / forward.y)
	return Vector2(hit.x, hit.z)

## Ensures `cell`'s `in_cell_offset` world point projects to an open
## clickable view — in front of the camera, inside the viewport and clear
## of every HUD surface — recentring through the real minimap jump when it
## does not, then returns the screen point to dispatch or Vector2.INF.
## A jump records the pre-jump view center in _view_jump_home so
## _restore_view_framing can return the authored framing through the same
## real route; no jump leaves _view_jumped false and the restore a no-op.
func _world_click_screen_visible(cell: Vector2, in_cell_offset := 0.25) -> Vector2:
	# Defensive settle before measuring or jumping: every smoke helper now
	# dispatches synchronously through push_input, but any residual buffered
	# input (engine-internal or a future parse_input_event use) must land
	# under the current framing — a stale press arriving after the recenter
	# would project onto different world ground and silently deselect.
	await get_tree().process_frame
	await get_tree().physics_frame
	await get_tree().process_frame
	var world := Vector3(cell.x + in_cell_offset, 0.0, cell.y + in_cell_offset)
	var hud := get_node("Main/HUD")
	if SmokeHelpers.default_view_clearance(_camera, hud, world) >= 0.0:
		return _camera.unproject_position(world)
	_view_jump_home = _viewed_ground_point()
	_view_jump_saved = _camera.global_transform
	var minimap := hud.get_node("Minimap") as Control
	SmokeHelpers.push_mouse_click(get_tree(),
		minimap.call("cell_to_global", Vector2(world.x, world.z)), MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), _camera):
		return Vector2.INF
	if SmokeHelpers.default_view_clearance(_camera, hud, world) < 0.0:
		return Vector2.INF
	_view_jumped = true
	return _camera.unproject_position(world)

## Returns the camera to the framing recorded before the last
## _world_click_screen_visible jump, through real input only: the minimap
## click brings the view center back to the saved cell, then right-drag
## pans — the controller's `_input`-stage gesture, which still runs while
## a placement is armed — trim the sub-cell residual the cell snap leaves
## behind. `pointer_pos` is the verified world-clear screen point the
## click used, reused as each drag's press position so the press reaches
## `_unhandled_input`. The loop repeats until the rendered transform
## matches the saved one; false on settle failure or a restore that never
## converges — callers fail rather than continue on unverified framing.
func _restore_view_framing(pointer_pos: Vector2) -> bool:
	if not _view_jumped:
		return true
	_view_jumped = false
	var minimap := get_node("Main/HUD/Minimap") as Control
	SmokeHelpers.push_mouse_click(get_tree(),
		minimap.call("cell_to_global", _view_jump_home), MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), _camera):
		return false
	for _attempt in 4:
		if _camera.global_transform.is_equal_approx(_view_jump_saved):
			return true
		var residual := _view_jump_home - _viewed_ground_point()
		if residual.length() < 0.0001:
			break
		var world_per_pixel := _camera.size \
			/ maxf(get_viewport().get_visible_rect().size.y, 1.0)
		_pan_pointer_pixels(Vector2(-residual.x / world_per_pixel,
			-residual.y / world_per_pixel), pointer_pos)
		if not await SmokeHelpers.camera_settled(get_tree(), _camera):
			return false
	return _camera.global_transform.is_equal_approx(_view_jump_saved)

## Real right-drags whose pointer deltas sum to `delta` pixels of travel.
## The controller latches a drag only past DRAG_THRESHOLD, so each leg is
## padded past it along the net direction and cancelled by an equal
## opposite leg — both latch as pure pans and the paired releases can
## never dispatch the press-time scan as a command.
func _pan_pointer_pixels(delta: Vector2, press_pos: Vector2) -> void:
	if delta == Vector2.ZERO:
		return
	var axis := delta.normalized()
	_right_drag_pan(press_pos, delta + axis * 8.0)
	_right_drag_pan(press_pos, -axis * 8.0)

## One press-motion-release right drag. The release lands on the press
## point — inside the drag threshold — so only the latched-pan path (never
## the click dispatch) can consume it; the gesture state clears normally.
func _right_drag_pan(press_pos: Vector2, pointer_delta: Vector2) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_RIGHT
	press.position = press_pos
	press.pressed = true
	_push_input(press)
	var motion := InputEventMouseMotion.new()
	motion.position = press_pos + pointer_delta
	motion.relative = pointer_delta
	motion.button_mask = MOUSE_BUTTON_MASK_RIGHT
	_push_input(motion)
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_RIGHT
	release.position = press_pos
	release.pressed = false
	_push_input(release)

## `_click_world` whose actual click coordinate — the cell's in-cell
## convention — is proven clickable before dispatch: off-frame targets take
## the real minimap recenter, the same clearance is re-verified, the click
## dispatches through the usual march-wrapped path, and the pre-jump
## framing is restored afterwards. `pre_dispatch`, when given, runs between
## the verified projection and the click (e.g. a pick-path re-check that
## must see the post-jump camera); false fails loudly without clicking.
## Returns true only after dispatch and a settled restore; failure is already
## logged, so callers must stop before their result check or next input.
func _click_world_visible(point: Vector2, button: int, in_cell_offset := 0.25,
		pre_dispatch := Callable()) -> bool:
	# The whole drain/recenter/verify/click/restore sequence rides input
	# speed: at the 20x march each awaited frame burns several sim-seconds
	# on a slow renderer — the same overrun the settle drain in
	# _world_click_screen_visible guards against. March resumes only after
	# the framing is home.
	var march := _slow_for_input()
	var screen := await _world_click_screen_visible(point, in_cell_offset)
	if screen == Vector2.INF:
		_restore_march(march)
		_fail("the world click %s never projected to an open clickable point" % point)
		return false
	if pre_dispatch.is_valid() and not pre_dispatch.call():
		_restore_march(march)
		_fail("the world click %s failed its pre-dispatch check" % point)
		return false
	_mouse_click(screen, button)
	# _mouse_click dispatched synchronously while the camera still held the
	# verified framing; the process frames only sync the produced state.
	await get_tree().process_frame
	await get_tree().process_frame
	var restored := await _restore_view_framing(screen)
	_restore_march(march)
	if not restored:
		_fail("the world click's framing restore never settled")
		return false
	return true

## The far northwest expansion salvage boots behind the top bar at the
## authored framing. This real wheel zoom-out restores the former coverage
## for that one explored-resource gather click, then the authored framing returns.
## It is not used for the opening scout/Depot targets, which clear the HUD by
## at least 8 px on the default view; the target, click and command path are
## unchanged — no camera pan, no direct gameplay write.
func _click_visible(world_point: Vector3, button: int) -> void:
	# The wheel zoom itself is a click-heavy leg: each wheel step awaits
	# frames, so it rides 1x with the click it enables.
	var march := _slow_for_input()
	var authored_size: float = await SmokeHelpers.zoom_until_visible(
		get_tree(), _camera, get_node("Main/HUD"), [world_point])
	if authored_size < 0.0:
		_restore_march(march)
		_fail("could not wheel-zoom %s clear of the HUD" % world_point)
		return
	_mouse_click(_camera.unproject_position(world_point), button)
	await get_tree().process_frame
	await get_tree().process_frame
	var restored := await SmokeHelpers.wheel_to_camera_size(get_tree(), _camera, authored_size)
	_restore_march(march)
	if not restored:
		_fail("real wheel zoom never restored the authored camera framing: %s" % _camera.size)

func _click_view_visible(view: Node3D, button: int, fog_settle := false) -> void:
	await _click_visible(view.global_position, button)
	if fog_settle:
		await get_tree().process_frame

func _click_button(button: Button) -> void:
	var march := _slow_for_input()
	_mouse_click(button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	_restore_march(march)

## Real category navigation before arming a build tile. When the tile is
## already visible in the open submenu this proves the helper clicked nothing:
## no category/Back round trip, no placement-generation bump, no feedback.
func _show_build_tile(button: Button) -> bool:
	var main := get_node("Main") as Node3D
	var menu_before := str(main.get("_menu"))
	var generation_before := int(main.get("_placement_generation"))
	var already_visible := button.is_visible_in_tree()
	var march := _slow_for_input()
	# Flush orders queued by the immediately preceding real input before the
	# no-command baseline; only navigation may change feedback after this.
	await get_tree().physics_frame
	await get_tree().physics_frame
	var revision_before := int(GrusBridge.command_feedback_revision())
	var menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), button)
	_restore_march(march)
	if not menu_error.is_empty():
		_fail(menu_error)
		return false
	if int(GrusBridge.command_feedback_revision()) != revision_before:
		_fail("opening the %s build submenu dispatched a command: revision=%d->%d feedback=%s" % [
			button.name, revision_before, int(GrusBridge.command_feedback_revision()),
			GrusBridge.command_feedback()])
		return false
	if already_visible \
			and (str(main.get("_menu")) != menu_before \
				or int(main.get("_placement_generation")) != generation_before):
		_fail("an already-visible %s tile was navigated away from and back" % button.name)
		return false
	return true

## No selection, an incomplete/hostile site or a non-producer hides the whole
## training row: the root and every tile are not visible in tree, and no tile
## keeps a local visible flag behind a hidden ancestor.
func _training_row_hidden_error(where: String) -> String:
	var grid := get_node_or_null("Main/HUD/CommandPanel/RootRow/TrainGrid") as Container
	if grid == null:
		return "%s: training row is missing" % where
	if grid.is_visible_in_tree() or grid.visible:
		return "%s: training row is visible" % where
	for child in grid.get_children():
		var button := child as Button
		if button != null and (button.visible or button.is_visible_in_tree()):
			return "%s: %s is visible" % [where, button.name]
	return ""

## Polls a condition every physics frame until it holds or the frame budget
## (timeout_s of physics ticks) is exhausted; fails the smoke on timeout.
## `details` is called only on timeout so the log carries live diagnostics.
func _wait_until(condition: Callable, timeout_s: float, message: String, details := Callable()) -> bool:
	var frame_budget := int(ceilf(timeout_s * Engine.physics_ticks_per_second))
	var gather_wait := message.begins_with("gatherers never stockpiled")
	var gather_started_ms := Time.get_ticks_msec()
	for _frame in frame_budget:
		if condition.call():
			return true
		await get_tree().physics_frame
	var suffix := ""
	if gather_wait:
		var elapsed := float(Time.get_ticks_msec() - gather_started_ms) / 1000.0
		suffix = ": %s" % _gather_wait_details(elapsed)
	elif details.is_valid():
		suffix = ": %s" % details.call()
	_fail("%s (waited %.0fs)%s" % [message, timeout_s, suffix])
	return false

func _find_view(group: String, meta: String, id: int) -> Node3D:
	for node in get_tree().get_nodes_in_group(group):
		if int(node.get_meta(meta, -1)) == id:
			return node as Node3D
	return null

func _unit_view(id: int) -> Node3D:
	return _find_view("unit_views", "unit_id", id)

func _resource_view(id: int) -> Node3D:
	return _find_view("resource_views", "resource_id", id)

## One fog cell's state out of the live visibility snapshot (0 Unexplored /
## 1 Explored / 2 Visible); -1 when the payload cannot cover the cell.
func _cell_state(cell: Vector2i) -> int:
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var width := int(snap.get("width", 0))
	var height := int(snap.get("height", 0))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if width <= 0 or height <= 0 or cell.x < 0 or cell.y < 0 \
			or cell.x >= width or cell.y >= height \
			or states.size() < width * height:
		return -1
	return states[cell.y * width + cell.x]

func _building_view(id: int) -> Node3D:
	return _find_view("building_views", "building_id", id)

func _construction_progress(id: int) -> float:
	return float(GrusBridge.building_snapshot(id).get("construction_progress", 0.0))

## Live HPA-1206 in-world construction feedback for an unfinished Bunkhouse:
## the progress track is visible, its left-anchored fill matches the view's
## quantized progress, the sprite/rise contract holds, and dust emits exactly
## while actively_building is true.
func _construction_presentation_error(view: Node3D, actively_building: bool, where: String) -> String:
	if not is_instance_valid(view):
		return "%s: construction view is freed" % where
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return "%s: construction view has no Model" % where
	var model_error := SmokeHelpers.building_model_error(view, "Bunkhouse", false)
	if not model_error.is_empty():
		return "%s: %s" % [where, model_error]
	var bar := view.get_node_or_null("BuildProgressBar") as Node3D
	var fill := view.get_node_or_null("BuildProgressBar/Fill") as MeshInstance3D
	var dust := view.get_node_or_null("BuildDust") as CPUParticles3D
	if bar == null or fill == null or dust == null:
		return "%s: BuildProgressBar or BuildDust is missing" % where
	var progress := clampf(float(view.get("_progress")), 0.0, 1.0)
	if not bar.visible:
		return "%s: BuildProgressBar is hidden on the unfinished site" % where
	if progress > 0.0:
		if not fill.visible or not is_equal_approx(fill.scale.x, progress) \
				or not is_equal_approx(fill.position.x, -0.5 + 0.5 * progress):
			return "%s: BuildProgressBar fill scale/position %.3f@%.3f (visible %s) is not the left-anchored ratio %.3f" % [
				where, fill.scale.x, fill.position.x, str(fill.visible), progress]
	elif fill.visible or not is_equal_approx(fill.position.x, -0.5):
		return "%s: BuildProgressBar at zero progress is not an empty left-anchored track" % where
	if dust.emitting != actively_building:
		return "%s: BuildDust.emitting=%s does not match actively_building=%s" % [
			where, str(dust.emitting), str(actively_building)]
	return ""

func _queue_label(id: int) -> String:
	return str(GrusBridge.building_snapshot(id).get("queue_label", ""))

func _queue_progress(id: int) -> float:
	return float(GrusBridge.building_snapshot(id).get("queue_progress", 0.0))

func _training_queue(id: int) -> Array:
	return GrusBridge.building_snapshot(id).get("training_queue", [])

func _blocked_reason(id: int) -> int:
	return int(GrusBridge.building_snapshot(id).get("blocked_reason", -1))

## HPA-698 queue presentation floor: every visible socket and its unit icon
## must be visibly larger than the old 44 px / 30 px strip, sit inside the
## selection panel's padded plate, and never overlap the status rows, the
## portrait or each other. Returns "" only when the whole row holds.
func _queue_layout_error(sockets: Container, where: String) -> String:
	var panel := get_node("Main/HUD/SelectionPanel") as Control
	var status := get_node("Main/HUD/SelectionPanel/SelectionLabel") as Control
	var portrait := get_node("Main/HUD/SelectionPanel/PortraitBezel") as Control
	if sockets == null or panel == null or status == null or portrait == null:
		return "%s queue layout controls are missing" % where
	var overflow := sockets.get_node_or_null("OverflowChip") as Control
	if overflow == null:
		return "%s queue overflow chip is missing" % where
	var padded := panel.get_global_rect().grow(-8.0)
	var row := sockets.get_global_rect()
	if not padded.encloses(row):
		return "%s queue row %s leaves the padded selection panel %s" % [where, row, padded]
	if row.intersects(status.get_global_rect()) or row.intersects(portrait.get_global_rect()):
		return "%s queue row %s overlaps the status/portrait content" % [where, row]
	var previous := Rect2()
	var seen := false
	for socket_index in sockets.get_child_count():
		var control := sockets.get_child(socket_index) as Control
		if control == null or not control.visible:
			continue
		var rect := control.get_global_rect()
		if not padded.encloses(rect):
			return "%s queue control %s leaves the padded selection panel %s" % [
				where, control.name, padded]
		if seen and rect.intersects(previous):
			return "%s queue controls overlap: %s intersects %s" % [where, control.name, previous]
		previous = rect
		seen = true
		if control is Panel:
			if rect.size.x < 64.0 or rect.size.y < 60.0:
				return "%s socket %s is %s, below the 64x60 presentation floor" % [
					where, control.name, rect.size]
			var icon := control.get_node_or_null("Icon") as TextureRect
			if icon == null or icon.size.x < 44.0 or icon.size.y < 44.0:
				return "%s socket %s icon is %s, below the 44 px presentation floor" % [
					where, control.name, icon.size if icon != null else Vector2.ZERO]
			if not rect.encloses(icon.get_global_rect()):
				return "%s socket %s icon escapes its socket" % [where, control.name]
			if socket_index == 0:
				var timer := control.get_node_or_null("Time") as Label
				if timer == null:
					return "%s queue head timer is missing" % where
				var font_size := timer.get_theme_font_size("font_size")
				if font_size < 14:
					return "%s queue head timer font is below the 14 px floor: %d" % [
						where, font_size]
				var timer_rect := timer.get_global_rect()
				if not rect.encloses(timer_rect):
					return "%s queue head timer label escapes its socket: label=%s socket=%s" % [
						where, timer_rect, rect]
				if not timer.text.is_empty():
					var text_size := SmokeHelpers.shaped_text_size(timer)
					if text_size.x > timer_rect.size.x + 0.5 \
							or text_size.y > timer_rect.size.y + 0.5:
						return "%s queue head timer text does not fit its label: text=%s label=%s" % [
							where, text_size, timer_rect.size]
		elif control != overflow:
			return "%s queue row has an unexpected visible child %s" % [where, control.name]
	return ""

## Queue separation: the active portrait owns its own cell — a flat plate with
## a bright cyan border, a wider footprint and a dark timer backing — instead
## of one more painted queued frame. Queued jobs keep the theme's square Tile
## normal plate, read from the active theme so its texture path is never
## copied here, and empty sockets keep the recessed flat square (the round
## socket.png is not a queue bezel). Either plate must leave the sockets'
## 64x64 floor and the queue row's bounds as the layout check validated.
func _queue_separation_error(sockets: Container, filled: int, where: String) -> String:
	if sockets == null:
		return "%s queue sockets are missing" % where
	var hud := get_node("Main/HUD/SelectionPanel") as Control
	var tile_normal := hud.get_theme_stylebox("normal", "Tile")
	if not tile_normal is StyleBoxTexture:
		return "%s theme Tile normal style is not a texture" % where
	var normal_path := (tile_normal as StyleBoxTexture).texture.resource_path
	if normal_path.is_empty():
		return "%s theme Tile normal style has no texture path" % where
	var head := sockets.get_child(0) as Panel
	if head == null:
		return "%s active queue portrait is not a Panel" % where
	var head_style := head.get_theme_stylebox("panel")
	if not head_style is StyleBoxFlat:
		return "%s active queue portrait does not own a flat plate: %s" % [where, head_style]
	var head_plate := head_style as StyleBoxFlat
	if head_plate.border_width_left < 2 or head_plate.border_width_top < 2 \
			or head_plate.border_color.b < 0.9 or head_plate.border_color.g < 0.6 \
			or head_plate.border_color.r > 0.6:
		return "%s active queue plate has no bright cyan border: %s" % [
			where, head_plate.border_color]
	var timer := head.get_node_or_null("Time") as Label
	if timer == null:
		return "%s active queue portrait timer is missing" % where
	var timer_backing := timer.get_theme_stylebox("normal") as StyleBoxFlat
	if timer_backing == null or timer_backing.bg_color.a < 0.6 \
			or timer_backing.bg_color.get_luminance() > 0.25:
		return "%s active queue timer has no dark backing chip: %s" % [
			where, timer_backing.bg_color if timer_backing != null else null]
	# The portrait control rectangle must read: its ground is lifted above the
	# empty recess so the dark unit art has a silhouette, and the timer chip
	# covers at most a third of that rectangle. This measures the control rect
	# only (not the fitted texture or its artwork pixels).
	if head_plate.bg_color.get_luminance() < 0.16:
		return "%s active portrait ground is too dark for its unit art: %s" % [
			where, head_plate.bg_color]
	var portrait := head.get_node_or_null("Icon") as TextureRect
	if portrait == null or portrait.texture == null:
		return "%s active portrait has no icon" % where
	var portrait_rect := portrait.get_global_rect()
	var covered := portrait_rect.intersection(timer.get_global_rect()).get_area()
	var visible_fraction := 1.0 - covered / maxf(portrait_rect.get_area(), 1.0)
	if visible_fraction < 0.68:
		return "%s active portrait control rectangle is %d%% covered by its timer chip" % [
			where, roundi((1.0 - visible_fraction) * 100.0)]
	var row := sockets.get_global_rect()
	for index in 5:
		var panel := sockets.get_child(index) as Panel
		if panel == null:
			return "%s socket %d is not a Panel" % [where, index + 1]
		if not row.encloses(panel.get_global_rect()):
			return "%s socket %d bounds %s leave the queue row %s" % [
				where, index + 1, panel.get_global_rect(), row]
		if not panel.get_combined_minimum_size().is_equal_approx(panel.custom_minimum_size):
			return "%s socket %d bounds grew with its plate: min %s, floor %s" % [
				where, index + 1, panel.get_combined_minimum_size(), panel.custom_minimum_size]
		var style := panel.get_theme_stylebox("panel")
		if index < filled and index > 0:
			if not style is StyleBoxTexture \
					or (style as StyleBoxTexture).texture.resource_path != normal_path:
				return "%s queued socket %d does not carry the theme Tile normal plate %s" % [
					where, index + 1, normal_path]
		elif index >= filled and style is StyleBoxTexture:
			return "%s empty socket %d carries a painted plate instead of the recessed square" % [
				where, index + 1]
	var queued := sockets.get_child(1) as Panel
	if queued == null or head.custom_minimum_size.x <= queued.custom_minimum_size.x:
		return "%s active queue portrait is not wider than a queued socket: %s vs %s" % [
			where, head.custom_minimum_size, queued.custom_minimum_size if queued != null else Vector2.ZERO]
	return ""

## HPA-698 finding 2: the queue row is icon-only, so each filled socket must
## name the live ordered job it draws — the head also carries its rendered
## remaining-time chip — and empty sockets must expose no stale name. The
## comparison runs against the same live `training_queue` array the sockets
## consume, so a shift or drain can never pass on an unchanged texture row.
func _queue_accessibility_error(sockets: Container, queue: Array, where: String) -> String:
	for index in 5:
		var socket := sockets.get_child(index) as Control
		var spoken := socket.accessibility_name
		if index >= queue.size():
			if not spoken.is_empty():
				return "%s empty socket %d still names \"%s\"" % [where, index + 1, spoken]
			continue
		var kind := str(queue[index])
		if not spoken.contains(kind):
			return "%s socket %d does not name its live job %s: \"%s\"" % [
				where, index + 1, kind, spoken]
		for other in queue:
			if str(other) != kind and spoken.contains(str(other)):
				return "%s socket %d name \"%s\" also names the other job %s" % [
					where, index + 1, spoken, other]
	if queue.is_empty():
		return ""
	var head := sockets.get_child(0) as Control
	var head_time := (head.get_node("Time") as Label).text
	if head_time.is_empty() or not head.accessibility_name.contains(head_time):
		return "%s head socket name does not carry its remaining time %s: \"%s\"" % [
			where, head_time, head.accessibility_name]
	return ""

## One-sample acceptance for the overflow capture. The bounded wait, the
## capture gate and the focused regression all judge this same state; the
## regression passes explicit selection/queue copies so stale, wrong-producer
## and drained cases are rejected without touching gameplay.
func _queue_overflow_projection_error(sockets: Container, chip: Label,
		expected_building: int, selection: int, queue: Array) -> String:
	if sockets == null or chip == null:
		return "queue sockets or overflow chip are missing"
	if selection != expected_building:
		return "overflow projection selection %d is not the intended producer %d" % [
			selection, expected_building]
	if not sockets.is_visible_in_tree() or not chip.is_visible_in_tree():
		return "queue row or overflow chip is not visible in tree"
	if sockets.get_child_count() != 6:
		return "queue row has %d children, not five sockets plus the chip" % sockets.get_child_count()
	if queue.size() != 6:
		return "overflow projection has %d queued jobs, not six" % queue.size()
	for kind in queue:
		if str(kind) != "Worker":
			return "overflow projection is not a six-Worker queue: %s" % [queue]
	if chip.text != "+1":
		return "overflow chip reads %s, not +1" % chip.text
	return ""

func _fixture_views_settled() -> bool:
	var units := get_tree().get_nodes_in_group("unit_views")
	var buildings := get_tree().get_nodes_in_group("building_views")
	var resources := get_tree().get_nodes_in_group("resource_views")
	if units.size() != 4 or buildings.size() != SmokeHelpers.survival_building_count() \
			or resources.size() != SmokeHelpers.resource_count():
		return false
	for unit in units:
		if int(unit.get_meta("unit_id", -1)) <= 0:
			return false
	for building in buildings:
		if int(building.get_meta("building_id", -1)) <= 0:
			return false
	for resource in resources:
		if int(resource.get_meta("resource_id", -1)) <= 0:
			return false
	return true

func _stockpiles_at_least(scrap: int, food: int, coal: int) -> bool:
	var state: Dictionary = GrusBridge.economy_snapshot()
	return int(state.get("scrap", -1)) >= scrap \
		and int(state.get("food", -1)) >= food \
		and int(state.get("coal", -1)) >= coal

func _building_complete_at(id: int) -> bool:
	return bool(GrusBridge.building_snapshot(id).get("complete", false))

## Heat boundary stage: the Rust snapshot's supply/demand/efficiency and the
## rendered HUD third line must both report the expected stage — the HUD
## text is the acceptance surface, the snapshot pins the exact fraction. The
## top-bar heat bar and cold chip are display-only projections of that same
## snapshot and must appear exactly while the surface is below full efficiency.
func _heat_stage_ok(supply: int, demand: int, efficiency: float, hud_line: String) -> bool:
	var economy: Dictionary = GrusBridge.economy_snapshot()
	if int(economy.get("heat_supply", -1)) != supply \
			or int(economy.get("heat_demand", -1)) != demand \
			or absf(float(economy.get("surface_efficiency", 0.0)) - efficiency) > 0.0001:
		return false
	var label := get_node("Main/HUD/EconomyPanel/EconomyLabel") as Control
	var heat_bar := get_node_or_null("Main/HUD/EconomyPanel/HeatBar") as ProgressBar
	var cold_chip := get_node_or_null("Main/HUD/EconomyPanel/ColdChip") as RichTextLabel
	var frost_overlay := get_node_or_null("Main/HUD/Atmosphere/FrostOverlay") as TextureRect
	if label == null or heat_bar == null or cold_chip == null or frost_overlay == null:
		return false
	var deficit := efficiency < 1.0
	if heat_bar.visible != deficit or cold_chip.visible != deficit \
			or frost_overlay.visible != deficit \
			or frost_overlay.mouse_filter != Control.MOUSE_FILTER_IGNORE \
			or frost_overlay.texture == null:
		return false
	if deficit:
		var percent := roundi(efficiency * 100.0)
		if percent >= 100:
			percent = 99
		if not is_equal_approx(heat_bar.max_value, float(maxi(demand, 1))) \
				or not is_equal_approx(heat_bar.value, float(mini(supply, demand))) \
				or not _visible_text(cold_chip).contains("%d%%" % percent) \
				or not _rich_text_has_icon(cold_chip, "res://assets/ui/icons/status/surface_cold.png"):
			return false
	return _visible_text(label).contains(hud_line)

## Cold reads off the live representation (HPA-697): painted Sprite3D kinds
## carry the script's shared icy tint exactly while cold and return to
## WHITE when warm; the retained Wall/Gate GLBs have no frost path and must
## stay verifiably warm — no material overlay, no tint. The tint itself is
## read off the view's script, never re-typed.
func _overlay_is(view: Node3D, cold: bool) -> bool:
	var model := view.get_node_or_null("Model") as Node3D
	var building_script: Script = view.get_script()
	if model == null or building_script == null:
		return false
	var sprites := model.find_children("*", "SpriteBase3D", true, false)
	if not sprites.is_empty():
		var tint: Variant = building_script.get("COLD_TINT")
		if not (tint is Color):
			return false
		var want: Color = (tint as Color) if cold else Color.WHITE
		for node in sprites:
			var sprite := node as SpriteBase3D
			if not sprite.is_visible_in_tree() or sprite.modulate != want:
				return false
		return true
	# Cold tints only a painted sprite: a mesh fallback can never satisfy the
	# cold check, and accepting it would mask a missing painted sprite.
	if cold:
		return false
	var meshes := model.find_children("*", "MeshInstance3D", true, false)
	if meshes.is_empty():
		return false
	for node in meshes:
		if (node as MeshInstance3D).material_overlay != null:
			return false
	return true

func _all_overlaid(views: Array, cold: bool) -> bool:
	for view in views:
		if not _overlay_is(view, cold):
			return false
	return true

## Delivery proof for the Depot: a Scrap stockpile credit that lands while
## the worker stands near the Depot. Its far-tree gather slots sit a few
## cells from the Depot origin and ~30 from the Research Center, so only a
## real Depot deposit can satisfy this within one physics frame of drift.
## The worker is re-resolved from its stable id every poll: a captured view
## can be freed between frames (the same stale-capture class that already
## aborted this wait), and a freed bound Node raises instead of failing the
## predicate.
## Selects a possibly-marching gatherer through the real picker. Polls at the
## caller's sim speed and only fires when the task snapshot reports a
## stationary phase — Gathering (standing at its source) or Idle **and** a
## member of economy_snapshot's idle_worker_ids (a mover keeps
## WorkerTask::Idle, so the bare task is not stationary truth; membership
## excludes live MoveOrders, e.g. the common park subject idling at the
## exhausted source) — with an unoccluded projection sample (the
## depth-scoped rule would otherwise hand the click to in-front painted
## art) — then the click is sent at 1x so the buffered event cannot outpace
## its own target, and the 20x march resumes. At 20x every polled physics
## frame is one full sim-second, so a gate that never matches burns its
## whole timeout as simulated world time; matching stationary states keeps
## the burn to a few seconds. The poll itself never awaits a rendered
## frame, which would burn ~4 sim-seconds per iteration at 20x. Caller
## must be at 20x.
func _select_unoccluded_unit(unit_id: int, timeout_s: float) -> bool:
	var frame_budget := int(ceilf(timeout_s * Engine.physics_ticks_per_second))
	for _frame in frame_budget:
		var unit := _unit_view(unit_id)
		if unit == null:
			_fail("unoccluded selection target %d vanished: %s" % [unit_id, _staging_details(unit_id)])
			return false
		var task := str(GrusBridge.unit_task_snapshot(unit_id).get("task", ""))
		var idle_workers: PackedInt32Array = GrusBridge.economy_snapshot() \
				.get("idle_worker_ids", PackedInt32Array())
		if task == "Gathering" or (task == "Idle" and idle_workers.has(unit_id)):
			var main_node := get_node("Main")
			var screen := _camera.unproject_position(unit.global_position)
			var origin: Vector3 = _camera.project_ray_origin(screen)
			var direction: Vector3 = _camera.project_ray_normal(screen)
			var hit: Dictionary = main_node.call("_building_hit_at", screen, 0)
			if (main_node.call("_unit_pick_at", screen, 1, hit) as Node3D) == unit \
					and not bool(main_node.call("_building_beats_unit", hit, unit, origin, direction)):
				var march := Engine.time_scale
				if not GrusBridge.set_sim_speed(1.0):
					_fail("could not slow the sim for the clear-sample click")
					return false
				_mouse_click(screen, MOUSE_BUTTON_LEFT)
				# _mouse_click dispatched synchronously, so selection state
				# is already final; the confirm frames only wait out view
				# sync. Confirm across rendered frames: at the windowed
				# renderer's frame pacing the click's selection result syncs
				# a rendered frame or two after the input dispatch, so one
				# immediate read would misjudge the attempt and burn another
				# gather cycle waiting for the next stationary window. At 1x
				# these confirm frames cost ~0.2 sim-s each; the march speed
				# resumes as soon as the id resolves either way.
				var confirmed := false
				for _confirm in 8:
					await get_tree().process_frame
					var selected := _selected_ids()
					if selected.size() == 1 and int(selected[0]) == unit_id:
						confirmed = true
						break
				if not is_equal_approx(Engine.time_scale, march):
					GrusBridge.set_sim_speed(march)
				if confirmed:
					return true
		await get_tree().physics_frame
	_fail("unit %d never presented a stationary unoccluded pick" % unit_id)
	return false

func _scrap_deposited_at_depot(worker_id: int, depot: Vector3, box: Dictionary) -> bool:
	var scrap := int(GrusBridge.economy_snapshot().get("scrap", -1))
	var increased := scrap > int(box.get("scrap", scrap))
	box["scrap"] = scrap
	var worker := _unit_view(worker_id)
	return increased and worker != null and worker.global_position.distance_to(depot) < 12.0

func _new_building_present(kind: String, box: Dictionary) -> bool:
	for node in get_tree().get_nodes_in_group("building_views"):
		var id := int(node.get_meta("building_id", -1))
		if id > 0 and not _building_ids.has(id) and str(node.get_meta("building_kind", "")) == kind:
			box["view"] = node
			return true
	return false

func _wait_building(kind: String, timeout_s: float) -> Node3D:
	var box := {"view": null}
	if not await _wait_until(_new_building_present.bind(kind, box), timeout_s, "new %s building view never appeared" % kind):
		return null
	var view: Node3D = box["view"]
	_building_ids[int(view.get_meta("building_id"))] = true
	return view

func _unit_of_kind_present(kind: String, min_id: int, box: Dictionary) -> bool:
	for node in get_tree().get_nodes_in_group("unit_views"):
		var id := int(node.get_meta("unit_id", -1))
		if id >= min_id and str(node.get_meta("unit_kind", "")) == kind:
			box["view"] = node
			box["id"] = id
			return true
	return false

## Waits until the controller's screen-space unit picker cannot intercept a
## click at the building origin, so the next left-click selects the building.
func _wait_units_clear(point: Vector3, timeout_s: float) -> bool:
	var screen_position := _camera.unproject_position(point)
	var main := get_node("Main") as Node3D
	var frame_budget := int(ceilf(timeout_s * Engine.physics_ticks_per_second))
	for _frame in frame_budget:
		if main.call("_nearest_view", "unit_views", screen_position, 1) == null:
			return true
		await get_tree().physics_frame
	_fail("units never cleared the click zone at %s" % point)
	return false

func _select_building(view: Node3D) -> void:
	# A freed view means the building was destroyed mid-journey (e.g. a wave
	# the leg overran): fail with the live state instead of crashing the
	# coroutine into a silent hang.
	if not is_instance_valid(view):
		_fail("selected building view was freed before its selection click: %s" % [
			_gather_wait_details(-1.0)])
		return
	# `_wait_units_clear` polls the controller's per-rendered-frame screen
	# index, so like the other render-paced waits it rides 1x.
	var clear_march := _slow_for_input()
	var cleared := await _wait_units_clear(view.global_position, 15.0)
	_restore_march(clear_march)
	if not cleared:
		return
	await _click_view(view, MOUSE_BUTTON_LEFT)

## The controller's current selection, read from the live test surface.
func _selected_ids() -> Array:
	var main := get_node_or_null("Main")
	var selected: Variant = main.get("selected_ids") if main != null else null
	return selected as Array if selected is Array else []

## Applies a test-only off-target offset when the miss counters are armed.
func _staging_click_point(unit_id: int, attempt: int, screen: Vector2) -> Vector2:
	if not _staging_click_miss_all and _staging_click_miss_remaining <= 0:
		return screen
	if not _staging_click_miss_all:
		_staging_click_miss_remaining -= 1
	print("GRUS_ECONOMY_STAGING_MISS_INJECTED unit=%d attempt=%d at=%s" % [
		unit_id, attempt + 1, screen])
	return screen + STAGING_MISS_OFFSET

## Clears selection through a real left click on the open staging cell before
## a deliberately missed probe click. A pre-existing selection must never make
## an injected miss look like a successful selection.
func _clear_selection_for_miss_probe(unit_id: int) -> bool:
	var main := get_node("Main")
	# The staging apron sits off the authored framing: take the same
	# visibility-honest path as the staging Move — real minimap recenter,
	# verified projection, deselect click, framing restored — then prove the
	# post-jump point still picks no unit or building. The whole
	# drain/jump/click/restore sequence rides input speed: at march speed
	# each awaited frame burns sim-seconds the pre-wave budget cannot
	# spare.
	var march := _slow_for_input()
	var screen := await _world_click_screen_visible(Vector2(_staging_cell), 0.5)
	if screen == Vector2.INF:
		_restore_march(march)
		_fail("miss probe clear point never projected to an open clickable view")
		return false
	if (main.call("_nearest_view", "unit_views", screen, 0) as Node3D) != null \
			or (main.call("_building_at", screen, 0) as Node3D) != null:
		_restore_march(march)
		_fail("miss probe clear point %s is not open ground for unit %d" % [
			screen, unit_id])
		return false
	_mouse_click(screen, MOUSE_BUTTON_LEFT)
	# _mouse_click dispatched synchronously; the frames only sync view state.
	await get_tree().process_frame
	await get_tree().process_frame
	var restored := await _restore_view_framing(screen)
	_restore_march(march)
	if not restored:
		_fail("miss probe framing restore never settled")
		return false
	var selected := _selected_ids()
	if not selected.is_empty():
		_fail("miss probe could not clear selection before unit %d: %s; %s" % [
			unit_id, selected, _staging_details(unit_id)])
		return false
	print("GRUS_ECONOMY_STAGING_MISS_SELECTION_CLEARED unit=%d at=%s" % [unit_id, screen])
	return true

## Selects exactly one stable id through real left clicks. A buffered click
## projected before a 20x frame can land behind a moving worker, so each
## bounded attempt re-resolves the live view and re-projects immediately
## before sending; no stale coordinate is retried.
func _select_unit(unit_id: int, gated := false) -> bool:
	if gated:
		# Moving gatherers at 20x outpace fresh-coordinate sampling entirely
		# (the synced view can lag the marched sim by whole cells between
		# rendered frames), so the caller has slowed the sim and this selects
		# through the clear-sample gate instead of blind attempts.
		return await _select_unoccluded_unit(unit_id, 16.0)
	var attempts := PackedStringArray()
	var injected_misses := 0
	for attempt in STAGING_SELECT_ATTEMPTS:
		var injected := _staging_click_miss_all or _staging_click_miss_remaining > 0
		if injected and not _staging_miss_selection_cleared:
			if not await _clear_selection_for_miss_probe(unit_id):
				return false
			_staging_miss_selection_cleared = true
		var view := _unit_view(unit_id)
		if view == null:
			_fail("staging target %d vanished during selection: %s" % [
				unit_id, _staging_details(unit_id)])
			return false
		var view_position := view.global_position
		var screen := _staging_click_point(
			unit_id, attempt, _camera.unproject_position(view_position))
		_mouse_click(screen, MOUSE_BUTTON_LEFT)
		# Test-only vanish probe: free the isolated island UnitView between the
		# click dispatch and the result check — only once the click has
		# provably selected it. Dispatch is synchronous, so selection state is
		# final on return: an unconfirmed click retries like any other attempt
		# instead of diagnosing a vanish it never caused.
		if _staging_vanish_probe and unit_id == 99901:
			var doomed := _unit_view(unit_id)
			var picked := _selected_ids()
			if doomed != null and picked.size() == 1 and int(picked[0]) == unit_id:
				doomed.free()
		await get_tree().process_frame
		var selected := _selected_ids()
		attempts.append("%d@%s view=%s%s=>%s" % [
			attempt + 1, screen, view_position,
			" (injected miss)" if injected else "", selected])
		if _unit_view(unit_id) == null:
			_fail("staging target %d vanished after the selection await: %s" % [
				unit_id, _staging_details(unit_id)])
			return false
		if injected:
			injected_misses += 1
			if selected.size() == 1 and int(selected[0]) == unit_id:
				_fail("injected miss falsely reports unit %d selected at %s; probe invalid: %s" % [
					unit_id, screen, _staging_details(unit_id)])
				return false
		elif selected.size() == 1 and int(selected[0]) == unit_id:
			if injected_misses > 0:
				print("GRUS_ECONOMY_STAGING_SELECT_RECOVERED unit=%d attempt=%d attempts=%s" % [
					unit_id, attempt + 1, "; ".join(attempts)])
			return true
	_fail("staging click did not select unit %d after %d fresh-coordinate attempts: %s; %s" % [
		unit_id, STAGING_SELECT_ATTEMPTS, "; ".join(attempts), _staging_details(unit_id)])
	return false

## Retires a gatherer through the UI (select + Stop) for the intended stable
## id. Finite sources deplete at 20x virtual time, and a depleted source
## leaves the worker idled at its drop-off slot — sometimes inside a building
## click zone — so the scenario stops its gatherers once the banked
## thresholds are met. Selection must resolve to exactly this id before E;
## otherwise a missed click would Stop whatever was selected instead.
func _stop_unit(unit_id: int, gated := false) -> bool:
	if not await _select_unit(unit_id, gated):
		return false
	var selected := _selected_ids()
	if selected.size() != 1 or int(selected[0]) != unit_id:
		_fail("Stop would target %s instead of unit %d: %s" % [
			selected, unit_id, _staging_details(unit_id)])
		return false
	var stop_march := _slow_for_input()
	_key_tap(KEY_E)
	# _key_tap dispatched synchronously; the frame only syncs view state.
	await get_tree().process_frame
	_restore_march(stop_march)
	# Correlated Stop result: a worker (non-empty task snapshot) must be Idle,
	# proving the accepted Stop cancelled this id's gather/route rather than a
	# different selection. Combatants carry no WorkerTask; their later Move
	# arrival proves the same for the physical order.
	var stop_task := str(GrusBridge.unit_task_snapshot(unit_id).get("task", ""))
	if not stop_task.is_empty() and stop_task != "Idle":
		if not await _wait_until(
				func(): return str(GrusBridge.unit_task_snapshot(unit_id).get("task", "")) == "Idle",
				2.0, "Stop did not cancel unit %d's worker task" % unit_id,
				func(): return _staging_details(unit_id)):
			return false
	return true

## A diagnosis string for one stable unit id; used when staging fails so the
## log records identity, live position, selection, task, session and wave
## phase and the last command verdict instead of a bare timeout.
func _staging_details(unit_id: int) -> String:
	var view := _unit_view(unit_id)
	var economy: Dictionary = GrusBridge.economy_snapshot()
	var session: Dictionary = GrusBridge.session_snapshot()
	var wave: Dictionary = GrusBridge.wave_snapshot()
	var idle: PackedInt32Array = economy.get("idle_worker_ids", PackedInt32Array())
	var main := get_node_or_null("Main")
	var selected: Variant = main.get("selected_ids") if main != null else null
	var position := "missing" if view == null else "(%.2f,%.2f)" % [
		view.global_position.x, view.global_position.z]
	return "unit=%d view=%s position=%s idle=%s selection=%s task=%s phase=%s wave=%s countdown=%s revision=%d feedback=%s last_reject=%d" % [
		unit_id, "live" if view != null else "missing", position, idle.has(unit_id),
		selected if selected is Array else [], GrusBridge.unit_task_snapshot(unit_id),
		str(session.get("phase", "unknown")), str(wave.get("wave", "unknown")),
		str(wave.get("seconds_remaining", "unknown")),
		GrusBridge.command_feedback_revision(), GrusBridge.command_feedback(),
		GrusBridge.last_reject_code()]

## Stable-id preflight for staging: "" only while the id resolves to a live
## unit view. Callers pass ids, never captured views — a view can be freed
## between frames, and a typed freed argument aborts before any check.
func _staging_target_error(unit_id: int) -> String:
	if _unit_view(unit_id) != null:
		return ""
	return "staging target %d is not a live unit view: %s" % [unit_id, _staging_details(unit_id)]

## Stops a unit and parks it on the staging ground, clear of every later
## building-origin click. Takes the stable id and re-resolves the view after
## every await; returns false with the diagnosis already logged so callers
## stop immediately instead of driving a freed or absent worker further.
func _park_at_staging(unit_id: int, gated := false) -> bool:
	var target_error := _staging_target_error(unit_id)
	if not target_error.is_empty():
		_fail(target_error)
		return false
	var view := _unit_view(unit_id)
	if view == null:
		_fail("staging target %d was freed before Stop: %s" % [unit_id, _staging_details(unit_id)])
		return false
	if not await _stop_unit(unit_id, gated):
		return false
	view = _unit_view(unit_id)
	if view == null:
		_fail("staging target %d was freed after Stop: %s" % [unit_id, _staging_details(unit_id)])
		return false
	if not await _select_unit(unit_id, gated):
		return false
	view = _unit_view(unit_id)
	if view == null:
		_fail("staging target %d was freed before the Move: %s" % [unit_id, _staging_details(unit_id)])
		return false
	var start_position := view.global_position
	var staging := Vector3(_staging_cell.x + 0.5, 0.0, _staging_cell.y + 0.5)
	# The staging apron sits at the map's west edge — off the authored
	# framing — so the Move click takes the visibility-honest path: real
	# minimap recenter, verified projection, click, framing restored. The
	# pre_dispatch slot re-verifies the intended selection after the
	# buffered-input drain: a stale press flushing under the jump could
	# have deselected the unit the Move depends on.
	if not await _click_world_visible(Vector2(_staging_cell), MOUSE_BUTTON_RIGHT, 0.25,
			func() -> bool:
				var selected := _selected_ids()
				return selected.size() == 1 and int(selected[0]) == unit_id):
		return false
	# Test-only interleave: after the staging Move is dispatched and before its
	# result is read, issue a real rejected Move for another stable unit (the
	# builder) into a bridge-reported ruin. Its route rejection overwrites the
	# global feedback/reject and must never decide the staging Move's result;
	# the intended unit's arrival does.
	if _staging_reject_interleave_remaining > 0:
		_staging_reject_interleave_remaining -= 1
		# The interleave needs a genuinely blocked, clickable cell at THIS
		# caller's +0.25 click convention; the shared picker verifies the
		# projection through the controller's own pick path and fails loudly
		# when the live layout offers none.
		var blocked_cell := SmokeHelpers.blocked_ruin_cell(
			_camera, get_node("Main/HUD"), get_node("Main"), 0.25)
		if blocked_cell.x < 0:
			_fail("unrelated rejection injection found no clickable ruin cell")
			return false
		if not await _select_unit(4):
			return false
		# The selection await can move picks or HUD across the chosen cell:
		# re-validate the real pick path at the actual click coordinate on the
		# post-jump camera immediately before dispatch, and re-verify the
		# builder's selection survived the drain the same way.
		if not await _click_world_visible(Vector2(blocked_cell), MOUSE_BUTTON_RIGHT, 0.25,
				func() -> bool:
					var selected := _selected_ids()
					return selected.size() == 1 and int(selected[0]) == 4 \
						and SmokeHelpers.blocked_click_clear(
							get_node("Main"), _camera, get_node("Main/HUD"), blocked_cell, 0.25)):
			return false
		await get_tree().process_frame
		await get_tree().process_frame
		var injected_reject := int(GrusBridge.last_reject_code())
		print("GRUS_ECONOMY_STAGING_REJECT_INTERLEAVED reject=%d feedback=%s selection=%s" % [
			injected_reject, GrusBridge.command_feedback(), _selected_ids()])
		if injected_reject == -1:
			_fail("unrelated rejection injection did not land: feedback=%s selection=%s" % [
				GrusBridge.command_feedback(), _selected_ids()])
			return false
	# The global feedback/reject is diagnostic only: an unrelated route failure
	# can overwrite it after this Move. Arrival by the intended stable id is the
	# correlated result that proves the Move reached this unit.
	if not await _wait_until(
			func():
				var live := _unit_view(unit_id)
				return live != null and live.global_position.distance_to(staging) < 3.0,
			15.0, "retired gatherer never reached the staging ground",
			func(): return _staging_arrival_details(unit_id, start_position)):
		return false
	return true

## Timeout diagnosis for a staging Move: how far the intended unit travelled
## from where the order was issued, plus the live identity/phase snapshot.
func _staging_arrival_details(unit_id: int, start: Vector3) -> String:
	var live := _unit_view(unit_id)
	var moved := -1.0 if live == null else start.distance_to(live.global_position)
	return "from=%s moved=%.2f; %s" % [start, moved, _staging_details(unit_id)]

## Open-ground click candidates: the five authored deselect cells first,
## then the same apron scan at a coarse stride for when the live camera
## framing or an open panel leaves every one off-screen or covered.
func _open_ground_candidates() -> Array[Vector2i]:
	var candidates: Array[Vector2i] = []
	for cell in _deselect_cells:
		if cell.x >= 0:
			candidates.append(cell)
	var rc := Vector2i(int(SmokeHelpers.research_center().x),
		int(SmokeHelpers.research_center().y))
	for y in range(rc.y - 44, rc.y + 12, 4):
		for x in range(rc.x - 62, rc.x - 20, 4):
			var cell := Vector2i(x, y)
			if not candidates.has(cell):
				candidates.append(cell)
	return candidates

## Clears selection through a real left click on the first open ground cell
## that holds no unit or building view and no HUD overlay, then proves the
## selection is empty — the one worker-independent placement prerequisite.
func _clear_selection_for_placement() -> bool:
	var main := get_node("Main")
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var viewport_rect := get_viewport().get_visible_rect()
	# The deselect only needs a real click on empty world, never a specific
	# cell, and every candidate must actually project inside the viewport
	# clear of picks and HUD.
	for cell in _open_ground_candidates():
		var screen := _camera.unproject_position(Vector3(cell.x + 0.5, 0.0, cell.y + 0.5))
		if not viewport_rect.has_point(screen) \
				or (main.call("_nearest_view", "unit_views", screen, 0) as Node3D) != null \
				or (main.call("_building_at", screen, 0) as Node3D) != null \
				or hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(screen)):
			continue
		_mouse_click(screen, MOUSE_BUTTON_LEFT)
		await get_tree().process_frame
		await get_tree().process_frame
		if _selected_ids().is_empty() \
				and int(main.get("selected_building_id")) <= 0:
			return true
	_fail("could not clear selection through a real click before placing")
	return false

## Full UI placement: select builder, press the build button, sweep the
## placement preview over the anchor, assert it rendered, then place.
## The authoritative placement can reject Unreachable when the marching
## builder is momentarily unroutable, so the armed click is retried — but
## only after a demonstrated rejection/no-dispatch from this placement's
## own request-correlated controller lifecycle: the controller's ticket
## list (dispatch/resolution), its placement generation (acceptance
## cancel) and its click-time "Can't build there" status. The shared
## feedback surface and the live preview's validity never decide a
## verdict: an unrelated worker route rejection or a current-invalid
## preview says nothing about whether this click dispatched. An attempt
## still unresolved at the deadline fails the journey loudly instead of
## re-arming onto the anchor. A builder already selected exactly (e.g.
## still carrying its scout order) is not re-clicked: a buffered
## projection click on a 20x marcher lands where the synced view was, not
## where the worker is.
func _place_building(builder: Node3D, button: Button, anchor: Vector2i, select_builder := true) -> void:
	var kind := str(button.get_meta("kind", ""))
	var builder_id := int(builder.get_meta("unit_id", -1))
	var stay_armed := kind == "Wall" or kind == "Gate"
	if not await _show_build_tile(button):
		return
	if not select_builder:
		# Placement is worker-independent: clear every selection through a
		# real click on open staging ground and prove the armed click still
		# places without one.
		if not await _clear_selection_for_placement():
			return
	# Identity baseline BEFORE the first armed click, retained across every
	# retry: _click_world's settle frames already let an accepted view sync,
	# so a baseline sampled after the click would file the new building
	# under "known" and the watch could never recognize its own success.
	# Retries re-arm only on a demonstrated rejection/no-dispatch — never
	# while an attempt is unresolved — so a late acceptance can never hide
	# inside a re-sampled baseline.
	var baseline := _placement_view_ids(kind)
	for attempt in 4:
		var selected := _selected_ids()
		if select_builder and (selected.size() != 1 or int(selected[0]) != builder_id):
			await _click_view(builder, MOUSE_BUTTON_LEFT)
		await _click_button(button)
		# The placement anchors derive from the live layout and can sit off
		# the authored framing: recentre through the real minimap path until
		# the anchor's click point is proven clickable, so the hover preview
		# and the dispatch click below run on the same honest projection.
		# The drain/jump inside rides input speed like the click itself.
		var projection_march := _slow_for_input()
		var screen_point := await _world_click_screen_visible(
			Vector2(anchor.x, anchor.y))
		_restore_march(projection_march)
		if screen_point == Vector2.INF:
			_fail("placement anchor %s never projected to an open clickable point" % anchor)
			return
		var motion_march := _slow_for_input()
		_mouse_motion(screen_point)
		# _mouse_motion dispatched synchronously; the frame only syncs the
		# ghost preview's rendered state.
		await get_tree().process_frame
		_restore_march(motion_march)
		var preview := get_node("Main/PlacementPreview/Footprint") as MeshInstance3D
		if preview == null or not preview.visible:
			if attempt == 3:
				_fail("placement preview did not render for anchor %s" % anchor)
				return
			continue
		# Arming bumped the controller's placement generation; this click's
		# request ticket carries exactly that generation, so the watch reads
		# this attempt's dispatch alone.
		var armed_generation := int(get_node("Main").get("_placement_generation"))
		if not await _click_world_visible(Vector2(anchor.x, anchor.y), MOUSE_BUTTON_LEFT):
			return
		# Watch at 1x: the verdict lands within a couple of sim ticks and the
		# view sync/disarm ride rendered frames, so a fixed-frame watch must
		# not burn march seconds (each 20x frame is ~4 match-seconds).
		var watch_march := _slow_for_input()
		var watch_deadline := Time.get_ticks_msec() + 8000
		var saw_request := false
		var last_watch := "pending-verdict"
		while Time.get_ticks_msec() < watch_deadline:
			var pending_request := _placement_request_pending(armed_generation, kind)
			saw_request = saw_request or pending_request
			var refusal_text := ""
			var refusal: Dictionary = get_node("Main").get("_last_placement_refusal")
			if int(refusal.get("generation", -1)) == armed_generation:
				refusal_text = str(refusal.get("text", ""))
			var ticket_verdict := {}
			var recorded_verdict: Dictionary = get_node("Main").get("_last_placement_verdict")
			if int(recorded_verdict.get("generation", -1)) == armed_generation \
					and str(recorded_verdict.get("kind", "")) == kind:
				ticket_verdict = recorded_verdict
			last_watch = _placement_watch_error(
				baseline, _placement_view_ids(kind),
				pending_request, saw_request,
				int(get_node("Main").get("_placement_generation")), armed_generation,
				str(get_node("Main").get("_placement_kind")), _controller_status_text(),
				refusal_text, not stay_armed, ticket_verdict)
			if _placement_watch_action(last_watch) != "keep-waiting":
				break
			await get_tree().process_frame
		_restore_march(watch_march)
		match _placement_watch_action(last_watch):
			"settle":
				if not stay_armed and (not button.is_visible_in_tree() \
						or str(get_node("Main").get("_menu")) == "root" or preview.visible):
					_fail("normal %s placement did not clear only its targeting" % kind)
				return
			"retry":
				continue
		# Deadline with a pending class: this attempt is unresolved — no
		# demonstrated rejection, no demonstrated no-dispatch — so it fails
		# loudly here instead of ever re-arming onto the anchor.
		_fail("%s placement at %s unresolved on attempt %d: watch=%s status=%s preview=%s ids=%s" % [
			kind, anchor, attempt + 1, last_watch, _controller_status_text(),
			GrusBridge.placement_preview(kind, anchor.x, anchor.y),
			_placement_view_ids(kind)])
		return
	_fail("placement at %s never produced a %s view" % [anchor, kind])

## This attempt's dispatch evidence: the controller lists the request-scoped
## ticket {id, generation, kind} minted by the armed click until the fixed
## step resolves it — correlated to exactly this placement, which the
## shared latest-command feedback can never be.
func _placement_request_pending(generation: int, kind: String) -> bool:
	for request in get_node("Main").get("_pending_placement_requests"):
		if int(request.get("generation", -1)) == generation \
				and str(request.get("kind", "")) == kind:
			return true
	return false

## The controller's correlated status label: "Can't build there: …"
## is written only by the armed click's pre-dispatch refusal, and at
## request resolution it carries this placement's own ticket verdict
## before any later shared feedback could mask it.
func _controller_status_text() -> String:
	var label := get_node("Main").get("command_status") as Label
	return "" if label == null else label.text

## Live ids of every building view of one kind — the watch's per-sample scan.
func _placement_view_ids(kind: String) -> PackedInt32Array:
	var ids := PackedInt32Array()
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) == kind:
			ids.append(int(node.get_meta("building_id", -1)))
	return ids

## One armed-placement watch sample, classified synchronously from
## caller-scanned controller/snapshot state — no frames, no gameplay
## writes — so the journey watch above and the focused regression in _run
## judge the identical decision:
##   ""                     accepted and settled (new view + armed state final)
##   "rejected:no-dispatch" the controller refused this armed click before
##                          dispatching it ("Can't build there …")
##   "rejected:<status>"    this placement's correlated typed rejection —
##                          its own ticket result, or the same verdict
##                          already consumed before the first poll caught
##                          the pending ticket
##   "pending-verdict"      dispatched or unresolved; may still resolve
##   "pending-view"         accepted/resolved; the kind's new view has not
##                          synced, or the resolution is ambiguous
##   "pending-disarm"       accepted + view; the armed tool has not cleared
##   "pending-rearm"        Wall/Gate view synced but this attempt's armed
##                          tool was lost — it must stay armed to the same
##                          kind and generation, so a cleared tool is the
##                          placement regression itself, never a settle
## Every verdict comes from this placement's own lifecycle — its request
## ticket, the placement-generation cancel, or the click-time refusal —
## never from the shared feedback surface, which an unrelated worker route
## rejection can overwrite at any tick, and never from the live preview's
## validity, which says nothing about whether the click dispatched. The
## refusal text comes from the controller's generation-correlated
## `_last_placement_refusal` record, so it survives that same overwrite the
## visible status label cannot. The "Can't build there" prefix alone is safe
## to honor per-attempt: arming rewrites the status before every attempt,
## so during a watch only this placement's verdict (an unrelated route
## failure reads "Worker can't get there…" or
## "Destination unreachable for N unit(s)") can produce it.
## Silence keeps waiting: an unresolved sample must never become a
## rejection.
func _placement_watch_error(baseline: PackedInt32Array, view_ids: PackedInt32Array,
		request_pending: bool, request_resolved: bool, generation_now: int,
		armed_generation: int, armed_kind_now: String, status_text: String,
		refusal_text: String, require_disarm: bool, ticket_verdict: Dictionary = {}) -> String:
	for id in view_ids:
		if not baseline.has(id):
			if require_disarm:
				if armed_kind_now != "":
					return "pending-disarm"
				return ""
			# Wall/Gate stay armed on success by design — armed with THIS
			# attempt's tool: every arm/cancel bumps the generation, so an
			# unchanged generation plus a non-empty kind is the same armed
			# session. A cleared tool here is the regression itself — let the
			# deadline name it instead of settling into a pausing Esc.
			if armed_kind_now == "" or generation_now != armed_generation:
				return "pending-rearm"
			return ""
	if request_pending:
		return "pending-verdict"
	if not ticket_verdict.is_empty():
		if not bool(ticket_verdict.get("accepted", false)):
			return "rejected:%s" % str(ticket_verdict.get("feedback", "Placement rejected"))
		return "pending-view"
	if request_resolved and generation_now != armed_generation:
		# The controller consumed this ticket's completed result and
		# cancelled the tool: accepted; the view may still be syncing.
		return "pending-view"
	if status_text.begins_with("Can't build there"):
		return "rejected:%s" % status_text
	if request_resolved:
		# Resolved while still armed and unchanged: a Wall/Gate acceptance
		# with a delayed view, or a verdict masked by an unrelated command —
		# ambiguous, so keep waiting; the deadline fails loudly instead of
		# ever re-arming blind.
		return "pending-view"
	if not refusal_text.is_empty():
		return "rejected:no-dispatch"
	return "pending-verdict"

## The retry decision over one classified sample: settle returns to the
## caller, retry re-arms only on a demonstrated rejection/no-dispatch, and
## every pending class keeps waiting until the deadline fails the attempt —
## an unresolved placement is never re-armed onto its anchor.
func _placement_watch_action(watch: String) -> String:
	if watch == "":
		return "settle"
	if watch.begins_with("rejected:"):
		return "retry"
	return "keep-waiting"

func _rally_stored(building_id: int) -> bool:
	var snap: Dictionary = GrusBridge.building_snapshot(building_id)
	return int(snap.get("rally_x", -1)) == _rally_cell.x and int(snap.get("rally_y", -1)) == _rally_cell.y

## Exactly one friendly unit ringed, and its id is a live idle_worker_ids
## member — the idle navigation contract.
func _single_ringed_idle_worker() -> bool:
	var ringed := PackedInt32Array()
	for node in get_tree().get_nodes_in_group("unit_views"):
		var unit := node as Node3D
		var ring := unit.get_node_or_null("SelectionRing") as MeshInstance3D
		if ring != null and ring.visible:
			ringed.append(int(unit.get_meta("unit_id", -1)))
	if ringed.size() != 1:
		return false
	var idle: PackedInt32Array = GrusBridge.economy_snapshot().get("idle_worker_ids", PackedInt32Array())
	return idle.has(ringed[0])

## Sampled at the top of each frame, so a pose seen here was the one the
## previous frame drew.
func _note_worker_working() -> void:
	if _saw_worker_swing:
		return
	for node in get_tree().get_nodes_in_group("unit_views"):
		if str(node.get_meta("unit_kind", "")) == "Worker" and node.has_method("is_working") \
				and bool(node.call("is_working")):
			_saw_worker_working = true
			var sprite: Sprite3D = node.call("sprite")
			if sprite != null and sprite.is_visible_in_tree() and bool(node.call("showing_action")):
				_saw_worker_swing = true
				return

func _any_worker_working() -> bool:
	for node in get_tree().get_nodes_in_group("unit_views"):
		if str(node.get_meta("unit_kind", "")) == "Worker" and bool(node.call("is_working")):
			return true
	return false

func _session_phase_is(phase: String) -> bool:
	return str(GrusBridge.session_snapshot().get("phase", "")) == phase

## Pause through the real HUD button while Workers gather. Every Worker view
## must stop working and start no new swing over a stretch of fast frames
## (20x scales delta past a whole swing cycle per frame). Then Resume through
## the real button and the work cycle, a fresh swing included, must come back.
func _pause_freezes_worker_swings() -> bool:
	if not await _wait_until(_any_worker_working, 30.0, "no Worker view was working before the pause leg"):
		return false
	await _click_button(get_node("Main/HUD/PauseButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Paused"), 5.0, "the real Pause click never reached Paused"):
		return false
	if not await _wait_until(func(): return not _any_worker_working(), 5.0,
			"a Worker view kept working while Paused"):
		return false
	var actions := UnitView.actions_played
	for _frame in 30:
		await get_tree().process_frame
	if UnitView.actions_played != actions or _any_worker_working():
		_fail("Paused Worker views kept swinging (%d new action poses)" % (UnitView.actions_played - actions))
		return false
	await _click_button(get_node("Main/HUD/SessionPanel/ResumeButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Playing"), 5.0, "the real Resume click never returned to Playing"):
		return false
	if not await _wait_until(_any_worker_working, 30.0, "Worker views did not resume working after Resume"):
		return false
	return await _wait_until(func(): return UnitView.actions_played > actions, 30.0,
			"resumed Worker views never played a new swing")

## A real shift-click adds one live unit to the current selection — the
## controller's batch seam for the right-click resume path.
func _shift_click_view(view: Node3D) -> void:
	var march := _slow_for_input()
	var position := _camera.unproject_position(view.global_position)
	for pressed in [true, false]:
		var event := InputEventMouseButton.new()
		event.button_index = MOUSE_BUTTON_LEFT
		event.position = position
		event.pressed = pressed
		event.shift_pressed = true
		_push_input(event)
	await get_tree().process_frame
	await get_tree().process_frame
	_restore_march(march)

## Moves the real pointer to a cell centre so the armed placement preview
## samples the same read-only Rust `placement_preview` the click will use.
func _hover_world(cell: Vector2i) -> void:
	var march := _slow_for_input()
	_mouse_motion(_camera.unproject_position(Vector3(cell.x + 0.25, 0.0, cell.y + 0.25)))
	# _mouse_motion dispatched synchronously; the frames only sync the
	# ghost preview's rendered state.
	await get_tree().process_frame
	await get_tree().process_frame
	_restore_march(march)

## The explored valid Bunkhouse anchor farthest from the first site. Only the
## completion-handoff walk window depends on the choice: the anchor still
## comes from the read-only Rust preview against the live Research Center.
func _far_bunkhouse_anchor(research_center: Node3D, away_from: Vector2i) -> Vector2i:
	var rc_anchor := SmokeHelpers.footprint_anchor(research_center)
	var best := Vector2i(-1, -1)
	var best_distance := -1
	for offset in range(3, 10):
		for direction in [Vector2i.RIGHT, Vector2i.LEFT, Vector2i.DOWN, Vector2i.UP]:
			var candidate: Vector2i = rc_anchor + direction * offset
			if not bool(GrusBridge.placement_preview("Bunkhouse", candidate.x, candidate.y).get("valid", false)):
				continue
			var distance := (candidate - away_from).length_squared()
			if distance > best_distance:
				best_distance = distance
				best = candidate
	return best

## One real placement attempt with no selection: arm, hover, assert the real
## green ghost against the same read-only Rust preview the click uses, send
## exactly one left click, and wait for this generation's accepted ticket plus
## exactly one new build view. No retry — a refused or mis-tinted first click
## fails here.
func _place_once(button: Button, anchor: Vector2i, kind: String, pre_commit := Callable()) -> Node3D:
	var main := get_node("Main") as Node3D
	var preview_box := get_node("Main/PlacementPreview/Footprint") as MeshInstance3D
	if not await _clear_selection_for_placement():
		return null
	if not await _show_build_tile(button):
		return null
	await _click_button(button)
	if str(main.get("_placement_kind")) != kind:
		_fail("%s build tile did not arm placement with nothing selected" % kind)
		return null
	var preview: Dictionary = GrusBridge.placement_preview(kind, anchor.x, anchor.y)
	if not bool(preview.get("valid", false)):
		_fail("%s anchor %s is not a valid explored footprint: %s" % [kind, anchor, preview])
		return null
	# Same honest-framing rule as _place_building: recentre until the anchor's
	# click point is proven clickable so the ghost hover and dispatch click
	# share one real projection; the restore rides the click below. The
	# drain/jump inside rides input speed like the click itself.
	var projection_march := _slow_for_input()
	var projected := await _world_click_screen_visible(Vector2(anchor.x, anchor.y))
	_restore_march(projection_march)
	if projected == Vector2.INF:
		_fail("%s anchor %s never projected to an open clickable point" % [kind, anchor])
		return null
	await _hover_world(anchor)
	var material := preview_box.material_override as StandardMaterial3D
	if preview_box == null or not preview_box.visible or material == null \
			or not (material.albedo_color.g > 0.7 and material.albedo_color.r < 0.5):
		_fail("%s ghost at %s is not the green placement ghost: %s" % [
			kind, anchor, material.albedo_color if material != null else null])
		return null
	if not _selected_ids().is_empty() or int(main.get("selected_building_id")) > 0:
		_fail("%s placement was armed with a live selection: units=%s building=%d" % [
			kind, _selected_ids(), int(main.get("selected_building_id"))])
		return null
	var generation := int(main.get("_placement_generation"))
	var before := _placement_view_ids(kind)
	# pre_commit snapshots run inside the click's pre_dispatch — after the
	# buffered-input drain and recenter, immediately before dispatch — so no
	# frame can separate the snapshot from the click it describes. The same
	# slot re-verifies the empty selection the armed placement requires.
	var pre_dispatch := func() -> bool:
		if pre_commit.is_valid():
			pre_commit.call()
		return _selected_ids().is_empty() and int(main.get("selected_building_id")) <= 0
	if not await _click_world_visible(Vector2(anchor.x, anchor.y), MOUSE_BUTTON_LEFT, 0.25, pre_dispatch):
		return null
	if not await _wait_until(func():
			var verdict: Dictionary = main.get("_last_placement_verdict")
			return int(verdict.get("generation", -1)) == generation \
				and str(verdict.get("kind", "")) == kind \
				and bool(verdict.get("accepted", false)) \
				and _placement_view_ids(kind).size() == before.size() + 1 \
				and not _placement_request_pending(generation, kind) \
				and str(main.get("_placement_kind")) == "" \
				and not preview_box.visible,
			10.0, "one armed click did not produce one accepted %s site" % kind,
			func():
				return "generation=%d pending=%s verdict=%s views=%s status=%s" % [
					generation, str(main.get("_pending_placement_requests")),
					str(main.get("_last_placement_verdict")), str(_placement_view_ids(kind)),
					_controller_status_text()]):
		return null
	if not button.is_visible_in_tree() or str(main.get("_menu")) == "root":
		_fail("accepted %s placement closed its build submenu" % kind)
		return null
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) == kind \
				and not before.has(int(node.get_meta("building_id", -1))):
			_building_ids[int(node.get_meta("building_id", -1))] = true
			return node as Node3D
	_fail("accepted %s placement produced no new view outside the baseline" % kind)
	return null

## The shared SelectionLabel geometry contract: 384×34 px at font 13,
## shaped text inside that rect on both axes, inside the padded selection
## panel and clear of every other visible row. The same rect every building
## state renders into — never resized per state.
func _selection_label_fit_error(where: String) -> String:
	var label := get_node("Main/HUD/SelectionPanel/SelectionLabel") as Label
	var panel := get_node("Main/HUD/SelectionPanel") as Control
	var sockets := get_node("Main/HUD/SelectionPanel/QueueSockets") as Control
	var carry := get_node("Main/HUD/SelectionPanel/CarryBar") as Control
	var name_label := get_node("Main/HUD/SelectionPanel/SelectionName") as Control
	var health_bar := get_node("Main/HUD/SelectionPanel/HealthBar") as Control
	var health_label := get_node("Main/HUD/SelectionPanel/HealthLabel") as Control
	var carry_label := get_node("Main/HUD/SelectionPanel/CarryLabel") as Control
	if label == null or panel == null or sockets == null or carry == null \
			or name_label == null or health_bar == null or health_label == null \
			or carry_label == null:
		return "%s: selection panel controls are missing" % where
	var rect := label.get_global_rect()
	# The authored card is 384x34 at (112, 64) with the carry bar at y=104 and
	# the queue row at y=126. A two-line Label's engine minimum may round its
	# height up by a pixel; nothing may resize the width, move the rows or
	# grow the card beyond that rounding.
	if not is_equal_approx(rect.size.x, 384.0) \
			or rect.size.y < 34.0 or rect.size.y > 36.0:
		return "%s: SelectionLabel is %s, not the pinned 384x34" % [where, rect.size]
	if not label.position.is_equal_approx(Vector2(112.0, 64.0)) \
			or not carry.position.is_equal_approx(Vector2(112.0, 104.0)) \
			or not sockets.position.is_equal_approx(Vector2(112.0, 126.0)):
		return "%s: selection rows moved: label=%s carry=%s queue=%s" % [
			where, label.position, carry.position, sockets.position]
	if label.get_theme_font_size("font_size") != 13:
		return "%s: SelectionLabel font is %d, not 13" % [
			where, label.get_theme_font_size("font_size")]
	var shaped := SmokeHelpers.shaped_text_size(label)
	if shaped.x > rect.size.x + 0.5 or shaped.y > rect.size.y + 0.5:
		return "%s: shaped text %s does not fit SelectionLabel %s: \"%s\"" % [
			where, shaped, rect.size, label.text]
	if not panel.get_global_rect().grow(-8.0).encloses(rect):
		return "%s: SelectionLabel %s leaves the padded selection panel" % [where, rect]
	# Every other visible row the selected-site panel draws must stay clear:
	# the name/health rows above, the carry bar/label and the queue row.
	for control in [name_label, health_bar, health_label, carry, carry_label, sockets]:
		if control.visible and rect.intersects(control.get_global_rect()):
			return "%s: SelectionLabel overlaps the visible %s" % [where, control.name]
	return ""

## The building snapshot the controller handed to the HUD on the last rendered
## frame — the exact data behind SelectionLabel, not a newer live read.
func _rendered_building_snapshot() -> Dictionary:
	var main := get_node_or_null("Main")
	return main.get("_selected_building_snap") if main != null else {}

## One incomplete friendly site's rendered readout, checked against the exact
## building snapshot the controller handed to the HUD on the frame that
## rendered the label — never a newer live read. Pins the full two-line text,
## the live/frozen ETA and the shared label geometry. "" only while the whole
## state holds.
func _construction_label_error(building_id: int, cap: int, seconds: int, where: String) -> String:
	var main := get_node_or_null("Main")
	var label := get_node_or_null("Main/HUD/SelectionPanel/SelectionLabel") as Label
	if main == null or label == null:
		return "%s: selection surface is missing" % where
	if int(main.get("_selected_building_snap_id")) != building_id:
		return "%s: rendered snapshot is for %d, not %d" % [
			where, int(main.get("_selected_building_snap_id")), building_id]
	var snap: Dictionary = main.get("_selected_building_snap")
	if snap.is_empty():
		return "%s: rendered snapshot for %d is empty" % [where, building_id]
	if bool(snap.get("complete", true)):
		return "%s: site %d is already complete" % [where, building_id]
	var progress := float(snap.get("construction_progress", -1.0))
	var assigned := int(snap.get("builder_count", -1))
	var working := int(snap.get("working_builder_count", -1))
	var remaining := int(snap.get("construction_remaining_seconds", -2))
	if working > cap:
		return "%s: rendered working builder count %d exceeds the cap %d" % [
			where, working, cap]
	var expected := "Construction %d%%\nBuilders %d / %d · %d× speed" % [
		roundi(progress * 100.0), assigned, cap, working]
	if working == 0:
		expected += " · Waiting for workers" if assigned == 0 else " · Workers en route"
	elif remaining < 0:
		if remaining != -1:
			return "%s: frozen ETA is %d, not the -1 wire value" % [where, remaining]
		expected += " · —"
	else:
		var remaining_seconds := maxf(float(seconds) - progress * float(seconds), 0.0)
		var expected_eta := _expected_construction_eta(remaining_seconds, working, cap)
		if remaining != expected_eta:
			return "%s: snapshot ETA %d s is not ceil(%.2f builder-seconds / %d) = %d" % [
				where, remaining, remaining_seconds, mini(working, cap), expected_eta]
		expected += " · %d s left" % remaining
	if label.text != expected:
		return "%s: rendered label \"%s\" is not the exact snapshot line \"%s\"" % [
			where, label.text, expected]
	return _selection_label_fit_error(where)

## Matches Rust `construction_remaining_seconds`: subtracts 1e-4 before ceil so
## f32 fixed-tick drift just above an exact integer boundary does not round up.
func _expected_construction_eta(remaining_builder_seconds: float, working: int, cap: int) -> int:
	var seconds_at_rate := remaining_builder_seconds / float(mini(working, cap))
	return ceili(maxf(seconds_at_rate - 0.0001, 0.0))

## A completed friendly site restores the existing two-line panel — the
## completion line and rally/blocked row — with no builder line left behind,
## checked against the same snapshot the HUD rendered.
func _completed_label_error(building_id: int, where: String) -> String:
	var main := get_node_or_null("Main")
	var label := get_node_or_null("Main/HUD/SelectionPanel/SelectionLabel") as Label
	if main == null or label == null:
		return "%s: selection surface is missing" % where
	if int(main.get("_selected_building_snap_id")) != building_id:
		return "%s: rendered snapshot is for %d, not %d" % [
			where, int(main.get("_selected_building_snap_id")), building_id]
	var snap: Dictionary = main.get("_selected_building_snap")
	if snap.is_empty() or not bool(snap.get("complete", false)):
		return "%s: rendered snapshot for %d is not a completed site" % [where, building_id]
	if int(snap.get("builder_count", -1)) != 0 \
			or int(snap.get("working_builder_count", -1)) != 0 \
			or int(snap.get("construction_remaining_seconds", -1)) != 0:
		return "%s: completed site still reports builders: %s" % [where, snap]
	if label.text != "Construction complete\nRally: none" \
			or label.text.contains("Builders"):
		return "%s: completed label \"%s\" is not the restored panel" % [where, label.text]
	return _selection_label_fit_error(where)

## HPA-1348 construction journey: the single repeatable real-input
## construction acceptance leg. Nothing here writes gameplay directly —
## every placement, cancellation, gather order, selection, pause, resume and
## batch resume rides actual Godot input through the controller and bridge;
## Rust snapshots only assert. The leg runs at 1x so the walking, en-route,
## frozen and quarter-build windows stay observable (the caller restores its
## march speed).
func _run_construction_journey(research_center: Node3D) -> bool:
	var main := get_node("Main") as Node3D
	var label := get_node("Main/HUD/SelectionPanel/SelectionLabel") as Label
	var bunkhouse_button := get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button
	var preview_box := get_node("Main/PlacementPreview/Footprint") as MeshInstance3D
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var bunkhouse: Dictionary = catalogue.get("buildings", {}).get("Bunkhouse", {})
	var cap := int(catalogue.get("max_builders_per_site", -1))
	var seconds := int(bunkhouse.get("seconds", -1))
	var scrap_cost := int(bunkhouse.get("scrap", -1))
	if cap != 4 or seconds != 15 or scrap_cost != 50:
		_fail("construction catalogue is not the 4-builder / 15 s / 50 Scrap Bunkhouse: cap=%d seconds=%d scrap=%d" % [
			cap, seconds, scrap_cost])
		return false

	# --- no selection at all: no unit, no building ----------------------
	if not await _clear_selection_for_placement():
		return false
	await get_tree().process_frame
	if label.text != "Nothing selected":
		_fail("cleared selection does not read Nothing selected: \"%s\"" % label.text)
		return false
	var no_selection_train_error := _training_row_hidden_error("no selection")
	if not no_selection_train_error.is_empty():
		_fail(no_selection_train_error)
		return false

	# --- green valid ghost (capture), then the red invalid probe --------
	var buildings_before := get_tree().get_nodes_in_group("building_views").size()
	var scrap_before := int(GrusBridge.economy_snapshot().get("scrap", -1))
	if not await _show_build_tile(bunkhouse_button):
		return false
	await _click_button(bunkhouse_button)
	if str(main.get("_placement_kind")) != "Bunkhouse":
		_fail("Bunkhouse build tile did not arm placement with nothing selected")
		return false
	var valid_preview: Dictionary = GrusBridge.placement_preview(
		"Bunkhouse", _bunkhouse_anchor.x, _bunkhouse_anchor.y)
	if not bool(valid_preview.get("valid", false)):
		_fail("the authored Bunkhouse anchor is not a valid explored footprint: %s" % [valid_preview])
		return false
	await _hover_world(_bunkhouse_anchor)
	var material := preview_box.material_override as StandardMaterial3D
	if preview_box == null or not preview_box.visible or material == null \
			or not (material.albedo_color.g > 0.7 and material.albedo_color.r < 0.5):
		_fail("valid hover ghost is not the green placement ghost: %s" % [
			material.albedo_color if material != null else null])
		return false
	# Opt-in rendered evidence for the visual comparison: the armed green
	# ghost with no selection (Board B's state).
	var armed_capture := await _capture_at_1x("economy-construction-armed")
	if not armed_capture.is_empty():
		_fail(armed_capture)
		return false

	# --- red invalid placement spends and places nothing ----------------
	var occupied := SmokeHelpers.cell_of(research_center)
	var occupied_preview: Dictionary = GrusBridge.placement_preview(
		"Bunkhouse", occupied.x, occupied.y)
	if bool(occupied_preview.get("valid", true)) \
			or int(occupied_preview.get("reject_code", -1)) != REJECT_OCCUPIED:
		_fail("occupied cell preview is not the Occupied reject: %s" % [occupied_preview])
		return false
	await _hover_world(occupied)
	material = preview_box.material_override as StandardMaterial3D
	if preview_box == null or material == null or not preview_box.visible:
		_fail("occupied hover did not render the placement ghost")
		return false
	if not (material.albedo_color.r > 0.8 and material.albedo_color.g < 0.5):
		_fail("occupied hover ghost is not red: %s" % material.albedo_color)
		return false
	if not await _click_world_visible(Vector2(occupied.x, occupied.y), MOUSE_BUTTON_LEFT):
		return false
	if not _controller_status_text().begins_with("Can't build there"):
		_fail("invalid placement click did not refuse before dispatch: \"%s\"" % _controller_status_text())
		return false
	if int(GrusBridge.economy_snapshot().get("scrap", -1)) != scrap_before \
			or get_tree().get_nodes_in_group("building_views").size() != buildings_before:
		_fail("invalid placement click spent or placed: %s" % [_gather_wait_details(-1.0)])
		return false

	# --- a right-click cancels the armed placement without placing ------
	await _hover_world(_bunkhouse_anchor)
	var cancel_revision := int(GrusBridge.command_feedback_revision())
	if not await _click_world_visible(Vector2(_bunkhouse_anchor.x, _bunkhouse_anchor.y), MOUSE_BUTTON_RIGHT):
		return false
	if str(main.get("_placement_kind")) != "" or preview_box.visible:
		_fail("right-click did not cancel the armed placement")
		return false
	if str(main.get("_menu")) == "root" or not bunkhouse_button.is_visible_in_tree():
		_fail("right-click cancellation closed the open build submenu")
		return false
	if int(GrusBridge.command_feedback_revision()) != cancel_revision \
			or int(GrusBridge.economy_snapshot().get("scrap", -1)) != scrap_before \
			or get_tree().get_nodes_in_group("building_views").size() != buildings_before:
		_fail("right-click cancellation dispatched a command, spent or placed: %s" % [
			_gather_wait_details(-1.0)])
		return false

	# --- four gathering workers with Food/Coal sources ------------------
	# Scrap workers would move the stockpile during the paid-site windows;
	# the two Scrap sources stay untouched so the one-charge deduction is
	# exact. Every worker keeps a remembered resume source.
	var gather_jobs := [[1, 1], [2, 2], [3, 6], [4, 1]]
	for job in gather_jobs:
		var worker := _unit_view(job[0])
		var source := _resource_view(job[1])
		if worker == null or source == null:
			_fail("construction gather worker/source view missing for %s" % [job])
			return false
		await _click_view(worker, MOUSE_BUTTON_LEFT)
		await _click_view(source, MOUSE_BUTTON_RIGHT)
	if not await _wait_until(
			_construction_sources_ok.bind(gather_jobs), 15.0,
			"construction gatherers never took their authored sources",
			_construction_tasks_details.bind(gather_jobs)):
		return false
	if not await _wait_until(func():
			var task: Dictionary = GrusBridge.unit_task_snapshot(3)
			var amount := int(task.get("carry_amount", 0))
			return str(task.get("task", "")) == "Gathering" \
				and str(task.get("carry_kind", "")) == "Coal" \
				and amount > 0 and amount <= 2,
			12.0, "the sole Coal gatherer never staged a fresh carried load"):
		return false
	# Worker 3 is the sole Coal gatherer. This baseline plus the pre-commit
	# stockpile catches a deposit that lands before construction assignment;
	# the pre-commit carry is the amount assignment must preserve.
	var staged_coal_baseline := int(GrusBridge.economy_snapshot().get("coal", -1))
	var staged_precommit := {}
	var record_staged_precommit := func():
		var task: Dictionary = GrusBridge.unit_task_snapshot(3)
		staged_precommit["amount"] = int(task.get("carry_amount", 0))
		staged_precommit["kind"] = str(task.get("carry_kind", ""))
		staged_precommit["coal_stockpile"] = int(GrusBridge.economy_snapshot().get("coal", -1))

	# --- one green-ghost single-click placement with no selection ------
	# This is the paid site: one armed click, no retry, the same green ghost
	# the player sees, and four automatically dispatched gathering builders.
	var scrap_before_site := int(GrusBridge.economy_snapshot().get("scrap", -1))
	var bunkhouses_before := _placement_view_ids("Bunkhouse").size()
	var site_a := await _place_once(bunkhouse_button, _bunkhouse_anchor, "Bunkhouse", record_staged_precommit)
	if site_a == null:
		return false
	var site_a_id := int(site_a.get_meta("building_id"))
	if _placement_view_ids("Bunkhouse").size() != bunkhouses_before + 1:
		_fail("one armed click produced %d Bunkhouse sites, not one" % [
			_placement_view_ids("Bunkhouse").size() - bunkhouses_before])
		return false
	var scrap_after_site := int(GrusBridge.economy_snapshot().get("scrap", -1))
	if scrap_after_site != scrap_before_site - scrap_cost:
		_fail("placement charged %d Scrap once, not exactly %d: %d -> %d" % [
			scrap_before_site - scrap_after_site, scrap_cost, scrap_before_site, scrap_after_site])
		return false
	var fresh: Dictionary = GrusBridge.building_snapshot(site_a_id)
	if int(fresh.get("builder_count", -1)) != cap:
		_fail("placement did not assign all four gatherers: %s" % [fresh])
		return false
	if int(fresh.get("working_builder_count", -1)) != 0 \
			or int(fresh.get("construction_remaining_seconds", 0)) != -1:
		_fail("fresh site did not report four en-route builders and a frozen ETA: %s" % [fresh])
		return false
	# HPA-1206 live construction feedback while the four builders walk in: the
	# unfinished site shows its empty progress track and keeps dust silent
	# until a worker actually constructs.
	if not await _wait_until_at_1x(func():
			if not is_instance_valid(site_a):
				return false
			var model := site_a.get_node_or_null("Model") as Node3D
			if model == null:
				return false
			var bar := site_a.get_node_or_null("BuildProgressBar") as Node3D
			var fill := site_a.get_node_or_null("BuildProgressBar/Fill") as MeshInstance3D
			var dust := site_a.get_node_or_null("BuildDust") as CPUParticles3D
			return not bool(site_a.get("_complete")) \
				and SmokeHelpers.building_model_error(site_a, "Bunkhouse", false).is_empty() \
				and bar != null and bar.visible \
				and fill != null and not fill.visible \
				and is_equal_approx(float(site_a.get("_progress")), 0.0) \
				and dust != null and not dust.emitting,
			10.0, "the en-route Bunkhouse site never showed its empty progress track with dust idle",
			func(): return "model_err=\"%s\" progress=%s" % [
				SmokeHelpers.building_model_error(site_a, "Bunkhouse", false),
				str(site_a.get("_progress")) if is_instance_valid(site_a) else "freed"]):
		return false
	var job_sources := {}
	for job in gather_jobs:
		job_sources[job[0]] = job[1]
	# The staged load is worker 3's: the leg's sole Coal gatherer (source 6),
	# so no other worker can add Coal during the deposit proof.
	var staged_worker := 3
	var staged_source := int(job_sources[staged_worker])
	var staged_load := {}
	for worker_id in [1, 2, 3, 4]:
		var task: Dictionary = GrusBridge.unit_task_snapshot(worker_id)
		if int(task.get("building", -1)) != site_a_id \
				or str(task.get("task", "")) != "ToConstruction":
			_fail("worker %d was not dispatched from gathering to the site: %s" % [worker_id, task])
			return false
		if worker_id != staged_worker:
			continue
		var carried := int(task.get("carry_amount", 0))
		var expected := int(staged_precommit.get("amount", -1))
		if expected <= 0 or str(staged_precommit.get("kind", "")) != "Coal":
			_fail("worker 3 carried no Coal immediately before placement: %s" % [staged_precommit])
			return false
		if int(staged_precommit.get("coal_stockpile", -1)) != staged_coal_baseline:
			_fail("worker 3 deposited its staged Coal before construction assignment: baseline=%d precommit=%s" % [
				staged_coal_baseline, staged_precommit])
			return false
		if carried != expected or str(task.get("carry_kind", "")) != "Coal" or staged_source != 6:
			_fail("worker 3 did not preserve its pre-placement Coal load in construction: pre=%s task=%s" % [
				staged_precommit, task])
			return false
		staged_load = {
			"worker": staged_worker,
			"kind": "Coal",
			"amount": expected,
			"source": staged_source,
		}
	if staged_load.is_empty():
		_fail("worker 3 was not dispatched with its staged Coal load")
		return false

	# --- batch right-click appends without eviction or duplication ------
	# The four are still walking, so both workers are clickable in open
	# ground and the site already owns all four assignments: the sim must
	# accept the two-worker batch and never evict or duplicate a builder.
	# The assertion follows the sim verdict, not the controller's optimistic
	# "queued" status.
	if not await _select_unit(1):
		return false
	var second_builder := _unit_view(2)
	if second_builder == null:
		_fail("batch resume target worker 2 is missing")
		return false
	await _shift_click_view(second_builder)
	var batch_crew: Array = _selected_ids().duplicate()
	if batch_crew != [1, 2]:
		_fail("shift-click did not build the two-worker batch: %s" % [batch_crew])
		return false
	var batch_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(),
		_camera.unproject_position(site_a.global_position), MOUSE_BUTTON_RIGHT)
	if _controller_status_text() != "Construction resume queued":
		_fail("batch right-click on the site did not queue the resume: \"%s\"" % _controller_status_text())
		return false
	if not await _wait_until(func(): return int(GrusBridge.command_feedback_revision()) > batch_revision,
			10.0, "the two-worker batch resume produced no sim verdict",
			func(): return "%s; feedback=%s" % [
				_construction_tasks_details(gather_jobs), GrusBridge.command_feedback()]):
		return false
	if GrusBridge.command_feedback() != "Command accepted for 2 unit(s)":
		_fail("the two-worker batch resume verdict is not the accepted-two line: \"%s\"" % GrusBridge.command_feedback())
		return false
	if not await _wait_until(func():
			var batch: Dictionary = GrusBridge.building_snapshot(site_a_id)
			if int(batch.get("builder_count", -1)) != cap:
				return false
			for worker_id in [1, 2, 3, 4]:
				var task: Dictionary = GrusBridge.unit_task_snapshot(worker_id)
				if int(task.get("building", -1)) != site_a_id:
					return false
				if not ["ToConstruction", "Constructing"].has(str(task.get("task", ""))):
					return false
			return true, 5.0, "batch resume evicted, duplicated or dropped a builder",
			func(): return "%s; %s" % [
				GrusBridge.building_snapshot(site_a_id),
				_construction_tasks_details(gather_jobs)]):
		return false

	# --- second incomplete site waits while all four are committed ------
	# Placed while A's builders are still walking, so its zero staff is a
	# real capacity wait, not a race with A's completion.
	var far_anchor := _far_bunkhouse_anchor(research_center, _bunkhouse_anchor)
	if far_anchor.x < 0:
		_fail("no explored valid Bunkhouse anchor for the waiting second site")
		return false
	var scrap_before_waiting := int(GrusBridge.economy_snapshot().get("scrap", -1))
	var site_b := await _place_once(bunkhouse_button, far_anchor, "Bunkhouse")
	if site_b == null:
		return false
	var site_b_id := int(site_b.get_meta("building_id"))
	if int(GrusBridge.economy_snapshot().get("scrap", -1)) != scrap_before_waiting - scrap_cost:
		_fail("second placement did not charge exactly %d Scrap once" % scrap_cost)
		return false
	var waiting: Dictionary = GrusBridge.building_snapshot(site_b_id)
	if int(waiting.get("builder_count", -1)) != 0 \
			or int(waiting.get("working_builder_count", -1)) != 0 \
			or int(waiting.get("construction_remaining_seconds", 0)) != -1:
		_fail("second site was not left waiting while all four workers were committed: %s" % [waiting])
		return false
	await _select_building(site_b)
	if not await _wait_until(func():
			var rendered := _rendered_building_snapshot()
			return int(main.get("selected_building_id")) == site_b_id \
				and int(rendered.get("builder_count", -1)) == 0 \
				and int(rendered.get("working_builder_count", -1)) == 0 \
				and _construction_label_error(site_b_id, cap, seconds, "waiting site").is_empty(),
			5.0, "waiting site never rendered its exact builder line",
			func(): return _construction_label_error(site_b_id, cap, seconds, "waiting site")):
		return false
	var waiting_literal := "Construction 0%%\nBuilders 0 / %d · 0× speed · Waiting for workers" % cap
	if not await _wait_until(func(): return label.text == waiting_literal, 5.0,
			"waiting site label is not the literal waiting line: \"%s\"" % label.text):
		return false
	# Enemy presentation gets no builder line: the shared panel renders the
	# same incomplete-site data under Team 2 and keeps the old two-line
	# readout (presentation-only probe; the next frame restores the live
	# selection).
	var hostile: Dictionary = waiting.duplicate()
	hostile["team_id"] = 2
	var no_units: Array[int] = []
	get_node("Main/HUD").call("refresh_selection", no_units, site_b_id, hostile, {}, {}, -1.0, -1.0)
	if label.text != "Construction 0%\nRally: none":
		_fail("enemy incomplete site rendered a builder line: \"%s\"" % label.text)
		return false
	await get_tree().process_frame

	# Re-select the site while its builders still walk in: the origin is
	# clear and the paused/live readouts below then render without a click
	# that the Paused card's Resume button would intercept.
	await _select_building(site_a)
	if not await _wait_until(func():
			return int(main.get("selected_building_id")) == site_a_id, 5.0,
			"the site could not be selected while its builders walked in"):
		return false

	# --- four working: distinct perimeter slots and the quarter rate ----
	if not await _wait_until(func():
			return int(GrusBridge.building_snapshot(site_a_id).get("working_builder_count", 0)) == cap,
			15.0, "the four gatherers never all worked the site"):
		return false
	var slots_error := _construction_slots_error(site_a_id, _bunkhouse_anchor, 2, 2, [1, 2, 3, 4])
	if not slots_error.is_empty():
		_fail(slots_error)
		return false
	var four_working: Dictionary = GrusBridge.building_snapshot(site_a_id)
	var progress_seconds := float(four_working.get("construction_progress", -1.0)) * float(seconds)
	var remaining_builder_seconds := maxf(float(seconds) - progress_seconds, 0.0)
	var expected_quarter_seconds := remaining_builder_seconds / float(cap)
	var eta := int(four_working.get("construction_remaining_seconds", -2))
	var expected_eta := _expected_construction_eta(remaining_builder_seconds, cap, cap)
	if remaining_builder_seconds <= 0.0:
		_fail("four-working snapshot already shows the site finished: %s" % [four_working])
		return false
	if eta != expected_eta:
		_fail("snapshot ETA %d s is not ceil(%.2f remaining builder-seconds / %d) = %d: %s" % [
			eta, remaining_builder_seconds, cap, expected_eta, four_working])
		return false
	var quarter_elapsed := float(GrusBridge.wave_snapshot().get("elapsed_seconds", -1.0))
	print("GRUS_ECONOMY_CONSTRUCTION_FOUR_WORKING progress=%.3f remaining_builder_seconds=%.2f eta=%d elapsed=%.2f" % [
		float(four_working.get("construction_progress", -1.0)), remaining_builder_seconds, eta,
		quarter_elapsed])
	# Continuous physics-frame completion observation from this baseline,
	# across every later awaited input. The prediction is bracketed by the
	# last incomplete and first complete sim-elapsed samples (one fixed tick
	# of quantization plus the actual sampling gap), never a flat tolerance:
	# a wrong rate finishes after the bracket end or before its start.
	var completion_probe := {"last_incomplete": -1.0, "first_complete": -1.0}
	var completion_observer := func():
		if float(completion_probe["first_complete"]) >= 0.0:
			return
		var elapsed := float(GrusBridge.wave_snapshot().get("elapsed_seconds", -1.0))
		if _building_complete_at(site_a_id):
			completion_probe["first_complete"] = elapsed
		else:
			completion_probe["last_incomplete"] = elapsed
	get_tree().physics_frame.connect(completion_observer)
	if not await _wait_until(func():
			var rendered := _rendered_building_snapshot()
			return int(main.get("selected_building_id")) == site_a_id \
				and int(rendered.get("working_builder_count", 0)) == cap \
				and int(rendered.get("construction_remaining_seconds", -1)) >= 0 \
				and _construction_label_error(site_a_id, cap, seconds, "four-working site").is_empty() \
				and _construction_presentation_error(site_a, true, "four-working site").is_empty(),
			5.0, "four-working site never rendered its exact live speed/ETA line and in-world build feedback",
			func(): return "%s; presentation=\"%s\"; selected=%d text=\"%s\"" % [
				_construction_label_error(site_a_id, cap, seconds, "four-working site"),
				_construction_presentation_error(site_a, true, "four-working site"),
				int(main.get("selected_building_id")), label.text]):
		return false
	# HPA-1206 live mid-build picking: an opaque site texel still resolves to
	# the unfinished view through the controller's own building pick path.
	var live_model := site_a.get_node("Model") as Node3D
	var live_site_sprite := live_model.get_node_or_null("SiteSprite") as Sprite3D
	var live_rise := live_model.get_node_or_null("RiseSprite") as Sprite3D
	if live_site_sprite == null or live_rise == null:
		_fail("four-working Bunkhouse Model is missing SiteSprite or RiseSprite")
		return false
	var building_script: Script = site_a.get_script()
	var site_top: Vector2 = building_script.opaque_top_pixels(live_site_sprite.texture)
	if site_top == Vector2.INF:
		_fail("four-working Bunkhouse site sprite exposes no opaque pixel for the pick probe")
		return false
	var site_pick_world: Vector3 = live_site_sprite.global_transform \
			* building_script.sprite_local_from_pixel(live_site_sprite, site_top + Vector2(0.0, 0.5))
	var site_pick_hit: Dictionary = main.call("_building_hit_at", _camera.unproject_position(site_pick_world), 0)
	if (site_pick_hit.get("view") as Node3D) != site_a \
			or is_inf(float(site_pick_hit.get("depth", INF))):
		_fail("mid-build click picking missed the live Bunkhouse site: %s" % str(site_pick_hit))
		return false
	var baseline_rise_cut := live_rise.region_rect.position.y
	# Opt-in rendered evidence for the visual comparison: the selected site
	# with four working builders and its live speed/ETA line (Board C's
	# state, at the smoke's pinned viewport).
	var working_capture := await _capture_at_1x("economy-construction-four-working")
	if not working_capture.is_empty():
		_fail(working_capture)
		return false

	# --- Paused freezes progress and reuses the em-dash ETA -------------
	await _click_button(get_node("Main/HUD/PauseButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Paused"), 5.0,
			"the real Pause click never reached Paused"):
		return false
	if not await _wait_until_at_1x(func():
			return _construction_presentation_error(site_a, false, "paused site").is_empty(),
			5.0, "Paused did not stop BuildDust on the live Bunkhouse site",
			func(): return _construction_presentation_error(site_a, false, "paused site")):
		return false
	var frozen_progress := _construction_progress(site_a_id)
	var frozen_view_progress := float(site_a.get("_progress"))
	var frozen_rise := (site_a.get_node("Model") as Node3D).get_node_or_null("RiseSprite") as Sprite3D
	var frozen_fill := site_a.get_node("BuildProgressBar/Fill") as MeshInstance3D
	if frozen_rise == null or frozen_fill == null:
		_fail("paused Bunkhouse view lost its RiseSprite or BuildProgressBar fill")
		return false
	var frozen_rise_cut := frozen_rise.region_rect.position.y
	var frozen_fill_scale := frozen_fill.scale.x if frozen_fill.visible else 0.0
	for _frame in 12:
		await get_tree().process_frame
	if not is_equal_approx(_construction_progress(site_a_id), frozen_progress):
		_fail("construction progress advanced while Paused")
		return false
	var paused: Dictionary = GrusBridge.building_snapshot(site_a_id)
	if int(paused.get("working_builder_count", 0)) != cap \
			or int(paused.get("construction_remaining_seconds", 0)) != -1:
		_fail("paused site does not keep its working builders with a frozen ETA: %s" % [paused])
		return false
	if not await _wait_until(func():
			var rendered := _rendered_building_snapshot()
			return int(rendered.get("working_builder_count", 0)) == cap \
				and int(rendered.get("construction_remaining_seconds", 0)) == -1 \
				and _construction_label_error(site_a_id, cap, seconds, "paused site").is_empty(),
			5.0, "paused site never rendered the exact em-dash frozen ETA",
			func(): return _construction_label_error(site_a_id, cap, seconds, "paused site")):
		return false
	await _click_button(get_node("Main/HUD/SessionPanel/ResumeButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Playing"), 5.0,
			"the real Resume click never returned to Playing"):
		return false
	if not await _wait_until(func(): return _construction_progress(site_a_id) > frozen_progress, 10.0,
			"construction progress never resumed"):
		return false
	# HPA-1206 live resumed feedback: BuildDust restarts, the RiseSprite clip
	# advances bottom-up and the progress fill grows past the frozen state.
	var resume_view_probe := {"last_mid": "no mid-build sample"}
	if not await _wait_until_at_1x(func():
			if not is_instance_valid(site_a):
				resume_view_probe["last_mid"] = "view freed"
				return false
			if bool(site_a.get("_complete")):
				resume_view_probe["after_complete"] = "completed at progress %s" % str(site_a.get("_progress"))
				return false
			var view_progress := float(site_a.get("_progress"))
			if view_progress <= frozen_view_progress:
				resume_view_probe["last_mid"] = "progress %.3f not past frozen %.3f" % [view_progress, frozen_view_progress]
				return false
			var presentation := _construction_presentation_error(site_a, true, "resumed site")
			if not presentation.is_empty():
				resume_view_probe["last_mid"] = presentation
				return false
			var resumed_model := site_a.get_node_or_null("Model") as Node3D
			var resumed_rise := resumed_model.get_node_or_null("RiseSprite") as Sprite3D if resumed_model != null else null
			var resumed_fill := site_a.get_node_or_null("BuildProgressBar/Fill") as MeshInstance3D
			if resumed_rise == null or resumed_fill == null:
				resume_view_probe["last_mid"] = "missing RiseSprite or Fill at progress %.3f" % view_progress
				return false
			if resumed_rise.region_rect.position.y >= frozen_rise_cut:
				resume_view_probe["last_mid"] = "cut %.1f not below frozen %.1f at progress %.3f" % [
					resumed_rise.region_rect.position.y, frozen_rise_cut, view_progress]
				return false
			if resumed_rise.region_rect.position.y >= baseline_rise_cut:
				resume_view_probe["last_mid"] = "cut %.1f not below baseline %.1f at progress %.3f" % [
					resumed_rise.region_rect.position.y, baseline_rise_cut, view_progress]
				return false
			if resumed_fill.scale.x <= frozen_fill_scale:
				resume_view_probe["last_mid"] = "fill %.3f not past frozen %.3f at progress %.3f" % [
					resumed_fill.scale.x, frozen_fill_scale, view_progress]
				return false
			resume_view_probe["last_mid"] = "ok at progress %.3f cut %.1f (frozen cut %.1f fill %.3f frozen %.3f)" % [
				view_progress, resumed_rise.region_rect.position.y, frozen_rise_cut,
				resumed_fill.scale.x, frozen_fill_scale]
			return true,
			5.0, "resumed live Bunkhouse never advanced its RiseSprite clip and progress fill",
			func(): return "probe=%s after=\"%s\" progress=%s frozen=%.3f baseline_cut=%.0f" % [
				resume_view_probe["last_mid"], str(resume_view_probe.get("after_complete", "")),
				str(site_a.get("_progress")) if is_instance_valid(site_a) else "freed",
				frozen_view_progress, baseline_rise_cut]):
		return false
	# The live four-working line (speed and countdown) must render exactly
	# while the site stays selected after Resume.
	if not await _wait_until(func():
			var rendered := _rendered_building_snapshot()
			return int(rendered.get("working_builder_count", 0)) == cap \
				and int(rendered.get("construction_remaining_seconds", -1)) >= 0 \
				and _construction_label_error(site_a_id, cap, seconds, "four-working site").is_empty(),
			5.0, "resumed four-working site never rendered its exact live speed/ETA line",
			func(): return _construction_label_error(site_a_id, cap, seconds, "four-working site")):
		return false

	# --- completion handoff: the four builders go to the waiting site --
	# B is selected before A completes, so the handoff's en-route state
	# renders without another click.
	await _select_building(site_b)
	if not await _wait_until(func():
			return int(main.get("selected_building_id")) == site_b_id, 5.0,
			"the waiting site could not be selected for the handoff readout"):
		return false
	var incomplete_train_error := _training_row_hidden_error("incomplete Bunkhouse")
	if not incomplete_train_error.is_empty():
		_fail(incomplete_train_error)
		return false
	# The completion observation started at the four-working baseline and ran
	# continuously through every awaited input above (label, capture, pause,
	# resume, selection). Its bracketing samples are independent of this wait.
	if not await _wait_until(func(): return float(completion_probe["first_complete"]) >= 0.0, 20.0,
			"the observed four-builder site never completed",
			func(): return "probe=%s snap=%s" % [
				str(completion_probe), str(GrusBridge.building_snapshot(site_a_id))]):
		get_tree().physics_frame.disconnect(completion_observer)
		return false
	get_tree().physics_frame.disconnect(completion_observer)
	var last_incomplete := float(completion_probe["last_incomplete"])
	var first_complete := float(completion_probe["first_complete"])
	var sample_gap := first_complete - last_incomplete
	if last_incomplete < 0.0 or first_complete < last_incomplete:
		_fail("completion framing is malformed: last incomplete %.3f, first complete %.3f" % [
			last_incomplete, first_complete])
		return false
	var predicted_completion := quarter_elapsed + expected_quarter_seconds
	# One 20 Hz fixed tick of quantization; the observed bracket itself
	# carries the actual sampling gap, so a 5×/3×/1× rate cannot hide.
	var quantization := 0.05
	if predicted_completion < last_incomplete - quantization - 0.001:
		_fail("four builders ran slower than the prediction: predicted %.3f, last incomplete %.3f, first complete %.3f, sample gap %.3f (remaining builder-seconds %.2f / %d)" % [
			predicted_completion, last_incomplete, first_complete, sample_gap,
			remaining_builder_seconds, cap])
		return false
	if predicted_completion > first_complete + 0.001:
		_fail("four builders ran faster than the prediction: predicted %.3f, last incomplete %.3f, first complete %.3f, sample gap %.3f (remaining builder-seconds %.2f / %d)" % [
			predicted_completion, last_incomplete, first_complete, sample_gap,
			remaining_builder_seconds, cap])
		return false
	# HPA-1206 completion cleanup: the finished Bunkhouse swaps off the site
	# Model, hides BuildProgressBar and stops BuildDust.
	if not await _wait_until_at_1x(func():
			if not is_instance_valid(site_a):
				return false
			var bar := site_a.get_node_or_null("BuildProgressBar") as Node3D
			var dust := site_a.get_node_or_null("BuildDust") as CPUParticles3D
			return SmokeHelpers.building_model_error(site_a, "Bunkhouse", true).is_empty() \
				and bar != null and not bar.visible \
				and dust != null and not dust.emitting,
			10.0, "completed Bunkhouse left its progress bar, dust, or site model behind",
			func(): return "model_err=\"%s\" bar=%s dust=%s" % [
				SmokeHelpers.building_model_error(site_a, "Bunkhouse", true),
				str((site_a.get_node("BuildProgressBar") as Node3D).visible) if is_instance_valid(site_a) else "freed",
				str((site_a.get_node("BuildDust") as CPUParticles3D).emitting) if is_instance_valid(site_a) else "freed"]):
		return false
	if not await _wait_until(func():
			return int(GrusBridge.building_snapshot(site_b_id).get("builder_count", 0)) == cap,
			10.0, "completed site's builders never handed off to the waiting site",
			func(): return "A=%s B=%s" % [
				GrusBridge.building_snapshot(site_a_id), GrusBridge.building_snapshot(site_b_id)]):
		return false
	# Observe the uniquely identifiable staged load from before B completes:
	# worker 3 is the leg's sole Coal gatherer, so the exact Coal credit is
	# attributable to its preserved load. At setup the worker must be assigned
	# to the still-incomplete handoff site; its first task after construction
	# must be the ToDropoff carrying that same kind/amount/source, recorded in
	# the same sample as B's completion and the Coal baseline.
	var staged_handoff: Dictionary = GrusBridge.unit_task_snapshot(staged_worker)
	var staged_handoff_task := str(staged_handoff.get("task", ""))
	if int(staged_handoff.get("building", -1)) != site_b_id \
			or not ["ToConstruction", "Constructing"].has(staged_handoff_task):
		_fail("worker 3 is not assigned to the staged handoff site %d: %s" % [
			site_b_id, staged_handoff])
		return false
	if int(staged_handoff.get("carry_amount", -1)) != int(staged_load["amount"]) \
			or str(staged_handoff.get("carry_kind", "")) != str(staged_load["kind"]):
		_fail("worker 3 lost its staged Coal load on the completion handoff: %s" % [staged_handoff])
		return false
	if bool(GrusBridge.building_snapshot(site_b_id).get("complete", true)):
		_fail("the staged handoff site was already complete at probe setup: %s" % [
			GrusBridge.building_snapshot(site_b_id)])
		return false
	var staged_probe := {
		"release": {},
		"release_site_complete": false,
		"coal_before": -1,
		"unloaded": false,
		"unloaded_task": "",
		"coal_after": -1,
		"returned": false,
		"returned_task": "",
	}
	var staged_observer := func():
		if bool(staged_probe["returned"]):
			return
		var task: Dictionary = GrusBridge.unit_task_snapshot(staged_worker)
		var task_name := str(task.get("task", ""))
		if staged_probe["release"].is_empty():
			if task_name == "ToConstruction" or task_name == "Constructing":
				return
			# One sample carries all three facts: the first release task, the
			# handoff site's completion at that release, and the Coal baseline
			# before any possible unload.
			staged_probe["release"] = task.duplicate()
			staged_probe["release_site_complete"] = bool(
				GrusBridge.building_snapshot(site_b_id).get("complete", false))
			staged_probe["coal_before"] = int(GrusBridge.economy_snapshot().get("coal", -1))
			return
		if not bool(staged_probe["unloaded"]):
			if int(task.get("carry_amount", -1)) == 0:
				staged_probe["unloaded"] = true
				staged_probe["unloaded_task"] = task_name
				staged_probe["coal_after"] = int(GrusBridge.economy_snapshot().get("coal", -1))
			return
		if int(task.get("source", -1)) == int(staged_load["source"]) \
				and ["ToSource", "Gathering"].has(task_name):
			staged_probe["returned"] = true
			staged_probe["returned_task"] = task_name
	get_tree().physics_frame.connect(staged_observer)
	await get_tree().process_frame
	var handoff: Dictionary = GrusBridge.building_snapshot(site_b_id)
	if int(handoff.get("working_builder_count", -1)) != 0:
		_fail("handoff builders had arrived before the en-route read: %s" % [handoff])
		return false
	var en_route_literal := "Construction 0%%\nBuilders %d / %d · 0× speed · Workers en route" % [cap, cap]
	if not await _wait_until(func():
			return int(main.get("selected_building_id")) == site_b_id \
				and label.text == en_route_literal \
				and _construction_label_error(site_b_id, cap, seconds, "handoff site").is_empty(),
			5.0, "handoff site never rendered the literal en-route line: \"%s\"" % label.text,
			func(): return _construction_label_error(site_b_id, cap, seconds, "handoff site")):
		return false

	# --- completed panel restores the old two-line readout --------------
	await _select_building(site_a)
	if not await _wait_until(func():
			return int(main.get("selected_building_id")) == site_a_id \
				and _completed_label_error(site_a_id, "completed site").is_empty(),
			10.0, "completed site never restored its two-line panel",
			func(): return _completed_label_error(site_a_id, "completed site")):
		return false
	var non_producer_train_error := _training_row_hidden_error("completed Bunkhouse")
	if not non_producer_train_error.is_empty():
		_fail(non_producer_train_error)
		return false
	if not await _wait_until_at_1x(func():
			return is_instance_valid(site_a) and site_a.get_node_or_null("FadingSite") == null,
			5.0, "completed Bunkhouse never freed its fading construction site"):
		return false

	# --- handoff site works at the handoff speed and completes ----------
	await _select_building(site_b)
	if not await _wait_until(func(): return _completed_label_error(site_b_id, "handoff site").is_empty(), 25.0,
			"handoff site never completed with its four builders",
			func(): return "%s; %s" % [
				GrusBridge.building_snapshot(site_b_id),
				_construction_label_error(site_b_id, cap, seconds, "handoff site")]):
		return false

	# --- uniquely identifiable preserved load: release, credit, return ---
	# The staged Coal load was observed from before B completed. Its first
	# release must happen with the handoff site complete and be the ToDropoff
	# carrying the same load from the same remembered source; the unload must
	# bank exactly that many Coal before worker 3 can gather again, then it
	# must return to source 6.
	if not await _wait_until(func():
			var release: Dictionary = staged_probe["release"]
			if release.is_empty():
				return false
			if not bool(staged_probe["release_site_complete"]) \
					or not _staged_release_error(staged_load, release).is_empty():
				return true
			return bool(staged_probe["returned"]),
			25.0, "the staged Coal load never completed its release/dropoff/return journey",
			func(): return "staged=%s probe=%s task=%s" % [
				str(staged_load), str(staged_probe),
				str(GrusBridge.unit_task_snapshot(staged_worker))]):
		get_tree().physics_frame.disconnect(staged_observer)
		return false
	get_tree().physics_frame.disconnect(staged_observer)
	if not bool(staged_probe["release_site_complete"]):
		_fail("worker 3 was released before its handoff site completed: %s" % [staged_probe])
		return false
	var staged_error := _staged_release_error(staged_load, staged_probe["release"])
	if not staged_error.is_empty():
		_fail(staged_error)
		return false
	if int(staged_probe["coal_before"]) < 0 or not bool(staged_probe["unloaded"]):
		_fail("the staged Coal load was never observed unloading: %s" % [staged_probe])
		return false
	if not ["ToSource", "Gathering"].has(str(staged_probe["unloaded_task"])):
		_fail("the staged Coal unload left an unexpected %s task" % str(staged_probe["unloaded_task"]))
		return false
	if int(staged_probe["coal_after"]) != int(staged_probe["coal_before"]) + int(staged_load["amount"]):
		_fail("staged Coal delivery credited %d Coal, not exactly %d (before %d, after %d)" % [
			int(staged_probe["coal_after"]) - int(staged_probe["coal_before"]),
			int(staged_load["amount"]), int(staged_probe["coal_before"]),
			int(staged_probe["coal_after"])])
		return false
	if not bool(staged_probe["returned"]):
		_fail("worker 3 never returned to source %d after its staged Coal deposit: %s" % [
			int(staged_load["source"]), str(staged_probe)])
		return false
	# Every builder still returns to the source it left.
	if not await _wait_until(_construction_sources_ok.bind(gather_jobs), 20.0,
			"released builders never returned to their original sources",
			_construction_tasks_details.bind(gather_jobs)):
		return false

	# --- production Restart from a selected site clears every transient --
	# Result-only visibility is covered by the lifecycle smoke; emitting the
	# real button's signal still travels signal → _on_restart_pressed →
	# _restart_match (the same path the player's click takes), never a
	# test-only reset.
	if int(main.get("selected_building_id")) != site_b_id:
		_fail("Restart cleanup proof must start with the completed site selected")
		return false
	var restart_button := get_node("Main/HUD/SessionPanel/RestartButton") as Button
	restart_button.pressed.emit()
	if not await _wait_until(func():
			return _session_phase_is("Start") \
				and int(main.get("selected_building_id")) <= 0 \
				and _selected_ids().is_empty() \
				and _rendered_building_snapshot().is_empty(),
			5.0, "production Restart left a stale selection or rendered snapshot",
			func(): return "phase=%s selected=%d units=%s snap_id=%d" % [
				str(GrusBridge.session_snapshot().get("phase", "?")),
				int(main.get("selected_building_id")), str(_selected_ids()),
				int(main.get("_selected_building_snap_id"))]):
		return false
	if not await _wait_until(func(): return label.text == "Nothing selected", 5.0,
			"production Restart left a stale readout before any deselection input: \"%s\"" % label.text):
		return false
	if not GrusBridge.building_snapshot(site_a_id).is_empty() \
			or not GrusBridge.building_snapshot(site_b_id).is_empty():
		_fail("production Restart kept the old construction-site snapshots")
		return false
	for worker_id in [1, 2, 3, 4]:
		var task: Dictionary = GrusBridge.unit_task_snapshot(worker_id)
		if str(task.get("task", "")) != "Idle" or int(task.get("building", -1)) != -1:
			_fail("production Restart left worker %d with a construction task: %s" % [
				worker_id, task])
			return false
	if get_tree().get_nodes_in_group("building_views").size() != SmokeHelpers.survival_building_count():
		_fail("production Restart did not reseed the %d-building survival fixture" % SmokeHelpers.survival_building_count())
		return false
	# HPA-1206 Restart cleanup: the old construction-site views are gone and
	# every reseeded fixture view settles to a hidden progress bar with dust
	# off and no rising sprite.
	var restart_view_probe := {"error": ""}
	if not await _wait_until_at_1x(func():
			restart_view_probe["error"] = ""
			if SmokeHelpers.building_view(get_tree(), site_a_id) != null \
					or SmokeHelpers.building_view(get_tree(), site_b_id) != null:
				restart_view_probe["error"] = "an old construction-site view is still alive"
				return false
			for node in get_tree().get_nodes_in_group("building_views"):
				var view := node as Node3D
				if view == null:
					continue
				var bar := view.get_node_or_null("BuildProgressBar") as Node3D
				var dust := view.get_node_or_null("BuildDust") as CPUParticles3D
				var model := view.get_node_or_null("Model") as Node3D
				if bar == null or dust == null or model == null or bar.visible or dust.emitting \
						or model.get_node_or_null("RiseSprite") != null:
					restart_view_probe["error"] = "fresh %s view has bar=%s dust=%s model=%s rise=%s" % [
						str(view.get_meta("building_kind", "?")),
						str(bar == null or bar.visible), str(dust == null or dust.emitting),
						str(model == null), str(model != null and model.get_node_or_null("RiseSprite") != null)]
					return false
			return true,
			10.0, "production Restart left construction build feedback or unsettled views",
			func(): return str(restart_view_probe["error"])):
		return false
	print("GRUS_ECONOMY_CONSTRUCTION_OK cap=%d seconds=%d scrap=%d eta=%d quarter_seconds=%.2f predicted_completion=%.2f last_incomplete=%.2f first_complete=%.2f sample_gap=%.3f staged_coal=%d" % [
		cap, seconds, scrap_cost, eta, expected_quarter_seconds, predicted_completion,
		last_incomplete, first_complete, sample_gap, int(staged_load["amount"])])
	return true

## Every listed builder still reports a gather task on its authored source:
## the remembered resume target after the construction releases.
func _construction_sources_ok(jobs: Array) -> bool:
	for job in jobs:
		var task: Dictionary = GrusBridge.unit_task_snapshot(job[0])
		if int(task.get("source", -1)) != job[1] \
				or not ["ToSource", "Gathering", "ToDropoff"].has(str(task.get("task", ""))):
			return false
	return true

func _construction_tasks_details(jobs: Array) -> String:
	var parts := PackedStringArray()
	for job in jobs:
		parts.append("%d:%s" % [job[0], GrusBridge.unit_task_snapshot(job[0])])
	return "; ".join(parts)

## The uniquely identifiable staged load's first release must be a ToDropoff
## carrying exactly the kind, amount and remembered source it was pulled with.
func _staged_release_error(staged: Dictionary, release: Dictionary) -> String:
	if str(release.get("task", "")) != "ToDropoff":
		return "the staged %s load's first release task is %s, not ToDropoff: %s" % [
			str(staged["kind"]), str(release.get("task", "")), release]
	if str(release.get("carry_kind", "")) != str(staged["kind"]):
		return "the staged release carries %s, not %s: %s" % [
			str(release.get("carry_kind", "")), str(staged["kind"]), release]
	if int(release.get("carry_amount", -1)) != int(staged["amount"]):
		return "the staged release carries %d, not the preserved %d %s: %s" % [
			int(release.get("carry_amount", -1)), int(staged["amount"]),
			str(staged["kind"]), release]
	if int(release.get("source", -1)) != int(staged["source"]):
		return "the staged release remembers source %d, not %d: %s" % [
			int(release.get("source", -1)), int(staged["source"]), release]
	return ""

## Four arrived builders must stand on four distinct immediate-perimeter
## cells of the site (the sim's slot reservations own the distinctness).
func _construction_slots_error(site_id: int, anchor: Vector2i, width: int, height: int,
		workers: Array) -> String:
	var cells := {}
	for worker_id in workers:
		var task: Dictionary = GrusBridge.unit_task_snapshot(worker_id)
		if str(task.get("task", "")) != "Constructing" or int(task.get("building", -1)) != site_id:
			return "worker %d is not constructing site %d: %s" % [worker_id, site_id, task]
		var cell := Vector2i(int(task.get("pos_x", -999)), int(task.get("pos_y", -999)))
		var interior := cell.x >= anchor.x and cell.x < anchor.x + width \
			and cell.y >= anchor.y and cell.y < anchor.y + height
		var in_ring := cell.x >= anchor.x - 1 and cell.x <= anchor.x + width \
			and cell.y >= anchor.y - 1 and cell.y <= anchor.y + height
		if interior or not in_ring:
			return "worker %d stands off the site's perimeter: %s" % [worker_id, cell]
		cells[cell] = true
	if cells.size() != workers.size():
		return "builders share %d slots for %d workers: %s" % [
			cells.size(), workers.size(), str(cells.keys())]
	return ""

func _run() -> void:
	_start_ms = Time.get_ticks_msec()
	get_tree().process_frame.connect(_note_worker_working)
	var actions_before := UnitView.actions_played
	# Test-only injection knobs. They alter only real-input coordinates or add
	# a real rejected UI command; they never write selection or gameplay.
	_staging_click_miss_remaining = OS.get_environment(
		"GRUS_ECONOMY_STAGING_MISS_CLICKS").to_int()
	_staging_click_miss_all = OS.get_environment("GRUS_ECONOMY_STAGING_MISS_ALL") == "1"
	_staging_vanish_probe = OS.get_environment("GRUS_ECONOMY_STAGING_VANISH_PROBE") == "1"
	_staging_reject_interleave_remaining = OS.get_environment(
		"GRUS_ECONOMY_STAGING_REJECT_INTERLEAVE").to_int()
	var journey_size := _journey_viewport_size()
	if journey_size == Vector2i.ZERO:
		return
	var window := get_window()
	window.content_scale_size = journey_size
	window.size = journey_size
	await get_tree().process_frame

	var viewport_size := get_viewport().get_visible_rect().size
	if viewport_size != Vector2(journey_size):
		_fail("economy smoke viewport did not resize to the requested %s: %s" % [
			journey_size, viewport_size])
		return
	_camera = get_node("Main/Camera3D") as Camera3D
	_authored_camera_transform = _camera.global_transform
	_authored_camera_size = _camera.size
	_compute_layout_anchors()

	if not GrusBridge.set_sim_speed(_march_speed()):
		_fail("failed to accelerate Bevy virtual time")
		return

	if not await _wait_until_at_1x(_fixture_views_settled, 20.0,
			"skirmish startup never settled to 4 units / %d buildings / %d resources" % [
				SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count()]):
		return

	# Explored city at boot (HPA-1108): the walled city's interior is
	# Explored (state 1, not Visible) at Start, including the northwest
	# expansion salvage the Depot delivery leg later gathers from.
	var boot_salvage := _resource_view(FAR_SALVAGE_ID)
	if boot_salvage == null:
		_fail("northwest expansion salvage view is missing at boot")
		return
	var boot_salvage_cell := SmokeHelpers.cell_of(boot_salvage)
	var boot_salvage_state := _cell_state(boot_salvage_cell)
	if boot_salvage_state != 1:
		_fail("inner salvage at %s booted fog state %d, expected Explored (1)" % [
			boot_salvage_cell, boot_salvage_state])
		return
	if not boot_salvage.is_visible_in_tree():
		_fail("boot-explored inner salvage view is hidden: %s" % [boot_salvage_cell])
		return

	# Isolated presentation-only regression: one synthetic UnitView in
	# `unit_views` is selected by a real click and freed between the
	# selection click's awaits. No gameplay unit, command or selection is
	# written directly; the helper must diagnose the vanished stable id and
	# fail. The probe only counts if the click really selected it first:
	# the controller's friendly-view index rebuilds once per rendered frame
	# (an unindexed id would be pruned by _apply_selection before the free),
	# and the view needs a real clickable projection — the same verified
	# open-ground scan the deselect leg uses, taken while the probe is
	# still parked off-view so it cannot contaminate the pick checks.
	if _staging_vanish_probe:
		var probe := (load("res://scenes/unit_view.tscn") as PackedScene).instantiate() as Node3D
		probe.set_meta("unit_id", 99901)
		probe.set_meta("team_id", 1)
		probe.visible = true
		add_child(probe)
		probe.global_position = Vector3(_staging_cell.x + 0.5, 0.0, _staging_cell.y + 0.5)
		var probe_main := get_node("Main")
		if not await _wait_until_at_1x(
				func(): return (probe_main.call("_friendly_units") as Array).has(probe),
				5.0, "vanish probe view never entered the controller's friendly index"):
			return
		var probe_hud := get_node("Main/HUD")
		var probe_cell := Vector2i(-1, -1)
		for cell in _open_ground_candidates():
			var world := Vector3(cell.x + 0.5, 0.0, cell.y + 0.5)
			var screen := _camera.unproject_position(world)
			if SmokeHelpers.default_view_clearance(_camera, probe_hud, world) < 0.0 \
					or (probe_main.call("_nearest_view", "unit_views", screen, 0) as Node3D) != null \
					or (probe_main.call("_building_at", screen, 0) as Node3D) != null:
				continue
			probe_cell = cell
			break
		if probe_cell.x < 0:
			_fail("vanish probe found no clickable open-ground cell under the authored framing")
			return
		probe.global_position = Vector3(probe_cell.x + 0.5, 0.0, probe_cell.y + 0.5)
		if not await _select_unit(99901):
			if _unit_view(99901) != null:
				_fail("vanish probe click never selected unit 99901 — the vanish scenario never ran")
			else:
				print("GRUS_ECONOMY_STAGING_VANISH_DIAGNOSED")
		else:
			_fail("vanish probe unexpectedly treated a freed unit as selected")
		if is_instance_valid(probe):
			probe.queue_free()
		return

	# Stable-id regressions for the staging helper. A missing id must be
	# diagnosed, and the caller pattern must stop the journey instead of
	# driving real input at a freed/absent worker. The failure probes exit
	# nonzero on purpose: GRUS_SMOKE_STAGING_FAILURE_PROBE=1 (missing id) or
	# =missed-click (every real selection click deliberately misses).
	var missing_stage := _staging_target_error(999)
	if missing_stage.is_empty() or not missing_stage.contains("999"):
		_fail("staging preflight did not diagnose a missing stable id: %s" % missing_stage)
		return
	var staging_probe := OS.get_environment("GRUS_SMOKE_STAGING_FAILURE_PROBE")
	if staging_probe == "1":
		if not await _park_at_staging(999):
			print("GRUS_ECONOMY_STAGING_FAILURE_PROPAGATED")
		return
	if staging_probe == "missed-click":
		_staging_click_miss_all = true
		if not await _park_at_staging(2):
			print("GRUS_ECONOMY_STAGING_MISSED_CLICK_PROPAGATED")
		return

	# Focused armed-placement watch regression — synchronous and
	# presentation-only (the decision reads scanned state, so nothing on
	# screen or in gameplay is touched). It pins the watch/retry decision,
	# not just string classes: an unrelated rejection must never decide a
	# pending placement, a demonstrated rejection/no-dispatch is the only
	# retry, silence keeps waiting, a late synced view reads as acceptance,
	# a baseline view never serves as acceptance proof, non-Wall kinds wait
	# for the armed tool to clear, and Wall/Gate stay armed by design —
	# armed with this attempt's own kind and generation, or the watch holds.
	var watch_baseline := PackedInt32Array([4242])
	# Unrelated rejection while the placement view is delayed: the shared
	# status was overwritten by a route failure, but this attempt's request
	# ticket is still pending — the verdict stays pending, never retried.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			true, false, 7, 7, "Bunkhouse",
			"Destination unreachable for 1 unit(s)", "", true) != "pending-verdict":
		_fail("placement watch let an unrelated rejection decide a pending placement")
		return
	# Demonstrated placement refusal: the new prefix is written only by this
	# armed placement's click-time refusal or its own ticket verdict.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, false, 7, 7, "Bunkhouse", "Can't build there: something is in the way", "", true) != "rejected:Can't build there: something is in the way":
		_fail("placement watch missed the controller's pre-dispatch refusal")
		return
	# The same refusal read off the controller's generation-correlated
	# record — the label can be overwritten by unrelated feedback between
	# the click and the first watch sample; the record cannot.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, false, 7, 7, "Bunkhouse",
			"Destination unreachable for 1 unit(s)", "Can't build there: something is in the way", true) != "rejected:no-dispatch":
		_fail("placement watch lost a recorded click-time refusal to unrelated feedback")
		return
	# Silence beside the arming status (click possibly lost) stays pending.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, false, 7, 7, "Bunkhouse",
			"Placing Bunkhouse: left-click to place, right-click or Esc to cancel", "", true) != "pending-verdict":
		_fail("placement watch retried an unresolved attempt without a demonstrated rejection")
		return
	# This placement's own ticket resolved with a typed rejection: retry.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, true, 7, 7, "Bunkhouse", "Can't build there: there's no route there", "", true) != "rejected:Can't build there: there's no route there":
		_fail("placement watch missed a demonstrated correlated rejection")
		return
	# The ticket resolved before the first poll caught it pending (fast
	# fixed-step drain): the correlated reject status still retries.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, false, 7, 7, "Bunkhouse", "Can't build there: that's outside the map", "", true) != "rejected:Can't build there: that's outside the map":
		_fail("placement watch missed a rejection resolved before the first poll")
		return
	# The same fast drain of an UNRELATED per-unit route failure must not
	# read as this placement's verdict: pending, never retried.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, false, 7, 7, "Bunkhouse", "Destination unreachable for 1 unit(s)", "", true) != "pending-verdict":
		_fail("placement watch treated an unrelated route failure as the placement verdict")
		return
	# Resolved beside a masked status: ambiguous — pending, never retried.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, true, 7, 7, "Bunkhouse", "Destination unreachable for 1 unit(s)", "", true) != "pending-view":
		_fail("placement watch retried on an ambiguous masked verdict")
		return
	# Accepted: the controller cancelled the tool before the view synced.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, true, 8, 7, "", "Command accepted", "", true) != "pending-view":
		_fail("placement watch judged an accepted placement before its view synced")
		return
	# Accepted and settled: new view outside the baseline + tool cleared.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242, 777]),
			false, true, 8, 7, "", "Command accepted", "", true) != "":
		_fail("placement watch did not settle an accepted, disarmed placement")
		return
	# New view but tool still armed: wait for the disarm.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242, 777]),
			false, true, 8, 7, "Bunkhouse", "Command accepted", "", true) != "pending-disarm":
		_fail("placement watch missed the armed tool after acceptance")
		return
	# A pre-existing/baseline view never serves as the acceptance proof.
	if _placement_watch_error(watch_baseline, watch_baseline,
			true, false, 7, 7, "Bunkhouse", "Placement queued", "", true) != "pending-verdict":
		_fail("placement watch spent a baseline view as the acceptance proof")
		return
	# Wall/Gate stay armed on success by design (no disarm required).
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242, 777]),
			false, true, 7, 7, "Wall", "Command accepted", "", false) != "":
		_fail("placement watch did not keep a Wall/Gate placement armed on success")
		return
	# But armed means THIS attempt's tool: a new Gate view beside a cleared
	# tool is the placement regression, never a settle the caller's Esc
	# could turn into a pause.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242, 777]),
			false, true, 7, 7, "", "Command accepted", "", false) != "pending-rearm":
		_fail("placement watch settled a Gate whose armed tool was already cleared")
		return
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242, 777]),
			false, true, 8, 7, "Gate", "Command accepted", "", false) != "pending-rearm":
		_fail("placement watch settled a Gate re-armed under a new generation")
		return
	# Recorded completed ticket verdicts survive shared-status overwrites
	# after consumption: a rejected ticket retries, an accepted ticket waits
	# for the new view.
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, true, 7, 7, "Depot", "Destination unreachable for 1 unit(s)", "", true,
			{"id": 9, "generation": 7, "kind": "Depot", "accepted": false, "feedback": "Can't build there: the Research Center is in the way"}) != "rejected:Can't build there: the Research Center is in the way":
		_fail("placement watch lost a consumed rejected ticket verdict to unrelated feedback")
		return
	if _placement_watch_error(watch_baseline, PackedInt32Array([4242]),
			false, true, 8, 7, "", "Destination unreachable for 1 unit(s)", "", true,
			{"id": 9, "generation": 7, "kind": "Depot", "accepted": true, "feedback": "Command accepted"}) != "pending-view":
		_fail("placement watch did not keep waiting on a consumed accepted ticket before view sync")
		return
	# The retry mapping itself: only a demonstrated rejection/no-dispatch
	# retries; every pending class keeps waiting; settle returns.
	if _placement_watch_action("") != "settle" \
			or _placement_watch_action("rejected:no-dispatch") != "retry" \
			or _placement_watch_action("rejected:Can't build there: there's no route there") != "retry" \
			or _placement_watch_action("pending-verdict") != "keep-waiting" \
			or _placement_watch_action("pending-view") != "keep-waiting" \
			or _placement_watch_action("pending-disarm") != "keep-waiting":
		_fail("placement watch retry mapping broke its demonstrated-evidence contract")
		return
	print("GRUS_ECONOMY_PLACEMENT_WATCH_PROBE_OK")

	# HPA-1354 coal-flap regression: one credited Coal keeps a furnace warm
	# for only two seconds (0.5 Coal/s burn), so that pulse must never re-arm
	# the audio edge; only a sustained warm surface does. This is synchronous
	# controller state only — no gameplay write or extra journey time.
	var freeze_script := load("res://scripts/battlefield_controller.gd") as Script
	var freeze_probe := freeze_script.new() as Node3D
	var freeze_rearm_value: Variant = freeze_script.get("FREEZE_REARM_SECONDS")
	if freeze_probe == null or not freeze_probe.has_method("_update_freeze_cold") \
			or not (freeze_rearm_value is float or freeze_rearm_value is int) \
			or float(freeze_rearm_value) <= 2.0:
		_fail("freeze warning needs a sustained-warm re-arm longer than the two seconds one Coal fuels a furnace")
		if freeze_probe != null:
			freeze_probe.free()
		return
	var freeze_rearm_seconds := float(freeze_rearm_value)
	if not bool(freeze_probe.call("_update_freeze_cold", true, 0.0)):
		_fail("the isolated freeze edge did not alert on the first cold transition")
		freeze_probe.free()
		return
	if bool(freeze_probe.call("_update_freeze_cold", true, 1.0)):
		_fail("the isolated freeze edge repeated while the surface stayed cold")
		freeze_probe.free()
		return
	freeze_probe.call("_update_freeze_cold", false, 2.0)
	if not bool(freeze_probe.get("_was_cold")):
		_fail("a two-second warm pulse re-armed the freeze warning edge")
		freeze_probe.free()
		return
	if bool(freeze_probe.call("_update_freeze_cold", true, 0.0)):
		_fail("a two-second warm pulse let the freeze warning repeat")
		freeze_probe.free()
		return
	# Returning to cold must reset the warm-dwell accumulator: a single
	# freeze_rearm_seconds - 1.0 s warm window after cold (which would exceed
	# freeze_rearm_seconds if added to the earlier 2.0 s pulse) must stay armed.
	freeze_probe.call("_update_freeze_cold", false, freeze_rearm_seconds - 1.0)
	if not bool(freeze_probe.get("_was_cold")):
		_fail("returning to cold did not reset the freeze-warning warm-dwell timer")
		freeze_probe.free()
		return
	freeze_probe.call("_update_freeze_cold", false, 1.01)
	if bool(freeze_probe.get("_was_cold")):
		_fail("a sustained warm surface never re-armed the freeze warning edge")
		freeze_probe.free()
		return
	if not bool(freeze_probe.call("_update_freeze_cold", true, 0.0)):
		_fail("the re-armed freeze warning edge did not alert on the next cold transition")
		freeze_probe.free()
		return
	freeze_probe.free()

	var boot: Dictionary = GrusBridge.economy_snapshot()
	if int(boot.get("food", -1)) != 200 or int(boot.get("scrap", -1)) != 300 or int(boot.get("coal", -1)) != 150:
		_fail("starting stockpile is not 200/300/150: %s" % [boot])
		return
	# The catalogue snapshot is the only gameplay-data source for the UI:
	# prove it carries real cost/producer entries from the Rust table — and
	# none of the deleted PvP-roster kinds.
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var catalogue_units: Dictionary = catalogue.get("units", {})
	var worker_entry: Dictionary = catalogue_units.get("Worker", {})
	if int(worker_entry.get("food", -1)) != 50 or str(worker_entry.get("producer", "")) != "ResearchCenter":
		_fail("catalogue snapshot is missing Worker cost/producer: %s" % [catalogue])
		return
	var guard_entry: Dictionary = catalogue_units.get("Guard", {})
	if int(guard_entry.get("food", -1)) != 60 or str(guard_entry.get("producer", "")) != "Barracks":
		_fail("catalogue snapshot does not produce Guards and Riflemen at the Barracks: %s" % [catalogue])
		return
	var rifleman_entry: Dictionary = catalogue_units.get("Rifleman", {})
	if int(rifleman_entry.get("food", -1)) != 40 or int(rifleman_entry.get("scrap", -1)) != 40 \
			or str(rifleman_entry.get("producer", "")) != "Barracks":
		_fail("catalogue snapshot does not produce Riflemen at the Barracks: %s" % [catalogue])
		return
	for removed in ["Cavalry", "Farm", "ArcheryRange", "Stable"]:
		if catalogue_units.has(removed) or catalogue.get("buildings", {}).has(removed):
			_fail("catalogue still advertises the deleted %s" % removed)
			return
	# The training catalogue stays human-only: alien rows would otherwise
	# contribute an empty producer kind and route ordinary ground
	# right-clicks to set_rally(-1, ...).
	if catalogue_units.size() != 3 or catalogue_units.has("Swarmer"):
		_fail("training catalogue is not the human-only UnitKind::HUMAN loop: %s" % [catalogue_units.keys()])
		return
	# HPA-698 combat/health stats ride the same Rust specs: Worker is a
	# noncombatant with no optional combat keys, Guard and Rifleman carry
	# their real damage/range/counter values.
	if int(worker_entry.get("max_health", -1)) != 50 or worker_entry.has("damage"):
		_fail("Worker catalogue stats are wrong: %s" % [worker_entry])
		return
	if int(guard_entry.get("max_health", -1)) != 100 \
			or int(guard_entry.get("damage", -1)) != 10 \
			or not is_equal_approx(float(guard_entry.get("range", -1.0)), 1.5) \
			or str(guard_entry.get("counter_target", "")) != "Swarmer" \
			or int(guard_entry.get("counter_bonus", -1)) != 5:
		_fail("Guard catalogue combat stats are wrong: %s" % [guard_entry])
		return
	if int(rifleman_entry.get("max_health", -1)) != 70 \
			or int(rifleman_entry.get("damage", -1)) != 8 \
			or not is_equal_approx(float(rifleman_entry.get("range", -1.0)), 6.0) \
			or str(rifleman_entry.get("counter_target", "")) != "Spitter" \
			or int(rifleman_entry.get("counter_bonus", -1)) != 4:
		_fail("Rifleman catalogue combat stats are wrong: %s" % [rifleman_entry])
		return
	if int(catalogue.get("carry_limit", -1)) != 10:
		_fail("catalogue carry_limit is not the Rust CARRY_LIMIT: %s" % [catalogue])
		return
	var turret_entry: Dictionary = catalogue.get("buildings", {}).get("GunTurret", {})
	if int(turret_entry.get("max_health", -1)) != 350 \
			or int(turret_entry.get("heat_supply", -1)) != 0 \
			or int(turret_entry.get("heat_demand", -1)) != 2 \
			or int(turret_entry.get("damage", -1)) != 10 \
			or not is_equal_approx(float(turret_entry.get("range", -1.0)), 8.0) \
			or str(turret_entry.get("counter_target", "")) != "Spitter" \
			or int(turret_entry.get("counter_bonus", -1)) != 5:
		_fail("Gun Turret catalogue stat row is wrong: %s" % [turret_entry])
		return
	var research_center_entry: Dictionary = catalogue.get("buildings", {}).get("ResearchCenter", {})
	if int(research_center_entry.get("max_health", -1)) != 3000 \
			or int(research_center_entry.get("heat_supply", -1)) != 15 \
			or int(research_center_entry.get("heat_demand", -1)) != 10 \
			or research_center_entry.has("damage"):
		_fail("Research Center catalogue stat row is wrong: %s" % [research_center_entry])
		return
	# HPA-181: the Coal Furnace build button exists and reads its footprint
	# and cost/build time from this same catalogue snapshot — no Godot
	# balance literals.
	var furnace_entry: Dictionary = catalogue.get("buildings", {}).get("CoalFurnace", {})
	if int(furnace_entry.get("scrap", -1)) != 80 or int(furnace_entry.get("seconds", -1)) != 20 \
			or int(furnace_entry.get("width", -1)) != 2 or int(furnace_entry.get("height", -1)) != 2:
		_fail("catalogue snapshot is missing the 2x2 / 80-Scrap / 20 s Coal Furnace: %s" % [furnace_entry])
		return
	var furnace_button := get_node_or_null("Main/HUD/CommandPanel/BuildGrid/CoalFurnaceButton") as Button
	if furnace_button == null \
			or not furnace_button.tooltip_text.begins_with("Coal Furnace\nCost: 80 Scrap\nBuild: 20s") \
			or not furnace_button.tooltip_text.contains("HP: %d" % int(furnace_entry.get("max_health", 0))) \
			or not furnace_button.tooltip_text.contains("Heat: +12 supply"):
		_fail("Coal Furnace build button does not show the catalogue-derived tooltip: \"%s\"" %
				(furnace_button.tooltip_text if furnace_button != null else "<missing>"))
		return
	if catalogue.has("age_up"):
		_fail("catalogue still advertises the deleted Age-up job")
		return
	if absf(float(boot.get("gather_rate", 0.0)) - 2.0) > 0.0001:
		_fail("starting gather rate is not 2.0: %s" % [boot])
		return
	if int(boot.get("population_used", -1)) != 4 or int(boot.get("population_cap", -1)) != 10:
		_fail("starting population is not 4/10: %s" % [boot])
		return
	# Invalid ids stay empty snapshots: the new queue/carry keys sit behind
	# the same missing/fog-hidden guards as the existing payload.
	for bad_id in [-1, 999999]:
		if not GrusBridge.building_snapshot(bad_id).is_empty() \
				or not GrusBridge.unit_task_snapshot(bad_id).is_empty():
			_fail("invalid id %d leaked a snapshot: %s / %s" % [bad_id,
				GrusBridge.building_snapshot(bad_id), GrusBridge.unit_task_snapshot(bad_id)])
			return
	var idle_task: Dictionary = GrusBridge.unit_task_snapshot(1)
	if str(idle_task.get("task", "")) != "Idle" or int(idle_task.get("carry_amount", -1)) != 0 \
			or str(idle_task.get("carry_kind", "?")) != "":
		_fail("idle worker 1 snapshot does not report an empty Carry: %s" % [idle_task])
		return
	if boot.has("age"):
		_fail("economy snapshot still carries the deleted age field: %s" % [boot])
		return
	# The HUD economy label must render all four currencies with the live
	# boot values — Crystals included — straight off economy_snapshot. The
	# session is still at Start, so the label cannot have drifted from the
	# 200/300/150/0 seed; the placeholder's zero stocks differ on Food.
	var economy_label := get_node("Main/HUD/EconomyPanel/EconomyLabel") as RichTextLabel
	if economy_label == null:
		_fail("economy HUD label is missing")
		return
	# Icon-first readability: the row uses 28 px painted icons and an 18 px
	# value face — the approved mockup's prominent horizontal resource bar,
	# not the old compressed three-line block.
	if economy_label.get_theme_font_size("normal_font_size") < 18:
		_fail("economy HUD value font is below the 18 px readability floor: %d" % economy_label.get_theme_font_size("normal_font_size"))
		return
	for icon_name in ["food", "scrap", "coal", "crystals", "heat"]:
		var icon_path := "res://assets/ui/icons/resources/%s.png" % icon_name
		if not _rich_text_has_icon(economy_label, icon_path):
			_fail("economy HUD is missing required icon %s" % icon_path)
			return
	if not _rich_text_has_icon(economy_label, "res://assets/ui/icons/status/population.png"):
		_fail("economy HUD is missing the population icon")
		return
	var heat_bar := get_node_or_null("Main/HUD/EconomyPanel/HeatBar") as ProgressBar
	var cold_chip := get_node_or_null("Main/HUD/EconomyPanel/ColdChip") as RichTextLabel
	if heat_bar == null or cold_chip == null:
		_fail("economy HUD is missing the heat supply/demand bar or cold chip")
		return
	if heat_bar.visible or cold_chip.visible:
		_fail("warm economy HUD shows the cold bar/chip at full efficiency")
		return
	if _rich_text_has_icon(economy_label, "res://assets/ui/icons/status/surface_cold.png"):
		_fail("warm economy HUD shows an incorrect surface-cold warning")
		return
	var economy_text := _visible_text(economy_label)
	if economy_text.contains("\n"):
		_fail("economy HUD is not a single horizontal icon/value row: \"%s\"" % economy_text)
		return
	var economy_markup := economy_label.text
	var previous_pair_end := 0
	for resource in [
		["Food", "food", "food", 0],
		["Scrap", "scrap", "scrap", 0],
		["Coal", "coal", "coal", 0],
		["Crystals", "crystals", "crystals", 0],
	]:
		var currency := str(resource[0])
		var icon_path := "res://assets/ui/icons/resources/%s.png" % str(resource[2])
		var shown := str(int(boot.get(str(resource[1]), -1)))
		var expected_pair := "[img=28x28 alt=\"%s\"]%s[/img] %s" % [currency, icon_path, shown]
		var pair_position := economy_markup.find(expected_pair, previous_pair_end)
		if pair_position < 0:
			_fail("economy HUD does not pair the %s icon with its live value %s: \"%s\"" % [
				currency, shown, economy_text])
			return
		previous_pair_end = pair_position + expected_pair.length()
	var population_pair := "[img=28x28 alt=\"Population\"]res://assets/ui/icons/status/population.png[/img] %d / %d" % [
		int(boot.get("population_used", -1)), int(boot.get("population_cap", -1))]
	if not economy_markup.contains(population_pair):
		_fail("economy HUD population pair is not the live used/cap value: %s" % economy_markup)
		return
	var heat_pair := "[img=28x28 alt=\"Heat\"]res://assets/ui/icons/resources/heat.png[/img] %d / %d" % [
		int(boot.get("heat_supply", -1)), int(boot.get("heat_demand", -1))]
	if not economy_markup.contains(heat_pair):
		_fail("economy HUD heat pair is not the live supply/demand value: %s" % economy_markup)
		return
	# Rendered bounds, not just text: after the layout settles, the label's
	# laid-out extent (rect grown to the minimum text size — wrapping is
	# off, so a wide line expands past the authored offsets) must stay
	# inside EconomyPanel and the baseline viewport.
	await get_tree().process_frame
	var rendered := economy_label.get_global_rect()
	var content_size := Vector2(economy_label.get_content_width(), economy_label.get_content_height())
	rendered.size = rendered.size.max(content_size)
	var panel_rect := (get_node("Main/HUD/EconomyPanel") as Control).get_global_rect()
	if not panel_rect.encloses(rendered):
		_fail("economy HUD label rendered bounds %s escape EconomyPanel %s" % [rendered, panel_rect])
		return
	var viewport_rect := Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size)
	if not viewport_rect.encloses(rendered):
		_fail("economy HUD label rendered bounds %s escape the %s viewport" % [rendered, viewport_rect])
		return
	if content_size.y > 40.0 or content_size.x > panel_rect.size.x - 20.0:
		_fail("economy HUD row wraps or overflows instead of one horizontal bar: %s" % content_size)
		return
	# HPA-181: the live heat boundary stays in the same row; the boot is
	# still at Start, so the warm Research Center baseline must be exact.
	if not economy_text.contains("15 / 10 · surface 100%"):
		_fail("economy HUD heat readout is not the warm 15/10 baseline: \"%s\"" % economy_text)
		return
	var research_center := _building_view(1)
	if research_center == null:
		_fail("Research Center view 1 is missing")
		return
	var research_center_id := int(research_center.get_meta("building_id"))
	_building_ids = SmokeHelpers.building_ids(get_tree())
	var builder := _unit_view(4)
	if builder == null:
		_fail("builder worker 4 is missing")
		return

	# Normal skirmish boots into Start; this scenario starts the match before
	# its first gameplay command.
	if not GrusBridge.start_match():
		_fail("start_match rejected the Start -> Playing transition")
		return
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("start_match did not reach Playing")
		return
	# HPA-1350: the match opens at camera size 27; this journey's projections
	# were authored at the former 54 default, so wheel out once, through the
	# real wheel path, before the first projected pick.
	if not await SmokeHelpers.wheel_to_camera_size(get_tree(), _camera, SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE):
		_fail("the wide framing setup never reached camera size %.0f" % SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE)
		return
	# The boot baseline recorded the boot framing; re-bind it to the framing
	# the wheel just reached so the opening probes still assert no drift.
	_authored_camera_size = _camera.size
	await get_tree().process_frame
	await get_tree().process_frame
	# The premise legs below sample two physics frames apart: at 20x a slow
	# windowed renderer stretches that into several simulated seconds, wide
	# enough for a full gather-and-deposit cycle to slip between the
	# snapshots. 1x keeps the same commands and assertions on every host;
	# the 20x economy march resumes after the carry detail.
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not slow the sim for the gather premise legs")
		return

	# Step 1: workers onto salvage/rations/coal via right-click; stockpiles
	# move only after a deposit, never on the command itself.
	for job in [[1, SALVAGE_ID], [2, RATIONS_ID], [3, COAL_ID]]:
		var worker := _unit_view(job[0])
		var source := _resource_view(job[1])
		if worker == null or source == null:
			_fail("gather worker/source view missing for %s" % [job])
			return
		await _click_view(worker, MOUSE_BUTTON_LEFT)
		await _click_view(source, MOUSE_BUTTON_RIGHT)

	var before: Dictionary = GrusBridge.economy_snapshot()
	for _frame in 2:
		await get_tree().physics_frame
	var after: Dictionary = GrusBridge.economy_snapshot()
	if int(after.get("scrap", -1)) != int(before.get("scrap", -1)) \
			or int(after.get("food", -1)) != int(before.get("food", -1)) \
			or int(after.get("coal", -1)) != int(before.get("coal", -1)):
		_fail("stockpile moved before any worker could gather and deposit: %s -> %s" % [before, after])
		return

	# The live worker Carry reaches unit_task_snapshot through the same real
	# gather order: worker 1 heads to the authored salvage source, so its
	# carried kind reads Scrap and its amount stays inside the catalogue's
	# Rust CARRY_LIMIT. Poll after the stockpile comparison so deposits the
	# gather orders have already begun can never fail that earlier premise.
	if not await _wait_until(
			func():
				var task: Dictionary = GrusBridge.unit_task_snapshot(1)
				return str(task.get("carry_kind", "")) == "Scrap" \
					and int(task.get("carry_amount", 0)) > 0 \
					and int(task.get("carry_amount", 0)) <= int(catalogue.get("carry_limit", 0)),
			30.0, "worker 1 never reported a live Scrap carry through unit_task_snapshot"):
		return
	# HPA-698 carry detail: the selected worker's HUD bar and label mirror the
	# same live carry amount and the Rust CARRY_LIMIT, with the resource icon
	# only while a kind is held.
	# The retrying staging selector, not a single projection click: worker 1
	# is marching with its gather order, and a slow windowed renderer can
	# move the synced view past the pick radius before the buffered click
	# lands.
	if not await _select_unit(1):
		return
	var carry_bar := get_node_or_null("Main/HUD/SelectionPanel/CarryBar") as ProgressBar
	var carry_label := get_node_or_null("Main/HUD/SelectionPanel/CarryLabel") as RichTextLabel
	if carry_bar == null or carry_label == null:
		_fail("selection carry detail nodes are missing under HUD/SelectionPanel")
		return
	if not await _wait_until(func():
			var task: Dictionary = GrusBridge.unit_task_snapshot(1)
			var parsed := carry_label.get_parsed_text()
			var amount_text := parsed.split(" / ")[0].strip_edges()
			var limit := int(catalogue.get("carry_limit", 0))
			# The HUD refresh and this bridge read can straddle one gather tick;
			# require the rendered bar/label to agree with each other exactly and
			# with the live carry within one gather step, rather than forcing the
			# same instant under frame throttling.
			return carry_bar.visible and carry_label.visible \
				and is_equal_approx(carry_bar.max_value, float(limit)) \
				and amount_text.is_valid_int() and int(amount_text) == int(carry_bar.value) \
				and parsed.contains("/ %d" % limit) \
				and absf(carry_bar.value - float(task.get("carry_amount", -1))) <= 3.0 \
				and carry_label.text.contains("alt=\"%s\"" % str(task.get("carry_kind", ""))) \
				and carry_label.text.contains("resources/%s.png" % str(task.get("carry_kind", "")).to_snake_case()),
			10.0, "selected worker carry detail does not mirror the live Carry snapshot",
			func():
				var t: Dictionary = GrusBridge.unit_task_snapshot(1)
				var p := carry_label.get_parsed_text()
				return "bar_visible=%s label_visible=%s bar=%.1f task_amount=%s task_kind=%s parsed=\"%s\" text_alt=%s" % [
					str(carry_bar.visible), str(carry_label.visible), carry_bar.value,
					str(t.get("carry_amount", -1)), str(t.get("carry_kind", "")), p,
					str(carry_label.text.contains("alt=\"%s\"" % str(t.get("carry_kind", ""))))]):
		return
	if not GrusBridge.set_sim_speed(_march_speed()):
		_fail("could not resume the economy march after the carry detail")
		return

	# Steps 2-3: solvent gather targets (deposit-driven) before any spending.
	if not await _wait_until(_stockpiles_at_least.bind(TARGET_SCRAP, TARGET_FOOD, TARGET_COAL), 150.0,
			"gatherers never stockpiled %d scrap / %d food / %d coal" % [TARGET_SCRAP, TARGET_FOOD, TARGET_COAL]):
		return

	# HPA-1198: a frozen session stops Worker swings and Resume brings them back.
	if not await _pause_freezes_worker_swings():
		return

	# Retire the food and coal gatherers the moment the thresholds are banked
	# (the scenario's designed stop). Parking immediately also clears both out
	# of the southeast source ring before wave 1 launches at the 300 s
	# preparation boundary: an unparked gatherer still cycling the ring dies
	# to the first swarmers. Park on the staging ground southwest of the city;
	# stable ids only — a view can be freed while another staging wait is in
	# flight. Both still march their gather loops, so the parks select through
	# the gated stationary click.
	if not await _park_at_staging(2, true) or not await _park_at_staging(3, true):
		return

	# Step 4: Bunkhouse raises the population cap 10 -> 20; its construction
	# progress ramps through snapshots (Step 10 evidence). Placed with no
	# selection at all to prove worker-independent placement through the real
	# armed-click/request path.
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button, _bunkhouse_anchor, false)
	var bunkhouse := await _wait_building("Bunkhouse", 20.0)
	if bunkhouse == null:
		return
	var bunkhouse_id := int(bunkhouse.get_meta("building_id"))
	# HPA-291/HPA-697: the unfinished Bunkhouse renders the shared painted
	# construction-site sprite until the bridge's pushed state says complete.
	if not await _wait_until_at_1x(func():
			return not _building_complete_at(bunkhouse_id) \
				and SmokeHelpers.building_model_error(bunkhouse, "Bunkhouse", false).is_empty(),
			20.0, "incomplete Bunkhouse never showed the construction site",
			func():
				var snap: Dictionary = GrusBridge.building_snapshot(bunkhouse_id)
				return "complete=%s prog=%s model_err=\"%s\" in_group=%s ids=%s" % [
					str(snap.get("complete")), str(snap.get("construction_progress")),
					SmokeHelpers.building_model_error(bunkhouse, "Bunkhouse", false),
					str(is_instance_valid(bunkhouse) and bunkhouse.is_in_group("building_views")),
					str(_building_ids.keys())]):
		return
	if not await _wait_until(func(): return _construction_progress(bunkhouse_id) > 0.0, 20.0,
			"Bunkhouse construction progress never started"):
		return
	var mid_progress := 0.0
	if not bool(GrusBridge.building_snapshot(bunkhouse_id).get("complete", false)):
		mid_progress = _construction_progress(bunkhouse_id)
	if not await _wait_until(func(): return _construction_progress(bunkhouse_id) > mid_progress, 20.0,
			"Bunkhouse construction progress never advanced"):
		return
	if not await _wait_until(_building_complete_at.bind(bunkhouse_id), 30.0, "Bunkhouse never completed"):
		return
	if _construction_progress(bunkhouse_id) < 1.0:
		_fail("completed Bunkhouse construction progress is not 1.0")
		return
	if int(GrusBridge.economy_snapshot().get("population_cap", -1)) != 20:
		_fail("completed Bunkhouse did not raise the population cap to 20")
		return
	# The completion push swaps the construction-site sprite for the kind's
	# painted sprite exactly once; the geometry must still sit inside the
	# normalized ±0.5 footprint the 2x2 root scale blows up to world size.
	if not await _wait_until_at_1x(func():
			return SmokeHelpers.building_model_error(bunkhouse, "Bunkhouse", true).is_empty(),
			10.0, "completed Bunkhouse never swapped to its painted sprite"):
		return
	var art_err := SmokeHelpers.view_art_error(bunkhouse)
	if art_err != "":
		_fail(art_err)
		return

	# Explored city (HPA-1108): the walled city's interior — the Depot
	# anchor and the northwest expansion salvage included — boots Explored,
	# so placement's explored-footprint check and gather's explored-source
	# check both hold without scouting. The inner salvage's Explored state
	# at Start is asserted at boot.
	#
	# The Depot anchor is an RC-derived layout anchor; its click point keeps
	# its +0.25 in-cell convention and must clear every visible HUD surface
	# by at least 8 px, so it stays reachable without a test-only wheel zoom.
	var depot_point := Vector3(_depot_anchor.x + 0.25, 0.0, _depot_anchor.y + 0.25)
	if not _camera.global_transform.is_equal_approx(_authored_camera_transform) \
			or not is_equal_approx(_camera.size, _authored_camera_size):
		_fail("opening accessibility probes are not on the authored camera framing: pos=%s size=%.1f" % [
			_camera.global_transform.origin, _camera.size])
		return
	var depot_clearance: float = SmokeHelpers.default_view_clearance(
		_camera, get_node("Main/HUD"), depot_point)
	if depot_clearance < 8.0:
		_fail("opening Depot placement click point %s has %.1f px HUD clearance at the default view, need 8" % [
			depot_point, depot_clearance])
		return
	print("GRUS_ECONOMY_OPENING_CLEARANCE Depot_placement=%.2f" % depot_clearance)

	# Step 5: Depot delivery proof. Retask worker 1 to the northwest
	# expansion salvage (a few cells from the Depot, ~30 from the Research
	# Center): every later Scrap deposit must land at the Depot.
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/DepotButton") as Button, _depot_anchor)
	var depot := await _wait_building("Depot", 25.0)
	if depot == null:
		return
	var depot_id := int(depot.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(depot_id), 30.0, "Depot never completed"):
		return
	var scrap_worker := _unit_view(1)
	var far_salvage := _resource_view(FAR_SALVAGE_ID)
	if scrap_worker == null or far_salvage == null:
		_fail("scrap worker or expansion salvage view is missing")
		return
	# Retask selection on the still-marching gatherer: gated stationary click.
	if not await _select_unoccluded_unit(1, 30.0):
		return
	# The far salvage's view is boot-explored: it pays the fog settle.
	await _click_view_visible(far_salvage, MOUSE_BUTTON_RIGHT, true)
	var delivery_box := {"scrap": int(GrusBridge.economy_snapshot().get("scrap", -1))}
	if not await _wait_until(_scrap_deposited_at_depot.bind(1, depot.global_position, delivery_box), 45.0,
			"no scrap delivery ever reached the Depot",
			func():
				var task: Dictionary = GrusBridge.unit_task_snapshot(1)
				var worker := _unit_view(1)
				return "worker=%s task=%s carry=%s/%s box_scrap=%s depot=%s" % [
					"missing" if worker == null else str(worker.global_position),
					str(task.get("task", "?")), str(task.get("carry_amount", "?")),
					str(task.get("carry_kind", "?")), str(delivery_box.get("scrap", -1)),
					str(depot.global_position)]):
		return
	# Retire the scrap gatherer: its northwest corridor stays clear of every
	# later click target, so parking in place is safe. Stable id only. Same
	# gated stationary click as the retask: the marcher loops behind the
	# Depot art between deposits.
	if not await _select_unoccluded_unit(1, 30.0):
		return
	_key_tap(KEY_E)
	# _key_tap dispatched synchronously; the frame only syncs view state.
	await get_tree().process_frame
	if not await _wait_until(
			func(): return str(GrusBridge.unit_task_snapshot(1).get("task", "")) == "Idle",
			2.0, "Stop did not cancel the scrap gatherer's worker task"):
		return

	# Reject-code pin: the read-only placement preview reports the numeric
	# Occupied code for a footprint inside the seeded Research Center — the same
	# RejectReason discriminant the bridge emits on real rejects. The probe
	# cell is the live view's center, inside its footprint.
	var occupied_cell := SmokeHelpers.cell_of(research_center)
	var occupied_preview: Dictionary = GrusBridge.placement_preview("Bunkhouse", occupied_cell.x, occupied_cell.y)
	if int(occupied_preview.get("reject_code", -1)) != REJECT_OCCUPIED:
		_fail("placement preview inside the Research Center did not report Occupied (%d): %s" % [REJECT_OCCUPIED, occupied_preview])
		return

	# Step 6: a Research Center rally point; the next trained unit walks to it.
	# The builder parks first: it may still be walking off its last
	# construction site through the Research Center's click zone, and a
	# buffered projection click there selects the builder instead of the
	# building — the parked builder also keeps every later building-origin
	# click unambiguous. It still marches, so the park selects through the
	# gated stationary click.
	if not await _park_at_staging(4, true):
		return
	await _select_building(research_center)
	# HPA-698 contextual train filtering: the Research Center is the Worker
	# producer, so only its catalogue-matching tile is visible. HPA-1349: the
	# City submenu is still open from the last placement; selecting the
	# producer keeps it open, and the hidden RootRow suppresses the training
	# row until a real Back click.
	var menu_main := get_node("Main") as Node3D
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Container
	var train_grid := get_node("Main/HUD/CommandPanel/RootRow/TrainGrid") as Container
	var worker_button := get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/WorkerButton") as Button
	var filter_guard_button := get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/GuardButton") as Button
	var filter_rifleman_button := get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/RiflemanButton") as Button
	if str(menu_main.get("_menu")) != "city":
		_fail("selecting the Research Center dismissed the open City submenu")
		return
	if not await _wait_until(func():
			return train_grid.visible and worker_button.visible \
				and not filter_guard_button.visible and not filter_rifleman_button.visible \
				and not train_grid.is_visible_in_tree() \
				and not worker_button.is_visible_in_tree() \
				and not filter_guard_button.is_visible_in_tree() \
				and not filter_rifleman_button.is_visible_in_tree(),
			5.0, "Research Center selection did not filter train tiles to Worker behind the City submenu",
			func():
				var rc_screen := _camera.unproject_position(research_center.global_position)
				var hit: Dictionary = menu_main.call("_building_hit_at", rc_screen, 1)
				var status := menu_main.get_node_or_null("HUD/CommandStatus") as Label
				return "menu=%s selected=%s building_id=%s placement=%s armed=%s camera=%.1f rc_screen=%s hit=%s status=%s" % [
					str(menu_main.get("_menu")), str(_selected_ids()), str(menu_main.get("selected_building_id")),
					str(menu_main.get("_placement_kind")), str(menu_main.get("_armed_order")),
					_camera.size, str(rc_screen), str(hit),
					status.text if status != null else "?"]):
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		(get_node("Main/HUD/CommandPanel/BackButton") as Button).get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return str(menu_main.get("_menu")) == "root" and root_row.is_visible_in_tree() \
				and train_grid.is_visible_in_tree() and worker_button.is_visible_in_tree() \
				and not filter_guard_button.is_visible_in_tree() \
				and not filter_rifleman_button.is_visible_in_tree() \
				and str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "Back did not expose the Worker training row at the root",
			func(): return "menu=%s root=%s train=%s worker=%s guard=%s rifleman=%s" % [
				str(menu_main.get("_menu")), str(root_row.is_visible_in_tree()),
				str(train_grid.is_visible_in_tree()), str(worker_button.is_visible_in_tree()),
				str(filter_guard_button.is_visible_in_tree()),
				str(filter_rifleman_button.is_visible_in_tree())]):
		return
	# The rally apron sits at the map's west edge like the staging apron:
	# the right-click takes the visibility-honest recenter/restore path.
	# The armed rally order needs the Research Center still selected after
	# the click path's buffered-input drain.
	if not await _click_world_visible(Vector2(_rally_cell), MOUSE_BUTTON_RIGHT, 0.25,
			func() -> bool:
				return int(get_node("Main").get("selected_building_id")) == research_center_id):
		return
	if not await _wait_until(_rally_stored.bind(research_center_id), 10.0,
			"Research Center rally point was never stored"):
		return
	# HPA-698 five-socket FIFO projection: six real Worker clicks fill all
	# five sockets and surface the +1 overflow chip. The queue is asserted
	# before the head job (15 s) can finish at 1x.
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to slow Bevy virtual time for the overflow enqueue")
		return
	for _job in 6:
		await _click_button(worker_button)
	if not await _wait_until(func(): return _training_queue(research_center_id).size() == 6,
			10.0, "six real Worker enqueues never reached the FIFO queue"):
		return
	var sockets := get_node("Main/HUD/SelectionPanel/QueueSockets") as Container
	var overflow_chip := sockets.get_node_or_null("OverflowChip") as Label
	if sockets == null or overflow_chip == null or sockets.get_child_count() != 6:
		_fail("five-socket queue does not render its +1 overflow chip: sockets=%s chip=%s" % [
			sockets.get_child_count() if sockets != null else -1,
			overflow_chip.text if overflow_chip != null else "missing"])
		return
	# The chip is a per-frame projection of the bridge queue: let the HUD
	# refresh catch up, then require the intended producer selection, a
	# visible row/chip, the current six-Worker snapshot and +1 in one sample.
	var queue_main := get_node("Main") as Node3D
	var queue_error := func() -> String:
		return _queue_overflow_projection_error(sockets, overflow_chip, research_center_id,
			int(queue_main.get("selected_building_id")), _training_queue(research_center_id))
	if not await _wait_until(func(): return queue_error.call().is_empty(), 5.0,
			"five-socket queue never showed the current six-Worker +1 projection",
			queue_error):
		return
	var queue_layout_error := _queue_layout_error(sockets, "Research Center overflow")
	if not queue_layout_error.is_empty():
		_fail(queue_layout_error)
		return
	var painted_error := _queue_separation_error(sockets, 5, "Research Center overflow")
	if not painted_error.is_empty():
		_fail(painted_error)
		return
	# Re-check the same projection at the capture point so the frame cannot be
	# certified from a historical six-job observation.
	var capture_error := str(queue_error.call())
	if not capture_error.is_empty():
		_fail("queue overflow projection changed before capture: %s" % capture_error)
		return
	capture_error = await SmokeHelpers.capture_frame(get_tree(), "economy-queue-overflow")
	if not capture_error.is_empty():
		_fail(capture_error)
		return
	# Focused acceptance regression (presentation-only and synchronous, so no
	# frame renders while the row/chip is altered): the live six-Worker row is
	# accepted; a hidden row, hidden or stale chip, wrong-producer selection
	# and a drained or non-Worker queue are rejected. The selection/queue
	# arguments are copies from this sample; no gameplay or HUD data is
	# fabricated on screen.
	var live_selection := int(queue_main.get("selected_building_id"))
	var live_queue: Array = _training_queue(research_center_id).duplicate()
	var probe_error := str(queue_error.call())
	if not probe_error.is_empty():
		_fail("live six-Worker overflow projection was rejected: %s" % probe_error)
		return
	var sockets_visible := sockets.visible
	sockets.visible = false
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection, live_queue)
	sockets.visible = sockets_visible
	if not probe_error.contains("not visible in tree"):
		_fail("hidden queue row did not fail the overflow projection: %s" % probe_error)
		return
	var chip_visible := overflow_chip.visible
	overflow_chip.visible = false
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection, live_queue)
	overflow_chip.visible = chip_visible
	if not probe_error.contains("not visible in tree"):
		_fail("hidden overflow chip did not fail the overflow projection: %s" % probe_error)
		return
	var chip_text := overflow_chip.text
	overflow_chip.text = "+0"
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection, live_queue)
	overflow_chip.text = chip_text
	if not probe_error.contains("not +1"):
		_fail("stale overflow chip did not fail the overflow projection: %s" % probe_error)
		return
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection + 1, live_queue)
	if not probe_error.contains("not the intended"):
		_fail("wrong-producer selection did not fail the overflow projection: %s" % probe_error)
		return
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection, live_queue.slice(1))
	if not probe_error.contains("not six"):
		_fail("drained queue did not fail the overflow projection: %s" % probe_error)
		return
	var wrong_kind := live_queue.duplicate()
	wrong_kind[0] = "Guard"
	probe_error = _queue_overflow_projection_error(sockets, overflow_chip,
		research_center_id, live_selection, wrong_kind)
	if not probe_error.contains("six-Worker"):
		_fail("non-Worker queue did not fail the overflow projection: %s" % probe_error)
		return
	var worker_icon := "res://assets/ui/icons/units/worker.png"
	for socket_index in 5:
		var socket := sockets.get_child(socket_index) as Panel
		var icon := socket.get_node("Icon") as TextureRect
		if icon.texture == null or icon.texture.resource_path != worker_icon:
			_fail("queue socket %d does not carry the Worker FIFO icon" % (socket_index + 1))
			return
	var head_time := (sockets.get_child(0).get_node("Time") as Label).text
	# A blocked/frozen head renders the stalled marker instead of a countdown.
	if head_time.is_empty() or (head_time != "—" and not head_time.ends_with("s")) \
			or not (sockets.get_child(1).get_node("Time") as Label).text.is_empty():
		_fail("queue sockets do not show the head remaining time only: %s" % [head_time])
		return
	if not await _wait_until(func():
			var head_progress := sockets.get_child(0).get_node("Progress") as ProgressBar
			var next_progress := sockets.get_child(1).get_node("Progress") as ProgressBar
			return head_progress.visible and not next_progress.visible \
				and absf(head_progress.value - _queue_progress(research_center_id) * 100.0) <= 12.0,
			5.0, "head socket progress does not track the live queue_progress"):
		return
	if not GrusBridge.set_sim_speed(_march_speed()):
		_fail("failed to resume accelerated Bevy virtual time")
		return
	var rally_worker_box := {}
	if not await _wait_until(_unit_of_kind_present.bind("Worker", 5, rally_worker_box), 60.0,
			"rallied Worker view never appeared"):
		return
	if int(GrusBridge.economy_snapshot().get("population_used", -1)) != 5 \
			or int(GrusBridge.economy_snapshot().get("population_cap", -1)) != 20:
		_fail("first economy leg did not reach population 5 of 20 with the first trained Worker")
		return
	var rally_worker: Node3D = rally_worker_box["view"]
	var rally_target := Vector3(_rally_cell.x + 0.5, 0.0, _rally_cell.y + 0.5)
	if not await _wait_until(
			func(): return rally_worker.global_position.distance_to(rally_target) < 1.5,
			15.0, "rallied worker never moved toward the rally point"):
		return
	# The gather/build/rally leg is complete. Assert the countdown stayed
	# intact before resetting the fixture, then run military production and
	# insufficient-resource coverage in a fresh Playing leg so neither smoke
	# interaction can be masked by an unintended alien wave.
	var wave_error := SmokeHelpers.no_launched_wave_error("economy smoke before reset")
	if not wave_error.is_empty():
		_fail(wave_error)
		return
	if not GrusBridge.reset_fixture():
		_fail("fixture reset between economy smoke legs was rejected")
		return
	if not await _wait_until_at_1x(_fixture_views_settled, 20.0,
			"economy fixture did not settle after its guarded reset"):
		return
	# START through the real button (not the bridge): verify the production
	# Start button path first, then exercise the hidden reset_fixture()+
	# start_match() wind edge before the construction leg runs.
	await _click_button(get_node("Main/HUD/SessionPanel/StartButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Playing"), 5.0,
			"the real Start click never reached Playing for the construction journey"):
		return
	# HPA-1354: Playing with the wind loop live — now reset+start back-to-back
	# with no controller frame in between, so the controller never observes a
	# Start edge. The reset's Ready feedback cleanup stops the wind and clears
	# cue counts; only the per-frame wind reconciliation may restart the loop.
	# The feedback-epoch check forces at least one controller frame so the
	# first synchronous poll can never pass on the pre-reset count.
	var wind_fx := get_node("Main/CombatFx")
	var wind_main := get_node("Main")
	if not await _wait_until(func():
			var player := (((wind_fx.get("_players") as Dictionary).get("winter_wind") as Array)[0]) as AudioStreamPlayer
			return str(wind_main.get("_session_phase")) == "Playing" \
				and player != null and player.playing and not player.stream_paused,
			5.0, "controller did not observe Playing with winter wind live before hidden reset+start"):
		return
	var feedback_epoch := int(wind_main.get("_feedback_revision"))
	if not GrusBridge.reset_fixture() or not GrusBridge.start_match():
		_fail("the hidden direct reset+start between economy smoke legs was rejected")
		return
	if not await _wait_until(func():
			var player := (((wind_fx.get("_players") as Dictionary).get("winter_wind") as Array)[0]) as AudioStreamPlayer
			return int(wind_main.get("_feedback_revision")) != feedback_epoch \
				and str(wind_main.get("_session_phase")) == "Playing" \
				and int((wind_fx.get("cue_counts") as Dictionary).get("winter_wind", 0)) == 1 \
				and player != null and player.playing and not player.stream_paused,
			5.0, "the hidden reset+start edge never restarted the winter wind loop"):
		return
	if not await _wait_until_at_1x(_fixture_views_settled, 20.0,
			"economy fixture did not settle after the hidden reset+start"):
		return
	_building_ids = SmokeHelpers.building_ids(get_tree())
	research_center = _building_view(1)
	builder = _unit_view(4)
	if research_center == null or builder == null:
		_fail("Research Center or builder worker missing after the hidden reset+start")
		return
	research_center_id = int(research_center.get_meta("building_id", -1))
	# The construction journey stages only its timing: on a slow windowed
	# renderer it runs at half speed so the Bunkhouse's build window outlasts
	# the click machinery; headless keeps 1x. Gameplay and every assertion
	# are identical.
	_input_speed = 1.0 if DisplayServer.get_name() == "headless" else 0.5
	if not GrusBridge.set_sim_speed(_input_speed):
		_fail("could not stage the construction journey speed")
		return
	if not await _run_construction_journey(research_center):
		return
	_input_speed = 1.0
	if not GrusBridge.set_sim_speed(_march_speed()):
		_fail("could not restore the march speed after the construction journey")
		return

	# The journey ended with the production Restart button: it already
	# reseeded the fixture and cleared selection, so this only rebinds the
	# fresh views and clicks the real Start button. No deselection input runs
	# before the restart assertions above.
	if not await _wait_until_at_1x(_fixture_views_settled, 20.0,
			"economy fixture did not settle after the construction restart"):
		return
	_building_ids = SmokeHelpers.building_ids(get_tree())
	research_center = _building_view(1)
	research_center_id = int(research_center.get_meta("building_id", -1))
	builder = _unit_view(4)
	if research_center == null or builder == null:
		_fail("Research Center or builder worker missing after the construction restart")
		return
	await _click_button(get_node("Main/HUD/SessionPanel/StartButton") as Button)
	if not await _wait_until(_session_phase_is.bind("Playing"), 5.0,
			"the real Start click never reached Playing after the construction restart"):
		return

	# HPA-181 heat leg funding: the reset's 300 starting Scrap cannot cover
	# the eight spenditures — Barracks 120 + Bunkhouse 50 + Depot 75 + Gun
	# Turret 100 + Coal Furnace 80 + Wall 10 + Gate 30 + the 40-Scrap
	# Rifleman queue = 505 — so Barracks, Wall and Gate pre-spend during
	# the gather leg while workers 1-3 bank real gather/deposit cycles off
	# the salvage source; the stockpile only moves on deposits, so reaching
	# the remaining 345 proves the funding (300 start − 160 pre-spend +
	# ≥205 gathered ≥ 345).
	for worker_id in [1, 2, 3]:
		var gatherer := _unit_view(worker_id)
		var salvage := _resource_view(SALVAGE_ID)
		if gatherer == null or salvage == null:
			_fail("heat-leg gatherer or salvage view missing for worker %d" % worker_id)
			return
		await _click_view(gatherer, MOUSE_BUTTON_LEFT)
		await _click_view(salvage, MOUSE_BUTTON_RIGHT)
	var barracks_anchor := SmokeHelpers.barracks_anchor(research_center)
	if barracks_anchor.x < 0:
		_fail("no valid Barracks anchor in the Research Center's west ring")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/BarracksButton") as Button, barracks_anchor)
	var barracks := await _wait_building("Barracks", 25.0)
	if barracks == null:
		return
	var barracks_id := int(barracks.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(barracks_id), 40.0, "Barracks never completed"):
		return

	# Zero-demand defenses never feed the heat ledger: the builder raises a
	# Wall and a Gate while the funding gather still runs, so both stand
	# complete when the deficit below arrives — the stage stays pinned and
	# neither view ever takes the cold overlay. Each site completes before
	# the builder is reassigned, and Wall/Gate tool arming is cleared with
	# Esc so subsequent clicks target views cleanly.
	var wall_anchor := SmokeHelpers.ring_anchor("Wall", research_center)
	if wall_anchor.x < 0:
		_fail("no valid heat-leg Wall anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/WallButton") as Button, wall_anchor)
	var heat_wall := await _wait_building("Wall", 25.0)
	if heat_wall == null:
		return
	var heat_wall_id := int(heat_wall.get_meta("building_id"))
	var wall_esc_march := _slow_for_input()
	_key_tap(KEY_ESCAPE)
	# _key_tap dispatched synchronously, so the sticky Wall tool's cancel
	# already ran; the frame only syncs view state before the read.
	await get_tree().process_frame
	_restore_march(wall_esc_march)
	if str(get_node("Main").get("_menu")) != "defense" \
			or str(get_node("Main").get("_placement_kind")) != "" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("Wall Esc left placement/Defense open or paused the match: menu=%s placement=%s phase=%s" % [
			str(get_node("Main").get("_menu")), str(get_node("Main").get("_placement_kind")),
			str(GrusBridge.session_snapshot().get("phase", ""))])
		return
	if not await _wait_until(_building_complete_at.bind(heat_wall_id), 15.0, "heat-leg Wall never completed"):
		return

	var gate_anchor := SmokeHelpers.ring_anchor("Gate", research_center)
	if gate_anchor.x < 0:
		_fail("no valid heat-leg Gate anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/GateButton") as Button, gate_anchor)
	var heat_gate := await _wait_building("Gate", 25.0)
	if heat_gate == null:
		return
	var heat_gate_id := int(heat_gate.get_meta("building_id"))
	var gate_esc_march := _slow_for_input()
	_key_tap(KEY_ESCAPE)
	# _key_tap dispatched synchronously; the frame only syncs view state.
	await get_tree().process_frame
	_restore_march(gate_esc_march)
	if str(get_node("Main").get("_menu")) != "defense" \
			or str(get_node("Main").get("_placement_kind")) != "" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("Gate Esc left placement/Defense open or paused the match: menu=%s placement=%s phase=%s" % [
			str(get_node("Main").get("_menu")), str(get_node("Main").get("_placement_kind")),
			str(GrusBridge.session_snapshot().get("phase", ""))])
		return
	if not await _wait_until(_building_complete_at.bind(heat_gate_id), 15.0, "heat-leg Gate never completed"):
		return

	if not await _wait_until(
			func(): return int(GrusBridge.economy_snapshot().get("scrap", -1)) >= HEAT_FUNDING_SCRAP,
			120.0, "heat leg never banked %d Scrap through real gather cycles" % HEAT_FUNDING_SCRAP):
		return

	# Step 7: the Barracks is the single military producer — it accepts both
	# Guard and Rifleman on one FIFO queue, each charged once at acceptance.
	# The ring slot west of the city is probed off the live RC view.
	if _blocked_reason(barracks_id) != 0 or _queue_label(barracks_id) != "" \
			or not _training_queue(barracks_id).is_empty():
		_fail("fresh Barracks queue is not idle and unblocked: blocked=%d label=%s queue=%s" % [
			_blocked_reason(barracks_id), _queue_label(barracks_id), _training_queue(barracks_id)])
		return

	# HPA-181 heat boundary leg, all through real UI placement paths and
	# funded inside this post-reset leg. Warm baseline first: the Research
	# Center (15 supply / 10 demand) plus the completed Barracks (+3 demand)
	# reads 15/13, still a full 100%.
	if not await _wait_until(
			_heat_stage_ok.bind(15, 13, 1.0, "15 / 13 · surface 100%"),
			10.0, "heat baseline after the Barracks never read 15/13 at 100%"):
		return
	# HPA-1354 freeze-warning baseline while warm: the count is a delta
	# against this leg only (a fixture reset clears cue telemetry), and the
	# controller's cold edge flag must read re-armed at 100%.
	var smoke_fx := get_node("Main/CombatFx")
	var smoke_main := get_node("Main")
	var freeze_baseline := int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0))
	if bool(smoke_main.get("_was_cold")):
		_fail("the controller's cold edge flag stayed set while the surface read 100%")
		return
	# Funding proven earlier in the leg — retire the gatherers like the
	# first leg: finite
	# sources idle workers at drop-off slots at 20x, and the later
	# stockpile-unchanged assertions (queue charge, enqueue rejects) need a
	# quiet Scrap flow to stay exact. They still march, so gate the parks
	# like the first leg's.
	for worker_id in [1, 2, 3]:
		if not await _park_at_staging(worker_id, true):
			return

	# Cold demand: Depot (+1) and Gun Turret (+2) push demand past supply —
	# 15/16 ≈ 93.75%, reported as 94% (a deficit never rounds up to 100%) —
	# and every completed demand-bearing friendly view must carry the icy
	# overlay on its active model while it stands.
	var depot_anchor := SmokeHelpers.ring_anchor("Depot", research_center)
	if depot_anchor.x < 0:
		_fail("no valid heat-leg Depot anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/DepotButton") as Button, depot_anchor)
	var heat_depot := await _wait_building("Depot", 25.0)
	if heat_depot == null:
		return
	var heat_depot_id := int(heat_depot.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(heat_depot_id), 30.0, "heat-leg Depot never completed"):
		return

	var turret_anchor := SmokeHelpers.ring_anchor("GunTurret", research_center)
	if turret_anchor.x < 0:
		_fail("no valid heat-leg Gun Turret anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/GunTurretButton") as Button, turret_anchor)
	var heat_turret := await _wait_building("GunTurret", 25.0)
	if heat_turret == null:
		return
	var heat_turret_id := int(heat_turret.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(heat_turret_id), 35.0, "heat-leg Gun Turret never completed"):
		return
	if not await _wait_until(
			_heat_stage_ok.bind(15, 16, 0.9375, "15 / 16 · surface 94%"),
			10.0, "cold stage after Depot+Turret never read 15/16 at 94%"):
		return
	var heat_views: Array[Node3D] = [research_center, barracks, heat_depot, heat_turret]
	if not await _wait_until_at_1x(_all_overlaid.bind(heat_views, true), 10.0,
			"cold overlay never reached the completed demand-bearing views"):
		return
	# HPA-1354: the first cold edge played exactly one freeze warning and
	# latched the controller's cold flag while Playing.
	if int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)) != freeze_baseline + 1 \
			or not bool(smoke_main.get("_was_cold")):
		_fail("the first cold transition did not play exactly one freeze warning: count=%d baseline=%d was_cold=%s" % [
			int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)),
			freeze_baseline, str(smoke_main.get("_was_cold"))])
		return
	# Opt-in real-render evidence of the icy tint on cold painted sprites.
	var cold_capture := await _capture_at_1x("economy-cold")
	if not cold_capture.is_empty():
		_fail(cold_capture)
		return
	var heat_bunkhouse_anchor := SmokeHelpers.ring_anchor("Bunkhouse", research_center)
	if heat_bunkhouse_anchor.x < 0:
		_fail("no valid heat-leg Bunkhouse anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button, heat_bunkhouse_anchor)
	var heat_bunkhouse := await _wait_building("Bunkhouse", 25.0)
	if heat_bunkhouse == null:
		return
	var heat_bunkhouse_id := int(heat_bunkhouse.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(heat_bunkhouse_id), 30.0, "heat-leg Bunkhouse never completed"):
		return
	if not await _wait_until(
			_heat_stage_ok.bind(15, 17, 15.0 / 17.0, "15 / 17 · surface 88%"),
			10.0, "cold stage after the Bunkhouse completion never read 15/17 at 88%"):
		return
	heat_views.append(heat_bunkhouse)
	if not await _wait_until_at_1x(_all_overlaid.bind(heat_views, true), 10.0,
			"cold overlay never reached the completed Bunkhouse"):
		return
	# HPA-1354: staying cold at 88% must not repeat the warning.
	if int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)) != freeze_baseline + 1 \
			or not bool(smoke_main.get("_was_cold")):
		_fail("remaining cold at 88% repeated the freeze warning or dropped the cold flag: count=%d baseline=%d was_cold=%s" % [
			int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)),
			freeze_baseline, str(smoke_main.get("_was_cold"))])
		return
	# The zero-demand defenses standing through this deficit never take the
	# cold overlay — and the 15/17 stage above already proved their presence
	# never moves the heat ledger.
	if not _overlay_is(heat_wall, false):
		_fail("the zero-demand Wall took the cold overlay")
		return
	if not _overlay_is(heat_gate, false):
		_fail("the zero-demand Gate took the cold overlay")
		return

	# The fueled Coal Furnace (+12 supply) restores 27/17 — clamped back to
	# a full 100% — and every cold view must drop the icy overlay entirely.
	# The Furnace itself demands no heat, so it never overlays. Then the burn: the
	# completed Furnace drains whole Coal from the Team-1 stockpile while
	# Playing, so the stockpile must visibly decrease.
	var furnace_anchor := SmokeHelpers.ring_anchor("CoalFurnace", research_center)
	if furnace_anchor.x < 0:
		_fail("no valid heat-leg Coal Furnace anchor near the Research Center")
		return
	await _place_building(builder, get_node("Main/HUD/CommandPanel/BuildGrid/CoalFurnaceButton") as Button, furnace_anchor)
	var heat_furnace := await _wait_building("CoalFurnace", 25.0)
	if heat_furnace == null:
		return
	var furnace_id := int(heat_furnace.get_meta("building_id"))
	if not await _wait_until(_building_complete_at.bind(furnace_id), 30.0, "heat-leg Coal Furnace never completed"):
		return
	if not await _wait_until(
			_heat_stage_ok.bind(27, 17, 1.0, "27 / 17 · surface 100%"),
			10.0, "warm stage after the Coal Furnace never read 27/17 at 100%"):
		return
	if not await _wait_until_at_1x(_all_overlaid.bind(heat_views, false), 10.0,
			"cold overlay never cleared after the Coal Furnace completed"):
		return
	# HPA-1354: sustained warm recovery re-arms the cold flag without
	# replaying the warning. The re-arm is deliberately delayed so a two-second
	# single-Coal warm pulse cannot flap it.
	if not await _wait_until(
			func(): return not bool(smoke_main.get("_was_cold")),
			10.0, "sustained warm recovery never re-armed the controller's cold edge flag"):
		return
	if int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)) != freeze_baseline + 1:
		_fail("warm recovery replayed the freeze warning: count=%d baseline=%d" % [
			int((smoke_fx.get("cue_counts") as Dictionary).get("freeze_warning", 0)), freeze_baseline])
		return
	# Opt-in real-render evidence of the restored warm WHITE modulate.
	var warm_capture := await _capture_at_1x("economy-warm")
	if not warm_capture.is_empty():
		_fail(warm_capture)
		return
	if not _overlay_is(heat_furnace, false):
		_fail("the Coal Furnace (zero heat demand) took the cold overlay")
		return
	var coal_before_burn := int(GrusBridge.economy_snapshot().get("coal", -1))
	if not await _wait_until(
			func(): return int(GrusBridge.economy_snapshot().get("coal", -1)) < coal_before_burn,
			15.0, "fueled Coal Furnace never decreased the Coal stockpile"):
		return

	# Every live view placed this leg — RC, Barracks, Depot, Turret,
	# Bunkhouse, Wall, Gate, Furnace — renders its finished representation
	# (painted sprite, retained Wall/Gate GLB) scaled and grounded by the
	# catalogue footprint, whatever the heat stage did.
	for node in get_tree().get_nodes_in_group("building_views"):
		var view := node as Node3D
		var kind := str(view.get_meta("building_kind", ""))
		var model_error := SmokeHelpers.building_model_error(view, kind, true)
		if not model_error.is_empty():
			_fail("completed %s does not render its finished representation: %s" % [kind, model_error])
			return
		var art_error := SmokeHelpers.view_art_error(view)
		if not art_error.is_empty():
			_fail("completed %s fails the catalogue geometry contract: %s" % [kind, art_error])
			return

	await _select_building(barracks)
	var barracks_main := get_node("Main") as Node3D
	if str(barracks_main.get("_menu")) != "city":
		_fail("selecting the Barracks dismissed the open City submenu")
		return
	if not await _wait_until(func():
			return not worker_button.visible and filter_guard_button.visible \
				and filter_rifleman_button.visible \
				and not train_grid.is_visible_in_tree() \
				and not worker_button.is_visible_in_tree() \
				and not filter_guard_button.is_visible_in_tree() \
				and not filter_rifleman_button.is_visible_in_tree(),
			5.0, "Barracks selection did not filter train tiles to Guard/Rifleman behind the City submenu",
			func(): return "menu=%s train=%s worker=%s guard=%s rifleman=%s" % [
				str(barracks_main.get("_menu")), str(train_grid.is_visible_in_tree()),
				str(worker_button.is_visible_in_tree()), str(filter_guard_button.is_visible_in_tree()),
				str(filter_rifleman_button.is_visible_in_tree())]):
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		(get_node("Main/HUD/CommandPanel/BackButton") as Button).get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return str(barracks_main.get("_menu")) == "root" and root_row.is_visible_in_tree() \
				and train_grid.is_visible_in_tree() \
				and not worker_button.is_visible_in_tree() \
				and filter_guard_button.is_visible_in_tree() \
				and filter_rifleman_button.is_visible_in_tree() \
				and str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "Back did not expose the Guard/Rifleman training row at the root",
			func(): return "menu=%s root=%s train=%s worker=%s guard=%s rifleman=%s" % [
				str(barracks_main.get("_menu")), str(root_row.is_visible_in_tree()),
				str(train_grid.is_visible_in_tree()), str(worker_button.is_visible_in_tree()),
				str(filter_guard_button.is_visible_in_tree()),
				str(filter_rifleman_button.is_visible_in_tree())]):
		return
	# Incomplete producer: the same completed Barracks snapshot marked
	# incomplete must hide Guard/Rifleman from an already visible row, so
	# removing the HUD's `complete` gate would fail here (a Bunkhouse has no
	# matching training tiles and could not catch that). Presentation-only and
	# synchronous — the live snapshot is restored immediately, so no gameplay
	# frame or accelerated leg is perturbed.
	var no_units: Array[int] = []
	var live_barracks: Dictionary = GrusBridge.building_snapshot(barracks_id).duplicate()
	var incomplete_barracks: Dictionary = live_barracks.duplicate()
	incomplete_barracks["complete"] = false
	if not bool(live_barracks.get("complete", false)) \
			or bool(incomplete_barracks.get("complete", true)):
		_fail("incomplete-Barracks probe did not start from a completed producer copy: %s / %s" % [
			live_barracks, incomplete_barracks])
		return
	get_node("Main/HUD").call("refresh_selection", no_units, barracks_id,
		incomplete_barracks, {}, {}, -1.0, -1.0)
	var incomplete_train_error := _training_row_hidden_error("incomplete Barracks")
	if not incomplete_train_error.is_empty():
		_fail(incomplete_train_error)
		return
	get_node("Main/HUD").call("refresh_selection", no_units, barracks_id,
		live_barracks, {}, {}, -1.0, -1.0)
	if not (filter_guard_button.is_visible_in_tree() \
			and filter_rifleman_button.is_visible_in_tree()):
		_fail("the live training row did not return after the incomplete Barracks probe")
		return
	# Hostile producer: the same completed Barracks snapshot under Team 2 must
	# hide the row. The row is visible here, so the check is not vacuous.
	var hostile_barracks: Dictionary = live_barracks.duplicate()
	hostile_barracks["team_id"] = 2
	get_node("Main/HUD").call("refresh_selection", no_units, barracks_id,
		hostile_barracks, {}, {}, -1.0, -1.0)
	var hostile_train_error := _training_row_hidden_error("hostile Barracks")
	if not hostile_train_error.is_empty():
		_fail(hostile_train_error)
		return
	get_node("Main/HUD").call("refresh_selection", no_units, barracks_id,
		live_barracks, {}, {}, -1.0, -1.0)
	if not (filter_guard_button.is_visible_in_tree() \
			and filter_rifleman_button.is_visible_in_tree()):
		_fail("the live training row did not return after the hostile Barracks probe")
		return
	# HPA-698 modal Rally: the tile arms rally, the next real right-click
	# dispatches set_rally and consumes the order once. The rally apron is
	# off the authored framing like the staging apron, so the click takes
	# the same verified recenter path — but dispatches synchronously through
	# push_input: "Rally point queued" is a transient the next _process
	# mirrors over with the bridge verdict, so it must be read before any
	# awaited frame. The pre-dispatch slot re-verifies the armed order and
	# the Barracks selection after the buffered-input drain.
	var barracks_status := barracks_main.get_node("HUD/CommandStatus") as Label
	var rally_tile := barracks_main.get_node("HUD/CommandPanel/OrderGrid/RallyButton") as Button
	await _click_button(rally_tile)
	if str(barracks_main.get("_armed_order")) != "rally" or not rally_tile.button_pressed:
		_fail("Rally tile did not arm the modal rally on the selected Barracks")
		return
	var rally_revision := int(GrusBridge.command_feedback_revision())
	var rally_march := _slow_for_input()
	var rally_screen := await _world_click_screen_visible(Vector2(_rally_cell), 0.25)
	if rally_screen == Vector2.INF:
		_restore_march(rally_march)
		_fail("the armed Rally click point never projected to an open clickable view")
		return
	if str(barracks_main.get("_armed_order")) != "rally" \
			or int(barracks_main.get("selected_building_id")) != barracks_id:
		_restore_march(rally_march)
		_fail("the armed Barracks Rally lost its order or selection before dispatch")
		return
	SmokeHelpers.push_mouse_click(get_tree(), rally_screen, MOUSE_BUTTON_RIGHT)
	# Capture the transient and the consumed order before the framing
	# restore's awaited frames let _process mirror the bridge verdict over
	# the status text.
	var rally_status := barracks_status.text
	var rally_consumed := str(barracks_main.get("_armed_order")) == ""
	var rally_restored := await _restore_view_framing(rally_screen)
	_restore_march(rally_march)
	if not rally_restored:
		_fail("the armed Rally framing restore never settled")
		return
	if rally_status != "Rally point queued" or not rally_consumed:
		_fail("armed Rally did not consume into set_rally: %s" % rally_status)
		return
	if not await _wait_until(_rally_stored.bind(barracks_id), 10.0,
			"armed Rally did not store the Barracks rally point"):
		return
	if not await _wait_until(func(): return int(GrusBridge.command_feedback_revision()) > rally_revision,
			10.0, "armed Rally produced no sim verdict"):
		return
	var food_before := int(GrusBridge.economy_snapshot().get("food", -1))
	var scrap_before := int(GrusBridge.economy_snapshot().get("scrap", -1))
	await _click_button(get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/GuardButton") as Button)
	await _click_button(get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/RiflemanButton") as Button)
	if not await _wait_until(func(): return _queue_label(barracks_id) == "Guard", 10.0,
			"Guard never entered the Barracks queue"):
		return
	if not await _wait_until(func(): return _queue_progress(barracks_id) > 0.0, 10.0,
			"Guard queue progress never started"):
		return
	var mid_queue := _queue_progress(barracks_id)
	if mid_queue < 1.0 and not await _wait_until(func(): return _queue_progress(barracks_id) > mid_queue, 10.0,
			"Guard queue progress never advanced"):
		return
	# Both jobs charged once at enqueue: 60f Guard + 40f/40w Rifleman (the
	# second click lands on the next command tick, so poll briefly). The
	# ordered training_queue must carry both labels before the 20x head
	# Guard can finish.
	if not await _wait_until(
			func():
				var charged: Dictionary = GrusBridge.economy_snapshot()
				return _training_queue(barracks_id) == ["Guard", "Rifleman"] \
					and int(charged.get("food", -1)) == food_before - 100 \
					and int(charged.get("scrap", -1)) == scrap_before - 40,
			10.0, "Barracks enqueue did not charge Guard+Rifleman once into a FIFO training_queue"):
		return
	if _training_queue(barracks_id) != ["Guard", "Rifleman"]:
		_fail("Barracks training_queue lost FIFO order while Guard is the head: %s" % [
			_training_queue(barracks_id)])
		return
	# The Barracks is a Guard/Rifleman producer: the Worker tile is hidden and
	# the two FIFO jobs fill the first two of the five fixed sockets.
	if not await _wait_until(func():
			return not worker_button.is_visible_in_tree() \
				and filter_guard_button.is_visible_in_tree() \
				and filter_rifleman_button.is_visible_in_tree(),
			5.0, "Barracks selection did not filter train tiles to Guard/Rifleman"):
		return
	if not await _wait_until(func():
			return (sockets.get_child(0).get_node("Icon") as TextureRect).texture != null \
				and (sockets.get_child(0).get_node("Icon") as TextureRect).texture.resource_path \
					== "res://assets/ui/icons/units/guard.png" \
				and (sockets.get_child(1).get_node("Icon") as TextureRect).texture != null \
				and (sockets.get_child(1).get_node("Icon") as TextureRect).texture.resource_path \
					== "res://assets/ui/icons/units/rifleman.png" \
				and (sockets.get_child(2).get_node("Icon") as TextureRect).texture == null \
				and not overflow_chip.visible,
			5.0, "Barracks FIFO sockets do not render Guard then Rifleman with empty overflow"):
		return
	queue_layout_error = _queue_layout_error(sockets, "Barracks FIFO")
	if not queue_layout_error.is_empty():
		_fail(queue_layout_error)
		return
	painted_error = _queue_separation_error(sockets, 2, "Barracks FIFO")
	if not painted_error.is_empty():
		_fail(painted_error)
		return
	# HPA-698 finding 2: the two painted portraits are named from the same live
	# ordered FIFO, and the head's accessible name carries its live timer text.
	if not await _wait_until(
			func():
				var fifo_queue := _training_queue(barracks_id)
				return fifo_queue.size() == 2 \
					and _queue_accessibility_error(sockets, fifo_queue, "Barracks FIFO").is_empty(),
			5.0, "Barracks FIFO sockets do not name the live Guard then Rifleman jobs",
			func(): return "queue=%s %s" % [
				_training_queue(barracks_id),
				_queue_accessibility_error(sockets, _training_queue(barracks_id), "Barracks FIFO")]):
		return
	capture_error = await _capture_at_1x("economy-queue-barracks")
	if not capture_error.is_empty():
		_fail(capture_error)
		return
	# HPA-698 deferred gap: losing producer selection must clear the row only
	# through the selection change itself. Exercise that while the live FIFO
	# still names a job, then reselect the producer and keep the journey live;
	# the drained check later can no longer stand in for a populated clear.
	# Both selection changes run on the 1x clock and each observation requires
	# a still-queued job, so a 20x drain can never pass for a selection clear.
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to slow Bevy virtual time for the populated selection-loss probe")
		return
	var populated_queue := _training_queue(barracks_id)
	if populated_queue.is_empty() \
			or (sockets.get_child(0) as Control).accessibility_name.is_empty():
		_fail("populated selection-loss probe started without a named live job: %s" % [populated_queue])
		return
	if not await _select_unit(4):
		return
	if not await _wait_until(func():
				return _selected_ids() == [4] and not sockets.is_visible_in_tree() \
					and not _training_queue(barracks_id).is_empty() \
					and _queue_accessibility_error(sockets, [], "populated selection loss").is_empty(),
			5.0, "selecting a non-producer with a populated FIFO did not clear the queue names"):
		return
	await _select_building(barracks)
	if not await _wait_until(func():
				return int((get_node("Main") as Node3D).get("selected_building_id")) == barracks_id \
					and sockets.is_visible_in_tree() \
					and not _training_queue(barracks_id).is_empty() \
					and _queue_accessibility_error(
						sockets, _training_queue(barracks_id), "reselected Barracks").is_empty(),
			5.0, "reselected Barracks did not restore its live queue row"):
		return
	if not GrusBridge.set_sim_speed(_march_speed()):
		_fail("failed to restore the march clock after the populated selection-loss probe")
		return
	var guard_seconds := float(catalogue_units.get("Guard", {}).get("seconds", 0))
	var head_time_text := (sockets.get_child(0).get_node("Time") as Label).text
	var head_time_value := head_time_text.trim_suffix("s")
	if not head_time_value.is_valid_int() \
			or int(head_time_value) < 0 or int(head_time_value) > int(ceilf(guard_seconds)):
		_fail("Guard head socket shows %s, outside the catalogue %ds train time" % [
			head_time_text, int(guard_seconds)])
		return
	if not await _wait_until(func():
			var progress_bar := sockets.get_child(0).get_node("Progress") as ProgressBar
			return progress_bar.visible \
				and absf(progress_bar.value - _queue_progress(barracks_id) * 100.0) <= 12.0,
			5.0, "Guard head socket progress does not track the live queue_progress"):
		return
	var guard_box := {}
	if not await _wait_until(_unit_of_kind_present.bind("Guard", 5, guard_box), 30.0,
			"trained Guard view never appeared"):
		return
	if not await _wait_until(func(): return _queue_label(barracks_id) == "Rifleman", 15.0,
			"Rifleman never became the FIFO head after the Guard spawned"):
		return
	if _training_queue(barracks_id) != ["Rifleman"]:
		_fail("Barracks training_queue did not transition to the Rifleman head: %s" % [
			_training_queue(barracks_id)])
		return
	if not await _wait_until(func():
			return (sockets.get_child(0).get_node("Icon") as TextureRect).texture != null \
				and (sockets.get_child(0).get_node("Icon") as TextureRect).texture.resource_path \
					== "res://assets/ui/icons/units/rifleman.png" \
				and (sockets.get_child(1).get_node("Icon") as TextureRect).texture == null \
				and _queue_accessibility_error(
					sockets, _training_queue(barracks_id), "Rifleman head").is_empty(),
			5.0, "queue sockets did not shift to the named Rifleman FIFO head"):
		return
	var rifleman_box := {}
	if not await _wait_until(_unit_of_kind_present.bind("Rifleman", 5, rifleman_box), 35.0,
			"trained Rifleman view never appeared"):
		return
	if not await _wait_until(func(): return _queue_label(barracks_id) == "", 15.0,
			"Rifleman job never left the Barracks queue"):
		return
	if not _training_queue(barracks_id).is_empty():
		_fail("Barracks training_queue did not empty after the Rifleman spawned: %s" % [
			_training_queue(barracks_id)])
		return
	# HPA-698 finding 2: an emptied queue keeps the producer selected but must
	# drop every job name, so the drained sockets cannot read as stale jobs.
	if not await _wait_until(
			func(): return _queue_accessibility_error(sockets, _training_queue(barracks_id), "Barracks drained").is_empty(),
			5.0, "drained Barracks sockets still name a finished job",
			func(): return _queue_accessibility_error(sockets, _training_queue(barracks_id), "Barracks drained")):
		return
	# ...and losing producer selection clears the row and its names: the parked
	# worker is a real non-producer selection reached through real left clicks.
	if not await _select_unit(4):
		return
	if not await _wait_until(func():
			return _selected_ids() == [4] and not sockets.is_visible_in_tree() \
				and _queue_accessibility_error(sockets, [], "cleared selection").is_empty(),
			5.0, "losing producer selection did not clear the queue names"):
		return
	# Park both combatants at staging so their live views cannot intercept the
	# Barracks-origin click below. Stable ids, never the captured view.
	for unit_box in [guard_box, rifleman_box]:
		if not await _park_at_staging(int(unit_box.get("id", -1))):
			return

	# Step 8 recap: construction ramp (Bunkhouse), queue ramps (Guard/Rifleman),
	# the Occupied reject code, and the blocked fields were all asserted at
	# their stages above; finish with the final economy state and unblocked
	# producers.
	var final: Dictionary = GrusBridge.economy_snapshot()
	if int(final.get("population_cap", -1)) != 20 or int(final.get("population_used", -1)) != 6:
		_fail("military production leg did not finish at population 6 of 20: %s" % [final])
		return
	for producer_id in [research_center_id, barracks_id]:
		if _blocked_reason(producer_id) != 0:
			_fail("producer %d ended with a blocked queue" % producer_id)
			return

	# Step 9: the same UI train path that accepted solvent enqueues now
	# runs the Food stockpile dry. Every gatherer is retired, so each real
	# GuardButton click charges exactly the catalogue Guard cost until the
	# stockpile cannot pay; an identical click on the drained-empty queue
	# must then reject InsufficientResources and leave stockpiles, the
	# queue and the building census untouched.
	await _select_building(barracks)
	var main := get_node("Main") as Node3D
	var selected_after_pick := int(main.get("selected_building_id"))
	if selected_after_pick != barracks_id:
		var screen := _camera.unproject_position(barracks.global_position)
		var unit_pick = main.call("_nearest_view", "unit_views", screen, 1) as Node3D
		var building_pick = main.call("_building_at", screen, 1) as Node3D
		var selected_unit := _unit_view(6)
		var session_panel := main.get_node("HUD/SessionPanel") as Control
		_fail("Barracks click did not select its producer: wanted=%d selected=%d unit_pick=%s building_pick=%s screen=%s barracks=%s visible=%s panel=%s phase=%s placement=%s left_pressed=%s last_press=%s selected_units=%s selected_unit_screen=%s" % [
			barracks_id, selected_after_pick,
			str(unit_pick.get_meta("unit_id", -1)) if unit_pick != null else "none",
			str(building_pick.get_meta("building_id", -1)) if building_pick != null else "none",
			screen, barracks.global_position, barracks.is_visible_in_tree(), session_panel.visible,
			str(main.get("_session_phase")), str(main.get("_placement_kind")),
			str(main.get("_left_pressed")), str(main.get("_left_press_position")),
			str(main.get("selected_ids")),
			_camera.unproject_position(selected_unit.global_position) if selected_unit != null else "missing"])
		return
	if not await _wait_until(func(): return filter_guard_button.is_visible_in_tree(),
			5.0, "reselecting the Barracks did not restore its Guard tile"):
		return
	var guard_button := get_node("Main/HUD/CommandPanel/RootRow/TrainGrid/GuardButton") as Button
	var insufficient := false
	# The bound comes from live Food: each accepted click charges
	# guard_food, so food/guard_food + 1 clicks always reach the reject.
	var guard_food := int(guard_entry.get("food", 60))
	var attempts := int(GrusBridge.economy_snapshot().get("food", 0)) / guard_food + 1
	for _attempt in attempts:
		var revision: int = GrusBridge.command_feedback_revision()
		var before_click := {
			"food": int(GrusBridge.economy_snapshot().get("food", -1)),
			"scrap": int(GrusBridge.economy_snapshot().get("scrap", -1)),
			"coal": int(GrusBridge.economy_snapshot().get("coal", -1)),
			"queue": _queue_label(barracks_id),
			"blocked": _blocked_reason(barracks_id),
			"buildings": get_tree().get_nodes_in_group("building_views").size(),
		}
		await _click_button(guard_button)
		if not await _wait_until(
				func(): return GrusBridge.command_feedback_revision() != revision,
				10.0, "Guard enqueue command was never processed"):
			return
		var after_click: Dictionary = GrusBridge.economy_snapshot()
		var reject_code := int(after_click.get("last_reject_code", -1))
		if reject_code == -1:
			# A solvent click is accepted and charged exactly once.
			if int(after_click.get("food", -1)) != before_click["food"] - guard_food:
				var selected_id := int(get_node("Main").get("selected_building_id"))
				var selected: Dictionary = GrusBridge.building_snapshot(selected_id)
				_fail("accepted Guard enqueue did not charge exactly %d food: %s -> %s; selected=%d kind=%s status=%s feedback=%s phase=%s wave=%s" % [
					guard_food, before_click, after_click, selected_id, str(selected.get("kind", "")),
					str((get_node("Main/HUD/CommandStatus") as Label).text), GrusBridge.command_feedback(),
					str(GrusBridge.session_snapshot()), GrusBridge.wave_snapshot()])
				return
			continue
		if reject_code != REJECT_INSUFFICIENT:
			_fail("Guard enqueue rejected with unexpected code %d (expected %d)" % [reject_code, REJECT_INSUFFICIENT])
			return
		# The rejected click changed nothing: identical stockpiles, queue
		# and building census — the enqueue was refused before any state
		# was touched.
		# A rejected enqueue can never add Coal, so only an increase fails:
		# the Furnace's live burn may freely drop Coal while the
		# click-to-feedback window spans any number of ticks. Food/Scrap
		# must match exactly (every gatherer is retired by now).
		if int(after_click.get("food", -1)) != before_click["food"] \
				or int(after_click.get("scrap", -1)) != before_click["scrap"] \
				or int(after_click.get("coal", -1)) > before_click["coal"]:
			_fail("rejected Guard enqueue still moved the stockpile")
			return
		if _queue_label(barracks_id) != before_click["queue"] \
				or _blocked_reason(barracks_id) != before_click["blocked"]:
			_fail("rejected Guard enqueue still touched the Barracks queue")
			return
		if get_tree().get_nodes_in_group("building_views").size() != before_click["buildings"]:
			_fail("rejected Guard enqueue still changed the building census")
			return
		insufficient = true
		break
	if not insufficient:
		_fail("%d Guard enqueue(s) never hit InsufficientResources" % attempts)
		return

	# The accepted drain jobs must leave the FIFO before the unaffordable
	# click re-tests it: an empty head label, zero progress and an empty
	# training_queue together are the authoritative "no jobs" proof.
	if not await _wait_until(func(): return _queue_label(barracks_id) == "" \
			and _queue_progress(barracks_id) == 0.0 \
			and _training_queue(barracks_id).is_empty(), 60.0,
			"accepted drain jobs never emptied the Barracks queue"):
		return
	var reject_revision: int = GrusBridge.command_feedback_revision()
	var unaffordable_before := {
		"food": int(GrusBridge.economy_snapshot().get("food", -1)),
		"scrap": int(GrusBridge.economy_snapshot().get("scrap", -1)),
		"coal": int(GrusBridge.economy_snapshot().get("coal", -1)),
		"blocked": _blocked_reason(barracks_id),
		"buildings": get_tree().get_nodes_in_group("building_views").size(),
	}
	# HPA-698: the unaffordable Guard tile must present the painted unaffordable
	# frame with its own hover lift while staying enabled, so this real click
	# still reaches the Rust InsufficientResources gate below.
	if not await _wait_until(func():
			return guard_button.theme_type_variation == &"UnaffordableTile",
			5.0, "unaffordable Guard tile never painted the unaffordable state"):
		return
	var unaffordable_tile := SmokeHelpers.unaffordable_tile_error(guard_button)
	if not unaffordable_tile.is_empty():
		_fail("unaffordable Guard tile: %s" % unaffordable_tile)
		return
	# HPA-698 readability follow-up: the clickable unaffordable state keeps its
	# catalogue price on the same readable band as the normal tiles.
	var unaffordable_price := SmokeHelpers.command_price_error(guard_button, "unaffordable Guard")
	if not unaffordable_price.is_empty():
		_fail(unaffordable_price)
		return
	await _click_button(guard_button)
	if not await _wait_until(
			func(): return GrusBridge.command_feedback_revision() != reject_revision,
			10.0, "unaffordable Guard enqueue was never processed"):
		return
	var unaffordable_after: Dictionary = GrusBridge.economy_snapshot()
	if int(unaffordable_after.get("last_reject_code", -1)) != REJECT_INSUFFICIENT:
		_fail("unaffordable Guard enqueue did not reject InsufficientResources: %s" % unaffordable_after)
		return
	# A rejected enqueue can never add Coal; the Furnace's live burn, never
	# the rejected enqueue, is free to decrement Coal across the window.
	if int(unaffordable_after.get("food", -1)) != unaffordable_before["food"] \
			or int(unaffordable_after.get("scrap", -1)) != unaffordable_before["scrap"] \
			or int(unaffordable_after.get("coal", -1)) > unaffordable_before["coal"]:
		_fail("rejected Guard enqueue still moved the stockpile")
		return
	if _queue_label(barracks_id) != "" or _queue_progress(barracks_id) != 0.0 \
			or not _training_queue(barracks_id).is_empty():
		_fail("rejected Guard enqueue still left a Barracks job: %s / %s" % [
			_queue_label(barracks_id), _training_queue(barracks_id)])
		return
	if _blocked_reason(barracks_id) != unaffordable_before["blocked"]:
		_fail("rejected Guard enqueue changed the Barracks blocked state")
		return
	if get_tree().get_nodes_in_group("building_views").size() != unaffordable_before["buildings"]:
		_fail("rejected Guard enqueue still changed the building census")
		return
	# The refused click leaves the Guard tile focused, still enabled and still
	# on its unaffordable plate: the real frame proves the clickable state.
	var unaffordable_capture := await _capture_at_1x(
		"command-tiles-unaffordable")
	if not unaffordable_capture.is_empty():
		_fail(unaffordable_capture)
		return
	if int(GrusBridge.economy_snapshot().get("idle_workers", 0)) < 1:
		_fail("no idle workers before idle navigation")
		return
	await _click_button(get_node("Main/HUD/EconomyPanel/IdleButton") as Button)
	if not await _wait_until(_single_ringed_idle_worker, 10.0,
			"idle navigation did not select an idle_worker_ids member"):
		return

	wave_error = SmokeHelpers.no_launched_wave_error("economy smoke")
	if not wave_error.is_empty():
		_fail(wave_error)
		return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to restore Bevy virtual time")
		return

	# HPA-1198: the Rust work-state push reached a real gathering/building
	# Worker view, whose swing cycle showed its painted action pose.
	if not _saw_worker_swing or UnitView.actions_played <= actions_before:
		_fail("no real Worker view drew its painted swing pose while working (working=%s swing_drawn=%s actions=%d)" % [
			_saw_worker_working, _saw_worker_swing, UnitView.actions_played - actions_before])
		return

	var end: Dictionary = GrusBridge.economy_snapshot()
	print("GRUS_ECONOMY_SMOKE_OK bunkhouse_model=site_to_sprite overlays=cold_warm_recovery zero_demand=wall_gate_furnace bounds=catalogue_grounded food=%d scrap=%d coal=%d cap=%d units=%d buildings=%d unaffordable_reject=%d elapsed_ms=%d" % [
		int(end.get("food", 0)),
		int(end.get("scrap", 0)),
		int(end.get("coal", 0)),
		int(end.get("population_cap", 0)),
		get_tree().get_nodes_in_group("unit_views").size(),
		get_tree().get_nodes_in_group("building_views").size(),
		REJECT_INSUFFICIENT,
		Time.get_ticks_msec() - _start_ms,
	])
	var quit_controller = get_node("Main")
	await quit_controller.request_quit()
