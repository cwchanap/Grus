extends Node

## HPA-449 survival lifecycle smoke. It uses the authored warning telegraph
## to scout with a live human unit, attacks an actual first-wave alien with
## trained Guards, verifies the Crystal reward and fog-gated marker path,
## then pauses, resumes into alien-caused Defeat, checks input lock, and
## restarts to the one-base fixture.

const TEST_VIEWPORT_SIZE := Vector2i(1280, 720)
## The authored default camera size (main.tscn Camera3D.size); world-art
## captures run at it and restore any zoom the journey had set.
const INITIAL_CAMERA_SIZE := 27.0

## RejectReason declaration order (crates/grus-sim/src/commands.rs):
## InsufficientResources is the 9th variant (0-based 8) and SessionLocked
## the 18th (0-based 17); -1 means no rejection.
const REJECT_INSUFFICIENT_RESOURCES := 8
const REJECT_SESSION_LOCKED := 17
const ALIEN_KINDS := ["Swarmer", "Spitter", "Brute", "Behemoth"]
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const StoryIntro := preload("res://scripts/story_intro.gd")
const UnitView := preload("res://scripts/unit_view.gd")
const CombatFxScript := preload("res://scripts/combat_fx.gd")
const LostGatesScript := preload("res://scripts/lost_gates.gd")

## HPA-1108 exact cue inventory: cue id -> [ogg resource path, voice count,
## stream loop]. Combat one-shots take two voices; everything else is one.
const EXPECTED_CUE_STREAMS := {
	"gun_turret_fire": ["res://assets/audio/combat/gun_turret_fire.ogg", 2, false],
	"flame_tower_fire": ["res://assets/audio/combat/flame_tower_fire.ogg", 2, false],
	"crystal_lance_fire": ["res://assets/audio/combat/crystal_lance_fire.ogg", 2, false],
	"guard_attack": ["res://assets/audio/combat/guard_attack.ogg", 2, false],
	"rifleman_shot": ["res://assets/audio/combat/rifleman_shot.ogg", 2, false],
	"swarmer_attack": ["res://assets/audio/combat/swarmer_attack.ogg", 2, false],
	"spitter_attack": ["res://assets/audio/combat/spitter_attack.ogg", 2, false],
	"brute_attack": ["res://assets/audio/combat/brute_attack.ogg", 2, false],
	"behemoth_attack": ["res://assets/audio/combat/behemoth_attack.ogg", 2, false],
	"swarmer_death": ["res://assets/audio/combat/swarmer_death.ogg", 2, false],
	"spitter_death": ["res://assets/audio/combat/spitter_death.ogg", 2, false],
	"brute_death": ["res://assets/audio/combat/brute_death.ogg", 2, false],
	"behemoth_death": ["res://assets/audio/combat/behemoth_death.ogg", 2, false],
	"wave_horn": ["res://assets/audio/alerts/wave_horn.ogg", 1, false],
	"freeze_warning": ["res://assets/audio/alerts/freeze_warning.ogg", 1, false],
	"victory": ["res://assets/audio/alerts/victory.ogg", 1, false],
	"defeat": ["res://assets/audio/alerts/defeat.ogg", 1, false],
	"winter_wind": ["res://assets/audio/ambience/winter_wind_loop.ogg", 1, true],
	"prep_theme": ["res://assets/audio/music/prep_theme_loop.ogg", 1, true],
	"wave_theme": ["res://assets/audio/music/wave_theme_loop.ogg", 1, true],
}

## The one attack/death route table the production CombatFx script must
## expose, kind for kind — a swapped or missing route fails the leg.
const EXPECTED_ATTACK_ROUTES := {
	"GunTurret": "gun_turret_fire",
	"FlameTower": "flame_tower_fire",
	"CrystalLance": "crystal_lance_fire",
	"Guard": "guard_attack",
	"Rifleman": "rifleman_shot",
	"Swarmer": "swarmer_attack",
	"Spitter": "spitter_attack",
	"Brute": "brute_attack",
	"Behemoth": "behemoth_attack",
}

const EXPECTED_DEATH_ROUTES := {
	"Swarmer": "swarmer_death",
	"Spitter": "spitter_death",
	"Brute": "brute_death",
	"Behemoth": "behemoth_death",
}

var _main: Node3D
var _fx: Node3D
var _actions_before_journey := 0
var _saw_attack_pose := false
var _minimap: Control
## Wave-smoke stage-5 handshake: `_defeat_wait_open` marks the window where
## the concurrent presentation probes may mutate HUD/input state; the wave
## coroutine raises `_stage5_parked` when it reaches its gate and
## `_stage5_probes_done` when its copied-snapshot probes have fully
## returned — the completion handshake that lets this journey freeze the
## sim for exactly that span so the core cannot die mid-probe.
var _defeat_wait_open := false
var _stage5_parked := false
var _stage5_probes_done := false
## Summed _process delta: the WASD regression's frame clock. The controller
## pans with the same per-frame delta, so displacement / Σdelta over exactly
## the held frames is the pan speed at any host load or sim speed.
var _frame_delta_sum := 0.0

func _process(delta: float) -> void:
	_frame_delta_sum += delta

func _ready() -> void:
	call_deferred("_run")

func _fail(message: String) -> void:
	push_error(message)
	GrusBridge.set_sim_speed(1.0)
	get_tree().quit(1)

func _wait_until(condition: Callable, timeout_s: float, message: String) -> bool:
	var frame_budget := int(ceilf(timeout_s * Engine.physics_ticks_per_second))
	# A zero-length derived budget can still pass without waiting when the condition already holds.
	if frame_budget <= 0 and condition.call():
		return true
	for _frame in frame_budget:
		if condition.call():
			return true
		await get_tree().physics_frame
	_fail("%s (waited %.0fs)" % [message, timeout_s])
	return false

## Drain barrier: true once the sim has stepped `ticks` fixed ticks past
## `from_tick`; false when the same frame budget as _wait_until runs out.
## Never fails on its own, so a probe can restore its camera (and speed)
## BEFORE it reports the timeout.
func _wait_sim_ticks(from_tick: int, ticks: int, timeout_s: float) -> bool:
	var frame_budget := int(ceilf(timeout_s * Engine.physics_ticks_per_second))
	for _frame in frame_budget:
		if int(GrusBridge.sim_tick()) >= from_tick + ticks:
			return true
		await get_tree().physics_frame
	return int(GrusBridge.sim_tick()) >= from_tick + ticks

func _find_view(group: String, meta: String, id: int) -> Node3D:
	for node in get_tree().get_nodes_in_group(group):
		if int(node.get_meta(meta, -1)) == id:
			return node as Node3D
	return null

func _building_view(id: int) -> Node3D:
	return _find_view("building_views", "building_id", id)

func _first_kind_view(group: String, meta: String, value: String, box: Dictionary) -> bool:
	for node in get_tree().get_nodes_in_group(group):
		if str(node.get_meta(meta, "")) == value:
			box["view"] = node as Node3D
			return true
	return false

func _guard_views() -> Array[Node3D]:
	var guards: Array[Node3D] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("team_id", -1)) == 1 \
				and str(node.get_meta("unit_kind", "")) == "Guard":
			guards.append(node as Node3D)
	return guards

func _alien_views() -> Array[Node3D]:
	var aliens: Array[Node3D] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("team_id", -1)) == 2 \
				and str(node.get_meta("unit_kind", "")) in ALIEN_KINDS:
			aliens.append(node as Node3D)
	return aliens

func _visible_alien_count() -> int:
	var count := 0
	for alien in _alien_views():
		if alien.is_visible_in_tree():
			count += 1
	return count

func _hidden_alien_count() -> int:
	var count := 0
	for alien in _alien_views():
		if not alien.is_visible_in_tree():
			count += 1
	return count

func _visible_alien(box: Dictionary) -> bool:
	for alien in _alien_views():
		if alien.is_visible_in_tree():
			box["view"] = alien
			return true
	return false

func _mouse_click(position: Vector2, button: int) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = position
	press.pressed = true
	Input.parse_input_event(press)

	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = position
	release.pressed = false
	Input.parse_input_event(release)
	await get_tree().process_frame
	await get_tree().process_frame

func _mouse_drag(start: Vector2, finish: Vector2) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.position = start
	press.pressed = true
	Input.parse_input_event(press)

	var motion := InputEventMouseMotion.new()
	motion.position = finish
	motion.relative = finish - start
	motion.button_mask = MOUSE_BUTTON_MASK_LEFT
	Input.parse_input_event(motion)

	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.position = finish
	release.pressed = false
	Input.parse_input_event(release)
	await get_tree().process_frame
	await get_tree().process_frame

func _key_tap(keycode: int) -> void:
	var press := InputEventKey.new()
	press.keycode = keycode
	press.physical_keycode = keycode
	press.pressed = true
	Input.parse_input_event(press)

	var release := InputEventKey.new()
	release.keycode = keycode
	release.physical_keycode = keycode
	release.pressed = false
	Input.parse_input_event(release)
	await get_tree().process_frame
	await get_tree().process_frame

## Synchronous right-gesture primitives (the main smoke's shape): pushed
## events reach _input immediately, so a probe can read controller state
## between press, travel and release.
func _push_right_press(position: Vector2) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_RIGHT
	press.position = position
	press.pressed = true
	get_tree().root.push_input(press)

func _push_right_motion(from: Vector2, to: Vector2, with_right_mask := true) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = to
	motion.relative = to - from
	if with_right_mask:
		motion.button_mask = MOUSE_BUTTON_MASK_RIGHT
	get_tree().root.push_input(motion)

func _push_right_release(position: Vector2) -> void:
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_RIGHT
	release.position = position
	release.pressed = false
	get_tree().root.push_input(release)

## Holds the given PHYSICAL keys (keycode == physical_keycode == the key) for
## `frames` process frames and reports the camera's (x, z) displacement and
## the summed process delta of exactly those frames. The buffered press
## flushes before the first counted frame; every key is released before the
## helper returns, whatever the caller later asserts.
func _held_pan(keys: Array, frames: int) -> Dictionary:
	var camera: Camera3D = _main.camera
	for keycode in keys:
		var press := InputEventKey.new()
		press.keycode = keycode
		press.physical_keycode = keycode
		press.pressed = true
		Input.parse_input_event(press)
	await get_tree().process_frame # press flushed; this frame pans
	var home := Vector2(camera.position.x, camera.position.z)
	var delta_before := _frame_delta_sum
	for _frame in frames:
		await get_tree().process_frame
	# Counted window closed: read the displacement now, then release.
	var moved := Vector2(camera.position.x, camera.position.z) - home
	var delta := _frame_delta_sum - delta_before
	for keycode in keys:
		var release := InputEventKey.new()
		release.keycode = keycode
		release.physical_keycode = keycode
		release.pressed = false
		Input.parse_input_event(release)
	await get_tree().process_frame
	await get_tree().process_frame
	return {"moved": moved, "delta": delta}

## Restores a panned probe camera and waits one frame so the next probe's
## reads and clicks see the restored view.
func _restore_camera(target: Camera3D, home: Vector3) -> void:
	target.position = home
	target.reset_physics_interpolation()
	await get_tree().process_frame

## A world-origin screen point for the phase-gesture probes: the projection
## of the first live view that lands inside the viewport and outside every
## non-IGNORE HUD rect, so the point follows real entities and is never a
## hard-coded pixel. Vector2.INF when the frame offers none.
func _phase_gesture_point() -> Vector2:
	var hud_rects := SmokeHelpers.hud_rects(_main.get_node("HUD"))
	var viewport := Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE))
	var clear := func(point: Vector2) -> bool:
		return viewport.has_point(point) \
			and not hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(point))
	for group in ["unit_views", "building_views"]:
		for node in get_tree().get_nodes_in_group(group):
			var view := node as Node3D
			if view == null or not view.is_visible_in_tree():
				continue
			var point: Vector2 = _main.camera.unproject_position(view.global_position)
			if clear.call(point):
				return point
	# Fallback for framings where every live view projects under a HUD
	# card or off-screen (the fight-lane camera at Result, with the
	# Research Center view gone): search offsets around the visible
	# views' projections for the nearest open screen point. Still
	# entity-anchored and derived from the live frame, never a pixel
	# constant; Vector2.INF only when no view is on screen at all.
	for group in ["unit_views", "building_views"]:
		for node in get_tree().get_nodes_in_group(group):
			var view := node as Node3D
			if view == null or not view.is_visible_in_tree():
				continue
			var origin: Vector2 = _main.camera.unproject_position(view.global_position)
			for step in range(1, 13):
				var reach := float(step) * 40.0
				for offset in [Vector2(reach, 0.0), Vector2(-reach, 0.0),
						Vector2(0.0, reach), Vector2(0.0, -reach),
						Vector2(reach, reach), Vector2(-reach, reach),
						Vector2(reach, -reach), Vector2(-reach, -reach)]:
					if clear.call(origin + offset):
						return origin + offset
	return Vector2.INF

## HPA-1350 WASD pan regression, Playing. Physical key holds are measured
## against the summed _process delta of exactly the held frames, so the
## speed checks are load-independent: the controller pans
## camera.size * PAN_SPEED * delta per active axis per frame and this script
## sees the same frame deltas. Runs at 1x — at the journey's 20x one frame
## pans ~16 world units and pins the camera against the map clamp before a
## hold is measurable. Every hold releases its keys before returning, and
## the camera is restored after every measurement.
func _wasd_regression_leg() -> bool:
	var camera: Camera3D = _main.camera
	var pan_speed := camera.size * float(_main.get("PAN_SPEED"))
	var tolerance := 0.02 * pan_speed
	var regression_march := Engine.time_scale
	var regression_home: Vector3 = camera.position
	var regression_size: float = camera.size
	# Every verdict in this leg restores the captured entry camera BEFORE
	# reporting. The exit speed is owned by _fail's normalisation (R17) on
	# failure paths; the success path below restores the captured pace.
	var regression_fail := func(message: String) -> void:
		camera.position = regression_home
		camera.size = regression_size
		camera.reset_physics_interpolation()
		_fail(message)
	if not GrusBridge.set_sim_speed(1.0):
		regression_fail.call("failed to slow the sim for the WASD pan regression")
		return false
	var home: Vector3
	var hold: Dictionary
	var moved: Vector2
	var speed: float
	# Directions and arrow equivalence: per-axis sign, a ~zero cross axis and
	# the zoom-relative speed, measured in the same run for both key sets.
	var key_labels := {
		KEY_W: "W", KEY_S: "S", KEY_A: "A", KEY_D: "D",
		KEY_UP: "Up", KEY_DOWN: "Down", KEY_LEFT: "Left", KEY_RIGHT: "Right",
	}
	var axis_signs := {
		KEY_W: -1.0, KEY_S: 1.0, KEY_UP: -1.0, KEY_DOWN: 1.0,
		KEY_A: -1.0, KEY_D: 1.0, KEY_LEFT: -1.0, KEY_RIGHT: 1.0,
	}
	var axis_names := {
		KEY_W: "y", KEY_S: "y", KEY_UP: "y", KEY_DOWN: "y",
		KEY_A: "x", KEY_D: "x", KEY_LEFT: "x", KEY_RIGHT: "x",
	}
	var axis_speeds := {}
	for keycode in [KEY_W, KEY_S, KEY_A, KEY_D, KEY_UP, KEY_DOWN, KEY_LEFT, KEY_RIGHT]:
		home = camera.position
		hold = await _held_pan([keycode], 4)
		moved = hold["moved"]
		speed = moved.length() / float(hold["delta"])
		axis_speeds[keycode] = speed
		var axis_move: float = moved.x if axis_names[keycode] == "x" else moved.y
		var cross_move: float = moved.y if axis_names[keycode] == "x" else moved.x
		if axis_move * float(axis_signs[keycode]) <= 0.0:
			regression_fail.call("holding %s while Playing did not pan the camera in its direction: %s" % [
				key_labels[keycode], moved])
			return false
		if absf(cross_move) > 0.02 * absf(axis_move):
			regression_fail.call("holding %s panned the camera off its axis: %s" % [key_labels[keycode], moved])
			return false
		if absf(speed - pan_speed) > tolerance:
			regression_fail.call("the %s pan speed is not camera.size * PAN_SPEED: %.3f vs %.3f" % [
				key_labels[keycode], speed, pan_speed])
			return false
		await _restore_camera(camera, home)
	for pair in [[KEY_UP, KEY_W], [KEY_DOWN, KEY_S], [KEY_LEFT, KEY_A], [KEY_RIGHT, KEY_D]]:
		if absf(float(axis_speeds[pair[0]]) - float(axis_speeds[pair[1]])) > tolerance:
			regression_fail.call("arrow speed differs from its WASD twin: %.3f vs %.3f" % [
				axis_speeds[pair[0]], axis_speeds[pair[1]]])
			return false
	# Same-axis aliases must not add speed.
	home = camera.position
	hold = await _held_pan([KEY_D, KEY_RIGHT], 4)
	speed = (hold["moved"] as Vector2).length() / float(hold["delta"])
	if absf(speed - float(axis_speeds[KEY_D])) > tolerance:
		regression_fail.call("holding D and Right together changed the pan speed: %.3f vs %.3f" % [
			speed, axis_speeds[KEY_D]])
		return false
	await _restore_camera(camera, home)
	# Opposing keys cancel.
	for pair in [[KEY_A, KEY_D], [KEY_W, KEY_S]]:
		home = camera.position
		hold = await _held_pan(pair, 4)
		moved = hold["moved"]
		if moved.length() > 0.001:
			regression_fail.call("opposing keys did not cancel the pan: %s" % [moved])
			return false
		await _restore_camera(camera, home)
	# Diagonal semantics unchanged: both axes move at the full single-axis
	# speed each, identically for the arrow pair.
	home = camera.position
	hold = await _held_pan([KEY_D, KEY_W], 4)
	moved = hold["moved"]
	var diagonal_x := absf(moved.x) / float(hold["delta"])
	var diagonal_y := absf(moved.y) / float(hold["delta"])
	if moved.x <= 0.0 or moved.y >= 0.0 \
			or absf(diagonal_x - pan_speed) > tolerance \
			or absf(diagonal_y - pan_speed) > tolerance:
		regression_fail.call("the WASD diagonal did not move both axes at the full single-axis speed: %s x-speed=%.3f y-speed=%.3f" % [
			moved, diagonal_x, diagonal_y])
		return false
	await _restore_camera(camera, home)
	home = camera.position
	hold = await _held_pan([KEY_RIGHT, KEY_UP], 4)
	moved = hold["moved"]
	if absf(absf(moved.x) / float(hold["delta"]) - diagonal_x) > tolerance \
			or absf(absf(moved.y) / float(hold["delta"]) - diagonal_y) > tolerance:
		regression_fail.call("the arrow diagonal speed differs from the WASD diagonal: %s" % [moved])
		return false
	await _restore_camera(camera, home)
	# Zoom-relative speed: one real wheel click out must scale the pan speed
	# with the new camera size, and one click back in must restore it.
	var size_before_zoom: float = camera.size
	SmokeHelpers.push_mouse_click(get_tree(), Vector2(TEST_VIEWPORT_SIZE) / 2.0, MOUSE_BUTTON_WHEEL_DOWN)
	await get_tree().process_frame
	var size_zoomed: float = camera.size
	if not is_equal_approx(size_zoomed, size_before_zoom + float(_main.get("ZOOM_STEP"))):
		regression_fail.call("one wheel-out click did not step the camera size by ZOOM_STEP: %.1f -> %.1f" % [
			size_before_zoom, size_zoomed])
		return false
	home = camera.position
	hold = await _held_pan([KEY_D], 4)
	speed = (hold["moved"] as Vector2).length() / float(hold["delta"])
	var zoomed_expected := size_zoomed * float(_main.get("PAN_SPEED"))
	if absf(speed - zoomed_expected) > 0.02 * zoomed_expected \
			or absf(speed - float(axis_speeds[KEY_D]) * size_zoomed / size_before_zoom) > 0.02 * zoomed_expected:
		regression_fail.call("the D pan speed did not follow the zoomed camera size: %.3f vs %.3f" % [
			speed, zoomed_expected])
		return false
	await _restore_camera(camera, home)
	SmokeHelpers.push_mouse_click(get_tree(), Vector2(TEST_VIEWPORT_SIZE) / 2.0, MOUSE_BUTTON_WHEEL_UP)
	await get_tree().process_frame
	if not is_equal_approx(camera.size, size_before_zoom):
		regression_fail.call("the wheel-in click did not restore the camera size: %.1f" % camera.size)
		return false
	# The map clamp is shared with the arrows: holding A pins the camera at
	# the map's west edge, and the arrow twin moves a pinned camera nothing.
	home = camera.position
	var clamp_key := InputEventKey.new()
	clamp_key.keycode = KEY_A
	clamp_key.physical_keycode = KEY_A
	clamp_key.pressed = true
	Input.parse_input_event(clamp_key)
	var pinned_x := INF
	var pinned := false
	var clamp_deadline := Time.get_ticks_msec() + 10000
	while Time.get_ticks_msec() < clamp_deadline:
		await get_tree().process_frame
		var x := camera.position.x
		if is_equal_approx(x, pinned_x):
			pinned = true
			break
		pinned_x = x
	clamp_key.pressed = false
	Input.parse_input_event(clamp_key)
	await get_tree().process_frame
	await get_tree().process_frame
	if not pinned:
		regression_fail.call("holding A never pinned the camera against the map clamp")
		return false
	hold = await _held_pan([KEY_LEFT], 4)
	moved = hold["moved"]
	if moved.length() > 0.001:
		regression_fail.call("Left still panned a camera pinned by the A clamp: %s" % [moved])
		return false
	await _restore_camera(camera, home)
	if not GrusBridge.set_sim_speed(regression_march):
		regression_fail.call("failed to restore the sim speed after the WASD pan regression")
		return false
	return true

## Holds the physical Right arrow for several frames and reports how far the
## main camera drifted, then restores it. The press is buffered, so the key is
## held past a few frames and a few more are awaited after release.
func _pan_drift() -> float:
	var camera: Camera3D = _main.camera
	var home := camera.position
	var key := InputEventKey.new()
	key.keycode = KEY_RIGHT
	key.physical_keycode = KEY_RIGHT
	key.pressed = true
	Input.parse_input_event(key)
	for _frame in 6:
		await get_tree().process_frame
	key.pressed = false
	Input.parse_input_event(key)
	for _frame in 3:
		await get_tree().process_frame
	var drift := camera.position.distance_to(home)
	camera.position = home
	camera.reset_physics_interpolation()
	return drift

## Drains matching Guard→target combat events on every process_frame —
## which fires before the controller's per-frame cosmetics drain inside
## _process — starting before the attack click and running through its
## acceptance wait, so a same-tick kill cannot be consumed unseen. The
## drain is destructive, so every consumed event is forwarded to the
## controller's cosmetics dispatch — the strikes still flash and trace in
## a windowed run exactly as if _refresh_session had read them. Runs on
## a wall-clock deadline rather than a frame budget so slow renderers stay
## bounded at any fps: box["seen"] records the match, box["done"] the exit.
func _observe_guard_strike(guard_ids: PackedInt32Array, target_id: int, box: Dictionary) -> void:
	var deadline := Time.get_ticks_msec() + 15000
	# The first drain still runs before the right-click is dispatched:
	# strikes the earlier attack-move order already queued are forwarded
	# for cosmetics but must not count as this click's verdict.
	var collecting := false
	while Time.get_ticks_msec() < deadline and not bool(box["seen"]):
		for event in GrusBridge.drain_combat_events():
			_main.call("_dispatch_combat_event", event)
			if collecting \
					and int(event.get("attacker", -1)) in guard_ids \
					and str(event.get("target_kind", "")) == "unit" \
					and int(event.get("target_id", -1)) == target_id:
				box["seen"] = true
		collecting = true
		await get_tree().process_frame
	box["done"] = true

func _select_guards(guards: Array[Node3D], guard_ids: PackedInt32Array) -> bool:
	var top_left := Vector2(INF, INF)
	var bottom_right := Vector2(-INF, -INF)
	for guard in guards:
		var screen_position: Vector2 = _main.camera.unproject_position(guard.global_position)
		top_left.x = minf(top_left.x, screen_position.x)
		top_left.y = minf(top_left.y, screen_position.y)
		bottom_right.x = maxf(bottom_right.x, screen_position.x)
		bottom_right.y = maxf(bottom_right.y, screen_position.y)
	await _mouse_drag(top_left - Vector2(4.0, 4.0), bottom_right + Vector2(4.0, 4.0))
	var selected := {}
	for id in _main.selected_ids:
		selected[int(id)] = true
	if selected.size() != guard_ids.size():
		_fail("controller drag selected %d units, expected the three trained Guards: %s" % [selected.size(), _main.selected_ids])
		return false
	for id in guard_ids:
		if not selected.has(int(id)):
			_fail("controller drag omitted trained Guard %d: %s" % [id, _main.selected_ids])
			return false
	return true

## Open ground west of the core for parked builders and rejected-move
## probes: the RC footprint center plus the authored (-34,-4) offset,
## reproducing the original 128x96 cell at any map size.
func _probe_move_goal() -> Vector2:
	return SmokeHelpers.research_center() + Vector2(-34.0, -4.0)

## Recenters through the real minimap jump until `world_point` projects to
## an open clickable point — in front of the camera, inside the viewport
## and clear of every HUD surface — and returns that screen point for the
## caller to dispatch, or Vector2.INF. Up to `recenters` real minimap
## jumps, each required to settle (rendered transform == logical) before
## the next projection is read; an unfinished settle fails the run rather
## than click on a moving camera.
func _recenter_world_clickable(world_point: Vector3, recenters := 2) -> Vector2:
	var camera: Camera3D = _main.camera
	var hud: Node = _main.get_node("HUD")
	for attempt in range(recenters + 1):
		if SmokeHelpers.default_view_clearance(camera, hud, world_point) >= 0.0:
			return camera.unproject_position(world_point)
		if attempt == recenters:
			break
		SmokeHelpers.push_mouse_click(get_tree(),
			_minimap.call("cell_to_global",
				Vector2(world_point.x, world_point.z)),
			MOUSE_BUTTON_LEFT)
		if not await SmokeHelpers.camera_settled(get_tree(), camera):
			_fail("the minimap recenter never settled the camera transform")
			return Vector2.INF
	return Vector2.INF

## HPA-1108 lost-Gate reconcile check: every `lost_gate_cells()` pair has
## exactly one gate_destroyed sprite centred on its cell, with no extras.
func _lost_gate_sprite_error(root: Node3D, cells: PackedInt32Array) -> String:
	if cells.size() % 2 != 0:
		return "lost_gate_cells payload is not flat x/y pairs: %s" % [cells]
	var seen := {}
	for node in root.find_children("*", "Sprite3D", true, false):
		var sprite := node as Sprite3D
		var texture_path := sprite.texture.resource_path if sprite.texture != null else ""
		if not texture_path.ends_with("painted/gate_destroyed.png"):
			return "lost Gate sprite %s carries %s" % [sprite.name, texture_path]
		var holder := sprite.get_parent() as Node3D
		if holder == null:
			return "lost Gate sprite %s has no cell holder" % sprite.name
		var cell := Vector2i(int(roundf(holder.position.x - 0.5)), int(roundf(holder.position.z - 0.5)))
		if holder.position.distance_to(Vector3(cell.x + 0.5, 0.0, cell.y + 0.5)) > 0.001:
			return "lost Gate holder %s is not centred on cell %s: %s" % [
				holder.name, str(cell), holder.position]
		if seen.has(cell):
			return "duplicate lost Gate sprite at %s" % str(cell)
		seen[cell] = true
	if seen.size() != cells.size() / 2:
		return "lost Gate sprites %d != listed cells %d" % [seen.size(), cells.size() / 2]
	for index in range(0, cells.size(), 2):
		var cell := Vector2i(cells[index], cells[index + 1])
		if not seen.has(cell):
			return "lost Gate cell %s has no gate_destroyed sprite" % str(cell)
	return ""

func _cell_state(snap: Dictionary, cell: Vector2i) -> int:
	var width := int(snap.get("width", 0))
	var height := int(snap.get("height", 0))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if width <= 0 or height <= 0 or cell.x < 0 or cell.y < 0 \
			or cell.x >= width or cell.y >= height or states.size() < width * height:
		return -1
	return states[cell.y * width + cell.x]

## HPA-1108 fog/phase presentation contract for LostGates: only a currently
## Visible cell draws (depth-tested normal art during play, the above-units
## overlay in Result); explored-not-visible and unexplored cells are hidden.
## The pure mapping is checked for every fog state x phase on probes first,
## then every live listed cell is matched against the live snapshot and phase.
func _lost_gate_presentation_error(root: Node3D, cells: PackedInt32Array,
		phase: String, snap: Dictionary) -> String:
	var expected_modes := [
		[0, false, LostGatesScript.MODE_HIDDEN],
		[1, false, LostGatesScript.MODE_HIDDEN],
		[2, false, LostGatesScript.MODE_NORMAL],
		[0, true, LostGatesScript.MODE_HIDDEN],
		[1, true, LostGatesScript.MODE_HIDDEN],
		[2, true, LostGatesScript.MODE_OVERLAY],
	]
	for spec in expected_modes:
		var state := int(spec[0])
		var result_phase := bool(spec[1])
		var expected := str(spec[2])
		var actual: String = LostGatesScript.presentation_for(state, result_phase)
		if actual != expected:
			return "lost-Gate fog mapping state=%d result=%s is %s, expected %s" % [
				state, result_phase, actual, expected]
		# Drive the same cell-application seam the live _process uses across
		# every fog/phase transition (unexplored, explored-not-visible,
		# visible; Playing vs Result) on a probe holder.
		var probe_holder := Node3D.new()
		var probe_sprite := Sprite3D.new()
		probe_holder.add_child(probe_sprite)
		LostGatesScript.apply_cell(probe_holder, probe_sprite, state, result_phase)
		var probe_visible := probe_holder.visible
		if probe_visible != (expected != LostGatesScript.MODE_HIDDEN):
			probe_holder.free()
			return "lost-Gate transition state=%d result=%s visibility=%s, expected %s" % [
				state, result_phase, probe_visible, expected]
		if expected == LostGatesScript.MODE_NORMAL \
				and (probe_sprite.no_depth_test or probe_sprite.render_priority != 0 \
					or probe_sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS):
			probe_holder.free()
			return "lost-Gate transition state=%d result=%s lacks normal depth-tested art" % [
				state, result_phase]
		if expected == LostGatesScript.MODE_OVERLAY \
				and (not probe_sprite.no_depth_test or probe_sprite.render_priority <= 0 \
					or probe_sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_DISABLED):
			probe_holder.free()
			return "lost-Gate transition state=%d result=%s lacks the above-units overlay" % [
				state, result_phase]
		if expected == LostGatesScript.MODE_HIDDEN \
				and (probe_sprite.no_depth_test or probe_sprite.render_priority > 0):
			probe_holder.free()
			return "lost-Gate transition state=%d result=%s kept the overlay on a hidden cell" % [
				state, result_phase]
		probe_holder.free()
	var result_phase := phase == "Result"
	for index in range(0, cells.size() - 1, 2):
		var cell := Vector2i(cells[index], cells[index + 1])
		var holder := root.get_node_or_null("LostGate_%d_%d" % [cell.x, cell.y]) as Node3D
		if holder == null:
			return "lost Gate cell %s has no holder" % str(cell)
		var sprite := holder.get_node_or_null("Sprite") as Sprite3D
		if sprite == null:
			return "lost Gate cell %s has no Sprite" % str(cell)
		var state := _cell_state(snap, cell)
		var expected: String = LostGatesScript.presentation_for(state, result_phase)
		var visible := holder.is_visible_in_tree()
		if visible != (expected != LostGatesScript.MODE_HIDDEN):
			return "lost Gate cell %s state=%d phase=%s visibility=%s, expected %s" % [
				str(cell), state, phase, visible, expected]
		if expected == LostGatesScript.MODE_NORMAL:
			if sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS \
					or sprite.no_depth_test or sprite.render_priority != 0 \
					or not sprite.modulate.is_equal_approx(Color.WHITE):
				return "lost Gate cell %s is not depth-tested normal art: alpha_cut=%d no_depth=%s priority=%d modulate=%s" % [
					str(cell), sprite.alpha_cut, sprite.no_depth_test,
					sprite.render_priority, sprite.modulate]
		elif expected == LostGatesScript.MODE_OVERLAY:
			if sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_DISABLED \
					or not sprite.no_depth_test or sprite.render_priority <= 0:
				return "lost Gate cell %s lacks the Result overlay presentation: alpha_cut=%d no_depth=%s priority=%d" % [
					str(cell), sprite.alpha_cut, sprite.no_depth_test, sprite.render_priority]
		elif sprite.no_depth_test or sprite.render_priority > 0:
			return "hidden lost Gate cell %s still carries the above-units overlay" % str(cell)
	return ""

func _synthetic_gate_visibility_snapshot(base_snap: Dictionary, revision: int,
		cell: Vector2i, state: int) -> Dictionary:
	var width := int(base_snap.get("width", 0))
	var height := int(base_snap.get("height", 0))
	var base_states: PackedInt32Array = base_snap.get("states", PackedInt32Array())
	if width <= 0 or height <= 0 or base_states.size() != width * height \
			or cell.x < 0 or cell.y < 0 or cell.x >= width or cell.y >= height:
		return {}
	var states := base_states.duplicate()
	states[cell.y * width + cell.x] = state
	return {"revision": revision, "width": width, "height": height, "states": states}

func _gate_mark_state_error(root: Node3D, cell: Vector2i, expected: String,
		what: String, expected_holder_id := 0) -> String:
	var holder := root.get_node_or_null("LostGate_%d_%d" % [cell.x, cell.y]) as Node3D
	if holder == null:
		return "lost-Gate transition %s: cell %s has no holder" % [what, str(cell)]
	if expected_holder_id != 0 and holder.get_instance_id() != expected_holder_id:
		return "lost-Gate transition %s: cell %s holder was replaced instead of updated in place" % [
			what, str(cell)]
	var sprite := holder.get_node_or_null("Sprite") as Sprite3D
	if sprite == null:
		return "lost-Gate transition %s: cell %s has no Sprite" % [what, str(cell)]
	var visible := holder.is_visible_in_tree()
	if expected == LostGatesScript.MODE_HIDDEN:
		if visible:
			return "lost-Gate transition %s: cell %s should be hidden" % [what, str(cell)]
		if sprite.no_depth_test or sprite.render_priority > 0 \
				or sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS:
			return "lost-Gate transition %s: hidden cell %s kept overlay props" % [what, str(cell)]
	elif expected == LostGatesScript.MODE_NORMAL:
		if not visible:
			return "lost-Gate transition %s: cell %s should be visible depth-tested" % [what, str(cell)]
		if sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS \
				or sprite.no_depth_test or sprite.render_priority != 0 \
				or not sprite.modulate.is_equal_approx(Color.WHITE):
			return "lost-Gate transition %s: cell %s is not normal depth-tested art" % [what, str(cell)]
	elif expected == LostGatesScript.MODE_OVERLAY:
		if not visible:
			return "lost-Gate transition %s: cell %s should show the Result overlay" % [what, str(cell)]
		if sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_DISABLED \
				or not sprite.no_depth_test or sprite.render_priority <= 0:
			return "lost-Gate transition %s: cell %s lacks overlay props" % [what, str(cell)]
	else:
		return "lost-Gate transition %s: unknown expected mode %s" % [what, expected]
	return ""

## HPA-1108 live fog-transition check: drives successive visibility revisions
## through the live LostGates node's shared reconcile/refresh seam on the same
## existing holder/sprite mark, then exercises cache invalidation across an
## empty-list restart whose new match reuses the same visibility revision.
## Restores the live Defeat presentation before returning.
func _lost_gate_transition_error(root: Node3D, cells: PackedInt32Array,
		base_phase: String, base_snap: Dictionary) -> String:
	if cells.size() < 2:
		return "lost-Gate transition needs a live listed cell"
	var cell := Vector2i(cells[0], cells[1])
	var live_holder := root.get_node_or_null("LostGate_%d_%d" % [cell.x, cell.y]) as Node3D
	if live_holder == null or live_holder.get_node_or_null("Sprite") == null:
		return "lost-Gate transition live holder at %s is missing" % str(cell)
	var original_holder_id := live_holder.get_instance_id()
	var result_phase := base_phase == "Result"
	var overlay_or_normal: String = LostGatesScript.MODE_OVERLAY if result_phase \
		else LostGatesScript.MODE_NORMAL
	var steps := [
		["Playing", 2, LostGatesScript.MODE_NORMAL, "play Visible -> normal"],
		["Playing", 1, LostGatesScript.MODE_HIDDEN, "play Visible -> Explored -> hidden"],
		["Playing", 2, LostGatesScript.MODE_NORMAL, "play Explored -> Visible toggles back"],
		["Playing", 0, LostGatesScript.MODE_HIDDEN, "play Visible -> Unexplored -> hidden"],
		["Playing", 2, LostGatesScript.MODE_NORMAL, "play Unexplored -> Visible toggles back"],
		[base_phase, 2, overlay_or_normal, "phase switch at same revision"],
		[base_phase, 1, LostGatesScript.MODE_HIDDEN, "Result Visible -> Explored -> hidden"],
		[base_phase, 2, overlay_or_normal, "Result Explored -> Visible toggles back"],
		[base_phase, 0, LostGatesScript.MODE_HIDDEN, "Result Visible -> Unexplored -> hidden"],
		[base_phase, 2, overlay_or_normal, "Result Unexplored -> Visible toggles back"],
	]
	var revision := maxi(int(base_snap.get("revision", 0)) + 1000, 1_000_000)
	for index in range(steps.size()):
		var step: Array = steps[index]
		if index != 5:
			revision += 1
		var snapshot := _synthetic_gate_visibility_snapshot(
			base_snap, revision, cell, int(step[1]))
		if snapshot.is_empty():
			return "lost-Gate transition could not build snapshot for %s" % str(step[3])
		root.call("apply_visibility_frame", cells, revision, str(step[0]), snapshot)
		var mark_error := _gate_mark_state_error(
			root, cell, str(step[2]), str(step[3]), original_holder_id)
		if not mark_error.is_empty():
			return mark_error
	# Same revision in a new match: match 1 Visible (normal), empty list
	# clears the cache, match 2 reuses the revision number with Explored.
	var restart_revision := revision + 50
	var first_snapshot := _synthetic_gate_visibility_snapshot(base_snap, restart_revision, cell, 2)
	if first_snapshot.is_empty():
		return "lost-Gate transition could not build restart-1 snapshot"
	root.call("apply_visibility_frame", cells, restart_revision, "Playing", first_snapshot)
	var match_one_error := _gate_mark_state_error(root, cell, LostGatesScript.MODE_NORMAL,
		"same-revision match 1 Visible", original_holder_id)
	if not match_one_error.is_empty():
		return match_one_error
	root.call("apply_visibility_frame", PackedInt32Array(), 0, "Playing", {})
	if root.get_node_or_null("LostGate_%d_%d" % [cell.x, cell.y]) != null:
		return "lost-Gate transition restart clear left the old holder in the tree"
	var second_cells := PackedInt32Array([cell.x, cell.y])
	var second_snapshot := _synthetic_gate_visibility_snapshot(base_snap, restart_revision, cell, 1)
	if second_snapshot.is_empty():
		return "lost-Gate transition could not build restart-2 snapshot"
	root.call("apply_visibility_frame", second_cells, restart_revision, "Playing", second_snapshot)
	var match_two_holder := root.get_node_or_null("LostGate_%d_%d" % [cell.x, cell.y]) as Node3D
	if match_two_holder == null or match_two_holder.get_instance_id() == original_holder_id:
		return "lost-Gate transition same-revision restart did not build a new mark"
	var match_two_error := _gate_mark_state_error(root, cell, LostGatesScript.MODE_HIDDEN,
		"same-revision match 2 Explored (stale visibility cache?)")
	if not match_two_error.is_empty():
		return match_two_error
	# Clear again and reuse the SAME revision with Visible: catches a stale
	# hidden cache surviving the empty-list gap too.
	root.call("apply_visibility_frame", PackedInt32Array(), 0, "Playing", {})
	var third_snapshot := _synthetic_gate_visibility_snapshot(base_snap, restart_revision, cell, 2)
	if third_snapshot.is_empty():
		return "lost-Gate transition could not build restart-3 snapshot"
	root.call("apply_visibility_frame", second_cells, restart_revision, "Playing", third_snapshot)
	var match_three_error := _gate_mark_state_error(root, cell, LostGatesScript.MODE_NORMAL,
		"same-revision match 3 Visible (stale hidden cache?)")
	if not match_three_error.is_empty():
		return match_three_error
	root.call("apply_visibility_frame", second_cells, restart_revision, "Result", third_snapshot)
	var match_three_result_error := _gate_mark_state_error(root, cell, LostGatesScript.MODE_OVERLAY,
		"same-revision match 3 Result overlay")
	if not match_three_result_error.is_empty():
		return match_three_result_error
	# Restore the real live Defeat state and re-prove the live presentation.
	root.call("apply_visibility_frame", cells, int(base_snap.get("revision", -1)),
		base_phase, base_snap)
	var restore_error := _lost_gate_presentation_error(root, cells, base_phase, base_snap)
	if not restore_error.is_empty():
		return "lost-Gate transition restore failed: %s" % restore_error
	return ""

## HPA-1108 lost-Gate acceptance capture at the Defeat frame: the destroyed
## completed Gate's broken-gatehouse sprite beside the Result overlay, at the
## authored default zoom and both ticket resolutions. Capture-only: the saved
## camera framing is restored and re-proved before the journey continues.
## Projected screen rect of geometry whose local AABB `get_aabb()` exposes.
func _projected_screen_rect(camera: Camera3D, node: Node3D) -> Rect2:
	var aabb: AABB = node.call("get_aabb")
	if aabb.size == Vector3.ZERO:
		return Rect2()
	var min_point := Vector2(INF, INF)
	var max_point := Vector2(-INF, -INF)
	for index in range(8):
		var corner := aabb.position + Vector3(
			aabb.size.x if (index & 1) != 0 else 0.0,
			aabb.size.y if (index & 2) != 0 else 0.0,
			aabb.size.z if (index & 4) != 0 else 0.0)
		var world := node.global_transform * corner
		if camera.is_position_behind(world):
			return Rect2()
		var screen := camera.unproject_position(world)
		min_point = min_point.min(screen)
		max_point = max_point.max(screen)
	return Rect2(min_point, max_point - min_point)

## Screen rects of every hostile unit sprite currently visible to the player.
func _visible_hostile_sprite_rects(camera: Camera3D) -> Array[Rect2]:
	var rects: Array[Rect2] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		if view == null or int(view.get_meta("team_id", -1)) == 1 \
				or not view.is_visible_in_tree():
			continue
		var sprite := view.call("sprite") as Sprite3D
		if sprite == null or not sprite.is_visible_in_tree():
			continue
		var rect := _projected_screen_rect(camera, sprite)
		if rect.has_area():
			rects.append(rect)
	return rects

## HPA-1108 lost-Gate acceptance capture at the Defeat frame: the destroyed
## completed Gate's broken-gatehouse sprite beside the Result overlay, at the
## authored default zoom and both ticket resolutions. The chosen cell is the
## explored/visible lost Gate with the least screen-rect overlap against every
## visible hostile unit sprite AABB (zero overlap when any cell allows it);
## the LostGates sprite draws above world units so even a crowded cell reads.
## Capture-only: the saved camera framing is restored and re-proved before the
## journey continues.
func _capture_lost_gate_defeat() -> bool:
	var camera: Camera3D = _main.camera
	var saved_position := camera.position
	var saved_size := camera.size
	var saved_transform := camera.global_transform
	var entry_tick := int(GrusBridge.sim_tick())
	var entry_time_scale := Engine.time_scale
	var app := get_node("/root/BevyAppSingleton") as Node
	if app == null or not app.is_physics_processing():
		_fail("lost-Gate capture requires the running fixed driver to freeze")
		return false
	# Stop the fixed driver so capture frames cannot advance the sim; Result
	# is already boxed in, and the sim tick is asserted unchanged below.
	app.set_physics_process(false)
	var lost_cells: PackedInt32Array = GrusBridge.lost_gate_cells()
	if lost_cells.size() < 2:
		_fail("lost-Gate capture needs a lost Gate in lost_gate_cells()")
		return false
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	var width := int(snap.get("width", 0))
	var height := int(snap.get("height", 0))
	if width <= 0 or height <= 0 or states.size() != width * height:
		_fail("lost-Gate capture has no valid visibility snapshot")
		return false
	# Project every candidate at the authored 27 default zoom. Orthographic
	# screen offsets are translation-invariant, so each candidate is scored by
	# shifting its cell rect and the hostile AABBs to the fixed capture target.
	camera.size = INITIAL_CAMERA_SIZE
	camera.reset_physics_interpolation()
	for _frame in 2:
		await get_tree().process_frame
	var hostile_rects := _visible_hostile_sprite_rects(camera)
	var target_screen := Vector2(150.0, 300.0)
	var gate_cell := Vector2i(-1, -1)
	var best_overlap := INF
	var best_state := -1
	var best_nearest := -1.0
	var candidate_count := 0
	for index in range(0, lost_cells.size() - 1, 2):
		var cell := Vector2i(lost_cells[index], lost_cells[index + 1])
		if cell.x < 0 or cell.y < 0 or cell.x >= width or cell.y >= height:
			continue
		var state := states[cell.y * width + cell.x]
		if state != 2:
			continue
		var holder := _main.get_node_or_null(
			"Battlefield/LostGates/LostGate_%d_%d" % [cell.x, cell.y]) as Node3D
		var sprite := holder.get_node_or_null("Sprite") as Sprite3D if holder != null else null
		if sprite == null:
			continue
		candidate_count += 1
		var cell_world := Vector3(float(cell.x) + 0.5, 0.0, float(cell.y) + 0.5)
		var delta := target_screen - camera.unproject_position(cell_world)
		var base_rect := _projected_screen_rect(camera, sprite)
		var shifted_gate := Rect2(base_rect.position + delta, base_rect.size)
		var overlap_area := 0.0
		for hostile_rect in hostile_rects:
			var shifted_hostile := Rect2(hostile_rect.position + delta, hostile_rect.size)
			if shifted_gate.intersects(shifted_hostile):
				var intersection := shifted_gate.intersection(shifted_hostile)
				overlap_area += intersection.size.x * intersection.size.y
		var nearest := 1000000.0
		for node in get_tree().get_nodes_in_group("unit_views"):
			var view := node as Node3D
			if view != null and int(view.get_meta("team_id", -1)) != 1 \
					and view.is_visible_in_tree():
				var position := Vector2(view.global_position.x, view.global_position.z)
				nearest = minf(nearest, position.distance_to(Vector2(cell.x + 0.5, cell.y + 0.5)))
		var better := gate_cell.x < 0 \
			or overlap_area < best_overlap - 0.5 \
			or (absf(overlap_area - best_overlap) <= 0.5 \
				and (state > best_state \
					or (state == best_state and nearest > best_nearest)))
		if better:
			gate_cell = cell
			best_overlap = overlap_area
			best_state = state
			best_nearest = nearest
	if gate_cell.x < 0 or candidate_count == 0:
		_fail("lost-Gate capture found no Visible lost Gate among %s" % [lost_cells])
		return false
	var gate_world := Vector3(float(gate_cell.x) + 0.5, 0.0, float(gate_cell.y) + 0.5)
	# The Result banner owns the center cloth and the bottom bar; the left
	# strip is clear so the broken Gate sprite reads unobstructed.
	var origin := camera.project_ray_origin(target_screen)
	var direction := camera.project_ray_normal(target_screen)
	if absf(direction.y) < 0.0001:
		_fail("lost-Gate capture target ray never reaches the ground")
		return false
	var hit := origin + direction * (-origin.y / direction.y)
	camera.position.x += gate_world.x - hit.x
	camera.position.z += gate_world.z - hit.z
	camera.reset_physics_interpolation()
	if not await SmokeHelpers.camera_settled(get_tree(), camera, 60):
		_fail("lost-Gate capture camera never settled")
		return false
	var landed := camera.unproject_position(gate_world)
	if landed.distance_to(target_screen) > 2.0:
		_fail("lost-Gate capture did not place the lost Gate at %s: %s" % [target_screen, landed])
		return false
	var state_error := func() -> String:
		if str(GrusBridge.session_snapshot().get("phase", "")) != "Result":
			return "lost-Gate capture left the Defeat frame"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
			return "lost-Gate capture left the default zoom: %.1f" % camera.size
		var cells: PackedInt32Array = GrusBridge.lost_gate_cells()
		var listed := false
		for index in range(0, cells.size() - 1, 2):
			if int(cells[index]) == gate_cell.x and int(cells[index + 1]) == gate_cell.y:
				listed = true
				break
		if not listed:
			return "lost-Gate capture lost its listed lost Gate cell %s" % gate_cell
		if _cell_state(GrusBridge.visibility_snapshot(), gate_cell) != 2:
			return "lost-Gate capture cell %s is no longer Visible for the Result overlay" % gate_cell
		var holder := _main.get_node_or_null(
			"Battlefield/LostGates/LostGate_%d_%d" % [gate_cell.x, gate_cell.y]) as Node3D
		if holder == null or not holder.is_visible_in_tree():
			return "lost-Gate capture lost the broken-Gate sprite at %s" % gate_cell
		var sprites := holder.find_children("*", "Sprite3D", true, false)
		var sprite: Sprite3D = null
		if sprites.size() == 1:
			sprite = sprites[0] as Sprite3D
		var texture: Texture2D = sprite.texture if sprite != null else null
		if texture == null or not texture.resource_path.ends_with("painted/gate_destroyed.png"):
			return "lost-Gate capture lost the painted broken-Gate texture"
		if not sprite.no_depth_test or sprite.render_priority <= 0 \
				or sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_DISABLED:
			return "lost-Gate capture sprite is not above world units: no_depth_test=%s priority=%d alpha_cut=%d" % [
				sprite.no_depth_test, sprite.render_priority, sprite.alpha_cut]
		if camera.is_position_behind(holder.global_position) \
				or camera.unproject_position(holder.global_position).distance_to(target_screen) > 2.0:
			return "lost-Gate capture lost the broken Gate in frame"
		# Re-measure the live capture: the chosen cell must be the least
		# overlapped lost Gate, and every hostile sprite that still intersects
		# it must draw below the always-on-top broken-Gate sprite.
		var gate_rect := _projected_screen_rect(camera, sprite)
		if not gate_rect.has_area():
			return "lost-Gate capture has no projected broken-Gate rect"
		var overlap_area := 0.0
		for node in get_tree().get_nodes_in_group("unit_views"):
			var view := node as Node3D
			if view == null or int(view.get_meta("team_id", -1)) == 1 \
					or not view.is_visible_in_tree():
				continue
			var hostile_sprite := view.call("sprite") as Sprite3D
			if hostile_sprite == null or not hostile_sprite.is_visible_in_tree():
				continue
			var hostile_rect := _projected_screen_rect(camera, hostile_sprite)
			if not gate_rect.intersects(hostile_rect):
				continue
			if hostile_sprite.no_depth_test \
					and hostile_sprite.render_priority >= sprite.render_priority:
				return "lost-Gate capture hostile %s draws above the broken Gate" % view.name
			var intersection := gate_rect.intersection(hostile_rect)
			overlap_area += intersection.size.x * intersection.size.y
		if best_overlap <= 0.0 and overlap_area > 0.0:
			return "lost-Gate capture overlaps visible hostile sprite rects by %.1f px" % overlap_area
		if overlap_area > best_overlap + 0.5:
			return "lost-Gate capture chose %.1f px hostile overlap; best lost Gate had %.1f px" % [
				overlap_area, best_overlap]
		return ""
	var capture_error := str(state_error.call())
	if capture_error.is_empty():
		capture_error = await SmokeHelpers.capture_pair(get_tree(),
			"hpa-1108-world-lost-gate", state_error)
	if not capture_error.is_empty():
		_fail(capture_error)
		return false
	camera.size = saved_size
	camera.position = saved_position
	camera.reset_physics_interpolation()
	if not await SmokeHelpers.camera_settled(get_tree(), camera, 60):
		_fail("lost-Gate capture never restored the Result camera framing")
		return false
	if not camera.global_transform.is_equal_approx(saved_transform) \
			or not is_equal_approx(camera.size, saved_size):
		_fail("lost-Gate capture did not restore the saved camera framing: size %.1f vs %.1f" % [
			camera.size, saved_size])
		return false
	if int(GrusBridge.sim_tick()) != entry_tick \
			or not is_equal_approx(Engine.time_scale, entry_time_scale):
		_fail("lost-Gate capture advanced the sim state during the freeze: tick %d -> %d, time scale %f -> %f" % [
			entry_tick, int(GrusBridge.sim_tick()), entry_time_scale, Engine.time_scale])
		return false
	app.set_physics_process(true)
	if not app.is_physics_processing():
		_fail("lost-Gate capture did not resume the fixed driver")
		return false
	print("HPA1108_LOST_GATE cell=%s screen=%s overlap=%.1f captures=1280x720,1920x1080" % [
		gate_cell, landed, best_overlap])
	return true

## The live North Gate view (smallest footprint-anchor y among Gate
## views), or null — derived from the seeded ring views, never a copied
## fixture coordinate.
func _north_gate_view() -> Node3D:
	var gate: Node3D = null
	var gate_anchor := Vector2i(-1, -1)
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) != "Gate":
			continue
		var anchor := SmokeHelpers.footprint_anchor(node as Node3D)
		if gate == null or anchor.y < gate_anchor.y:
			gate = node as Node3D
			gate_anchor = anchor
	return gate

func _building_complete(id: int) -> bool:
	return bool(GrusBridge.building_snapshot(id).get("complete", false))

func _session_panel() -> Panel:
	return _main.get_node("HUD/SessionPanel") as Panel

func _result_bar() -> Panel:
	return _main.get_node_or_null("HUD/ResultBar") as Panel

func _ug_drawer() -> Panel:
	return _main.get_node("HUD/UndergroundPanel") as Panel

func _session_label() -> Label:
	return _main.get_node("HUD/SessionPanel/SessionLabel") as Label

## The compact Pause card must follow the live root viewport, not only the
## viewport it was entered with: centered in the named size, fully on screen,
## and containing a visible, enabled Resume. Returns "" when it holds.
## The viewport the expand stretch aspect produces for a window size: the base
## layout grows along the one axis the window is longer than 16:9 on.
func _stretched_viewport(window_size: Vector2i) -> Vector2i:
	var base := Vector2(TEST_VIEWPORT_SIZE)
	var scale := minf(float(window_size.x) / base.x, float(window_size.y) / base.y)
	return Vector2i((Vector2(window_size) / scale).round())

## The Result bar must stay a bottom bar inside the live viewport with both
## actions usable inside it, clear of the statistics and of each other, and the
## banner must stay centered over it. Returns "" when it holds.
func _result_resize_error(target: Vector2i) -> String:
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Result":
		return "resize probe left Result"
	var view := Rect2(Vector2.ZERO, Vector2(target))
	var bar := (_main.get_node("HUD/ResultBar") as Control).get_global_rect()
	var stats := (_main.get_node("HUD/ResultBar/ResultStats") as Control).get_global_rect()
	var restart_button := _button("HUD/SessionPanel/RestartButton")
	var quit_button := _button("HUD/SessionPanel/QuitButton")
	var restart := restart_button.get_global_rect()
	var quit := quit_button.get_global_rect()
	var banner := (_main.get_node("HUD/SessionBackdrop/ResultBanner") as Control).get_global_rect()
	var title := (_main.get_node("HUD/SessionBackdrop/ResultTitle") as Control).get_global_rect()
	if not view.encloses(bar) or bar.position.y < float(target.y) * 0.75:
		return "Result bar is not a bottom bar in the %s viewport: bar=%s" % [target, bar]
	if not restart_button.is_visible_in_tree() or not quit_button.is_visible_in_tree() \
			or restart_button.disabled or quit_button.disabled:
		return "Result actions are hidden or disabled in the %s viewport" % [target]
	if not bar.encloses(restart) or not bar.encloses(quit) \
			or restart.intersects(quit) \
			or restart.intersects(stats) or quit.intersects(stats):
		return "Result actions left the bar or overlap in the %s viewport: restart=%s quit=%s stats=%s bar=%s" % [
			target, restart, quit, stats, bar]
	# The banner composition shares the bar's horizontal center, with its title
	# still on the banner cloth.
	if absf(banner.get_center().x - bar.get_center().x) > 1.0 \
			or absf(banner.get_center().x - view.get_center().x) > 1.0 \
			or not banner.encloses(title) or not view.encloses(banner):
		return "Result banner is not centered with the bar in the %s viewport: banner=%s title=%s bar=%s" % [
			target, banner, title, bar]
	return ""

func _paused_resize_error(target: Vector2i) -> String:
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Paused":
		return "resize probe left Paused"
	var view := Rect2(Vector2.ZERO, target)
	var card := _session_panel().get_global_rect()
	if not view.encloses(card):
		return "Paused card leaves the %s viewport: card=%s" % [target, card]
	if absf(card.get_center().x - view.get_center().x) > 1.0 \
			or absf(card.get_center().y - view.get_center().y) > 1.0:
		return "Paused card is not centered in the %s viewport: card=%s viewport=%s" % [
			target, card, view]
	var resume := _button("HUD/SessionPanel/ResumeButton") as Button
	if resume == null or not resume.visible or resume.disabled:
		return "Paused Resume is not visible and enabled in the %s viewport" % target
	if not card.encloses(resume.get_global_rect()) \
			or not view.encloses(resume.get_global_rect()):
		return "Paused Resume leaves its card or the %s viewport: resume=%s card=%s" % [
			target, resume.get_global_rect(), card]
	return ""

func _button(path: String) -> Button:
	return _main.get_node(path) as Button

## Prominent primary actions: Paused Resume draws the same bright plate and
## 22 px label as Start/Restart, and the one shared treatment must keep every
## action's ink readable in each interactive state with a spatially distinct
## high-contrast focus ring rather than a recoloured edge. Nodes, wording,
## connections, geometry and Esc paths stay untouched. Called at Paused and
## again at the genuine alien Defeat screen, where Restart is the live action.
func _primary_action_error() -> String:
	var start := _button("HUD/SessionPanel/StartButton")
	var resume := _button("HUD/SessionPanel/ResumeButton")
	var restart := _button("HUD/SessionPanel/RestartButton")
	var primary := start.get_theme_stylebox("normal") as StyleBoxFlat
	var resume_style := resume.get_theme_stylebox("normal") as StyleBoxFlat
	var restart_style := restart.get_theme_stylebox("normal") as StyleBoxFlat
	if primary == null or resume_style == null or restart_style == null:
		return "primary action plate is missing"
	if resume_style.bg_color != primary.bg_color \
			or resume_style.border_color != primary.border_color \
			or restart_style.bg_color != primary.bg_color:
		return "Resume does not share the bright primary plate: resume=%s/%s primary=%s/%s" % [
			resume_style.bg_color, resume_style.border_color,
			primary.bg_color, primary.border_color]
	if resume_style.bg_color.get_luminance() < 0.3:
		return "Resume primary plate is not bright: %s" % resume_style.bg_color
	if resume.get_theme_font_size("font_size") < 22:
		return "Resume label is below the 22 px primary-action floor: %d" % [
			resume.get_theme_font_size("font_size")]
	# Resume is visible only while enabled, so disabled ink is not applicable;
	# every reachable interactive state of all three actions must stay above
	# ordinary-text contrast.
	return SmokeHelpers.primary_ink_focus_error([start, resume, restart], "primary action")

## Test-only focus set-up: the global Tab handler owns focus navigation, so
## these legs focus a primary action directly and then activate it with a real
## key or click. Returns "" only when the viewport focus is actually on it.
func _focus_error(button: Button, what: String) -> String:
	if not button.has_focus() or get_viewport().gui_get_focus_owner() != button:
		return "%s did not receive keyboard focus" % what
	return ""

## Outside Playing neither input handler may reach the bridge: right-click
## is refused, Q arms nothing, and the command feedback revision is stable.
func _assert_input_gated(where: String) -> bool:
	var revision := int(GrusBridge.command_feedback_revision())
	_main.call("_issue_context_command", Vector2(TEST_VIEWPORT_SIZE) / 2.0)
	var key := InputEventKey.new()
	key.keycode = KEY_Q
	key.physical_keycode = KEY_Q
	key.pressed = true
	_main.call("_handle_key", key)
	if _main.command_status.text != "Match is not playing":
		_fail("%s: context command was not refused: %s" % [where, _main.command_status.text])
		return false
	if str(_main._armed_order) != "" \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("%s: an input handler reached the bridge while not Playing" % where)
		return false
	var analyze := _main.get_node("HUD/ResearchPanel/AnalyzeButton") as Button
	if analyze == null or not analyze.disabled:
		_fail("%s: Analyze is not disabled outside Playing" % where)
		return false
	return true

## HPA-188 fresh-match research boundary, exercised in the zero-Crystal
## window right after Start -> Playing and under the smoke's 20x clock.
## Real viewport input selects the live Research Center and presses its
## enabled Analyze button; the only honest verdict is the typed
## InsufficientResources reject (code 8) with the stockpile and banked
## points untouched. The catalogue-bound tower locks, HUD bar and live ETA
## are checked here; the winning 10-Crystal conversion path is a pure-Rust
## contract, and no test-only resource injection exists.
func _research_boundary_leg() -> bool:
	var camera: Camera3D = _main.camera
	var analyze_button := _main.get_node("HUD/ResearchPanel/AnalyzeButton") as Button
	var research_bar := _main.get_node("HUD/ResearchPanel/ResearchBar") as ProgressBar
	var research_label := _main.get_node("HUD/ResearchPanel/ResearchLabel") as Label
	if camera == null or analyze_button == null or research_bar == null or research_label == null:
		_fail("research HUD nodes are missing under HUD/ResearchPanel")
		return false

	# The static catalogue surface drives everything below: the Analyze
	# price/gain and each advanced tower's point threshold come from the
	# Rust catalogue, never a GDScript constant.
	var research_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("research", {})
	var target_points := int(research_catalogue.get("target_points", 0))
	var analyze_price := int(research_catalogue.get("analyze_cost", {}).get("crystals", 0))
	var analyze_gain := float(research_catalogue.get("analyze_gain_points", 0.0))
	if target_points <= 0 or analyze_price <= 0 or analyze_gain <= 0.0:
		_fail("catalogue research block is incomplete: %s" % [research_catalogue])
		return false
	var buildings_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {})
	for tower in ["FlameTower", "CrystalLance"]:
		var entry: Dictionary = buildings_catalogue.get(tower, {})
		var unlock := int(entry.get("unlock_points", -1))
		var tower_button := _button("HUD/CommandPanel/BuildGrid/%sButton" % tower)
		if tower_button == null or unlock <= 0 or unlock >= target_points:
			_fail("%s button/catalogue unlock metadata is malformed: %s" % [tower, entry])
			return false
		# Fresh points sit below every threshold: the button renders locked
		# with its catalogue-derived meta and unlock hint text.
		if not tower_button.disabled \
				or int(tower_button.get_meta("unlock_points", -1)) != unlock \
				or not tower_button.tooltip_text.contains("Unlocks at %d research" % unlock):
			_fail("%s is not presented locked at its catalogue threshold: disabled=%s meta=%s tooltip=%s" % [
				tower, tower_button.disabled, tower_button.get_meta("unlock_points", "?"), tower_button.tooltip_text])
			return false

	# The fixture's own stockpile is exactly zero Crystals — below every
	# catalogue Analyze price — so this leg's press is deterministically
	# unaffordable. No branch on live stockpile is needed or taken.
	if int(GrusBridge.economy_snapshot().get("crystals", -1)) != 0:
		_fail("fresh Playing stockpile is not exactly zero Crystals: %s" % [GrusBridge.economy_snapshot()])
		return false

	# Real selection only: march every live Team-1 unit west of the live
	# Research Center view so no unit can shadow the building pick inside
	# its 20px radius. The destination derives from the live view — never
	# a copied fixture coordinate.
	var research_center := _building_view(1)
	if research_center == null:
		_fail("live Research Center view is missing before the Analyze leg")
		return false
	var clear_ids := PackedInt32Array()
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("team_id", -1)) == 1:
			clear_ids.append(int(node.get_meta("unit_id", -1)))
	if clear_ids.is_empty():
		_fail("no live Team-1 units to clear from the Research Center pick radius")
		return false
	var clear_target := Vector2(
		research_center.global_position.x - 16.0,
		research_center.global_position.z)
	var clear_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(clear_ids, clear_target):
		_fail("worker clear-out move was not queued")
		return false
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > clear_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "worker clear-out move was not accepted by the sim"):
		return false
	var rc_screen: Vector2 = camera.unproject_position(research_center.global_position)
	if not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).has_point(rc_screen):
		_fail("Research Center projects outside the viewport: %s" % rc_screen)
		return false
	if not await _wait_until(func():
			for node in get_tree().get_nodes_in_group("unit_views"):
				var view := node as Node3D
				if view == null or int(view.get_meta("team_id", -1)) != 1:
					continue
				if camera.unproject_position(view.global_position).distance_to(rc_screen) <= 40.0:
					return false
			return true,
			15.0, "workers never cleared the Research Center pick radius"):
		return false

	# Real input selects the actual building view: a left click on its
	# projected position must select building 1 and clear unit selection.
	await _mouse_click(rc_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(_main.selected_building_id) == 1 \
					and _main.selected_ids.is_empty(),
			5.0, "left-click on the live Research Center did not select building 1"):
		return false
	# Enabled follows the session+selection contract — Playing with the
	# owned, completed Research Center selected — never affordability.
	if not await _wait_until(func(): return not analyze_button.disabled,
			5.0, "Analyze stayed disabled with the owned Research Center selected while Playing"):
		return false

	var points_before := float(GrusBridge.research_snapshot().get("points", -1.0))
	var feedback_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), analyze_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	# Dispatch evidence is the sim's own verdict: the pressed button queues
	# the Analyze command, whose reject bumps the shared feedback revision
	# with the typed reason — no Crystal moves and no points bank. The HUD
	# text is part of that condition, not a follow-up read: the reject lands
	# in a godot-bevy fixed tick inside _physics_process, while command_
	# status mirrors it in _process — under fps throttling or loaded frames
	# several physics ticks can elapse before one render pass, so waiting on
	# the revision alone could observe the stale "Analyze queued" transient.
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > feedback_revision \
					and str(_main.command_status.text) == "Can't do that: not enough resources",
			10.0, "the enabled Analyze press produced neither the sim verdict nor its HUD reject text"):
		return false
	if int(GrusBridge.last_reject_code()) != REJECT_INSUFFICIENT_RESOURCES \
			or str(GrusBridge.command_feedback()) != "Can't do that: not enough resources":
		_fail("zero-Crystal Analyze did not surface the typed InsufficientResources reject: code=%d feedback=%s" % [
			int(GrusBridge.last_reject_code()), GrusBridge.command_feedback()])
		return false
	if str(_main.command_status.text) != "Can't do that: not enough resources":
		_fail("HUD did not surface the Analyze reject text: %s" % [_main.command_status.text])
		return false
	if int(GrusBridge.economy_snapshot().get("crystals", -1)) != 0:
		_fail("rejected Analyze changed the zero-Crystal stockpile: %s" % [GrusBridge.economy_snapshot()])
		return false
	var points_after := float(GrusBridge.research_snapshot().get("points", -1.0))
	if points_after - points_before >= analyze_gain:
		_fail("rejected Analyze banked the +%d reward: %f -> %f" % [analyze_gain, points_before, points_after])
		return false

	# The live surface advances under the 20x clock: banked points and the
	# HUD bar rise while the ETA estimate shrinks. The displayed countdown
	# is captured too — a frozen or wrong label could hide behind a healthy
	# bridge value when only a "contains ETA" shape is checked.
	var snapshot_before: Dictionary = GrusBridge.research_snapshot()
	var points_wait := float(snapshot_before.get("points", -1.0))
	var rate_wait := float(snapshot_before.get("rate_per_second", -1.0))
	var eta_wait := float(snapshot_before.get("eta_seconds", -1.0))
	var bar_wait := research_bar.value
	var label_wait := research_label.text
	if points_wait < 0.0 or eta_wait < 0.0 or rate_wait <= 0.0:
		_fail("Playing research surface is not numeric/positive: %s (label=%s)" % [snapshot_before, label_wait])
		return false
	var label_before_error := SmokeHelpers.research_label_snapshot_error(
		label_wait, snapshot_before, "20x research label before sample")
	if not label_before_error.is_empty():
		_fail(label_before_error)
		return false
	var label_eta_wait := SmokeHelpers.research_label_eta_seconds(label_wait)
	for _frame in 40:
		await get_tree().physics_frame
	var snapshot_after: Dictionary = GrusBridge.research_snapshot()
	var eta_after := float(snapshot_after.get("eta_seconds", -1.0))
	if float(snapshot_after.get("points", -1.0)) <= points_wait \
			or eta_after >= eta_wait \
			or research_bar.value <= bar_wait:
		_fail("research surface froze under 20x: %s -> %s (bar %f -> %f)" % [
			snapshot_before, snapshot_after, bar_wait, research_bar.value])
		return false
	# Each rendered line is validated against its own snapshot, so a
	# threshold crossing between samples (rate -> ETA or ETA -> rate) never
	# compares the two parsers' -1 sentinel; ±5 s accepts one display-lag
	# frame around the 5,400 s boundary while still catching a frozen label.
	var label_after := research_label.text
	var label_after_error := SmokeHelpers.research_label_snapshot_error(
		label_after, snapshot_after, "20x research label after sample")
	if not label_after_error.is_empty():
		_fail("%s ('%s' -> '%s', snapshot %.2f -> %.2f)" % [
			label_after_error, label_wait, label_after, eta_wait, eta_after])
		return false
	var label_eta_after := SmokeHelpers.research_label_eta_seconds(label_after)
	var countdown_error := SmokeHelpers.research_countdown_ticked_up_error(
		label_eta_wait, label_eta_after, "20x research label")
	if not countdown_error.is_empty():
		_fail("%s (snapshot %.2f -> %.2f, label '%s' -> '%s')" % [
			countdown_error, eta_wait, eta_after, label_wait, label_after])
		return false
	# Focused threshold-transition probe for the per-sample validator: an
	# adjacent-state line within one display-lag frame passes, while the stale
	# opposite state is rejected.
	if not SmokeHelpers.research_label_snapshot_error(
				"Research 14,000/35,000\n40% · 2.0 points/s",
				{"eta_seconds": 5399.0, "rate_per_second": 2.0},
				"transition-lag rate sample").is_empty() \
			or not SmokeHelpers.research_label_snapshot_error(
				"Research 14,000/35,000\n40% · ETA 90:04",
				{"eta_seconds": 5404.0, "rate_per_second": 2.0},
				"transition-lag ETA sample").is_empty() \
			or SmokeHelpers.research_label_snapshot_error(
				"Research 14,000/35,000\n40% · 2.0 points/s",
				{"eta_seconds": 5300.0, "rate_per_second": 2.0},
				"stale rate sample").is_empty() \
			or SmokeHelpers.research_label_snapshot_error(
				"Research 14,000/35,000\n40% · ETA 90:04",
				{"eta_seconds": 5500.0, "rate_per_second": 2.0},
				"stale ETA sample").is_empty():
		_fail("research label threshold-transition probe did not separate display lag from a stale state")
		return false
	# Focused paired-sample probe: a lagging rate label (parsed -1) followed
	# by a countdown skips the countdown comparison, while two countdown
	# labels still reject a tick up.
	var lagging_rate_eta := SmokeHelpers.research_label_eta_seconds(
		"Research 14,000/35,000\n40% · 2.0 points/s")
	var following_countdown_eta := SmokeHelpers.research_label_eta_seconds(
		"Research 14,000/35,000\n40% · ETA 90:00")
	if lagging_rate_eta != -1 or following_countdown_eta != 5400 \
			or not SmokeHelpers.research_countdown_ticked_up_error(
				lagging_rate_eta, following_countdown_eta,
				"lagging rate -> countdown").is_empty() \
			or SmokeHelpers.research_countdown_ticked_up_error(
				5398, 5399, "ticking countdown").is_empty():
		_fail("research paired-sample countdown probe compared a lagging rate label or missed a tick up")
		return false
	if not is_equal_approx(research_bar.max_value, float(target_points)):
		_fail("research bar max is not the catalogue target: %f vs %d" % [
			research_bar.max_value, target_points])
		return false

	# Leave the building deselected for the production legs: a real click on
	# open ground right of the new bottom selection/command cards clears the
	# pick. Analyze intentionally stays enabled while Playing with a living
	# Research Center, and the same real button click now resolves that live
	# core and queues Analyze without a selected building — the authoritative
	# zero-Crystal reject remains the only honest verdict.
	var open_ground := Vector2(TEST_VIEWPORT_SIZE.x * 0.7, TEST_VIEWPORT_SIZE.y * 0.42)
	await _mouse_click(open_ground, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(_main.selected_building_id) == -1 \
					and _main.selected_ids.is_empty() and not analyze_button.disabled,
			5.0, "open-ground click did not deselect the Research Center while Analyze stayed enabled"):
		return false
	if int(GrusBridge.economy_snapshot().get("crystals", -1)) != 0:
		_fail("selection-free Analyze leg is not the zero-Crystal window: %s" % [GrusBridge.economy_snapshot()])
		return false
	var crystals_before_deselected := int(GrusBridge.economy_snapshot().get("crystals", -1))
	var points_before_deselected := float(GrusBridge.research_snapshot().get("points", -1.0))
	var feedback_before_deselected := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), analyze_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > feedback_before_deselected \
					and str(_main.command_status.text) == "Can't do that: not enough resources",
			10.0, "selection-free Analyze press produced neither the sim verdict nor its reject text"):
		return false
	if int(GrusBridge.last_reject_code()) != REJECT_INSUFFICIENT_RESOURCES \
			or str(GrusBridge.command_feedback()) != "Can't do that: not enough resources":
		_fail("selection-free zero-Crystal Analyze did not surface the typed InsufficientResources reject: code=%d feedback=%s" % [
			int(GrusBridge.last_reject_code()), GrusBridge.command_feedback()])
		return false
	if int(GrusBridge.economy_snapshot().get("crystals", -1)) != crystals_before_deselected:
		_fail("selection-free rejected Analyze changed the zero-Crystal stockpile")
		return false
	if float(GrusBridge.research_snapshot().get("points", -1.0)) - points_before_deselected >= analyze_gain:
		_fail("selection-free rejected Analyze banked the +%d reward" % int(analyze_gain))
		return false
	return true

func _cue_count(cue_id: String) -> int:
	var counts = _fx.get("cue_counts")
	if not counts is Dictionary:
		return -1
	return int((counts as Dictionary).get(cue_id, 0))

func _music_voice(cue_id: String) -> AudioStreamPlayer:
	var players = _fx.get("_players")
	if not players is Dictionary:
		return null
	var voices = (players as Dictionary).get(cue_id)
	if not voices is Array or (voices as Array).is_empty():
		return null
	return (voices as Array)[0] as AudioStreamPlayer

func _table_db(cue_id: String) -> float:
	return float(CombatFxScript.CUES.get(cue_id, {}).get("volume_db", 0.0))

## Route-table exactness shared by the attack and death checks: distinct
## mapped cue ids, every mapped id a live CUES entry with a player, and
## every kind bound to its exact expected cue.
func _cue_routes_exact(routes: Dictionary, expected: Dictionary, players: Dictionary,
		label: String) -> bool:
	var mapped := {}
	for kind in routes:
		var cue_id := str(routes[kind])
		if mapped.has(cue_id):
			_fail("%s routes share cue %s across kinds" % [label, cue_id])
			return false
		mapped[cue_id] = true
		if not CombatFxScript.CUES.has(cue_id) or not players.has(cue_id):
			_fail("%s route %s -> %s names a missing cue" % [label, kind, cue_id])
			return false
		if str(expected.get(str(kind), "")) != cue_id:
			_fail("%s route %s maps to %s, not the spec cue %s" % [
				label, kind, cue_id, expected.get(str(kind), "")])
			return false
	return true

func _cue_counts_empty() -> bool:
	var counts = _fx.get("cue_counts")
	return counts is Dictionary and (counts as Dictionary).is_empty()

## HPA-1354/HPA-1108 inventory and seam leg: exactly the 20 logical cue
## players — 2 single-voice players (randomized combat one-shots) per combat
## cue and 1 for every alert, stinger, loop and music row — attack routes
## covering exactly the catalogue's damage kinds plus the four aliens, death
## routes covering exactly the aliens, the shared combat throttle on a combat
## row, the alert rows' throttle opt-out, and both winner mappings of the
## production result helper (invalid winners silent). Clears telemetry so the
## real journey's cue baselines all start at zero. No private kind-map
## injection.
func _cue_telemetry_leg() -> bool:
	var players = _fx.get("_players")
	if not players is Dictionary or (players as Dictionary).size() != EXPECTED_CUE_STREAMS.size():
		_fail("CombatFx does not expose exactly the 20 cue players: %s" % [players])
		return false
	var seen_paths := {}
	for cue_id in EXPECTED_CUE_STREAMS:
		var expected: Array = EXPECTED_CUE_STREAMS[cue_id]
		var voices = (players as Dictionary).get(cue_id)
		if not voices is Array or (voices as Array).is_empty():
			_fail("cue %s has no CombatFx voices" % cue_id)
			return false
		var voice_array := voices as Array
		if voice_array.size() != int(expected[1]):
			_fail("cue %s has %d voices, expected %d" % [cue_id, voice_array.size(), expected[1]])
			return false
		var combat_row := int(expected[1]) > 1
		for node in voice_array:
			var player := node as AudioStreamPlayer
			if player == null:
				_fail("cue %s voice is not an AudioStreamPlayer: %s" % [cue_id, node])
				return false
			if player.max_polyphony != 1:
				_fail("cue %s voice is not single-voice: max_polyphony=%d" % [cue_id, player.max_polyphony])
				return false
			var ogg: AudioStreamOggVorbis = null
			if combat_row:
				var randomizer := player.stream as AudioStreamRandomizer
				if randomizer == null:
					_fail("combat cue %s voice is not an AudioStreamRandomizer" % cue_id)
					return false
				if randomizer.random_pitch <= 1.0 \
						or not is_equal_approx(randomizer.random_pitch, CombatFxScript.RANDOM_PITCH):
					_fail("combat cue %s random_pitch %s does not match the spec %.2f" % [
						cue_id, randomizer.random_pitch, CombatFxScript.RANDOM_PITCH])
					return false
				if not is_equal_approx(randomizer.random_volume_offset_db,
						CombatFxScript.RANDOM_VOLUME_OFFSET_DB):
					_fail("combat cue %s random_volume_offset_db %s does not match the spec %.1f" % [
						cue_id, randomizer.random_volume_offset_db, CombatFxScript.RANDOM_VOLUME_OFFSET_DB])
					return false
				if randomizer.streams_count != 1:
					_fail("combat cue %s randomizer holds %d streams, expected 1" % [
						cue_id, randomizer.streams_count])
					return false
				ogg = randomizer.get_stream(0) as AudioStreamOggVorbis
			else:
				ogg = player.stream as AudioStreamOggVorbis
			if ogg == null:
				_fail("cue %s does not resolve to a non-null AudioStreamOggVorbis" % cue_id)
				return false
			if ogg.resource_path != str(expected[0]):
				_fail("cue %s holds %s, not the spec stream %s" % [cue_id, ogg.resource_path, expected[0]])
				return false
			if ogg.loop != bool(expected[2]):
				_fail("cue %s loop flag %s does not match the spec %s" % [
					cue_id, ogg.loop, expected[2]])
				return false
		if seen_paths.has(str(expected[0])):
			_fail("cue %s duplicates stream %s" % [cue_id, expected[0]])
			return false
		seen_paths[str(expected[0])] = true
	for cue_id in (players as Dictionary):
		if not EXPECTED_CUE_STREAMS.has(str(cue_id)):
			_fail("CombatFx exposes an unexpected cue player: %s" % cue_id)
			return false
	# Attack coverage derives from the live catalogue: every unit/building
	# row that serializes a damage field is a combatant, and the four alien
	# kinds ride the human-only catalogue's blind spot.
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var expected_attack_kinds := {}
	for section in ["units", "buildings"]:
		var rows: Dictionary = catalogue.get(section, {})
		for kind in rows:
			if (rows[kind] as Dictionary).has("damage"):
				expected_attack_kinds[str(kind)] = true
	for alien in ALIEN_KINDS:
		expected_attack_kinds[str(alien)] = true
	var attack_routes: Dictionary = CombatFxScript.ATTACK_CUES
	var death_routes: Dictionary = CombatFxScript.DEATH_CUES
	for kind in expected_attack_kinds:
		if not attack_routes.has(kind):
			_fail("attack routes omit catalogue combatant %s" % kind)
			return false
	for kind in attack_routes:
		if not expected_attack_kinds.has(str(kind)):
			_fail("attack routes map noncombatant %s" % kind)
			return false
	if not _cue_routes_exact(attack_routes, EXPECTED_ATTACK_ROUTES, players, "attack"):
		return false
	if death_routes.size() != ALIEN_KINDS.size():
		_fail("death routes do not cover exactly the four alien kinds: %s" % [death_routes])
		return false
	for alien in ALIEN_KINDS:
		if not death_routes.has(alien):
			_fail("death routes omit alien %s" % alien)
			return false
	if not _cue_routes_exact(death_routes, EXPECTED_DEATH_ROUTES, players, "death"):
		return false
	if not _cue_counts_empty():
		_fail("cue telemetry did not start empty: %s" % [_fx.get("cue_counts")])
		return false
	# The combat row shares the 150 ms wall-clock throttle; clear_all must
	# forget the old window so a post-clear request counts fresh.
	_fx.call("play_cue", "guard_attack")
	if _cue_count("guard_attack") != 1:
		_fail("accepted guard cue was not counted: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("play_cue", "guard_attack")
	if _cue_count("guard_attack") != 1:
		_fail("immediate repeat inside the 150 ms throttle was counted: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("clear_all")
	if not _cue_counts_empty():
		_fail("clear_all left cue telemetry: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("play_cue", "guard_attack")
	if _cue_count("guard_attack") != 1:
		_fail("post-clear request inside the old throttle window was not counted: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("play_cue", "guard_attack")
	if _cue_count("guard_attack") != 1:
		_fail("post-clear repeat inside the fresh throttle window was counted: %s" % [_fx.get("cue_counts")])
		return false
	OS.delay_msec(200)
	_fx.call("play_cue", "guard_attack")
	if _cue_count("guard_attack") != 2:
		_fail("guard cue did not count again after the 150 ms throttle expired: %s" % [_fx.get("cue_counts")])
		return false
	# Alert rows opt out of the combat throttle: back-to-back alerts both
	# count inside one throttle window.
	_fx.call("play_cue", "freeze_warning")
	_fx.call("play_cue", "freeze_warning")
	if _cue_count("freeze_warning") != 2:
		_fail("the alert cue did not opt out of the combat throttle: %s" % [_fx.get("cue_counts")])
		return false
	# Winner-to-cue mapping through the production result helper; invalid
	# winners stay silent.
	_fx.call("play_result_cue", 1)
	if _cue_count("victory") != 1 or _cue_count("defeat") != 0:
		_fail("winner 1 did not play exactly the victory cue: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("play_result_cue", 2)
	if _cue_count("defeat") != 1 or _cue_count("victory") != 1:
		_fail("winner 2 did not play exactly the defeat cue: %s" % [_fx.get("cue_counts")])
		return false
	_fx.call("play_result_cue", 0)
	_fx.call("play_result_cue", 3)
	if _cue_count("victory") != 1 or _cue_count("defeat") != 1:
		_fail("an invalid winner played a result cue: %s" % [_fx.get("cue_counts")])
		return false
	# The remaining alert/result rows opt out of the throttle per-row:
	# back-to-back plays count for each (single plays above could not catch
	# a row losing its "throttle": false opt-out).
	for cue_id in ["wave_horn", "victory", "defeat"]:
		var before := _cue_count(cue_id)
		_fx.call("play_cue", cue_id)
		_fx.call("play_cue", cue_id)
		if _cue_count(cue_id) != before + 2:
			_fail("the alert/result cue %s did not opt out of the combat throttle: %s" % [cue_id, _fx.get("cue_counts")])
			return false
	_fx.call("clear_all")
	if not _cue_counts_empty():
		_fail("cue telemetry did not clear before the real journey: %s" % [_fx.get("cue_counts")])
		return false
	return true

## HPA-1108 position, per-voice gain, music duck and clear_all restore leg.
func _audio_fx_leg() -> bool:
	await get_tree().process_frame
	var players = _fx.get("_players")
	if not players is Dictionary:
		_fail("CombatFx exposes no player table for the audio position leg")
		return false
	var focus: Vector2 = _fx.get("listener_focus")
	var radius := float(_fx.get("listener_radius"))
	var camera: Camera3D = _main.camera
	var viewport_size := _main.get_viewport().get_visible_rect().size
	var expected_focus: Vector2 = _main.call("_camera_focus")
	var expected_radius := camera.size * (viewport_size.x / maxf(viewport_size.y, 1.0)) * 0.5
	if radius <= 0.0 or not is_equal_approx(radius, expected_radius) \
			or not focus.is_equal_approx(expected_focus):
		_fail("controller listener state is not the camera focus/half visible width: focus=%s/%s radius=%.3f/%.3f" % [
			focus, expected_focus, radius, expected_radius])
		return false
	if float(_fx.call("distance_db", focus)) != 0.0:
		_fail("distance_db at the listener focus is not exactly 0 dB")
		return false
	var gate := _north_gate_view()
	if gate == null:
		_fail("no live North Gate view for the distance_db leg")
		return false
	var gate_anchor := SmokeHelpers.footprint_anchor(gate)
	var far_gate := Vector2(float(gate_anchor.x), float(gate_anchor.y))
	var on_screen := focus + Vector2(radius * 0.5, 0.0)
	var on_screen_px := camera.unproject_position(Vector3(on_screen.x, 0.0, on_screen.y))
	if not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).has_point(on_screen_px):
		_fail("distance_db on-screen probe %s projects outside the viewport: %s" % [on_screen, on_screen_px])
		return false
	var near_db := float(_fx.call("distance_db", on_screen))
	var far_db := float(_fx.call("distance_db", far_gate))
	if near_db != 0.0 or far_db >= near_db:
		_fail("distance_db did not order far gate %.3f below on-screen point %.3f" % [far_db, near_db])
		return false
	var dims: Vector2i = SmokeHelpers.map_dims()
	var corner_db := float(_fx.call("distance_db", Vector2(float(dims.x), float(dims.y))))
	if corner_db < float(CombatFxScript.FAR_DB):
		_fail("distance_db at the map corner %.3f fell below FAR_DB %.3f" % [
			corner_db, CombatFxScript.FAR_DB])
		return false
	# Per-voice gain: the first voice keeps its near volume while the second
	# plays the same cue far away after the 150 ms throttle has expired.
	_fx.call("clear_all")
	var cue_id := "behemoth_death"
	var voices = (players as Dictionary).get(cue_id)
	if not voices is Array or (voices as Array).size() != 2:
		_fail("combat cue %s does not hold two voices: %s" % [cue_id, voices])
		return false
	var first := (voices as Array)[0] as AudioStreamPlayer
	var second := (voices as Array)[1] as AudioStreamPlayer
	var table_db := _table_db(cue_id)
	_fx.call("play_cue", cue_id, focus)
	if not is_equal_approx(first.volume_db, table_db):
		_fail("near combat cue did not play at table volume %.2f: %.2f" % [table_db, first.volume_db])
		return false
	OS.delay_msec(200)
	if not first.playing:
		_fail("behemoth_death ended before the 200 ms per-voice probe")
		return false
	var far_at := focus + Vector2(radius * 4.0, 0.0)
	_fx.call("play_cue", cue_id, far_at)
	if not first.playing or not second.playing:
		_fail("far combat cue did not leave both voices playing: first=%s second=%s" % [
			first.playing, second.playing])
		return false
	if not is_equal_approx(first.volume_db, table_db):
		_fail("far combat cue changed the first voice's near volume: %.2f vs %.2f" % [first.volume_db, table_db])
		return false
	var expected_far_db := table_db + float(CombatFxScript.FAR_DB)
	if not is_equal_approx(second.volume_db, expected_far_db):
		_fail("far combat cue did not set the second voice to table + FAR_DB %.2f: %.2f" % [
			expected_far_db, second.volume_db])
		return false
	# Duck and clear_all: every voice returns to its table volume.
	_fx.call("clear_all")
	_fx.call("set_music", "Playing", 0)
	var prep := _music_voice("prep_theme")
	var prep_table := _table_db("prep_theme")
	if prep == null or not prep.playing or prep.stream_paused \
			or not is_equal_approx(prep.volume_db, prep_table):
		_fail("set_music Playing wave 0 did not start prep_theme at table volume")
		return false
	_fx.call("play_cue", "wave_horn")
	var ducked_db := prep_table - float(CombatFxScript.MUSIC_DUCK_DB)
	if not is_equal_approx(prep.volume_db, ducked_db):
		_fail("wave_horn did not duck prep_theme by 10 dB: %.2f vs %.2f" % [prep.volume_db, ducked_db])
		return false
	_fx.call("clear_all")
	for cue_key in players:
		var expected_db := _table_db(str(cue_key))
		for node in (players as Dictionary)[cue_key]:
			var player := node as AudioStreamPlayer
			if not is_equal_approx(player.volume_db, expected_db):
				_fail("clear_all left cue %s at %.2f dB, expected table %.2f dB" % [
					cue_key, player.volume_db, expected_db])
				return false
			if player.playing:
				_fail("clear_all left cue %s playing" % cue_key)
				return false
	if str(_fx.get("_music_target")) != "":
		_fail("clear_all did not clear the music target: %s" % _fx.get("_music_target"))
		return false
	return true

func _music_failure(message: String) -> bool:
	_main.set_process(true)
	_fail(message)
	return false

## HPA-1108 music interruption contract on the CombatFx state machine: a
## fade starts only on target change, a duck is killed by a fade, Pause
## freezes a fade until Resume, and Result stops both tracks at once without
## letting a pending start fire later.
func _music_interruption_leg() -> bool:
	_main.set_process(false)
	_fx.call("clear_all")
	var prep := _music_voice("prep_theme")
	var wave := _music_voice("wave_theme")
	if prep == null or wave == null:
		return _music_failure("music voices are missing for the interruption leg")
	var prep_table := _table_db("prep_theme")
	var wave_table := _table_db("wave_theme")
	_fx.call("set_music", "Playing", 0)
	if not prep.playing or wave.playing or prep.stream_paused \
			or not is_equal_approx(prep.volume_db, prep_table) \
			or str(_fx.get("_music_target")) != "prep_theme":
		return _music_failure("set_music Playing wave 0 did not start prep_theme at table volume")
	var prep_count := _cue_count("prep_theme")
	_fx.call("set_music", "Playing", 0)
	if _cue_count("prep_theme") != prep_count or not prep.playing:
		return _music_failure("repeated set_music for the active prep target restarted it")
	# Duck, then a new target: starting the fade kills the duck tween.
	_fx.call("play_cue", "wave_horn")
	if not is_equal_approx(prep.volume_db, prep_table - float(CombatFxScript.MUSIC_DUCK_DB)) \
			or _fx.get("_music_duck") == null:
		return _music_failure("wave_horn did not duck the active prep track")
	_fx.call("set_music", "Playing", 1)
	var fade = _fx.get("_music_fade")
	if _fx.get("_music_duck") != null:
		return _music_failure("starting the prep-to-wave fade did not kill the duck tween")
	if wave.playing or fade == null or not (fade as Tween).is_valid():
		return _music_failure("prep-to-wave transition did not start a fade with wave stopped")
	_fx.call("set_music", "Playing", 1)
	if _fx.get("_music_fade") != fade or wave.playing:
		return _music_failure("repeated set_music calls restarted the prep-to-wave fade")
	await get_tree().create_timer(0.3, true, false, true).timeout
	if wave.playing or not prep.playing:
		return _music_failure("wave_theme started before the 1.5 s prep fade finished")
	# Pause halfway: the playing prep track and fade freeze; wave stays
	# stopped until Resume (a stopped player has no stream_paused state).
	_fx.call("set_music", "Paused", 1)
	if not prep.stream_paused or wave.playing:
		return _music_failure("set_music Paused did not pause the live track and keep wave stopped")
	await get_tree().create_timer(1.4, true, false, true).timeout
	if wave.playing or not prep.stream_paused:
		return _music_failure("Paused did not freeze the prep-to-wave fade: wave=%s prep_paused=%s" % [
			wave.playing, prep.stream_paused])
	_fx.call("set_music", "Playing", 1)
	if prep.stream_paused or wave.playing:
		return _music_failure("Resume did not unpause the live track with wave waiting for the fade")
	if not await _wait_until(func(): return wave.playing and not prep.playing, 5.0,
			"Resumed prep-to-wave fade never started the wave theme"):
		_main.set_process(true)
		return false
	if not is_equal_approx(wave.volume_db, wave_table) \
			or not is_equal_approx(prep.volume_db, prep_table) \
			or wave.stream_paused or prep.stream_paused:
		return _music_failure("Resumed fade did not land wave_theme at table volume with prep restored")
	# Target none stops both tracks at once with table volumes restored.
	_fx.call("set_music", "Result", 1)
	if prep.playing or wave.playing or str(_fx.get("_music_target")) != "" \
			or not is_equal_approx(prep.volume_db, prep_table) \
			or not is_equal_approx(wave.volume_db, wave_table):
		return _music_failure("Result target did not stop both tracks at once with table volumes")
	# Result halfway through a fade: both stop at once, wave never starts.
	_fx.call("set_music", "Playing", 0)
	if not prep.playing or wave.playing:
		return _music_failure("prep_theme did not restart after the Result reset")
	_fx.call("set_music", "Playing", 1)
	var result_fade = _fx.get("_music_fade")
	if wave.playing or result_fade == null or not (result_fade as Tween).is_valid():
		return _music_failure("second prep-to-wave fade did not start before the Result probe")
	await get_tree().create_timer(0.3, true, false, true).timeout
	if wave.playing:
		return _music_failure("wave_theme started before the Result interruption")
	_fx.call("set_music", "Result", 1)
	if prep.playing or wave.playing or str(_fx.get("_music_target")) != "" \
			or _fx.get("_music_fade") != null:
		return _music_failure("Result halfway through a fade did not kill it and stop both tracks at once")
	if not is_equal_approx(prep.volume_db, prep_table) \
			or not is_equal_approx(wave.volume_db, wave_table):
		return _music_failure("Result halfway through a fade did not restore table volumes")
	await get_tree().create_timer(1.4, true, false, true).timeout
	if wave.playing or prep.playing:
		return _music_failure("wave_theme started after Result killed its pending fade")
	_fx.call("clear_all")
	_main.set_process(true)
	return true

## HPA-1108: a wave_horn arriving during an active prep-to-wave fade must
## duck the incoming wave track for the horn's length and recover afterward,
## without disturbing the stopped prep voice's restored table gain.
func _music_duck_fade_leg() -> bool:
	_main.set_process(false)
	_fx.call("clear_all")
	var prep := _music_voice("prep_theme")
	var wave := _music_voice("wave_theme")
	if prep == null or wave == null:
		return _music_failure("music voices are missing for the duck-during-fade leg")
	var prep_table := _table_db("prep_theme")
	var wave_table := _table_db("wave_theme")
	_fx.call("set_music", "Playing", 0)
	if not prep.playing or wave.playing or str(_fx.get("_music_target")) != "prep_theme":
		return _music_failure("prep_theme did not start before the duck-during-fade leg")
	_fx.call("set_music", "Playing", 1)
	var fade = _fx.get("_music_fade")
	if fade == null or not (fade as Tween).is_valid() or wave.playing:
		return _music_failure("prep-to-wave fade did not start for the duck-during-fade leg")
	await get_tree().create_timer(0.8, true, false, true).timeout
	if wave.playing or not prep.playing or not (fade as Tween).is_valid():
		return _music_failure("prep-to-wave fade was not active 0.8 s in for the horn probe")
	_fx.call("play_cue", "wave_horn")
	if _fx.get("_music_duck") == null:
		return _music_failure("wave_horn during a fade created no duck tween")
	if not await _wait_until(func(): return wave.playing and not prep.playing, 5.0,
			"horn during fade never completed the prep-to-wave handoff"):
		_main.set_process(true)
		return false
	var ducked_wave_db := wave_table - float(CombatFxScript.MUSIC_DUCK_DB)
	if not is_equal_approx(wave.volume_db, ducked_wave_db):
		return _music_failure("incoming wave_theme did not start ducked during the horn: %.2f vs %.2f" % [
			wave.volume_db, ducked_wave_db])
	if not is_equal_approx(prep.volume_db, prep_table):
		return _music_failure("stopped prep_theme was left at %.2f dB instead of its table %.2f dB" % [
			prep.volume_db, prep_table])
	await get_tree().create_timer(0.4, true, false, true).timeout
	if not is_equal_approx(wave.volume_db, ducked_wave_db) \
			or not is_equal_approx(prep.volume_db, prep_table):
		return _music_failure("horn duck did not hold on wave or disturbed stopped prep: wave=%.2f prep=%.2f" % [
			wave.volume_db, prep.volume_db])
	if not await _wait_until(func():
			return is_equal_approx(wave.volume_db, wave_table) \
				and _fx.get("_music_duck") == null,
			5.0, "horn duck on the incoming wave track never recovered to table volume"):
		_main.set_process(true)
		return false
	await get_tree().create_timer(0.2, true, false, true).timeout
	if not is_equal_approx(prep.volume_db, prep_table):
		return _music_failure("duck recovery disturbed the stopped prep voice: %.2f vs %.2f" % [
			prep.volume_db, prep_table])
	if not wave.playing or not is_equal_approx(wave.volume_db, wave_table):
		return _music_failure("wave_theme did not finish at table volume after the horn recovery")
	_fx.call("clear_all")
	_main.set_process(true)
	return true

## HPA-1208: the intro plays on every new game, so START on the fresh Start
## screen after a Result -> Restart opens it again. A smoke scene bypasses the
## intro by default (the main smoke covers the first START), so this turns the
## handover on, presses START through real input, and checks the intro opens on
## its first panel with the session still in Start and the reseeded first-wave
## countdown untouched, then that SKIP begins the match.
func _assert_start_after_restart_plays_intro() -> bool:
	var intro := _main.get_node("HUD/StoryIntro") as StoryIntro
	var start_button := _button("HUD/SessionPanel/StartButton")
	_main.set("intro_on_start", true)
	var timer_before := float(GrusBridge.wave_snapshot().get("seconds_remaining", -1.0))
	SmokeHelpers.push_mouse_click(get_tree(), start_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not intro.is_visible_in_tree() or intro.panel_index() != 0 \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Start":
		_fail("START after Restart did not open the intro on its first panel with the session in Start")
		return false
	# Real time: the sim runs at 20x here, so a started match would have moved
	# the countdown within this window.
	await get_tree().create_timer(0.4, true, false, true).timeout
	var timer_after := float(GrusBridge.wave_snapshot().get("seconds_remaining", -2.0))
	if not is_equal_approx(timer_after, timer_before) \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Start":
		_fail("the restarted match ran under the intro: wave timer %.2f -> %.2f" % [timer_before, timer_after])
		return false
	var skip := intro.get_node("SkipButton") as Button
	SmokeHelpers.push_mouse_click(get_tree(), skip.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if intro.visible or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("SKIP after the restarted START did not begin the match")
		return false
	_main.set("intro_on_start", false)
	return true

## HPA-1108: a reset and START in the same frame with no controller frame
## between clear combat fx (including _music_target), and the next per-frame
## music reconcile still starts the prep theme.
func _assert_reset_start_plays_prep() -> bool:
	var prep := _music_voice("prep_theme")
	var wave := _music_voice("wave_theme")
	if prep == null or wave == null:
		_fail("music voices are missing before the reset+start edge")
		return false
	if not await _wait_until(func():
			return _cue_count("prep_theme") >= 1 \
				and str(_fx.get("_music_target")) == "prep_theme" \
				and prep.playing,
			5.0, "prep_theme was not live before the hidden reset+start edge"):
		return false
	var feedback_epoch := int(_main.get("_feedback_revision"))
	if not GrusBridge.reset_fixture() or not GrusBridge.start_match():
		_fail("the hidden direct reset+start between music legs was rejected")
		return false
	if not await _wait_until(func():
			return int(_main.get("_feedback_revision")) != feedback_epoch \
				and str(_main.get("_session_phase")) == "Playing" \
				and str(_fx.get("_music_target")) == "prep_theme" \
				and _cue_count("prep_theme") == 1 \
				and prep.playing and not wave.playing,
			5.0, "hidden reset_fixture+start_match in one frame did not start the prep theme"):
		return false
	if not is_equal_approx(prep.volume_db, _table_db("prep_theme")) or prep.stream_paused:
		_fail("prep_theme after hidden reset+start is not at table volume unpaused")
		return false
	return true

func _snapshot_has_safe_surface(snapshot: Dictionary) -> bool:
	if snapshot.size() != 7:
		return false
	for key in ["wave", "next_wave", "seconds_remaining", "elapsed_seconds", "incoming_zones", "live_aliens", "timer_total_seconds"]:
		if not snapshot.has(key):
			return false
	var total: Variant = snapshot.get("timer_total_seconds")
	if typeof(total) != TYPE_FLOAT and typeof(total) != TYPE_INT:
		return false
	if float(total) <= 0.0:
		return false
	var zones: Array = snapshot.get("incoming_zones", [])
	for zone in zones:
		if zone.size() != 3 or not zone.has("name") \
				or not zone.has("anchor_x") or not zone.has("anchor_y"):
			return false
	return true

func _is_same_wave_warning(snapshot: Dictionary, expected_wave: int, expected_zones: Array, expected_anchor: Vector2) -> bool:
	var snapshot_zones: Array = snapshot.get("incoming_zones", [])
	if int(snapshot.get("wave", -1)) != expected_wave \
			or snapshot_zones.is_empty() \
			or snapshot_zones != expected_zones:
		return false
	return Vector2(float(snapshot_zones[0].get("anchor_x", -1.0)), float(snapshot_zones[0].get("anchor_y", -1.0))) == expected_anchor

func _success_marker() -> String:
	return "GRUS_COMBAT_LIFECYCLE_SMOKE_OK stage=restart-fresh fixture=4/%d/%d warning=North live_aliens=true fog=hidden_then_revealed markers=visibility_gated controller_attack_move=accepted controller_visible_alien_right_click=accepted right_click_target=guard_event_readback crystal_reward=1 pause_frozen=true result=alien_defeat result_reject=session_locked restart_wave_reset=true research_boundary=analyze_reject8_zero_crystal research_progress=20x_advancing restart_research=zero cue_inventory=20_routed guard_cue=counted_throttled_cleared horn=first_warning_once defeat_stinger=once music=prep_wave_fade_duck" % [SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count()]

func _run() -> void:
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE
	await get_tree().process_frame
	_main = get_node("Main") as Node3D
	_fx = _main.get_node("CombatFx") as Node3D
	_minimap = _main.get_node("HUD/Minimap") as Control
	_actions_before_journey = UnitView.actions_played
	get_tree().process_frame.connect(_note_attack_pose)

	if not _cue_telemetry_leg():
		return
	# Horn baseline after the telemetry cleanup: the journey's first live
	# warning is the only expected wave_horn source, so every later check
	# reads as exactly one count over this baseline.
	var wave_horn_baseline := _cue_count("wave_horn")
	if wave_horn_baseline != 0:
		_fail("wave_horn did not baseline at zero after the telemetry leg: %s" % [_fx.get("cue_counts")])
		return

	if not GrusBridge.set_sim_speed(20.0):
		_fail("failed to accelerate the sim")
		return
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 20.0):
		_fail("one-base fixture never settled to 4 units / %d buildings / %d resources" % [
			SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count()])
		return
	if not await _audio_fx_leg():
		return
	if not await _music_interruption_leg():
		return
	if not await _music_duck_fade_leg():
		return
	# The fresh fog snapshot's revealed boundary on the future North lane
	# (the live North Gate's column): the pre-scout band the spawn reveal
	# below must escape. Recorded before any staging move leaves the ring.
	var fresh_snap: Dictionary = GrusBridge.visibility_snapshot()
	var fresh_states: PackedInt32Array = fresh_snap.get("states", PackedInt32Array())
	var fresh_width := int(fresh_snap.get("width", 0))
	var fresh_gate_view := _north_gate_view()
	if fresh_gate_view == null or fresh_width <= 0 \
			or fresh_states.size() != fresh_width * int(fresh_snap.get("height", 0)):
		_fail("fresh fog snapshot or live North Gate missing for the reveal boundary")
		return
	var fresh_gate_anchor := SmokeHelpers.footprint_anchor(fresh_gate_view)
	var fresh_lane_x := fresh_gate_anchor.x
	var fresh_boundary_y := -1
	for row in range(int(fresh_snap.get("height", 0))):
		if fresh_states[row * fresh_width + fresh_lane_x] > 0:
			fresh_boundary_y = row
			break
	if fresh_boundary_y < 0:
		_fail("fresh fog never reveals the North lane column %d" % fresh_lane_x)
		return

	var initial_wave: Dictionary = GrusBridge.wave_snapshot()
	if not _snapshot_has_safe_surface(initial_wave) \
			or int(initial_wave.get("wave", -1)) != 0 \
			or int(initial_wave.get("next_wave", -1)) != 1 \
			or not initial_wave.get("incoming_zones", []).is_empty() \
			or int(initial_wave.get("live_aliens", -1)) != 0:
		_fail("fresh Start phase does not expose only the pre-wave snapshot: %s" % [initial_wave])
		return

	var session: Dictionary = GrusBridge.session_snapshot()
	if str(session.get("phase", "")) != "Start":
		_fail("fixture boot session is not Start: %s" % [session])
		return
	var result_bar := _main.get_node_or_null("HUD/ResultBar") as Panel
	if result_bar == null or result_bar.visible:
		_fail("Result bar is missing or visible during the Start phase")
		return
	if not (_session_panel().visible and _button("HUD/SessionPanel/StartButton").visible \
				and not _button("HUD/SessionPanel/QuitButton").visible):
		_fail("Start overlay is not up during the Start phase")
		return
	if not GrusBridge.move_units(PackedInt32Array([1]), _probe_move_goal()):
		_fail("bridge refused to queue the Start-phase probe command")
		return
	if not await _wait_until(
			func(): return int(GrusBridge.last_reject_code()) == REJECT_SESSION_LOCKED,
			5.0, "Start-phase gameplay order was not rejected with SessionLocked"):
		return
	if not _assert_input_gated("Start"):
		return
	var menu_city_button := _button("HUD/CommandPanel/RootRow/CityButton")
	SmokeHelpers.push_mouse_click(get_tree(), menu_city_button.get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	if get_viewport().gui_get_focus_owner() != menu_city_button:
		_fail("Start-phase menu double-click is still swallowed behind the Start overlay")
		return
	menu_city_button.release_focus()
	# The Start card hides the battlefield, so a held pan key must leave the
	# authored opening camera exactly where it was. HPA-1350: the WASD twin is
	# gated the same way, and a right press + 12 px travel neither pans nor
	# dispatches while Start owns the screen.
	var start_drift: float = await _pan_drift()
	if start_drift > 0.001:
		_fail("pan key drifted the opening camera during Start (moved %.3f)" % start_drift)
		return
	var start_home: Vector3 = _main.camera.position
	var start_d: Dictionary = await _held_pan([KEY_D], 4)
	if (start_d["moved"] as Vector2).length() > 0.001:
		_main.camera.position = start_home
		_main.camera.reset_physics_interpolation()
		_fail("holding D drifted the opening camera during Start (moved %.3f)" % [
			(start_d["moved"] as Vector2).length()])
		return
	var start_point := _phase_gesture_point()
	if start_point == Vector2.INF:
		_fail("no clear world point for the Start right-gesture probe")
		return
	_main.command_status.text = "<no command issued>"
	var start_gesture_revision := int(GrusBridge.command_feedback_revision())
	var start_gesture_camera: Vector3 = _main.camera.position
	_push_right_press(start_point)
	_push_right_motion(start_point, start_point + Vector2(12.0, 0.0))
	_push_right_release(start_point + Vector2(12.0, 0.0))
	# A leaked gesture command only reaches the bridge through
	# apply_pending_commands at the start of a fixed step, so the
	# nothing-dispatched verdict must wait for two sim ticks past the LAST
	# injected event; advance_sim bumps SimTick in every phase, Start
	# included.
	var start_gesture_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_ticks(start_gesture_tick0, 2, 10.0):
		_main.camera.position = start_gesture_camera
		_main.camera.reset_physics_interpolation()
		_fail("the Start right-gesture probe's sim never drained past the release (waited 10s)")
		return
	if not _main.camera.position.is_equal_approx(start_gesture_camera) \
				or int(GrusBridge.command_feedback_revision()) != start_gesture_revision \
				or _main.command_status.text != "<no command issued>":
		_main.camera.position = start_gesture_camera
		_main.camera.reset_physics_interpolation()
		_fail("a right gesture during Start panned, dispatched or consumed the sentinel: %s" % [
			_main.command_status.text])
		return
	var start_capture := await SmokeHelpers.capture_frame(get_tree(), "combat-start")
	if not start_capture.is_empty():
		_fail(start_capture)
		return
	# Focused Start evidence uses the same test-side focus convention as the
	# Pause leg: the global Tab handler owns focus navigation, so the frame is
	# set up here and released before the real Start transition.
	var start_control := _button("HUD/SessionPanel/StartButton")
	start_control.grab_focus()
	if not await _wait_until(
			func(): return _focus_error(start_control, "Start").is_empty(), 5.0,
			"Start did not take the test-set keyboard focus"):
		return
	var start_focused_capture := await SmokeHelpers.capture_frame(get_tree(), "start-focused")
	if not start_focused_capture.is_empty():
		_fail(start_focused_capture)
		return
	start_control.release_focus()

	if not GrusBridge.start_match():
		_fail("start_match rejected the Start -> Playing transition")
		return
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("start_match did not reach Playing")
		return
	# HPA-1350: the match opens at camera size 27; this journey's projections
	# were authored at the former 54 default, so wheel out once, through the
	# real wheel path, before the first projected pick.
	if not await SmokeHelpers.wheel_to_camera_size(get_tree(), _main.camera, SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE):
		_fail("the wide framing setup never reached camera size %.0f" % SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE)
		return
	await get_tree().process_frame
	await get_tree().process_frame
	if not await _wait_until(
			func(): return not _session_panel().visible and _button("HUD/PauseButton").visible,
			5.0, "Playing phase did not hide the overlay and show Pause"):
		return
	SmokeHelpers.push_mouse_click(get_tree(), menu_city_button.get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	if str(_main.get("_menu")) != "root" or get_viewport().gui_get_focus_owner() == menu_city_button:
		_fail("Playing menu double-click reached the City tile instead of being swallowed")
		return
	if int((_fx.get("cue_counts") as Dictionary).get("winter_wind", 0)) < 1:
		_fail("Playing did not start the pilot wind cue")
		return
	var prep_player := _music_voice("prep_theme")
	var wave_player := _music_voice("wave_theme")
	if prep_player == null or wave_player == null:
		_fail("music cue voices are missing from CombatFx")
		return
	if str(_fx.get("_music_target")) != "prep_theme" or not prep_player.playing \
			or prep_player.stream_paused or wave_player.playing \
			or not is_equal_approx(prep_player.volume_db, _table_db("prep_theme")):
		_fail("Playing before wave 1 did not start only the prep theme at table volume: target=%s prep=%s wave=%s" % [
			_fx.get("_music_target"), prep_player.playing, wave_player.playing])
		return
	var playing_drift: float = await _pan_drift()
	if playing_drift < 1.0:
		_fail("pan key did not move the camera while Playing (moved %.3f)" % playing_drift)
		return
	if not await _wasd_regression_leg():
		return

	# HPA-188: the fresh match's exact zero-Crystal stockpile makes this the
	# only deterministic InsufficientResources window — the enabled Analyze
	# button, the real Research Center pick and the live research surface
	# are exercised before the first Crystal can be earned.
	if not await _research_boundary_leg():
		return

	# Build and train through the ordinary fixture/production bridge seams,
	# within the 300-second preparation period. The three Guards have enough
	# combined counter damage to kill a Swarmer and prove Crystal credit.
	var research_center := _building_view(1)
	var barracks_anchor := SmokeHelpers.barracks_anchor(research_center)
	if barracks_anchor.x < 0:
		_fail("no valid Barracks anchor in the human Research Center ring")
		return
	var buildings_before_barracks := SmokeHelpers.building_ids(get_tree())
	if not GrusBridge.place_building("Barracks", barracks_anchor.x, barracks_anchor.y):
		_fail("Barracks placement command was rejected")
		return
	var barracks_id := await SmokeHelpers.wait_new_building_id(get_tree(),
		buildings_before_barracks, "Barracks", barracks_anchor, 1200, 20.0)
	if barracks_id < 0:
		_fail("Barracks view never appeared")
		return
	if not await _wait_until(_building_complete.bind(barracks_id), 20.0,
			"Barracks never completed during preparation"):
		return
	# Automatic staffing leaves the Barracks builders on its perimeter, where
	# the Guards' drag rectangle around the new producer would capture them.
	# Park them on open ground first so the drag selects exactly the Guards.
	if not GrusBridge.move_units(PackedInt32Array([1, 2, 3]), _probe_move_goal()):
		_fail("Barracks builders could not be parked clear of the defender drag box")
		return
	for _guard in 3:
		if not GrusBridge.enqueue_unit(barracks_id, "Guard"):
			_fail("Barracks refused a Guard training order")
			return
	if not await _wait_until(func(): return _guard_views().size() == 3, 20.0,
			"three trained Guards never appeared"):
		return
	var guards := _guard_views()
	var guard_ids := PackedInt32Array()
	for guard in guards:
		guard_ids.append(int(guard.get_meta("unit_id", -1)))
	if guard_ids.size() != 3 or int(GrusBridge.economy_snapshot().get("population_used", -1)) != 7:
		_fail("trained defender census is wrong: guards=%d economy=%s" % [guard_ids.size(), GrusBridge.economy_snapshot()])
		return

	# Preparation-phase staging near the live North Gate (the 20x clock is
	# still running): the Worker scout crosses the seeded Gate to an open
	# cell beyond the ring's outer vision band (the fresh snapshot's
	# revealed edge on this lane is fresh_boundary_y; the spawn anchors
	# themselves stay hidden), and the Guards stage inside the ring on
	# the lane so the warning window only spends its 30 seconds on the
	# final moves along the announced lane. Authoritative arrivals are
	# the proof — a blocked or unreachable destination never arrives.
	var staging_gate_anchor := SmokeHelpers.footprint_anchor(_north_gate_view())
	if staging_gate_anchor.x != fresh_lane_x:
		_fail("North Gate moved between the fresh fog read and staging: %s vs lane %d" % [
			staging_gate_anchor, fresh_lane_x])
		return
	var scout_target := Vector2(fresh_lane_x + 0.5, float(staging_gate_anchor.y - 12) + 0.5)
	var scout_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([4]), scout_target):
		_fail("scout move through the North Gate was not queued")
		return
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > scout_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "scout move was not accepted by the simulation"):
		return
	var scout_view := _find_view("unit_views", "unit_id", 4)
	if scout_view == null:
		_fail("the scout Worker view vanished before its Gate crossing")
		return
	if not await _wait_until(
			func(): return is_instance_valid(scout_view) \
					and scout_view.global_position.distance_to(Vector3(scout_target.x, 0.0, scout_target.y)) < 2.0,
			15.0, "scout never crossed the North Gate to its exterior post"):
		return
	var defender_prep := Vector2(fresh_lane_x + 0.5, float(staging_gate_anchor.y + 16) + 0.5)
	if not GrusBridge.move_units(guard_ids, defender_prep):
		_fail("Guard staging move inside the North Gate was not queued")
		return
	if not await _wait_until(func():
			for guard_id in guard_ids:
				var pos: Dictionary = GrusBridge.unit_position_snapshot(int(guard_id))
				if pos.is_empty() \
						or Vector2(float(pos.get("pos_x", 0.0)), float(pos.get("pos_y", 0.0))).distance_to(defender_prep) >= 3.0:
					return false
			return true,
			15.0, "Guards never staged inside the North Gate"):
		return

	# Wait for the real 30-second warning, then use its fixture-authored North
	# anchor to position a scout and the defenders. No entry coordinate is
	# copied into this script and no hidden alien location is read.
	var warning_box := {"snapshot": {}}
	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			if not snapshot.get("incoming_zones", []).is_empty():
				warning_box["snapshot"] = snapshot
				return true
			return false,
			30.0, "first wave warning never appeared"):
		return
	var warning: Dictionary = warning_box["snapshot"]
	if not _snapshot_has_safe_surface(warning) \
			or int(warning.get("wave", -1)) != 0 \
			or int(warning.get("next_wave", -1)) != 1 \
			or float(warning.get("seconds_remaining", 0.0)) > 30.0:
		_fail("first-wave warning metadata is wrong: %s" % [warning])
		return
	var zones: Array = warning.get("incoming_zones", [])
	if zones.size() != 1 or str(zones[0].get("name", "")) != "North":
		_fail("wave 1 warning did not announce the authored North zone: %s" % [zones])
		return
	var anchor := Vector2(float(zones[0].get("anchor_x", -1)), float(zones[0].get("anchor_y", -1)))
	if anchor.x < 0 or anchor.y < 0:
		_fail("North warning omitted its fixture-authored anchor: %s" % [zones[0]])
		return
	if not GrusBridge.set_sim_speed(5.0):
		_fail("failed to set a readable speed for the warning/combat window")
		return
	# HPA-1354 horn lifecycle on the live first warning: the controller's
	# own rising edge fires the horn exactly once, it stays quiet while the
	# warning remains active, and a brief pause/resume through the same
	# bridge seam the stage-5 handshake uses neither replays it nor loses
	# the warning. Frame waits only — nothing here ages the warning past
	# the wave smoke's live ping window, and the sim speed above is the
	# journey's existing switch.
	if not await _wait_until(func(): return _cue_count("wave_horn") == wave_horn_baseline + 1, 5.0,
			"the first warning never fired the wave horn through the controller"):
		return
	await get_tree().process_frame
	await get_tree().process_frame
	if _cue_count("wave_horn") != wave_horn_baseline + 1:
		_fail("the wave horn replayed while the first warning stayed active: %s" % [_fx.get("cue_counts")])
		return
	if not _is_same_wave_warning(GrusBridge.wave_snapshot(), int(warning.get("wave", -1)), zones, anchor):
		_fail("the wave-1 warning changed before the brief horn pause: %s" % [GrusBridge.wave_snapshot()])
		return
	GrusBridge.set_paused(true)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused", 5.0,
			"the brief horn pause never reached Paused"):
		return
	if not await _wait_until(func(): return str(_main.get("_session_phase")) == "Paused", 5.0,
			"the controller never rendered the brief horn pause"):
		return
	if not _is_same_wave_warning(GrusBridge.wave_snapshot(), int(warning.get("wave", -1)), zones, anchor) \
			or _cue_count("wave_horn") != wave_horn_baseline + 1:
		_fail("the Paused window lost the wave-1 warning or moved the horn count: %s" % [_fx.get("cue_counts")])
		return
	GrusBridge.set_paused(false)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing", 5.0,
			"the brief horn pause never resumed to Playing"):
		return
	if not await _wait_until(func(): return str(_main.get("_session_phase")) == "Playing", 5.0,
			"the controller never rendered the horn resume"):
		return
	var horn_resume_wave: Dictionary = GrusBridge.wave_snapshot()
	if not _is_same_wave_warning(horn_resume_wave, int(warning.get("wave", -1)), zones, anchor):
		_fail("the horn resume is not the same pre-launch wave-1 warning: %s" % [horn_resume_wave])
		return
	if _cue_count("wave_horn") != wave_horn_baseline + 1:
		_fail("the wave horn replayed on resume: %s" % [_fx.get("cue_counts")])
		return
	# The announced lane must be the live North Gate's lane: the Gate view
	# derived from the ring and the warning anchor are the same column,
	# and the scout already staged beyond the outer vision band during
	# preparation (above), so the warning window only spends its seconds
	# on the Guards' final moves along this lane.
	if int(anchor.x) != fresh_lane_x:
		_fail("announced North lane %s is not the live North Gate lane %d" % [anchor, fresh_lane_x])
		return
	# Final defender destination: just outside the seeded Gate on the
	# lane — the attack-move march crosses the Gate from the prep staging
	# inside the ring, and the line overlaps the scout's reveal bubble.
	var defender_target := Vector2(anchor.x + 0.5, float(staging_gate_anchor.y - 2) + 0.5)
	if not await _select_guards(guards, guard_ids):
		return
	# The armed attack-move press/release must land on open world: the wave
	# smoke's interleaved warning presentation can keep a HUD card over the
	# staged destination's projection, where a pushed right press is
	# consumed by the GUI before _unhandled_input ever sees it. Recenter
	# through the real minimap path until the destination clears — before
	# the Q arm — and re-verify the projection immediately before the press.
	var defender_world := Vector3(defender_target.x, 0.0, defender_target.y)
	var defender_click := await _recenter_world_clickable(defender_world)
	if defender_click == Vector2.INF:
		_fail("the defender attack-move destination never projected to an open clickable point")
		return
	# Keyboard Attack-move must also leave an active build placement; these are
	# Guards, so the subsequent real right-click is an accepted command and is
	# awaited authoritatively below.
	var bunkhouse_tile := _button("HUD/CommandPanel/BuildGrid/BunkhouseButton")
	# Navigate the real City submenu on the 1x clock so its category click
	# cannot burn the last prep seconds at the combat march speed.
	var menu_march := Engine.time_scale
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to slow the sim for the build-menu navigation")
		return
	var bunkhouse_menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), bunkhouse_tile)
	if not bunkhouse_menu_error.is_empty():
		_fail(bunkhouse_menu_error)
		return
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not GrusBridge.set_sim_speed(menu_march):
		_fail("failed to restore the combat march after the build-menu navigation")
		return
	if str(_main._placement_kind) != "Bunkhouse" or str(_main._armed_order) != "":
		_fail("build tile did not arm placement before the Guard attack-move crossover")
		return
	# HPA-1350 Q/E through the real key route, with the relevant HUD tile
	# focused: Q must cancel the placement, arm attack-move and leave both the
	# City submenu and the GUI focus alone (Q/E are not focus-navigation keys).
	bunkhouse_tile.grab_focus()
	await _key_tap(KEY_Q)
	if str(_main._placement_kind) != "" or str(_main._armed_order) != "attack_move":
		_fail("controller Q-key did not leave placement before arming Guard attack-move")
		return
	if str(_main.get("_menu")) != "city" or not bunkhouse_tile.is_visible_in_tree():
		_fail("Q-key placement cancel closed the City submenu")
		return
	if get_viewport().gui_get_focus_owner() != bunkhouse_tile:
		_fail("Q-key moved GUI focus away from the focused build tile")
		return
	bunkhouse_tile.release_focus()
	# Re-verify the clickable projection on the settled camera right before
	# the armed press: the menu navigation and sim waits since the recenter
	# cannot have moved it, but a covered projection here would dispatch
	# nothing — fail loudly instead of pressing into HUD. The screen point
	# is reprojected from the live world target at press time: `defender_click`
	# was sampled before the menu navigation and sim waits, so a moved
	# camera would leave it stale.
	if SmokeHelpers.default_view_clearance(_main.camera, _main.get_node("HUD"), defender_world) < 0.0:
		_fail("the defender attack-move destination lost its clickable projection before the armed press")
		return
	var defender_screen: Vector2 = _main.camera.unproject_position(defender_world)
	# The armed press must queue nothing: only a drained tick makes that
	# provable, because a queued leak publishes its feedback batch at the
	# start of the next fixed step. The release dispatches the armed
	# attack-move at the press point. The wave smoke's stage-5 probes are
	# serialized into the parent's paused defeat window now, so no
	# concurrent input can swallow the gesture: settle any latched press
	# through the real release path, then the FIRST real press/release
	# must succeed — a retry would let an intermittent dropped player
	# gesture pass.
	if bool(_main.get("_right_pressed")):
		_push_right_release(defender_screen)
		await get_tree().process_frame
	var guard_arm_revision := int(GrusBridge.command_feedback_revision())
	var guard_arm_tick0 := int(GrusBridge.sim_tick())
	_main.command_status.text = "<no command issued>"
	_push_right_press(defender_screen)
	# The press is still held here, so its timeout must release it before
	# reporting (R17: nothing injected stays held past a failure report).
	if not await _wait_sim_ticks(guard_arm_tick0, 2, 10.0):
		_push_right_release(defender_screen)
		_fail("the Guard attack-move press's sim never drained past the press (waited 10s)")
		return
	if str(_main.command_status.text) != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != guard_arm_revision:
		_push_right_release(defender_screen)
		_fail("the armed right press dispatched a command: %s" % _main.command_status.text)
		return
	# The "queued" text is a synchronous transient written inside the input
	# dispatch itself; _process later mirrors the real verdict over it. Read
	# it before any frame await — under fps throttling several physics ticks
	# (and the verdict) can land before the next render pass.
	_push_right_release(defender_screen)
	if str(_main.command_status.text) != "Attack-move queued":
		_fail("controller ground right-click did not queue the announced-entry attack-move: %s" % [_main.command_status.text])
		return
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > guard_arm_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "Guard attack-move was not accepted by the simulation"):
		return
	# Authoritative march evidence: the Guards' sim positions must close on
	# the staged target while the accepted attack-move is live.
	var guard_start_position: Dictionary = GrusBridge.unit_position_snapshot(int(guard_ids[0]))
	if guard_start_position.is_empty():
		_fail("the trained Guard has no authoritative position for the attack-move march check")
		return
	var guard_start := Vector2(
		float(guard_start_position.get("pos_x", 0.0)), float(guard_start_position.get("pos_y", 0.0)))
	if not await _wait_until(func():
			var position: Dictionary = GrusBridge.unit_position_snapshot(int(guard_ids[0]))
			if position.is_empty():
				return false
			var now := Vector2(float(position.get("pos_x", 0.0)), float(position.get("pos_y", 0.0)))
			return now.distance_to(defender_target) < guard_start.distance_to(defender_target) - 1.0,
			15.0, "the accepted Guard attack-move never marched toward the staged target"):
		return
	# E stops the resulting march through the same non-echo key route, again
	# with the relevant HUD tile focused: E must reach the controller and
	# leave the GUI focus alone. The attack-move is re-armed through the real
	# Q tap first so E's disarm is observable, and the short-of-goal proof
	# below measures every Guard against the real staged destination —
	# unit_task_snapshot covers Workers only (a Guard has no WorkerTask), so
	# a Guard's goal cannot be pinned from it. The queued text is then read
	# with no frame await after the release: buffered key events flush at the
	# start of the next iteration, and _key_tap's two render frames let the
	# sim's accepted verdict overwrite the transient through the feedback
	# mirror before the read — push_input dispatches synchronously instead.
	bunkhouse_tile.grab_focus()
	await _key_tap(KEY_Q)
	if str(_main._armed_order) != "attack_move":
		_fail("controller Q-key did not re-arm attack-move before the E stop probe: order=%s" % [
			str(_main._armed_order)])
		return
	var guard_goals := {}
	for guard_id in guard_ids:
		guard_goals[int(guard_id)] = defender_target
	var guard_stop_revision := int(GrusBridge.command_feedback_revision())
	var e_press := InputEventKey.new()
	e_press.keycode = KEY_E
	e_press.physical_keycode = KEY_E
	e_press.pressed = true
	get_tree().root.push_input(e_press)
	var e_release := InputEventKey.new()
	e_release.keycode = KEY_E
	e_release.physical_keycode = KEY_E
	e_release.pressed = false
	get_tree().root.push_input(e_release)
	if str(_main._armed_order) != "" or str(_main.command_status.text) != "Stop command queued":
		_fail("controller E-key did not disarm and stop the Guard march: order=%s status=%s" % [
			str(_main._armed_order), _main.command_status.text])
		return
	if get_viewport().gui_get_focus_owner() != bunkhouse_tile:
		_fail("E-key moved GUI focus away from the focused build tile")
		return
	bunkhouse_tile.release_focus()
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > guard_stop_revision \
						and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "Guard stop was not accepted by the simulation"):
		return
	# Settled is not stopped, and neither is a rendered view: the Guards'
	# authoritative sim positions must stay fixed across two sim ticks, and
	# each Guard must still sit more than a world unit short of the staged
	# attack-move destination, so "stopped" cannot be confused with
	# "arrived". A missing position sample fails the probe; it never
	# defaults to the origin.
	var stopped_positions := {}
	for guard_id in guard_ids:
		var stop_position: Dictionary = GrusBridge.unit_position_snapshot(int(guard_id))
		if stop_position.is_empty():
			_fail("the pre-stop Guard position sample is empty: guard=%d" % int(guard_id))
			return
		stopped_positions[int(guard_id)] = Vector2(
			float(stop_position.get("pos_x", 0.0)), float(stop_position.get("pos_y", 0.0)))
	var stop_fix_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_until(func(): return int(GrusBridge.sim_tick()) >= stop_fix_tick0 + 2, 10.0,
			"the Guard stop probe's sim never drained past the accepted stop"):
		return
	for guard_id in guard_ids:
		var fix_position: Dictionary = GrusBridge.unit_position_snapshot(int(guard_id))
		if fix_position.is_empty():
			_fail("the post-stop Guard position sample is empty: guard=%d" % int(guard_id))
			return
		var fix_pos := Vector2(
			float(fix_position.get("pos_x", 0.0)), float(fix_position.get("pos_y", 0.0)))
		if fix_pos != (stopped_positions[int(guard_id)] as Vector2):
			_fail("a Guard's authoritative position kept changing after the E stop: guard=%d" % int(guard_id))
			return
		if fix_pos.distance_to(guard_goals[int(guard_id)]) <= 1.0:
			_fail("the stopped Guard reached its attack-move goal — E interrupted no live march: guard=%d" % int(guard_id))
			return
	# Echo guard: one real E press settles exactly one feedback batch, and
	# echo repeats must dispatch nothing — the drain barrier separates press
	# and echoes, so a leaked echo Stop could not hide inside one published
	# batch (four Stops in one batch would publish once). Every injected key
	# is released before any verdict is reported: collect the drain
	# outcomes, release, settle, only then assert.
	var echo_revision := int(GrusBridge.command_feedback_revision())
	var echo_tick0 := int(GrusBridge.sim_tick())
	var echo_press := InputEventKey.new()
	echo_press.keycode = KEY_E
	echo_press.physical_keycode = KEY_E
	echo_press.pressed = true
	get_tree().root.push_input(echo_press)
	var echo_press_drained := false
	var echo_press_deadline := Time.get_ticks_msec() + 10000
	while Time.get_ticks_msec() < echo_press_deadline:
		if int(GrusBridge.sim_tick()) >= echo_tick0 + 2:
			echo_press_drained = true
			break
		await get_tree().physics_frame
	var echo_press_revision := int(GrusBridge.command_feedback_revision())
	for _echo in 3:
		var echo_event := InputEventKey.new()
		echo_event.keycode = KEY_E
		echo_event.physical_keycode = KEY_E
		echo_event.pressed = true
		echo_event.echo = true
		get_tree().root.push_input(echo_event)
	var echo_tick1 := int(GrusBridge.sim_tick())
	var echo_echoes_drained := false
	var echo_echoes_deadline := Time.get_ticks_msec() + 10000
	while Time.get_ticks_msec() < echo_echoes_deadline:
		if int(GrusBridge.sim_tick()) >= echo_tick1 + 2:
			echo_echoes_drained = true
			break
		await get_tree().physics_frame
	var echo_release := InputEventKey.new()
	echo_release.keycode = KEY_E
	echo_release.physical_keycode = KEY_E
	echo_release.pressed = false
	get_tree().root.push_input(echo_release)
	await get_tree().process_frame
	await get_tree().process_frame
	if not echo_press_drained:
		_fail("the E echo probe's sim never drained past the press")
		return
	if echo_press_revision != echo_revision + 1:
		_fail("the E echo probe's press did not settle exactly one feedback batch: %d -> %d" % [
			echo_revision, echo_press_revision])
		return
	if not echo_echoes_drained:
		_fail("the E echo probe's sim never drained past the echo presses")
		return
	if int(GrusBridge.command_feedback_revision()) != echo_revision + 1:
		_fail("echo E events dispatched extra Stops: %d -> %d" % [
			echo_revision + 1, int(GrusBridge.command_feedback_revision())])
		return

	# The Q/E probes left the Guards stopped short inside the ring:
	# reissue the march through the ordinary attack-move command and
	# verify authoritative progress toward the Gate destination before
	# the direct attack below.
	var reissue_start: Dictionary = GrusBridge.unit_position_snapshot(int(guard_ids[0]))
	if reissue_start.is_empty():
		_fail("no authoritative Guard position before the march reissue")
		return
	var reissue_from := Vector2(
		float(reissue_start.get("pos_x", 0.0)), float(reissue_start.get("pos_y", 0.0)))
	var reissue_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.attack_move_units(guard_ids, defender_target):
		_fail("bridge rejected the Guard march reissue")
		return
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > reissue_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "Guard march reissue was not accepted by the simulation"):
		return
	if not await _wait_until(func():
			var position: Dictionary = GrusBridge.unit_position_snapshot(int(guard_ids[0]))
			if position.is_empty():
				return false
			var now := Vector2(float(position.get("pos_x", 0.0)), float(position.get("pos_y", 0.0)))
			return now.distance_to(defender_target) < reissue_from.distance_to(defender_target) - 1.0,
			15.0, "the reissued Guard march never progressed toward the Gate destination"):
		return

	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			return int(snapshot.get("wave", 0)) >= 1 and int(snapshot.get("live_aliens", 0)) >= 10,
			45.0, "first wave did not launch ten live aliens"):
		return
	# HPA-1108: wave 1 switches the music target to the wave theme. Hold the
	# sim slow (the census below needs it anyway) while the real-time 1.5 s
	# fade runs; Pause halfway through it and require the wave track to stay
	# stopped until Resume.
	if not GrusBridge.set_sim_speed(0.25):
		_fail("failed to slow the sim for the wave 1 music fade")
		return
	if not await _wait_until(func(): return str(_fx.get("_music_target")) == "wave_theme", 5.0,
			"wave 1 did not switch the music target to wave_theme"):
		return
	var fade = _fx.get("_music_fade")
	if wave_player.playing or not prep_player.playing or prep_player.stream_paused \
			or fade == null or not (fade as Tween).is_valid():
		_fail("wave 1 did not start the prep-to-wave fade with the wave track stopped: target=%s wave=%s prep=%s" % [
			_fx.get("_music_target"), wave_player.playing, prep_player.playing])
		return
	_fx.call("set_music", "Playing", 1)
	_fx.call("set_music", "Playing", 1)
	if _fx.get("_music_fade") != fade:
		_fail("repeated set_music calls during the prep-to-wave fade restarted it")
		return
	if not GrusBridge.set_paused(true):
		_fail("bridge rejected pausing halfway through the prep-to-wave fade")
		return
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused" \
				and str(_main.get("_session_phase")) == "Paused",
			5.0, "pausing halfway through the prep-to-wave fade never reached Paused"):
		return
	if wave_player.playing or not prep_player.stream_paused:
		_fail("Paused did not pause the prep-to-wave fade and prep track: wave=%s prep_paused=%s" % [
			wave_player.playing, prep_player.stream_paused])
		return
	await get_tree().create_timer(1.6, true, false, true).timeout
	if wave_player.playing or not prep_player.stream_paused:
		_fail("wave theme started or prep unpaused while Paused mid-fade")
		return
	if not GrusBridge.set_paused(false):
		_fail("bridge rejected resuming after the mid-fade pause")
		return
	if not await _wait_until(func(): return wave_player.playing and not prep_player.playing, 5.0,
			"Resume mid-fade never completed the prep-to-wave fade"):
		return
	if not is_equal_approx(wave_player.volume_db, _table_db("wave_theme")) \
			or not is_equal_approx(prep_player.volume_db, _table_db("prep_theme")) \
			or prep_player.stream_paused or wave_player.stream_paused:
		_fail("wave theme did not start at table volume unpaused after Resume: wave_db=%.2f prep_db=%.2f" % [
			wave_player.volume_db, prep_player.volume_db])
		return
	# The spawn-visibility sample below must land while the entrants still sit
	# in their fogged spawn cells. Two pacing facts stack against that at the
	# windowed renderer's ~4.5 FPS: the metadata-stamp pass that first makes
	# alien views countable can lag the spawn by ~2 wall-s, and at 5x (or even
	# 1x) the swarm uses that window to march several cells toward the scout.
	# The scout therefore waits on its prep-stage post beyond the ring's
	# outer vision band on the North lane — close enough that its bubble
	# overlaps the Guard line at the Gate, far enough that the spawn slots
	# stay hidden — and 0.25x (the smoke_test gate-corridor precedent for
	# render-paced sampling) pins the remaining drift under ~2 cells. The
	# hidden-aliens census below is the guard that the spawn-slot band
	# still sits outside its vision. The 5x combat march resumes right
	# after the check.
	GrusBridge.set_sim_speed(0.25)
	if not await _wait_until(func(): return _alien_views().size() >= 10, 5.0,
			"live wave aliens never reached the Godot view tree"):
		return
	# The allied scout should not reveal every entrant: live alien views remain
	# in the scene tree under fog while only current-vision aliens become
	# minimap markers.
	if _hidden_alien_count() == 0:
		_fail("wave spawn exposed every live alien despite fog of war")
		return
	GrusBridge.set_sim_speed(5.0)
	await get_tree().process_frame
	if int(_minimap.enemy_marker_count) != _visible_alien_count():
		_fail("minimap alien markers are not gated by the same live visibility: markers=%d visible=%d" % [int(_minimap.enemy_marker_count), _visible_alien_count()])
		return
	var visible_before := _visible_alien_count()
	if not await _wait_until(func(): return _visible_alien_count() > visible_before, 10.0,
			"the scout never revealed an approaching live alien"):
		return
	await get_tree().process_frame
	if int(_minimap.enemy_marker_count) != _visible_alien_count():
		_fail("minimap marker count did not track the revealed live alien set")
		return
	# The reveal must be the scout's, not the ring's and not another
	# vision source's: some visible alien now sits in a cell the fresh
	# Start snapshot left Unexplored (north of the recorded band boundary
	# on this lane), beyond every Guard's vision radius (10 cells, the
	# catalogue-wide bubble), AND within the living scout's own vision
	# radius of the alien's authoritative position. All three distances
	# read authoritative sim positions (unit_position_snapshot), never
	# interpolated views. Poll briefly at march speed — the entrants
	# cross that band in about a wall-second at 5x. Budget that poll in
	# physics frames, not render frames, so a fast headless host still
	# spans the march instead of sampling one moment.
	if not await _wait_until(func():
			var scout_snap: Dictionary = GrusBridge.unit_position_snapshot(4)
			if not scout_snap.has("pos_x") or not scout_snap.has("pos_y"):
				return false
			var scout_cell := Vector2i(
				floori(float(scout_snap.get("pos_x", 0.0))),
				floori(float(scout_snap.get("pos_y", 0.0))))
			var guard_cells: Array[Vector2i] = []
			for guard_id in guard_ids:
				var guard_snap: Dictionary = GrusBridge.unit_position_snapshot(int(guard_id))
				if guard_snap.has("pos_x") and guard_snap.has("pos_y"):
					guard_cells.append(Vector2i(
						floori(float(guard_snap.get("pos_x", 0.0))),
						floori(float(guard_snap.get("pos_y", 0.0)))))
			for alien in _alien_views():
				if not alien.is_visible_in_tree():
					continue
				var alien_snap: Dictionary = GrusBridge.unit_position_snapshot(int(alien.get_meta("unit_id", -1)))
				if not alien_snap.has("pos_x") or not alien_snap.has("pos_y"):
					continue
				var cell := Vector2i(
					floori(float(alien_snap.get("pos_x", 0.0))),
					floori(float(alien_snap.get("pos_y", 0.0))))
				if cell.x < 0 or cell.y < 0 or cell.x >= fresh_width \
						or cell.y * fresh_width + cell.x >= fresh_states.size() \
						or fresh_states[cell.y * fresh_width + cell.x] != 0 \
						or cell.y >= fresh_boundary_y:
					continue
				if Vector2(cell).distance_to(Vector2(scout_cell)) > 10.0:
					continue
				var nearest_guard := INF
				for guard_cell in guard_cells:
					nearest_guard = minf(nearest_guard, Vector2(cell).distance_to(Vector2(guard_cell)))
				if nearest_guard > 10.0:
					return true
			return false,
			1.0, "no alien was newly revealed outside the fresh ring band and beyond Guard vision by the scout"):
		return
	# Settled quiet snapshot after the launch: the warning zones cleared,
	# the controller re-armed its latch within a processed frame, and the
	# horn stayed at its single first-warning count.
	if not await _wait_until(func():
			return (GrusBridge.wave_snapshot().get("incoming_zones", []) as Array).is_empty(),
			5.0, "wave 1 never cleared its warning zones after launch"):
		return
	await get_tree().process_frame
	if bool(_main.get("_was_warning")):
		_fail("the controller kept its warning latch after wave 1 cleared")
		return
	if _cue_count("wave_horn") != wave_horn_baseline + 1:
		_fail("the quiet post-launch snapshot replayed the wave horn: %s" % [_fx.get("cue_counts")])
		return

	# An ordinary direct-attack command lets the trained defender kill an
	# actual Swarmer; its real catalogue reward must reach the shared stockpile.
	# Pick the revealed alien nearest the defender line: first-in-group
	# order is arbitrary and can name a scout-bubble straggler the guards
	# cannot reach before the strike deadline, while the nearest revealed
	# alien is the one the attack-move fight is already on. The pick and
	# the click run at 1x — at 5x an advancing alien outruns the projected
	# point between unproject and the pushed click, so the order can land
	# on a different alien and never strike the picked id.
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to slow the sim for the alien pick/click window")
		return
	var target_box := {"view": null}
	var nearest_d := INF
	for alien in _alien_views():
		if not alien.is_visible_in_tree():
			continue
		var d := alien.global_position.distance_to(
			Vector3(defender_target.x, 0.0, defender_target.y))
		if d < nearest_d:
			nearest_d = d
			target_box["view"] = alien
	if target_box["view"] == null:
		_fail("no visible live alien target after the scout reveal")
		return
	var target: Node3D = target_box["view"]
	var attack_camera: Camera3D = _main.camera
	var attack_hud: Node = _main.get_node("HUD")
	# The attack click must land on open world: a behind-camera, off-screen
	# or HUD-covered projection is just as unclickable as the approved
	# layout's research card over the northern approach — the same three
	# cases default_view_clearance reports. Any of them sends the real
	# minimap jump — its click snaps the camera — then the projection is
	# re-verified before the right-click: at most two recenters, every
	# settle required to finish, and a freed or fog-hidden target re-picked,
	# so an unfixable framing or dead target fails loudly instead of
	# clicking through HUD or reading a freed node.
	var target_screen := Vector2.ZERO
	var click_ready := false
	for _recenter in range(3):
		if not is_instance_valid(target) or not target.is_visible_in_tree():
			# The recentering waits are enough for the defense to kill the
			# scouted alien — its view frees with the sim entity — and fog
			# can hide a survivor the scout's vision no longer covers while
			# its view stays valid. Re-pick the revealed target with a
			# bounded retry rather than read a freed node or click ground
			# the fog-gated pick path can never resolve.
			for _pick in range(6):
				await get_tree().process_frame
				if _visible_alien(target_box):
					target = target_box["view"]
					break
		if is_instance_valid(target) and target.is_visible_in_tree() \
				and SmokeHelpers.default_view_clearance(attack_camera, attack_hud,
						target.global_position) >= 0.0:
			target_screen = attack_camera.unproject_position(target.global_position)
			click_ready = true
			break
		if _recenter == 2 or not is_instance_valid(target) \
				or not target.is_visible_in_tree():
			break
		SmokeHelpers.push_mouse_click(get_tree(),
			_minimap.call("cell_to_global",
				Vector2(target.global_position.x, target.global_position.z)),
			MOUSE_BUTTON_LEFT)
		if not await SmokeHelpers.camera_settled(get_tree(), attack_camera):
			_fail("the alien recenter's camera never settled")
			return
	if not click_ready or not is_instance_valid(target):
		_fail("the revealed alien never projected to an open clickable point")
		return
	var target_id := int(target.get_meta("unit_id", -1))
	var crystals_before := int(GrusBridge.economy_snapshot().get("crystals", -1))
	var attack_revision := int(GrusBridge.command_feedback_revision())
	# Target-identity read-back (HPA-697 fix round 2): the accepted
	# right-click must strike the picked alien — a combat event must name one
	# selected Guard as attacker and the winning view's real unit id as a
	# "unit" target, proving the dispatched command's actual kind and id.
	# The observer starts BEFORE the click: if all three Guards strike in
	# the tick that accepts the attack (3 × 15 damage exceeds the Swarmer's
	# 40 health), those events would otherwise sit in the shared queue while
	# the acceptance wait still polls, and the controller's per-frame
	# cosmetics drain would consume them before this observer ever ran.
	var strike := {"seen": false, "done": false}
	_observe_guard_strike(guard_ids, target_id, strike)
	# Same synchronous-transient read as the attack-move announcement above:
	# the verdict mirror in _process may legitimately replace it before any
	# awaited frame completes under throttled fps.
	SmokeHelpers.push_mouse_click(get_tree(), target_screen, MOUSE_BUTTON_RIGHT)
	if str(_main.command_status.text) != "Attack command queued":
		_fail("controller right-click did not queue a direct attack on the visible alien: %s" % [_main.command_status.text])
		return
	if not await _wait_until(
			func(): return int(GrusBridge.command_feedback_revision()) > attack_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "simulation rejected the live-alien attack"):
		return
	if not GrusBridge.set_sim_speed(5.0):
		_fail("failed to restore the combat march speed after the alien attack")
		return
	if not await _wait_until(func(): return bool(strike["seen"]) or bool(strike["done"]),
			20.0, "the strike observer never finished"):
		return
	if not bool(strike["seen"]):
		_fail("the accepted attack never struck the picked alien as a Guard-targeted unit %d" % target_id)
		return
	if not await _wait_until(func(): return bool(strike["done"]), 5.0,
			"the strike observer never stopped draining"):
		return
	# The observer forwards its drained events straight into the cosmetics
	# dispatch, so its strikes alone could satisfy the final attack-cue delta
	# even if the controller's own per-frame drain never ran. Snapshot here:
	# any later guard_attack must have arrived through _refresh_session.
	var observer_forwarded_attacks := _cue_count("guard_attack")
	if not await _wait_until(
			func(): return int(GrusBridge.economy_snapshot().get("crystals", -1)) > crystals_before,
			15.0, "Guard combat never killed an alien or credited Crystals"):
		return
	if int(GrusBridge.economy_snapshot().get("crystals", -1)) != crystals_before + 1:
		_fail("one Swarmer kill did not credit exactly one Crystal: %s" % [GrusBridge.economy_snapshot()])
		return
	# The delta below needs real Guard combat AFTER the manual observer
	# stopped: the first volley's leftover strikes can land inside the
	# observer's own final drain batch. Re-arm the surviving Guards on
	# another revealed alien through the ordinary bridge command (the same
	# attack_units seam the real right-click dispatches); with no second
	# observer, its strikes can only reach the cue through the controller's
	# own per-frame drain.
	var live_guard_ids := PackedInt32Array()
	for guard in _guard_views():
		live_guard_ids.append(int(guard.get_meta("unit_id", -1)))
	var second_box := {"view": null}
	if live_guard_ids.is_empty() or not _visible_alien(second_box):
		_fail("no live Guards or visible alien remain for the post-observer attack delta")
		return
	if not GrusBridge.attack_units(live_guard_ids, "unit", int((second_box["view"] as Node3D).get_meta("unit_id", -1))):
		_fail("bridge rejected the post-observer Guard attack command")
		return

	# A phase change clears the one modal order: arm Attack-move through its
	# real tile, pause via the bridge, and require the controller to drop it
	# before any resumed gameplay click can consume it.
	var attack_tile := _main.get_node("HUD/CommandPanel/OrderGrid/AttackMoveButton") as Button
	if attack_tile == null:
		_fail("Attack-move order tile is missing")
		return
	SmokeHelpers.push_mouse_click(get_tree(), attack_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(_main._armed_order) != "attack_move":
		_fail("Attack-move tile did not arm before the pause phase change")
		return
	# Pause freezes health and combat-event totals. Resume into a real alien
	# Defeat; the remaining wave still attacks the sole Research Center. Both
	# transitions take the visible Button path (hit test, pressed signal and
	# handler), not a direct bridge call.
	# HPA-698 visual polish: the compact Pause composition must not permanently
	# replace the Start/Result card. Capture the untouched Start geometry while
	# Playing, then require the real Result transition to restore it.
	var start_panel_rect := _session_panel().get_global_rect()
	var pause_button := _button("HUD/PauseButton")
	if not pause_button.visible or pause_button.disabled:
		_fail("Pause button is not visible and enabled while Playing")
		return
	SmokeHelpers.push_mouse_click(get_tree(), pause_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused", 5.0,
			"real Pause button click never reached Paused"):
		return
	if not await _wait_until(func(): return str(_main._armed_order) == "", 5.0,
			"Paused phase did not clear the armed order"):
		return
	if str(_main.get("_menu")) != "city" \
			or not _button("HUD/CommandPanel/BuildGrid/BunkhouseButton").is_visible_in_tree():
		_fail("Pause dismissed the open City submenu")
		return
	var paused_bunkhouse_button := _button("HUD/CommandPanel/BuildGrid/BunkhouseButton")
	var paused_focus_owner := get_viewport().gui_get_focus_owner()
	if paused_focus_owner != null:
		paused_focus_owner.release_focus()
	SmokeHelpers.push_mouse_click(get_tree(), paused_bunkhouse_button.get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	if get_viewport().gui_get_focus_owner() == paused_bunkhouse_button:
		_fail("Paused menu double-click reached the Bunkhouse tile instead of being swallowed")
		return
	if not await _wait_until(
			func(): return _session_panel().visible \
					and _button("HUD/SessionPanel/ResumeButton").visible \
					and not _button("HUD/PauseButton").visible \
					and not _button("HUD/SessionPanel/QuitButton").visible \
					and not _result_bar().visible \
					and _session_label().text == "Paused",
			5.0, "Paused overlay is not showing Resume with Pause/Quit hidden"):
		return
	# The Pause card is a compact, centered composition with Resume inside it
	# and on screen; the Start/Result card geometry is restored on transition.
	var paused_rect := _session_panel().get_global_rect()
	var pause_viewport := Rect2(Vector2.ZERO, TEST_VIEWPORT_SIZE)
	var paused_resume_rect := _button("HUD/SessionPanel/ResumeButton").get_global_rect()
	if not await _wait_until(func():
				var card := _session_panel().get_global_rect()
				return card.size.x <= 420.0 and card.size.y <= 280.0 \
					and absf(card.get_center().x - pause_viewport.get_center().x) <= 1.0 \
					and absf(card.get_center().y - pause_viewport.get_center().y) <= 1.0 \
					and pause_viewport.encloses(card) \
					and card.encloses(_button("HUD/SessionPanel/ResumeButton").get_global_rect()),
			5.0, "Paused overlay is not a compact, centered composition with a reachable Resume: card=%s resume=%s" % [
				paused_rect, paused_resume_rect]):
		return
	# Prominent Resume: the same real Pause entry must show the bright primary
	# action, not a neutral secondary plate.
	if not await _wait_until(func(): return _primary_action_error().is_empty(), 5.0,
			"Pause card actions are not clear primaries: %s" % _primary_action_error()):
		return
	# Live resize while Paused: the card must follow the viewport without
	# locking window size, including when returning to the required 1280 x 720
	# target, and must stay a usable composition throughout. Gameplay remains
	# paused; only the root viewport size changes.
	# The project stretches the 1280 x 720 layout with the expand aspect, so a
	# 16:9 window keeps the base viewport and only other aspects grow it: the
	# targets are a 16:10 and a 4:3 window, then back to the base size.
	var resize_targets: Array[Vector2i] = [
		Vector2i(1600, 1000), Vector2i(960, 720), TEST_VIEWPORT_SIZE]
	for window_size in resize_targets:
		var resize_size := _stretched_viewport(window_size)
		get_tree().root.size = window_size
		if not await _wait_until(
				func(): return get_viewport().get_visible_rect().size == Vector2(resize_size),
				5.0, "root viewport did not resize to %s" % resize_size):
			return
		if not await _wait_until(
				func(): return _paused_resize_error(resize_size).is_empty(), 5.0,
				"Paused card did not follow the live %s viewport" % resize_size):
			return
	var wind_player := _music_voice("winter_wind")
	if wind_player == null or not wind_player.stream_paused:
		_fail("Paused did not pause the pilot wind cue")
		return
	if str(_fx.get("_music_target")) != "wave_theme" or not wave_player.stream_paused:
		_fail("Paused did not pause the live wave theme track: target=%s wave_paused=%s" % [
			_fx.get("_music_target"), wave_player.stream_paused])
		return
	var wave_before_pause: Dictionary = GrusBridge.wave_snapshot()
	var health_before_pause := float(_building_view(1).call("health_ratio"))
	var events_before_pause := int(GrusBridge.combat_event_total())
	for _frame in 12:
		await get_tree().physics_frame
	var wave_during_pause: Dictionary = GrusBridge.wave_snapshot()
	if float(_building_view(1).call("health_ratio")) != health_before_pause \
			or not is_equal_approx(float(wave_during_pause.get("seconds_remaining", -1.0)), float(wave_before_pause.get("seconds_remaining", -2.0))) \
			or int(GrusBridge.combat_event_total()) != events_before_pause:
		_fail("paused session advanced its wave clock, combat events, or Research Center health")
		return
	if not _assert_input_gated("Paused"):
		return
	# HPA-1350: Paused inspection keeps the pan — a held D must move the
	# camera without dispatching anything or touching the armed order.
	var paused_home: Vector3 = _main.camera.position
	var paused_revision := int(GrusBridge.command_feedback_revision())
	var paused_armed: String = str(_main.get("_armed_order"))
	var paused_hold: Dictionary = await _held_pan([KEY_D], 4)
	if (paused_hold["moved"] as Vector2).x <= 0.0:
		_main.camera.position = paused_home
		_main.camera.reset_physics_interpolation()
		_fail("holding D while Paused did not pan the camera for inspection: %s" % [paused_hold])
		return
	# Same drain rule as the Start/Result gestures: two sim ticks past the
	# hold's release before the nothing-dispatched read is sound. Its timeout
	# restores the panned inspection camera before _fail reports (R17: the
	# restore precedes the report; _fail owns the exit speed).
	var paused_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_ticks(paused_tick0, 2, 10.0):
		_main.camera.position = paused_home
		_main.camera.reset_physics_interpolation()
		_fail("the Paused pan probe's sim never drained past the release (waited 10s)")
		return
	if int(GrusBridge.command_feedback_revision()) != paused_revision \
				or str(_main.get("_armed_order")) != paused_armed:
		_main.camera.position = paused_home
		_main.camera.reset_physics_interpolation()
		_fail("the Paused pan dispatched a command or changed the armed order")
		return
	await _restore_camera(_main.camera, paused_home)
	# Paused inspection stays available: a real Tab opens the drawer without
	# resuming, and the drawer survives Resume so the Result transition below
	# is the one that must close it.
	var ug_drawer := _ug_drawer()
	await _key_tap(KEY_TAB)
	if not ug_drawer.visible \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Paused":
		_fail("real Tab during Paused did not open the inspection drawer")
		return
	var resume_button := _button("HUD/SessionPanel/ResumeButton")
	if not resume_button.visible or resume_button.disabled:
		_fail("Resume button is not visible and enabled while Paused")
		return
	# Focused Pause evidence. The global Tab handler owns focus navigation, so
	# this leg sets focus test-side and then activates with a real Enter; the
	# unfocused/focused pair isolates the ring pixels from every other change.
	var unfocused_capture := await SmokeHelpers.capture_frame(get_tree(), "pause-unfocused")
	if not unfocused_capture.is_empty():
		_fail(unfocused_capture)
		return
	resume_button.grab_focus()
	if not await _wait_until(func(): return _focus_error(resume_button, "Resume").is_empty(), 5.0,
			"Resume did not take the test-set keyboard focus"):
		return
	var focused_capture := await SmokeHelpers.capture_frame(get_tree(), "pause-focused")
	if not focused_capture.is_empty():
		_fail(focused_capture)
		return
	await _key_tap(KEY_ENTER)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing", 5.0,
			"real Enter on focused Resume never resumed to Playing"):
		return
	if str(_main.get("_menu")) != "city" \
			or not _button("HUD/CommandPanel/BuildGrid/BunkhouseButton").is_visible_in_tree():
		_fail("Resume dismissed the open City submenu")
		return
	if not await _wait_until(func():
			return not wave_player.stream_paused and wave_player.playing,
			5.0, "Resume did not unpause the wave theme"):
		return
	# Re-enter Pause so the original real mouse Resume click remains covered.
	# The open drawer closes on the first Esc while the City submenu stays
	# open; the second Esc closes City; the third pauses. Then Tab reopens the
	# inspection drawer for the unchanged survive-Resume check.
	await _key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return not ug_drawer.visible \
				and str(_main.get("_menu")) == "city" \
				and str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "first Esc did not close only the inspection drawer"):
		return
	await _key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(_main.get("_menu")) == "root" \
				and str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "second Esc did not close only the City submenu"):
		return
	await _key_tap(KEY_ESCAPE)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused", 5.0,
			"third real Esc never reached Paused"):
		return
	await _key_tap(KEY_TAB)
	if not await _wait_until(func():
				return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused" \
					and ug_drawer.visible,
			5.0, "second Pause leg did not reopen the inspection drawer"):
		return
	SmokeHelpers.push_mouse_click(get_tree(), resume_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing", 5.0,
			"real Resume button click never resumed to Playing"):
		return
	if not ug_drawer.visible:
		_fail("Paused inspection drawer did not survive Resume into Playing")
		return
	# From here the journey only waits on the assault: restore the 20x
	# clock for the Research Center damage and Defeat waits (the armed
	# build probe below slows to 1x for its own clicks). Each wait's
	# budget is measured from that wait's start by _wait_until.
	if not GrusBridge.set_sim_speed(20.0):
		_fail("failed to restore 20x for the assault endgame")
		return
	# Opt-in real-render evidence of the damaged painted Research Center under
	# its real assault: the world health bar renders only below full health, so
	# a capture run waits for actual damage instead of staging any state.
	if SmokeHelpers.capture_enabled():
		if not await _wait_until(
				func(): return float(_building_view(1).call("health_ratio")) < 0.999,
				45.0, "the final assault never damaged the Research Center for the damaged-building capture"):
			return
		var damaged_capture := await SmokeHelpers.capture_frame(get_tree(), "damaged-building")
		if not damaged_capture.is_empty():
			_fail(damaged_capture)
			return
	# The Research Center is the only lose condition: its health chip appears
	# once it is damaged, names the alert while the hit is fresh, mirrors the
	# live health ratio, and is gone with the in-match HUD on Result.
	var rc_alert := _main.get_node("HUD/RcAlert") as Panel
	var rc_alert_label := _main.get_node("HUD/RcAlert/RcAlertLabel") as Label
	var rc_health_bar := _main.get_node("HUD/RcAlert/RcHealthBar") as ProgressBar
	if not await _wait_until(func(): return rc_alert.visible, 45.0,
			"damaged Research Center never raised its HUD health chip"):
		return
	if not rc_alert_label.text.begins_with("Research Center ") \
			or rc_health_bar.value <= 0.0 or rc_health_bar.value >= 0.999:
		_fail("Research Center chip is not a damaged-health readout: '%s' %s" % [
			rc_alert_label.text, rc_health_bar.value])
		return
	# HPA-1349: the terminal Result transition must also clear an armed build
	# mode and its ghost. Arm Bunkhouse in City and hover a valid cell through
	# real input while the Research Center is still alive. The arm leg rides
	# 1x so the dying core cannot flip the phase between the clicks.
	var armed_probe_march := Engine.time_scale
	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to slow the sim for the armed-Result probe")
		return
	var arm_menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), bunkhouse_tile)
	if not arm_menu_error.is_empty():
		_fail(arm_menu_error)
		return
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	# The combat legs leave the camera on the fight lane; the Bunkhouse ring
	# probe only validates candidates whose projection clears the HUD, so
	# jump the camera onto the Research Center cell through the real minimap
	# path first — on the wider map the ring's far cells sit outside the
	# lane framing. The minimap owns its click (camera shift + accept_event),
	# so the armed placement survives it.
	var rc_view := _building_view(1)
	if rc_view == null:
		_fail("the Research Center view was removed before the armed-Result probe")
		return
	var rc_center := Vector3(rc_view.global_position.x, 0.0, rc_view.global_position.z)
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap.call("cell_to_global", Vector2(rc_center.x, rc_center.z)),
		MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), _main.camera):
		_fail("the armed-Result probe's minimap recenter never settled the camera")
		return
	if SmokeHelpers.default_view_clearance(_main.camera, _main.get_node("HUD"), rc_center) < 0.0:
		_fail("the Research Center never re-projected clear of the HUD for the armed-Result probe")
		return
	rc_view = _building_view(1)
	if rc_view == null:
		_fail("the Research Center view was removed during the armed-Result camera settle")
		return
	var ghost_anchor := SmokeHelpers.ring_anchor("Bunkhouse", rc_view,
		_main.camera, _main.get_node("HUD"))
	if ghost_anchor.x < 0:
		_fail("no valid visible Bunkhouse cell outside the HUD for the armed-Result probe")
		return
	var ghost_hover := InputEventMouseMotion.new()
	ghost_hover.position = _main.camera.unproject_position(
		Vector3(ghost_anchor.x + 0.25, 0.0, ghost_anchor.y + 0.25))
	get_tree().root.push_input(ghost_hover)
	await get_tree().process_frame
	await get_tree().process_frame
	var armed_ghost := _main.get_node("PlacementPreview/Footprint") as MeshInstance3D
	if str(_main.get("_placement_kind")) != "Bunkhouse" \
			or str(_main.get("_menu")) != "city" \
			or not bunkhouse_tile.is_visible_in_tree() \
			or armed_ghost == null or not armed_ghost.visible:
		_fail("could not arm and hover a Bunkhouse placement before the terminal defeat: placement=%s menu=%s ghost=%s" % [
			str(_main.get("_placement_kind")), str(_main.get("_menu")),
			str(armed_ghost != null and armed_ghost.visible)])
		return
	if not GrusBridge.set_sim_speed(armed_probe_march):
		_fail("failed to restore the combat march after the armed-Result probe")
		return
	# The only input-free Playing window left in the journey: this wait polls
	# the bridge's session phase alone, so the wave smoke's concurrent
	# presentation probes may run their HUD/input mutations here without
	# colliding with a real click, drag or key leg.
	if has_method("_verify_warning_presentation"):
		# Stable-phase handshake, gate stays CLOSED until the freeze is real:
		# wait for the wave coroutine to park (it is always there by journey
		# end — its live checks ran minutes ago), pause the sim and confirm
		# the session actually reads Paused, and only then open
		# `_defeat_wait_open`. The probes can therefore never touch the HUD
		# while the match is still Playing or already Result, and the sim
		# cannot die while the multi-frame synthetic probes run. Only after
		# _stage5_probes_done does the real defeat wait resume, so probe
		# mutations can never overlap the Result asserts below.
		if not await _wait_until(func(): return _stage5_parked, 30.0,
				"the wave stage-5 coroutine never parked at its probe gate"):
			return
		GrusBridge.set_paused(true)
		var paused_confirmed := await _wait_until(func():
				return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused",
				5.0, "the sim never confirmed Paused before the probe gate opened")
		if not paused_confirmed:
			GrusBridge.set_paused(false)
			return
		_defeat_wait_open = true
		var probes_done := await _wait_until(func(): return _stage5_probes_done, 30.0,
				"the wave stage-5 probes never completed inside the paused window")
		GrusBridge.set_paused(false)
		_defeat_wait_open = false
		if not probes_done:
			return
	var defeat_reached := await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Result", 45.0,
			"surviving aliens never destroyed the sole Research Center")
	_defeat_wait_open = false
	if not defeat_reached:
		return
	# HPA-1108: completed Gates fall before the Research Center; the bridge
	# lists every lost Gate cell and the battlefield's LostGates node holds
	# exactly one gate_destroyed sprite at each listed cell.
	var lost_cells: PackedInt32Array = GrusBridge.lost_gate_cells()
	if lost_cells.is_empty():
		_fail("Defeat occurred with no lost Gate in lost_gate_cells()")
		return
	var lost_gates_root := _main.get_node_or_null("Battlefield/LostGates") as Node3D
	if lost_gates_root == null:
		_fail("battlefield has no LostGates node")
		return
	var lost_error := _lost_gate_sprite_error(lost_gates_root, lost_cells)
	var presentation_error := ""
	for _frame in range(60):
		lost_cells = GrusBridge.lost_gate_cells()
		lost_error = _lost_gate_sprite_error(lost_gates_root, lost_cells)
		var phase := str(GrusBridge.session_snapshot().get("phase", ""))
		presentation_error = _lost_gate_presentation_error(
			lost_gates_root, lost_cells, phase, GrusBridge.visibility_snapshot())
		if lost_error.is_empty() and presentation_error.is_empty():
			break
		await get_tree().physics_frame
	if not lost_error.is_empty():
		_fail(lost_error)
		return
	if not presentation_error.is_empty():
		_fail(presentation_error)
		return
	var live_phase := str(GrusBridge.session_snapshot().get("phase", ""))
	var transition_error := _lost_gate_transition_error(
		lost_gates_root, GrusBridge.lost_gate_cells(), live_phase,
		GrusBridge.visibility_snapshot())
	if not transition_error.is_empty():
		_fail(transition_error)
		return
	# HPA-1108 lost-Gate acceptance capture at the Defeat frame: the broken
	# Gate sprite beside the Result overlay at the default zoom. Opt-in and
	# capture-only; the Result camera framing is restored afterwards.
	if SmokeHelpers.capture_enabled() and not await _capture_lost_gate_defeat():
		return
	# HPA-1108: Result targets none music; both tracks stop at once.
	if not await _wait_until(func():
			return str(_fx.get("_music_target")) == "" \
				and not prep_player.playing and not wave_player.playing,
			5.0, "Result did not stop both music tracks at once"):
		return
	if not await _wait_until(func():
			return str(_main.get("_menu")) == "root" \
				and str(_main.get("_placement_kind")) == "" \
				and not armed_ghost.visible \
				and not (_main.get_node("HUD/CommandPanel") as Control).visible,
			5.0, "Result did not reset the build menu and clear the armed placement/ghost"):
		return
	# HPA-1354 defeat stinger: the authoritative Team-2 Result edge played
	# the defeat cue exactly once (victory untouched — both baselined at
	# zero when the telemetry leg cleared) and it does not replay across
	# settled real frames. Asserted here, BEFORE the HPA-1349 probe below
	# rewinds the cached phase to Playing and re-runs the Result edge, which
	# may legitimately request a second stinger.
	await get_tree().process_frame
	if _cue_count("defeat") != 1 or _cue_count("victory") != 0:
		_fail("the alien Defeat result did not play exactly the defeat stinger: %s" % [_fx.get("cue_counts")])
		return
	await get_tree().process_frame
	await get_tree().process_frame
	if _cue_count("defeat") != 1 or _cue_count("victory") != 0:
		_fail("the defeat stinger replayed across settled frames: %s" % [_fx.get("cue_counts")])
		return
	# HPA-1349: Result must drain result-path tickets, not clear them.
	# Convention exception: this is controller/bridge bookkeeping rather than a
	# player-visible behavior, and timing a real placement click against the
	# core's lethal tick would make the smoke depend on frame ordering. Queue
	# a real bridge request and install its controller ticket, then re-run the
	# cached Playing -> Result phase edge: the ticket must survive the edge so
	# the next fixed tick's SessionLocked verdict is consumed by the existing
	# poll (a Start reset is the only edge that clears the array). The request/
	# ticket pair is bridge/controller bookkeeping; no gameplay command is
	# accepted at Result.
	var race_id: int = int(GrusBridge.next_placement_request_id())
	var race_generation := int(_main.get("_placement_generation"))
	if not GrusBridge.place_building_request("Bunkhouse", ghost_anchor.x, ghost_anchor.y, race_id):
		_fail("bridge rejected the Result-lifecycle placement ticket probe")
		return
	var race_pending: Array = _main.get("_pending_placement_requests")
	race_pending.append({"id": race_id, "generation": race_generation, "kind": "Bunkhouse"})
	_main.set("_session_phase", "Playing")
	_main.call("_refresh_session")
	if race_pending.size() != 1:
		_fail("Result edge cleared an in-flight placement ticket instead of leaving it for the poll")
		return
	if str(_main.get("_session_phase")) != "Result":
		_fail("Result-lifecycle probe did not refresh the cached phase back to Result")
		return
	if not await _wait_until(func():
			return (_main.get("_pending_placement_requests") as Array).is_empty() \
				and int((_main.get("_last_placement_verdict") as Dictionary).get("id", -1)) == race_id,
			5.0, "Result did not drain the in-flight placement ticket's SessionLocked verdict"):
		return
	var race_verdict: Dictionary = _main.get("_last_placement_verdict")
	if int(race_verdict.get("generation", -1)) != race_generation \
			or str(race_verdict.get("kind", "")) != "Bunkhouse" \
			or bool(race_verdict.get("accepted", true)) \
			or str(race_verdict.get("feedback", "")) != "Can't build there: the match isn't playing":
		_fail("drained Result placement verdict is not this ticket's SessionLocked reject: %s" % [race_verdict])
		return
	if str(_main.command_status.text) == "Can't build there: the match isn't playing":
		_fail("drained Result placement verdict echoed its stale shared feedback")
		return
	# The controller hides the chip in _process, which can lag the physics-frame
	# poll that saw the phase flip, so wait for it like the drawer below.
	if not await _wait_until(func(): return not rc_alert.visible, 5.0,
			"Research Center chip stayed visible on the Result screen"):
		return
	# Entering Result closes the drawer even though it was open before the
	# outcome, and Tab cannot reopen it there.
	if not await _wait_until(func(): return not ug_drawer.visible, 5.0,
			"Result phase still exposes the UndergroundPanel drawer"):
		return
	await _key_tap(KEY_TAB)
	if ug_drawer.visible \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Result":
		_fail("Tab reopened or leaked through the Result phase")
		return
	var result: Dictionary = GrusBridge.session_snapshot()
	if int(result.get("winner_team", -1)) != 2:
		_fail("alien-caused Result is not Team 2 Defeat: %s" % [result])
		return
	if not await _wait_until(
			func(): return _session_panel().visible and not _session_label().visible \
					and (_main.get_node("HUD/SessionBackdrop/ResultTitle") as Label).text == "Defeat" \
					and _button("HUD/SessionPanel/RestartButton").visible \
					and _button("HUD/SessionPanel/QuitButton").visible,
			5.0, "Result overlay is not showing Defeat with Restart/Quit"):
		return
	# The genuine alien Defeat screen is where Restart is the live primary, so
	# the shared plate must keep the same readable ink and distinct focus ring
	# here as it does on the real Start and Pause screens.
	var defeat_primary_error := _primary_action_error()
	if not defeat_primary_error.is_empty():
		_fail("Result Restart is not a clear primary action: %s" % defeat_primary_error)
		return
	# Leaving Pause restores the Start/Result card exactly; otherwise Restart/
	# Quit would inherit the compact Pause card's offsets.
	if _session_panel().get_global_rect() != start_panel_rect:
		_fail("Result did not restore the Start/Result session card geometry: result=%s start=%s" % [
			_session_panel().get_global_rect(), start_panel_rect])
		return
	var result_banner := _main.get_node("HUD/SessionBackdrop/ResultBanner") as TextureRect
	if result_banner == null or not result_banner.visible \
			or result_banner.texture == null \
			or not result_banner.texture.resource_path.ends_with("screens/defeat_banner.png") \
			or result_banner.mouse_filter != Control.MOUSE_FILTER_IGNORE:
		_fail("Result overlay is not showing the noninteractive Defeat banner art")
		return
	# The source banners carry no text, so the actual session-driven outcome
	# title must be visibly rendered over them with the two Result actions.
	var result_title := _main.get_node("HUD/SessionBackdrop/ResultTitle") as Label
	if result_title == null or not result_title.visible \
			or result_title.text != "Defeat" \
			or result_title.get_theme_font_size("font_size") < 40 \
			or not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).encloses(result_title.get_global_rect()) \
			or not result_title.get_global_rect().intersects(result_banner.get_global_rect()) \
			or _button("HUD/SessionPanel/RestartButton").disabled \
			or _button("HUD/SessionPanel/QuitButton").disabled:
		_fail("Result overlay does not show the readable session Defeat title over its banner")
		return
	# HPA-698 visual fidelity Result: the existing backdrop still covers the
	# whole viewport, the fog and the renderer's default clear color agree
	# (the opt-in captured frame is what proves the pixels), and each winner's
	# title sits on its own cloth instead of the same fixed box.
	var session_backdrop := _main.get_node("HUD/SessionBackdrop") as Control
	if not session_backdrop.visible \
			or session_backdrop.get_global_rect() != Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)):
		_fail("Result backdrop does not cover the viewport: %s" % session_backdrop.get_global_rect())
		return
	# One shared backdrop alpha serves Pause and Result, capped at 0.55 so the
	# real battlefield stays legible behind the outcome while the banner and
	# title carry the hierarchy.
	var session_dim := _main.get_node_or_null("HUD/SessionBackdrop/Dim") as ColorRect
	if session_dim == null or not session_dim.visible or session_dim.color.a > 0.55:
		_fail("Result dim is missing, hidden, or darker than the shared 0.55 cap: %s" % [
			session_dim.color if session_dim != null else null])
		return
	# The tint follows the outcome cloth's own warm/cold vocabulary instead of
	# the neutral Pause wash; the alpha cap above still governs legibility.
	if not session_dim.color.r > session_dim.color.b + 0.05:
		_fail("Defeat dim is not warm-tinted: %s" % [session_dim.color])
		return
	var fog_error := SmokeHelpers.fog_clear_color_error(_main.get_node("Battlefield/FogOfWar"))
	if not fog_error.is_empty():
		_fail(fog_error)
		return
	if not result_banner.get_global_rect().encloses(result_title.get_global_rect()):
		_fail("Defeat title is not placed inside its banner cloth")
		return
	var defeat_title_center := result_title.get_global_rect().get_center()
	var defeat_capture := await SmokeHelpers.capture_frame(get_tree(), "combat-defeat")
	if not defeat_capture.is_empty():
		_fail(defeat_capture)
		return
	# Focused Restart evidence on the genuine Defeat screen. This is the same
	# test-set focus convention and shared primary ring; focus is released
	# before the real Restart click below.
	var result_restart := _button("HUD/SessionPanel/RestartButton")
	result_restart.grab_focus()
	if not await _wait_until(
			func(): return _focus_error(result_restart, "Restart").is_empty(), 5.0,
			"Restart did not take the test-set keyboard focus"):
		return
	var defeat_focused_capture := await SmokeHelpers.capture_frame(get_tree(), "defeat-focused")
	if not defeat_focused_capture.is_empty():
		_fail(defeat_focused_capture)
		return
	result_restart.release_focus()
	# Result actions sit in a bottom bar matching the mockup composition. The
	# bar is decorative (mouse IGNORE); the two named buttons stay distinct and
	# reachable, and every printed figure comes from a live read-only snapshot.
	var result_stats := _main.get_node_or_null("HUD/ResultBar/ResultStats") as RichTextLabel
	var restart_button := _button("HUD/SessionPanel/RestartButton")
	var quit_button := _button("HUD/SessionPanel/QuitButton")
	if result_bar == null or not result_bar.visible \
			or result_bar.mouse_filter != Control.MOUSE_FILTER_IGNORE \
			or result_stats == null or not result_stats.is_visible_in_tree():
		_fail("Result bar is missing, not visible, or intercepts mouse input")
		return
	var viewport_rect := Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE))
	var bar_rect := result_bar.get_global_rect()
	if bar_rect.position.y < TEST_VIEWPORT_SIZE.y * 0.75 or not viewport_rect.encloses(bar_rect):
		_fail("Result bar is not a visible bottom bar at 1280x720: %s" % [bar_rect])
		return
	var restart_rect := restart_button.get_global_rect()
	var quit_rect := quit_button.get_global_rect()
	if not bar_rect.encloses(restart_rect) or not bar_rect.encloses(quit_rect) \
			or restart_rect.intersects(quit_rect) \
			or not viewport_rect.encloses(restart_rect) or not viewport_rect.encloses(quit_rect) \
			or restart_button.disabled or quit_button.disabled \
			or not restart_button.is_visible_in_tree() or not quit_button.is_visible_in_tree():
		_fail("Result bar Restart/Quit are not distinct, reachable controls")
		return
	# Composition: the outcome stage is symmetric about the 1280 px viewport,
	# both actions are vertically centred and inset from its right edge, and
	# the snapshot statistics keep their own space clear of them.
	var left_margin := bar_rect.position.x
	var right_margin := float(TEST_VIEWPORT_SIZE.x) - bar_rect.end.x
	if absf(left_margin - right_margin) > 1.0:
		_fail("Result bar is not centered in the 1280 px stage: margins %.1f / %.1f" % [
			left_margin, right_margin])
		return
	if absf(restart_rect.get_center().y - bar_rect.get_center().y) > 1.0 \
			or absf(quit_rect.get_center().y - bar_rect.get_center().y) > 1.0:
		_fail("Result actions are not vertically centered in the bar: restart=%s quit=%s bar=%s" % [
			restart_rect, quit_rect, bar_rect])
		return
	if bar_rect.end.x - quit_rect.end.x < 16.0 or bar_rect.end.x - quit_rect.end.x > 40.0:
		_fail("Result actions are not inset from the bar's right edge: quit=%s bar=%s" % [
			quit_rect, bar_rect])
		return
	if not bar_rect.encloses(result_stats.get_global_rect()) \
			or restart_rect.intersects(result_stats.get_global_rect()) \
			or quit_rect.intersects(result_stats.get_global_rect()):
		_fail("Result statistics do not keep their own space inside the bar: stats=%s restart=%s quit=%s" % [
			result_stats.get_global_rect(), restart_rect, quit_rect])
		return
	if result_stats.get_content_height() > int(result_stats.size.y):
		_fail("Result statistics wrap past their rect (content %d px in a %d px label)" % [
			result_stats.get_content_height(), int(result_stats.size.y)])
		return
	var result_research: Dictionary = GrusBridge.research_snapshot()
	var result_economy: Dictionary = GrusBridge.economy_snapshot()
	var result_wave: Dictionary = GrusBridge.wave_snapshot()
	var result_target := int((GrusBridge.catalogue_snapshot().get("research", {}) as Dictionary).get("target_points", 0))
	var result_elapsed := int(float(result_wave.get("elapsed_seconds", -1.0)))
	for expected in [
			"Time %d:%02d" % [result_elapsed / 60, result_elapsed % 60],
			"Wave %d" % int(result_wave.get("wave", 0)),
			"Research %s/%s" % [
				HudHelpers.format_int(floori(float(result_research.get("points", 0.0)))),
				HudHelpers.format_int(result_target),
			],
			"Pop %d" % int(result_economy.get("population_used", 0)),
			"Crystals %d" % int(result_economy.get("crystals", 0))]:
		if not result_stats.text.contains(expected):
			_fail("Result bar statistics are not snapshot-derived (missing %s): %s" % [expected, result_stats.text])
			return
	# HPA-698 finding 1: the Result figures are icon-led, so each of the four
	# inline images must carry the catalogue-worded alternative the pinned
	# RichTextLabel parser exposes as that ROLE_IMAGE's accessible name.
	var result_alt_error := SmokeHelpers.inline_image_alt_error(result_stats, {
		"res://assets/ui/icons/status/wave_countdown.png": "Wave Countdown",
		"res://assets/ui/icons/status/research_progress.png": "Research Progress",
		"res://assets/ui/icons/status/population.png": "Population",
		"res://assets/ui/icons/resources/crystals.png": "Crystals",
	}, "ResultStats")
	if not result_alt_error.is_empty():
		_fail(result_alt_error)
		return
	# Result owns the screen too: a held pan key must not move the camera.
	var result_drift: float = await _pan_drift()
	if result_drift > 0.001:
		_fail("pan key drifted the camera during Result (moved %.3f)" % result_drift)
		return
	# HPA-1350: the WASD twin is gated the same way, and a right press +
	# 12 px travel neither pans nor dispatches while Result owns the screen.
	var result_home: Vector3 = _main.camera.position
	var result_d: Dictionary = await _held_pan([KEY_D], 4)
	if (result_d["moved"] as Vector2).length() > 0.001:
		_main.camera.position = result_home
		_main.camera.reset_physics_interpolation()
		_fail("holding D drifted the camera during Result (moved %.3f)" % [
			(result_d["moved"] as Vector2).length()])
		return
	var result_point := _phase_gesture_point()
	if result_point == Vector2.INF:
		_fail("no clear world point for the Result right-gesture probe")
		return
	_main.command_status.text = "<no command issued>"
	var result_gesture_revision := int(GrusBridge.command_feedback_revision())
	var result_camera_home: Vector3 = _main.camera.position
	_push_right_press(result_point)
	_push_right_motion(result_point, result_point + Vector2(12.0, 0.0))
	_push_right_release(result_point + Vector2(12.0, 0.0))
	# The same two-tick drain barrier as the Start gesture: anchor it after
	# the last injected event, then compare the revision and sentinel.
	var result_gesture_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_ticks(result_gesture_tick0, 2, 10.0):
		_main.camera.position = result_camera_home
		_main.camera.reset_physics_interpolation()
		_fail("the Result right-gesture probe's sim never drained past the release (waited 10s)")
		return
	if not _main.camera.position.is_equal_approx(result_camera_home) \
				or int(GrusBridge.command_feedback_revision()) != result_gesture_revision \
				or _main.command_status.text != "<no command issued>":
		_main.camera.position = result_camera_home
		_main.camera.reset_physics_interpolation()
		_fail("a right gesture during Result panned, dispatched or consumed the sentinel: %s" % [
			_main.command_status.text])
		return
	# Live resize while Result is open: the bar and the buttons that ride on it
	# must follow the viewport (a 4:3 and a wide window), then return to
	# the base size for the legs below.
	var result_resize_targets: Array[Vector2i] = [
		Vector2i(960, 720), Vector2i(1800, 720), TEST_VIEWPORT_SIZE]
	for window_size in result_resize_targets:
		var resize_size := _stretched_viewport(window_size)
		get_tree().root.size = window_size
		if not await _wait_until(
				func(): return get_viewport().get_visible_rect().size == Vector2(resize_size),
				5.0, "root viewport did not resize to %s" % resize_size):
			return
		if not await _wait_until(
				func(): return _result_resize_error(resize_size).is_empty(), 5.0,
				"Result bar did not follow the live %s viewport: %s" % [
					resize_size, _result_resize_error(resize_size)]):
			return
	# The outcome composition replaces the in-match HUD; no live gameplay
	# control may sit exposed behind or beside the Result bar.
	for path in ["HUD/EconomyPanel", "HUD/ResearchPanel", "HUD/SelectionPanel",
			"HUD/CommandPanel", "HUD/WavePanel", "HUD/WaveRing", "HUD/WaveLabel",
			"HUD/MinimapFrame", "HUD/Minimap", "HUD/CommandStatus",
			"HUD/UndergroundPanel"]:
		if (_main.get_node(path) as CanvasItem).visible:
			_fail("Result phase still exposes in-match HUD %s" % path)
			return
	# Presentation-only variant probe: call the HUD render directly with both
	# winner values and restore the actual session immediately. This is not a
	# gameplay victory journey; it proves the banner/title pair reacts to the
	# same session field without manufacturing sim state.
	var hud := _main.get_node("HUD")
	# Hold the controller's per-frame refresh for the probe only: the awaited
	# capture needs a rendered frame, and leaving _process running would
	# overwrite the presentation-only winner before that frame draws.
	_main.set_process(false)
	hud.call("refresh_session", "Result", 1)
	var victory_title_center := result_title.get_global_rect().get_center()
	if not result_title.visible or result_title.text != "Victory" \
			or result_banner.texture == null \
			or not result_banner.texture.resource_path.ends_with("screens/victory_banner.png") \
			or not result_bar.visible or not result_stats.is_visible_in_tree() \
			or _button("HUD/SessionPanel/RestartButton").disabled \
			or _button("HUD/SessionPanel/QuitButton").disabled \
			or not result_banner.get_global_rect().encloses(result_title.get_global_rect()) \
			or is_equal_approx(victory_title_center.y, defeat_title_center.y):
		_main.set_process(true)
		_fail("presentation probe did not render the Victory title on its own banner cloth height")
		return
	if not session_dim.color.b > session_dim.color.r + 0.03:
		_main.set_process(true)
		_fail("Victory probe dim did not follow the cold outcome tint: %s" % [session_dim.color])
		return
	var victory_capture := await SmokeHelpers.capture_frame(get_tree(), "combat-victory-probe")
	_main.set_process(true)
	if not victory_capture.is_empty():
		_fail(victory_capture)
		return
	hud.call("refresh_session", "Result", 2)
	if not result_title.visible or result_title.text != "Defeat" \
			or result_banner.texture == null \
			or not result_banner.texture.resource_path.ends_with("screens/defeat_banner.png") \
			or not result_bar.visible:
		_fail("presentation probe did not restore the Defeat title/art")
		return
	if not session_dim.color.r > session_dim.color.b + 0.05:
		_fail("presentation probe did not restore the warm Defeat tint: %s" % [session_dim.color])
		return
	var actual_result: Dictionary = GrusBridge.session_snapshot()
	hud.call("refresh_session", str(actual_result.get("phase", "")), int(actual_result.get("winner_team", -1)))
	if not GrusBridge.move_units(PackedInt32Array([1]), _probe_move_goal()):
		_fail("bridge refused to queue the Result-phase probe command")
		return
	if not await _wait_until(
			func(): return int(GrusBridge.last_reject_code()) == REJECT_SESSION_LOCKED,
			5.0, "Result-phase gameplay order was not rejected with SessionLocked"):
		return
	if not _assert_input_gated("Result"):
		return

	# Restart removes every old combat view/selection and recreates the
	# pristine Start-state wave clock along with the one-base fixture.
	var old_ids: Array[int] = []
	for guard_id in guard_ids:
		old_ids.append(int(guard_id))
	_main.selected_ids = old_ids
	_main.selected_building_id = barracks_id
	_main._control_groups[1] = old_ids.duplicate()
	_main._armed_order = "attack_move"
	_fx.call("spawn_death", Vector3.ZERO)
	if int(_fx.call("effect_count")) < 1:
		_fail("transient effect seed for the restart check did not land")
		return
	# Banked research must be non-zero here — the whole Playing journey
	# accrued it — so the post-restart zero assertions below are never
	# vacuous.
	if float(GrusBridge.research_snapshot().get("points", 0.0)) <= 0.0:
		_fail("research never banked points during the defeat journey: %s" % [GrusBridge.research_snapshot()])
		return
	# Result has already settled, so no further genuine Guard attacks can
	# arrive: the post-observer strike delta must already be in the cue
	# count — assert immediately instead of waiting on it.
	if _cue_count("guard_attack") <= observer_forwarded_attacks:
		_fail("no post-observer Guard combat reached the guard_attack cue through the controller's own per-frame drain: %s" % [_fx.get("cue_counts")])
		return
	# HPA-1198 painted-unit motion rides the same drain: each unit attack
	# shows the attacker's action pose, and a visible unit's death topples
	# its sprite through the death effect.
	if UnitView.actions_played <= _actions_before_journey or not _saw_attack_pose:
		_fail("no combat event drew an attacking unit's painted action pose (requests=%d drawn=%s)" % [
			UnitView.actions_played - _actions_before_journey, _saw_attack_pose])
		return
	if int(_fx.get("corpses_spawned")) < 1:
		_fail("no unit death toppled a painted corpse through the death effect")
		return
	# The assault reached the Research Center only through the ring:
	# capture the first seeded segment (row-major IDs, so the north row
	# first) the aliens destroyed, to prove Restart recreates that exact
	# segment at full authoritative health below.
	var breached_segment_id := -1
	for segment_id in range(2, SmokeHelpers.survival_building_count() + 1):
		if GrusBridge.building_snapshot(segment_id).is_empty():
			breached_segment_id = segment_id
			break
	if breached_segment_id < 0:
		_fail("no seeded ring segment was destroyed — the assault never breached the wall")
		return
	# The Result-phase Restart button is actually visible here, so a real
	# click exercises the full production path — hit test, pressed signal
	# and handler — rather than a private handler call.
	SmokeHelpers.push_mouse_click(get_tree(),
		_button("HUD/SessionPanel/RestartButton").get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if int(_main.get("_feedback_revision")) != int(GrusBridge.command_feedback_revision()) \
			or _main.command_status.text != str(GrusBridge.command_feedback()):
		_fail("restart did not consume its own Ready feedback revision")
		return
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 20.0):
		_fail("restart never re-settled to the exact fresh survival fixture")
		return
	var fresh_restart_error := SmokeHelpers.fresh_start_error(get_tree())
	if not fresh_restart_error.is_empty():
		_fail("restart fresh Start: %s" % fresh_restart_error)
		return
	var restored_snapshot: Dictionary = GrusBridge.building_snapshot(breached_segment_id)
	if restored_snapshot.is_empty() \
			or int(restored_snapshot.get("health", -1)) != int(restored_snapshot.get("max_health", -2)) \
			or not bool(restored_snapshot.get("complete", false)):
		_fail("restart did not recreate breached segment %d at full authoritative HP: snapshot=%s" % [
			breached_segment_id, restored_snapshot])
		return
	for unit in get_tree().get_nodes_in_group("unit_views"):
		var id := int(unit.get_meta("unit_id", -1))
		if id < 1 or id > 4 or absf(float((unit as Node3D).call("health_ratio")) - 1.0) > 0.0001:
			_fail("restart left a stale or damaged unit view id %d" % id)
			return
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Start":
		_fail("restart did not return to Start")
		return
	if not await _wait_until(func():
			return str(_fx.get("_music_target")) == "" \
				and not prep_player.playing and not wave_player.playing,
			5.0, "Restart did not leave both music tracks stopped on Start"):
		return
	for path in ["HUD/EconomyPanel", "HUD/SelectionPanel", "HUD/CommandPanel", "HUD/Minimap"]:
		if not (_main.get_node(path) as CanvasItem).visible:
			_fail("restart did not restore in-match HUD %s" % path)
			return
	if str(_main.get("_menu")) != "root" \
			or not (_main.get_node("HUD/CommandPanel/RootRow") as Control).is_visible_in_tree() \
			or (_main.get_node("HUD/CommandPanel/BuildGrid") as Control).is_visible_in_tree() \
			or (_main.get_node("HUD/CommandPanel/BackButton") as Control).is_visible_in_tree():
		_fail("restart did not restore the root build menu")
		return
	if _button("HUD/SessionPanel/RestartButton").visible:
		_fail("restart left the Result bar actions visible during Start")
		return
	var reset_wave: Dictionary = GrusBridge.wave_snapshot()
	if not _snapshot_has_safe_surface(reset_wave) \
			or int(reset_wave.get("wave", -1)) != 0 \
			or int(reset_wave.get("next_wave", -1)) != 1 \
			or int(reset_wave.get("live_aliens", -1)) != 0 \
			or not reset_wave.get("incoming_zones", []).is_empty():
		_fail("restart did not reset WaveState with the base fixture: %s" % [reset_wave])
		return
	if not (_session_panel().visible and _button("HUD/SessionPanel/StartButton").visible \
				and not _button("HUD/SessionPanel/QuitButton").visible):
		_fail("restart did not bring the Start overlay back with Quit hidden")
		return
	if not _main.selected_ids.is_empty() or not _main._control_groups.is_empty() \
			or int(_main.selected_building_id) != -1 or str(_main._armed_order) != "":
		_fail("restart left old selection/control-group state behind")
		return
	if int(_fx.call("effect_count")) != 0:
		_fail("restart left transient combat effects on stage")
		return
	if not _cue_counts_empty():
		_fail("restart left stale cue telemetry: %s" % [_fx.get("cue_counts")])
		return
	# The restart-shaped Start surface re-arms the controller's warning
	# latch: one processed frame in Start must leave it cleared again.
	await get_tree().process_frame
	if bool(_main.get("_was_warning")):
		_fail("restart left the controller warning latch armed in Start")
		return

	# The real restart path wipes banked research with the match: the live
	# snapshot, the HUD bar and the Analyze enable all return to zero.
	if float(GrusBridge.research_snapshot().get("points", -1.0)) != 0.0:
		_fail("restart did not reset research points: %s" % [GrusBridge.research_snapshot()])
		return
	var reset_bar := _main.get_node("HUD/ResearchPanel/ResearchBar") as ProgressBar
	var reset_analyze := _button("HUD/ResearchPanel/AnalyzeButton")
	if not await _wait_until(func():
			return reset_bar.value == 0.0 and reset_analyze.disabled,
			5.0, "restart left stale research HUD progress or an enabled Analyze"):
		return

	if not await _assert_start_after_restart_plays_intro():
		return
	if not await _assert_reset_start_plays_prep():
		return

	var marker := _success_marker()
	if marker.is_empty():
		GrusBridge.set_sim_speed(1.0)
		get_tree().quit(1)
		return
	print(marker)
	GrusBridge.set_sim_speed(1.0)
	var quit_controller = get_node("Main")
	await quit_controller.request_quit()

## HPA-1198: sampled at the top of each frame, so a visible action pose seen
## here on a combatant is an attack pose the previous frame actually drew.
## Workers are noncombatants, so their (possibly lingering) work swing never
## counts.
func _note_attack_pose() -> void:
	if _saw_attack_pose:
		return
	for node in get_tree().get_nodes_in_group("unit_views"):
		if str(node.get_meta("unit_kind", "")) == "Worker" or not node.has_method("showing_action"):
			continue
		var sprite: Sprite3D = node.call("sprite")
		if sprite != null and sprite.is_visible_in_tree() and bool(node.call("showing_action")):
			_saw_attack_pose = true
			return
