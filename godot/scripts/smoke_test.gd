extends Node

const TEST_VIEWPORT_SIZE := Vector2i(1280, 720)
const BuildingView := preload("res://scripts/building_view.gd")
## Capture-only dust pre-roll: reset the emitter and advance a fixed 0.35 s of
## simulation so every capture lands mid fade cycle with visible puffs,
## independent of refresh rate or slow-renderer frame clipping.
const STAGED_DUST_PREROLL_SECONDS := 0.35
## Fixed only inside the capture probe, so live building dust keeps its
## per-instance random seed.
const STAGED_DUST_SEED := 1206

## Stable id for the fog-scouting leg (an interior expansion salvage used
## by the research-panel overlap probes); positions are read off the live
## view at run time, never copied from the fixture into GDScript.
const EXPANSION_SALVAGE_ID := 14
## Exterior Scrap deposit the scout leg targets — outside the explored
## walled city and its ring vision band, so it starts Unexplored.
const EXTERIOR_SALVAGE_ID := 23

## HPA-1350 framing contracts on the authored scene, never on copied fixture
## coordinates: the authored opening is 27.0 and the legacy coverage legs run
## at the recorded 54.0 wide baseline reached by real wheel input, while the
## prior 72.0 wide probe stays reachable.
const INITIAL_CAMERA_SIZE := 27.0   # authored default — the initial framing contract only
const PRIOR_CAMERA_SIZE := 72.0

const HudHelpers := preload("res://scripts/hud_helpers.gd")
const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const StoryIntro := preload("res://scripts/story_intro.gd")
## RejectReason discriminant values (declaration order in
## crates/grus-sim/src/commands.rs); the bridge reports "no rejection" as -1.
const REJECT_UNREACHABLE := 3
const REJECT_NOT_COMBATANT := 14

class RetryBuildingView extends "res://scripts/building_view.gd":
	var failed_once := false

	func _attach_model() -> bool:
		if not failed_once:
			failed_once = true
			return false
		return super._attach_model()

class ShapeProbeView extends Node3D:
	var wall_shape := "horizontal"

	func set_wall_shape(shape: String) -> void:
		wall_shape = shape

## Smoke-wide remaining-time budget, armed in _ready (one frame before
## _run). On CI the job kills this scene at 180 s (.github/workflows/ci.yml),
## so the envelope there is 170 s — every bounded wait derives from this ONE
## deadline and the smoke's own diagnostics fire before the external kill,
## with ~10 s of the job timeout left for diagnostics/quit.
## Off CI the host may run far slower than the CI budget (this aarch64
## host is ~4-5x), so the envelope stays generous (600 s); waits share it as
## remaining wall-clock either way.
var _smoke_deadline_msec := 0

func _ready() -> void:
	_smoke_deadline_msec = Time.get_ticks_msec() \
		+ (170000 if OS.has_environment("CI") else 600000)
	call_deferred("_run")

func _fail(message: String) -> void:
	push_error(message)
	get_tree().quit(1)

## Focused unit check of the §6 Wall/Gate neighbour shape rule: straight
## E/W and N/S runs, corner, T-junction, lone wall, and E/W and N/S Gates.
func _wall_shape_rule_error() -> String:
	var controller := load("res://scripts/battlefield_controller.gd")
	var cases: Array[Dictionary] = [
		{"label": "straight E/W run", "kind": "Wall", "cell": Vector2i(0, 0),
			"cells": {Vector2i(-1, 0): "Wall", Vector2i(0, 0): "Wall", Vector2i(1, 0): "Wall"},
			"expected": "horizontal"},
		{"label": "straight N/S run", "kind": "Wall", "cell": Vector2i(0, 0),
			"cells": {Vector2i(0, -1): "Wall", Vector2i(0, 0): "Wall", Vector2i(0, 1): "Wall"},
			"expected": "vertical"},
		{"label": "corner", "kind": "Wall", "cell": Vector2i(0, 0),
			"cells": {Vector2i(0, 0): "Wall", Vector2i(1, 0): "Wall", Vector2i(0, -1): "Wall"},
			"expected": "corner"},
		{"label": "T-junction", "kind": "Wall", "cell": Vector2i(0, 0),
			"cells": {Vector2i(0, 0): "Wall", Vector2i(-1, 0): "Wall", Vector2i(1, 0): "Wall", Vector2i(0, -1): "Wall"},
			"expected": "corner"},
		{"label": "lone wall", "kind": "Wall", "cell": Vector2i(0, 0),
			"cells": {Vector2i(0, 0): "Wall"}, "expected": "corner"},
		{"label": "E/W gate", "kind": "Gate", "cell": Vector2i(0, 0),
			"cells": {Vector2i(-1, 0): "Wall", Vector2i(0, 0): "Gate", Vector2i(1, 0): "Wall"},
			"expected": "horizontal"},
		{"label": "N/S gate", "kind": "Gate", "cell": Vector2i(0, 0),
			"cells": {Vector2i(0, -1): "Wall", Vector2i(0, 0): "Gate", Vector2i(0, 1): "Wall"},
			"expected": "vertical"},
	]
	for case in cases:
		var cell: Vector2i = case["cell"]
		var cells: Dictionary = case["cells"]
		var actual: String = controller.wall_shape_for(str(case["kind"]), cell, cells)
		if actual != str(case["expected"]):
			return "%s shape rule returned %s, expected %s" % [
				str(case["label"]), actual, str(case["expected"])]
	if BuildingView.painted_texture_path("Gate", "corner") != BuildingView.painted_texture_path("Gate", "horizontal"):
		return "an unsupported Gate shape must resolve to the horizontal painted sheet"
	return ""

## Regression probe for the transform/metadata race: two Wall views indexed
## while still at the origin must have their shapes recomputed once their real
## neighbouring positions land, even though their count and instance ids did
## not change.
func _structure_signature_position_error(controller: Node3D) -> String:
	var first := ShapeProbeView.new()
	var second := ShapeProbeView.new()
	var probes: Array[ShapeProbeView] = [first, second]
	for index in range(probes.size()):
		var probe := probes[index]
		probe.name = "ShapeProbe%d" % index
		probe.set_meta("building_id", 9001 + index)
		probe.set_meta("building_kind", "Wall")
		add_child(probe)
		probe.add_to_group("building_views")
	controller.call("_index_views")
	first.global_position = Vector3(0.5, 0.0, 0.5)
	second.global_position = Vector3(1.5, 0.0, 0.5)
	controller.call("_index_views")
	var error := ""
	if first.wall_shape != "horizontal" or second.wall_shape != "horizontal":
		error = "Wall shapes did not follow late view transforms: first=%s second=%s" % [
			first.wall_shape, second.wall_shape]
	for probe in probes:
		probe.free()
	controller.call("_index_views")
	return error

## Restart check: the reseeded ring's live Wall/Gate views must again carry
## the shapes the neighbour rule assigns, with vertical Walls and corners.
func _ring_shape_error() -> String:
	var controller := load("res://scripts/battlefield_controller.gd")
	var structures := {}
	var views := {}
	for node in get_tree().get_nodes_in_group("building_views"):
		var kind := str(node.get_meta("building_kind", ""))
		if kind != "Wall" and kind != "Gate":
			continue
		var view := node as Node3D
		if view == null:
			continue
		var cell := Vector2i(int(view.global_position.x), int(view.global_position.z))
		structures[cell] = kind
		views[cell] = view
	if structures.size() != SmokeHelpers.survival_building_count() - 1:
		return "ring Wall/Gate view count %d != %d" % [
			structures.size(), SmokeHelpers.survival_building_count() - 1]
	var vertical_walls := 0
	var corners := 0
	for cell in structures:
		var kind := str(structures[cell])
		var view: Node3D = views[cell]
		var expected: String = controller.wall_shape_for(kind, cell, structures)
		var actual := str(view.get("wall_shape"))
		if actual != expected:
			return "%s at %s has shape %s, expected %s" % [
				kind, str(cell), actual, expected]
		if kind == "Wall" and actual == "vertical":
			vertical_walls += 1
		if actual == "corner":
			corners += 1
	if vertical_walls == 0 or corners == 0:
		return "ring shapes missing: vertical_walls=%d corners=%d" % [vertical_walls, corners]
	return ""

## The pinned RichTextLabel parser turns each cue's `alt="..."` into the
## ROLE_IMAGE accessibility name; the shared checker reads the exact BBCode
## the engine parses. Covers every image tag, not only the four expected cues.
func _controls_cue_alt_error(controls: RichTextLabel, expected: Dictionary) -> String:
	return SmokeHelpers.inline_image_alt_error(controls, expected, "ControlsLabel")

## HPA-1350 shortcut badges: scene-authored Q/E/Esc labels on the order
## tiles. Checks content, pointer pass-through configuration, visibility and
## geometry against the 60x60 tile and the bottom ActionLabel in whatever
## HUD state the journey currently shows. Returns "" or an explicit error.
func _shortcut_badge_error(order_buttons: Dictionary) -> String:
	var key_hints := HudHelpers.physical_key_hints()
	for spec in [["AttackMoveButton", str(key_hints["q"])], ["StopButton", str(key_hints["e"])], ["CancelButton", "Esc"]]:
		var button: Button = order_buttons[spec[0]]
		var badge := button.get_node_or_null("ShortcutBadge") as Label
		if badge == null:
			return "%s is missing its scene-authored ShortcutBadge label" % spec[0]
		if badge.text != spec[1]:
			return "%s badge must read '%s': '%s'" % [spec[0], spec[1], badge.text]
		if badge.mouse_filter != Control.MOUSE_FILTER_IGNORE:
			return "%s badge must not intercept the pointer" % spec[0]
		if not badge.is_visible_in_tree():
			return "%s badge is not visible in the tree" % spec[0]
		var button_rect := button.get_global_rect()
		if not button_rect.encloses(badge.get_global_rect()):
			return "%s badge escapes its tile: badge=%s tile=%s" % [
				spec[0], badge.get_global_rect(), button_rect]
		if not button_rect.encloses(badge.get_global_rect().grow(2.0)):
			return "%s badge sits closer than 2 px to its tile edge: badge+2px=%s tile=%s" % [
				spec[0], badge.get_global_rect().grow(2.0), button_rect]
		var badge_rect := badge.get_global_rect()
		# Board A: the badge hugs the tile's top-right corner (authored insets are
		# 3 px from the right edge and 3 px from the top edge), so it can never
		# drift over the centred icon glyph.
		var right_inset := button_rect.end.x - badge_rect.end.x
		var top_inset := badge_rect.position.y - button_rect.position.y
		if right_inset < 0.0 or right_inset > 4.0 or top_inset < 0.0 or top_inset > 4.0:
			return "%s's shortcut badge left the top-right corner: right_inset=%.1f top_inset=%.1f badge=%s button=%s" % [
				spec[0], right_inset, top_inset, badge_rect, button_rect]
		var action := button.get_node_or_null("ActionLabel") as Label
		if action != null and badge.get_global_rect().intersects(action.get_global_rect()):
			return "%s badge overlaps its ActionLabel: badge=%s label=%s" % [
				spec[0], badge.get_global_rect(), action.get_global_rect()]
	return ""

func _modifier_event(keycode: int, pressed: bool) -> void:
	var event := InputEventKey.new()
	event.keycode = keycode
	event.pressed = pressed
	Input.parse_input_event(event)

func _mouse_click(position: Vector2, button: int, shift_pressed := false) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = position
	press.pressed = true
	press.shift_pressed = shift_pressed
	Input.parse_input_event(press)

	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = position
	release.pressed = false
	release.shift_pressed = shift_pressed
	Input.parse_input_event(release)

## A synchronous Window->Viewport click: buffered parse_input_event can lag a
## moving worker's feet by one rendered frame during batch crew staging. The
## caller still asserts the resulting selection.
func _push_sync_mouse_click(position: Vector2, button: int, shift_pressed := false) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = position
	press.pressed = true
	press.shift_pressed = shift_pressed
	get_tree().root.push_input(press)

	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = position
	release.pressed = false
	release.shift_pressed = shift_pressed
	get_tree().root.push_input(release)

func _mouse_drag(start: Vector2, finish: Vector2, button: int) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = start
	press.pressed = true
	Input.parse_input_event(press)

	var motion := InputEventMouseMotion.new()
	motion.position = finish
	motion.relative = finish - start
	if button == MOUSE_BUTTON_LEFT:
		motion.button_mask = MOUSE_BUTTON_MASK_LEFT
	elif button == MOUSE_BUTTON_MIDDLE:
		motion.button_mask = MOUSE_BUTTON_MASK_MIDDLE
	Input.parse_input_event(motion)

	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = finish
	release.pressed = false
	Input.parse_input_event(release)

func _key_tap(keycode: int, ctrl_pressed := false) -> void:
	var press := InputEventKey.new()
	press.keycode = keycode
	press.physical_keycode = keycode
	press.pressed = true
	press.ctrl_pressed = ctrl_pressed
	Input.parse_input_event(press)

	var release := InputEventKey.new()
	release.keycode = keycode
	release.physical_keycode = keycode
	release.pressed = false
	release.ctrl_pressed = ctrl_pressed
	Input.parse_input_event(release)

## Holds the given PHYSICAL keys (keycode == physical_keycode == the key) for
## `frames` process frames and reports the camera's (x, z) displacement over
## exactly those frames. parse_input_event with only `keycode` set does not
## update the physical-key state the controller's pan polls, so both are
## set. The buffered press flushes before the first counted frame; every key
## is released before the helper returns, whatever the caller asserts.
func _held_pan_displacement(keys: Array, frames: int) -> Vector2:
	var camera := get_node("Main/Camera3D") as Camera3D
	for keycode in keys:
		var press := InputEventKey.new()
		press.keycode = keycode
		press.physical_keycode = keycode
		press.pressed = true
		Input.parse_input_event(press)
	await get_tree().process_frame # press flushed; this frame pans
	var home := Vector2(camera.position.x, camera.position.z)
	for _frame in frames:
		await get_tree().process_frame
	var moved := Vector2(camera.position.x, camera.position.z) - home
	for keycode in keys:
		var release := InputEventKey.new()
		release.keycode = keycode
		release.physical_keycode = keycode
		release.pressed = false
		Input.parse_input_event(release)
	await get_tree().process_frame
	await get_tree().process_frame
	return moved

## A fresh long march for the A/S no-order probes: right-click a HUD-clear
## screen point ~10-14 cells from the worker's authoritative position through
## the real press + 5 px release dispatch, taking the first candidate the sim
## accepts, and wait for the position to actually advance on a still-live
## march (goal set and well short of the goal cell). Returns the fresh task
## snapshot, or an empty Dictionary when no candidate qualified.
func _fresh_march_snapshot(unit_id: int, viewport_size: Vector2) -> Dictionary:
	var before: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
	var origin := Vector2(
		float(before.get("pos_x", 0.0)), float(before.get("pos_y", 0.0)))
	var camera := get_node("Main/Camera3D") as Camera3D
	var hud := get_node("Main/HUD")
	for offset: Vector2 in [Vector2(14.0, 0.0), Vector2(-14.0, 0.0), Vector2(0.0, 14.0), Vector2(0.0, -14.0),
			Vector2(10.0, 10.0), Vector2(-10.0, 10.0), Vector2(10.0, -10.0), Vector2(-10.0, -10.0)]:
		var screen := camera.unproject_position(Vector3(origin.x + offset.x, 0.0, origin.y + offset.y))
		if not Rect2(Vector2.ZERO, viewport_size).has_point(screen):
			continue
		if SmokeHelpers.hud_rects(hud).any(func(rect: Rect2) -> bool: return rect.has_point(screen)):
			continue
		var revision := int(GrusBridge.command_feedback_revision())
		_push_right_press(screen)
		_push_right_release(screen + Vector2(5.0, 0.0))
		var deadline := mini(Time.get_ticks_msec() + 5000, _smoke_deadline_msec)
		while Time.get_ticks_msec() < deadline:
			var now: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
			var now_goal := Vector2i(
				int(now.get("move_goal_x", -1)), int(now.get("move_goal_y", -1)))
			var now_pos := Vector2(
				float(now.get("pos_x", 0.0)), float(now.get("pos_y", 0.0)))
			if int(GrusBridge.command_feedback_revision()) > revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted") \
					and now_pos != origin \
					and now_goal.x >= 0 \
					and Vector2(float(now_goal.x) + 0.5, float(now_goal.y) + 0.5).distance_to(now_pos) > 3.0:
				return now
			await get_tree().physics_frame
	return {}

## Synchronous right-gesture primitives for the HPA-1350 probes: pushed
## events reach _input immediately, so a probe can read controller state
## between press, travel and release the way the gather legs read dispatch
## status between press and release.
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

func _on_map_cell(cell: Vector2i) -> bool:
	var dims := SmokeHelpers.map_dims()
	return cell.x >= 0 and cell.y >= 0 and cell.x < dims.x and cell.y < dims.y

## The floor of a pixel's live ground projection, or (-1, -1) when the ray
## never reaches walkable map terrain.
func _gesture_ground_cell(main: Node, point: Vector2) -> Vector2i:
	var ground: Variant = main.call("_ground_target", point)
	if ground == null:
		return Vector2i(-1, -1)
	var hit := ground as Vector2
	var cell := Vector2i(floori(hit.x), floori(hit.y))
	return cell if _on_map_cell(cell) else Vector2i(-1, -1)

## Whether a pixel is a clean right-gesture target: inside the viewport,
## outside every HUD rect, picking no building, unit or resource, and
## projecting onto a ground cell inside the map that no ruin rect covers.
## The pick and projection checks are the controller's own, so a framing
## change can never leave the probe aiming off-map or at blocked terrain.
func _gesture_point_clear(viewport_size: Vector2, main: Node, point: Vector2) -> bool:
	if not Rect2(Vector2.ZERO, viewport_size).has_point(point):
		return false
	if SmokeHelpers.hud_rects(get_node("Main/HUD")).any(func(rect: Rect2) -> bool: return rect.has_point(point)):
		return false
	if (main.call("_building_at", point, 0) as Node3D) != null:
		return false
	if (main.call("_nearest_view", "unit_views", point, 0) as Node3D) != null:
		return false
	if (main.call("_resource_at", point) as Node3D) != null:
		return false
	var cell := _gesture_ground_cell(main, point)
	if cell.x < 0:
		return false
	var ruin_rects: PackedInt32Array = GrusBridge.obstacle_rects()
	for i in range(0, ruin_rects.size(), 4):
		if cell.x >= ruin_rects[i] and cell.x <= ruin_rects[i + 2] \
				and cell.y >= ruin_rects[i + 1] and cell.y <= ruin_rects[i + 3]:
			return false
	return true

## A right-gesture probe point anchored on the live battlefield: expanding
## 3 px rings around every visible team-1 unit view's projection, so the
## candidate set follows real entities instead of a fixed sampling grid (a
## fixed stride can alias one fractional cell phase and hide every
## distinct-cell pair). A candidate is clean when the controller's own
## pick/projection checks pass AND the ground point keeps an 8 px
## default_view_clearance from the HUD and viewport edges — SmokeHelpers'
## live-rect measurement is the authority, never a copied rect table. Rings
## expand until one lies wholly outside the viewport (radius past the
## anchor's farthest viewport corner) — no arbitrary pixel cap can hide a
## clean pair — only the in-viewport index ranges of each ring's perimeter
## are enumerated, never the interior, and the first clean candidate
## returns, so the common case still stops within a few rings. With `partner_offset`,
## the partner pixel must be equally clean; with `distinct_cells`, the two
## must floor to different cells so a dispatch aimed at either one is
## observably distinguishable. Vector2.INF when the visible frame offers
## none.
func _gesture_ground_point(viewport_size: Vector2, main: Node,
		partner_offset := Vector2.ZERO, distinct_cells := false) -> Vector2:
	var camera := main.get("camera") as Camera3D
	var hud := get_node("Main/HUD")
	for unit_view in get_tree().get_nodes_in_group("unit_views"):
		var view := unit_view as Node3D
		if view == null or not view.is_visible_in_tree() \
				or int(view.get_meta("team_id", -1)) != 1:
			continue
		var anchor := camera.unproject_position(view.global_position)
		# Bound the rings by the viewport, not a pixel cap: radius_max is the
		# first 3 px multiple past the anchor's farthest corner, the first ring
		# lying wholly outside the view.
		var corner_reach := 0.0
		for corner in [Vector2.ZERO, Vector2(viewport_size.x, 0.0),
				Vector2(0.0, viewport_size.y), viewport_size]:
			corner_reach = maxf(corner_reach, anchor.distance_to(corner))
		var radius_max := (floori(corner_reach / 3.0) + 1) * 3
		# Grid indices of the anchor's 3 px lattice that fall inside the
		# viewport (Rect2.has_point keeps the top/left edges and excludes the
		# bottom/right ones). Clipping the index ranges before enumerating
		# keeps an off-screen anchor from paying for pixels it cannot use.
		var k_min := ceili(-anchor.x / 3.0)
		var k_max := floori((viewport_size.x - anchor.x) / 3.0)
		if anchor.x + 3.0 * k_max >= viewport_size.x:
			k_max -= 1
		var j_min := ceili(-anchor.y / 3.0)
		var j_max := floori((viewport_size.y - anchor.y) / 3.0)
		if anchor.y + 3.0 * j_max >= viewport_size.y:
			j_max -= 1
		for n in range(1, int(radius_max / 3) + 1):
			# Same visiting order as the original dx-major square scan: the
			# left column, then each interior column's top and bottom pixel,
			# then the right column — perimeter only, never the interior.
			var ring: Array[Vector2i] = []
			for k in range(maxi(-n, k_min), mini(n, k_max) + 1):
				if absi(k) == n:
					for j in range(maxi(-n, j_min), mini(n, j_max) + 1):
						ring.append(Vector2i(k, j))
				else:
					if -n >= j_min and -n <= j_max:
						ring.append(Vector2i(k, -n))
					if n >= j_min and n <= j_max:
						ring.append(Vector2i(k, n))
			for ij in ring:
				var point := anchor + Vector2(3.0 * ij.x, 3.0 * ij.y)
				# Float-safety net for lattice points that land on the
				# excluded right/bottom edge after rounding.
				if not Rect2(Vector2.ZERO, viewport_size).has_point(point):
					continue
				if not _gesture_point_clear(viewport_size, main, point):
					continue
				if not _gesture_hud_clearance_ok(main, camera, hud, point):
					continue
				if partner_offset != Vector2.ZERO \
						and (not _gesture_point_clear(viewport_size, main, point + partner_offset)
							or not _gesture_hud_clearance_ok(main, camera, hud, point + partner_offset)):
					continue
				if distinct_cells and _gesture_ground_cell(main, point) \
						== _gesture_ground_cell(main, point + partner_offset):
					continue
				return point
	return Vector2.INF

## The ground point under a candidate pixel must sit 8 px clear of every
## visible clickable HUD surface and the viewport edges, per SmokeHelpers'
## per-axis distance — "not under a rect" alone misses near-misses.
func _gesture_hud_clearance_ok(main: Node, camera: Camera3D, hud: Node, point: Vector2) -> bool:
	var ground: Variant = main.call("_ground_target", point)
	if ground == null:
		return false
	var ground_v := ground as Vector2
	return SmokeHelpers.default_view_clearance(camera, hud,
			Vector3(ground_v.x, 0.0, ground_v.y)) >= 8.0

func _find_unit(units: Array[Node], id: int) -> Node3D:
	for unit in units:
		if int(unit.get_meta("unit_id", -1)) == id:
			return unit as Node3D
	return null

func _ring(unit: Node3D) -> MeshInstance3D:
	return unit.get_node("SelectionRing") as MeshInstance3D

## The minimap draws the W×H world bitmap across its scaled control rect;
## tests convert a world cell into the real click point through the same
## normalized mapping a player clicking the visible map would use.
func _minimap_click_point(minimap: Control, cell: Vector2) -> Vector2:
	return minimap.call("cell_to_global", cell)

## A worker click point is physically usable only when it is inside the
## viewport, outside every HUD mouse-stop surface, and the controller's real
## pick path resolves that exact pixel back to the same view.
func _unit_pick_preflight(camera: Camera3D, controller: Node, candidate: Node3D) -> Dictionary:
	var point := camera.unproject_position(candidate.global_position)
	var building_hit: Dictionary = controller.call("_building_hit_at", point, 0)
	var pick: Dictionary = controller.call("_unit_pick_view", point, 1, building_hit)
	var in_viewport := Rect2(Vector2.ZERO,
		get_viewport().get_visible_rect().size).has_point(point)
	var under_hud := SmokeHelpers.hud_rects(get_node("Main/HUD")).any(
		func(rect: Rect2) -> bool: return rect.has_point(point))
	# Proven occlusion only: the same _building_beats_unit arbitration the
	# pick path applies must name a real building hit in front of this
	# candidate's body — anything else (off-view, HUD, wrong pick, sprite
	# miss) is a picking problem, not a world state to stage around.
	var ray_origin := camera.project_ray_origin(point)
	var ray_direction := camera.project_ray_normal(point)
	var occluded := bool(controller.call("_building_beats_unit",
		building_hit, candidate, ray_origin, ray_direction))
	return {
		"point": point,
		"pick": pick,
		"in_viewport": in_viewport,
		"under_hud": under_hud,
		"occluded": occluded,
		"pickable": (pick.get("view") as Node3D) == candidate and in_viewport and not under_hud,
	}

## A batch-resume crew click must name a physically pickable worker: recenter
## the minimap on each candidate through the same real path a player uses,
## then accept it only when its projected point is in the viewport, outside
## the HUD and the real pick path resolves it to itself. Does not change the
## selection. `allow_staging` false makes an occluded candidate fail instead
## of box-selecting — required once a selection exists that staging would
## wipe. Returns {"view", "point", "unit_id", "report"}; view is null
## when no candidate qualifies.
func _pick_verified_batch_worker(camera: Camera3D, controller: Node,
		minimap: Control, candidate_ids: Array[int], skip_id: int,
		deadline_msec: int, allow_staging := true) -> Dictionary:
	var report := PackedStringArray()
	# Shared CI budget: the caller hands both crew picks ONE deadline — the
	# smoke's CI timeout is 180 s, so candidate scans, stillness waits and
	# relocation staging across both calls share the bound and a
	# pathological crew fails loudly inside it.
	var pick_deadline := deadline_msec
	for unit_id in candidate_ids:
		if unit_id == skip_id:
			continue
		if Time.get_ticks_msec() > pick_deadline:
			report.append("pick budget exhausted before id=%d" % unit_id)
			break
		var candidate := _unit_view(unit_id)
		if candidate == null:
			continue
		# Round 0 judges the worker where the journey left it; round 1 runs
		# only after a relocation staging put it on open ground.
		for round_i in range(2):
			# A marching worker's projection is stale the moment the recenter
			# lands, and a gather cycle keeps alternating still and carry legs:
			# require a live snapshot with no move order AND an unchanged
			# authoritative position across three physics ticks before judging
			# pickability, bounded so a permanently busy crew fails loudly.
			var stable := false
			var last_pos := Vector2(INF, INF)
			var stable_ticks := 0
			var still_deadline := mini(Time.get_ticks_msec() + 12000, pick_deadline)
			while Time.get_ticks_msec() < still_deadline:
				var task: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
				var pos := Vector2(float(task.get("pos_x", 0.0)), float(task.get("pos_y", 0.0)))
				if int(task.get("move_goal_x", -1)) < 0 and pos == last_pos:
					stable_ticks += 1
					if stable_ticks >= 3:
						stable = true
						break
				else:
					stable_ticks = 0
				last_pos = pos
				await get_tree().physics_frame
			if not stable:
				report.append("id=%d never stood still for the pick" % unit_id)
				break
			# One recenter can still land between the still sample and the
			# preflight; retry the real path a few times before rejecting.
			var proven_occluded := false
			for _attempt in range(3):
				SmokeHelpers.push_mouse_click(get_tree(),
					_minimap_click_point(minimap,
						Vector2(candidate.global_position.x, candidate.global_position.z)),
					MOUSE_BUTTON_LEFT)
				await get_tree().process_frame
				await get_tree().process_frame
				var preflight := _unit_pick_preflight(camera, controller, candidate)
				var point: Vector2 = preflight.get("point")
				var pick: Dictionary = preflight.get("pick")
				var in_viewport := bool(preflight.get("in_viewport", false))
				var under_hud := bool(preflight.get("under_hud", true))
				var pick_view: Node3D = pick.get("view")
				var pick_id := int(pick_view.get_meta("unit_id", -1)) if pick_view != null else -1
				report.append("id=%d pos=%s point=%s pick_id=%d in_vp=%s hud=%s occl=%s" % [
					unit_id, str(candidate.global_position), str(point), pick_id,
					in_viewport, under_hud, str(preflight.get("occluded", false))])
				if bool(preflight.get("occluded", false)):
					proven_occluded = true
				if bool(preflight.get("pickable", false)):
					return {"view": candidate, "point": point, "unit_id": unit_id,
						"report": "; ".join(report)}
			# Relocation staging is only legitimate when the preflight proved
			# a real building sits in front of the worker on the pick ray —
			# and even then it must go through real input: box-select ignores
			# pick occlusion (it tests the authoritative feet projection), so
			# a worker a player could box-select and order gets staged the
			# same way. Anything the real path cannot select or move fails
			# loudly — it is genuinely unselectable, not a staging problem.
			if round_i == 0:
				if not allow_staging:
					report.append("id=%d occluded and this pass does not stage" % unit_id)
					break
				if not proven_occluded:
					report.append("id=%d unpickable without proven building occlusion" % unit_id)
					break
				if not await _stage_worker_via_real_input(unit_id, camera, controller,
						pick_deadline):
					report.append("id=%d could not be staged through real input" % unit_id)
					break
	return {"view": null, "point": Vector2.ZERO, "unit_id": -1,
		"report": "; ".join(report)}

## Staging for a batch-resume candidate the city has boxed in — entirely
## through real input, never the bridge: a left-drag box around the worker's
## feet projection selects it even while a building occludes the pick ray
## (`_select_box` tests the authoritative position, not the silhouette),
## then a real right-click on open ground issues the move order a player
## would give. Returns true once a move order is live for the unit; false
## means even real input cannot select or move it — genuinely unselectable.
func _stage_worker_via_real_input(unit_id: int, camera: Camera3D, controller: Node,
		deadline_msec: int) -> bool:
	var view := _unit_view(unit_id)
	if view == null:
		return false
	var feet := camera.unproject_position(view.global_position)
	if not Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size).has_point(feet):
		return false
	# Box-select: press-drag-release a small rect centred on the feet point.
	# _select_box replaces the selection with every friendly unit whose
	# projected position lands inside — occlusion cannot hide a worker here.
	# The 16px box stays well under a unit spacing on screen while the ~23px
	# drag clears DRAG_THRESHOLD, so neighbours are not dragged along.
	_mouse_drag(feet - Vector2(8.0, 8.0), feet + Vector2(8.0, 8.0), MOUSE_BUTTON_LEFT)
	for _frame in 3:
		await get_tree().process_frame
	# Exactly the intended selection: a box that also caught neighbours
	# would move them too, so extras fail the staging rather than silently
	# widening the order.
	var selected: Array = controller.get("selected_ids")
	if selected.size() != 1 or int(selected[0]) != unit_id:
		return false
	# Real right-click move: try open cells on a ring around the worker until
	# the sim accepts one. The verdict publishes at the next fixed step, so a
	# rejected destination ("Destination unreachable", "Can't do that",
	# "Command: 0 accepted", ...) fails the offset in ~3 ticks — prompt, not
	# a seconds-long poll. Every candidate must scan as entity-free ground —
	# a resource/site/enemy under the point would issue Gather/Resume/attack
	# instead of the Move this staging exists to deliver.
	var home := view.global_position
	for offset in [Vector2(4.0, 0.0), Vector2(-4.0, 0.0), Vector2(0.0, 4.0), Vector2(0.0, -4.0),
			Vector2(4.0, 4.0), Vector2(-4.0, -4.0), Vector2(4.0, -4.0), Vector2(-4.0, 4.0),
			Vector2(7.0, 0.0), Vector2(-7.0, 0.0), Vector2(0.0, 7.0), Vector2(0.0, -7.0)]:
		if Time.get_ticks_msec() > deadline_msec:
			return false
		var target := Vector3(home.x + offset.x, 0.0, home.z + offset.y)
		var point := camera.unproject_position(target)
		if not Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size).has_point(point):
			continue
		var under_hud := SmokeHelpers.hud_rects(get_node("Main/HUD")).any(
			func(rect: Rect2) -> bool: return rect.has_point(point))
		if under_hud:
			continue
		var scan: Dictionary = controller.call("_scan_context_click", point)
		if int(scan.get("resource_id", -1)) > 0 or int(scan.get("site_id", -1)) > 0 \
				or int(scan.get("enemy_id", -1)) > 0:
			continue
		var revision := int(GrusBridge.command_feedback_revision())
		var tick0 := int(GrusBridge.sim_tick())
		_push_sync_mouse_click(point, MOUSE_BUTTON_RIGHT)
		# The nested tick wait shares the pick deadline — it must not overrun
		# the budget the caller already committed.
		if not await _wait_sim_ticks(tick0, 3,
				minf(5.0, maxf(0.2, _budget_left_s(deadline_msec)))):
			continue
		# A matching move goal alone is not proof this click issued Move —
		# the sim must publish a NEW positive verdict for exactly our one
		# selected worker. Only the bare "Command accepted for 1 unit(s)"
		# proves a clean one-unit acceptance: the bridge emits the counted
		# "Command: 1 accepted, ..." form solely when rejected_units is
		# non-empty, so it can never certify an uncontaminated order here.
		# A missing revision bump, a rejection, or acceptance of a different
		# unit count fails the offset before the goal is even consulted.
		var verdict_ok := false
		if int(GrusBridge.command_feedback_revision()) > revision:
			var feedback := str(GrusBridge.command_feedback())
			verdict_ok = feedback == "Command accepted for 1 unit(s)"
		if not verdict_ok:
			continue
		var want_cell := Vector2i(floori(target.x), floori(target.z))
		var order_deadline := mini(Time.get_ticks_msec() + 2000, deadline_msec)
		while Time.get_ticks_msec() < order_deadline:
			var task: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
			var goal := Vector2i(int(task.get("move_goal_x", -1)), int(task.get("move_goal_y", -1)))
			# The accepted goal must name the clicked cell (or its immediate
			# walkable neighbour for edge snapping) — any other live order is
			# not the move this staging ordered.
			if goal.x >= 0 and maxi(absi(goal.x - want_cell.x), absi(goal.y - want_cell.y)) <= 1:
				return true
			await get_tree().physics_frame
	return false

## Real-input deselection for the batch clicks: a left-click on verified-
## empty ground runs the controller's own pick path to its clear branch, so
## a staging box-select's leftover selection cannot make a later single-
## click assertion pass vacuously. Every candidate must sit inside the
## viewport, outside HUD mouse-stops, and resolve to no friendly unit or
## building pick — the same arbitration _select_at applies. Returns true
## once selected_ids is empty AND no building stays selected; false when
## no candidate qualifies or a click fails to clear (the caller fails
## loudly — a verified-empty click that selects nothing cannot leave a
## selection behind unless input routing itself broke).
func _deselect_through_real_input(controller: Node, deadline_msec: int) -> bool:
	var viewport_size := get_viewport().get_visible_rect().size
	var hud := get_node("Main/HUD")
	for fx in [0.06, 0.5, 0.94]:
		for fy in [0.06, 0.5, 0.94]:
			if Time.get_ticks_msec() > deadline_msec:
				return false
			var point := Vector2(fx, fy) * viewport_size
			if SmokeHelpers.hud_rects(hud).any(
					func(rect: Rect2) -> bool: return rect.has_point(point)):
				continue
			var building_hit: Dictionary = controller.call("_building_hit_at", point, 0)
			var pick: Dictionary = controller.call("_unit_pick_view", point, 1, building_hit)
			if pick.get("view") != null:
				continue
			if controller.call("_select_building_from_hit", point, building_hit, 1) != null:
				continue
			_push_sync_mouse_click(point, MOUSE_BUTTON_LEFT)
			var clear_deadline := mini(Time.get_ticks_msec() + 1500, deadline_msec)
			while Time.get_ticks_msec() < clear_deadline:
				if (controller.get("selected_ids") as Array).is_empty() \
						and int(controller.get("selected_building_id")) == -1:
					return true
				await get_tree().process_frame
	return false

## A Shift-click result is a set, not click order: the controller rebuilds
## selected_ids in live-view order, so a correct [second, first] click can
## come back [first, second]. Require exactly two distinct selected ids, both
## crew members and nothing else.
func _selected_crew_matches(selected_ids: Array, crew: Array[int]) -> bool:
	if crew.size() != 2 or crew[0] == crew[1] or selected_ids.size() != 2:
		return false
	if selected_ids[0] == selected_ids[1]:
		return false
	return selected_ids.has(crew[0]) and selected_ids.has(crew[1])

func _art_bounds(root: Node3D) -> AABB:
	var bounds := AABB()
	var first := true
	for node in root.find_children("*", "MeshInstance3D", true, false):
		var mesh := node as MeshInstance3D
		var local_bounds: AABB = root.global_transform.affine_inverse() * mesh.global_transform * mesh.get_aabb()
		bounds = local_bounds if first else bounds.merge(local_bounds)
		first = false
	return bounds

## Projected screen-space rectangle of a world-space AABB's eight corners.
func _projected_world_aabb(camera: Camera3D, bounds: AABB) -> Rect2:
	var rect := Rect2()
	var first := true
	for x in [bounds.position.x, bounds.end.x]:
		for y in [bounds.position.y, bounds.end.y]:
			for z in [bounds.position.z, bounds.end.z]:
				var point := camera.unproject_position(Vector3(float(x), float(y), float(z)))
				if first:
					rect = Rect2(point, Vector2.ZERO)
					first = false
				else:
					rect = rect.expand(point)
	return rect

## The view-local point of the highest visible rendered art top, using the
## same opaque-pixel measurement and rendered-art predicate as BuildingView's
## bar seating. Vector3.INF when the view exposes no art.
func _view_art_top_local(view: Node3D) -> Vector3:
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return Vector3.INF
	var view_script: Script = view.get_script()
	var best := Vector3.INF
	for node in model.find_children("*", "Sprite3D", true, false):
		var sprite := node as Sprite3D
		if sprite == null or sprite.texture == null or not view_script.art_rendered(sprite, model):
			continue
		var top: Vector2 = view_script.opaque_top_pixels(sprite.texture)
		if top == Vector2.INF:
			continue
		if sprite.region_enabled:
			top = Vector2(top.x, maxf(sprite.region_rect.position.y, top.y))
		var seat_local: Vector3 = view.global_transform.affine_inverse() \
				* (sprite.global_transform * view_script.sprite_local_from_pixel(sprite, top))
		if best == Vector3.INF or seat_local.y > best.y:
			best = seat_local
	return best

## Projected half-height of a bar box along camera-up: live world-space half
## extents account for the view root's footprint Z scale.
func _bar_half_up(bar: MeshInstance3D, pitch: float) -> float:
	if bar == null or bar.mesh == null:
		return 0.0
	var half := bar.get_aabb().size * 0.5
	var bar_scale := bar.global_transform.basis.get_scale()
	return half.y * absf(bar_scale.y) * cos(pitch) \
			+ half.z * absf(bar_scale.z) * sin(pitch)

## Independent check of BuildingView's unfinished camera-up bar stack: both
## bars sit along camera-up above `art_top_local` with their projected
## half-up spacing, the progress bar visible.
func _unfinished_bar_seat_error(view: Node3D, art_top_local: Vector3, kind: String) -> String:
	var progress_bar := view.get_node_or_null("BuildProgressBar") as Node3D
	var back := view.get_node_or_null("BuildProgressBar/Back") as MeshInstance3D
	var health_bar := view.get_node_or_null("HealthBar") as MeshInstance3D
	if progress_bar == null or back == null or health_bar == null:
		return "%s unfinished bar stack nodes are missing" % kind
	if not progress_bar.visible:
		return "%s unfinished view hid its BuildProgressBar" % kind
	var constants: Dictionary = (view.get_script() as Script).get_script_constant_map()
	var art_gap := float(constants.get("BAR_ART_GAP", -1.0))
	var stack_gap := float(constants.get("BAR_STACK_GAP", -1.0))
	if art_gap <= 0.0 or stack_gap <= 0.0:
		return "%s bar gaps are missing or non-positive: %s/%s" % [kind, art_gap, stack_gap]
	var cam := get_viewport().get_camera_3d()
	if cam == null:
		return "%s staged probe has no active camera" % kind
	var pitch := deg_to_rad(clampf(rad_to_deg(atan2(cam.global_basis.z.y, cam.global_basis.z.z)), 0.0, 90.0))
	var up_world := Vector3(0.0, cos(pitch), -sin(pitch))
	var local_up: Vector3 = view.global_transform.affine_inverse().basis * up_world
	var progress_half_up := _bar_half_up(back, pitch)
	var health_half_up := _bar_half_up(health_bar, pitch)
	var expected_progress := art_top_local + local_up * (progress_half_up + art_gap)
	var expected_health := expected_progress + local_up * (progress_half_up + health_half_up + stack_gap)
	if not progress_bar.position.is_equal_approx(expected_progress):
		return "%s BuildProgressBar seat %s != camera-up stack %s above art top %s" % [
			kind, str(progress_bar.position), str(expected_progress), str(art_top_local)]
	if not health_bar.position.is_equal_approx(expected_health):
		return "%s HealthBar seat %s != camera-up stack %s above BuildProgressBar %s" % [
			kind, str(health_bar.position), str(expected_health), str(progress_bar.position)]
	return ""

## Damaged mid-build site: the live world-space AABBs of BuildProgressBar and
## HealthBar must project to disjoint screen-space rectangles, both strictly
## above the projected art top.
func _damaged_bar_stack_error(camera: Camera3D, view: Node3D, kind: String) -> String:
	var progress_bar := view.get_node_or_null("BuildProgressBar") as Node3D
	var back := view.get_node_or_null("BuildProgressBar/Back") as MeshInstance3D
	var fill := view.get_node_or_null("BuildProgressBar/Fill") as MeshInstance3D
	var health_bar := view.get_node_or_null("HealthBar") as MeshInstance3D
	if progress_bar == null or back == null or fill == null or health_bar == null:
		return "%s damaged-site bar nodes are missing" % kind
	if not progress_bar.visible or not back.is_visible_in_tree():
		return "%s damaged mid-build site hid its BuildProgressBar" % kind
	if not health_bar.visible:
		return "%s damaged mid-build site hid its HealthBar" % kind
	var art_top_local := _view_art_top_local(view)
	if art_top_local == Vector3.INF:
		return "%s damaged mid-build site exposes no rendered art top" % kind
	var art_top_screen := camera.unproject_position(view.global_transform * art_top_local)
	var progress_rect := _projected_world_aabb(camera, back.global_transform * back.get_aabb())
	if fill.is_visible_in_tree():
		progress_rect = progress_rect.merge(
			_projected_world_aabb(camera, fill.global_transform * fill.get_aabb()))
	var health_rect := _projected_world_aabb(camera, health_bar.global_transform * health_bar.get_aabb())
	if progress_rect.intersects(health_rect):
		return "%s damaged mid-build bars overlap on screen: progress=%s health=%s" % [
			kind, str(progress_rect), str(health_rect)]
	if progress_rect.end.y >= art_top_screen.y:
		return "%s BuildProgressBar rect %s is not strictly above the projected art top y=%.2f" % [
			kind, str(progress_rect), art_top_screen.y]
	if health_rect.end.y >= art_top_screen.y:
		return "%s HealthBar rect %s is not strictly above the projected art top y=%.2f" % [
			kind, str(health_rect), art_top_screen.y]
	return ""

## World-space bounds of a staged view's rendered art and bars for the opt-in
## capture framing check.
func _staged_view_bounds(view: Node3D) -> AABB:
	var bounds := AABB()
	var first := true
	for group_name in ["Model", "BuildProgressBar"]:
		var root := view.get_node_or_null(group_name) as Node3D
		if root == null:
			continue
		for node in root.find_children("*", "GeometryInstance3D", true, false):
			var geom := node as GeometryInstance3D
			if geom == null or not geom.is_visible_in_tree():
				continue
			var world_bounds: AABB = geom.global_transform * geom.get_aabb()
			bounds = world_bounds if first else bounds.merge(world_bounds)
			first = false
	var health := view.get_node_or_null("HealthBar") as MeshInstance3D
	if health != null and health.is_visible_in_tree():
		var health_bounds: AABB = health.global_transform * health.get_aabb()
		bounds = health_bounds if first else bounds.merge(health_bounds)
		first = false
	return bounds

## Verified on-screen, fog-visible (explored-visible ring), HUD-clear,
## uncrowded ground for a staged construction probe of `kind` with the given
## catalogue footprint: valid placement preview, all footprint+ring cells
## Visible in `vis`, no building/resource/unit crowding, and the projected
## art silhouette inside the viewport and clear of HUD rects. Returns (-1,-1)
## when no candidate qualifies so callers fail loudly.
func _staged_construction_anchor(kind: String, width: int, depth: int,
		preferred: Vector2i, vis: Dictionary, hud_rects: Array[Rect2],
		camera: Camera3D, viewport_size: Vector2) -> Vector2i:
	var texture := load("res://assets/structures/painted/%s.png" % kind.to_snake_case()) as Texture2D
	if texture == null:
		return Vector2i(-1, -1)
	var art_height := float(width) * float(texture.get_height()) / float(texture.get_width())
	for radius in range(0, 18):
		for dy in range(-radius, radius + 1):
			for dx in range(-radius, radius + 1):
				if maxi(absi(dx), absi(dy)) != radius:
					continue
				var candidate := preferred + Vector2i(dx, dy)
				if not bool(GrusBridge.placement_preview(kind, candidate.x, candidate.y).get("valid", false)):
					continue
				var cells_visible := true
				for cy in range(candidate.y - 1, candidate.y + depth + 1):
					for cx in range(candidate.x - 1, candidate.x + width + 1):
						if _cell_state(vis, Vector2i(cx, cy)) != 2:
							cells_visible = false
							break
					if not cells_visible:
						break
				if not cells_visible:
					continue
				var center := Vector2(float(candidate.x) + width * 0.5, float(candidate.y) + depth * 0.5)
				var half := Vector2(width, depth) * 0.5
				var crowded := false
				for node in get_tree().get_nodes_in_group("building_views"):
					var other_view := node as Node3D
					if other_view == null or not is_instance_valid(other_view):
						continue
					var other_center := Vector2(other_view.global_position.x, other_view.global_position.z)
					var other_half := Vector2(absf(other_view.scale.x), absf(other_view.scale.z)) * 0.5 \
							+ Vector2(0.5, 0.5)
					if absf(center.x - other_center.x) < half.x + other_half.x \
							and absf(center.y - other_center.y) < half.y + other_half.y:
						crowded = true
						break
				if crowded:
					continue
				for group_name in ["resource_views", "unit_views"]:
					for node in get_tree().get_nodes_in_group(group_name):
						var other_node := node as Node3D
						if other_node == null or not is_instance_valid(other_node):
							continue
						var other_pos := Vector2(other_node.global_position.x, other_node.global_position.z)
						if other_pos.distance_to(center) < maxf(half.x, half.y) + 1.5:
							crowded = true
							break
					if crowded:
						break
				if crowded:
					continue
				var bottom_center := Vector3(center.x, 0.0, float(candidate.y) + depth)
				var up := camera.global_basis.y.normalized()
				var bottom_half := Vector3(width * 0.5, 0.0, 0.0)
				var corners: Array[Vector3] = [
					bottom_center - bottom_half,
					bottom_center + bottom_half,
					bottom_center - bottom_half + up * art_height,
					bottom_center + bottom_half + up * art_height,
				]
				var rect := Rect2(camera.unproject_position(corners[0]), Vector2.ZERO)
				for corner in corners:
					rect = rect.expand(camera.unproject_position(corner))
				if not Rect2(Vector2(8.0, 8.0), viewport_size - Vector2(16.0, 16.0)).encloses(rect):
					continue
				if hud_rects.any(func(rect_hud: Rect2) -> bool: return rect_hud.intersects(rect)):
					continue
				return candidate
	return Vector2i(-1, -1)

## Capture-only deterministic dust settle: restart with speed_scale zero so
## the emitter's immediate first update cannot fold the current frame delta
## into the captured state. A temporary preprocess value applies the requested
## slice in fixed-fps steps during that restart. One rendered frame lets that
## restart state reach the render buffer, then internal processing freezes
## before another frame can advance the particles. The caller restores
## internal processing after capture.
func _settle_staged_dust(dust: CPUParticles3D) -> void:
	if dust == null:
		return
	var prior_speed_scale := dust.speed_scale
	var prior_preprocess := dust.preprocess
	dust.use_fixed_seed = true
	dust.seed = STAGED_DUST_SEED
	dust.speed_scale = 0.0
	dust.preprocess = STAGED_DUST_PREROLL_SECONDS
	dust.restart(true)
	await RenderingServer.frame_post_draw
	dust.set_process_internal(false)
	dust.speed_scale = prior_speed_scale
	dust.preprocess = prior_preprocess

## HPA-1206 staged construction presentation probe: stages one painted kind
## at 0.0 / 0.35 / 0.65 and a fresh already-complete view at 1.0, asserts the
## progress bar/fill/dust/seat/damaged-stack contract, and (only when
## SmokeHelpers.capture_enabled()) frames and writes
## construction-<kind>-<stage> 1280x720 stills. Headless runs skip all
## capture-only framing and render waits.
func _run_staged_construction_probe(view_scene: PackedScene, kind: String,
		anchor: Vector2i, camera: Camera3D, viewport_size: Vector2,
		hud_rects: Array[Rect2]) -> bool:
	var spec: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get(kind, {})
	var width := float(spec.get("width", 0))
	var depth := float(spec.get("height", 0))
	if width <= 0.0 or depth <= 0.0:
		_fail("catalogue exposes no %s footprint for the staged construction probe" % kind)
		return false
	var center := Vector3(float(anchor.x) + width * 0.5, 0.0, float(anchor.y) + depth * 0.5)
	var view := view_scene.instantiate() as Node3D
	view.set_meta("building_kind", kind)
	view.scale = Vector3(width, 1.0, depth)
	view.position = center
	add_child(view)
	view.visible = true
	var model := view.get_node_or_null("Model") as Node3D
	for _frame in 4:
		if model != null and not view.is_processing():
			break
		await get_tree().process_frame
		model = view.get_node_or_null("Model") as Node3D
	var stage_model_error := SmokeHelpers.building_model_error(view, kind, false)
	if model == null or view.is_processing() or not stage_model_error.is_empty():
		_fail("%s staged probe did not attach its unfinished site model: %s" % [kind, stage_model_error])
		view.free()
		return false
	# Capture-only framing: zoom like the Depot capture so the footprint and
	# full bar stack are large, centered and HUD-clear; identical camera math
	# for every stage and kind. Headless runs leave the camera untouched.
	var capture := SmokeHelpers.capture_enabled()
	var saved_position := camera.position
	var saved_size := camera.size
	var saved_transform := camera.global_transform
	if capture:
		camera.size = 8.0 * width * 0.5
		var center_screen := viewport_size * 0.5
		var ray_origin := camera.project_ray_origin(center_screen)
		var ray_direction := camera.project_ray_normal(center_screen)
		if ray_direction.y >= -0.0001:
			_fail("the %s staged capture camera ray never reaches the ground" % kind)
			view.free()
			return false
		var ground := ray_origin + ray_direction * (-ray_origin.y / ray_direction.y)
		camera.position.x += center.x - ground.x
		camera.position.z += center.z - ground.z
		camera.reset_physics_interpolation()
		if not await _wait_until(func():
				return camera.get_global_transform_interpolated().is_equal_approx(camera.global_transform),
				2.0, "the %s staged capture camera never settled on its framed transform" % kind):
			view.free()
			return false
	var progress_bar := view.get_node("BuildProgressBar") as Node3D
	var fill := view.get_node("BuildProgressBar/Fill") as MeshInstance3D
	var back := view.get_node("BuildProgressBar/Back") as MeshInstance3D
	var dust := view.get_node("BuildDust") as CPUParticles3D
	var capture_name := "construction-%s" % kind.to_snake_case()
	# --- stage 0.0: visible empty track, no rise, no dust ----------------
	view.set_state(false, false, 0.0, false)
	await get_tree().process_frame
	stage_model_error = SmokeHelpers.building_model_error(view, kind, false)
	if not stage_model_error.is_empty() or not progress_bar.visible \
			or fill.visible or not is_equal_approx(fill.position.x, -0.5) \
			or fill.position.y <= back.position.y \
			or fill.position.z <= back.position.z or dust.emitting \
			or dust.fixed_fps <= 0:
		_fail("%s stage 0.0 broke the empty-track contract: model=\"%s\" visible=%s fill_visible=%s fill_x=%.3f fill_y=%.3f back_y=%.3f fill_z=%.3f back_z=%.3f dust=%s fixed_fps=%d" % [
			kind, stage_model_error, str(progress_bar.visible), str(fill.visible),
			fill.position.x, fill.position.y, back.position.y, fill.position.z,
			back.position.z, str(dust.emitting), dust.fixed_fps])
		view.free()
		return false
	if capture:
		var start_capture := await SmokeHelpers.capture_frame(get_tree(), "%s-0.0" % capture_name)
		if not start_capture.is_empty():
			_fail(start_capture)
			view.free()
			return false
	# --- stage 0.35: clipped rise, filled track, active dust -------------
	view.set_state(false, false, 0.35, true)
	await get_tree().process_frame
	stage_model_error = SmokeHelpers.building_model_error(view, kind, false)
	var rise := (view.get_node("Model") as Node3D).get_node_or_null("RiseSprite") as Sprite3D
	if not stage_model_error.is_empty() or rise == null or not rise.visible \
			or not is_equal_approx(fill.scale.x, 0.35) \
			or not is_equal_approx(fill.position.x, -0.325) \
			or not fill.visible or not dust.emitting:
		_fail("%s stage 0.35 broke the rise/progress/dust contract: model=\"%s\" rise=%s fill=%.3f@%.3f dust=%s" % [
			kind, stage_model_error, str(rise.visible) if rise != null else "missing",
			fill.scale.x, fill.position.x, str(dust.emitting)])
		view.free()
		return false
	var stage_art_top := _view_art_top_local(view)
	var seat_error := _unfinished_bar_seat_error(view, stage_art_top, kind)
	if not seat_error.is_empty():
		_fail(seat_error)
		view.free()
		return false
	if capture:
		await _settle_staged_dust(dust)
		var mid35_capture := await SmokeHelpers.capture_frame(get_tree(), "%s-0.35" % capture_name)
		dust.set_process_internal(true)
		if not mid35_capture.is_empty():
			_fail(mid35_capture)
			view.free()
			return false
	# --- stage 0.65: toggling active dust and growing clip ---------------
	view.set_state(false, false, 0.65, false)
	await get_tree().process_frame
	if dust.emitting:
		_fail("%s BuildDust kept emitting with actively_building false at 0.65" % kind)
		view.free()
		return false
	view.set_state(false, false, 0.65, true)
	await get_tree().process_frame
	stage_model_error = SmokeHelpers.building_model_error(view, kind, false)
	rise = (view.get_node("Model") as Node3D).get_node_or_null("RiseSprite") as Sprite3D
	if not stage_model_error.is_empty() or rise == null \
			or not is_equal_approx(fill.scale.x, 0.65) \
			or not is_equal_approx(fill.position.x, -0.175) \
			or not dust.emitting:
		_fail("%s stage 0.65 broke the rise/progress/dust contract: model=\"%s\" fill=%.3f@%.3f dust=%s" % [
			kind, stage_model_error, fill.scale.x, fill.position.x, str(dust.emitting)])
		view.free()
		return false
	stage_art_top = _view_art_top_local(view)
	seat_error = _unfinished_bar_seat_error(view, stage_art_top, kind)
	if not seat_error.is_empty():
		_fail(seat_error)
		view.free()
		return false
	if capture:
		await _settle_staged_dust(dust)
		var mid65_capture := await SmokeHelpers.capture_frame(get_tree(), "%s-0.65" % capture_name)
		dust.set_process_internal(true)
		if not mid65_capture.is_empty():
			_fail(mid65_capture)
			view.free()
			return false
	# Damaged mid-build stack: damaged-site probes at both footprints must
	# project BuildProgressBar and HealthBar as disjoint screen rects strictly
	# above the projected art top.
	view.set_health_ratio(0.45)
	var damage_error := _damaged_bar_stack_error(camera, view, kind)
	if not damage_error.is_empty():
		_fail(damage_error)
		view.free()
		return false
	if capture:
		var framed_rect := _projected_world_aabb(camera, _staged_view_bounds(view))
		var framed_bounds := Rect2(Vector2(8.0, 8.0), viewport_size - Vector2(16.0, 16.0))
		if not framed_bounds.encloses(framed_rect) \
				or hud_rects.any(func(rect: Rect2) -> bool: return rect.intersects(framed_rect)):
			_fail("the %s staged silhouette %s is not fully on-screen and HUD-clear" % [kind, str(framed_rect)])
			view.free()
			return false
	view.free()
	# --- stage 1.0: fresh view attached already complete (no fade wait) --
	var complete_view := view_scene.instantiate() as Node3D
	complete_view.set_meta("building_kind", kind)
	complete_view.scale = Vector3(width, 1.0, depth)
	complete_view.position = center
	add_child(complete_view)
	complete_view.visible = true
	complete_view.set_state(true, false, 1.0, false)
	for _frame in 4:
		if complete_view.get_node_or_null("Model") != null and not complete_view.is_processing():
			break
		await get_tree().process_frame
	var complete_error := SmokeHelpers.building_model_error(complete_view, kind, true)
	var complete_bar := complete_view.get_node("BuildProgressBar") as Node3D
	var complete_dust := complete_view.get_node("BuildDust") as CPUParticles3D
	var complete_health := complete_view.get_node("HealthBar") as MeshInstance3D
	var complete_top := _view_art_top_local(complete_view)
	if not complete_error.is_empty() or complete_view.get_node_or_null("FadingSite") != null \
			or complete_bar.visible or complete_dust.emitting \
			or complete_view.is_processing() or complete_top == Vector3.INF \
			or not complete_health.position.is_equal_approx(
				Vector3(complete_top.x, complete_top.y + 0.15, complete_top.z)):
		_fail("%s stage 1.0 broke the completed contract: model=\"%s\" fading=%s bar=%s dust=%s processing=%s seat=%s" % [
			kind, complete_error, str(complete_view.get_node_or_null("FadingSite") != null),
			str(complete_bar.visible), str(complete_dust.emitting),
			str(complete_view.is_processing()), str(complete_health.position)])
		complete_view.free()
		return false
	if capture:
		var finished_capture := await SmokeHelpers.capture_frame(get_tree(), "%s-1.0" % capture_name)
		if not finished_capture.is_empty():
			_fail(finished_capture)
			complete_view.free()
			return false
	complete_view.free()
	if capture:
		camera.size = saved_size
		camera.position = saved_position
		camera.reset_physics_interpolation()
		if not await _wait_until(func():
				return camera.get_global_transform_interpolated().is_equal_approx(saved_transform),
				2.0, "the %s staged capture did not restore the rendered camera framing" % kind):
			return false
	return true

## Static imported art must never smuggle in gameplay nodes: the .import
## files disable name/type suffixes, and this sweep is the regression
## tripwire for physics bodies, colliders, navigation regions and
## occluders arriving via a future glTF.
func _foreign_nodes(root: Node) -> PackedStringArray:
	var found := PackedStringArray()
	for node in root.find_children("*", "", true, false):
		if node is PhysicsBody3D or node is CollisionShape3D or node is CollisionPolygon3D \
				or node is NavigationRegion3D or node is OccluderInstance3D:
			found.append("%s (%s)" % [node.name, node.get_class()])
	return found

func _wait_until(condition: Callable, timeout_s: float, message: String, details := Callable()) -> bool:
	# The leg's own allowance or whatever remains of the smoke-wide envelope,
	# whichever is smaller — waits can never collectively outspend the budget.
	var budgeted_s := minf(timeout_s, _budget_left_s(_smoke_deadline_msec))
	var frame_budget := int(ceilf(budgeted_s * Engine.physics_ticks_per_second))
	# Frame count alone cannot enforce the budgeted seconds: a starved host
	# delivers physics frames far slower than the nominal rate, so the loop
	# also carries the wall-clock deadline it was sized from.
	var wall_deadline_msec := Time.get_ticks_msec() + int(ceilf(budgeted_s * 1000.0))
	# A zero-length leg budget inside the live smoke envelope can still pass
	# without waiting when the condition already holds.
	if frame_budget <= 0 and Time.get_ticks_msec() < _smoke_deadline_msec and condition.call():
		return true
	for _frame in frame_budget:
		# Deadline-gated accept: success counts only inside the budget —
		# a condition met during the last awaited frame, after the wall
		# deadline crossed, is a timeout, not a pass. Rechecked after the
		# predicate too: evaluating it (view + model checks) can itself
		# cross the deadline, and that late success is also a timeout.
		if Time.get_ticks_msec() >= wall_deadline_msec:
			break
		if condition.call():
			if Time.get_ticks_msec() < wall_deadline_msec:
				return true
			break
		await get_tree().physics_frame
	var suffix := "" if not details.is_valid() else ": %s" % details.call()
	_fail("%s (waited %.0fs)%s" % [message, budgeted_s, suffix])
	return false

## Seconds left on a deadline — the shared-budget primitive every bounded
## wait clamps to so no leg can spend a fresh allowance the journey does
## not have.
func _budget_left_s(deadline_msec: int) -> float:
	return maxf(0.0, float(deadline_msec - Time.get_ticks_msec()) / 1000.0)

## Drain barrier: true once the sim has stepped `ticks` fixed ticks past
## `from_tick`; false when the same frame budget as _wait_until runs out.
## Never fails on its own, so a probe can restore its camera (and speed)
## BEFORE it reports the timeout.
func _wait_sim_ticks(from_tick: int, ticks: int, timeout_s: float) -> bool:
	var budgeted_s := minf(timeout_s, _budget_left_s(_smoke_deadline_msec))
	var frame_budget := int(ceilf(budgeted_s * Engine.physics_ticks_per_second))
	# Same wall-clock bound as _wait_until: frame count alone cannot enforce
	# the budgeted seconds on a starved host.
	var wall_deadline_msec := Time.get_ticks_msec() + int(budgeted_s * 1000.0)
	for _frame in frame_budget:
		# Deadline-gated accept, same as _wait_until: rechecked after the
		# tick predicate before returning true.
		if Time.get_ticks_msec() >= wall_deadline_msec:
			break
		if int(GrusBridge.sim_tick()) >= from_tick + ticks:
			return Time.get_ticks_msec() < wall_deadline_msec
		await get_tree().physics_frame
	var reached := int(GrusBridge.sim_tick()) >= from_tick + ticks
	return reached and Time.get_ticks_msec() < wall_deadline_msec

func _find_view(group: String, meta: String, id: int) -> Node3D:
	for node in get_tree().get_nodes_in_group(group):
		if int(node.get_meta(meta, -1)) == id:
			return node as Node3D
	return null

func _unit_view(id: int) -> Node3D:
	return _find_view("unit_views", "unit_id", id)

func _building_view(id: int) -> Node3D:
	return _find_view("building_views", "building_id", id)

func _resource_view(id: int) -> Node3D:
	return _find_view("resource_views", "resource_id", id)

## The six starting safe sources: currently-Visible resource views whose
## cell lies within the Wall/Gate view bounds derived live. The walled
## city's explored-only inner deposits and the ring band's exterior
## deposits are shown resource views too, but only the currently-Visible
## safe-ring sources are safe starting sources.
func _visible_safe_sources() -> Array[Node3D]:
	var vis: Dictionary = GrusBridge.visibility_snapshot()
	var ring_min := Vector2i(1000000, 1000000)
	var ring_max := Vector2i(-1000000, -1000000)
	for node in get_tree().get_nodes_in_group("building_views"):
		var kind := str(node.get_meta("building_kind", ""))
		if kind != "Wall" and kind != "Gate":
			continue
		var anchor := SmokeHelpers.footprint_anchor(node as Node3D)
		ring_min.x = mini(ring_min.x, anchor.x)
		ring_min.y = mini(ring_min.y, anchor.y)
		ring_max.x = maxi(ring_max.x, anchor.x)
		ring_max.y = maxi(ring_max.y, anchor.y)
	var sources: Array[Node3D] = []
	if ring_min.x > ring_max.x:
		return sources
	for node in get_tree().get_nodes_in_group("resource_views"):
		var source := node as Node3D
		if source == null or not source.is_visible_in_tree():
			continue
		var cell := SmokeHelpers.cell_of(source)
		if cell.x >= ring_min.x and cell.x <= ring_max.x \
				and cell.y >= ring_min.y and cell.y <= ring_max.y \
				and _cell_state(vis, cell) == 2:
			sources.append(source)
	return sources

func _shown(view: Node3D) -> bool:
	return view != null and view.is_visible_in_tree()

func _hidden(view: Node3D) -> bool:
	return view != null and not view.is_visible_in_tree()

## A queued move is not acceptance: the sim's own feedback must say so.
func _accepted_since(revision: int) -> bool:
	return int(GrusBridge.command_feedback_revision()) > revision \
		and str(GrusBridge.command_feedback()).begins_with("Command accepted")

## Drain barrier for the right-gesture probes: apply_pending_commands runs
## at the start of every fixed step and publishes exactly one feedback
## revision per drained batch, so a "nothing was dispatched" assert is only
## sound after >= 2 sim ticks have drained the pushed event's batch. The
## Paused/Start phase probes drain the same way across their post-release
## revision reads (>= 2 fixed steps); only their press-time status/revision
## checks stay synchronous, because _playing() refuses gameplay commands
## there.
func _wait_sim_drain(from_tick: int, message: String) -> bool:
	return await _wait_until(
		func(): return int(GrusBridge.sim_tick()) >= from_tick + 2,
		10.0, message)

## The controller mirrors each new feedback revision onto the status label in
## its next _process. A "<no command issued>" sentinel written before that
## mirror would be overwritten by the verdict of an EARLIER command whenever
## several fixed steps land in one frame, so wait until the controller has
## consumed the bridge's current revision before writing the sentinel.
func _await_status_mirror(controller: Node, message: String) -> bool:
	return await _wait_until(func():
		return int(controller.get("_feedback_revision")) == int(GrusBridge.command_feedback_revision()),
		10.0, message)

## HPA-1349 Analyze staging destinations, derived only from live state: a
## compass ring around the live core. A candidate qualifies only when every
## cell the four-unit formation can occupy still projects outside the pick
## radius, so neither a worker barely past 40 px nor the formation slots
## beside it can define the destination. Walkability, terrain Gate cells and
## live occupancy remain the sim Move verdict's call; the leg accepts only a
## full-acceptance verdict.
func _analyze_staging_candidates(camera: Camera3D, rc_screen: Vector2,
		rc_view: Node3D) -> Array[Vector2i]:
	var rc_cell := Vector2i(
		floori(rc_view.global_position.x), floori(rc_view.global_position.z))
	# Four units fill the target and at most ring 1 while the ground is open;
	# ring 2-3 only appear when that ring is blocked. Check the whole 7x7
	# neighborhood and keep a half-cell separation margin over the 40 px
	# pick radius.
	var formation_clear := func(cell: Vector2i) -> bool:
		for dy in range(-3, 4):
			for dx in range(-3, 4):
				var point := camera.unproject_position(Vector3(
					float(cell.x + dx) + 0.5, 0.0, float(cell.y + dy) + 0.5))
				if point.distance_to(rc_screen) <= 40.0 + 10.0:
					return false
		return true
	var candidates: Array[Vector2i] = []
	var seen := {}
	var add_candidate := func(cell: Vector2i) -> void:
		if seen.has(cell) or not formation_clear.call(cell):
			return
		seen[cell] = true
		candidates.append(cell)
	# Ring fallback, starting from the west edge so a stage heads for the
	# authored construction flank instead of back over the core. Radii cover
	# the widest zoom this journey uses.
	for radius in range(4, 15):
		for y in range(-radius, radius + 1):
			for x in range(-radius, radius + 1):
				if maxi(absi(x), absi(y)) != radius:
					continue
				add_candidate.call(rc_cell + Vector2i(x, y))
		if candidates.size() >= 12:
			break
	return candidates

## The assigned Move goals for staged workers, from the authoritative task
## snapshot. A worker already standing on its slot has no remaining order, so
## its current authoritative cell is its goal. The goal cell centre is the
## arrival target: a worker en route (or only rendered near the target) is not
## evidence of arrival.
func _staged_goal_cells(staged_ids: PackedInt32Array) -> Dictionary:
	var goals := {}
	for unit_id in staged_ids:
		var position: Dictionary = GrusBridge.unit_position_snapshot(unit_id)
		if position.is_empty():
			goals[unit_id] = Vector2i(-1, -1)
			continue
		var task: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
		var goal := Vector2i(
			int(task.get("move_goal_x", -1)), int(task.get("move_goal_y", -1)))
		if goal.x < 0 or goal.y < 0:
			goal = Vector2i(
				floori(float(position.get("pos_x", 0.0))),
				floori(float(position.get("pos_y", 0.0))))
		goals[unit_id] = goal
	return goals

## A full Move acceptance is not enough: Rust fills the destination rings to
## the map dimension and path-tests slots per worker, so an accepted worker
## can receive a ring-4 diagonal goal (5.66 cells from the click). Those
## assigned goals must themselves stay outside the 40 px pick radius and
## inside the five-cell arrival window before the click may proceed.
func _staged_goals_suitable(goals: Dictionary, target: Vector2,
		camera: Camera3D, rc_screen: Vector2) -> bool:
	if goals.is_empty():
		return false
	for unit_id in goals:
		var cell: Vector2i = goals[unit_id]
		if cell.x < 0 or cell.y < 0:
			return false
		var point := camera.unproject_position(Vector3(
			float(cell.x) + 0.5, 0.0, float(cell.y) + 0.5))
		if point.distance_to(rc_screen) <= 40.0 + 6.0:
			return false
		if Vector2(float(cell.x) + 0.5, float(cell.y) + 0.5).distance_to(
				target) > 5.0:
			return false
	return true

## Authoritative arrival for one staged worker: the sim position is inside
## the assigned goal cell and the staging MoveOrder is no longer active. A
## worker en route to the final waypoint can be one cell short of the goal
## (an adjacent cell centre is exactly 1.0 away), and the same staging goal
## still being active means it has not arrived. After the final waypoint the
## order is removed in that tick; construction staffing may install a
## different goal in the same tick, which is still arrival. Non-worker units
## have no task snapshot, so only the cell is observable there.
func _staged_arrived(position: Dictionary, task: Dictionary, goal: Vector2i) -> bool:
	if position.is_empty() or goal.x < 0 or goal.y < 0:
		return false
	var here := Vector2i(
		floori(float(position.get("pos_x", 0.0))),
		floori(float(position.get("pos_y", 0.0))))
	if here != goal:
		return false
	var active_goal := Vector2i(
		int(task.get("move_goal_x", -1)), int(task.get("move_goal_y", -1)))
	return active_goal != goal

## How many live workers currently hold a construction task for this site.
## Unity with `_assigned_to_site`, for choosing a site with free capacity.
func _assigned_builder_count(building_id: int) -> int:
	var count := 0
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		if view != null and int(view.get_meta("team_id", -1)) == 1 \
				and int(GrusBridge.unit_task_snapshot(int(view.get_meta("unit_id", -1))).get("building", -1)) == building_id:
			count += 1
	return count

## First incomplete Team-1 site with room for this crew, preferring the
## journey's Bunkhouse and GunTurret sites just as the original census did.
func _batch_resume_site(builder_cap: int, crew_size: int) -> Node3D:
	for preferred_kind in ["Bunkhouse", "GunTurret", ""]:
		for node in get_tree().get_nodes_in_group("building_views"):
			var view := node as Node3D
			if view == null:
				continue
			if preferred_kind != "" \
					and str(view.get_meta("building_kind", "")) != preferred_kind:
				continue
			if preferred_kind == "" and int(view.get_meta("team_id", -1)) != 1:
				continue
			var id := int(view.get_meta("building_id", -1))
			if not bool(GrusBridge.building_snapshot(id).get("complete", false)) \
					and _assigned_builder_count(id) + crew_size <= builder_cap:
				return view
	return null

## A worker holds a construction task naming exactly this site — the batch
## resume's per-unit proof, stronger than a generic feedback count.
func _assigned_to_site(unit_id: int, building_id: int) -> bool:
	var snapshot: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
	var task := str(snapshot.get("task", ""))
	return int(snapshot.get("building", -1)) == building_id \
		and (task == "ToConstruction" or task == "Constructing")

## The shared acceptance text cannot name its command, so the resume verdict
## counts only when the fresh acceptance and both per-worker site tasks appear
## together; either half alone can come from the staging gather or the sweep.
func _batch_resume_verdict_matches(revision: int, crew: Array[int], site: int) -> bool:
	if int(GrusBridge.command_feedback_revision()) <= revision \
			or str(GrusBridge.command_feedback()) != "Command accepted for %d unit(s)" % crew.size():
		return false
	for unit_id in crew:
		if not _assigned_to_site(unit_id, site):
			return false
	return true

## The first completed building view of `kind`, or null while it is still a
## construction site.
func _completed_building(kind: String) -> Node3D:
	for node in get_tree().get_nodes_in_group("building_views"):
		var view := node as Node3D
		if view != null and str(view.get_meta("building_kind", "")) == kind \
				and bool(GrusBridge.building_snapshot(int(view.get_meta("building_id", -1))).get("complete", false)):
			return view
	return null

## The view transform can lag a marching unit by several ticks under slow
## windowed rendering, so click-picking a mover is frame-rate sensitive;
## wait for the sim task to settle instead. A mover keeps WorkerTask::Idle,
## so the stationary truth is economy_snapshot's idle set (Worker + Idle +
## no MoveOrder) — the task check alone would clear mid-march.
func _unit_idle(unit: Node3D) -> bool:
	var unit_id := int(unit.get_meta("unit_id", -1))
	if str(GrusBridge.unit_task_snapshot(unit_id).get("task", "")) != "Idle":
		return false
	var idle_workers: PackedInt32Array = GrusBridge.economy_snapshot() \
			.get("idle_worker_ids", PackedInt32Array())
	return idle_workers.has(unit_id)

## A clickable world probe site: the candidate must be a valid placement
## preview, clear of reserved footprints, AND its real click point must not
## land under a HUD STOP surface — the full-width top bar owns the viewport
## top, so a world point projected there can never receive the click.
func _defense_placement_anchor(
		builder_id: int, kind: String, reserved_footprints: Array[Rect2i] = []) -> Vector2i:
	var worker := _unit_view(builder_id)
	if worker == null:
		return Vector2i(-1, -1)
	var camera := get_node("Main/Camera3D") as Camera3D
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var origin := Vector2i(floori(worker.global_position.x), floori(worker.global_position.z))
	for radius in range(1, 17):
		for y in range(-radius, radius + 1):
			for x in range(-radius, radius + 1):
				if maxi(absi(x), absi(y)) != radius:
					continue
				var candidate := origin + Vector2i(x, y)
				var preview: Dictionary = GrusBridge.placement_preview(kind, candidate.x, candidate.y)
				if not bool(preview.get("valid", false)):
					continue
				var footprint := Rect2i(
					Vector2i(int(preview.get("anchor_x", candidate.x)), int(preview.get("anchor_y", candidate.y))),
					Vector2i(int(preview.get("width", 1)), int(preview.get("height", 1))))
				var overlaps_reserved := false
				for reserved in reserved_footprints:
					if footprint.intersects(reserved):
						overlaps_reserved = true
						break
				if overlaps_reserved:
					continue
				var screen := camera.unproject_position(Vector3(candidate.x + 0.25, 0.0, candidate.y + 0.25))
				if hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(screen)):
					continue
				return candidate
	return Vector2i(-1, -1)

func _arm_defense(main: Node3D, button: Button, kind: String) -> bool:
	var revision := int(GrusBridge.command_feedback_revision())
	var menu_error = await SmokeHelpers.open_build_menu(get_tree(), button)
	if not menu_error.is_empty():
		_fail(menu_error)
		return false
	SmokeHelpers.push_mouse_click(get_tree(), button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if int(GrusBridge.command_feedback_revision()) != revision \
			or str(main.get("_placement_kind")) != kind \
			or not button.button_pressed:
		_fail("%s build button leaked a command, did not arm placement, or lost its lit tile: placement=%s pressed=%s revision=%d->%d feedback=%s" % [
			kind, main.get("_placement_kind"), button.button_pressed,
			revision, int(GrusBridge.command_feedback_revision()), GrusBridge.command_feedback()])
		return false
	return true

func _place_defense_at(main: Node3D, camera: Camera3D, kind: String, anchor: Vector2i) -> bool:
	if str(main.get("_placement_kind")) != kind:
		_fail("%s button did not arm placement" % kind)
		return false
	var revision := int(GrusBridge.command_feedback_revision())
	var building_count := get_tree().get_nodes_in_group("building_views").size()
	var screen := camera.unproject_position(Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25))
	SmokeHelpers.push_mouse_click(get_tree(), screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(
			func(): return _accepted_since(revision) \
				and get_tree().get_nodes_in_group("building_views").size() == building_count + 1 \
				and main.get("_pending_placement_requests").is_empty(),
			10.0, "%s placement was not accepted and rendered at %s" % [kind, anchor]):
		return false
	if str(main.get("_placement_kind")) != kind:
		_fail("successful %s placement did not leave placement armed" % kind)
		return false
	return true

## HPA-1349 §4: one board state at both ticket-required resolutions, shared
## with the HPA-1108 captures through SmokeHelpers.capture_pair. Only the
## window size moves between frames; content_scale_size and the one logical
## 1280x720 layout never change, and every real input stays at the baseline.
## The bounded waits are on the backing-pixel size, and capture_frame itself
## proves the saved image's exact dimensions. After each capture returns, the
## requested backing size, the logical viewport and the board predicate are
## checked again before the next resize, so a frame saved for a different
## size/state can never count as this checkpoint. Returns "" on success.
func _capture_board_pair(file_name: String, state_error: Callable) -> String:
	return await SmokeHelpers.capture_pair(get_tree(), file_name, state_error)

## HPA-1349 §4 board checkpoints: A is the real post-Start root row with
## nothing selected; B is the real Defense submenu with GunTurret armed and
## the settled green ghost at a valid explored cell, captured before any
## world click or spend. All setup input runs at the 1280x720 baseline, and
## the journey resumes from root with no selection.
func _capture_board_states(camera: Camera3D) -> bool:
	var main := get_node("Main") as Node3D
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Control
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Control
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	var defense_button := get_node("Main/HUD/CommandPanel/RootRow/DefenseButton") as Button
	var gun_turret_button := get_node("Main/HUD/CommandPanel/BuildGrid/GunTurretButton") as Button
	var preview_box := main.get("_preview_box") as MeshInstance3D
	var board_root_state := func() -> String:
		if str(main.get("_menu")) != "root" or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or str(main.get("_placement_kind")) != "" or preview_box.visible \
				or heading.text != "BUILD" or not root_row.is_visible_in_tree() \
				or back_button.is_visible_in_tree() or build_grid.is_visible_in_tree() \
				or not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
			return "board A is not the root/no-selection state at size %.1f: menu=%s units=%s building=%s placement=%s heading=%s" % [
				camera.size, main.get("_menu"), main.get("selected_ids"), main.get("selected_building_id"),
				main.get("_placement_kind"), heading.text]
		return ""
	var board_root_error := str(board_root_state.call())
	if board_root_error.is_empty():
		board_root_error = await _capture_board_pair("hpa-1349-board-a-root", board_root_state)
	if not board_root_error.is_empty():
		_fail(board_root_error)
		return false
	print("HPA1349_BOARD_A menu=root selection=none camera_size=%.1f captures=1280x720,1920x1080" % camera.size)

	var arm_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "defense" or not gun_turret_button.is_visible_in_tree():
		_fail("board B: the real Defense category click did not open its submenu")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), gun_turret_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "GunTurret" or not gun_turret_button.button_pressed \
			or int(GrusBridge.command_feedback_revision()) != arm_revision:
		_fail("board B: the real GunTurret click did not arm placement without a command")
		return false
	# The armed ghost must actually appear in the captured image, so an
	# anchor is accepted only when its hover point projects inside the
	# viewport and clear of every HUD surface — the anchor search rejects
	# HUD hits but not off-screen ones, and the capture predicate checks
	# the ghost's flags, not its pixels.
	var board_hud := get_node("Main/HUD")
	var board_anchor_ok := func(candidate: Vector2i) -> bool:
		if candidate.x < 0:
			return false
		var board_world := Vector3(candidate.x + 0.25, 0.0, candidate.y + 0.25)
		return Rect2(Vector2.ZERO, camera.get_viewport().get_visible_rect().size) \
				.has_point(camera.unproject_position(board_world)) \
			and SmokeHelpers.default_view_clearance(camera, board_hud, board_world) > 0.0
	var anchor := _defense_placement_anchor(1, "GunTurret")
	var board_wide := false
	var board_size_reason := ""
	if anchor.x < 0:
		board_size_reason = "the 27 framing found no explored cell"
	elif not board_anchor_ok.call(anchor):
		board_size_reason = "the 27 anchor %s projects off-screen or under the HUD" % anchor
	if board_size_reason != "":
		# At the authored 27 opening most explored cells sit off-screen or
		# under the HUD, so the armed-ghost capture falls back to the
		# real-wheel 54 wide setup once.
		if not await SmokeHelpers.wheel_to_camera_size(get_tree(), camera, SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE):
			_fail("board B: the wide fallback could not reach the %.1f camera size by real wheel input" % SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE)
			return false
		board_wide = true
		anchor = _defense_placement_anchor(1, "GunTurret")
		if not board_anchor_ok.call(anchor):
			_fail("board B: no on-screen HUD-clear explored GunTurret cell at the 27 or wide framing (%s)" % board_size_reason)
			return false
	var hover := InputEventMouseMotion.new()
	hover.position = camera.unproject_position(Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25))
	get_tree().root.push_input(hover)
	await get_tree().process_frame
	await get_tree().process_frame
	var board_armed_size := camera.size
	var board_armed_state := func() -> String:
		var material := preview_box.material_override as StandardMaterial3D
		if str(main.get("_menu")) != "defense" or str(main.get("_placement_kind")) != "GunTurret" \
				or not gun_turret_button.button_pressed \
				or not gun_turret_button.is_visible_in_tree() or not back_button.is_visible_in_tree() \
				or heading.text != "BUILD / DEFENSE" \
				or not preview_box.visible or material == null \
				or not is_equal_approx(camera.size, board_armed_size) \
				or not (material.albedo_color.g > 0.7 and material.albedo_color.r < 0.5):
			return "board B lost the armed green-ghost state: menu=%s placement=%s tile=%s back=%s heading=%s ghost=%s" % [
				main.get("_menu"), main.get("_placement_kind"),
				gun_turret_button.is_visible_in_tree(), back_button.is_visible_in_tree(),
				heading.text, material.albedo_color if material != null else null]
		return ""
	var board_armed_error := str(board_armed_state.call())
	if board_armed_error.is_empty():
		board_armed_error = await _capture_board_pair("hpa-1349-board-b-defense-armed", board_armed_state)
	if not board_armed_error.is_empty():
		_fail(board_armed_error)
		return false
	var ghost_material := preview_box.material_override as StandardMaterial3D
	print("HPA1349_BOARD_B menu=defense placement=GunTurret camera_size=%.1f size_reason=%s anchor=%s screen=%s ghost=%s captures=1280x720,1920x1080" % [
		camera.size,
		("wide %.0f fallback because %s" % [SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE, board_size_reason]) if board_wide \
			else "authored 27: anchor on-screen and HUD-clear",
		anchor, hover.position, ghost_material.albedo_color if ghost_material != null else null])
	# Cancel/return without a world click or spend, so the existing journey
	# resumes from the same root/no-selection state it expects.
	SmokeHelpers.push_mouse_click(get_tree(), hover.position, MOUSE_BUTTON_RIGHT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "" or preview_box.visible \
			or str(main.get("_menu")) != "defense" \
			or int(GrusBridge.command_feedback_revision()) != arm_revision:
		_fail("board B right-click did not clear placement while keeping Defense open or leaked a command")
		return false
	# The captures are done: return the authored 27 framing before the
	# return-to-root tail so board A's root predicate holds on its size again.
	if board_wide:
		if not await SmokeHelpers.wheel_to_camera_size(get_tree(), camera, INITIAL_CAMERA_SIZE):
			_fail("board B could not restore the %.1f opening framing after the wide capture" % INITIAL_CAMERA_SIZE)
			return false
	# The original revision must survive the whole return to root, checked only
	# after a sim tick has had the chance to apply any command the real board
	# clicks accidentally queued.
	var board_tick := int(GrusBridge.sim_tick())
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if not await _wait_until(func(): return int(GrusBridge.sim_tick()) > board_tick,
			5.0, "board B Back never reached a command-processing sim tick"):
		return false
	var root_after_back := str(board_root_state.call())
	if not root_after_back.is_empty() \
			or int(GrusBridge.command_feedback_revision()) != arm_revision:
		_fail("board B Back did not restore the root/no-selection state without a command: %s revision=%d/%d" % [
			root_after_back, int(GrusBridge.command_feedback_revision()), arm_revision])
		return false
	return true

## HPA-1108: the live Gate view nearest an edge of the ring — north is the
## smallest footprint-anchor y, west the smallest anchor x, derived from the
## seeded Gate views (never a copied fixture coordinate).
func _ring_gate_view(edge: String) -> Node3D:
	var gate: Node3D = null
	var gate_anchor := Vector2i(-1, -1)
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) != "Gate":
			continue
		var view := node as Node3D
		if view == null:
			continue
		var anchor := SmokeHelpers.footprint_anchor(view)
		if gate == null or (edge == "north" and anchor.y < gate_anchor.y) \
				or (edge == "west" and anchor.x < gate_anchor.x):
			gate = view
			gate_anchor = anchor
	return gate

## The live seeded ring's cell bounds from its Wall/Gate views.
func _ring_bounds() -> Rect2i:
	var min_cell := Vector2i(1 << 30, 1 << 30)
	var max_cell := Vector2i(-(1 << 30), -(1 << 30))
	for node in get_tree().get_nodes_in_group("building_views"):
		var kind := str(node.get_meta("building_kind", ""))
		if kind != "Wall" and kind != "Gate":
			continue
		var view := node as Node3D
		if view == null:
			continue
		var anchor := SmokeHelpers.footprint_anchor(view)
		var cells := Vector2i(maxi(int(roundf(view.scale.x)), 1),
			maxi(int(roundf(view.scale.z)), 1))
		var end := anchor + cells - Vector2i.ONE
		min_cell = Vector2i(mini(min_cell.x, anchor.x), mini(min_cell.y, anchor.y))
		max_cell = Vector2i(maxi(max_cell.x, end.x), maxi(max_cell.y, end.y))
	return Rect2i(min_cell, max_cell - min_cell + Vector2i.ONE)

## The live Wall/Gate view anchored at `cell`, or null.
func _structure_view_at(cell: Vector2i) -> Node3D:
	for node in get_tree().get_nodes_in_group("building_views"):
		var kind := str(node.get_meta("building_kind", ""))
		if kind != "Wall" and kind != "Gate":
			continue
		var view := node as Node3D
		if view != null and SmokeHelpers.footprint_anchor(view) == cell:
			return view
	return null

## A real minimap click recentering the camera on `cell`; proves the rendered
## transform settled and the viewport-center ground focus is that cell.
func _minimap_center_cell(camera: Camera3D, cell: Vector2i) -> bool:
	var minimap := get_node("Main/HUD/Minimap") as Control
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, Vector2(cell.x, cell.y)), MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), camera):
		_fail("the minimap recenter to %s never settled the camera" % cell)
		return false
	var focus: Vector2 = get_node("Main").call("_camera_focus")
	var expected := Vector2(float(cell.x) + 0.5, float(cell.y) + 0.5)
	if focus.distance_to(expected) > 0.01:
		_fail("the minimap recenter to %s left the camera focus at %s" % [cell, focus])
		return false
	return true

## Restores a capture-only camera move exactly and proves the rendered
## transform settled back to the saved framing.
func _restore_capture_camera(camera: Camera3D, saved_transform: Transform3D,
		saved_position: Vector3, saved_size: float) -> bool:
	camera.size = saved_size
	camera.position = saved_position
	camera.reset_physics_interpolation()
	if not await SmokeHelpers.camera_settled(get_tree(), camera, 60):
		_fail("a capture-only camera move never settled back to its saved transform")
		return false
	if not camera.global_transform.is_equal_approx(saved_transform) \
			or not is_equal_approx(camera.size, saved_size):
		_fail("a capture-only camera move did not restore the saved framing: size %.1f vs %.1f" % [
			camera.size, saved_size])
		return false
	return true

## Capture-only presentation state that the HPA-1108 screenshots touch. Every
## capture block snapshots this on entry, restores it before returning, and
## asserts the restored state equals it so capture inputs never leak into the
## journey.
func _capture_presentation_snapshot(main: Node, camera: Camera3D) -> Dictionary:
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	var command_panel := get_node("Main/HUD/CommandPanel") as Control
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Control
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Control
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var preview_root := main.get("_preview_root") as Node3D
	var preview_box := main.get("_preview_box") as MeshInstance3D
	var saved_refusal: Dictionary = main.get("_last_placement_refusal")
	var saved_verdict: Dictionary = main.get("_last_placement_verdict")
	return {
		"status_text": command_status.text,
		"status_visible": command_status.visible,
		"status_offset_right": command_status.offset_right,
		"focus": get_viewport().gui_get_focus_owner(),
		"menu": str(main.get("_menu")),
		"menu_panel_visible": command_panel.visible,
		"heading_text": heading.text,
		"root_row_visible": root_row.visible,
		"build_grid_visible": build_grid.visible,
		"back_button_visible": back_button.visible,
		"placement_kind": str(main.get("_placement_kind")),
		"placement_generation": int(main.get("_placement_generation")),
		"armed_order": str(main.get("_armed_order")),
		"preview_root_visible": preview_root.visible,
		"preview_box_visible": preview_box.visible,
		"last_placement_refusal": saved_refusal.duplicate(true),
		"last_placement_verdict": saved_verdict.duplicate(true),
		"selected_ids": (main.get("selected_ids") as Array).duplicate(),
		"selected_building_id": int(main.get("selected_building_id")),
		"revision": int(GrusBridge.command_feedback_revision()),
		"camera_size": camera.size,
		"camera_position": camera.position,
		"camera_transform": camera.global_transform,
		"time_scale": Engine.time_scale,
		"sim_tick": int(GrusBridge.sim_tick()),
		"physics_processing": (get_node("/root/BevyAppSingleton") as Node).is_physics_processing(),
	}

func _capture_presentation_error(snapshot: Dictionary, main: Node, camera: Camera3D) -> String:
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	var command_panel := get_node("Main/HUD/CommandPanel") as Control
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Control
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Control
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var preview_root := main.get("_preview_root") as Node3D
	var preview_box := main.get("_preview_box") as MeshInstance3D
	if command_status.text != str(snapshot["status_text"]):
		return "status plate text %s != entry %s" % [command_status.text, snapshot["status_text"]]
	if command_status.visible != bool(snapshot["status_visible"]):
		return "status plate visibility changed"
	if not is_equal_approx(command_status.offset_right, float(snapshot["status_offset_right"])):
		return "status plate width %.1f != entry %.1f" % [
			command_status.offset_right, float(snapshot["status_offset_right"])]
	if get_viewport().gui_get_focus_owner() != snapshot["focus"]:
		return "focus owner %s != entry %s" % [
			get_viewport().gui_get_focus_owner(), snapshot["focus"]]
	if str(main.get("_menu")) != str(snapshot["menu"]) \
			or command_panel.visible != bool(snapshot["menu_panel_visible"]) \
			or heading.text != str(snapshot["heading_text"]) \
			or root_row.visible != bool(snapshot["root_row_visible"]) \
			or build_grid.visible != bool(snapshot["build_grid_visible"]) \
			or back_button.visible != bool(snapshot["back_button_visible"]):
		return "build menu presentation changed: menu=%s heading=%s" % [
			main.get("_menu"), heading.text]
	if str(main.get("_placement_kind")) != str(snapshot["placement_kind"]) \
			or int(main.get("_placement_generation")) != int(snapshot["placement_generation"]) \
			or str(main.get("_armed_order")) != str(snapshot["armed_order"]) \
			or preview_root.visible != bool(snapshot["preview_root_visible"]) \
			or preview_box.visible != bool(snapshot["preview_box_visible"]):
		return "placement presentation changed: placement=%s generation=%s armed_order=%s" % [
			main.get("_placement_kind"), main.get("_placement_generation"), main.get("_armed_order")]
	if str(main.get("_last_placement_refusal")) != str(snapshot["last_placement_refusal"]) \
			or str(main.get("_last_placement_verdict")) != str(snapshot["last_placement_verdict"]):
		return "placement refusal/verdict bookkeeping changed: %s / %s" % [
			main.get("_last_placement_refusal"), main.get("_last_placement_verdict")]
	if (main.get("selected_ids") as Array) != (snapshot["selected_ids"] as Array) \
			or int(main.get("selected_building_id")) != int(snapshot["selected_building_id"]):
		return "selection changed: units=%s building=%s" % [
			main.get("selected_ids"), main.get("selected_building_id")]
	if int(GrusBridge.command_feedback_revision()) != int(snapshot["revision"]):
		return "command revision %d != entry %d" % [
			int(GrusBridge.command_feedback_revision()), int(snapshot["revision"])]
	if not camera.global_transform.is_equal_approx(snapshot["camera_transform"]) \
			or not is_equal_approx(camera.size, float(snapshot["camera_size"])):
		return "camera framing changed: size=%.1f" % camera.size
	if not is_equal_approx(Engine.time_scale, float(snapshot["time_scale"])):
		return "sim time scale %f != entry %f" % [Engine.time_scale, float(snapshot["time_scale"])]
	if int(GrusBridge.sim_tick()) != int(snapshot["sim_tick"]):
		return "capture advanced the sim tick %d -> %d" % [
			int(snapshot["sim_tick"]), int(GrusBridge.sim_tick())]
	return ""

## Restores every presentation/bookkeeping field a capture block touched and
## asserts the restored state equals the entry snapshot. The sim tick is only
## restored by having been frozen (the caller disables the fixed driver for
## the block), so this proves capture time did not advance gameplay.
func _restore_capture_presentation(snapshot: Dictionary, main: Node, camera: Camera3D) -> bool:
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	command_status.text = str(snapshot["status_text"])
	main.set("_placement_kind", str(snapshot["placement_kind"]))
	main.set("_placement_generation", int(snapshot["placement_generation"]))
	main.set("_last_placement_refusal",
		(snapshot["last_placement_refusal"] as Dictionary).duplicate(true))
	main.set("_last_placement_verdict",
		(snapshot["last_placement_verdict"] as Dictionary).duplicate(true))
	(main.get("_preview_root") as Node3D).visible = bool(snapshot["preview_root_visible"])
	(main.get("_preview_box") as MeshInstance3D).visible = bool(snapshot["preview_box_visible"])
	var focus := snapshot["focus"] as Control
	if focus == null:
		get_viewport().gui_release_focus()
	elif is_instance_valid(focus) and focus.is_visible_in_tree():
		focus.grab_focus()
	var saved_transform: Transform3D = snapshot["camera_transform"]
	var saved_position: Vector3 = snapshot["camera_position"]
	if not await _restore_capture_camera(camera, saved_transform, saved_position,
			float(snapshot["camera_size"])):
		return false
	await get_tree().process_frame
	var error := _capture_presentation_error(snapshot, main, camera)
	if not error.is_empty():
		_fail("capture-only state leaked into the journey: %s" % error)
		return false
	return true

## HPA-1108 world-art capture: the camera is centered on `cell` by a real
## minimap click at the authored default zoom, then the state predicate and
## pair capture prove the saved frame. The caller restores the camera once the
## capture block ends.
func _capture_world_pair(file_name: String, camera: Camera3D, cell: Vector2i,
		state_error: Callable) -> String:
	if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
		return "world capture %s needs the %.1f default zoom, camera is at %.1f" % [
			file_name, INITIAL_CAMERA_SIZE, camera.size]
	if not await _minimap_center_cell(camera, cell):
		return "world capture %s could not center the camera on %s" % [file_name, cell]
	var error := str(state_error.call())
	if error.is_empty():
		error = await SmokeHelpers.capture_pair(get_tree(), file_name, state_error)
	return error

## HPA-1108 Board A: the City submenu open with the Bunkhouse tooltip shown on
## real hover and the dark status plate holding the sim's plain-word refusal
## after a blocked placement click on the Research Center. Capture-only.
## The visible embedded tooltip popup rect in viewport coordinates, or an
## empty rect when no tooltip is showing.
func _hover_tooltip_popup_rect(owner: Control) -> Rect2:
	if owner == null:
		return Rect2()
	for child in owner.get_children():
		var popup := child as PopupPanel
		if popup != null and popup.visible:
			return Rect2(popup.position, popup.size)
	return Rect2()

## Whether the visible Bunkhouse tooltip sits clear of every City Name strip,
## above the build row and inside the viewport (HUD placement, not hover
## position).
func _board_a_tooltip_error(tooltip_rect: Rect2, build_grid: Control) -> String:
	if not tooltip_rect.has_area():
		return "board A has no visible Bunkhouse tooltip popup"
	var viewport_rect := Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size)
	if not viewport_rect.encloses(tooltip_rect):
		return "board A tooltip %s leaves the viewport %s" % [tooltip_rect, viewport_rect]
	var row_top := build_grid.get_global_rect().position.y
	if tooltip_rect.end.y > row_top + 0.5:
		return "board A tooltip bottom %.1f is not above the build row top %.1f" % [
			tooltip_rect.end.y, row_top]
	for node in build_grid.get_children():
		var button := node as Button
		if button == null or not button.is_visible_in_tree() \
				or str(button.get_meta("category", "")) != "city":
			continue
		var name_label := button.get_node_or_null("Name") as Label
		if name_label == null:
			return "board A City tile %s has no Name strip" % button.name
		if tooltip_rect.intersects(name_label.get_global_rect()):
			return "board A tooltip %s covers %s Name strip %s" % [
				tooltip_rect, button.name, name_label.get_global_rect()]
	return ""
func _capture_hpa1108_board_a(camera: Camera3D, revision: int,
		snapshot: Dictionary) -> bool:
	var main := get_node("Main") as Node3D
	var hud := get_node("Main/HUD")
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Control
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Control
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	var bunkhouse_tile := get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	var preview_box := main.get("_preview_box") as MeshInstance3D
	var rc_world := Vector3(SmokeHelpers.research_center().x, 0.0, SmokeHelpers.research_center().y)
	var rc_screen := camera.unproject_position(rc_world)
	if SmokeHelpers.default_view_clearance(camera, hud, rc_world) <= 0.0:
		_fail("board A: the Research Center click point is covered at the default framing")
		return false
	var menu_error := await SmokeHelpers.open_build_menu(get_tree(), bunkhouse_tile)
	if not menu_error.is_empty():
		_fail(menu_error)
		return false
	if str(main.get("_menu")) != "city" or not bunkhouse_tile.is_visible_in_tree():
		_fail("board A: the real City category click did not open the City submenu")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "Bunkhouse" or not bunkhouse_tile.button_pressed \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board A: the real Bunkhouse click did not arm placement without a command")
		return false
	var ground: Variant = main.call("_ground_target", rc_screen)
	if not (ground is Vector2):
		_fail("board A: the Research Center screen point has no ground target")
		return false
	var clicked := Vector2(ground)
	var preview: Dictionary = GrusBridge.placement_preview(
		"Bunkhouse", floori(clicked.x), floori(clicked.y))
	var expected_plate := str(preview.get("reject_text", ""))
	if bool(preview.get("valid", true)) or not expected_plate.begins_with("Can't build there: ") \
			or not expected_plate.contains("Research Center"):
		_fail("board A: the Research Center blocked-placement preview is not the named refusal: %s" % [preview])
		return false
	SmokeHelpers.push_mouse_click(get_tree(), rc_screen, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if command_status.text != expected_plate:
		_fail("board A: the blocked click did not print the sim refusal on the plate: %s != %s" % [
			command_status.text, expected_plate])
		return false
	if int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board A: the blocked click leaked a command revision")
		return false
	# A normal center hover is the harshest case for the engine's default
	# tooltip placement; the HUD itself must move the popup above the row.
	var tile_hover := InputEventMouseMotion.new()
	tile_hover.position = bunkhouse_tile.get_global_rect().get_center()
	get_tree().root.push_input(tile_hover)
	if not await _wait_until(func():
			return SmokeHelpers.hover_tooltip_text(bunkhouse_tile) == bunkhouse_tile.tooltip_text,
			5.0, "board A: the Bunkhouse tooltip never appeared on real hover"):
		return false
	if not await _wait_until(func():
			return _board_a_tooltip_error(
				_hover_tooltip_popup_rect(bunkhouse_tile), build_grid).is_empty(),
			2.0, "board A: a center tile hover tooltip did not settle above the City Name row"):
		return false
	await get_tree().process_frame
	var board_a_state := func() -> String:
		if str(main.get("_menu")) != "city" or not build_grid.is_visible_in_tree() \
				or root_row.is_visible_in_tree() or not back_button.is_visible_in_tree() \
				or heading.text != "BUILD / CITY":
			return "board A is not the City submenu: menu=%s heading=%s" % [
				main.get("_menu"), heading.text]
		if str(main.get("_placement_kind")) != "Bunkhouse" \
				or not bunkhouse_tile.button_pressed or not preview_box.visible:
			return "board A lost the armed Bunkhouse placement: placement=%s pressed=%s" % [
				main.get("_placement_kind"), bunkhouse_tile.button_pressed]
		if command_status.text != expected_plate:
			return "board A plate %s != refusal %s" % [command_status.text, expected_plate]
		if SmokeHelpers.hover_tooltip_text(bunkhouse_tile) != bunkhouse_tile.tooltip_text \
				or not bunkhouse_tile.tooltip_text.begins_with("Bunkhouse\n"):
			return "board A lost the Bunkhouse hover tooltip: %s" % [
				SmokeHelpers.hover_tooltip_text(bunkhouse_tile)]
		var tooltip_error := _board_a_tooltip_error(
			_hover_tooltip_popup_rect(bunkhouse_tile), build_grid)
		if not tooltip_error.is_empty():
			return tooltip_error
		if not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
			return "board A changed selection/camera: units=%s building=%s size=%.1f" % [
				main.get("selected_ids"), main.get("selected_building_id"), camera.size]
		if int(GrusBridge.command_feedback_revision()) != revision:
			return "board A leaked a command revision %d" % int(GrusBridge.command_feedback_revision())
		return ""
	var board_a_error := str(board_a_state.call())
	if board_a_error.is_empty():
		board_a_error = await _capture_board_pair("hpa-1108-board-a-city-tooltip", board_a_state)
	if not board_a_error.is_empty():
		_fail(board_a_error)
		return false
	print("HPA1108_BOARD_A menu=city placement=Bunkhouse tooltip=%s plate=[%s] captures=1280x720,1920x1080" % [
		bunkhouse_tile.tooltip_text.get_slice("\n", 0), command_status.text])
	# Right-click cancels placement without a command, Back restores root.
	SmokeHelpers.push_mouse_click(get_tree(), rc_screen, MOUSE_BUTTON_RIGHT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "" or preview_box.visible \
			or str(main.get("_menu")) != "city" \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board A right-click did not cancel placement cleanly: placement=%s menu=%s revision=%d/%d" % [
			main.get("_placement_kind"), main.get("_menu"),
			int(GrusBridge.command_feedback_revision()), revision])
		return false
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "root" or not root_row.is_visible_in_tree() \
			or build_grid.is_visible_in_tree() or back_button.is_visible_in_tree() \
			or heading.text != "BUILD" \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board A Back did not restore the root menu without a command: menu=%s heading=%s revision=%d/%d" % [
			main.get("_menu"), heading.text,
			int(GrusBridge.command_feedback_revision()), revision])
		return false
	if not await _wait_until(func():
			return SmokeHelpers.hover_tooltip_text(bunkhouse_tile) == "",
			2.0, "board A: the Bunkhouse tooltip survived leaving the tile"):
		return false
	return await _restore_capture_presentation(snapshot, main, camera)

## HPA-1108 Board B: the Defense submenu with Gun Turret armed near the North
## Gate — green footprint ghost with its painted sprite, the 8-cell range
## ring and "Range 8" chip, the placement plate and the research rate card.
## Capture-only.
func _capture_hpa1108_board_b(camera: Camera3D, revision: int,
		snapshot: Dictionary) -> bool:
	var main := get_node("Main") as Node3D
	var hud := get_node("Main/HUD")
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Control
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Control
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	var defense_button := get_node("Main/HUD/CommandPanel/RootRow/DefenseButton") as Button
	var gun_turret_tile := get_node("Main/HUD/CommandPanel/BuildGrid/GunTurretButton") as Button
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	var preview_box := main.get("_preview_box") as MeshInstance3D
	var preview_sprite := main.get_node("PlacementPreview/Body/Sprite") as Sprite3D
	var preview_ring := main.get_node("PlacementPreview/Body/RangeRing") as MeshInstance3D
	var preview_label := main.get_node("PlacementPreview/Body/RangeLabel") as Label3D
	var preview_chip := main.get_node("PlacementPreview/Body/RangeChip") as Sprite3D
	var research_label := main.get_node("HUD/ResearchPanel/ResearchLabel") as Label
	var north_gate := _ring_gate_view("north")
	if north_gate == null:
		_fail("board B: no live North Gate view")
		return false
	var gate_anchor := SmokeHelpers.footprint_anchor(north_gate)
	var turret_entry: Dictionary = (GrusBridge.catalogue_snapshot().get("buildings", {}) as Dictionary) \
		.get("GunTurret", {})
	var turret_range := float(turret_entry.get("range", 0.0))
	var turret_half := Vector2(
		float(turret_entry.get("width", 0.0)) * 0.5,
		float(turret_entry.get("height", 0.0)) * 0.5)
	if turret_range <= 0.0 or turret_half.x <= 0.0 or turret_half.y <= 0.0:
		_fail("board B: catalogue exposes no Gun Turret range or footprint")
		return false
	var anchor := Vector2i(-1, -1)
	for ring in range(2, 12):
		for dy in range(-ring, ring + 1):
			for dx in range(-ring, ring + 1):
				if maxi(absi(dx), absi(dy)) != ring:
					continue
				var candidate := gate_anchor + Vector2i(dx, dy)
				if bool(GrusBridge.placement_preview("GunTurret", candidate.x, candidate.y) \
						.get("valid", false)):
					anchor = candidate
					break
			if anchor.x >= 0:
				break
		if anchor.x >= 0:
			break
	if anchor.x < 0:
		_fail("board B: no valid Gun Turret anchor near the North Gate %s" % gate_anchor)
		return false
	if not await _minimap_center_cell(camera, anchor):
		return false
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "defense" or not gun_turret_tile.is_visible_in_tree():
		_fail("board B: the real Defense category click did not open its submenu")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), gun_turret_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "GunTurret" or not gun_turret_tile.button_pressed \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board B: the real GunTurret click did not arm placement without a command")
		return false
	var hover_point := Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25)
	var hover := InputEventMouseMotion.new()
	hover.position = camera.unproject_position(hover_point)
	get_tree().root.push_input(hover)
	await get_tree().process_frame
	await get_tree().process_frame
	var expected_place := "Placing Gun Turret: left-click to place, right-click or Esc to cancel"
	var expected_label := "Range %s" % String.num(turret_range, 1).trim_suffix(".0")
	var expected_center := Vector3(anchor.x + 1.0, 0.02, anchor.y + 1.0)
	var gate_world := north_gate.global_position
	var viewport_rect := Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size)
	var ring_centre := Vector3(anchor.x + 1.0, 0.0, anchor.y + 1.0)
	var board_b_state := func() -> String:
		var material := preview_box.material_override as StandardMaterial3D
		if str(main.get("_menu")) != "defense" or str(main.get("_placement_kind")) != "GunTurret" \
				or not gun_turret_tile.button_pressed or not gun_turret_tile.is_visible_in_tree() \
				or not back_button.is_visible_in_tree() or heading.text != "BUILD / DEFENSE" \
				or not preview_box.visible or material == null \
				or not (material.albedo_color.g > 0.7 and material.albedo_color.r < 0.5):
			return "board B lost the armed green-ghost state: menu=%s placement=%s tile=%s ghost=%s" % [
				main.get("_menu"), main.get("_placement_kind"), gun_turret_tile.is_visible_in_tree(),
				material.albedo_color if material != null else null]
		if not preview_box.position.is_equal_approx(expected_center):
			return "board B ghost is not on anchor %s: %s" % [anchor, preview_box.position]
		var sprite_texture := preview_sprite.texture as Texture2D
		if not preview_sprite.is_visible_in_tree() or sprite_texture == null \
				or sprite_texture.resource_path != BuildingView.painted_texture_path("GunTurret", "horizontal") \
				or not preview_ring.is_visible_in_tree() or preview_ring.material_override == null \
				or not preview_label.is_visible_in_tree() or preview_label.text != expected_label \
				or not preview_chip.is_visible_in_tree() or preview_chip.texture == null \
				or not preview_chip.billboard or not preview_chip.no_depth_test \
				or preview_chip.render_priority >= preview_label.render_priority \
				or not preview_label.no_depth_test:
			return "board B lost the Gun Turret ghost sprite/range ring/%s chip: sprite=%s ring=%s label=%s chip=%s" % [
				expected_label, sprite_texture.resource_path if sprite_texture != null else "",
				preview_ring.is_visible_in_tree(), preview_label.text,
				preview_chip.is_visible_in_tree() and preview_chip.texture != null]
		var preview_ring_material := preview_ring.material_override as ShaderMaterial
		var raw_ring_color = preview_ring_material.get_shader_parameter("ring_color")
		var ring_color := Color.WHITE
		if raw_ring_color is Color:
			ring_color = raw_ring_color
		var ring_dashes = preview_ring_material.get_shader_parameter("dashes")
		if not raw_ring_color is Color or ring_color.g <= ring_color.r + 0.2 \
				or ring_color.g <= ring_color.b + 0.2 or ring_color.a < 0.5 \
				or not (ring_dashes is float or ring_dashes is int) or float(ring_dashes) < 60.0:
			return "board B range ring is not the fine green dashed ring: color=%s dashes=%s" % [
				raw_ring_color, ring_dashes]
		var ghost_rect := _node_projected_rect(camera, preview_sprite)
		var chip_rect := _billboard_sprite_screen_rect(camera, preview_chip)
		if not ghost_rect.has_area() or not chip_rect.has_area() \
				or chip_rect.intersects(ghost_rect):
			return "board B %s chip %s covers the ghost sprite %s" % [
				expected_label, chip_rect, ghost_rect]
		if command_status.text != expected_place:
			return "board B plate %s != %s" % [command_status.text, expected_place]
		if not research_label.is_visible_in_tree() \
				or SmokeHelpers.research_label_rate_points_per_second(research_label.text) <= 0.0 \
				or not research_label.text.contains("points/s"):
			return "board B research card does not show the rate line: %s" % research_label.text
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
			return "board B camera size %.1f is not the %.1f default" % [camera.size, INITIAL_CAMERA_SIZE]
		var focus: Vector2 = main.call("_camera_focus")
		if focus.distance_to(Vector2(anchor.x + 0.5, anchor.y + 0.5)) > 0.01:
			return "board B camera focus left the anchor cell: %s" % [focus]
		if SmokeHelpers.default_view_clearance(camera, hud, hover_point) <= 0.0:
			return "board B hover point is not clear of the HUD"
		if camera.is_position_behind(gate_world) \
				or not viewport_rect.has_point(camera.unproject_position(gate_world)):
			return "board B North Gate is not in frame at %s" % camera.unproject_position(gate_world)
		for ring_point in [ring_centre,
				ring_centre + Vector3(turret_half.x + turret_range, 0.0, 0.0),
				ring_centre + Vector3(-turret_half.x - turret_range, 0.0, 0.0),
				ring_centre + Vector3(0.0, 0.0, turret_half.y + turret_range),
				ring_centre + Vector3(0.0, 0.0, -turret_half.y - turret_range)]:
			if camera.is_position_behind(ring_point) \
					or not viewport_rect.has_point(camera.unproject_position(ring_point)):
				return "board B range ring point %s leaves the frame" % ring_point
		if int(GrusBridge.command_feedback_revision()) != revision:
			return "board B leaked a command revision %d" % int(GrusBridge.command_feedback_revision())
		return ""
	var board_b_error := str(board_b_state.call())
	if board_b_error.is_empty():
		board_b_error = await _capture_board_pair("hpa-1108-board-b-tower-north-gate", board_b_state)
	if not board_b_error.is_empty():
		_fail(board_b_error)
		return false
	print("HPA1108_BOARD_B menu=defense placement=GunTurret anchor=%s gate=%s label=[%s] plate=[%s] research=[%s] captures=1280x720,1920x1080" % [
		anchor, gate_anchor, preview_label.text, command_status.text,
		research_label.text.get_slice("\n", 1)])
	# Right-click cancels placement while keeping Defense open; Back returns root.
	SmokeHelpers.push_mouse_click(get_tree(), hover.position, MOUSE_BUTTON_RIGHT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_placement_kind")) != "" or preview_box.visible \
			or str(main.get("_menu")) != "defense" \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board B right-click did not cancel placement while keeping Defense open or leaked a command")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "root" or not root_row.is_visible_in_tree() \
			or build_grid.is_visible_in_tree() or back_button.is_visible_in_tree() \
			or int(GrusBridge.command_feedback_revision()) != revision:
		_fail("board B Back did not restore the root menu without a command: menu=%s root_row=%s build_grid=%s back=%s revision=%d/%d" % [
			main.get("_menu"), root_row.is_visible_in_tree(), build_grid.is_visible_in_tree(),
			back_button.is_visible_in_tree(), int(GrusBridge.command_feedback_revision()), revision])
		return false
	return await _restore_capture_presentation(snapshot, main, camera)

## HPA-1108 world-art frames at the authored 27 default zoom: the city
## interior at match start, the North Gate run, a ring corner, the west
## (vertical) Gate and a ruin cluster. Every frame is proven by live-view
## state (shapes, painted sprites, gatehouse/range) and the camera is restored
## exactly afterwards. Capture-only.
func _capture_hpa1108_world(camera: Camera3D, revision: int,
		snapshot: Dictionary) -> bool:
	var main := get_node("Main") as Node3D
	var hud := get_node("Main/HUD")
	var command_status := get_node("Main/HUD/CommandStatus") as Label
	var viewport_rect := Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size)
	var saved_transform: Transform3D = snapshot["camera_transform"]
	if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
		_fail("world captures need the %.1f default zoom, camera is at %.1f" % [
			INITIAL_CAMERA_SIZE, camera.size])
		return false
	# The world frames are art checks: show the live bridge mirror on the plate
	# and release the menu focus ring before capturing; the block's snapshot
	# restore puts both back at entry.
	command_status.text = str(GrusBridge.command_feedback())
	var focus_owner := get_viewport().gui_get_focus_owner()
	if focus_owner != null:
		focus_owner.release_focus()
	await get_tree().process_frame
	# City interior at match start: the opening framing around the core,
	# proving every ground cell in frame is explored (no black fog inside).
	var rc_world := Vector3(SmokeHelpers.research_center().x, 0.0, SmokeHelpers.research_center().y)
	var city_state := func() -> String:
		if not camera.global_transform.is_equal_approx(saved_transform):
			return "city-start capture is not at the opening camera"
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision \
				or command_status.text != str(GrusBridge.command_feedback()) \
				or get_viewport().gui_get_focus_owner() != null:
			return "city-start capture left the clean Playing presentation: menu=%s placement=%s plate=%s" % [
				main.get("_menu"), main.get("_placement_kind"), command_status.text]
		if SmokeHelpers.default_view_clearance(camera, hud, rc_world) <= 0.0:
			return "city-start capture lost the Research Center framing"
		var snap: Dictionary = GrusBridge.visibility_snapshot()
		var half := get_viewport().get_visible_rect().size * 0.5
		for screen in [Vector2.ZERO, Vector2(half.x * 2.0, 0.0),
				Vector2(half.x * 2.0, half.y * 2.0), Vector2(0.0, half.y * 2.0), half]:
			var origin := camera.project_ray_origin(screen)
			var direction := camera.project_ray_normal(screen)
			if absf(direction.y) < 0.0001:
				return "city-start capture ground ray missed at %s" % screen
			var hit := origin + direction * (-origin.y / direction.y)
			if _cell_state(snap, Vector2i(floori(hit.x), floori(hit.z))) <= 0:
				return "city-start capture shows unexplored ground at %s" % hit
		return ""
	var error := str(city_state.call())
	if error.is_empty():
		error = await SmokeHelpers.capture_pair(get_tree(), "hpa-1108-world-city-start", city_state)
	if not error.is_empty():
		_fail(error)
		return false
	# North Gate run: horizontal gatehouse between horizontal wall runs.
	var north_gate := _ring_gate_view("north")
	if north_gate == null:
		_fail("world captures: no live North Gate view")
		return false
	var north_cell := SmokeHelpers.footprint_anchor(north_gate)
	var north_world := north_gate.global_position
	var north_state := func() -> String:
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision:
			return "north-gate capture left the clean Playing state"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
				or not _camera_at_cell(main, north_cell):
			return "north-gate capture camera left %s at size %.1f focus=%s" % [
				north_cell, camera.size, main.call("_camera_focus")]
		var gate := _ring_gate_view("north")
		if gate == null or not gate.is_visible_in_tree():
			return "north-gate capture lost its visible North Gate view"
		if str(gate.get("wall_shape")) != "horizontal":
			return "north-gate Gate is %s, expected horizontal" % str(gate.get("wall_shape"))
		var gate_error := SmokeHelpers.building_model_error(gate, "Gate", true)
		if not gate_error.is_empty():
			return gate_error
		for dx in [-1, 1]:
			var wall := _structure_view_at(north_cell + Vector2i(dx, 0))
			if wall == null or str(wall.get_meta("building_kind", "")) != "Wall" \
					or str(wall.get("wall_shape")) != "horizontal" \
					or not wall.is_visible_in_tree():
				return "north-gate run wall at %s is not a visible horizontal Wall" % [north_cell + Vector2i(dx, 0)]
			var wall_error := SmokeHelpers.building_model_error(wall, "Wall", true)
			if not wall_error.is_empty():
				return wall_error
		if camera.is_position_behind(north_world) \
				or not viewport_rect.has_point(camera.unproject_position(north_world)):
			return "north-gate capture lost the North Gate in frame"
		return ""
	error = await _capture_world_pair("hpa-1108-world-north-gate", camera, north_cell, north_state)
	if not error.is_empty():
		_fail(error)
		return false
	# Ring corner: the corner tile with its horizontal and vertical neighbours.
	var ring_bounds := _ring_bounds()
	var corner_cell := Vector2i(ring_bounds.position.x, ring_bounds.position.y)
	var corner_state := func() -> String:
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision:
			return "ring-corner capture left the clean Playing state"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
				or not _camera_at_cell(main, corner_cell):
			return "ring-corner capture camera left %s at size %.1f" % [corner_cell, camera.size]
		var corner := _structure_view_at(corner_cell)
		if corner == null or not corner.is_visible_in_tree() \
				or str(corner.get_meta("building_kind", "")) != "Wall" \
				or str(corner.get("wall_shape")) != "corner":
			return "ring corner at %s is not a visible corner Wall" % corner_cell
		var corner_error := SmokeHelpers.building_model_error(corner, "Wall", true)
		if not corner_error.is_empty():
			return corner_error
		for neighbour in [[Vector2i(1, 0), "horizontal"], [Vector2i(0, 1), "vertical"]]:
			var delta: Vector2i = neighbour[0]
			var cell := corner_cell + delta
			var view := _structure_view_at(cell)
			if view == null or not view.is_visible_in_tree() \
					or str(view.get("wall_shape")) != str(neighbour[1]):
				return "ring corner neighbour %s is not a visible %s Wall" % [cell, neighbour[1]]
			var neighbour_error := SmokeHelpers.building_model_error(view, "Wall", true)
			if not neighbour_error.is_empty():
				return neighbour_error
		if camera.is_position_behind(corner.global_position) \
				or not viewport_rect.has_point(camera.unproject_position(corner.global_position)):
			return "ring-corner capture lost the corner tile in frame"
		return ""
	error = await _capture_world_pair("hpa-1108-world-ring-corner", camera, corner_cell, corner_state)
	if not error.is_empty():
		_fail(error)
		return false
	# West Gate: the vertical gatehouse between vertical wall runs.
	var west_gate := _ring_gate_view("west")
	if west_gate == null:
		_fail("world captures: no live west Gate view")
		return false
	var west_cell := SmokeHelpers.footprint_anchor(west_gate)
	var west_world := west_gate.global_position
	var west_state := func() -> String:
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision:
			return "west-gate capture left the clean Playing state"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
				or not _camera_at_cell(main, west_cell):
			return "west-gate capture camera left %s at size %.1f" % [west_cell, camera.size]
		var gate := _ring_gate_view("west")
		if gate == null or not gate.is_visible_in_tree():
			return "west-gate capture lost its visible west Gate view"
		if str(gate.get("wall_shape")) != "vertical":
			return "west Gate is %s, expected vertical" % str(gate.get("wall_shape"))
		var gate_error := SmokeHelpers.building_model_error(gate, "Gate", true)
		if not gate_error.is_empty():
			return gate_error
		for dy in [-1, 1]:
			var wall := _structure_view_at(west_cell + Vector2i(0, dy))
			if wall == null or str(wall.get_meta("building_kind", "")) != "Wall" \
					or str(wall.get("wall_shape")) != "vertical" or not wall.is_visible_in_tree():
				return "west-gate run wall at %s is not a visible vertical Wall" % [west_cell + Vector2i(0, dy)]
			var wall_error := SmokeHelpers.building_model_error(wall, "Wall", true)
			if not wall_error.is_empty():
				return wall_error
		if camera.is_position_behind(west_world) \
				or not viewport_rect.has_point(camera.unproject_position(west_world)):
			return "west-gate capture lost the west Gate in frame"
		return ""
	error = await _capture_world_pair("hpa-1108-world-west-gate", camera, west_cell, west_state)
	if not error.is_empty():
		_fail(error)
		return false
	# Ruin cluster: the bridge obstacle rect nearest the Research Center — the
	# authored ruin inside the explored city interior.
	var ruin_rects: PackedInt32Array = GrusBridge.obstacle_rects()
	if ruin_rects.is_empty() or ruin_rects.size() % 4 != 0:
		_fail("world captures: obstacle_rects is not a flat ruin-rectangle list")
		return false
	var rc_point := SmokeHelpers.research_center()
	var ruin_index := -1
	var ruin_cell := Vector2i(-1, -1)
	var best_distance := INF
	for index in range(0, ruin_rects.size(), 4):
		var min_cell := Vector2i(ruin_rects[index], ruin_rects[index + 1])
		var max_cell := Vector2i(ruin_rects[index + 2], ruin_rects[index + 3])
		var cells := max_cell - min_cell + Vector2i.ONE
		var centre := Vector2(min_cell.x + cells.x * 0.5, min_cell.y + cells.y * 0.5)
		var distance := centre.distance_to(rc_point)
		if distance < best_distance:
			best_distance = distance
			ruin_index = index / 4
			ruin_cell = Vector2i(floori(centre.x), floori(centre.y))
	if ruin_index < 0:
		_fail("world captures: no ruin cluster found")
		return false
	var ruin_path := "Main/Battlefield/Ruins/Ruin%d" % ruin_index
	var ruin_state := func() -> String:
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision:
			return "ruins capture left the clean Playing state"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
				or not _camera_at_cell(main, ruin_cell):
			return "ruins capture camera left %s at size %.1f" % [ruin_cell, camera.size]
		var ruin := get_node_or_null(ruin_path) as Node3D
		if ruin == null or not ruin.is_visible_in_tree():
			return "ruins capture lost its explored ruin cluster %d" % ruin_index
		var sprites := ruin.find_children("*", "Sprite3D", true, false)
		var ruin_texture: Texture2D = null
		if sprites.size() == 1:
			ruin_texture = (sprites[0] as Sprite3D).texture as Texture2D
		if ruin_texture == null or not ruin_texture.resource_path.contains("/painted/ruin_"):
			return "ruins capture lost its painted 4x4 ruin sprite"
		if camera.is_position_behind(ruin.global_position) \
				or not viewport_rect.has_point(camera.unproject_position(ruin.global_position)):
			return "ruins capture lost the ruin cluster in frame"
		return ""
	error = await _capture_world_pair("hpa-1108-world-ruins", camera, ruin_cell, ruin_state)
	if not error.is_empty():
		_fail(error)
		return false
	return await _restore_capture_presentation(snapshot, main, camera)

## Whether the controller's camera ground focus is the center of `cell`.
func _camera_at_cell(main: Node, cell: Vector2i) -> bool:
	var focus: Vector2 = main.call("_camera_focus")
	return focus.distance_to(Vector2(float(cell.x) + 0.5, float(cell.y) + 0.5)) <= 0.01

## HPA-1108 acceptance captures: Board A, Board B and the default-zoom world
## frames. Called only when GRUS_CAPTURE_DIR is set on a windowed run. Each
## block restores the entry presentation snapshot; the fixed driver is
## stopped for the whole block so capture wall time cannot advance gameplay.
func _capture_hpa1108_states(camera: Camera3D) -> bool:
	var main := get_node("Main") as Node3D
	var revision := int(GrusBridge.command_feedback_revision())
	if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
		_fail("HPA-1108 captures start at camera size %.1f, not the %.1f default" % [
			camera.size, INITIAL_CAMERA_SIZE])
		return false
	var snapshot := _capture_presentation_snapshot(main, camera)
	var app := get_node("/root/BevyAppSingleton") as Node
	if app == null or not bool(snapshot["physics_processing"]):
		_fail("HPA-1108 captures require the running fixed driver to freeze")
		return false
	# Stop the fixed driver (presentation and GUI keep processing) so no
	# capture frame can advance the sim; the sim tick is asserted unchanged.
	app.set_physics_process(false)
	# Park the real pointer mid-window so a pointer resting on a window edge
	# cannot edge-pan the camera while the capture block runs.
	get_viewport().warp_mouse(get_viewport().get_visible_rect().size * 0.5)
	await get_tree().process_frame
	await get_tree().process_frame
	if int(GrusBridge.sim_tick()) != int(snapshot["sim_tick"]):
		_fail("HPA-1108 captures advanced the sim tick during the freeze: %d -> %d" % [
			int(snapshot["sim_tick"]), int(GrusBridge.sim_tick())])
		return false
	if not await _capture_hpa1108_board_a(camera, revision, snapshot):
		return false
	if not await _capture_hpa1108_board_b(camera, revision, snapshot):
		return false
	if not await _capture_hpa1108_world(camera, revision, snapshot):
		return false
	if not await _restore_capture_presentation(snapshot, main, camera):
		return false
	if int(GrusBridge.sim_tick()) != int(snapshot["sim_tick"]):
		_fail("HPA-1108 captures advanced the sim tick: %d -> %d" % [
			int(snapshot["sim_tick"]), int(GrusBridge.sim_tick())])
		return false
	if not is_equal_approx(Engine.time_scale, float(snapshot["time_scale"])):
		_fail("HPA-1108 captures changed the sim time scale: %f -> %f" % [
			float(snapshot["time_scale"]), Engine.time_scale])
		return false
	app.set_physics_process(true)
	if not app.is_physics_processing():
		_fail("HPA-1108 captures did not resume the fixed driver")
		return false
	print("HPA1108_CAPTURES boards=city-tooltip-blocked-plate,tower-north-gate world=city-start,north-gate,ring-corner,west-gate,ruins captures=1280x720,1920x1080")
	return true

## Snapshot of pre-restart progress used as restart evidence by
## `_capture_ring_after_restart`: taken immediately before the real Restart.
func _ring_restart_evidence() -> Dictionary:
	var rc := _building_view(1)
	var wave: Dictionary = GrusBridge.wave_snapshot()
	return {
		"research_points": float(GrusBridge.research_snapshot().get("points", 0.0)),
		"wave": int(wave.get("wave", 0)),
		"wave_elapsed_seconds": float(wave.get("elapsed_seconds", 0.0)),
		"research_center_instance": rc.get_instance_id() if rc != null else 0,
	}

## Proves the live Playing match was reseeded by a real restart: the pre
## restart progress was non-trivial, research/wave clocks reset, the fixture
## census matches 4/397/30, no lost gates survived and the Research Center is
## a new view instance.
func _ring_restart_state_error(evidence: Dictionary) -> String:
	for key in ["research_points", "wave", "wave_elapsed_seconds", "research_center_instance"]:
		if not evidence.has(key):
			return "restart evidence is missing %s" % key
	var pre_research := float(evidence["research_points"])
	var pre_wave := int(evidence["wave"])
	var pre_elapsed := float(evidence["wave_elapsed_seconds"])
	var pre_rc := int(evidence["research_center_instance"])
	if pre_research <= 0.0 and pre_wave <= 0 and pre_elapsed <= 1.0:
		return "restart evidence has no pre-restart progress to reset: research=%.1f wave=%d elapsed=%.1f" % [
			pre_research, pre_wave, pre_elapsed]
	var phase := str(GrusBridge.session_snapshot().get("phase", ""))
	if phase != "Playing":
		return "restart capture is not in the reopened Playing match: %s" % phase
	var research: Dictionary = GrusBridge.research_snapshot()
	var post_research := float(research.get("points", -1.0))
	var research_limit := maxf(5.0, pre_research * 0.05)
	if post_research < 0.0 or post_research > research_limit:
		return "restart evidence: research did not reset from pre %.1f to near zero (now %.1f)" % [
			pre_research, post_research]
	var wave: Dictionary = GrusBridge.wave_snapshot()
	if wave.is_empty():
		return "restart evidence: wave snapshot is missing"
	if int(wave.get("wave", -1)) != 0 or int(wave.get("next_wave", -1)) != 1:
		return "restart evidence: wave did not reset to the first-wave prep: %s" % [wave]
	if not (wave.get("incoming_zones", []) as Array).is_empty() \
			or int(wave.get("live_aliens", -1)) != 0:
		return "restart evidence: reset match has incoming zones or live aliens: %s" % [wave]
	var post_elapsed := float(wave.get("elapsed_seconds", -1.0))
	if post_elapsed < 0.0 or post_elapsed > 30.0 \
			or (pre_elapsed > 1.0 and post_elapsed >= pre_elapsed):
		return "restart evidence: match clock did not reset (pre %.1f, now %.1f)" % [
			pre_elapsed, post_elapsed]
	var rc := _building_view(1)
	if rc == null or not rc.is_visible_in_tree() \
			or str(rc.get_meta("building_kind", "")) != "ResearchCenter":
		return "restart evidence: reseeded Research Center view is missing"
	if pre_rc != 0 and rc.get_instance_id() == pre_rc:
		return "restart evidence: Research Center view was not reseeded"
	var building_count := get_tree().get_nodes_in_group("building_views").size()
	var unit_count := get_tree().get_nodes_in_group("unit_views").size()
	var resource_count := get_tree().get_nodes_in_group("resource_views").size()
	if building_count != SmokeHelpers.survival_building_count() \
			or unit_count != 4 or resource_count != SmokeHelpers.resource_count():
		return "restart evidence: fixture census is %d units/%d buildings/%d resources" % [
			unit_count, building_count, resource_count]
	if not GrusBridge.lost_gate_cells().is_empty():
		return "restart evidence: lost gates survived the restart"
	return ""

## HPA-1108 restart acceptance capture: after the real Restart reopens the
## match, the reseeded ring is captured at the ring corner on the authored 27
## default zoom (corner plus its horizontal and vertical neighbours in one
## frame), then the pre-capture camera framing is restored exactly.
## Capture-only: `restart_evidence` is the pre-restart progress snapshot; the
## predicate proves the captured state is the reset reseeded fixture.
func _capture_ring_after_restart(camera: Camera3D, restart_evidence: Dictionary = {}) -> bool:
	var main := get_node("Main") as Node3D
	var revision := int(GrusBridge.command_feedback_revision())
	# Park the real pointer mid-window so a pointer resting on a window edge
	# cannot edge-pan the camera while the restart capture runs.
	get_viewport().warp_mouse(get_viewport().get_visible_rect().size * 0.5)
	await get_tree().process_frame
	await get_tree().process_frame
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing" \
				and not (get_node("Main/HUD/SessionBackdrop") as CanvasItem).visible,
			5.0, "the restarted match never returned to Playing for the ring capture"):
		return false
	var restart_error := _ring_restart_state_error(restart_evidence)
	if not restart_error.is_empty():
		_fail(restart_error)
		return false
	var snapshot := _capture_presentation_snapshot(main, camera)
	var app := get_node("/root/BevyAppSingleton") as Node
	if app == null or not bool(snapshot["physics_processing"]):
		_fail("restart capture requires the running fixed driver to freeze")
		return false
	# Stop the fixed driver so no capture frame can advance the sim.
	app.set_physics_process(false)
	if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
		if not await SmokeHelpers.wheel_to_camera_size(get_tree(), camera, INITIAL_CAMERA_SIZE):
			_fail("ring-after-restart capture could not reach the %.1f default zoom by real wheel input" % INITIAL_CAMERA_SIZE)
			return false
	var ring_bounds := _ring_bounds()
	var corner_cell := Vector2i(ring_bounds.position.x, ring_bounds.position.y)
	var corner_state := func() -> String:
		if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
				or not (main.get("selected_ids") as Array).is_empty() \
				or int(main.get("selected_building_id")) != -1 \
				or int(GrusBridge.command_feedback_revision()) != revision:
			return "ring-after-restart capture left the clean Playing state"
		if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
				or not _camera_at_cell(main, corner_cell):
			return "ring-after-restart capture camera left %s at size %.1f" % [corner_cell, camera.size]
		var restart_state_error := _ring_restart_state_error(restart_evidence)
		if not restart_state_error.is_empty():
			return restart_state_error
		var ring_error := _ring_shape_error()
		if not ring_error.is_empty():
			return ring_error
		var corner := _structure_view_at(corner_cell)
		if corner == null or not corner.is_visible_in_tree() \
				or str(corner.get_meta("building_kind", "")) != "Wall" \
				or str(corner.get("wall_shape")) != "corner":
			return "re-seeded ring corner %s is not a visible corner Wall" % corner_cell
		var corner_error := SmokeHelpers.building_model_error(corner, "Wall", true)
		if not corner_error.is_empty():
			return corner_error
		for neighbour in [[Vector2i(1, 0), "horizontal"], [Vector2i(0, 1), "vertical"]]:
			var delta: Vector2i = neighbour[0]
			var view := _structure_view_at(corner_cell + delta)
			if view == null or not view.is_visible_in_tree() \
					or str(view.get("wall_shape")) != str(neighbour[1]):
				return "re-seeded ring neighbour %s is not a visible %s Wall" % [
					corner_cell + delta, neighbour[1]]
			var neighbour_error := SmokeHelpers.building_model_error(view, "Wall", true)
			if not neighbour_error.is_empty():
				return neighbour_error
		return ""
	var error: String = await _capture_world_pair("hpa-1108-world-ring-after-restart", camera, corner_cell, corner_state)
	if not error.is_empty():
		_fail(error)
		return false
	if not await _restore_capture_presentation(snapshot, main, camera):
		return false
	if int(GrusBridge.sim_tick()) != int(snapshot["sim_tick"]) \
			or not is_equal_approx(Engine.time_scale, float(snapshot["time_scale"])):
		_fail("restart capture advanced the sim state during the freeze: tick %d -> %d, time scale %f -> %f" % [
			int(snapshot["sim_tick"]), int(GrusBridge.sim_tick()),
			float(snapshot["time_scale"]), Engine.time_scale])
		return false
	app.set_physics_process(true)
	if not app.is_physics_processing():
		_fail("restart capture did not resume the fixed driver")
		return false
	print("HPA1108_RING_AFTER_RESTART corner=%s pre_research=%.1f pre_elapsed=%.1f pre_wave=%d fixture=4/%d/%d captures=1280x720,1920x1080" % [
		corner_cell, float(restart_evidence.get("research_points", 0.0)),
		float(restart_evidence.get("wave_elapsed_seconds", 0.0)),
		int(restart_evidence.get("wave", 0)),
		SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count()])
	return true

func _move_scout(unit_id: int, target: Vector2, what: String) -> bool:
	var revision_before := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([unit_id]), target):
		_fail("%s: move was not queued" % what)
		return false
	return await _wait_until(_accepted_since.bind(revision_before), 10.0,
			"%s: move was not accepted by the sim" % what)

## One fog cell's state out of a visibility snapshot dict: row stride is the
## snapshot's own width, the declared height bounds the row, and the packed
## payload must cover width*height — out-of-range cells read -1 so every
## equality check below fails loudly instead of indexing past the payload.
func _cell_state(snap: Dictionary, cell: Vector2i) -> int:
	var width := int(snap.get("width", 0))
	var height := int(snap.get("height", 0))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if width <= 0 or height <= 0 or cell.x < 0 or cell.y < 0 \
			or cell.x >= width or cell.y >= height \
			or states.size() < width * height:
		return -1
	return states[cell.y * width + cell.x]

## Fog overlay buffers are authoritative only once every visibility
## consumer — the fog overlay, the ruins reveal and the minimap bitmap —
## has consumed the same live visibility revision; each records `_revision`
## only after validating and applying the payload. A marching scout keeps
## the revision ticking ahead of them. Returns the snapshot the consumers
## actually rendered, or {} after a loud failure.
func _settled_fog_snapshot(where: String) -> Dictionary:
	var fog := get_node("Main/Battlefield/FogOfWar")
	var ruins := get_node("Main/Battlefield/Ruins")
	var minimap := get_node("Main/HUD/Minimap")
	for _attempt in range(8):
		var synced := func() -> bool:
			var revision := int(GrusBridge.visibility_revision())
			return revision >= 0 \
					and int(fog.get("_revision")) == revision \
					and int(ruins.get("_revision")) == revision \
					and int(minimap.get("_revision")) == revision
		if not await _wait_until(synced, 30.0,
				"%s: visibility consumers never consumed the bridge revision" % where):
			return {}
		var snap: Dictionary = GrusBridge.visibility_snapshot()
		if int(snap.get("revision", -1)) == int(fog.get("_revision")):
			return snap
		# The revision moved during the read; the next attempt catches up.
	_fail("%s: visibility snapshot never matched the consumed fog revision" % where)
	return {}

## Asserts the fog overlay's packed buffers mirror a settled snapshot
## exactly. The buffer-layout contract itself lives in
## SmokeHelpers.fog_overlay_error — shared with reset_test.
func _assert_fog_overlay(where: String, snap: Dictionary) -> bool:
	var error := SmokeHelpers.fog_overlay_error(where, get_node("Main/Battlefield/FogOfWar"), snap)
	if not error.is_empty():
		_fail(error)
		return false
	return true

## One live view's expected minimap point, recomputed from world position
## the way the minimap documents it (map x/z -> minimap x/y, clamped to the
## bitmap) — independent of the minimap's own _point_of so a wrong axis,
## clamp or stale array cannot round-trip unnoticed.
func _expected_minimap_point(view: Node3D, dims: Vector2i) -> Vector2:
	return Vector2(
		clampf(view.global_position.x, 0.0, float(dims.x) - 1.0),
		clampf(view.global_position.z, 0.0, float(dims.y) - 1.0))

## Counts a marker array into a {point: count} map so co-located views stay
## distinguishable — a plain set would silently dedupe them.
func _marker_counts(points: PackedVector2Array) -> Dictionary:
	var counts := {}
	for point in points:
		counts[point] = int(counts.get(point, 0)) + 1
	return counts

## Overlay blockers for minimap framebuffer sampling, in control-local
## pixels: _draw stacks marker discs, wave/hit ping rings and the camera
## viewport polyline ON TOP of the fog texture, so a representative cell
## under one of them reads overlay colour and fails a correct render.
## Returns {"discs": [[centre, blocked_radius], ...], "segments": [[a, b],
## ...]} — radii already include the margin covering line width and GPU
## filter bleed.
func _minimap_overlay_blockers(minimap: Control, dims: Vector2i) -> Dictionary:
	var size: Vector2 = minimap.size
	var to_local := func(point: Vector2) -> Vector2:
		return Vector2(point.x / float(dims.x) * size.x,
			point.y / float(dims.y) * size.y)
	const MARGIN := 2.0
	var unit := maxf(minf(size.x / float(dims.x), size.y / float(dims.y)), 0.1)
	var discs: Array = []
	for key in ["_resource_points", "_enemy_points", "_friendly_points"]:
		var radius := (1.5 if key == "_resource_points" else 2.0) * unit + MARGIN
		for point in minimap.get(key):
			discs.append([to_local.call(point), radius])
	# Wave pings draw a 1.6u disc plus a 5u ring; hit pings draw a ring out
	# to 8u — each blocks its whole outer envelope.
	for point in minimap.get("incoming_ping_points"):
		discs.append([to_local.call(point), 5.0 * unit + MARGIN])
	var now := Time.get_ticks_msec()
	for ping in minimap.get("_hit_pings"):
		if int(ping.get("until", 0)) > now:
			discs.append([to_local.call(ping["cell"]), 8.5 * unit + MARGIN])
	var segments: Array = []
	var corners: PackedVector2Array = minimap.call("_camera_ground_corners")
	if corners.size() == 4:
		for i in 4:
			segments.append([to_local.call(corners[i]),
				to_local.call(corners[(i + 1) % 4])])
	return {"discs": discs, "segments": segments, "margin": MARGIN,
		"size": size, "dims": dims}

## Whether a fog cell's framebuffer sample point clears every overlay
## blocker: outside each disc's blocked radius and more than MARGIN from
## every camera polyline segment.
func _minimap_sample_clear(blockers: Dictionary, cell: Vector2i) -> bool:
	var dims: Vector2i = blockers["dims"]
	var size: Vector2 = blockers["size"]
	var sample := Vector2(
		(float(cell.x) + 0.5) / float(dims.x) * size.x,
		(float(cell.y) + 0.5) / float(dims.y) * size.y)
	for disc in blockers["discs"]:
		if sample.distance_to(disc[0]) <= disc[1]:
			return false
	for segment in blockers["segments"]:
		var a: Vector2 = segment[0]
		var ab: Vector2 = segment[1] - a
		var t := clampf((sample - a).dot(ab) / maxf(ab.length_squared(), 0.0001), 0.0, 1.0)
		if sample.distance_to(a + ab * t) <= float(blockers["margin"]):
			return false
	return true

## Rendered-state contract for the minimap: the fog bitmap's pixels must
## match the authoritative states at a representative cell of EVERY palette
## entry — in the CPU _image, in the _texture handed to the renderer, and in
## the framebuffer pixels the display actually presents — and each marker
## array must equal the points independently recomputed from the live views
## at the positions _draw submitted. Call while the sim is paused so moving
## contributors cannot straddle the read.
func _assert_minimap_rendered_state(where: String, minimap: Control, snap: Dictionary) -> bool:
	# Opt in to the draw telemetry the marker/rect asserts below read; the
	# flag stays on for the rest of the smoke — this scene IS the consumer.
	# The redraw flush is unconditional: it guarantees a _draw ran with the
	# flag on before any telemetry read. frame_post_draw never fires under
	# --headless, so headless flushes through process frames instead — the
	# canvas draw pass still runs every frame there.
	minimap.set("debug_draw_telemetry", true)
	minimap.queue_redraw()
	if DisplayServer.get_name() == "headless":
		for _frame in 3:
			await get_tree().process_frame
	else:
		await RenderingServer.frame_post_draw
	var image: Image = minimap.get("_image")
	var dims := SmokeHelpers.map_dims()
	if image == null or image.get_width() != dims.x or image.get_height() != dims.y:
		_fail("%s: minimap fog image is missing or not the live %dx%d layout" % [
			where, dims.x, dims.y])
		return false
	var consts: Dictionary = (minimap.get_script() as Script).get_script_constant_map()
	var palette := {
		0: consts.get("COLOR_UNEXPLORED", Color(0, 0, 0)),
		1: consts.get("COLOR_EXPLORED", Color(0, 0, 0)),
		2: consts.get("COLOR_VISIBLE", Color(0, 0, 0)),
	}
	# One representative INTERIOR cell per fog state present in the snapshot;
	# every palette entry must appear or the check would silently skip a
	# state. Interior means the full 3x3 block shares the state: the
	# framebuffer readback samples through the GPU's linear filter, and at
	# the framed minimap's 0.75x minification a single pixel blends the
	# neighbouring texels on BOTH axes — diagonals included — so a rep on
	# any state boundary (or beside one) fails for the wrong reason
	# (verified under llvmpipe). Every candidate must also sit clear of
	# the overlays _draw stacks on the fog bitmap — a marker disc, ping
	# ring or camera-outline cell reads overlay colour, not the palette.
	# The fallback pass keeps a degenerate all-edge state checkable, still
	# overlay-clear.
	var blockers := _minimap_overlay_blockers(minimap, dims)
	var reps := {}
	for want_interior in [true, false]:
		for y in dims.y:
			for x in dims.x:
				var cell := Vector2i(x, y)
				var state := _cell_state(snap, cell)
				if state < 0 or state > 2 or reps.has(state):
					continue
				if want_interior:
					var interior := true
					for dy in range(-1, 2):
						for dx in range(-1, 2):
							if (dx != 0 or dy != 0) \
									and _cell_state(snap, cell + Vector2i(dx, dy)) != state:
								interior = false
								break
						if not interior:
							break
					if not interior:
						continue
				if not _minimap_sample_clear(blockers, cell):
					continue
				reps[state] = cell
		if reps.size() == 3:
			break
	for state in [0, 1, 2]:
		if not reps.has(state):
			_fail("%s: snapshot has no state-%d cell clear of minimap overlays to check rendered fog against" % [where, state])
			return false
		var cell: Vector2i = reps[state]
		var pixel := image.get_pixel(cell.x, cell.y)
		var want: Color = palette[state]
		# RGB8 quantization moves each channel by at most ~0.002.
		if absf(pixel.r - want.r) > 0.01 or absf(pixel.g - want.g) > 0.01 \
				or absf(pixel.b - want.b) > 0.01:
			_fail("%s: minimap fog pixel at %s is %s but state %d wants %s" % [
				where, cell, pixel, state, want])
			return false
	# Displayed-fog submission: the last _draw must have handed THIS live
	# texture to draw_texture_rect across the whole control — ImageTexture
	# offers no CPU readback of post-update pixels (get_image() returns the
	# creation-time image even after update(), verified), so the chain is
	# proven by the submitted RID plus, where a real renderer exists, the
	# framebuffer samples below.
	var texture: Texture2D = minimap.get("_texture")
	if texture == null:
		_fail("%s: minimap has no fog texture to display" % where)
		return false
	# Rendered pixels: sample the actual framebuffer inside the minimap's
	# screen rect — the only check that sees what the GPU presented, not
	# what the CPU staged. Cell-centre samples avoid filter bleed; the
	# framebuffer's sRGB round-trip widens the tolerance vs the CPU reads.
	# Headless has no readable pixels (same limit as the rendered-focus
	# probe), so the skip is explicit; the texture-image check above still
	# proves what the renderer was handed on every run.
	if DisplayServer.get_name() == "headless":
		print("MINIMAP_RENDERED_PIXELS_SKIP %s (headless viewport has no readable pixels)" % where)
	else:
		# The paused HUD dims the whole frame (SessionBackdrop/Dim is
		# visible whenever the session is Paused or Result), which would
		# halve every sampled channel against the undimmed palette. Take
		# the same unobscured Playing presentation the wave capture uses,
		# prove the dim stayed down, sample, then restore Paused —
		# presentation only; the sim stays paused throughout.
		var hud := get_node("Main/HUD")
		var dim := get_node_or_null("Main/HUD/SessionBackdrop/Dim") as ColorRect
		var dim_was_visible := dim != null and dim.visible
		if dim_was_visible:
			hud.call("refresh_session", "Playing", -1)
			for _frame in 2:
				await get_tree().process_frame
			await RenderingServer.frame_post_draw
		if dim == null or dim.visible:
			_fail("%s: rendered minimap samples would read through the dim overlay" % where)
			return false
		var vp_image := get_viewport().get_texture().get_image()
		if vp_image == null or vp_image.is_empty():
			_fail("%s: rendered minimap check could not read the viewport image" % where)
			return false
		var xform := get_tree().root.get_stretch_transform()
		var fog_mm_rect := minimap.get_global_rect()
		for state in [0, 1, 2]:
			var cell: Vector2i = reps[state]
			var local := Vector2(
				(float(cell.x) + 0.5) / float(dims.x) * fog_mm_rect.size.x,
				(float(cell.y) + 0.5) / float(dims.y) * fog_mm_rect.size.y)
			var backing: Vector2 = xform * (fog_mm_rect.position + local)
			var ix := int(backing.x)
			var iy := int(backing.y)
			if ix < 0 or iy < 0 or ix >= vp_image.get_width() or iy >= vp_image.get_height():
				_fail("%s: rendered sample for state %d cell %s lands outside the framebuffer: %s" % [
					where, state, cell, backing])
				return false
			var px := vp_image.get_pixel(ix, iy)
			var want_px: Color = palette[state]
			if absf(px.r - want_px.r) > 0.08 or absf(px.g - want_px.g) > 0.08 \
					or absf(px.b - want_px.b) > 0.08:
				_fail("%s: rendered minimap pixel for state %d cell %s is %s, want %s" % [
					where, state, cell, px, want_px])
				return false
		if dim_was_visible:
			hud.call("refresh_session", "Paused", -1)
			for _frame in 2:
				await get_tree().process_frame
			await RenderingServer.frame_post_draw
	# Friendly markers: every team-1 unit/building view must mark exactly
	# once at its recomputed point, and nothing else may mark.
	var want_friendly := {}
	for group in ["unit_views", "building_views"]:
		for node in get_tree().get_nodes_in_group(group):
			var view := node as Node3D
			if view == null or int(node.get_meta("team_id", -1)) != 1:
				continue
			var point := _expected_minimap_point(view, dims)
			want_friendly[point] = int(want_friendly.get(point, 0)) + 1
	var friendly_points: PackedVector2Array = minimap.get("_friendly_points")
	if _marker_counts(friendly_points) != want_friendly:
		_fail("%s: minimap friendly markers %s do not match live team-1 views %s" % [
			where, str(_marker_counts(friendly_points)), str(want_friendly)])
		return false
	# Enemy markers stay empty before wave 1 — a hidden enemy view must
	# never leak onto the minimap.
	var enemy_points: PackedVector2Array = minimap.get("_enemy_points")
	if not enemy_points.is_empty():
		_fail("%s: minimap drew %d enemy markers before wave 1" % [where, enemy_points.size()])
		return false
	# Resource markers: exactly the currently-visible resource views.
	var want_resources := {}
	for node in get_tree().get_nodes_in_group("resource_views"):
		var view := node as Node3D
		if view != null and view.is_visible_in_tree():
			var point := _expected_minimap_point(view, dims)
			want_resources[point] = int(want_resources.get(point, 0)) + 1
	var resource_points: PackedVector2Array = minimap.get("_resource_points")
	if _marker_counts(resource_points) != want_resources:
		_fail("%s: minimap resource markers %s do not match visible resource views %s" % [
			where, str(_marker_counts(resource_points)), str(want_resources)])
		return false
	# Displayed positions: the map-space arrays above say nothing about where
	# _draw actually put the dots — a broken _cell_to_local scale or axis
	# swap would pass them. The instrumentation records the exact
	# control-local coords submitted to draw_circle on the last _draw; each
	# must equal the independently recomputed point/dims*size expectation.
	var mm_size: Vector2 = minimap.size
	for kind in ["friendly", "enemy", "resource"]:
		var want_counts: Dictionary = want_friendly if kind == "friendly" \
			else want_resources if kind == "resource" else {}
		var want_local := {}
		for point in want_counts:
			var local := Vector2(
				point.x / float(dims.x) * mm_size.x,
				point.y / float(dims.y) * mm_size.y)
			want_local[local] = int(want_counts[point])
		var drawn: PackedVector2Array = (minimap.get("debug_marker_draw_points") as Dictionary).get(kind, PackedVector2Array())
		if _marker_counts(drawn) != want_local:
			_fail("%s: minimap %s markers were drawn at %s, expected %s" % [
				where, kind, str(_marker_counts(drawn)), str(want_local)])
			return false
	# Displayed fog: the last _draw must have submitted THIS live texture
	# across the whole control — the RID proves the drawn texture is the
	# minimap's own _texture (never a null or foreign one), and the rect
	# proves it covered the control. Together with the per-cell image
	# pixels above and the framebuffer samples where a renderer exists,
	# this is the end-to-end displayed-fog mapping.
	if minimap.get("debug_fog_draw_texture_rid") != texture.get_rid():
		_fail("%s: minimap fog draw submitted texture %s, expected the live minimap texture %s" % [
			where, str(minimap.get("debug_fog_draw_texture_rid")), str(texture.get_rid())])
		return false
	if minimap.get("debug_fog_draw_rect") != Rect2(Vector2.ZERO, mm_size):
		_fail("%s: minimap fog texture was not drawn across the full control: %s" % [
			where, str(minimap.get("debug_fog_draw_rect"))])
		return false
	return true

func _assert_action_icon_paths(main: Node3D) -> bool:
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	for spec in [
		["HUD/CommandPanel/BuildGrid", "buildings", 9, "Build"],
		["HUD/CommandPanel/RootRow/TrainGrid", "units", 3, "Train"],
	]:
		var grid := main.get_node_or_null(spec[0]) as Container
		if grid == null:
			_fail("action icon grid is missing: %s" % spec[0])
			return false
		var count := 0
		for node in grid.get_children():
			if not node is Button:
				continue
			var button := node as Button
			count += 1
			var kind := str(button.get_meta("kind", ""))
			var expected := "res://assets/ui/icons/%s/%s.png" % [spec[1], kind.to_snake_case()]
			var actual := button.icon.resource_path if button.icon != null else ""
			if kind.is_empty() or actual != expected:
				_fail("%s icon path is %s; expected %s" % [button.name, actual if not actual.is_empty() else "missing", expected])
				return false
			# Icon-only tiles still name their catalogue action: the tooltip
			# leads with the real building/unit and the accessible name repeats
			# the Build/Train verb, so hovering and assistive tech identify it.
			if not button.tooltip_text.begins_with("%s\n" % kind.capitalize()) \
					or button.accessibility_name != "%s %s" % [spec[3], kind.capitalize()]:
				_fail("%s does not name %s %s: tooltip=%s accessibility=%s" % [
					button.name, spec[3], kind, button.tooltip_text, button.accessibility_name])
				return false
			# Every tile carries its name strip and a small icon centred between
			# the strip and the price band, so the icon no longer fills the tile.
			var name_label := button.get_node_or_null("Name") as Label
			var cost_label := button.get_node_or_null("Cost") as RichTextLabel
			var display := HudHelpers.display_name(kind)
			if name_label == null or name_label.text != display \
					or name_label.get_theme_font_size("font_size") != 12 \
					or not name_label.clip_text \
					or name_label.text_overrun_behavior != TextServer.OVERRUN_TRIM_ELLIPSIS:
				_fail("%s Name strip is %s; expected the 12 px ellipsis strip \"%s\"" % [
					button.name, name_label.text if name_label != null else "<missing>", display])
				return false
			# HPA-698 readability: the painted icon keeps its cost band; the
			# Name strip sits above it and both must stay clear of the icon.
			if button.get_theme_constant("icon_max_width") < 28 \
					or button.get_icon_alignment() != HORIZONTAL_ALIGNMENT_CENTER \
					or button.get_vertical_icon_alignment() != VERTICAL_ALIGNMENT_CENTER \
					or cost_label == null \
					or cost_label.get_theme_font_size("normal_font_size") < 13:
				_fail("%s action tile does not centre its icon/cost slot: icon_width=%d cost_font=%d" % [
					button.name, button.get_theme_constant("icon_max_width"),
					cost_label.get_theme_font_size("normal_font_size") if cost_label != null else -1])
				return false
			# The tooltip is the catalogue stat surface: price, time, max HP
			# and any optional combat/counter fields — never a copied table.
			var entry: Dictionary = catalogue.get(spec[1], {}).get(kind, {})
			var counter: TextureRect = button.get_node_or_null("CounterIcon") as TextureRect
			if entry.is_empty() or not button.tooltip_text.contains("Cost:") \
					or not button.tooltip_text.contains("%s: %ds" % [spec[3], int(entry.get("seconds", 0))]) \
					or not button.tooltip_text.contains("HP: %d" % int(entry.get("max_health", 0))):
				_fail("%s tooltip is missing its catalogue cost/time/HP row: %s" % [button.name, button.tooltip_text])
				return false
			if entry.has("damage"):
				if not button.tooltip_text.contains("Damage %d" % int(entry.get("damage", 0))) \
						or not button.tooltip_text.contains("Range") \
						or not button.tooltip_text.contains(str(entry.get("counter_target", ""))) \
						or counter == null or not counter.visible \
						or counter.texture == null \
						or not counter.texture.resource_path.ends_with(
							"units/%s.png" % str(entry.get("counter_target", "")).to_snake_case()):
					_fail("%s tooltip/counter art does not project its catalogue combat row: %s" % [button.name, button.tooltip_text])
					return false
			elif counter != null and counter.visible:
				_fail("%s shows a counter icon without catalogue combat stats" % button.name)
				return false
			if spec[1] == "buildings":
				var heat := int(entry.get("heat_supply", 0)) + int(entry.get("heat_demand", 0))
				if heat > 0 and not button.tooltip_text.contains("Heat:"):
					_fail("%s tooltip omits its catalogue heat contribution" % button.name)
					return false
		if count != int(spec[2]):
			_fail("%s has %d action Buttons; expected %d" % [grid.name, count, int(spec[2])])
			return false
	return true

## Projected screen rect of geometry whose local AABB `get_aabb()` exposes;
## empty when no corner can project (behind the camera).
func _node_projected_rect(camera: Camera3D, node: Node3D) -> Rect2:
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

## Board-facing screen rect of a billboarded Sprite3D from its pixel size and
## texture dimensions (its drawn quad faces the camera, not its local XY).
func _billboard_sprite_screen_rect(camera: Camera3D, sprite: Sprite3D) -> Rect2:
	if sprite.texture == null or camera.is_position_behind(sprite.global_position):
		return Rect2()
	var center := sprite.global_position
	var half_width := float(sprite.texture.get_width()) * sprite.pixel_size * 0.5
	var half_height := float(sprite.texture.get_height()) * sprite.pixel_size * 0.5
	var right := camera.global_transform.basis.x
	var up := camera.global_transform.basis.y
	var first := camera.unproject_position(center - right * half_width - up * half_height)
	var second := camera.unproject_position(center + right * half_width + up * half_height)
	return Rect2(first.min(second), (second - first).abs())

## The painted icon rect Button draws: the fitted icon centred in the plate's
## content box (same margins and floor as the engine), in global pixels.
func _tile_icon_rect(button: Button) -> Rect2:
	var plate := button.get_theme_stylebox("normal")
	var margin_left := plate.get_margin(SIDE_LEFT) if plate != null else 0.0
	var margin_top := plate.get_margin(SIDE_TOP) if plate != null else 0.0
	var margin_right := plate.get_margin(SIDE_RIGHT) if plate != null else 0.0
	var margin_bottom := plate.get_margin(SIDE_BOTTOM) if plate != null else 0.0
	var available := Vector2(button.size.x - margin_left - margin_right,
		button.size.y - margin_top - margin_bottom)
	var icon_size := button.icon.get_size() if button.icon != null else Vector2.ZERO
	var max_width := float(button.get_theme_constant("icon_max_width"))
	if max_width > 0.0 and icon_size.x > max_width:
		icon_size.y = icon_size.y * max_width / icon_size.x
		icon_size.x = max_width
	icon_size = icon_size.round()
	var local := Vector2(
		margin_left + floorf((available.x - icon_size.x) * 0.5),
		margin_top + floorf((available.y - icon_size.y) * 0.5))
	return Rect2(button.global_position + local, icon_size)

## One visible command tile's Name strip: the display name fits its strip and
## the centred icon overlaps neither the Name strip nor the Cost band.
func _tile_name_icon_error(button: Button, where: String) -> String:
	var name_label := button.get_node_or_null("Name") as Label
	var cost := button.get_node_or_null("Cost") as RichTextLabel
	if name_label == null or cost == null:
		return "%s lost its Name/Cost labels" % where
	var tile_rect := button.get_global_rect()
	var name_rect := name_label.get_global_rect()
	var cost_rect := cost.get_global_rect()
	var icon_rect := _tile_icon_rect(button)
	if not tile_rect.encloses(name_rect):
		return "%s Name strip leaves its tile: %s" % [where, name_rect]
	if not tile_rect.encloses(icon_rect):
		return "%s icon leaves its tile: %s" % [where, icon_rect]
	var counter := button.get_node_or_null("CounterIcon") as TextureRect
	if counter != null and counter.visible:
		var counter_rect := counter.get_global_rect()
		if not tile_rect.encloses(counter_rect):
			return "%s CounterIcon leaves its tile: %s" % [where, counter_rect]
		if counter_rect.intersects(name_rect):
			return "%s CounterIcon %s overlaps its Name strip %s" % [
				where, counter_rect, name_rect]
		if counter_rect.intersects(cost_rect):
			return "%s CounterIcon %s overlaps its Cost band %s" % [
				where, counter_rect, cost_rect]
		if counter_rect.intersects(icon_rect):
			return "%s CounterIcon %s overlaps its centred icon %s" % [
				where, counter_rect, icon_rect]
	if not is_equal_approx(name_rect.size.y, 18.0):
		return "%s Name strip is %.1f px high; expected the ~18 px strip" % [
			where, name_rect.size.y]
	if not is_equal_approx(cost_rect.size.y, 24.0):
		return "%s Cost band is %.1f px high; expected the 24 px band" % [
			where, cost_rect.size.y]
	var shaped := SmokeHelpers.shaped_text_size(name_label)
	if shaped.x > name_label.size.x + 0.5 or shaped.y > name_label.size.y + 0.5:
		return "%s Name \"%s\" (%s) does not fit its strip %s" % [
			where, name_label.text, shaped, name_label.size]
	if icon_rect.position.y < name_rect.end.y or icon_rect.end.y > cost_rect.position.y:
		return "%s icon %s is not centred between Name %s and Cost %s" % [
			where, icon_rect, name_rect, cost_rect]
	if icon_rect.intersects(name_rect):
		return "%s icon %s overlaps its Name strip %s" % [where, icon_rect, name_rect]
	if icon_rect.intersects(cost_rect):
		return "%s icon %s overlaps its Cost band %s" % [where, icon_rect, cost_rect]
	if name_rect.intersects(cost_rect):
		return "%s Name strip overlaps its Cost band" % where
	return ""

## The painted texture a StyleBox draws, or "" for a flat plate.
func _plate_texture_path(plate: StyleBox) -> String:
	if plate is StyleBoxTexture and (plate as StyleBoxTexture).texture != null:
		return (plate as StyleBoxTexture).texture.resource_path
	return ""

## Mean sRGB colour of a texture's opaque pixels, sampled every fourth pixel.
## A deliberately conservative icon-presence readout: it averages a glyph's
## dark outlines with its bright body instead of sampling its brightest core.
func _opaque_mean_color(texture: Texture2D) -> Color:
	if texture == null:
		return Color.BLACK
	var image := texture.get_image()
	var sample := Color(0, 0, 0, 0)
	var count := 0
	for y in range(0, image.get_height(), 4):
		for x in range(0, image.get_width(), 4):
			var pixel := image.get_pixel(x, y)
			if pixel.a > 0.5:
				sample += pixel
				count += 1
	if count == 0:
		return Color.BLACK
	return Color(sample.r / count, sample.g / count, sample.b / count, 1.0)

## One live command tile's quiet-plate treatment (HPA-698/HPA-1349): the tile
## opts into a command variation, keeps its catalogue price on a readable band,
## and the painted icon keeps a real contrast step over the quiet field.
func _command_tile_treatment_error(button: Button, normal_fill: Color) -> String:
	if button.theme_type_variation != &"CommandTile" \
			and button.theme_type_variation != &"UnaffordableTile":
		return "%s paints the shared %s variation; the command grids must opt into the quiet plates" % [
			button.name, button.theme_type_variation]
	var cost := button.get_node_or_null("Cost") as RichTextLabel
	if cost == null:
		return "%s lost its catalogue price label" % button.name
	var price_ratio := SmokeHelpers.contrast_ratio(
		cost.get_theme_color("default_color"), normal_fill)
	if price_ratio < 7.0:
		return "%s price contrast on the quiet plate is %.2f:1" % [button.name, price_ratio]
	var price_band_error := SmokeHelpers.command_price_error(button, button.name)
	if not price_band_error.is_empty():
		return price_band_error
	# 2.5:1 over the mean glyph colour is a floor for a metric that averages
	# dark outlines into the icon body; the bright core is far above it.
	var icon_ratio := SmokeHelpers.contrast_ratio(_opaque_mean_color(button.icon), normal_fill)
	if icon_ratio < 2.5:
		return "%s icon art contrast on the quiet plate is %.2f:1" % [button.name, icon_ratio]
	return ""

## HPA-1349: the authored root/category geometry. Structural memberships,
## scene categories, the 512 px lower row and every tile's settled price band
## are measured after presenting each real HBox row. Presentation staging only
## for geometry; the Playing journey drives real category/Back clicks.
func _assert_command_menu_layout(main: Node3D) -> bool:
	# Let the controller's first session refresh settle the Start transition
	# before staging presentation-only geometry, so its lifecycle reset cannot
	# race the staged category row.
	await get_tree().process_frame
	await get_tree().process_frame
	var hud := main.get_node("HUD")
	var panel := hud.get_node_or_null("CommandPanel") as Panel
	var selection := hud.get_node_or_null("SelectionPanel") as Panel
	var heading := hud.get_node_or_null("CommandPanel/BuildHeading") as Label
	var root_row := hud.get_node_or_null("CommandPanel/RootRow") as HBoxContainer
	var grid := hud.get_node_or_null("CommandPanel/BuildGrid") as HBoxContainer
	var back := hud.get_node_or_null("CommandPanel/BackButton") as Button
	var city := hud.get_node_or_null("CommandPanel/RootRow/CityButton") as Button
	var defense := hud.get_node_or_null("CommandPanel/RootRow/DefenseButton") as Button
	var train_grid := hud.get_node_or_null("CommandPanel/RootRow/TrainGrid") as GridContainer
	if panel == null or selection == null or heading == null or root_row == null \
			or grid == null or back == null or city == null or defense == null \
			or train_grid == null:
		_fail("build menu nodes are missing or BuildGrid is not an HBoxContainer")
		return false
	var menu_theme := load(str(ProjectSettings.get_setting("gui/theme/custom", ""))) as Theme
	var menu_plate := menu_theme.get_stylebox("normal", "CommandTile") as StyleBoxFlat if menu_theme != null else null
	if menu_plate == null:
		_fail("command menu geometry has no quiet CommandTile plate")
		return false
	var normal_fill := menu_plate.bg_color
	var tooltip_plate := menu_theme.get_stylebox("panel", "TooltipPanel") as StyleBoxFlat
	if tooltip_plate == null \
			or tooltip_plate.get_content_margin(SIDE_LEFT) < 12.0 \
			or tooltip_plate.get_content_margin(SIDE_TOP) < 12.0 \
			or tooltip_plate.get_content_margin(SIDE_RIGHT) < 12.0 \
			or tooltip_plate.get_content_margin(SIDE_BOTTOM) < 12.0:
		_fail("tooltip panel is not a flat plate with 12 px content margins: %s" % tooltip_plate)
		return false
	var panel_rect := panel.get_global_rect()
	if not is_equal_approx(panel_rect.position.y, selection.get_global_rect().position.y) \
			or not is_equal_approx(panel_rect.size.y, 200.0) \
			or not is_equal_approx(panel_rect.size.x, 536.0):
		_fail("command panel is not the 200 px selection-aligned card: %s" % panel_rect)
		return false
	var order_grid := hud.get_node_or_null("CommandPanel/OrderGrid") as Control
	var drawer := hud.get_node_or_null("UndergroundPanel") as Control
	var minimap_frame := hud.get_node_or_null("MinimapFrame") as Control
	if order_grid == null or drawer == null or minimap_frame == null:
		_fail("command panel neighbours are missing for the layout check")
		return false
	for lower_row in [grid, root_row, back]:
		var row_rect: Rect2 = lower_row.get_global_rect()
		if row_rect.intersects(order_grid.get_global_rect()) \
				or row_rect.intersects(selection.get_global_rect()) \
				or row_rect.intersects(drawer.get_global_rect()) \
				or row_rect.intersects(minimap_frame.get_global_rect()):
			_fail("%s overlaps the order row, selection card, drawer or minimap" % lower_row.name)
			return false
	for button in [city, defense, back]:
		if button.theme_type_variation != &"CommandTile" \
				or button.get_node_or_null("Cost") != null:
			_fail("%s is not a plain CommandTile navigation control" % button.name)
			return false
	if city.size.x < 159.5 or defense.size.x < 159.5 \
			or not is_equal_approx(city.size.y, 72.0) \
			or not is_equal_approx(defense.size.y, 72.0) \
			or not is_equal_approx(root_row.size.x, 510.0) \
			or not is_equal_approx(root_row.size.y, 72.0):
		_fail("root row is not two 160 px categories in a 510 px row: city=%s defense=%s row=%s" % [
			city.size, defense.size, root_row.size])
		return false
	if city.icon == null or defense.icon == null:
		_fail("City/Defense lost their existing building icons")
		return false
	var back_font := back.get_theme_font("font")
	var back_text_width := back_font.get_string_size(back.text, HORIZONTAL_ALIGNMENT_LEFT, -1,
		back.get_theme_font_size("font_size")).x
	if back_text_width > back.size.x - 8.0:
		_fail("Back label %.1f px does not fit its 44 px content box" % back_text_width)
		return false
	if city.accessibility_name.is_empty() or defense.accessibility_name.is_empty() \
			or back.accessibility_name.is_empty() or back.text.strip_edges().is_empty():
		_fail("build navigation controls lost their labels or accessible names")
		return false
	if grid.get_child_count() != 9:
		_fail("BuildGrid no longer holds the nine authored tiles: %d" % grid.get_child_count())
		return false
	var city_kinds: Array[String] = ["Bunkhouse", "Depot", "Barracks", "CoalFurnace"]
	var defense_kinds: Array[String] = ["Wall", "Gate", "GunTurret", "FlameTower", "CrystalLance"]
	var seen_city: Array[String] = []
	var seen_defense: Array[String] = []
	for node in grid.get_children():
		var button := node as Button
		if button == null:
			_fail("BuildGrid contains a non-Button child %s" % node.name)
			return false
		var kind := str(button.get_meta("kind", ""))
		match str(button.get_meta("category", "")):
			"city":
				seen_city.append(kind)
			"defense":
				seen_defense.append(kind)
			_:
				_fail("%s has no scene category" % button.name)
				return false
	if seen_city != city_kinds or seen_defense != defense_kinds:
		_fail("BuildGrid scene categories are not the authored memberships: city=%s defense=%s" % [
			seen_city, seen_defense])
		return false
	# Root: the category row is the only lower row; all nine tiles are hidden.
	if not root_row.is_visible_in_tree() or grid.is_visible_in_tree() \
			or back.is_visible_in_tree() or heading.text != "BUILD":
		_fail("root build row is not the default state: heading=%s root=%s grid=%s back=%s" % [
			heading.text, root_row.is_visible_in_tree(), grid.is_visible_in_tree(),
			back.is_visible_in_tree()])
		return false
	for node in grid.get_children():
		if (node as Button).is_visible_in_tree():
			_fail("%s is visible at root" % node.name)
			return false
	# The shared lower region: Back 52 + 6 gap + 454 grid = 512.
	if not is_equal_approx(back.get_global_rect().size.x, 52.0) \
			or not is_equal_approx(back.get_global_rect().size.y, 72.0) \
			or not is_equal_approx(grid.get_global_rect().size.x, 454.0) \
			or not is_equal_approx(grid.get_global_rect().size.y, 72.0) \
			or not is_equal_approx(back.get_global_rect().end.x + 6.0,
				grid.get_global_rect().position.x) \
			or not is_equal_approx(back.get_global_rect().position.y,
				grid.get_global_rect().position.y) \
			or not is_equal_approx(back.get_global_rect().position.x,
				panel_rect.position.x + 12.0) \
			or not is_equal_approx(grid.get_global_rect().end.x,
				panel_rect.end.x - 12.0) \
			or not is_equal_approx(root_row.get_global_rect().position.y,
				grid.get_global_rect().position.y):
		_fail("build lower rows do not share the 512 px region: back=%s grid=%s root=%s panel=%s" % [
			back.get_global_rect(), grid.get_global_rect(), root_row.get_global_rect(), panel_rect])
		return false
	# Present each category' settled HBox row and measure the real tiles.
	for menu in ["city", "defense"]:
		hud.call("render_build_menu", menu)
		await get_tree().process_frame
		await get_tree().process_frame
		if not back.is_visible_in_tree() or root_row.is_visible_in_tree() \
				or not grid.is_visible_in_tree() \
				or heading.text != "BUILD / %s" % menu.to_upper():
			_fail("%s submenu did not present Back, the grid and its heading: back=%s root=%s grid=%s heading=%s" % [
				menu, back.is_visible_in_tree(), root_row.is_visible_in_tree(),
				grid.is_visible_in_tree(), heading.text])
			return false
		var expected: Array[String] = city_kinds if menu == "city" else defense_kinds
		var visible: Array[Button] = []
		for node in grid.get_children():
			var button := node as Button
			if button != null and button.is_visible_in_tree():
				visible.append(button)
		if visible.size() != expected.size():
			_fail("%s submenu shows %d tiles; expected %d" % [
				menu, visible.size(), expected.size()])
			return false
		var previous_end := -INF
		for index in visible.size():
			var button := visible[index]
			var kind := str(button.get_meta("kind", ""))
			if kind != expected[index]:
				_fail("%s submenu order is %s; expected %s" % [menu, kind, expected[index]])
				return false
			if not is_equal_approx(button.size.x, 86.0) \
					or not is_equal_approx(button.size.y, 72.0):
				_fail("%s %s tile is %s; expected 86x72" % [menu, kind, button.size])
				return false
			var rect := button.get_global_rect()
			if not panel_rect.encloses(rect) or not grid.get_global_rect().encloses(rect):
				_fail("%s %s tile leaves the lower row: %s" % [menu, kind, rect])
				return false
			# The 2 px external focus ring must never touch a neighbour: a 6 px
			# HBox gap leaves it two clear pixels on each side.
			if previous_end > -INF and rect.position.x - previous_end < 6.0 - 0.01:
				_fail("%s %s tile leaves no clear focus gap: %.2f" % [
					menu, kind, rect.position.x - previous_end])
				return false
			previous_end = rect.end.x
			var tile_treatment := _command_tile_treatment_error(button, normal_fill)
			if not tile_treatment.is_empty():
				_fail(tile_treatment)
				return false
			var tile_name_icon := _tile_name_icon_error(button, "%s %s" % [menu, kind])
			if not tile_name_icon.is_empty():
				_fail(tile_name_icon)
				return false
		# Bars of five defensive tiles exactly fill the grid; the four-city row
		# leaves reserved space but never escapes it.
		if previous_end > grid.get_global_rect().end.x + 0.5:
			_fail("%s row escapes the %s grid" % [menu, grid.get_global_rect()])
			return false
	# Training tiles are staged in the root row only for geometry; Main's
	# per-frame refresh is paused so the producer state stays as staged.
	var process_was := main.is_processing()
	main.set_process(false)
	hud.call("render_build_menu", "root")
	var training_previous_end := -INF
	for producer in [["ResearchCenter", ["Worker"]], ["Barracks", ["Guard", "Rifleman"]]]:
		hud.call("_set_train_producer", producer[0])
		await get_tree().process_frame
		await get_tree().process_frame
		var expected: Array = producer[1]
		var visible: Array[Button] = []
		for node in train_grid.get_children():
			var button := node as Button
			if button != null and button.is_visible_in_tree():
				visible.append(button)
		if visible.size() != expected.size():
			_fail("%s training row shows %d tiles; expected %d" % [
				producer[0], visible.size(), expected.size()])
			main.set_process(process_was)
			return false
		training_previous_end = -INF
		for index in visible.size():
			var button := visible[index]
			if str(button.get_meta("kind", "")) != str(expected[index]):
				_fail("%s training order is %s; expected %s" % [
					producer[0], button.get_meta("kind"), expected[index]])
				main.set_process(process_was)
				return false
			if not is_equal_approx(button.size.x, 86.0) \
					or not is_equal_approx(button.size.y, 72.0):
				_fail("%s training tile is %s; expected 86x72" % [button.name, button.size])
				main.set_process(process_was)
				return false
			var rect := button.get_global_rect()
			if training_previous_end > -INF \
					and rect.position.x - training_previous_end < 6.0 - 0.01:
				_fail("%s training tile leaves no clear focus gap" % button.name)
				main.set_process(process_was)
				return false
			training_previous_end = rect.end.x
			var train_treatment := _command_tile_treatment_error(button, normal_fill)
			if not train_treatment.is_empty():
				_fail(train_treatment)
				main.set_process(process_was)
				return false
			var train_name_icon := _tile_name_icon_error(button, "%s training %s" % [producer[0], button.get_meta("kind")])
			if not train_name_icon.is_empty():
				_fail(train_name_icon)
				main.set_process(process_was)
				return false
	main.set_process(process_was)
	hud.call("_set_train_producer", "")
	hud.call("render_build_menu", "root")
	await get_tree().process_frame
	await get_tree().process_frame
	return true

## HPA-698 command-tile clarity: the nine build and three train plates paint
## one quiet flat frame, while each exceptional state keeps the shipped painted
## art — armed the cyan selected frame, true locks the locked frame and
## unaffordable actions the rust frame (still enabled). Focus is a ring drawn
## outside the plate, so it stays visible over every state and is not a
## recolouring of the armed edge. The shared Tile variation must stay painted:
## the underground drawer still reads it. Prices and icons must clear contrast
## on the quieter field, with the same content box in every state.
func _assert_command_tile_treatment() -> bool:
	await get_tree().process_frame
	var theme := load(str(ProjectSettings.get_setting("gui/theme/custom", ""))) as Theme
	if theme == null:
		_fail("command-tile check has no project theme")
		return false
	var normal := theme.get_stylebox("normal", "CommandTile")
	var hover := theme.get_stylebox("hover", "CommandTile")
	var pressed := theme.get_stylebox("pressed", "CommandTile")
	var disabled := theme.get_stylebox("disabled", "CommandTile")
	var focus := theme.get_stylebox("focus", "CommandTile")
	# Theme.get_stylebox falls back to the engine default theme for an unknown
	# type, so only has_stylebox can prove the project defines these plates.
	for state in ["normal", "hover", "pressed", "disabled", "focus"]:
		if not theme.has_stylebox(state, "CommandTile"):
			_fail("command tiles have no quiet CommandTile %s variation" % state)
			return false
	# The repeated field: one dark, low-contrast flat plate per tile instead of
	# the painted ice frame that used to repeat twelve times.
	if not normal is StyleBoxFlat:
		_fail("command normal plate still paints %s art" % normal.get_class())
		return false
	var normal_fill := (normal as StyleBoxFlat).bg_color
	var normal_border := (normal as StyleBoxFlat).border_color
	if SmokeHelpers.linear_luminance(normal_fill) > 0.02 \
			or SmokeHelpers.linear_luminance(normal_border) > 0.2 \
			or (normal as StyleBoxFlat).border_width_left != 1:
		_fail("command normal plate is not quiet: fill=%s border=%s width=%d" % [
			normal_fill, normal_border, (normal as StyleBoxFlat).border_width_left])
		return false
	# Hover must answer the pointer without becoming a second lit frame, and it
	# must not be the armed plate under another name.
	if not hover is StyleBoxFlat \
			or SmokeHelpers.linear_luminance((hover as StyleBoxFlat).bg_color) \
				<= SmokeHelpers.linear_luminance(normal_fill) \
			or SmokeHelpers.linear_luminance((hover as StyleBoxFlat).bg_color) > 0.05 \
			or SmokeHelpers.linear_luminance((hover as StyleBoxFlat).border_color) \
				<= SmokeHelpers.linear_luminance(normal_border):
		_fail("command hover plate is not a quiet lift over normal: %s" % hover)
		return false
	# Exceptional states keep their shipped art, each a different picture, and
	# none of them is the ornate frame the quiet plate replaced.
	var painted := {
		"pressed": _plate_texture_path(pressed),
		"disabled": _plate_texture_path(disabled),
		"unaffordable": _plate_texture_path(theme.get_stylebox("normal", "UnaffordableTile")),
	}
	var expected := {
		"pressed": "res://assets/ui/frostline/ui/tile_selected.png",
		"disabled": "res://assets/ui/frostline/ui/tile_locked.png",
		"unaffordable": "res://assets/ui/frostline/ui/tile_unaffordable.png",
	}
	for state in expected:
		if painted[state] != expected[state]:
			_fail("command %s state paints %s; expected %s" % [
				state, painted[state] if painted[state] != "" else "a flat plate", expected[state]])
			return false
	if painted.values().has("res://assets/ui/frostline/ui/tile_normal.png"):
		_fail("command tiles still paint the repeated ornate tile frame")
		return false
	# An unaffordable tile stays clickable, so it needs its own hover lift and
	# the same armed plate: an armed unaffordable tile must never look idle.
	var unaffordable_hover := theme.get_stylebox("hover", "UnaffordableTile") as StyleBoxTexture
	if unaffordable_hover == null or unaffordable_hover.texture == null \
			or not unaffordable_hover.texture.resource_path.ends_with("tile_unaffordable.png") \
			or SmokeHelpers.linear_luminance(unaffordable_hover.modulate_color) \
				<= SmokeHelpers.linear_luminance(Color.WHITE):
		_fail("unaffordable hover is not a lifted unaffordable frame: %s" % unaffordable_hover)
		return false
	if _plate_texture_path(theme.get_stylebox("pressed", "UnaffordableTile")) \
			!= "res://assets/ui/frostline/ui/tile_selected.png":
		_fail("armed unaffordable tile does not paint the armed frame")
		return false
	# Keyboard focus is its own ring outside the plate, bright enough to read
	# over the flat, hover, armed, locked and unaffordable plates alike.
	if not focus is StyleBoxFlat:
		_fail("command focus is not a flat ring: %s" % focus.get_class())
		return false
	var ring := focus as StyleBoxFlat
	if ring.draw_center or ring.border_width_left < 2 or ring.border_width_top < 2 \
			or ring.border_width_right < 2 or ring.border_width_bottom < 2 \
			or ring.get_expand_margin(SIDE_LEFT) < 2.0 \
			or SmokeHelpers.linear_luminance(ring.border_color) < 0.8:
		_fail("command focus ring is not a bright outline outside the plate: %s" % ring)
		return false
	# The shared Tile variation still paints the shipped steel frame for the
	# underground drawer; only the command grids opt into the quiet plates.
	var shared_tile := theme.get_stylebox("normal", "Tile")
	if _plate_texture_path(shared_tile) != "res://assets/ui/frostline/ui/tile_normal.png":
		_fail("shared Tile plate changed; the underground drawer still paints the shipped steel tile")
		return false
	# State changes must not move the icon or the price: every command plate
	# shares the command content box (1 px top / 7 px bottom centres the 28 px
	# icon between the 18 px Name strip and the 24 px Cost band). The shared
	# Tile keeps its painted content box for the underground drawer.
	var command_plate: StyleBox = theme.get_stylebox("normal", "CommandTile")
	for state in ["normal", "hover", "pressed", "disabled"]:
		var plate: StyleBox = theme.get_stylebox(state, "CommandTile")
		for side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
			if plate.get_content_margin(side) != command_plate.get_content_margin(side):
				_fail("command %s plate content margin %s differs from the normal command plate %s" % [
					state, plate.get_content_margin(side), command_plate.get_content_margin(side)])
				return false
	# Live tiles: the authored submenus opt into the quiet treatment (never the
	# shared or any other variation), prices stay readable on it, and the icon
	# art keeps a real contrast step over the quiet field. HBox only lays out
	# visible children, so each category is presented for its settled row.
	var margin_plate: StyleBox = theme.get_stylebox("normal", "UnaffordableTile")
	for side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
		if margin_plate.get_content_margin(side) != command_plate.get_content_margin(side):
			_fail("unaffordable plate content margin moved the price/icon box")
			return false
	var hud_nodes := get_node("Main/HUD")
	for menu in ["city", "defense"]:
		hud_nodes.call("render_build_menu", menu)
		await get_tree().process_frame
		await get_tree().process_frame
		var visible_build: Array[Button] = []
		for node in (hud_nodes.get_node("CommandPanel/BuildGrid") as Container).get_children():
			var button := node as Button
			if button != null and button.is_visible_in_tree():
				visible_build.append(button)
		if visible_build.is_empty():
			_fail("%s build submenu presents no tiles" % menu)
			return false
		for button in visible_build:
			var tile_error := _command_tile_treatment_error(button, normal_fill)
			if not tile_error.is_empty():
				_fail(tile_error)
				return false
	# Live exceptional states at the opening stockpile: FlameTower is a true
	# lock (affordable, research-locked), CrystalLance is unaffordable and
	# locked, so both must resolve their painted frames from real metadata.
	var flame := get_node("Main/HUD/CommandPanel/BuildGrid/FlameTowerButton") as Button
	var lance := get_node("Main/HUD/CommandPanel/BuildGrid/CrystalLanceButton") as Button
	if not flame.disabled or float(flame.get_meta("unlock_points", 0)) <= 0.0:
		_fail("FlameTower is not the live research lock at the opening stockpile")
		return false
	if _plate_texture_path(flame.get_theme_stylebox("disabled")) \
			!= "res://assets/ui/frostline/ui/tile_locked.png":
		_fail("locked FlameTower does not resolve the painted locked frame")
		return false
	if lance.theme_type_variation != &"UnaffordableTile" \
			or _plate_texture_path(lance.get_theme_stylebox("normal")) \
				!= "res://assets/ui/frostline/ui/tile_unaffordable.png" \
			or _plate_texture_path(lance.get_theme_stylebox("disabled")) \
				!= "res://assets/ui/frostline/ui/tile_locked.png":
		_fail("CrystalLance does not present both its unaffordable and locked frames: %s" % [
			lance.theme_type_variation])
		return false
	# The price band is state-independent: the true lock and the live
	# unaffordable action must keep the same readable catalogue price.
	var flame_price := SmokeHelpers.command_price_error(flame, "locked FlameTower")
	if not flame_price.is_empty():
		_fail(flame_price)
		return false
	var lance_price := SmokeHelpers.command_price_error(lance, "unaffordable CrystalLance")
	if not lance_price.is_empty():
		_fail(lance_price)
		return false
	# The tampered price probe runs on this settled visible Defense row: a
	# hidden tile can fail its rect checks for the wrong reason and still look
	# like a detected icon mismatch. The clean price checks above prove the
	# visible geometry, so the tampered verdict must be exactly the
	# missing-resource diagnostic for the moved resource — an "iconned" prefix
	# or a wrong-amount verdict cannot satisfy it.
	if not flame.is_visible_in_tree() or not (flame.get_node("Cost") as RichTextLabel).is_visible_in_tree():
		_fail("the tampered FlameTower price probe is not on the visible Defense row")
		return false
	var probe_cost: Dictionary = flame.get_meta("cost")
	var probe_label := flame.get_node("Cost") as RichTextLabel
	var tampered := probe_cost.duplicate()
	var moved_resource := ""
	for resource in ["food", "scrap", "coal", "crystals"]:
		var moved := int(tampered.get(resource, 0))
		if moved > 0:
			moved_resource = resource
			tampered.erase(resource)
			for other in ["food", "scrap", "coal", "crystals"]:
				if int(probe_cost.get(other, 0)) <= 0:
					tampered[other] = moved
					break
			break
	var original_text := probe_label.text
	probe_label.text = "[center]%s[/center]" % HudHelpers.cost_markup(tampered)
	var probe_where := "misiconned FlameTower"
	var tampered_error := SmokeHelpers.command_price_error(flame, probe_where)
	probe_label.text = original_text
	var missing_diagnostic := "%s price is missing its %s icon" % [probe_where, moved_resource]
	if moved_resource.is_empty() or tampered_error != missing_diagnostic:
		_fail("price validation did not report the exact missing resource after the icon swap: %s (expected %s)" % [
			tampered_error, missing_diagnostic])
		return false
	# Training tiles are staged in the root row for their settled price/state
	# measurement; Main's per-frame producer refresh is paused for the probe.
	var main_node := get_node("Main") as Node3D
	var process_was := main_node.is_processing()
	main_node.set_process(false)
	hud_nodes.call("render_build_menu", "root")
	for producer in ["ResearchCenter", "Barracks"]:
		hud_nodes.call("_set_train_producer", producer)
		await get_tree().process_frame
		await get_tree().process_frame
		var visible_train: Array[Button] = []
		for node in (hud_nodes.get_node("CommandPanel/RootRow/TrainGrid") as Container).get_children():
			var button := node as Button
			if button != null and button.is_visible_in_tree():
				visible_train.append(button)
		if visible_train.is_empty():
			_fail("%s producer presents no training tiles" % producer)
			main_node.set_process(process_was)
			return false
		for button in visible_train:
			var train_tile_error := _command_tile_treatment_error(button, normal_fill)
			if not train_tile_error.is_empty():
				_fail(train_tile_error)
				main_node.set_process(process_was)
				return false
	main_node.set_process(process_was)
	hud_nodes.call("_set_train_producer", "")
	hud_nodes.call("render_build_menu", "root")
	await get_tree().process_frame
	await get_tree().process_frame
	# The price check must tie each amount to its own resource icon, not to
	# any digit run in the label: these synthetic cases feed the real
	# cost_markup output through the validator, and the visible tampered probe
	# above moved one charged amount onto an icon the catalogue does not
	# charge — the parsed token set never changes, so only pair validation
	# catches it.
	var even_cost := {"food": 50, "scrap": 50}
	if not SmokeHelpers.price_markup_error(
			HudHelpers.cost_markup(even_cost), even_cost, "synthetic pair").is_empty():
		_fail("price validation rejects matching icon/amount pairs")
		return false
	for wrong_cost in [{"food": 50, "scrap": 150}, {"food": 50}, {"food": 150, "scrap": 50}]:
		if SmokeHelpers.price_markup_error(
				HudHelpers.cost_markup(wrong_cost), even_cost, "synthetic pair").is_empty():
			_fail("price validation misses %s against catalogue %s" % [wrong_cost, even_cost])
			return false
	var split_cost := {"food": 50, "scrap": 30}
	if SmokeHelpers.price_markup_error(
			HudHelpers.cost_markup({"food": 30, "scrap": 50}), split_cost, "synthetic swap").is_empty():
		_fail("price validation misses amounts swapped between icons")
		return false
	return true

## HPA-698 fix round: one geometry assertion for the live research card and
## every labelled synthetic boundary state. The shaped label lines and the
## milestone row's own content must fit their fixed rectangles, and the four
## card rows must not overlap each other.
func _research_geometry_error(card: Control, bar: ProgressBar, label: Label,
		markers: RichTextLabel, analyze: Button, where: String) -> String:
	if card == null or bar == null or label == null or markers == null or analyze == null:
		return "%s research controls are missing" % where
	if label.get_theme_font_size("font_size") < 16 \
			or markers.get_theme_font_size("normal_font_size") < 13 \
			or bar.size.y < 28:
		return "%s research type/progress is too small: label=%d px markers=%d px bar=%.1f px" % [
			where, label.get_theme_font_size("font_size"),
			markers.get_theme_font_size("normal_font_size"), bar.size.y]
	var card_rect := card.get_global_rect()
	var label_rect := label.get_global_rect()
	var markers_rect := markers.get_global_rect()
	var bar_rect := bar.get_global_rect()
	var analyze_rect := analyze.get_global_rect()
	if not card_rect.encloses(label_rect) or not card_rect.encloses(markers_rect) \
			or not card_rect.encloses(bar_rect) or not card_rect.encloses(analyze_rect):
		return "%s research readout leaves its card: label=%s markers=%s bar=%s analyze=%s card=%s" % [
			where, label_rect, markers_rect, bar_rect, analyze_rect, card_rect]
	var lines := label.text.split("\n")
	var label_width := 0.0
	for line in lines:
		label_width = maxf(label_width, label.get_theme_font("font").get_string_size(
			line, HORIZONTAL_ALIGNMENT_LEFT, -1,
			label.get_theme_font_size("font_size")).x)
	var label_height := label.get_theme_font("font").get_height(
		label.get_theme_font_size("font_size")) * lines.size()
	if label_width > label_rect.size.x + 0.5 or label_height > label_rect.size.y + 0.5:
		return "%s research label shaped text does not fit: text=%sx%s rect=%s" % [
			where, label_width, label_height, label_rect.size]
	if markers.get_content_width() > markers_rect.size.x - 20.0 \
			or markers.get_content_height() > markers_rect.size.y + 0.5:
		return "%s research milestones clip their own content: content=%s rect=%s" % [
			where, Vector2(markers.get_content_width(), markers.get_content_height()),
			markers_rect.size]
	if label_rect.intersects(analyze_rect) or markers_rect.intersects(analyze_rect) \
			or label_rect.intersects(markers_rect) or bar_rect.intersects(label_rect) \
			or bar_rect.intersects(analyze_rect) or markers_rect.intersects(bar_rect):
		return "%s research card rows overlap: bar=%s label=%s markers=%s analyze=%s" % [
			where, bar_rect, label_rect, markers_rect, analyze_rect]
	return ""

## Exact milestone readout for a probe: every catalogue short name/value must
## be present, and exactly the expected set carries the non-colour check mark.
func _research_reached_error(text: String, points: float, expected_marks: int,
		flame_points: int, lance_points: int, wave_points: int) -> String:
	var thresholds := {
		"Flame": flame_points,
		"Lance": lance_points,
		"Wave": wave_points,
	}
	var marks := 0
	for short in thresholds:
		var threshold := int(thresholds[short])
		if not text.contains("%s %d" % [short, threshold]):
			return "milestone %s %d is missing from %s" % [short, threshold, text]
		var should_reach := points >= float(threshold)
		var has_mark := text.contains("✓ %s %d" % [short, threshold])
		if should_reach and not has_mark:
			return "reached milestone %s has no check mark: %s" % [short, text]
		if not should_reach and has_mark:
			return "unreached milestone %s is marked reached: %s" % [short, text]
		if has_mark:
			marks += 1
	if marks != expected_marks:
		return "expected %d reached milestones, found %d: %s" % [expected_marks, marks, text]
	return ""

## Test-local display grouping for exact expected label text; independent of
## the HUD's formatter so a format change cannot silently bless itself.
func _grouped_int(value: int) -> String:
	var digits := str(value)
	var grouped := ""
	for index in digits.length():
		if index > 0 and (digits.length() - index) % 3 == 0:
			grouped += ","
		grouped += digits[index]
	return grouped

func _eta_text(seconds: float) -> String:
	var total := maxi(ceili(seconds), 0)
	return "%d:%02d" % [total / 60, total % 60]

## The probe's synthetic points temporarily unlock research-gated build tiles
## through the production refresh. Put the live opening lock state back before
## the capture so the frame never presents a fabricated unlock as its subject.
func _restore_build_locks(points: float) -> void:
	for button in get_node("Main/HUD/CommandPanel/BuildGrid").get_children():
		if button is Button:
			var required := float(button.get_meta("unlock_points", 0))
			button.disabled = required > 0.0 and points < required

## HPA-698 fix round: rendered focus evidence where a real renderer exists.
## The focus style expands beyond the plate, so its bright border must appear
## in the 4 px band just outside the focused rect; the unfocused comparison
## tile's same band is the card's dark field. Headless runs cannot read pixels
## and print an explicit skip instead of treating the semantic checks as proof.
func _rendered_focus_error(focused: Control, unfocused: Control, where: String) -> String:
	if DisplayServer.get_name() == "headless":
		print("RENDERED_FOCUS_SKIP %s (headless viewport has no readable pixels)" % where)
		return ""
	await RenderingServer.frame_post_draw
	var image := get_viewport().get_texture().get_image()
	if image == null or image.is_empty():
		return "%s rendered-focus check could not read the viewport image" % where
	var focus_count := _outside_band_bright_pixels(image, focused.get_global_rect())
	var unfocused_count := _outside_band_bright_pixels(image, unfocused.get_global_rect())
	print("RENDERED_FOCUS %s focused_band=%d unfocused_band=%d" % [
		where, focus_count, unfocused_count])
	if focus_count < 80 or focus_count <= unfocused_count * 2:
		return "%s visible focus ring is missing or not distinct: focused band=%d, unfocused band=%d" % [
			where, focus_count, unfocused_count]
	return ""

## Count near-white pixels in the 4 px band just outside a control's rect. The
## ring is drawn by StyleBoxFlat's 2 px expand margin plus a 2 px border.
func _outside_band_bright_pixels(image: Image, rect: Rect2) -> int:
	var count := 0
	# The control rect is in logical viewport pixels; a HiDPI viewport texture
	# may be larger. Scale the probe rect to the image's own pixel grid.
	var viewport_size := get_viewport().get_visible_rect().size
	var scale := Vector2(image.get_width(), image.get_height()) / viewport_size
	var image_rect := Rect2(rect.position * scale, rect.size * scale)
	var left := int(round(image_rect.position.x))
	var right := int(round(image_rect.end.x))
	var top := int(round(image_rect.position.y))
	var bottom := int(round(image_rect.end.y))
	for x in range(left + 4, right - 4):
		for offset in [1, 2, 3, 4]:
			count += _bright_pixel(image, x, top - offset)
			count += _bright_pixel(image, x, bottom + offset)
	for y in range(top + 4, bottom - 4):
		for offset in [1, 2, 3, 4]:
			count += _bright_pixel(image, left - offset, y)
			count += _bright_pixel(image, right + offset, y)
	return count

func _bright_pixel(image: Image, x: int, y: int) -> int:
	if x < 0 or y < 0 or x >= image.get_width() or y >= image.get_height():
		return 0
	var color := image.get_pixel(x, y)
	return 1 if minf(color.r, minf(color.g, color.b)) > 0.65 else 0

## HPA-698 final review: command feedback (rejected orders, armed targets) is
## drawn before the bottom selection card, so it must sit wholly above it.
func _assert_command_status_above_selection() -> bool:
	var status := get_node_or_null("Main/HUD/CommandStatus") as Label
	var selection_card := get_node_or_null("Main/HUD/SelectionPanel") as Panel
	if status == null or selection_card == null:
		_fail("CommandStatus or SelectionPanel is missing for the layout check")
		return false
	var status_rect := status.get_global_rect()
	var card_rect := selection_card.get_global_rect()
	if not status.is_visible_in_tree() or status.text.is_empty() \
			or not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).encloses(status_rect) \
			or status_rect.intersects(card_rect) or status_rect.end.y > card_rect.position.y:
		_fail("CommandStatus is not wholly above the selection card: status=%s card=%s" % [
			status_rect, card_rect])
		return false
	# The dark status plate keeps its left/bottom anchoring and 24 px height,
	# grows with the shaped text up to the authored 504 px row, and carries its
	# own flat dark plate behind the outlined ink.
	var shaped_status := SmokeHelpers.shaped_text_size(status)
	var status_plate := status.get_theme_stylebox("normal") as StyleBoxFlat
	if not is_equal_approx(status_rect.position.x, 216.0) \
			or not is_equal_approx(status_rect.end.y, 502.0) \
			or not is_equal_approx(status_rect.size.y, 24.0) \
			or status_rect.size.x < shaped_status.x \
			or status_rect.size.x > 504.0 + 0.5:
		_fail("CommandStatus geometry changed: rect=%s shaped=%s" % [status_rect, shaped_status])
		return false
	if status_plate == null or status_plate.bg_color.a < 0.8 \
			or SmokeHelpers.linear_luminance(status_plate.bg_color) > 0.02:
		_fail("CommandStatus has no dark flat plate: %s" % status_plate)
		return false
	var readability := _command_status_readability_error(status, "opening hint")
	if not readability.is_empty():
		_fail(readability)
		return false
	return true

## The feedback label is 12 px light ink drawn straight over the battlefield;
## the shared Label theme supplies ink only, so bare glyphs reach about 1.1:1
## where the string crosses snow. Require the engine-drawn Label outline to be
## that scoped dark edge, and require the glyphs plus the edge to fit the
## label's own rectangle so the treatment can neither clip nor reach a control.
func _command_status_readability_error(status: Label, where: String) -> String:
	if status == null:
		return "%s: CommandStatus is missing" % where
	var outline_size := status.get_theme_constant("outline_size")
	if outline_size < 3:
		return "%s: CommandStatus dark edge is %d px, not a thick outline" % [
			where, outline_size]
	var outline := status.get_theme_color("font_outline_color")
	if outline.a < 0.85 or outline.get_luminance() > 0.15:
		return "%s: CommandStatus outline is not a dark, opaque edge: %s" % [where, outline]
	var ink_contrast := SmokeHelpers.contrast_ratio(
		status.get_theme_color("font_color"), outline)
	if ink_contrast < 7.0:
		return "%s: CommandStatus ink/outline contrast is %.2f:1" % [where, ink_contrast]
	if status.mouse_filter != Control.MOUSE_FILTER_IGNORE:
		return "%s: CommandStatus no longer ignores the mouse" % where
	var shaped := SmokeHelpers.shaped_text_size(status)
	var edge := float(outline_size) * 2.0
	if shaped.x + edge > status.size.x or shaped.y + edge > status.size.y:
		return "%s: CommandStatus text %.1fx%.1f plus a %d px edge does not fit its %.1fx%.1f rect" % [
			where, shaped.x, shaped.y, outline_size, status.size.x, status.size.y]
	return ""

## HPA-698 visual follow-up: the empty selection card is a quiet placeholder,
## not a second title bar. The oversized Header name dominated the lower panel
## before anything was selected, so the empty state carries one body-size line
## that must fit its own rectangle. Selecting a unit/building still owns the
## Header name.
func _assert_empty_selection_hierarchy() -> bool:
	var name_label := get_node_or_null("Main/HUD/SelectionPanel/SelectionName") as Label
	var hint := get_node_or_null("Main/HUD/SelectionPanel/SelectionLabel") as Label
	if name_label == null or hint == null:
		_fail("empty selection labels are missing under HUD/SelectionPanel")
		return false
	if not name_label.text.is_empty():
		_fail("empty selection renders the heavy title \"%s\" instead of a quiet body hint" % [
			name_label.text])
		return false
	if hint.text != "Nothing selected":
		_fail("empty selection hint reads \"%s\"" % [hint.text])
		return false
	var font_size := hint.get_theme_font_size("font_size")
	if font_size > 14:
		_fail("empty selection hint is %d px; the empty state stays at body size" % [font_size])
		return false
	var shaped := SmokeHelpers.shaped_text_size(hint)
	if shaped.x > hint.size.x + 0.5 or shaped.y > hint.size.y + 0.5:
		_fail("empty selection hint %.1fx%.1f does not fit its %.1fx%.1f rectangle" % [
			shaped.x, shaped.y, hint.size.x, hint.size.y])
		return false
	return true

## HPA-698 presentation contract: one project-wide Frostline theme using the
## bundled Barlow faces (never a system-font assumption), the 15 HPA-695 icons
## imported at 128 px into the existing icon tree, and the UI-kit/screen
## plates the HUD styles with. Asset presence alone is not a rendering check;
## the checkpoint's rendered-frame review covers that separately.
func _assert_frostline_assets() -> bool:
	var theme_path := str(ProjectSettings.get_setting("gui/theme/custom", ""))
	var theme := load(theme_path) as Theme if not theme_path.is_empty() else null
	if theme == null or theme.default_font == null \
			or str(theme.default_font.resource_path) != "res://assets/fonts/Barlow-Regular.ttf":
		_fail("project gui/theme/custom is not the bundled Barlow theme: \"%s\"" % theme_path)
		return false
	# get_stylebox() returns the engine fallback stylebox when the property is
	# absent, so only has_stylebox() can detect a missing UnaffordableTile
	# normal style.
	if not theme.has_stylebox("normal", "UnaffordableTile"):
		_fail("project theme is missing the unaffordable-tile Button variation")
		return false
	# The round order buttons must scale the complete circular source image.
	# Nine-slice margins larger than the rendered button collapse the centre
	# and leave only transparent source corners (the original Task 4 bug).
	var round_texture := load("res://assets/ui/frostline/ui/round_button.png") as Texture2D
	for state in ["normal", "hover", "pressed", "disabled"]:
		if not theme.has_stylebox(state, "OrderButton"):
			_fail("project theme is missing the OrderButton/%s round style" % state)
			return false
		var order_style := theme.get_stylebox(state, "OrderButton") as StyleBoxTexture
		if order_style == null or order_style.texture != round_texture \
				or not is_zero_approx(order_style.texture_margin_left) \
				or not is_zero_approx(order_style.texture_margin_top) \
				or not is_zero_approx(order_style.texture_margin_right) \
				or not is_zero_approx(order_style.texture_margin_bottom):
			_fail("OrderButton/%s does not scale the full round image (margins %s/%s/%s/%s)" % [
				state, order_style.texture_margin_left if order_style != null else -1,
				order_style.texture_margin_top if order_style != null else -1,
				order_style.texture_margin_right if order_style != null else -1,
				order_style.texture_margin_bottom if order_style != null else -1])
			return false
	var license := FileAccess.get_file_as_string("res://assets/fonts/OFL.txt")
	if not license.contains("SIL Open Font License"):
		_fail("bundled Barlow OFL license text is missing")
		return false
	for icon_path in [
		"res://assets/ui/icons/actions/attack_move.png",
		"res://assets/ui/icons/actions/gather.png",
		"res://assets/ui/icons/actions/move.png",
		"res://assets/ui/icons/actions/pause.png",
		"res://assets/ui/icons/actions/rally.png",
		"res://assets/ui/icons/actions/stop.png",
		"res://assets/ui/icons/status/health.png",
		"res://assets/ui/icons/status/idle_workers.png",
		"res://assets/ui/icons/status/locked.png",
		"res://assets/ui/icons/status/mouse_left.png",
		"res://assets/ui/icons/status/mouse_right.png",
		"res://assets/ui/icons/status/mouse_wheel.png",
		"res://assets/ui/icons/status/population.png",
		"res://assets/ui/icons/status/research_rate.png",
		"res://assets/ui/icons/status/time.png",
	]:
		var icon := load(icon_path) as Texture2D
		if icon == null or icon.get_width() != 128 or icon.get_height() != 128:
			_fail("HPA-695 icon is missing or not the 128 px import size: %s" % icon_path)
			return false
	for plate_path in [
		"res://assets/ui/frostline/ui/bar_frame.png",
		"res://assets/ui/frostline/ui/frost_overlay.png",
		"res://assets/ui/frostline/ui/plate.png",
		"res://assets/ui/frostline/ui/portrait_bezel.png",
		"res://assets/ui/frostline/ui/round_button.png",
		"res://assets/ui/frostline/ui/socket.png",
		"res://assets/ui/frostline/ui/tile_locked.png",
		"res://assets/ui/frostline/ui/tile_normal.png",
		"res://assets/ui/frostline/ui/tile_selected.png",
		"res://assets/ui/frostline/ui/tile_unaffordable.png",
		"res://assets/ui/frostline/screens/defeat_banner.png",
		"res://assets/ui/frostline/screens/emblem.png",
		"res://assets/ui/frostline/screens/start_key_art.png",
		"res://assets/ui/frostline/screens/victory_banner.png",
	]:
		if load(plate_path) as Texture2D == null:
			_fail("Frostline UI-kit texture is missing: %s" % plate_path)
			return false
	return true

func _has_visible_icon(root: Node, resource_path: String) -> bool:
	var nodes: Array[Node] = [root]
	nodes.append_array(root.find_children("*", "", true, false))
	for node in nodes:
		if node is CanvasItem and not node.is_visible_in_tree():
			continue
		if node is TextureRect:
			var texture := (node as TextureRect).texture
			if texture != null and texture.resource_path == resource_path:
				return true
		elif node is RichTextLabel and (node as RichTextLabel).text.contains(resource_path):
			return true
	return false

## Painted-texture import check (HPA-697): the runtime texture must load
## with generated mipmaps, an alpha channel, and a CPU-readable uncompressed
## (lossless) image, and — under an editor binary, where raw sources are
## readable — base-mip pixels byte-identical to the committed PNG. Exports
## remap textures into the PCK, so the source half is gated on the editor
## binary.
func _assert_painted_import(path: String) -> bool:
	if not ResourceLoader.exists(path):
		_fail("painted texture import is missing: %s" % path)
		return false
	var texture := load(path) as Texture2D
	if texture == null:
		_fail("painted texture did not load as a Texture2D: %s" % path)
		return false
	var image := texture.get_image()
	if image == null:
		_fail("painted texture carries no CPU-readable image: %s" % path)
		return false
	if image.is_compressed():
		_fail("painted texture import is not lossless: %s format=%s" % [path, image.get_format()])
		return false
	if not image.has_mipmaps():
		_fail("painted texture import generated no mipmaps: %s" % path)
		return false
	if not image.detect_alpha():
		_fail("painted texture lost its alpha channel: %s" % path)
		return false
	if OS.has_feature("editor"):
		var source := Image.new()
		var source_error := source.load_png_from_buffer(FileAccess.get_file_as_bytes(path))
		if source_error != OK or source.get_size() != image.get_size() \
				or source.get_data() != image.get_data().slice(0, image.get_mipmap_offset(1)):
			_fail("imported painted texture diverges from its committed source: %s" % path)
			return false
	return true

func _roof_pick_point(view: Node3D, camera: Camera3D, viewport_size: Vector2, main: Node) -> Vector2:
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return Vector2.INF
	var screen_center := camera.unproject_position(view.global_position)
	# Painted kinds sample opaque artwork texels through the live sprite
	# transform instead of roof faces; the sprite-less placeholder keeps the
	# mesh triangle scan below.
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if not sprites.is_empty():
		return _sprite_pick_point(view, sprites[0] as Sprite3D, camera, viewport_size, main)
	var roof_faces: Array[Array] = []
	for node in model.find_children("*", "MeshInstance3D", true, false):
		var mesh_instance := node as MeshInstance3D
		if mesh_instance.mesh == null:
			continue
		for surface_index in mesh_instance.mesh.get_surface_count():
			var arrays := mesh_instance.mesh.surface_get_arrays(surface_index)
			var vertices := arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array
			var indices = arrays[Mesh.ARRAY_INDEX]
			var triangle_count := int(indices.size() / 3) if indices != null and not indices.is_empty() else int(vertices.size() / 3)
			for face_index in triangle_count:
				var va := vertices[indices[face_index * 3]] if indices != null and not indices.is_empty() else vertices[face_index * 3]
				var vb := vertices[indices[face_index * 3 + 1]] if indices != null and not indices.is_empty() else vertices[face_index * 3 + 1]
				var vc := vertices[indices[face_index * 3 + 2]] if indices != null and not indices.is_empty() else vertices[face_index * 3 + 2]
				var a: Vector3 = mesh_instance.global_transform * va
				var b: Vector3 = mesh_instance.global_transform * vb
				var c: Vector3 = mesh_instance.global_transform * vc
				if (b - a).cross(c - a).normalized().y <= 0.5:
					continue
				roof_faces.append([a, b, c, (a + b + c) / 3.0])
	roof_faces.sort_custom(func(a, b): return a[3].y > b[3].y)
	for face in roof_faces:
		var farthest_vertex: Vector3 = face[0]
		var farthest_distance := -1.0
		for vertex_index in 3:
			var vertex := face[vertex_index] as Vector3
			var distance := screen_center.distance_to(camera.unproject_position(vertex))
			if distance > farthest_distance:
				farthest_distance = distance
				farthest_vertex = vertex
		var interior := (face[3] as Vector3) + (farthest_vertex - (face[3] as Vector3)) * 0.75
		var candidate := camera.unproject_position(interior)
		if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate):
			continue
		if screen_center.distance_to(candidate) <= main.CLICK_RADIUS + 5.0:
			continue
		var projected_triangle := PackedVector2Array([
				camera.unproject_position(face[0] as Vector3),
				camera.unproject_position(face[1] as Vector3),
				camera.unproject_position(face[2] as Vector3)])
		if not Geometry2D.is_point_in_polygon(candidate, projected_triangle):
			continue
		if (main.call("_nearest_view", "unit_views", candidate, 1) as Node3D) != null:
			continue
		if main.call("_building_at", candidate, 1) == view:
			return candidate
	return Vector2.INF

## Painted-silhouette pick points (HPA-697): project opaque artwork texels
## on a coarse grid through the live sprite transform, keeping the
## roof-path guards — inside the viewport, beyond the legacy center
## radius, no unit on the point, and the alpha-aware building picker must
## resolve the point to this view. Farthest valid point wins.
func _sprite_pick_point(view: Node3D, sprite: Sprite3D, camera: Camera3D, viewport_size: Vector2, main: Node) -> Vector2:
	var view_script: Script = view.get_script()
	var mask: BitMap = view_script.alpha_mask(sprite.texture)
	if mask == null:
		return Vector2.INF
	var screen_center := camera.unproject_position(view.global_position)
	var size := mask.get_size()
	var best := Vector2.INF
	var best_distance := -1.0
	for row in range(0, int(size.y), 16):
		for col in range(0, int(size.x), 16):
			if not mask.get_bitv(Vector2i(col, row)):
				continue
			var world: Vector3 = sprite.global_transform * view_script.sprite_local_from_pixel(sprite, Vector2(col, row))
			var candidate := camera.unproject_position(world)
			if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
					or screen_center.distance_to(candidate) <= main.CLICK_RADIUS + 5.0 \
					or (main.call("_unit_pick_at", candidate, 1) as Node3D) != null \
					or (main.call("_building_at", candidate, 1) as Node3D) != view:
				continue
			var distance := screen_center.distance_to(candidate)
			if distance > best_distance:
				best = candidate
				best_distance = distance
	return best

func _radius_steal_pick_point(view: Node3D, neighbor: Node3D, camera: Camera3D, viewport_size: Vector2, main: Node) -> Vector2:
	var model := view.get_node_or_null("Model") as Node3D
	var neighbor_model := neighbor.get_node_or_null("Model") as Node3D
	if model == null or neighbor_model == null:
		return Vector2.INF
	var view_rect: Rect2 = main.call("_projected_art_rect", view, model)
	var neighbor_rect: Rect2 = main.call("_projected_art_rect", neighbor, neighbor_model)
	var view_screen := camera.unproject_position(view.global_position)
	var neighbor_screen := camera.unproject_position(neighbor.global_position)
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	# Painted kinds: opaque texel samples on the live sprite plane carry the
	# same rect/HUD/unit/margin guards; the sprite-less placeholder keeps
	# the upward roof-face interior-point scan below.
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if not sprites.is_empty():
		var view_script: Script = view.get_script()
		var sprite := sprites[0] as Sprite3D
		var mask: BitMap = view_script.alpha_mask(sprite.texture)
		if mask == null:
			return Vector2.INF
		var mask_size := mask.get_size()
		var sprite_best := Vector2.INF
		var sprite_best_margin := 0.0
		for row in range(0, int(mask_size.y), 16):
			for col in range(0, int(mask_size.x), 16):
				if not mask.get_bitv(Vector2i(col, row)):
					continue
				var world: Vector3 = sprite.global_transform * view_script.sprite_local_from_pixel(sprite, Vector2(col, row))
				var candidate := camera.unproject_position(world)
				if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
						or not view_rect.has_point(candidate) \
						or neighbor_rect.has_point(candidate) \
						or hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(candidate)) \
						or (main.call("_unit_pick_at", candidate, 1) as Node3D) != null:
					continue
				var neighbor_distance := neighbor_screen.distance_to(candidate)
				if neighbor_distance > main.CLICK_RADIUS:
					continue
				var margin := view_screen.distance_to(candidate) - neighbor_distance
				if margin > sprite_best_margin:
					sprite_best = candidate
					sprite_best_margin = margin
		return sprite_best
	var roof_faces: Array[Array] = []
	for node in model.find_children("*", "MeshInstance3D", true, false):
		var mesh_instance := node as MeshInstance3D
		if mesh_instance.mesh == null:
			continue
		for surface_index in mesh_instance.mesh.get_surface_count():
			var arrays := mesh_instance.mesh.surface_get_arrays(surface_index)
			var vertices := arrays[Mesh.ARRAY_VERTEX] as PackedVector3Array
			var indices = arrays[Mesh.ARRAY_INDEX]
			var triangle_count := int(indices.size() / 3) if indices != null and not indices.is_empty() else int(vertices.size() / 3)
			for face_index in triangle_count:
				var va := vertices[indices[face_index * 3]] if indices != null and not indices.is_empty() else vertices[face_index * 3]
				var vb := vertices[indices[face_index * 3 + 1]] if indices != null and not indices.is_empty() else vertices[face_index * 3 + 1]
				var vc := vertices[indices[face_index * 3 + 2]] if indices != null and not indices.is_empty() else vertices[face_index * 3 + 2]
				var a: Vector3 = mesh_instance.global_transform * va
				var b: Vector3 = mesh_instance.global_transform * vb
				var c: Vector3 = mesh_instance.global_transform * vc
				if (b - a).cross(c - a).normalized().y <= 0.5:
					continue
				roof_faces.append([a, b, c])
	roof_faces.sort_custom(func(a, b): return (a[0] + a[1] + a[2]).y > (b[0] + b[1] + b[2]).y)
	var best := Vector2.INF
	var best_margin := 0.0
	for face in roof_faces:
		var centroid: Vector3 = (face[0] + face[1] + face[2]) / 3.0
		var projected_triangle := PackedVector2Array([
				camera.unproject_position(face[0] as Vector3),
				camera.unproject_position(face[1] as Vector3),
				camera.unproject_position(face[2] as Vector3)])
		var interior_points: Array[Vector3] = [centroid]
		for vertex_index in 3:
			var vertex := face[vertex_index] as Vector3
			interior_points.append(centroid + (vertex - centroid) * 0.5)
			interior_points.append(centroid + (vertex - centroid) * 0.8)
		for vertex_index in 3:
			var edge_mid := ((face[vertex_index] as Vector3) + (face[(vertex_index + 1) % 3] as Vector3)) * 0.5
			interior_points.append(centroid + (edge_mid - centroid) * 0.9)
		for world_point in interior_points:
			var candidate := camera.unproject_position(world_point)
			if not Geometry2D.is_point_in_polygon(candidate, projected_triangle) \
					or not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
					or not view_rect.has_point(candidate) \
					or neighbor_rect.has_point(candidate) \
					or hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(candidate)) \
					or (main.call("_nearest_view", "unit_views", candidate, 1) as Node3D) != null:
				continue
			var neighbor_distance := neighbor_screen.distance_to(candidate)
			if neighbor_distance > main.CLICK_RADIUS:
				continue
			var margin := view_screen.distance_to(candidate) - neighbor_distance
			if margin > best_margin:
				best = candidate
				best_margin = margin
	return best

## HPA-697 Step 2 overlap pick points: scan the painted view's opaque art
## pixels for one where `unit` wins or loses to `view` under the live
## `_unit_pick_at` / `_building_beats_unit` rules (`want_unit_first`).
func _overlap_pick_point(view: Node3D, unit: Node3D, want_unit_first: bool, camera: Camera3D, viewport_size: Vector2, main: Node) -> Vector2:
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return Vector2.INF
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if sprites.is_empty():
		return Vector2.INF
	var sprite := sprites[0] as Sprite3D
	var view_script: Script = view.get_script()
	var mask: BitMap = view_script.alpha_mask(sprite.texture)
	if mask == null:
		return Vector2.INF
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var unit_screen := camera.unproject_position(unit.global_position)
	var mask_size := mask.get_size()
	var best := Vector2.INF
	var best_distance := -1.0
	for row in range(0, int(mask_size.y), 8):
		for col in range(0, int(mask_size.x), 8):
			if not mask.get_bitv(Vector2i(col, row)):
				continue
			var world: Vector3 = sprite.global_transform * view_script.sprite_local_from_pixel(sprite, Vector2(col, row))
			var candidate := camera.unproject_position(world)
			if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
					or hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(candidate)):
				continue
			var hit: Dictionary = main.call("_building_hit_at", candidate, 0)
			if hit.get("view") != view or is_inf(float(hit.get("depth", INF))):
				continue
			if (main.call("_unit_pick_at", candidate, 1) as Node3D) != unit:
				continue
			var origin := camera.project_ray_origin(candidate)
			var direction := camera.project_ray_normal(candidate)
			var building_beats := bool(main.call("_building_beats_unit", hit, unit, origin, direction))
			if want_unit_first and building_beats:
				continue
			if not want_unit_first and not building_beats:
				continue
			var unit_distance := unit_screen.distance_to(candidate)
			if best_distance < 0.0 or unit_distance < best_distance:
				best = candidate
				best_distance = unit_distance
	return best

## Hop one worker to a cell-centred spot through the real bridge move path,
## waiting for sim acceptance, the arrival radius and a settled Idle task.
func _hop_worker(unit: Node3D, target: Vector2, tolerance: float, why: String) -> bool:
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the sim for the %s hop" % why)
		return false
	var revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([int(unit.get_meta("unit_id", -1))]), target):
		_fail("%s move was not queued" % why)
		return false
	if not await _wait_until(_accepted_since.bind(revision), 10.0, "%s move was not accepted by the sim" % why):
		return false
	var unit_id := int(unit.get_meta("unit_id", -1))
	if not await _wait_until(func():
			var view := _unit_view(unit_id)
			return view != null \
				and view.global_position.distance_to(Vector3(target.x, 0.0, target.y)) <= tolerance \
				and _unit_idle(view),
			30.0, "the %s worker never arrived near %s" % [why, target]):
		return false
	# Let the hand-rolled per-tick view sync catch up with the settled sim
	# position before any screen-space scan or click derives from the view.
	for _settle in 3:
		await get_tree().process_frame
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the %s hop" % why)
		return false
	return true

## Placed sites that have not completed yet, as `Kind id` strings — the
## automatic staffing clock's live work list.
func _incomplete_site_ids() -> Array:
	var ids := []
	for node in get_tree().get_nodes_in_group("building_views"):
		var view := node as Node3D
		var id := int(view.get_meta("building_id", -1))
		if not bool(GrusBridge.building_snapshot(id).get("complete", true)):
			ids.append("%s %d" % [str(view.get_meta("building_kind", "")), id])
	return ids

## The automatic idle sweep hires any Idle worker as soon as its move order
## completes, so a parked-worker leg must run with no understaffed site alive.
## Accelerate until every placed site reports complete; a worker left Idle then
## stays parked.
func _drain_construction_sites(why: String) -> bool:
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the sim for the %s site drain" % why)
		return false
	var drained := await _wait_until(func():
		return _incomplete_site_ids().is_empty(),
		3.0, "understaffed sites stayed unfinished for the %s parked-worker leg" % why,
		func(): return "incomplete=%s" % str(_incomplete_site_ids()))
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the %s site drain" % why)
		return false
	return drained

## Hop one worker through the real bridge move path to the first candidate
## cell whose move the sim accepts, then wait for arrival, settle and Idle.
## Used where the target ground's walkability is not knowable in advance, so
## a rejected goal must try the next cell instead of failing the leg.
func _hop_worker_to_first_cell(unit: Node3D, cells: Array[Vector2], tolerance: float, why: String) -> Vector2:
	var unit_id := int(unit.get_meta("unit_id", -1))
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the sim for the %s hop" % why)
		return Vector2.INF
	var chosen := Vector2.INF
	for cell in cells:
		var revision := int(GrusBridge.command_feedback_revision())
		if not GrusBridge.move_units(PackedInt32Array([unit_id]), cell):
			continue
		# Ten seconds per candidate, never past the smoke-wide envelope:
		# the frame loop below awaits physics frames, so a starved host
		# could otherwise spend the whole CI budget inside one candidate
		# and be killed before the "never accepted" diagnostic below runs.
		var verdict_deadline_msec := mini(
			Time.get_ticks_msec() + 10000, _smoke_deadline_msec)
		while Time.get_ticks_msec() < verdict_deadline_msec:
			if _accepted_since(revision):
				# Acceptance alone does not name the destination: when the
				# requested cell is already reserved the sim assigns a free
				# neighbour instead — that arrival would never land inside
				# tolerance, so commit only on the assigned route.
				if _hop_assigned_to(unit_id, cell, tolerance):
					chosen = cell
				break
			if int(GrusBridge.command_feedback_revision()) > revision:
				break
			await get_tree().physics_frame
		if chosen != Vector2.INF:
			break
	if chosen == Vector2.INF:
		_fail("%s move was never accepted for any candidate cell" % why)
		return Vector2.INF
	if not await _wait_until(func():
			var view := _unit_view(unit_id)
			return view != null \
				and view.global_position.distance_to(Vector3(chosen.x, 0.0, chosen.y)) <= tolerance \
				and _unit_idle(view),
			30.0, "the %s worker never arrived near %s" % [why, chosen]):
		return Vector2.INF
	for _settle in 3:
		await get_tree().process_frame
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the %s hop" % why)
		return Vector2.INF
	return chosen

## Whether the accepted move actually routes the worker to the requested
## cell: the live MoveOrder goal is authoritative, and when the order
## already finished (a zero-waypoint accept at high sim speed drops the
## goal immediately) the authoritative position answers instead. A goal
## cell is compared against the sim's world_to_cell floor of the request.
func _hop_assigned_to(unit_id: int, cell: Vector2, tolerance: float) -> bool:
	var task: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
	var goal_x := int(task.get("move_goal_x", -1))
	var goal_y := int(task.get("move_goal_y", -1))
	if goal_x >= 0:
		return goal_x == floori(cell.x) and goal_y == floori(cell.y)
	return Vector2(float(task.get("pos_x", 0.0)), float(task.get("pos_y", 0.0))) \
		.distance_to(cell) <= tolerance

func _clear_click_point(viewport_size: Vector2, main: Node) -> Vector2:
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	for row in [viewport_size.y - 30.0, viewport_size.y - 60.0, viewport_size.y * 0.5, 40.0]:
		for column in range(20, int(viewport_size.x) - 20, 40):
			var point := Vector2(float(column), row)
			if hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(point)):
				continue
			if (main.call("_building_at", point, 0) as Node3D) != null:
				continue
			if (main.call("_nearest_view", "unit_views", point, 0) as Node3D) != null:
				continue
			return point
	return Vector2.INF

## Scan the screen patch above a transit worker's ground projection for a
## Gate-beam pixel in the bug regime: a real art hit whose depth sits
## strictly between the worker's own mesh hit and its +0.15 feet anchor —
## beam nearer than the feet rule's reference but behind the visible body.
## Any mesh-covered pixel counts, not just the centre column: the centre
## ray grazes the silhouette edge within a float-rounding stride across
## arches (ARM passes, x86 CI missed deterministically), so scan a small
## patch and keep the qualifying pixel with the deepest margin on BOTH
## bounds — the 0.15 depth margins themselves are the contract and stay
## exactly as the controller compares them. The caller re-derives the
## pick right before the verdict click.
## Returns [screen_point, gate_depth, unit_depth] or [] when no such pixel
## exists at this position.
func _beam_overlap_pick(transit_view: Node3D, transit_model: Node3D,
		camera: Camera3D, main: Node, gate_view: Node3D) -> Array:
	var feet_screen: Vector2 = camera.unproject_position(transit_view.global_position)
	var best: Array = []
	var best_margin := -INF
	for dx in [-6.0, -3.0, 0.0, 3.0, 6.0]:
		for dy in range(3, 43, 3):
			var candidate := feet_screen + Vector2(dx, -float(dy))
			var ray_o := camera.project_ray_origin(candidate)
			var ray_d := camera.project_ray_normal(candidate)
			var hit: Dictionary = main.call("_building_hit_at", candidate, 1)
			if hit.get("view") != gate_view:
				continue
			var gate_depth := float(hit.get("depth", INF))
			var unit_depth := float(main.call("_model_ray_hit_depth",
					transit_model, ray_o, ray_d))
			if gate_depth >= INF or unit_depth < 0.0 \
					or gate_depth - unit_depth < 0.15:
				continue
			var anchor := (transit_view.global_position \
					+ Vector3(0.0, 0.15, 0.0) - ray_o).dot(ray_d)
			if gate_depth >= anchor:
				continue
			var margin := minf(gate_depth - unit_depth - 0.15, anchor - gate_depth)
			if margin > best_margin:
				best_margin = margin
				best = [candidate, gate_depth, unit_depth]
	return best

func _assert_overlapping_building_pick(main: Node, camera: Camera3D, viewport_size: Vector2) -> bool:
	var point := viewport_size * 0.5
	var origin := camera.project_ray_origin(point)
	var direction := camera.project_ray_normal(point)
	var views: Array[Node3D] = []
	# Insert the far view last so a last-hit-wins regression fails.
	for distance in [4.0, 7.0]:
		var view := Node3D.new()
		var model := Node3D.new()
		model.name = "Model"
		var mesh := MeshInstance3D.new()
		mesh.mesh = BoxMesh.new()
		model.add_child(mesh)
		view.add_child(model)
		add_child(view)
		view.global_position = origin + direction * distance
		view.add_to_group("building_views")
		views.append(view)
	var near_first := main.call("_building_at", point, 0) as Node3D
	remove_child(views[0])
	add_child(views[0])
	var near_last := main.call("_building_at", point, 0) as Node3D
	var ok := near_first == views[0] and near_last == views[0]
	for view in views:
		view.free()
	if not ok:
		_fail("overlapping building silhouettes did not pick the foreground model")
	return ok

## Pure cadence-interpolation verdict over a sampled frame trace. Returns a
## Dictionary {error, worst_excess, max_subtick_step, worst_snap_step} so both
## the live 20 Hz motion window and synthetic snap-only traces run through
## the exact same threshold math.
func _cadence_interpolation_metrics(step_deltas: Array[float], step_elapsed_s: Array[float],
		cadence_speed: float, frames_observed: int, visual_changes: int, mean_frame_s: float) -> Dictionary:
	var worst_excess := 0.0
	var max_subtick_step := 0.0
	var worst_snap_step := 0.0
	var tick_step := cadence_speed * 0.05
	for i in range(step_deltas.size()):
		worst_excess = maxf(worst_excess,
			step_deltas[i] - (cadence_speed * step_elapsed_s[i] + tick_step) * 1.25)
		if step_elapsed_s[i] < 0.05:
			max_subtick_step = maxf(max_subtick_step, step_deltas[i])
			# A non-interpolated view delivers the whole 20 Hz tick inside
			# one rendered frame — a step no smoothly lerped view can produce
			# on a sub-tick interval. The elapsed-scaled bound (1.05 headroom)
			# separates the two while it still can (0.276 smooth vs 0.30 snap
			# at 46 ms), but near the tick period the gap closes: at 48 ms
			# smooth is 0.288, the scaled bound is 0.3024, and a full-tick
			# 0.30 snap slips through. A sub-tick frame that still delivers
			# ~the whole tick therefore flags on the second clause instead;
			# its elapsed-scaled 1.02 conjunct keeps ~2% timing-jitter margin
			# on smooth motion. Frames inside the last ~1 ms before the tick
			# boundary cannot be told apart by step size and stay uncovered.
			if step_deltas[i] > maxf(0.25, cadence_speed * step_elapsed_s[i] * 1.05) \
					or (step_deltas[i] >= tick_step * 0.98
						and step_deltas[i] > cadence_speed * step_elapsed_s[i] * 1.02):
				worst_snap_step = maxf(worst_snap_step, step_deltas[i])
	var error := ""
	if worst_excess > 0.25 or visual_changes < 2:
		error = "20 Hz presentation is not interpolated: worst step excess %.3f across %d visual changes" % [
			worst_excess, visual_changes]
	elif (mean_frame_s < 0.025 and visual_changes * 5 < frames_observed * 3) \
			or (mean_frame_s >= 0.025 and mean_frame_s < 0.045 \
				and (visual_changes * 5 < frames_observed * 4 or worst_snap_step > 0.0)):
		error = "20 Hz view snaps between ticks without interpolation: %d of %d rendered frames showed motion (mean frame %.4fs, max sub-tick step %.3f, worst snap step %.3f)" % [
			visual_changes, frames_observed, mean_frame_s, max_subtick_step, worst_snap_step]
	return {
		"error": error,
		"worst_excess": worst_excess,
		"max_subtick_step": max_subtick_step,
		"worst_snap_step": worst_snap_step,
	}

## Labelled white-box presentation test for unit/building depth picking:
## the game has no foreign buildings and pre-wave runs have no aliens, so
## synthetic views pin the controller's depth-arbitration, occlusion,
## fallback-suppress, and team/fog-filter rules without sending fake ids to
## GrusBridge. Live alien targeting stays in combat_lifecycle_smoke_test.
func _assert_presentation_overlap_pick(main: Node, camera: Camera3D) -> bool:
	var point := get_viewport().get_visible_rect().size * 0.5
	var origin := camera.project_ray_origin(point)
	var direction := camera.project_ray_normal(point)
	var side := (camera.global_transform.basis.x).normalized()
	var views: Array[Node3D] = []
	# Enemy units straddle the box silhouette's ~5.75 depth with distinct
	# projected offsets; the friendly and hidden units sit tighter to the
	# click so a broken filter would win.
	for placement in [[9002, 2, 7.0, 0.2], [9003, 2, 4.5, 0.1], [9004, 1, 3.9, 0.05], [9005, 2, 4.0, 0.05]]:
		var unit := Node3D.new()
		unit.set_meta("team_id", placement[1])
		unit.set_meta("unit_id", placement[0])
		add_child(unit)
		unit.global_position = origin + direction * float(placement[2]) + side * float(placement[3])
		unit.add_to_group("unit_views")
		views.append(unit)
	views[3].visible = false
	# Attach a 3-world-unit sprite under Model so _unit_mesh_hit_at and
	# _building_beats_unit inspect its real mesh: when the click ray meets
	# the unit's Model that mesh depth decides; when the ray hits the lower
	# sprite behind the building (depth ~7.0 > ~5.75), or misses Model and
	# uses the +0.15 y ground anchor, the building still wins.
	var tall_probe := Image.create(16, 96, false, Image.FORMAT_RGBA8)
	tall_probe.fill(Color(0.85, 0.2, 0.2, 1.0))
	var tall_sprite := Sprite3D.new()
	tall_sprite.texture = ImageTexture.create_from_image(tall_probe)
	tall_sprite.pixel_size = 3.0 / 96.0
	tall_sprite.position.y = 1.5
	var tall_model := Node3D.new()
	tall_model.name = "Model"
	tall_model.add_child(tall_sprite)
	views[1].add_child(tall_model)
	var building := Node3D.new()
	building.set_meta("team_id", 2)
	building.set_meta("building_id", 9101)
	var model := Node3D.new()
	model.name = "Model"
	var mesh := MeshInstance3D.new()
	var box := BoxMesh.new()
	# Half-width 0.25 keeps the box an opaque hit for the in-front/behind
	# cases while leaving lateral offsets inside the 20px center radius that
	# miss the silhouette — the only geometry where a genuine fallback-only
	# hit exists at this framing.
	box.size = Vector3(0.5, 1.0, 0.5)
	mesh.mesh = box
	model.add_child(mesh)
	building.add_child(model)
	add_child(building)
	building.global_position = origin + direction * 6.0
	building.add_to_group("building_views")
	views.append(building)

	var enemy: Node3D = main.call("_nearest_enemy_view", point)
	var ok := enemy == views[1]
	if not ok:
		_fail("presentation overlap: ignored in-front enemy unit: view=%s" % str(enemy))
	# With that tall unit behind the opaque silhouette, the ray hits the lower
	# Model at depth ~7.0 > ~5.75, so the building wins — EXCEPT if a second
	# visible enemy unit (`views[0]`) is within 20 px beside it? Park `views[0]`
	# further so only `views[1]` is eligible first, then test the fallback!
	views[0].global_position = origin + direction * 7.0 + side * 5.0
	views[1].global_position = origin + direction * 7.0 + side * 0.1
	enemy = main.call("_nearest_enemy_view", point)
	if enemy != building:
		_fail("presentation overlap: tall unit Model behind opaque silhouette stole the roof: view=%s" % str(enemy))
		ok = false
	# When a hidden mesh-hit unit (`views[1]`) is occluded behind the building
	# while a visible unit (`views[0]`) stands within 20 px in front/beside
	# it, `_unit_pick_at` must fall back to `views[0]` instead of giving the
	# click to the building.
	views[0].global_position = origin + direction * 4.5 + side * 0.2
	enemy = main.call("_nearest_enemy_view", point)
	if enemy != views[0]:
		_fail("presentation overlap: hidden mesh-hit unit behind building masked visible 20px enemy unit: view=%s" % str(enemy))
		ok = false
	# Same fallback-to-visible-unit check for left-click `_select_at` on Team 1.
	views[2].visible = false
	views[0].set_meta("team_id", 1)
	views[1].set_meta("team_id", 1)
	building.set_meta("team_id", 1)
	main.call("_index_views")
	main.selected_ids.clear()
	main.selected_building_id = -1
	main.call("_select_at", point, false)
	if (main.selected_ids as Array) != [9002] or int(main.selected_building_id) != -1:
		_fail("presentation overlap: left-click gave hidden mesh-hit unit click to building instead of visible 20px unit (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	# The occluded mesh hit belonging to the OTHER team must not block that
	# same 20 px fallback: an alien hidden behind the friendly roof leaves
	# the visible friendly selectable — its team rule only applies once the
	# body is known uncovered by the foreground building.
	views[1].set_meta("team_id", 2)
	main.call("_index_views")
	main.selected_ids.clear()
	main.selected_building_id = -1
	main.call("_select_at", point, false)
	if (main.selected_ids as Array) != [9002] or int(main.selected_building_id) != -1:
		_fail("presentation overlap: occluded alien mesh blocked the visible 20px friendly pick (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	# Mirrored for the enemy pick: a friendly body hidden behind an opaque
	# enemy building must not block the visible enemy within 20 px.
	views[0].set_meta("team_id", 2)
	views[1].set_meta("team_id", 1)
	building.set_meta("team_id", 2)
	main.call("_index_views")
	enemy = main.call("_nearest_enemy_view", point)
	if enemy != views[0]:
		_fail("presentation overlap: occluded friendly mesh blocked the visible 20px enemy pick: view=%s" % str(enemy))
		ok = false
	views[0].set_meta("team_id", 1)
	building.set_meta("team_id", 1)
	# Left-click `_select_at` with an opaque enemy building hiding a Team-1
	# unit must select neither the hidden unit nor the enemy building.
	views[0].global_position = origin + direction * 7.0 + side * 5.0
	building.set_meta("team_id", 2)
	main.call("_index_views")
	main.selected_ids.clear()
	main.selected_building_id = -1
	main.call("_select_at", point, false)
	if not (main.selected_ids as Array).is_empty() or int(main.selected_building_id) != -1:
		_fail("presentation overlap: left-click selected through opaque enemy building (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	views[2].visible = true
	views[0].set_meta("team_id", 2)
	views[1].set_meta("team_id", 2)
	main.call("_index_views")
	# Restore `views[0]` inside 20 px and park `views[1]` away for the
	# fallback-only enemy building check.
	views[0].global_position = origin + direction * 7.0 + side * 0.2
	views[1].global_position = origin + direction * 7.0 + side * 5.0
	var fallback_ready := false
	for offset in [0.05, 0.1, 0.2, 0.28, 0.32]:
		building.global_position = origin + direction * 6.0 + side * offset
		var fallback_hit: Dictionary = main.call("_building_hit_at", point, 2)
		if fallback_hit.get("view") == building and is_inf(float(fallback_hit.get("depth", INF))):
			fallback_ready = true
			break
	if not fallback_ready:
		_fail("no lateral offset yielded a genuine fallback-only enemy building hit (view with INF depth) for the picker probe")
		ok = false
	enemy = main.call("_nearest_enemy_view", point)
	if enemy != views[0]:
		_fail("presentation overlap: fallback-only enemy building stole the unit: view=%s" % str(enemy))
		ok = false
	# Friendly roof hiding a mesh-only enemy unit — even with a fallback-only
	# or behind-roof enemy building present — must keep the click a move (null).
	building.set_meta("team_id", 1)
	building.global_position = origin + direction * 6.0
	var behind_enemy_building := Node3D.new()
	behind_enemy_building.set_meta("team_id", 2)
	behind_enemy_building.set_meta("building_id", 9103)
	var behind_model := Node3D.new()
	behind_model.name = "Model"
	var behind_mesh := MeshInstance3D.new()
	var behind_box := BoxMesh.new()
	behind_box.size = Vector3(0.5, 1.0, 0.5)
	behind_mesh.mesh = behind_box
	behind_model.add_child(behind_mesh)
	behind_enemy_building.add_child(behind_model)
	add_child(behind_enemy_building)
	behind_enemy_building.global_position = origin + direction * 7.5
	behind_enemy_building.add_to_group("building_views")
	views.append(behind_enemy_building)
	var roof_enemy := Node3D.new()
	roof_enemy.set_meta("team_id", 2)
	roof_enemy.set_meta("unit_id", 9102)
	var roof_model := Node3D.new()
	roof_model.name = "Model"
	var roof_mesh := MeshInstance3D.new()
	var roof_box := BoxMesh.new()
	roof_box.size = Vector3(5.0, 1.0, 5.0)
	roof_mesh.mesh = roof_box
	roof_model.add_child(roof_mesh)
	roof_enemy.add_child(roof_model)
	add_child(roof_enemy)
	roof_enemy.global_position = origin + direction * 8.0 + side * 1.8
	roof_enemy.add_to_group("unit_views")
	views.append(roof_enemy)
	views[0].global_position = origin + direction * 7.0 + side * 5.0
	if camera.unproject_position(roof_enemy.global_position).distance_to(point) <= 20.0:
		_fail("the friendly-roof probe's enemy feet are inside the 20 px fallback radius")
		ok = false
	elif main.call("_unit_mesh_hit_at", point).get("view") != roof_enemy:
		_fail("the friendly-roof probe's enemy mesh does not cover the click point")
		ok = false
	else:
		enemy = main.call("_nearest_enemy_view", point)
		if enemy != null:
			_fail("presentation overlap: friendly roof did not suppress enemy unit/behind-building pick: view=%s" % str(enemy))
			ok = false
	# Hidden enemy views never win _nearest_enemy_view.
	building.visible = false
	behind_enemy_building.visible = false
	roof_enemy.visible = false
	views[0].global_position = origin + direction * 7.0 + side * 0.2
	views[0].visible = false
	if main.call("_nearest_enemy_view", point) != null:
		_fail("presentation overlap: fog-hidden enemy views remained pickable")
		ok = false
	for view in views:
		view.free()
	main.selected_ids.clear()
	main.selected_building_id = -1
	main.call("_index_views")
	return ok

## A synthetic unit view carrying a real Model mesh so `_unit_mesh_hit_at`
## can cover a click point with it — the same trick the overlap harness uses
## for buildings. `kind` is only needed when the view must read as a
## combatant to `_selected_worker_ids`.
func _cover_probe_unit(unit_id: int, team: int, kind: String) -> Node3D:
	var unit := Node3D.new()
	unit.set_meta("unit_id", unit_id)
	unit.set_meta("team_id", team)
	if not kind.is_empty():
		unit.set_meta("unit_kind", kind)
	var model := Node3D.new()
	model.name = "Model"
	var mesh := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(0.5, 1.0, 0.5)
	mesh.mesh = box
	model.add_child(mesh)
	unit.add_child(model)
	add_child(unit)
	unit.add_to_group("unit_views")
	return unit

## The unit pick must compare foreground geometry across teams before the
## team rule: a visible body of the other team covers the click, so neither
## the occluded unit's mesh nor the 20 px fallback may pick through it. Two
## synthetic unit views cover the same HUD-clear pixel in both depth orders;
## verdicts run white-box and through real pushed input — a left-click must
## never select the covered friendly, and a combat-unit right-click on the
## covered alien must fall through to a ground move ("Move command queued"),
## never "Attack command queued". The same cover rule reaches buildings: a
## synthetic building sits behind each unit in turn, so `_enemy_pick_at`
## must not return the covered enemy building and `_select_at` must not
## select the covered friendly one — removing the `covered` suppression on
## either path is the regression this leg pins. Runs during Playing so the
## right-click reaches `_issue_context_command`; the fake Guard id is
## rejected by the sim a tick later, which is why the verdict is the label,
## not feedback.
func _assert_cross_team_unit_cover(main: Node, camera: Camera3D, viewport_size: Vector2) -> bool:
	if str(main.get("_armed_order")) != "" or str(main.get("_placement_kind")) != "":
		_fail("the cross-team cover probe needs no armed order or placement: order=%s placement=%s" % [
			str(main.get("_armed_order")), str(main.get("_placement_kind"))])
		return false
	var point := _clear_click_point(viewport_size, main)
	if point == Vector2.INF:
		_fail("no HUD-clear, pick-free pixel exists for the cross-team cover probe")
		return false
	if main.call("_unit_mesh_hit_at", point).get("view") != null:
		_fail("a real unit mesh already covers the cross-team cover probe point")
		return false
	var origin := camera.project_ray_origin(point)
	var direction := camera.project_ray_normal(point)
	var enemy := _cover_probe_unit(9211, 2, "")
	var friendly := _cover_probe_unit(9210, 1, "Guard")
	var ok := true
	# Depth order 1: enemy mesh in front of the friendly mesh. The click is
	# covered ground — a real left-click must select nothing rather than
	# reach through the alien body to the occluded friendly.
	enemy.global_position = origin + direction * 4.5
	friendly.global_position = origin + direction * 7.0
	main.call("_index_views")
	if (main.call("_unit_pick_at", point, 1) as Node3D) != null:
		_fail("cross-team cover: the team-1 pick reached through the foreground enemy mesh")
		ok = false
	if (main.call("_nearest_enemy_view", point) as Node3D) != enemy:
		_fail("cross-team cover: the foreground enemy mesh lost its own pick")
		ok = false
	main.selected_ids.clear()
	main.selected_building_id = -1
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_LEFT)
	if not (main.selected_ids as Array).is_empty() or int(main.selected_building_id) != -1:
		_fail("cross-team cover: a real left-click selected through the foreground enemy body (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	# Depth order 2: friendly mesh in front of the enemy mesh. Left-click
	# selects the visible friendly directly; the same pixel's right-click —
	# with that Guard the selection — must not attack the occluded alien.
	friendly.global_position = origin + direction * 4.5
	enemy.global_position = origin + direction * 7.0
	main.call("_index_views")
	if (main.call("_unit_pick_at", point, 1) as Node3D) != friendly:
		_fail("cross-team cover: the foreground friendly mesh lost its own pick")
		ok = false
	if (main.call("_nearest_enemy_view", point) as Node3D) != null:
		_fail("cross-team cover: the enemy pick reached through the foreground friendly mesh")
		ok = false
	main.selected_ids.clear()
	main.selected_building_id = -1
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_LEFT)
	if (main.selected_ids as Array) != [9210]:
		_fail("cross-team cover: a real left-click did not select the visible friendly unit (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	var status := get_node("Main/HUD/CommandStatus") as Label
	status.text = "<no command issued>"
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_RIGHT)
	if str(status.text) != "Move command queued":
		_fail("cross-team cover: a combat-unit right-click on the occluded alien did not fall through to a move: %s" % status.text)
		ok = false
	# Building cover, both click paths: a building behind the covering unit
	# is covered ground too — `_enemy_pick_at` must suppress the covered
	# enemy building and `_select_at` the covered friendly one.
	var building := Node3D.new()
	building.set_meta("building_id", 9104)
	var building_model := Node3D.new()
	building_model.name = "Model"
	var building_mesh := MeshInstance3D.new()
	var building_box := BoxMesh.new()
	building_box.size = Vector3(0.5, 1.0, 0.5)
	building_mesh.mesh = building_box
	building_model.add_child(building_mesh)
	building.add_child(building_model)
	add_child(building)
	building.global_position = origin + direction * 7.0
	building.add_to_group("building_views")
	# Friendly body in front of an enemy building: the pick sees covered
	# ground and suppresses the building; uncovered, that same building is
	# a direct silhouette hit — the controls pin both directions.
	building.set_meta("team_id", 2)
	friendly.global_position = origin + direction * 4.5
	enemy.visible = false
	main.call("_index_views")
	if (main.call("_building_hit_at", point, 0).get("view") as Node3D) != building \
			or (main.call("_unit_mesh_hit_at", point).get("view") as Node3D) != friendly:
		_fail("cross-team building cover: the staged enemy building / friendly body geometry does not cover the click")
		ok = false
	else:
		if (main.call("_enemy_pick_at", point).get("view") as Node3D) != null:
			_fail("cross-team building cover: the enemy pick reached a building through the foreground friendly body")
			ok = false
		friendly.visible = false
		var uncovered_pick: Dictionary = main.call("_enemy_pick_at", point)
		if (uncovered_pick.get("view") as Node3D) != building \
				or not bool(uncovered_pick.get("direct", false)):
			_fail("cross-team building cover: the uncovered enemy building lost its direct pick (view=%s direct=%s)" % [
				str(uncovered_pick.get("view")), str(uncovered_pick.get("direct", false))])
			ok = false
		friendly.visible = true
	# The covering friendly is itself a real left-click pick; with the Guard
	# selected, a real right-click on the covered enemy building must fall
	# through to a move, never "Attack command queued".
	main.selected_ids.clear()
	main.selected_building_id = -1
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_LEFT)
	if (main.selected_ids as Array) != [9210]:
		_fail("cross-team building cover: a real left-click did not select the covering friendly unit (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	status.text = "<no command issued>"
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_RIGHT)
	if str(status.text) != "Move command queued":
		_fail("cross-team building cover: a combat-unit right-click on the covered enemy building did not fall through to a move: %s" % status.text)
		ok = false
	# Enemy body in front of a friendly building: left-click sees covered
	# ground and selects nothing; with the cover gone the same click
	# selects the building.
	building.set_meta("team_id", 1)
	enemy.global_position = origin + direction * 4.5
	enemy.visible = true
	friendly.visible = false
	main.call("_index_views")
	if (main.call("_unit_pick_at", point, 1) as Node3D) != null:
		_fail("cross-team building cover: the team-1 pick reached a building through the foreground enemy body")
		ok = false
	main.selected_ids.clear()
	main.selected_building_id = -1
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_LEFT)
	if not (main.selected_ids as Array).is_empty() or int(main.selected_building_id) != -1:
		_fail("cross-team building cover: a real left-click selected a friendly building through the enemy body (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	enemy.visible = false
	SmokeHelpers.push_mouse_click(get_tree(), point, MOUSE_BUTTON_LEFT)
	if int(main.selected_building_id) != 9104:
		_fail("cross-team building cover: a real left-click did not select the uncovered friendly building (units=%s building=%s)" % [
			str(main.selected_ids), str(main.selected_building_id)])
		ok = false
	building.free()
	enemy.free()
	friendly.free()
	main.selected_ids.clear()
	main.selected_building_id = -1
	main.call("_index_views")
	return ok

## HPA-1208 story intro through real input on the Start screen. A smoke scene
## instances main.tscn under its own root, so START's intro handover is off
## here (see _assert_start_plays_intro); STORY opens the intro, and every way of
## closing it lands back on Start. Click and Space walk all five panels (clip or
## art and caption from the intro's own table, the last hint saying "begin"),
## and the last click, Esc and SKIP each land back on Start. While it is open no
## key or click reaches the HUD or the world: Tab does not open the Underground
## drawer, Esc does not leave Start and the selection is untouched. The winter
## wind loop starts under the intro and stops again on Start. Each panel plays
## its own voice line, and the voice and clips fall silent on Start. STORY takes
## no keyboard focus, so Space on Start afterwards does not replay the intro.
## The Start key art drifts under the shared weather.
func _assert_story_intro() -> bool:
	var main := get_node("Main")
	var intro := get_node_or_null("Main/HUD/StoryIntro") as StoryIntro
	var story := get_node_or_null("Main/HUD/SessionPanel/StoryButton") as Button
	var start_button := get_node("Main/HUD/SessionPanel/StartButton") as Button
	var controls := get_node("Main/HUD/SessionPanel/ControlsLabel") as Control
	var drawer := get_node("Main/HUD/UndergroundPanel") as Control
	var fx := get_node("Main/CombatFx")
	var wind := ((fx.get("_players") as Dictionary).get("winter_wind") as Array)[0] as AudioStreamPlayer
	if intro == null or story == null:
		_fail("Start is missing the STORY button or the story intro overlay")
		return false
	if intro.visible or intro.panel_index() != -1:
		_fail("the story intro auto-played inside a smoke scene")
		return false
	var story_rect := story.get_global_rect()
	if not story.is_visible_in_tree() or story.disabled \
			or not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).encloses(story_rect) \
			or story_rect.intersects(start_button.get_global_rect()) \
			or story_rect.intersects(controls.get_global_rect()) \
			or story_rect.position.y < start_button.get_global_rect().end.y:
		_fail("STORY is not a visible action under START on the Start screen: %s" % story_rect)
		return false
	var selection_before := (main.selected_ids as Array).duplicate()
	var winds_before := int((fx.get("cue_counts") as Dictionary).get("winter_wind", 0))
	var center := Vector2(TEST_VIEWPORT_SIZE) * 0.5
	SmokeHelpers.push_mouse_click(get_tree(), story_rect.get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not intro.is_visible_in_tree() or intro.panel_index() != 0:
		_fail("STORY did not open the intro on its first panel")
		return false
	if int((fx.get("cue_counts") as Dictionary).get("winter_wind", 0)) != winds_before + 1 \
			or wind.stream_paused:
		_fail("the winter wind loop did not start under the intro")
		return false
	_key_tap(KEY_TAB)
	await get_tree().process_frame
	await get_tree().process_frame
	if drawer.visible or intro.panel_index() != 0:
		_fail("Tab leaked through the intro to the Underground drawer")
		return false
	var caption := intro.get_node("Caption") as Label
	var hint := intro.get_node("Hint") as RichTextLabel
	for index in StoryIntro.PANELS.size():
		if index > 0:
			# Alternate the two real advance inputs: click, Space, click, Space.
			if index % 2 == 1:
				SmokeHelpers.push_mouse_click(get_tree(), center, MOUSE_BUTTON_LEFT)
			else:
				_key_tap(KEY_SPACE)
			if not await _wait_until(func(): return intro.panel_index() == index, 2.0,
					"the intro did not advance to panel %d" % (index + 1)):
				return false
		var panel: Dictionary = StoryIntro.PANELS[index]
		var voice := intro.voice()
		if voice.stream == null or voice.stream.resource_path != str(panel["voice"]):
			_fail("intro panel %d holds the wrong voice line: %s" % [
				index + 1, voice.stream.resource_path if voice.stream != null else "none"])
			return false
		if not await _wait_until(func(): return voice.playing, 2.0,
				"intro panel %d did not play its voice line" % (index + 1)):
			return false
		var art := intro.shown_art()
		var video := intro.shown_video()
		var shows := ""
		if panel.has("video"):
			# A clip panel shows its playing video's frames on the art layer.
			if video.is_playing() and art.texture == video.get_video_texture() \
					and video.stream != null:
				shows = video.stream.resource_path
		elif not video.is_playing() and art.texture != null:
			shows = art.texture.resource_path
		if caption.text != str(panel["caption"]) \
				or shows != str(panel.get("video", panel.get("art", ""))):
			_fail("intro panel %d shows the wrong caption, video or art: %s / %s" % [
				index + 1, caption.text, shows])
			return false
		if index > 0:
			# Moving on mid-crossfade must keep the layer being faded over
			# opaque, or the dark backdrop flashes through.
			var outgoing := intro.get_node("ArtClip").get_child(0) as TextureRect
			if outgoing == art or not is_equal_approx(outgoing.modulate.a, 1.0):
				_fail("intro panel %d advanced over a see-through layer: alpha %.2f" % [
					index + 1, outgoing.modulate.a])
				return false
		var last := index == StoryIntro.PANELS.size() - 1
		if hint.get_parsed_text().contains("begin") != last:
			_fail("intro panel %d hint is wrong: %s" % [index + 1, hint.get_parsed_text()])
			return false
		if (index == 1 or last) and SmokeHelpers.capture_enabled():
			# Let the caption finish fading in before the evidence frame.
			await get_tree().create_timer(1.5, true, false, true).timeout
			var capture := await SmokeHelpers.capture_frame(get_tree(), "intro-panel-%d" % (index + 1))
			if not capture.is_empty():
				_fail(capture)
				return false
	SmokeHelpers.push_mouse_click(get_tree(), center, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if intro.visible or str(GrusBridge.session_snapshot().get("phase", "")) != "Start" \
			or not start_button.is_visible_in_tree():
		_fail("the last intro click did not land on Start")
		return false
	var videos := intro.find_children("Video", "VideoStreamPlayer", true, false)
	if wind.playing or intro.voice().playing or videos.size() != 2 \
			or videos.any(func(v): return (v as VideoStreamPlayer).is_playing()):
		_fail("the wind, the voice or an intro video kept playing on Start after the intro")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), story_rect.get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var city_button := get_node("Main/HUD/CommandPanel/RootRow/CityButton") as Button
	var menu_point := city_button.get_global_rect().get_center()
	SmokeHelpers.push_mouse_click(get_tree(), menu_point, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if intro.panel_index() != 1:
		_fail("the first replay click over the build menu did not advance the intro")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), menu_point, MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	if intro.panel_index() != 2:
		_fail("the menu double-click guard swallowed the second intro click")
		return false
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func(): return not intro.visible, 2.0, "Esc did not close the intro"):
		return false
	await get_tree().process_frame
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Start" or drawer.visible:
		_fail("Esc on the intro leaked past Start")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), story_rect.get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var skip := intro.get_node("SkipButton") as Button
	if intro.panel_index() != 0 or not skip.is_visible_in_tree():
		_fail("STORY did not reopen the intro with its SKIP button")
		return false
	SmokeHelpers.push_mouse_click(get_tree(), skip.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if intro.visible or not start_button.is_visible_in_tree() or wind.playing \
			or intro.voice().playing:
		_fail("SKIP did not land on a silent Start")
		return false
	_key_tap(KEY_SPACE)
	await get_tree().process_frame
	await get_tree().process_frame
	if intro.visible or story.has_focus():
		_fail("Space on Start replayed the intro: STORY kept keyboard focus")
		return false
	if (main.selected_ids as Array) != selection_before:
		_fail("intro clicks reached world selection: %s" % str(main.selected_ids))
		return false
	var story_capture := await SmokeHelpers.capture_frame(get_tree(), "start-story")
	if not story_capture.is_empty():
		_fail(story_capture)
		return false
	return true

## HPA-1208: START plays the story intro and the match begins when it closes.
## A smoke scene bypasses this by default (`intro_on_start` is off, so every
## other smoke's START goes straight to Playing); this leg turns it on and
## presses START through real input. The intro opens on its first panel while
## the session stays in Start and the sim stays frozen underneath, with the
## winter wind loop under it. SKIP then lands in Playing: the Start overlay is
## gone, the wind runs on instead of restarting, and the voice and clips fall
## silent.
func _assert_start_plays_intro() -> bool:
	var main := get_node("Main")
	var intro := get_node("Main/HUD/StoryIntro") as StoryIntro
	var start_button := get_node("Main/HUD/SessionPanel/StartButton") as Button
	var backdrop := get_node("Main/HUD/SessionBackdrop") as Control
	var fx := get_node("Main/CombatFx")
	var wind := ((fx.get("_players") as Dictionary).get("winter_wind") as Array)[0] as AudioStreamPlayer
	var prep_theme := ((fx.get("_players") as Dictionary).get("prep_theme") as Array)[0] as AudioStreamPlayer
	if bool(main.get("intro_on_start")):
		_fail("a smoke scene plays the intro on START by default")
		return false
	main.set("intro_on_start", true)
	var timer_before := float(GrusBridge.wave_snapshot().get("seconds_remaining", -1.0))
	var winds_before := int((fx.get("cue_counts") as Dictionary).get("winter_wind", 0))
	SmokeHelpers.push_mouse_click(get_tree(), start_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not intro.is_visible_in_tree() or intro.panel_index() != 0 \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Start":
		_fail("START did not open the intro on its first panel with the session still in Start")
		return false
	if int((fx.get("cue_counts") as Dictionary).get("winter_wind", 0)) != winds_before + 1 \
			or wind.stream_paused:
		_fail("the winter wind loop did not start under the intro after START")
		return false
	if prep_theme.playing or str(fx.get("_music_target")) != "":
		_fail("the prep theme started during the intro before the match began")
		return false
	# Real time, not frames: the first wave countdown would have moved by now
	# if the match had started under the intro.
	await get_tree().create_timer(0.4, true, false, true).timeout
	var timer_after := float(GrusBridge.wave_snapshot().get("seconds_remaining", -2.0))
	if not is_equal_approx(timer_after, timer_before) \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Start":
		_fail("the match ran under the intro: wave timer %.2f -> %.2f" % [timer_before, timer_after])
		return false
	var skip := intro.get_node("SkipButton") as Button
	SmokeHelpers.push_mouse_click(get_tree(), skip.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if intro.visible or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("SKIP after START did not begin the match")
		return false
	if not await _wait_until(func():
			return prep_theme.playing and not prep_theme.stream_paused \
				and str(fx.get("_music_target")) == "prep_theme",
			5.0, "the prep theme did not start when the intro handed over to Playing"):
		return false
	if backdrop.visible or not wind.playing or wind.stream_paused \
			or int((fx.get("cue_counts") as Dictionary).get("winter_wind", 0)) != winds_before + 1:
		_fail("the Start overlay stayed up or the wind loop restarted when the intro handed over to the match")
		return false
	var videos := intro.find_children("Video", "VideoStreamPlayer", true, false)
	if intro.voice().playing or videos.any(func(v): return (v as VideoStreamPlayer).is_playing()):
		_fail("the intro voice or a clip kept playing after SKIP began the match")
		return false
	main.set("intro_on_start", false)
	return true

## The Window-B restore guard, split at the drain boundary.
## `_restore_verdict_error` judges one issued restore's published
## verdict before the drain wait — per command, fail-fast;
## `_restore_state_error` judges the per-unit read-back snapshot after
## it; `_restore_outcome_error` composes them in the guard's own order
## — verdict first, state second — and is the post-drain decision the
## restore loop applies to every issued restore, so the synthetic probe
## block drives the identical production path rather than a copy of
## its checks. Records that issued no command (pure Idle) take the
## state read-back alone. Each returns "" on pass or the failure
## reason: the loop _fails on any reason.
func _restore_verdict_error(verdict: String) -> String:
	# Only the bare "Command accepted for 1 unit(s)" certifies a clean
	# one-unit acceptance — the counted "Command: 1 accepted, ..." form
	# exists solely for mixed accept/reject batches and cannot certify
	# an uncontaminated restore here.
	if verdict == "Command accepted for 1 unit(s)":
		return ""
	return "was not accepted: %s" % verdict

func _restore_state_error(rec: Dictionary, restored: Dictionary) -> String:
	if restored.is_empty():
		return "no longer answers a task snapshot"
	var source := int(rec.get("source", -1))
	if source > 0:
		# ToSource / Gathering / ToDropoff all report the source again.
		if int(restored.get("source", -1)) != source:
			return "did not resume gathering source %d: %s" % [source, restored]
	elif int(rec.get("goal_x", -1)) >= 0:
		var goal := Vector2i(int(rec["goal_x"]), int(rec["goal_y"]))
		var live_goal := Vector2i(
			int(restored.get("move_goal_x", -1)),
			int(restored.get("move_goal_y", -1)))
		# A move restore must hold the recorded goal cell — or have
		# already completed inside it.
		var arrived := live_goal.x < 0 and Vector2i(
			floori(float(restored.get("pos_x", 0.0))),
			floori(float(restored.get("pos_y", 0.0)))) == goal
		if live_goal != goal and not arrived:
			return "did not resume its parked move goal %s: %s" % [goal, restored]
	elif str(restored.get("task", "")) != "Idle" \
			or int(restored.get("move_goal_x", -1)) >= 0:
		return "idle contributor picked up an unrecorded order: %s" % restored
	return ""

func _restore_outcome_error(rec: Dictionary, verdict: String, restored: Dictionary) -> String:
	var verdict_err := _restore_verdict_error(verdict)
	if verdict_err != "":
		return verdict_err
	return _restore_state_error(rec, restored)

func _run() -> void:
	var camera := get_node("Main/Camera3D") as Camera3D
	var default_camera_transform := camera.global_transform
	var default_camera_size := camera.size
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE
	await get_tree().process_frame

	var viewport_size := get_viewport().get_visible_rect().size
	if viewport_size != Vector2(TEST_VIEWPORT_SIZE):
		_fail("smoke viewport did not resize to project baseline: %s" % viewport_size)
		return
	# Every bounded wait below derives from the smoke-wide deadline declared
	# at the top of this script — remaining time, never a fresh per-leg
	# allowance (see _smoke_deadline_msec).
	var smoke_deadline := _smoke_deadline_msec
	var shape_rule_error := _wall_shape_rule_error()
	if not shape_rule_error.is_empty():
		_fail(shape_rule_error)
		return
	var structure_signature_error := _structure_signature_position_error(get_node("Main") as Node3D)
	if not structure_signature_error.is_empty():
		_fail(structure_signature_error)
		return
	if not _assert_frostline_assets():
		return
	if not _assert_action_icon_paths(get_node("Main") as Node3D):
		return
	if not await _assert_command_menu_layout(get_node("Main") as Node3D):
		return
	if not await _assert_command_tile_treatment():
		return
	if not _assert_command_status_above_selection():
		return
	if not _assert_empty_selection_hierarchy():
		return
	if not _assert_overlapping_building_pick(get_node("Main"), camera, viewport_size):
		return
	if not _assert_presentation_overlap_pick(get_node("Main"), camera):
		return
	# Painted combat-tower muzzles anchor on the sprite plane; unstyled views
	# fall back to world-Y offsets.
	var building_scene_muzzle := load("res://scenes/building_view.tscn") as PackedScene
	for weapon in [["GunTurret", 0.62], ["FlameTower", 0.9], ["CrystalLance", 1.8]]:
		var painted_muzzle_view := building_scene_muzzle.instantiate() as Node3D
		painted_muzzle_view.set_meta("building_kind", weapon[0])
		painted_muzzle_view.scale = Vector3(2.0, 1.0, 2.0)
		painted_muzzle_view.position = Vector3(3.0, 0.0, 5.0)
		add_child(painted_muzzle_view)
		painted_muzzle_view.set_state(true, false, 1.0, false)
		await get_tree().process_frame
		var muzzle_model := painted_muzzle_view.get_node_or_null("Model") as Node3D
		var muzzle_sprites := muzzle_model.find_children("*", "Sprite3D", true, false) if muzzle_model != null else []
		if muzzle_sprites.is_empty():
			_fail("%s painted probe has no Sprite3D under Model" % weapon[0])
			painted_muzzle_view.free()
			return
		var muzzle_sprite := muzzle_sprites[0] as Sprite3D
		var painted_muzzle: Vector3 = get_node("Main").call("_attacker_muzzle_position", painted_muzzle_view, "building")
		var plane_offset := absf((painted_muzzle - muzzle_sprite.global_position).dot(muzzle_sprite.global_basis.z))
		if plane_offset > 0.001:
			_fail("%s painted tracer muzzle sits %.4f units off the sprite plane" % [weapon[0], plane_offset])
			painted_muzzle_view.free()
			return
		var muzzle_view_script: Script = painted_muzzle_view.get_script()
		var muzzle_local: Vector3 = muzzle_sprite.global_transform.affine_inverse() * painted_muzzle
		var muzzle_pixel: Vector2 = muzzle_view_script.sprite_pixel_from_local(muzzle_sprite, muzzle_local)
		if muzzle_pixel == Vector2.INF or not muzzle_view_script.pixel_opaque(muzzle_sprite.texture, muzzle_pixel):
			_fail("%s painted tracer muzzle pixel %s lies outside opaque sprite art" % [weapon[0], str(muzzle_pixel)])
			painted_muzzle_view.free()
			return
		painted_muzzle_view.free()

		var muzzle_probe := Node3D.new()
		add_child(muzzle_probe)
		muzzle_probe.position = Vector3(3.0, 4.0, 5.0)
		muzzle_probe.set_meta("building_kind", weapon[0])
		var muzzle: Vector3 = get_node("Main").call("_attacker_muzzle_position", muzzle_probe, "building")
		if not muzzle.is_equal_approx(muzzle_probe.global_position + Vector3(0.0, weapon[1], 0.0)):
			_fail("%s unstyled fallback tracer origin does not match its fallback height" % weapon[0])
			muzzle_probe.free()
			return
		muzzle_probe.free()

	var units: Array[Node] = []
	for _frame in range(160):
		await get_tree().physics_frame
		units = get_tree().get_nodes_in_group("unit_views")
		if units.size() == 4:
			break

	if units.size() != 4:
		_fail("expected 4 ECS-backed unit views, found %d" % units.size())
		return

	var unit_one: Node3D = null
	var unit_two: Node3D = null
	var unit_three: Node3D = null
	for _frame in range(30):
		await get_tree().process_frame
		units = get_tree().get_nodes_in_group("unit_views")
		unit_one = _find_unit(units, 1)
		unit_two = _find_unit(units, 2)
		unit_three = _find_unit(units, 3)
		if unit_one != null and unit_two != null and unit_three != null:
			break

	if unit_one == null or unit_two == null or unit_three == null or _unit_view(4) == null:
		_fail("stable UnitId metadata did not initialize for skirmish fixture")
		return
	for id in range(1, 5):
		var member := _find_unit(units, id)
		if member == null or int(member.get_meta("team_id", -1)) != 1:
			_fail("Team 1 worker %d is missing or has the wrong team metadata" % id)
			return
	var research_center_views := 0
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) == "ResearchCenter":
			research_center_views += 1
	if research_center_views != 1:
		_fail("one-base fixture unexpectedly contains %d Research Centers" % research_center_views)
		return

	# Normal skirmish boots into Start; gameplay opens only via start_match.
	if not GrusBridge.has_method("start_match") or not GrusBridge.has_method("session_snapshot"):
		_fail("session bridge methods are missing")
		return
	var boot_session: Dictionary = GrusBridge.session_snapshot()
	if str(boot_session.get("phase", "")) != "Start":
		_fail("skirmish boot session is not Start: %s" % [boot_session])
		return
	# First-run controls aid: the Start overlay must surface the controls strip
	# before gameplay opens. The strip renders the shipped mouse/action cues
	# inline, so it is a RichTextLabel whose parsed text still carries every
	# instruction; tokens match case-insensitively against that text and A/S
	# must appear as standalone words, not substrings.
	var controls_node := get_node_or_null("Main/HUD/SessionPanel/ControlsLabel") as Control
	if controls_node == null or not controls_node.is_visible_in_tree():
		_fail("HUD/SessionPanel/ControlsLabel is missing or not visible before Start")
		return
	if not controls_node is RichTextLabel:
		_fail("ControlsLabel does not carry the existing control cues as a RichTextLabel: %s" % [
			controls_node.get_class()])
		return
	var controls_label := controls_node as RichTextLabel
	var controls_text := controls_label.get_parsed_text().to_lower()
	for token in ["right click", "minimap", "esc", "wheel", "edge"]:
		if not controls_text.contains(token):
			_fail("ControlsLabel is missing '%s': %s" % [token, controls_label.get_parsed_text()])
			return
	# Synthetic labels pin the per-key guard: one multi-character or empty
	# key name anywhere in Q/E/WASD must fall the whole strip back to QWERTY.
	var azerty_hints: Dictionary = HudHelpers.physical_key_hints_from_labels(
		["A", "E", "Z", "Q", "S", "D"])
	if str(azerty_hints.get("q", "")) != "A" \
			or str(azerty_hints.get("e", "")) != "E" \
			or str(azerty_hints.get("wasd", "")) != "ZQSD":
		_fail("physical key hints do not localize single-character labels: %s" % [azerty_hints])
		return
	var valid_hint_labels := ["Q", "E", "W", "A", "S", "D"]
	for invalid_label in ["Apostrophe", ""]:
		for index in range(valid_hint_labels.size()):
			var multi_char_labels := valid_hint_labels.duplicate()
			multi_char_labels[index] = invalid_label
			var fallback_hints: Dictionary = HudHelpers.physical_key_hints_from_labels(multi_char_labels)
			if str(fallback_hints.get("q", "")) != "Q" \
					or str(fallback_hints.get("e", "")) != "E" \
					or str(fallback_hints.get("wasd", "")) != "WASD":
				_fail("invalid key label '%s' at index %d did not fall back to QWERTY: %s" % [
					invalid_label, index, fallback_hints])
				return
	var key_hints := HudHelpers.physical_key_hints()
	var q_hint := str(key_hints["q"]).to_lower()
	var e_hint := str(key_hints["e"]).to_lower()
	var wasd_hint := str(key_hints["wasd"]).to_lower()
	var control_words := controls_text.replace("\n", " ").split(" ", false)
	for token in [q_hint, e_hint, wasd_hint, "arrows"]:
		if not token in control_words:
			_fail("ControlsLabel is missing standalone token '%s': %s" % [
				token, controls_label.get_parsed_text()])
			return
	# Every documented action/key mapping must survive, not just a few tokens:
	# a same-length wrong key (Underground: Tab -> Underground: Halt) would
	# otherwise pass. The parsed text is whitespace-normalised so the painted
	# separators and inline-image placeholders cannot hide a changed mapping.
	# The camera mapping is asserted as one complete phrase so wheel/edge
	# cannot drift under another action.
	var control_mappings := controls_text.replace("\n", " ").replace("·", " ")
	while control_mappings.contains("  "):
		control_mappings = control_mappings.replace("  ", " ")
	control_mappings = control_mappings.strip_edges()
	for mapping in [
			"select: left click / drag / shift",
			"command: right click (on release)",
			"attack-move: %s then right click" % q_hint,
			"stop: %s" % e_hint,
			"pause: esc",
			"underground: tab",
			"camera: %s / arrows wheel right or middle drag edge" % wasd_hint,
			"minimap: click to recenter"]:
		if not control_mappings.contains(mapping):
			_fail("ControlsLabel lost the documented mapping '%s': %s" % [
				mapping, controls_label.get_parsed_text()])
			return
	if not controls_label.bbcode_enabled:
		_fail("ControlsLabel does not render its inline control cues")
		return
	var cue_alts := {
		"res://assets/ui/icons/status/mouse_left.png": "Left mouse button",
		"res://assets/ui/icons/status/mouse_right.png": "Right mouse button",
		"res://assets/ui/icons/status/mouse_wheel.png": "Mouse wheel",
		"res://assets/ui/icons/actions/pause.png": "Pause action",
	}
	var cue_alt_error := _controls_cue_alt_error(controls_label, cue_alts)
	if not cue_alt_error.is_empty():
		_fail(cue_alt_error)
		return
	for cue_path in cue_alts:
		if not controls_label.text.contains(cue_path):
			_fail("ControlsLabel lost the existing control cue %s" % cue_path)
			return
	# HPA-698 Start key art, emblem and noninteractive atmosphere: the
	# backdrop is visible outside Playing, every decorative overlay uses
	# mouse IGNORE, the frost overlay is warm-hidden at 15/10, and the
	# always-on vignette carries a real generated gradient.
	var session_backdrop := get_node_or_null("Main/HUD/SessionBackdrop") as Control
	var start_art := get_node_or_null("Main/HUD/SessionBackdrop/StartArt") as TextureRect
	var result_banner := get_node_or_null("Main/HUD/SessionBackdrop/ResultBanner") as TextureRect
	var session_emblem := get_node_or_null("Main/HUD/SessionPanel/SessionEmblem") as TextureRect
	var session_title := get_node_or_null("Main/HUD/SessionPanel/SessionTitle") as Label
	var vignette := get_node_or_null("Main/HUD/Vignette") as TextureRect
	var frost_overlay := get_node_or_null("Main/HUD/Atmosphere/FrostOverlay") as TextureRect
	if session_backdrop == null or start_art == null or result_banner == null \
			or session_emblem == null or session_title == null \
			or vignette == null or frost_overlay == null:
		_fail("Start/Result atmosphere nodes are missing")
		return
	if not session_backdrop.visible or not start_art.visible \
			or start_art.texture == null \
			or not start_art.texture.resource_path.ends_with("screens/start_key_art.png") \
			or not session_emblem.visible or session_emblem.texture == null \
			or not session_emblem.texture.resource_path.ends_with("screens/emblem.png"):
		_fail("Start key art or emblem is missing before Start")
		return
	# The Start key art drifts (zoomed past the screen so no edge shows) under
	# visible snow and fog.
	var start_weather := get_node_or_null("Main/HUD/SessionBackdrop/StartWeather") as Control
	# Sample across a second, not two endpoints: the drift reverses direction
	# every 20 s, and two samples straddling the turn can read the same scale.
	var drift_min := start_art.scale.x
	var drift_max := drift_min
	for _sample in 10:
		await get_tree().create_timer(0.1, true, false, true).timeout
		drift_min = minf(drift_min, start_art.scale.x)
		drift_max = maxf(drift_max, start_art.scale.x)
	if drift_min < 1.0 or is_equal_approx(drift_min, drift_max) \
			or start_weather == null or not start_weather.is_visible_in_tree():
		_fail("Start key art is not drifting under the weather: scale %.4f .. %.4f" % [
			drift_min, drift_max])
		return
	# The mockup Start lockup is emblem-and-wordmark led: both must be larger
	# than the former 96 px emblem / 60 px title while staying on screen.
	if session_emblem.get_global_rect().size.x < 128.0 \
			or session_emblem.get_global_rect().size.y < 128.0 \
			or not session_title.visible \
			or session_title.get_theme_font_size("font_size") < 72 \
			or not Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE)).encloses(
				session_title.get_global_rect()):
		_fail("Start title/emblem are not large and visible: emblem=%s title_size=%d" % [
			session_emblem.get_global_rect().size, session_title.get_theme_font_size("font_size")])
		return
	# HPA-698 visual fidelity Start layout: three painted-icon objectives, a
	# compact horizontal controls strip and the bright shared primary action,
	# all fully on screen and non-overlapping.
	var session_panel := get_node_or_null("Main/HUD/SessionPanel") as Panel
	var objectives := get_node_or_null("Main/HUD/SessionPanel/Objectives") as VBoxContainer
	var start_button := get_node_or_null("Main/HUD/SessionPanel/StartButton") as Button
	var resume_button := get_node_or_null("Main/HUD/SessionPanel/ResumeButton") as Button
	var restart_button := get_node_or_null("Main/HUD/SessionPanel/RestartButton") as Button
	if session_panel == null or objectives == null or start_button == null \
			or resume_button == null or restart_button == null:
		_fail("Start objectives or session action controls are missing")
		return
	if not objectives.is_visible_in_tree() or objectives.get_child_count() != 3:
		_fail("Start does not show exactly three objectives")
		return
	var viewport_rect := Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE))
	for row in objectives.get_children():
		var objective_icon := row.get_node_or_null("Icon") as TextureRect
		var objective_title := row.get_node_or_null("Text/Title") as Label
		var objective_detail := row.get_node_or_null("Text/Detail") as Label
		if objective_icon == null or objective_icon.texture == null \
				or not objective_icon.is_visible_in_tree() \
				or objective_title == null or objective_title.text.strip_edges().is_empty() \
				or objective_detail == null or objective_detail.text.strip_edges().is_empty():
			_fail("Start objective row is not icon-led with title/detail: %s" % row.name)
			return
	var catalogue_target := int((GrusBridge.catalogue_snapshot().get("research", {}) as Dictionary).get("target_points", 0))
	var opening_prep := int(roundf(float(GrusBridge.wave_snapshot().get("timer_total_seconds", 0.0))))
	var research_detail := objectives.get_child(2).get_node("Text/Detail") as Label
	var survive_detail := objectives.get_child(0).get_node("Text/Detail") as Label
	if catalogue_target <= 0 or not research_detail.text.replace(",", "").contains(str(catalogue_target)):
		_fail("Research objective does not derive its target from the catalogue: %s" % research_detail.text)
		return
	if opening_prep <= 0 or not survive_detail.text.contains("%d:%02d" % [opening_prep / 60, opening_prep % 60]):
		_fail("Survive objective does not derive the initial preparation from the wave snapshot: %s" % survive_detail.text)
		return
	if controls_label.get_global_rect().size.y > 56.0 \
			or controls_label.get_global_rect().size.x < 800.0:
		_fail("ControlsLabel is not a horizontal strip: %s" % controls_label.get_global_rect())
		return
	# The documented instructions must stay legible and fully inside their
	# painted strip: a 13 px floor plus the RichTextLabel's own two-line
	# layout (inline cue images included, no wrapping) against the strip's
	# content area. An empty or hidden strip cannot measure as content.
	if controls_label.get_theme_font_size("normal_font_size") < 13:
		_fail("ControlsLabel font is below the 13 px legibility floor: %d" % [
			controls_label.get_theme_font_size("normal_font_size")])
		return
	var controls_style := controls_label.get_theme_stylebox("normal") as StyleBox
	if controls_style == null:
		_fail("ControlsLabel has no painted strip stylebox")
		return
	var controls_text_size := Vector2(
		controls_label.get_content_width(), controls_label.get_content_height())
	if controls_text_size.x < 600.0 or controls_text_size.y < 24.0:
		_fail("ControlsLabel did not measure its two instruction lines: %s" % controls_text_size)
		return
	var controls_region := controls_label.get_global_rect().size - Vector2(
		controls_style.get_content_margin(SIDE_LEFT) + controls_style.get_content_margin(SIDE_RIGHT),
		controls_style.get_content_margin(SIDE_TOP) + controls_style.get_content_margin(SIDE_BOTTOM))
	if controls_text_size.x > controls_region.x + 0.5 or controls_text_size.y > controls_region.y + 0.5:
		_fail("ControlsLabel text does not fit its allocated region: text=%s region=%s" % [
			controls_text_size, controls_region])
		return
	# The non-wrapping strip must also fit inside its own control box, not
	# only inside the stylebox margins (HPA-1350: longer camera wording).
	if controls_label.get_content_width() > controls_label.size.x \
			or controls_label.get_content_height() > controls_label.size.y:
		_fail("ControlsLabel content overflows its own size: content=%d x %d size=%.0f x %.0f" % [
			controls_label.get_content_width(), controls_label.get_content_height(),
			controls_label.size.x, controls_label.size.y])
		return
	for control in [objectives, start_button, controls_label]:
		if not viewport_rect.encloses(control.get_global_rect()):
			_fail("Start control %s is offscreen: %s" % [control.name, control.get_global_rect()])
			return
	if objectives.get_global_rect().intersects(start_button.get_global_rect()) \
			or objectives.get_global_rect().intersects(controls_label.get_global_rect()) \
			or start_button.get_global_rect().intersects(controls_label.get_global_rect()):
		_fail("Start objectives/action/controls strip overlap")
		return
	var start_button_rect := start_button.get_global_rect()
	if start_button_rect.size.x < 280.0 or start_button_rect.size.y < 56.0 \
			or not start_button.is_visible_in_tree() or start_button.disabled:
		_fail("Start action is not a visible, reachable call to action: %s" % start_button_rect)
		return
	var start_style := start_button.get_theme_stylebox("normal") as StyleBoxFlat
	var restart_style := restart_button.get_theme_stylebox("normal") as StyleBoxFlat
	if start_style == null or start_style.bg_color.v < 0.5 \
			or restart_style == null or restart_style.bg_color != start_style.bg_color:
		_fail("Start does not carry the shared bright Frostline action style")
		return
	var resume_style := resume_button.get_theme_stylebox("normal") as StyleBoxFlat
	if resume_style == null or resume_style.bg_color != start_style.bg_color \
			or resume_style.border_color != start_style.border_color \
			or resume_button.get_theme_font_size("font_size") < 22:
		_fail("Resume does not carry the shared bright primary action style")
		return
	# The shared plate is loud, so every primary action must carry the readable
	# dark ink and a distinct outside focus ring — the real Start screen is
	# where the boot-time label has to hold up.
	var primary_error := SmokeHelpers.primary_ink_focus_error(
		[start_button, resume_button, restart_button], "Start")
	if not primary_error.is_empty():
		_fail(primary_error)
		return
	var start_capture := await SmokeHelpers.capture_frame(get_tree(), "smoke-start")
	if not start_capture.is_empty():
		_fail(start_capture)
		return
	if result_banner.visible or frost_overlay.visible or vignette.texture == null or not vignette.visible:
		_fail("Result banner/frost/vignette visibility is wrong at the warm Start screen")
		return
	for path in ["Main/HUD/SessionBackdrop", "Main/HUD/SessionBackdrop/StartArt",
			"Main/HUD/SessionBackdrop/StartWeather", "Main/HUD/SessionBackdrop/StartWeather/Fog",
			"Main/HUD/SessionBackdrop/StartWeather/Snow", "Main/HUD/SessionBackdrop/Dim", "Main/HUD/SessionBackdrop/ResultBanner",
			"Main/HUD/Vignette", "Main/HUD/Atmosphere", "Main/HUD/Atmosphere/FrostOverlay",
			"Main/HUD/IncomingGlow", "Main/HUD/IncomingGlow/North"]:
		var overlay := get_node_or_null(path) as Control
		if overlay == null or overlay.mouse_filter != Control.MOUSE_FILTER_IGNORE:
			_fail("decorative overlay %s is missing or intercepts mouse input" % path)
			return
	if not await _assert_story_intro():
		return
	# The Start overlay keeps the first wave timer frozen until the player
	# starts the one-base survival match: START plays the intro, and closing it
	# begins the match.
	if not await _assert_start_plays_intro():
		return
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("START and the intro did not reach Playing")
		return
	if not await _wait_until(func(): return not session_backdrop.visible and vignette.visible,
			5.0, "Playing did not hide the Start backdrop or lost the always-on vignette"):
		return
	# Wave timer geometry from the Rust constants: wave 1 opens on the
	# authored preparation interval and the live remaining can never exceed
	# the snapshot's own total.
	var opening_wave: Dictionary = GrusBridge.wave_snapshot()
	if int(opening_wave.get("next_wave", -1)) != 1 \
			or typeof(opening_wave.get("timer_total_seconds")) != TYPE_FLOAT \
			or not is_equal_approx(float(opening_wave.get("timer_total_seconds", -1.0)), 300.0) \
			or float(opening_wave.get("seconds_remaining", -1.0)) <= 0.0 \
			or float(opening_wave.get("seconds_remaining", 0.0)) > float(opening_wave.get("timer_total_seconds", 0.0)) + 1.0:
		_fail("Playing wave timer total/remaining geometry is wrong: %s" % [opening_wave])
		return
	await get_tree().process_frame
	if controls_label.is_visible_in_tree():
		_fail("ControlsLabel stayed visible after the match reached Playing")
		return
	# HPA-1349 §4 visual gate: the real post-Start root row and the real
	# Defense/GunTurret armed green ghost, each at 1280x720 and 1920x1080 on
	# the one logical layout. Opt-in, capture-only: without GRUS_CAPTURE_DIR
	# neither the window resize nor the extra input runs.
	if SmokeHelpers.capture_enabled():
		if not await _capture_board_states(camera):
			return
		# HPA-1108 acceptance frames: Boards A and B plus the default-zoom
		# world-art captures. Same opt-in/capture-only contract.
		if not await _capture_hpa1108_states(camera):
			return

	var command_status := get_node("Main/HUD/CommandStatus") as Label
	# Empty ground outside every re-laid-out HUD zone: the old viewport-bottom
	# point now sits under the bottom selection card.
	var clear_screen := Vector2(viewport_size.x * 0.5 + 260.0, viewport_size.y * 0.5 - 60.0)

	# Camera framing contract, before any pan/zoom/minimap interaction: the
	# live Team-1 Research Center view (stable BuildingId 1) must project
	# into the central half of the viewport. The projection is independent —
	# nothing copies the authored anchor into GDScript — so a layout or
	# camera drift fails loudly here.
	var research_center_view: Node3D = null
	for _frame in range(60):
		await get_tree().process_frame
		research_center_view = _building_view(1)
		if research_center_view != null:
			break
	if research_center_view == null:
		_fail("Research Center view 1 never initialized for the camera check")
		return
	var center_screen := camera.unproject_position(research_center_view.global_position)
	if center_screen.x < viewport_size.x * 0.25 or center_screen.x > viewport_size.x * 0.75 \
			or center_screen.y < viewport_size.y * 0.25 or center_screen.y > viewport_size.y * 0.75:
		_fail("central Research Center projects outside the viewport's central half: %s" % center_screen)
		return

	var salvage_view: Node3D = null
	for _frame in range(60):
		salvage_view = _resource_view(EXPANSION_SALVAGE_ID)
		if salvage_view != null:
			break
		await get_tree().process_frame
	if salvage_view == null:
		_fail("scout target view is missing (salvage %s)" % [salvage_view])
		return

	# HPA-1350 opening framing: the authored 27.0 view reads twice as close
	# as the legacy coverage framing, so the real starting core and workers
	# must be visible and clickable at it. This leg runs before any
	# pan/zoom/minimap interaction: its opt-in capture shares the fixture,
	# camera transform and selection state with the assertions around it.
	var framing_capture := await SmokeHelpers.capture_frame(get_tree(), "framing-default")
	if not framing_capture.is_empty():
		_fail(framing_capture)
		return
	if not is_equal_approx(default_camera_size, INITIAL_CAMERA_SIZE) \
			or not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE) \
			or not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("the %.1f authored camera does not open at the %.1f framing contract: size=%.1f transform=%s" % [
			default_camera_size, INITIAL_CAMERA_SIZE, camera.size, camera.global_transform])
		return
	var framing_main := get_node("Main")
	var framing_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var starting_workers: Array[Node3D] = [unit_one, unit_two, unit_three, _unit_view(4)]
	for worker in starting_workers:
		if worker == null or int(worker.get_meta("team_id", -1)) != 1:
			_fail("a starting worker view is missing at the opening framing")
			return
		var worker_screen := camera.unproject_position(worker.global_position)
		if camera.is_position_behind(worker.global_position) \
				or not Rect2(Vector2.ZERO, viewport_size).has_point(worker_screen) \
				or framing_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(worker_screen)):
			_fail("starting worker %s is not visible above the HUD at the opening framing: %s" % [
				worker.get_meta("unit_id", -1), worker_screen])
			return
	var core_screen := camera.unproject_position(research_center_view.global_position)
	if camera.is_position_behind(research_center_view.global_position) \
			or not Rect2(Vector2.ZERO, viewport_size).has_point(core_screen) \
			or framing_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(core_screen)):
		_fail("starting Research Center is not visible above the HUD at the opening framing: %s" % core_screen)
		return
	# Selectable means the real click path, not a direct state poke.
	_mouse_click(core_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(framing_main.selected_building_id) == 1 and framing_main.selected_ids.is_empty(),
			5.0, "left-click on the starting Research Center selected nothing at the opening framing"):
		return
	for worker in starting_workers:
		var worker_id := int(worker.get_meta("unit_id", -1))
		_mouse_click(camera.unproject_position(worker.global_position), MOUSE_BUTTON_LEFT)
		if not await _wait_until(func():
				return framing_main.selected_ids.size() == 1 \
					and int(framing_main.selected_ids[0]) == worker_id \
					and int(framing_main.selected_building_id) == -1,
				5.0, "left-click on starting worker %d did not select it at the opening framing" % worker_id):
			return
	# The 27 proof ends deselected, so the zoom contract and the wide setup
	# start from the root/no-selection state.
	var framing_clear := _clear_click_point(viewport_size, framing_main)
	if framing_clear == Vector2.INF:
		_fail("no empty pixel exists to clear selection at the opening framing")
		return
	_mouse_click(framing_clear, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(framing_main.selected_building_id) == -1 \
				and (framing_main.selected_ids as Array).is_empty(),
			5.0, "the opening-framing deselection click did not clear the selection"):
		return

	# Zoom contract: one real wheel click lands the exact controller step and
	# returns, both endpoints clamp past their bound and every authored stop
	# is reachable by the bounded helper — never panning or rotating the
	# authored transform.
	# The raw single-step clicks use the synchronous real-input primitive: a
	# buffered wheel click can land a frame after the read in headless, which
	# would both flake the exact-step check and let the endpoint clamp probes
	# pass vacuously without the click ever landing.
	_push_sync_mouse_click(viewport_size * 0.5, MOUSE_BUTTON_WHEEL_DOWN)
	await get_tree().process_frame
	if not is_equal_approx(camera.size,
			INITIAL_CAMERA_SIZE + SmokeHelpers.BattlefieldController.ZOOM_STEP):
		_fail("one wheel-out step from %.1f reached %.1f, not the +%.1f stop" % [
			INITIAL_CAMERA_SIZE, camera.size, SmokeHelpers.BattlefieldController.ZOOM_STEP])
		return
	if not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("wheel zoom-out moved the opening camera transform: %s" % camera.global_transform)
		return
	_push_sync_mouse_click(viewport_size * 0.5, MOUSE_BUTTON_WHEEL_UP)
	await get_tree().process_frame
	if not is_equal_approx(camera.size, INITIAL_CAMERA_SIZE):
		_fail("one wheel-in step did not return to the %.1f opening framing: %.1f" % [
			INITIAL_CAMERA_SIZE, camera.size])
		return
	if not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("wheel zoom-in moved the opening camera transform: %s" % camera.global_transform)
		return
	var min_zoom_reached := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, SmokeHelpers.BattlefieldController.MIN_CAMERA_SIZE)
	if not min_zoom_reached \
			or not is_equal_approx(camera.size, SmokeHelpers.BattlefieldController.MIN_CAMERA_SIZE):
		_fail("wheel_to_camera_size never reached the minimum camera size: %s" % camera.size)
		return
	_push_sync_mouse_click(viewport_size * 0.5, MOUSE_BUTTON_WHEEL_UP)
	await get_tree().process_frame
	if not is_equal_approx(camera.size, SmokeHelpers.BattlefieldController.MIN_CAMERA_SIZE):
		_fail("a wheel-in click past the minimum changed the size to %.1f" % camera.size)
		return
	var max_zoom_reached := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, SmokeHelpers.BattlefieldController.MAX_CAMERA_SIZE)
	if not max_zoom_reached \
			or not is_equal_approx(camera.size, SmokeHelpers.BattlefieldController.MAX_CAMERA_SIZE):
		_fail("wheel_to_camera_size never reached the maximum camera size: %s" % camera.size)
		return
	_push_sync_mouse_click(viewport_size * 0.5, MOUSE_BUTTON_WHEEL_DOWN)
	await get_tree().process_frame
	if not is_equal_approx(camera.size, SmokeHelpers.BattlefieldController.MAX_CAMERA_SIZE):
		_fail("a wheel-out click past the maximum changed the size to %.1f" % camera.size)
		return
	var opening_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, INITIAL_CAMERA_SIZE)
	if not opening_zoom_restored \
			or not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("the zoom contract never returned to the %.1f opening framing: size=%.1f transform=%s" % [
			INITIAL_CAMERA_SIZE, camera.size, camera.global_transform])
		return

	# From here on the legacy journey runs at the recorded 54.0 wide framing
	# every pre-HPA-1350 leg was authored at; reaching it by real wheel input
	# is the wide stop of the zoom contract.
	var wide_camera_size := SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE
	var wide_reached := await SmokeHelpers.wheel_to_camera_size(get_tree(), camera, wide_camera_size)
	if not wide_reached or not is_equal_approx(camera.size, wide_camera_size):
		_fail("the wide legacy setup never reached camera size %.1f: %s" % [wide_camera_size, camera.size])
		return
	if not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("reaching the wide legacy framing moved the authored camera transform: %s" % camera.global_transform)
		return

	# Safe-ring coverage at the wide framing: all six live opening sources
	# must project inside the viewport above the HUD — the points a real
	# gather click would land on — with their fog views shown. Membership is
	# the boot-explored live scan the Gather probe below commands, never a
	# copied id table.
	var hud_for_safe := get_node("Main/HUD")
	var safe_ring_sources := _visible_safe_sources()
	if safe_ring_sources.size() != 6:
		_fail("expected the six explored starting safe sources at the wide framing, found %d" % [
			safe_ring_sources.size()])
		return
	for safe_view in safe_ring_sources:
		var safe_id := int(safe_view.get_meta("resource_id", -1))
		var safe_screen := camera.unproject_position(safe_view.global_position)
		if camera.is_position_behind(safe_view.global_position) \
				or not Rect2(Vector2.ZERO, viewport_size).has_point(safe_screen) \
				or SmokeHelpers.hud_rects(hud_for_safe).any(
						func(rect: Rect2) -> bool: return rect.has_point(safe_screen)):
			_fail("safe source %d is not clickable at the wide framing: %s" % [safe_id, safe_screen])
			return

	# HPA-1350 map-edge provenance: only an opt-in real-render capture pans
	# west past the authored ground edge, through the real middle-drag path,
	# and restores the exact framing the rest of the journey projects through.
	# The pan starts from the 54.0 wide view, where the 600 px drag moves
	# 45 world units and puts the west map edge well inside the frame. A
	# headless or uncaptured run must not move the camera at all. Restoring
	# the logical position is not enough: the renderer reads the physics-
	# interpolated camera transform, so without reset_physics_interpolation
	# later projections stay on the panned frame (minimap.gd does the same
	# after a jump). unit_one stands still here, so its projected point is a
	# stable pixel-level probe of the rendered framing.
	var edge_camera_position := camera.position
	var edge_probe_point := unit_one.global_position
	var edge_probe_screen := camera.unproject_position(edge_probe_point)
	if SmokeHelpers.capture_enabled():
		# On the 256x192 layout the west edge sits ~128 world units from the
		# opening frame — far beyond the ~45 units this 600 px middle drag
		# covers. Recenter near the real west edge through the live minimap
		# path first so the same drag carries the ground edge into frame.
		var edge_minimap := get_node("Main/HUD/Minimap") as Control
		var edge_target := Vector2(4.0, SmokeHelpers.map_dims().y * 0.5)
		SmokeHelpers.push_mouse_click(get_tree(),
			_minimap_click_point(edge_minimap, edge_target),
			MOUSE_BUTTON_LEFT)
		if not await SmokeHelpers.camera_settled(get_tree(), camera):
			_fail("the map-edge capture's minimap recenter never settled the camera")
			return
		# camera_settled can pass on a no-op click: prove the jump centered
		# the clicked ground cell and that the west edge already projects
		# inside the viewport, or the 600 px drag cannot carry it into frame.
		var edge_forward := -camera.global_transform.basis.z.normalized()
		var edge_hit := camera.global_position + edge_forward * (-camera.global_position.y / edge_forward.y)
		if Vector2(edge_hit.x, edge_hit.z).distance_to(edge_target) > 1.0:
			_fail("map-edge capture's minimap click did not center %s: ground=%s" % [
				edge_target, Vector2(edge_hit.x, edge_hit.z)])
			return
		var west_probe := camera.unproject_position(Vector3(1.0, 0.0, edge_target.y))
		if not Rect2(Vector2.ZERO, viewport_size).has_point(west_probe):
			_fail("map-edge capture's recenter left the west edge off-screen: %s" % west_probe)
			return
		var edge_pan_home := camera.position
		_mouse_drag(Vector2(200.0, 300.0), Vector2(800.0, 300.0), MOUSE_BUTTON_MIDDLE)
		await get_tree().process_frame
		if camera.position.is_equal_approx(edge_pan_home):
			_fail("map-edge capture pan did not move the camera")
			return
		var edge_capture := await SmokeHelpers.capture_frame(get_tree(), "smoke-map-edge")
		if not edge_capture.is_empty():
			_fail(edge_capture)
			return
		camera.position = edge_camera_position
		camera.reset_physics_interpolation()
		await get_tree().process_frame
	if not camera.global_transform.is_equal_approx(default_camera_transform) \
			or not camera.position.is_equal_approx(edge_camera_position):
		_fail("map-edge capture did not restore the logical camera framing: %s" % camera.position)
		return
	if not await _wait_until(func():
			return camera.get_global_transform_interpolated().is_equal_approx(default_camera_transform) \
				and camera.unproject_position(edge_probe_point).distance_to(edge_probe_screen) < 0.5,
			2.0, "map-edge capture left the rendered camera projection stale",
			func():
				return "logical=%s interpolated=%s projection=%s expected=%s" % [
					camera.global_transform, camera.get_global_transform_interpolated(),
					camera.unproject_position(edge_probe_point), edge_probe_screen]):
		return

	# New-layout pan bounds: held WASD pans through _scroll_camera, which
	# clamps the ground point under the viewport center to the live W×H
	# map. Hold each direction until the camera pins — the east and south
	# clamps sit beyond the retired 128x96 edges, so reaching them proves
	# the controller reads the new bounds — then verify the resting ground
	# point sits exactly on that edge. Wall-clock bounded: headless process
	# frames run uncapped, so a frame count cannot price the pan distance.
	var pan_clamp_home := camera.position
	var pan_dims := SmokeHelpers.map_dims()
	for leg in [["east", KEY_D, "x", float(pan_dims.x)], ["south", KEY_S, "z", float(pan_dims.y)],
			["west", KEY_A, "x", 0.0], ["north", KEY_W, "z", 0.0]]:
		var pan_press := InputEventKey.new()
		pan_press.keycode = leg[1]
		pan_press.physical_keycode = leg[1]
		pan_press.pressed = true
		Input.parse_input_event(pan_press)
		await get_tree().process_frame
		var pinned := false
		var still := 0
		var last_pan := Vector3(INF, INF, INF)
		var pan_deadline := mini(Time.get_ticks_msec() + 30000, _smoke_deadline_msec)
		while Time.get_ticks_msec() < pan_deadline:
			await get_tree().process_frame
			if camera.position.is_equal_approx(last_pan):
				still += 1
				if still >= 3:
					pinned = true
					break
			else:
				still = 0
				last_pan = camera.position
		var pan_release := InputEventKey.new()
		pan_release.keycode = leg[1]
		pan_release.physical_keycode = leg[1]
		pan_release.pressed = false
		Input.parse_input_event(pan_release)
		await get_tree().process_frame
		await get_tree().process_frame
		if not pinned:
			_fail("held %s never pinned the camera at the new map edge" % str(leg[0]))
			return
		var pan_forward := -camera.global_transform.basis.z.normalized()
		var pan_hit := camera.global_position + pan_forward * (-camera.global_position.y / pan_forward.y)
		var pan_axis: float = pan_hit.x if leg[2] == "x" else pan_hit.z
		if absf(pan_axis - float(leg[3])) > 0.01:
			_fail("%s pan rested at ground %.3f on %s, expected the %.3f map edge: hit=%s" % [
				str(leg[0]), pan_axis, str(leg[2]), float(leg[3]), str(pan_hit)])
			return
	camera.position = pan_clamp_home
	camera.reset_physics_interpolation()
	await get_tree().process_frame
	await get_tree().process_frame

	# HPA-188 research HUD: geometry, catalogue binding, live lock state and
	# the Analyze button's real input dispatch — all during real Playing.
	var research_panel := get_node_or_null("Main/HUD/ResearchPanel") as Panel
	var research_bar := get_node_or_null("Main/HUD/ResearchPanel/ResearchBar") as ProgressBar
	var research_label := get_node_or_null("Main/HUD/ResearchPanel/ResearchLabel") as Label
	var research_icon := get_node_or_null("Main/HUD/ResearchPanel/ResearchIcon") as TextureRect
	var analyze_button := get_node_or_null("Main/HUD/ResearchPanel/AnalyzeButton") as Button
	var research_markers := get_node_or_null("Main/HUD/ResearchPanel/ResearchMarkers") as RichTextLabel
	var wave_hud := get_node("Main/HUD/WaveLabel") as Control
	if research_panel == null or research_bar == null or research_label == null or research_icon == null \
			or analyze_button == null or research_markers == null or wave_hud == null:
		_fail("research HUD nodes are missing under HUD/ResearchPanel")
		return
	# HPA-698 research markers are catalogue-derived: both tower unlock
	# thresholds and the wave-growth milestone, with their planted icons.
	var marker_catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var marker_buildings: Dictionary = marker_catalogue.get("buildings", {})
	var flame_points := int(marker_buildings.get("FlameTower", {}).get("unlock_points", 0))
	var lance_points := int(marker_buildings.get("CrystalLance", {}).get("unlock_points", 0))
	var wave_points := int(marker_catalogue.get("research", {}).get("wave_growth_points", 0))
	var marker_text := research_markers.get_parsed_text()
	if flame_points <= 0 or lance_points <= 0 or wave_points <= 0 \
			or not marker_text.contains(str(flame_points)) \
			or not marker_text.contains(str(lance_points)) \
			or not marker_text.contains(str(wave_points)) \
			or not research_markers.text.contains("res://assets/ui/icons/buildings/flame_tower.png") \
			or not research_markers.text.contains("res://assets/ui/icons/buildings/crystal_lance.png") \
			or not research_markers.text.contains("res://assets/ui/icons/status/incoming_zone.png"):
		_fail("research markers do not project the catalogue tower/wave thresholds: %s" % [research_markers.text])
		return
	# HPA-698 finding 1: every milestone marker is a named image, not a bare
	# glyph — the existing label is its catalogue-worded alternative.
	var marker_alt_error := SmokeHelpers.inline_image_alt_error(research_markers, {
		"res://assets/ui/icons/buildings/flame_tower.png": "Flame Tower",
		"res://assets/ui/icons/buildings/crystal_lance.png": "Crystal Lance",
		"res://assets/ui/icons/status/incoming_zone.png": "Wave growth",
	}, "ResearchMarkers")
	if not marker_alt_error.is_empty():
		_fail(marker_alt_error)
		return
	# The milestone row's hover explanation must be reachable from the real
	# pointer, not hidden behind a mouse-ignoring child of the research card.
	var expected_marker_tooltip := "Flame Tower at %d research · Crystal Lance at %d research · Wave growth at %d research" % [
		flame_points, lance_points, wave_points]
	var marker_tooltip := research_markers.get_tooltip(
		research_markers.get_global_rect().get_center() - research_markers.global_position)
	if research_markers.mouse_filter == Control.MOUSE_FILTER_IGNORE \
			or marker_tooltip != expected_marker_tooltip:
		_fail("research milestone row tooltip is unreachable or incomplete: %s" % marker_tooltip)
		return
	var marker_hover := InputEventMouseMotion.new()
	marker_hover.position = research_markers.get_global_rect().get_center()
	get_tree().root.push_input(marker_hover)
	await get_tree().process_frame
	await get_tree().process_frame
	if get_viewport().gui_get_hovered_control() != research_markers:
		_fail("research milestone row is not the real hover target")
		return
	if not _has_visible_icon(get_node("Main/HUD"), "res://assets/ui/icons/status/research_progress.png"):
		_fail("research HUD is missing status/research_progress.png")
		return
	# The compact top-centre research card sits fully inside the viewport and
	# contains its Analyze button — never over the northwest corridor's or
	# expansion salvage's projected cells, which must stay clickable under
	# the wide 54 framing. The salvage point derives from its live view so the
	# probe tracks the authored layout.
	var research_rect := research_panel.get_global_rect()
	if not Rect2(Vector2.ZERO, viewport_size).encloses(research_rect):
		_fail("research panel escapes the viewport: %s" % research_rect)
		return
	# HPA-698 fix round: one geometry assertion covers the live card and the
	# labelled presentation-only boundary probes below. It measures the shaped
	# label lines and milestone content against the fixed column, not only the
	# opening value.
	var research_geometry := _research_geometry_error(research_panel, research_bar,
		research_label, research_markers, analyze_button, "live opening research card")
	if not research_geometry.is_empty():
		_fail(research_geometry)
		return
	# Explicitly labelled presentation-only boundary probes across the bounded
	# research domain: 4-digit near-target/target values, the longest legitimate
	# cold-base ETA (the whole target / 0.5 points per second), and 0/1/2/3 reached milestones. No
	# command, spend, sim or Rust value changes. Main._process pauses so the
	# real-render capture sees the probe; the live refresh restores it below.
	var research_hud := get_node("Main/HUD")
	if not research_hud.has_method("refresh_research_controls"):
		_fail("HUD does not expose the research refresh used by the boundary probes")
		return
	var research_target := int(round(research_bar.max_value))
	if research_target <= 0 or flame_points <= 0 or lance_points <= 0 or wave_points <= 0:
		_fail("catalogue research target/thresholds are missing for the boundary probes")
		return
	var research_probes := [
		{"name": "near-target", "points": float(research_target - 1),
			"eta": 2.0, "rate": 2.0, "reached": 3},
		{"name": "target", "points": float(research_target), "eta": 0.0, "rate": 2.0, "reached": 3},
		{"name": "just below the rate threshold", "points": float(research_target) * 0.4,
			"eta": 5399.0, "rate": 2.0, "reached": 1},
		{"name": "at the rate threshold", "points": float(research_target) * 0.4,
			"eta": 5400.0, "rate": 2.0, "reached": 1},
		{"name": "longest cold-base ETA", "points": 0.0, "eta": float(research_target) / 0.5,
			"rate": 0.5, "reached": 0},
		{"name": "Flame reached", "points": float(flame_points),
			"eta": float(research_target - flame_points) / 0.5, "rate": 0.5, "reached": 1},
		{"name": "Flame+Lance reached", "points": float(lance_points),
			"eta": float(research_target - lance_points) / 0.5, "rate": 0.5, "reached": 2},
		{"name": "all reached", "points": float(wave_points),
			"eta": float(research_target - wave_points) / 0.5, "rate": 0.5, "reached": 3, "capture": true},
	]
	var research_main := get_node("Main") as Node3D
	var live_research: Dictionary = GrusBridge.research_snapshot()
	research_main.set_process(false)
	var probe_error := ""
	for probe in research_probes:
		var points := float(probe["points"])
		var eta := float(probe["eta"])
		var rate := float(probe["rate"])
		var percent := floori(clampf(points, 0.0, float(research_target)) / float(research_target) * 100.0)
		var second_line := "%d%% · %.1f points/s" % [percent, rate] if eta >= 5400.0 \
				else "%d%% · ETA %s" % [percent, _eta_text(eta)]
		var expected_label := "Research %s/%s\n%s" % [
			_grouped_int(floori(points)), _grouped_int(research_target), second_line]
		research_hud.refresh_research_controls(
			{"points": points, "eta_seconds": eta, "rate_per_second": rate}, true, true)
		if research_label.text != expected_label:
			probe_error = "synthetic %s research label is %s; expected %s" % [
				probe["name"], research_label.text, expected_label]
			break
		var reached_error := _research_reached_error(research_markers.get_parsed_text(),
			points, int(probe["reached"]), flame_points, lance_points, wave_points)
		if not reached_error.is_empty():
			probe_error = "synthetic %s %s" % [probe["name"], reached_error]
			break
		var probe_geometry := _research_geometry_error(research_panel, research_bar,
			research_label, research_markers, analyze_button,
			"synthetic %s research card" % probe["name"])
		if not probe_geometry.is_empty():
			probe_error = probe_geometry
			break
		if bool(probe.get("capture", false)):
			# HPA-1349: the existing research staging has just unlocked the
			# advanced towers in the HUD, so real category/tile clicks must
			# reach them through Defense. The staged points are presentation
			# only; the click route is the real GUI signal path.
			var probe_defense := get_node("Main/HUD/CommandPanel/RootRow/DefenseButton") as Button
			var probe_back := get_node("Main/HUD/CommandPanel/BackButton") as Button
			var probe_flame := get_node("Main/HUD/CommandPanel/BuildGrid/FlameTowerButton") as Button
			var probe_lance := get_node("Main/HUD/CommandPanel/BuildGrid/CrystalLanceButton") as Button
			var probe_cancel := get_node("Main/HUD/CommandPanel/OrderGrid/CancelButton") as Button
			var unlocked_menu_error = await SmokeHelpers.open_build_menu(get_tree(), probe_lance)
			if not unlocked_menu_error.is_empty():
				probe_error = unlocked_menu_error
				break
			if probe_flame.disabled or probe_lance.disabled:
				probe_error = "the staged research points did not unlock the advanced tower tiles"
				break
			var unlocked_revision := int(GrusBridge.command_feedback_revision())
			SmokeHelpers.push_mouse_click(get_tree(),
				probe_lance.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
			await get_tree().process_frame
			await get_tree().process_frame
			if str(research_main.get("_placement_kind")) != "CrystalLance" \
					or int(GrusBridge.command_feedback_revision()) != unlocked_revision:
				probe_error = "the unlocked CrystalLance tile did not arm placement"
				break
			SmokeHelpers.push_mouse_click(get_tree(),
				probe_flame.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
			await get_tree().process_frame
			await get_tree().process_frame
			if str(research_main.get("_placement_kind")) != "FlameTower" \
					or int(GrusBridge.command_feedback_revision()) != unlocked_revision:
				probe_error = "the unlocked FlameTower tile did not replace placement"
				break
			SmokeHelpers.push_mouse_click(get_tree(),
				probe_cancel.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
			await get_tree().process_frame
			await get_tree().process_frame
			if str(research_main.get("_placement_kind")) != "" \
					or str(research_main.get("_menu")) != "defense" \
					or not probe_back.is_visible_in_tree():
				probe_error = "Cancel did not clear placement while keeping Defense open"
				break
			SmokeHelpers.push_mouse_click(get_tree(),
				probe_back.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
			await get_tree().process_frame
			await get_tree().process_frame
			if str(research_main.get("_menu")) != "root":
				probe_error = "Back did not return to the root build row after the unlocked-tower probe"
				break
			# Keep the capture's build-grid research locks on the live opening
			# state while only the research card carries the probe points; no
			# gameplay command or resource changes, and Main restores the whole
			# HUD on the next live frame.
			_restore_build_locks(float(live_research.get("points", 0.0)))
			var probe_capture := await SmokeHelpers.capture_frame(get_tree(),
				"research-all-reached-probe")
			if not probe_capture.is_empty():
				probe_error = probe_capture
				break
	# Focused threshold-crossing probe: the synthetic card crosses rate -> ETA
	# -> rate, both parsers swap cleanly, and the per-sample validator accepts
	# one display-lag frame on either side of the 5,400 s threshold while
	# rejecting a stale opposite state.
	var crossing_points := float(research_target) * 0.4
	var crossing_rate_snapshot := {
		"points": crossing_points, "eta_seconds": 5400.0, "rate_per_second": 2.0}
	research_hud.refresh_research_controls(crossing_rate_snapshot, true, true)
	var cross_rate_text := research_label.text
	research_hud.refresh_research_controls({
		"points": crossing_points, "eta_seconds": 5399.0, "rate_per_second": 2.0}, true, true)
	var cross_eta_text := research_label.text
	research_hud.refresh_research_controls(crossing_rate_snapshot, true, true)
	var cross_rate_back := research_label.text
	var crossing_error := ""
	if SmokeHelpers.research_label_snapshot_error(cross_rate_text, crossing_rate_snapshot,
			"threshold-crossing rate sample") != "" \
			or SmokeHelpers.research_label_eta_seconds(cross_rate_text) != -1 \
			or not is_equal_approx(
				SmokeHelpers.research_label_rate_points_per_second(cross_rate_text), 2.0):
		crossing_error = "rate sample card is wrong: %s" % cross_rate_text
	elif SmokeHelpers.research_label_snapshot_error(cross_eta_text, {
				"points": crossing_points, "eta_seconds": 5399.0, "rate_per_second": 2.0},
			"threshold-crossing ETA sample") != "" \
			or SmokeHelpers.research_label_eta_seconds(cross_eta_text) != 5399 \
			or SmokeHelpers.research_label_rate_points_per_second(cross_eta_text) >= 0.0:
		crossing_error = "ETA sample card is wrong: %s" % cross_eta_text
	elif SmokeHelpers.research_label_snapshot_error(cross_rate_back, crossing_rate_snapshot,
			"threshold-crossing rate sample") != "" \
			or SmokeHelpers.research_label_rate_points_per_second(cross_rate_back) < 0.0:
		crossing_error = "returned rate sample card is wrong: %s" % cross_rate_back
	elif not SmokeHelpers.research_label_snapshot_error(cross_rate_text, {
				"points": crossing_points, "eta_seconds": 5399.0, "rate_per_second": 2.0},
			"display-lag rate sample").is_empty() \
			or not SmokeHelpers.research_label_snapshot_error(cross_eta_text, {
				"points": crossing_points, "eta_seconds": 5404.0, "rate_per_second": 2.0},
			"display-lag ETA sample").is_empty():
		crossing_error = "display-lag frame across the threshold was rejected"
	elif SmokeHelpers.research_label_snapshot_error(cross_rate_text, {
				"points": crossing_points, "eta_seconds": 5300.0, "rate_per_second": 2.0},
			"stale rate sample").is_empty() \
			or SmokeHelpers.research_label_snapshot_error(cross_eta_text, {
				"points": crossing_points, "eta_seconds": 5500.0, "rate_per_second": 2.0},
			"stale ETA sample").is_empty():
		crossing_error = "stale opposite state was accepted"
	if crossing_error != "":
		_fail("research threshold-crossing probe: %s" % crossing_error)
		return
	# Focused paired-sample probe: a lagging rate label (parsed -1) followed
	# by a countdown sample skips the comparison, while two real countdown
	# labels still catch a tick up and accept a hold/tick down.
	var lagging_rate_label := "Research 14,000/35,000\n40% · 2.0 points/s"
	var following_countdown_label := "Research 14,000/35,000\n40% · ETA 90:00"
	var lagging_rate_eta := SmokeHelpers.research_label_eta_seconds(lagging_rate_label)
	var following_countdown_eta := SmokeHelpers.research_label_eta_seconds(following_countdown_label)
	var countdown_pair_error := ""
	if lagging_rate_eta != -1 or following_countdown_eta != 5400 \
			or not SmokeHelpers.research_countdown_ticked_up_error(
				lagging_rate_eta, following_countdown_eta,
				"lagging rate -> countdown").is_empty() \
			or not SmokeHelpers.research_countdown_ticked_up_error(
				following_countdown_eta, lagging_rate_eta,
				"countdown -> rate").is_empty():
		countdown_pair_error = "lagging rate label was compared as a countdown: %d -> %d" % [
			lagging_rate_eta, following_countdown_eta]
	elif SmokeHelpers.research_countdown_ticked_up_error(
			5398, 5399, "ticking countdown").is_empty() \
			or not SmokeHelpers.research_countdown_ticked_up_error(
				5399, 5399, "held countdown").is_empty() \
			or not SmokeHelpers.research_countdown_ticked_up_error(
				5399, 5398, "decreasing countdown").is_empty():
		countdown_pair_error = "real countdown pair check did not catch a tick up"
	if countdown_pair_error != "":
		_fail("research paired-sample countdown probe: %s" % countdown_pair_error)
		return
	research_main.set_process(true)
	if not probe_error.is_empty():
		_fail(probe_error)
		return
	# Restore and verify the live read before the journey continues. The probe
	# values must be gone and the displayed point total must track the live
	# snapshot on the restored frame (one point of tick-boundary tolerance).
	await get_tree().process_frame
	await get_tree().process_frame
	var restored_points := -1
	var restored_first_line := research_label.text.split("\n")[0]
	if restored_first_line.begins_with("Research "):
		var restored_digits := restored_first_line.trim_prefix(
			"Research ").split("/")[0].replace(",", "")
		if restored_digits.is_valid_int():
			restored_points = int(restored_digits)
	var live_after_points := floori(float(
		GrusBridge.research_snapshot().get("points", -1.0)))
	var live_after_rate := float(
		GrusBridge.research_snapshot().get("rate_per_second", -1.0))
	var shown_restored_rate := SmokeHelpers.research_label_rate_points_per_second(research_label.text)
	# At Start the target is far above 5,400 s away, so the restored card shows
	# the live rate line rather than a countdown.
	if research_markers.get_parsed_text().count("✓") != 0 \
			or research_label.text.split("\n").size() != 2 \
			or not research_label.text.contains(_grouped_int(research_target)) \
			or research_label.text.contains("ETA ") \
			or shown_restored_rate < 0.0 \
			or absf(shown_restored_rate - live_after_rate) > 0.1 \
			or restored_points < 0 or live_after_points < 0 \
			or absi(restored_points - live_after_points) > 1:
		_fail("live research read was not restored after the boundary probes: label=%s live=%d rate=%f shown_rate=%f markers=%s" % [
			research_label.text, live_after_points, live_after_rate,
			shown_restored_rate, research_markers.get_parsed_text()])
		return
	var restored_geometry := _research_geometry_error(research_panel, research_bar,
		research_label, research_markers, analyze_button, "restored live research card")
	if not restored_geometry.is_empty():
		_fail(restored_geometry)
		return
	var research_icon_rect := research_icon.get_global_rect()
	var research_icon_minimum := research_icon.get_combined_minimum_size()
	if not research_rect.encloses(research_icon_rect) \
			or not research_icon_rect.size.is_equal_approx(Vector2(18.0, 18.0)) \
			or research_icon_minimum.x > 18.0 or research_icon_minimum.y > 18.0 \
			or research_icon_rect.intersects(research_label.get_global_rect()) \
			or research_icon_rect.intersects(analyze_button.get_global_rect()):
		_fail("research icon exceeds its 18x18 slot or overlaps HUD controls: rect=%s minimum=%s" % [
			research_icon_rect, research_icon_minimum])
		return
	if not camera.global_transform.is_equal_approx(default_camera_transform) \
			or not is_equal_approx(camera.size, wide_camera_size):
		_fail("research panel overlap probes are not using the %.1f wide legacy camera framing" % wide_camera_size)
		return
	var salvage_screen := camera.unproject_position(salvage_view.global_position)
	if research_rect.has_point(salvage_screen):
		_fail("research panel covers the expansion salvage at %s: %s (camera logical=%s interpolated=%s default=%s)" % [
			salvage_screen, research_rect, camera.global_transform,
			camera.get_global_transform_interpolated(), default_camera_transform])
		return
	# Northwest scout corridor: the two approach cells west of the core,
	# derived RC-relative so the same probes hold at any authored map size.
	var corridor_rc := SmokeHelpers.research_center()
	for corridor_point in [Vector2(corridor_rc.x - 25.5, corridor_rc.y - 23.5),
			Vector2(corridor_rc.x - 23.5, corridor_rc.y - 27.5)]:
		var corridor_screen := camera.unproject_position(
			Vector3(corridor_point.x, 0.0, corridor_point.y))
		if research_rect.has_point(corridor_screen):
			_fail("research panel covers northwest corridor point %s at %s: %s" % [
				corridor_point, corridor_screen, research_rect])
			return
	if not research_rect.encloses(analyze_button.get_global_rect()):
		_fail("Analyze button escapes the research panel")
		return

	# HPA-1350 wide access: every live starting safe source stays on screen,
	# clear of the HUD, and commandable through the real right-click path at
	# the wide legacy framing (at the authored 27 most sources sit
	# off-screen). Membership comes from the boot-explored live views
	# (the fixture's six authored safe sources plus the exterior deposits
	# inside the starting ring's vision band), never an id or coordinate
	# table; worker 1 is re-selected through the real click path first, so
	# the command panel is at its real in-match size.
	# (Exterior deposits inside the ring band are explored too, but they
	# are not starting safe sources — _visible_safe_sources bounds to the
	# ring interior.)
	_mouse_click(camera.unproject_position(unit_one.global_position), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (framing_main.selected_ids as Array).size() == 1 \
				and int(framing_main.selected_ids[0]) == int(unit_one.get_meta("unit_id", -1)),
			5.0, "the wide safe-source probe could not re-select worker 1"):
		return
	var opening_safe_sources := _visible_safe_sources()
	if opening_safe_sources.size() != 6:
		_fail("expected the six explored starting safe sources at the wide 54 framing, found %d" % [
			opening_safe_sources.size()])
		return
	var opening_clearance_report := PackedStringArray()
	for source in opening_safe_sources:
		var clearance := SmokeHelpers.default_view_clearance(
			camera, get_node("Main/HUD"), source.global_position)
		opening_clearance_report.append("id=%d %s screen=%s clear=%.1f" % [
			int(source.get_meta("resource_id", -1)), str(source.get_meta("resource_kind", "")),
			camera.unproject_position(source.global_position), clearance])
		if clearance <= 0.0:
			_fail("starting safe source %d is hidden behind the HUD at the wide 54 framing: %s" % [
				int(source.get_meta("resource_id", -1)), "; ".join(opening_clearance_report)])
			return
	# A real gather on each source proves the click reaches the world and Rust
	# acquires that exact source — an accepted Move (a pick miss) also reports
	# "Command accepted", so the authoritative worker task must name the live
	# source id. E then stops the last order so no gather task leaks into the
	# later fixture and stockpile legs.
	var opening_worker_id := int(framing_main.selected_ids[0])
	for source in opening_safe_sources:
		var source_id := int(source.get_meta("resource_id", -1))
		var gather_revision := int(GrusBridge.command_feedback_revision())
		_mouse_click(camera.unproject_position(source.global_position), MOUSE_BUTTON_RIGHT)
		if not await _wait_until(_accepted_since.bind(gather_revision), 5.0,
				"right-click on starting safe source %d was not accepted at the wide 54 framing (screen %s)" % [
					source_id, camera.unproject_position(source.global_position)]):
			return
		if not await _wait_until(func():
				return int(GrusBridge.unit_task_snapshot(opening_worker_id).get("source", -1)) == source_id,
				5.0, "right-click on starting safe source %d was accepted but worker %d did not acquire it: %s" % [
					source_id, opening_worker_id,
					GrusBridge.unit_task_snapshot(opening_worker_id)]):
			return
	_key_tap(KEY_E)
	if not await _wait_until(func():
			return str(GrusBridge.unit_task_snapshot(opening_worker_id).get("task", "")) == "Idle",
			5.0, "the opening safe-source gather probe did not stop worker %d" % opening_worker_id):
		return
	print("SMOKE_OPENING_SAFE_SOURCES %s" % " | ".join(opening_clearance_report))
	# The six-source march ends at the northernmost source's approach slot,
	# just north of the Research Center footprint, where the crew's body
	# pixels pick behind the roof sprite at the closer framings and the
	# later real-click probes could not re-select it. The worker stays
	# selected through the E stop, so park the crew west of the live
	# Research Center footprint through a real move click — beside, not
	# behind, the building, its projection stays clickable at any framing.
	var crew_park_view := _unit_view(opening_worker_id)
	var crew_park_rc := _building_view(1)
	var crew_park_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {})
	var crew_park_footprint_width := float(crew_park_catalogue.get("ResearchCenter", {}).get("width", 0))
	if crew_park_view == null or crew_park_rc == null or crew_park_footprint_width <= 0.0:
		_fail("the safe-source park is missing the crew, Research Center or catalogue footprint")
		return
	var crew_park_blocked: Dictionary = {}
	var crew_park_rects: PackedInt32Array = GrusBridge.obstacle_rects()
	for crew_park_rect_index in range(crew_park_rects.size() / 4):
		for crew_park_py in range(crew_park_rects[crew_park_rect_index * 4 + 1], crew_park_rects[crew_park_rect_index * 4 + 3] + 1):
			for crew_park_px in range(crew_park_rects[crew_park_rect_index * 4], crew_park_rects[crew_park_rect_index * 4 + 2] + 1):
				crew_park_blocked[Vector2i(crew_park_px, crew_park_py)] = true
	for crew_park_node in get_tree().get_nodes_in_group("resource_views"):
		var crew_park_resource := crew_park_node as Node3D
		if crew_park_resource != null:
			crew_park_blocked[Vector2i(
				floori(crew_park_resource.global_position.x), floori(crew_park_resource.global_position.z))] = true
	var safe_park_target := Vector2.INF
	var safe_park_screen := Vector2.INF
	for crew_park_dx in range(2, 7):
		for crew_park_dz in range(-1, 2):
			var crew_park_cell := Vector2i(
				floori(crew_park_rc.global_position.x - crew_park_footprint_width * 0.5) - crew_park_dx,
				floori(crew_park_rc.global_position.z) + crew_park_dz)
			if crew_park_blocked.has(crew_park_cell):
				continue
			var crew_park_near_unit := false
			for crew_park_unit_node in get_tree().get_nodes_in_group("unit_views"):
				var crew_park_other := crew_park_unit_node as Node3D
				if crew_park_other != null \
						and int(crew_park_other.get_meta("unit_id", -1)) != opening_worker_id \
						and Vector2(crew_park_other.global_position.x, crew_park_other.global_position.z) \
							.distance_to(Vector2(float(crew_park_cell.x) + 0.5, float(crew_park_cell.y) + 0.5)) < 1.5:
					crew_park_near_unit = true
					break
			if crew_park_near_unit:
				continue
			var crew_park_world := Vector3(float(crew_park_cell.x) + 0.5, 0.0, float(crew_park_cell.y) + 0.5)
			if SmokeHelpers.default_view_clearance(
					camera, get_node("Main/HUD"), crew_park_world) <= 0.0:
				continue
			safe_park_target = Vector2(float(crew_park_cell.x) + 0.5, float(crew_park_cell.y) + 0.5)
			safe_park_screen = camera.unproject_position(crew_park_world)
			break
		if safe_park_target != Vector2.INF:
			break
	if safe_park_target == Vector2.INF:
		_fail("no free park cell west of the Research Center projects on-screen clear of the HUD for the safe-source crew")
		return
	var crew_park_revision := int(GrusBridge.command_feedback_revision())
	if not await _await_status_mirror(framing_main, "the safe-source crew park probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	SmokeHelpers.push_mouse_click(get_tree(), safe_park_screen, MOUSE_BUTTON_RIGHT)
	if command_status.text != "Move command queued":
		_fail("the safe-source crew park right-click at %s queued no move: %s" % [
			safe_park_screen, command_status.text])
		return
	if not await _wait_until(_accepted_since.bind(crew_park_revision), 10.0,
			"the safe-source crew park move was not accepted by the sim"):
		return
	if not await _wait_until(func():
			var crew_parked := _unit_view(opening_worker_id)
			return crew_parked != null \
				and (crew_parked as Node3D).global_position.distance_to(
					Vector3(safe_park_target.x, 0.0, safe_park_target.y)) <= 0.5 \
				and _unit_idle(crew_parked),
			30.0, "the safe-source crew never parked west of the Research Center"):
		return
	var safe_sources_clear := _clear_click_point(viewport_size, framing_main)
	if safe_sources_clear == Vector2.INF:
		_fail("no empty pixel exists to clear selection at the wide 54 framing")
		return
	_mouse_click(safe_sources_clear, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(framing_main.selected_building_id) == -1 \
				and (framing_main.selected_ids as Array).is_empty(),
			5.0, "the wide-framing deselection click did not clear the selection"):
		return
	# Real wheel input must still reach the prior 72.0 wide view; zooming
	# must not pan or rotate the authored opening transform.
	var prior_zoom_reached := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, PRIOR_CAMERA_SIZE)
	if not prior_zoom_reached or not is_equal_approx(camera.size, PRIOR_CAMERA_SIZE):
		_fail("wheel-out never reached the prior %.1f view: %.1f" % [PRIOR_CAMERA_SIZE, camera.size])
		return
	if not camera.global_transform.is_equal_approx(default_camera_transform):
		_fail("wheel zoom-out to the prior %.1f view moved the camera transform: %s" % [
			PRIOR_CAMERA_SIZE, camera.global_transform])
		return
	# The captured frame can trail the camera.size property by a few frames
	# after wheel input: on the way from the wide 54 view to the prior 72
	# view the helper passes through 63, so a short settle could capture a
	# transitional size. Settle frames so the opt-in capture shows the final
	# 72.0 zoom, not a transitional one.
	for _frame in 10:
		await get_tree().process_frame
	var zoomout_capture := await SmokeHelpers.capture_frame(get_tree(), "framing-zoomout")
	if not zoomout_capture.is_empty():
		_fail(zoomout_capture)
		return
	var wide_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, wide_camera_size)
	if not wide_zoom_restored \
			or not camera.global_transform.is_equal_approx(default_camera_transform) \
			or not is_equal_approx(camera.size, wide_camera_size):
		_fail("wheel zoom never restored the wide framing: size=%.1f transform=%s" % [
			camera.size, camera.global_transform])
		return

	# Painted ruin sprites cover the simulation's blocked rectangles: one
	# un-scaled ruin node per rect (scale 1, because the sprite itself is
	# laid out at the rect's size), carrying exactly one Sprite3D whose quad
	# width equals the rect's cell width.
	var ruin_rects: PackedInt32Array = GrusBridge.obstacle_rects()
	if ruin_rects.is_empty() or ruin_rects.size() % 4 != 0:
		_fail("obstacle_rects payload is malformed: %s" % [ruin_rects])
		return
	var ruins_root := get_node("Main/Battlefield/Ruins") as Node3D
	var ruin_count := ruin_rects.size() / 4
	if ruins_root.get_child_count() != ruin_count:
		_fail("rendered ruin count %d != bridge payload %d" % [ruins_root.get_child_count(), ruin_count])
		return
	var ruin_textures := [
		"res://assets/structures/painted/ruin_collapsed_building.png",
		"res://assets/structures/painted/ruin_wrecked_vehicle.png",
		"res://assets/structures/painted/ruin_frozen_debris.png",
	]
	for i in ruin_count:
		var min_cell := Vector2i(ruin_rects[i * 4], ruin_rects[i * 4 + 1])
		var max_cell := Vector2i(ruin_rects[i * 4 + 2], ruin_rects[i * 4 + 3])
		var cells := max_cell - min_cell + Vector2i.ONE
		var ruin := ruins_root.get_node("Ruin%d" % i) as Node3D
		var foreign := _foreign_nodes(ruin)
		if not foreign.is_empty():
			_fail("ruin %d art imported gameplay nodes: %s" % [i, foreign])
			return
		var ruin_sprites := ruin.find_children("*", "Sprite3D", true, false)
		if ruin_sprites.size() != 1:
			_fail("ruin %d carries %d Sprite3D nodes (expected one painted ruin sprite)" % [
				i, ruin_sprites.size()])
			return
		var ruin_sprite := ruin_sprites[0] as Sprite3D
		var ruin_path := ruin_sprite.texture.resource_path if ruin_sprite.texture != null else ""
		if ruin_path != ruin_textures[i % ruin_textures.size()]:
			_fail("ruin %d texture %s != cycled %s" % [i, ruin_path, ruin_textures[i % ruin_textures.size()]])
			return
		var want_center := Vector3(min_cell.x + cells.x * 0.5, 0.0, min_cell.y + cells.y * 0.5)
		var quad_width := ruin_sprite.pixel_size * float(ruin_sprite.texture.get_width())
		if not ruin.scale.is_equal_approx(Vector3.ONE):
			_fail("ruin %d node scale %s != 1 (the sprite itself is sized to the rect)" % [i, ruin.scale])
			return
		if ruin.global_position != want_center \
				or not is_equal_approx(quad_width, float(cells.x)):
			_fail("ruin %d sprite does not cover its %dx%d bridge footprint: center=%s want=%s quad_width=%.3f" % [
				i, cells.x, cells.y, ruin.global_position, want_center, quad_width])
			return
	var ground := get_node("Main/Battlefield/Ground") as MeshInstance3D
	if ground.material_override.albedo_texture == null:
		_fail("winter ground has no snow texture")
		return
	# The terrain box is built from the layout snapshot in battlefield.gd:
	# its mesh extents and center must equal the live W×H shape, not any
	# scene-file literal, or a stale bound would pass this texture check.
	var terrain_layout: Dictionary = GrusBridge.map_layout_snapshot()
	var terrain_w := float(terrain_layout.get("width", 0))
	var terrain_h := float(terrain_layout.get("height", 0))
	var ground_mesh := ground.mesh as BoxMesh
	if ground_mesh == null \
			or not ground_mesh.size.is_equal_approx(Vector3(terrain_w, 0.2, terrain_h)) \
			or not ground.position.is_equal_approx(Vector3(terrain_w * 0.5, -0.1, terrain_h * 0.5)):
		_fail("terrain box does not match the live %sx%s layout: mesh=%s position=%s" % [
			terrain_w, terrain_h,
			"missing" if ground_mesh == null else ground_mesh.size, ground.position])
		return
	var resource_models := {"Food": "ration_cache.glb", "Scrap": "scrap_ruin.glb", "Coal": "coal_seam.glb"}
	for resource in get_tree().get_nodes_in_group("resource_views"):
		var model := resource.get_node_or_null("Model") as Node3D
		var kind := str(resource.get_meta("resource_kind", ""))
		if model == null or not model.scene_file_path.ends_with(resource_models.get(kind, "missing")):
			_fail("resource %s has no matching imported art" % kind)
			return
		var foreign := _foreign_nodes(model)
		if not foreign.is_empty():
			_fail("resource %s art imported gameplay nodes: %s" % [kind, foreign])
			return
		var bounds := _art_bounds(model)
		if bounds.size.length() < 0.1 or bounds.position.x < -0.5 or bounds.end.x > 0.5 \
				or bounds.position.z < -0.5 or bounds.end.z > 0.5 or bounds.position.y < -0.01:
			_fail("resource %s art extends outside its gather cell: %s" % [kind, bounds])
			return

	# HPA-291/HPA-697 catalogue structure imports: every painted kind's PNG
	# sits at the path building_view.gd resolves, so the hookup probe below
	# proves the site -> finished swap even for kinds this short run never
	# builds. The generic site is checked separately as the only
	# non-catalogue asset.
	var building_view_scene := load("res://scenes/building_view.tscn") as PackedScene
	var retry_view := building_view_scene.instantiate() as Node3D
	retry_view.set_script(RetryBuildingView)
	retry_view.set_meta("building_kind", "Depot")
	add_child(retry_view)
	retry_view._process(0.0)
	if not retry_view.is_processing() or retry_view.get_node_or_null("Model") != null:
		_fail("building view stopped processing after a failed model attachment")
		return
	retry_view._process(0.0)
	if retry_view.is_processing() or retry_view.get_node_or_null("Model") == null:
		_fail("building view did not retry its failed model attachment")
		return
	retry_view.failed_once = false
	retry_view.set_state(true, false, 1.0, false)
	if not retry_view.is_processing():
		_fail("building view did not retry a failed completion swap")
		return
	retry_view._process(0.0)
	var retry_model := retry_view.get_node_or_null("Model") as Node3D
	var retry_error := SmokeHelpers.building_model_error(retry_view, "Depot", true)
	if retry_view.is_processing() or retry_model == null or not retry_error.is_empty():
		_fail("building view did not finish the retried completion swap: %s" % retry_error)
		return
	retry_view.free()
	var pending_view := building_view_scene.instantiate() as Node3D
	pending_view.set_script(RetryBuildingView)
	pending_view.set_meta("building_kind", "Depot")
	add_child(pending_view)
	pending_view._process(0.0)
	pending_view.set_state(true, false, 1.0, false)
	var pending_model := pending_view.get_node_or_null("Model") as Node3D
	var pending_error := SmokeHelpers.building_model_error(pending_view, "Depot", true)
	if pending_view.is_processing() or pending_model == null or not pending_error.is_empty():
		_fail("a successful completion push did not finish the pending initial attachment")
		return
	pending_view.free()
	# HPA-697/HPA-1108 painted-texture imports: every catalogue kind's PNG
	# sits at the path building_view.gd resolves — Wall/Gate default to their
	# horizontal sheet — audited for mipmaps, alpha, lossless CPU-readable
	# pixels and source identity. The shared site texture is the only
	# non-catalogue art.
	if not _assert_painted_import("res://assets/structures/painted/construction_site.png"):
		return
	for kind in GrusBridge.catalogue_snapshot().get("buildings", {}):
		var kind_name := str(kind)
		if not _assert_painted_import(BuildingView.painted_texture_path(kind_name)):
			return
		var hookup_view := building_view_scene.instantiate() as Node3D
		hookup_view.set_meta("building_kind", kind_name)
		add_child(hookup_view)
		await get_tree().process_frame
		var site_error := SmokeHelpers.building_model_error(hookup_view, kind_name, false)
		if site_error.is_empty():
			hookup_view.set_state(true, false, 1.0, false)
			site_error = SmokeHelpers.building_model_error(hookup_view, kind_name, true)
			if not site_error.is_empty():
				site_error = "no finished-presentation swap: %s" % site_error
		else:
			site_error = "no construction-site attach: %s" % site_error
		if not site_error.is_empty():
			_fail("%s view failed the site/finished hookup: %s" % [kind_name, site_error])
			hookup_view.free()
			return
		hookup_view.free()
	# HPA-697 review fix: an opt-in, staged in-world render PROBE of the
	# approved Crystal Lance art on a real 2x2 catalogue transform. No
	# journey can research-unlock the lance, so this is presentation-only
	# staging through the same hookup contract as the loop above, driven
	# only by the view's public set_state/set_health_ratio API — the frame
	# documents the shipped PNG's in-world silhouette, alpha edges, depth
	# ordering and health-bar seat; it is not gameplay evidence of a
	# purchased lance. The staged legs also assert the world bar seats on
	# each stage's real art top (site and finished) on this multicell
	# footprint, in BuildingView-local space — never the transparent quad
	# top, never a world-space write.
	var lance_spec: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get("CrystalLance", {})
	var lance_width := float(lance_spec.get("width", 0))
	var lance_depth := float(lance_spec.get("height", 0))
	if lance_width != 2.0 or lance_depth != 2.0:
		_fail("catalogue exposes no 2x2 CrystalLance footprint for the in-world probe")
		return
	var probe_screen := viewport_size * Vector2(0.5, 0.3)
	var probe_origin := camera.project_ray_origin(probe_screen)
	var probe_direction := camera.project_ray_normal(probe_screen)
	if probe_direction.y >= -0.0001:
		_fail("the lance-probe camera ray never reaches the ground")
		return
	var probe_ground := probe_origin + probe_direction * (-probe_origin.y / probe_direction.y)
	var lance_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var lance_anchor := Vector2i(-1, -1)
	for radius in range(0, 10):
		for y in range(-radius, radius + 1):
			for x in range(-radius, radius + 1):
				if maxi(absi(x), absi(y)) != radius:
					continue
				var candidate := Vector2i(floori(probe_ground.x) + x, floori(probe_ground.z) + y)
				# A valid 2x2 Bunkhouse preview proves the pair is free,
				# buildable ground; the probe view is presentation-only.
				var probe_preview: Dictionary = GrusBridge.placement_preview("Bunkhouse", candidate.x, candidate.y)
				if not bool(probe_preview.get("valid", false)):
					continue
				var probe_center_screen := camera.unproject_position(Vector3(float(candidate.x) + lance_width * 0.5, 0.0, float(candidate.y) + lance_depth * 0.5))
				if not Rect2(Vector2.ZERO, viewport_size).has_point(probe_center_screen) \
						or lance_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(probe_center_screen)):
					continue
				lance_anchor = candidate
				break
			if lance_anchor.x >= 0:
				break
		if lance_anchor.x >= 0:
			break
	if lance_anchor.x < 0:
		_fail("no on-screen 2x2 ground pair exists for the CrystalLance in-world probe")
		return
	var lance_probe := building_view_scene.instantiate() as Node3D
	lance_probe.set_meta("building_kind", "CrystalLance")
	lance_probe.scale = Vector3(lance_width, 1.0, lance_depth)
	lance_probe.position = Vector3(float(lance_anchor.x) + lance_width * 0.5, 0.0, float(lance_anchor.y) + lance_depth * 0.5)
	add_child(lance_probe)
	# Real views get Node3D.visible from the bridge's fog-driven visibility
	# pass; a standalone probe never does, so mirror the explored case here
	# (the anchor scan proved the cells are buildable ground beside the
	# city, i.e. fog-explored).
	lance_probe.visible = true
	await get_tree().process_frame
	var probe_view_script: Script = lance_probe.get_script()
	for staged_complete in [false, true]:
		if bool(staged_complete):
			lance_probe.set_state(true, false, 1.0, false)
			await get_tree().process_frame
		var stage_error := SmokeHelpers.building_model_error(lance_probe, "CrystalLance", bool(staged_complete))
		if not stage_error.is_empty():
			_fail("the lance probe view failed its %s stage: %s" % ["finished" if bool(staged_complete) else "site", stage_error])
			lance_probe.free()
			return
		var stage_sprite: Sprite3D = (lance_probe.get_node("Model") as Node3D).find_children("*", "Sprite3D", true, false)[0]
		var stage_top: Vector2 = probe_view_script.opaque_top_pixels(stage_sprite.texture)
		if stage_top == Vector2.INF:
			_fail("the lance probe %s texture exposes no opaque pixel for the bar seat" % ["finished" if bool(staged_complete) else "site"])
			lance_probe.free()
			return
		var stage_seat: Vector3 = lance_probe.global_transform.affine_inverse() \
				* (stage_sprite.global_transform * probe_view_script.sprite_local_from_pixel(stage_sprite, stage_top))
		if bool(staged_complete):
			if not (lance_probe.get_node("HealthBar") as MeshInstance3D).position.is_equal_approx(Vector3(stage_seat.x, stage_seat.y + 0.15, stage_seat.z)) \
					or stage_top.y <= 0.0:
				_fail("the lance probe finished health bar did not seat above the art's top opaque pixel (top row %s)" % stage_top)
				lance_probe.free()
				return
		else:
			var lance_seat_error := _unfinished_bar_seat_error(lance_probe, stage_seat, "CrystalLance")
			if not lance_seat_error.is_empty():
				_fail(lance_seat_error)
				lance_probe.free()
				return
	lance_probe.set_health_ratio(0.45)
	if not (lance_probe.get_node("HealthBar") as MeshInstance3D).visible:
		_fail("the damaged lance probe did not show its world health bar")
		lance_probe.free()
		return
	# Depth context for the opt-in frame only: park one worker just behind
	# the sprite (the probe cells are free ground — the view is not a real
	# building) so the still reads the worker through the lattice art, then
	# restore its prior spot. The whole maneuver is capture-scoped — in a
	# headless or uncaptured run the two hops would burn march seconds for a
	# frame nothing records, and the restore cannot unburn them.
	if SmokeHelpers.capture_enabled():
		var probe_worker: Node3D = null
		var probe_worker_home := Vector3.INF
		for unit_node in get_tree().get_nodes_in_group("unit_views"):
			var candidate_worker := unit_node as Node3D
			if candidate_worker != null and int(candidate_worker.get_meta("team_id", -1)) == 1:
				probe_worker = candidate_worker
				probe_worker_home = candidate_worker.global_position
				break
		if probe_worker == null:
			_fail("no Team-1 worker remains for the lance probe overlap frame")
			lance_probe.free()
			return
		var behind_cells: Array[Vector2] = [
			Vector2(float(lance_anchor.x) + 1.0, float(lance_anchor.y) + 0.6),
			Vector2(float(lance_anchor.x) + 1.4, float(lance_anchor.y) + 1.0),
			Vector2(float(lance_anchor.x) + 0.6, float(lance_anchor.y) + 1.2),
			Vector2(float(lance_anchor.x) + 1.0, float(lance_anchor.y) - 0.5),
		]
		if await _hop_worker_to_first_cell(probe_worker, behind_cells, 0.55, "lance-probe-overlap") == Vector2.INF:
			lance_probe.free()
			return
		if not await _wait_until(func():
				return lance_probe.get_node_or_null("FadingSite") == null,
				3.0, "the lance probe FadingSite never faded before its capture"):
			lance_probe.free()
			return
		var lance_capture := await SmokeHelpers.capture_frame(get_tree(), "lance-in-world-probe")
		if not lance_capture.is_empty():
			_fail(lance_capture)
			lance_probe.free()
			return
		if not await _hop_worker(probe_worker,
				Vector2(probe_worker_home.x, probe_worker_home.z), 1.0, "lance-probe-restore"):
			lance_probe.free()
			return
	lance_probe.free()
	# HPA-1105/HPA-1108 painted Wall, Gate, lost-Gate and ruin sprites: all
	# nine directional/mark/prop PNGs load with the same mipmap, alpha,
	# lossless CPU-readable and source-identity contract as the building art.
	for path in [
		"res://assets/structures/painted/wall_horizontal.png",
		"res://assets/structures/painted/wall_vertical.png",
		"res://assets/structures/painted/wall_corner.png",
		"res://assets/structures/painted/gate_horizontal.png",
		"res://assets/structures/painted/gate_vertical.png",
		"res://assets/structures/painted/gate_destroyed.png",
		"res://assets/structures/painted/ruin_collapsed_building.png",
		"res://assets/structures/painted/ruin_wrecked_vehicle.png",
		"res://assets/structures/painted/ruin_frozen_debris.png",
	]:
		if not _assert_painted_import(path):
			return
	# The audit marker only means the checks passed, so it prints after the
	# last one — a bad PNG must never produce it before the fail.
	print("SMOKE_STRUCTURE_AUDIT source_bytes=%s" % ("editor" if OS.has_feature("editor") else "skipped_packaged"))

	# The view contract behind the live journeys: a state pushed before the
	# kind metadata caches and drives the first attach; identical pushes and
	# cold toggles never re-swap the attached model; _process stops once
	# styled while set_state keeps answering later pushes.
	var early_view := building_view_scene.instantiate() as Node3D
	add_child(early_view)
	early_view.set_state(true, true, 1.0, false)
	await get_tree().process_frame
	await get_tree().process_frame
	if not early_view.is_processing() or early_view.get_node_or_null("Model") != null:
		_fail("a view whose kind metadata is still delayed stopped awaiting styling: processing=%s model=%s" % [
			early_view.is_processing(), early_view.get_node_or_null("Model")])
		return
	early_view.set_meta("building_kind", "Depot")
	await get_tree().process_frame
	var early_model := early_view.get_node_or_null("Model") as Node3D
	var cold_tint: Variant = early_view.get_script().get("COLD_TINT")
	if not (cold_tint is Color):
		_fail("building view has no shared cold tint constant")
		return
	if early_model == null:
		_fail("state pushed before kind metadata did not style the completed Depot: model missing")
		return
	var early_sprites := early_model.find_children("*", "SpriteBase3D", true, false)
	if early_sprites.is_empty():
		_fail("the completed Depot did not attach a painted sprite under its Model")
		return
	for node in early_sprites:
		if (node as SpriteBase3D).modulate != (cold_tint as Color):
			_fail("the early cold push did not tint the attached Depot sprite")
			return
	if early_view.is_processing():
		_fail("building view still polls _process after metadata styling")
		return
	for _push in 3:
		early_view.set_state(true, true, 1.0, false)
	if early_view.get_node("Model") != early_model:
		_fail("a repeated identical set_state re-swapped the Depot model")
		return
	early_view.set_state(true, false, 1.0, false)
	if early_view.get_node("Model") != early_model:
		_fail("a cold -> warm push re-swapped the Depot model")
		return
	for node in early_sprites:
		if (node as SpriteBase3D).modulate != Color.WHITE:
			_fail("a warm push left the cold tint on the Depot sprite")
			return
	early_view.set_state(true, true, 1.0, false)
	for node in early_sprites:
		if (node as SpriteBase3D).modulate != (cold_tint as Color):
			_fail("a later cold push did not restore the shared cold tint")
			return
	early_view.free()

	# The site→finished swap probe (HPA-697/HPA-1206): a standalone Depot
	# view at the real bridge footprint transform must style the shared site
	# sprite with its clipped rise, grow that clip in place, swap the whole
	# Model node exactly once on completion, and answer real camera rays
	# through the alpha-aware picker. Stage it on-screen on explored, visible,
	# HUD-clear ground so the same probe also serves the windowed capture.
	var site_view := building_view_scene.instantiate() as Node3D
	site_view.set_meta("building_kind", "Depot")
	var depot_spec: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get("Depot", {})
	var depot_width := float(depot_spec.get("width", 0))
	var depot_depth := float(depot_spec.get("height", 0))
	if depot_width != 2.0 or depot_depth != 2.0:
		_fail("catalogue exposes no 2x2 Depot footprint for the swap probe")
		return
	var depot_layout: Dictionary = GrusBridge.map_layout_snapshot()
	var depot_rc_center := Vector2(
			float(depot_layout.get("research_center_x", 0.0)),
			float(depot_layout.get("research_center_y", 0.0)))
	var depot_vis: Dictionary = await _settled_fog_snapshot("depot reveal probe")
	if depot_vis.is_empty():
		return
	var depot_hud_rects: Array[Rect2] = SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var depot_preferred := Vector2i(
			floori(depot_rc_center.x - depot_width * 0.5),
			floori(depot_rc_center.y - depot_depth * 0.5 + 4.0))
	var depot_anchor := _staged_construction_anchor("Depot", int(depot_width), int(depot_depth),
			depot_preferred, depot_vis, depot_hud_rects, camera, viewport_size)
	if depot_anchor.x < 0:
		_fail("no on-screen, visible, unobstructed 2x2 ground pair exists for the Depot reveal probe")
		return
	site_view.scale = Vector3(depot_width, 1.0, depot_depth)
	site_view.position = Vector3(
			float(depot_anchor.x) + depot_width * 0.5,
			0.0,
			float(depot_anchor.y) + depot_depth * 0.5)
	add_child(site_view)
	site_view.visible = true
	await get_tree().process_frame
	var site_model := site_view.get_node_or_null("Model") as Node3D
	var site_style_error := SmokeHelpers.building_model_error(site_view, "Depot", false)
	if site_model == null or site_view.is_processing() or not site_style_error.is_empty():
		_fail("a fresh Depot view did not style the site sprite then stop processing: %s" % site_style_error)
		return
	var swap_controller := get_node("Main") as Node3D
	var view_script: Script = site_view.get_script()
	var ray_for_pixel := func(sprite: SpriteBase3D, pixel: Vector2) -> Array:
		var world: Vector3 = sprite.global_transform * view_script.sprite_local_from_pixel(sprite, pixel)
		var screen := camera.unproject_position(world)
		return [camera.project_ray_origin(screen), camera.project_ray_normal(screen), screen]
	var ray_depth := func(sprite: SpriteBase3D, pixel: Vector2) -> float:
		var ray: Array = ray_for_pixel.call(sprite, pixel)
		return float(swap_controller.call("_model_ray_hit_depth", sprite.get_parent(),
				ray[0], ray[1]))
	# Both stages must answer the camera ray BOTH ways: an opaque texel hits
	# and an in-bounds transparent texel misses, each miss sampled from that
	# stage's own texture — a finished sprite that turned its whole quad
	# opaque would pass a hit-only check.
	var sprite_pick_error := func(sprite: Sprite3D, stage: String) -> String:
		var top: Vector2 = view_script.opaque_top_pixels(sprite.texture)
		if top == Vector2.INF:
			return "%s sprite has no opaque art top" % stage
		var depth := float(ray_depth.call(sprite, top + Vector2(0.0, 0.5)))
		if depth < 0.0:
			return "camera-ray alpha picking missed the %s sprite's opaque art" % stage
		var transparent := Vector2.INF
		for pixel in [Vector2(0, 0), Vector2(511, 0), Vector2(0, 511), Vector2(511, 511), Vector2(255, 0)]:
			if not view_script.pixel_opaque(sprite.texture, pixel):
				transparent = pixel
				break
		if transparent == Vector2.INF:
			return "%s sprite exposes no transparent texel for the alpha-miss probe" % stage
		# Sample the texel's center: a ray at a corner texel's edge could miss
		# the quad outright and pass without exercising the alpha mask.
		var miss_ray: Array = ray_for_pixel.call(sprite, transparent + Vector2(0.5, 0.5))
		# A quad miss also returns -1.0, so first prove the same camera ray
		# crosses the unmasked quad — then only the alpha mask can explain
		# the picker's miss.
		var inverse := sprite.global_transform.affine_inverse()
		var quad_hit: Variant = sprite.generate_triangle_mesh().intersect_ray(
				inverse * miss_ray[0], (inverse.basis * miss_ray[1]).normalized())
		if quad_hit.is_empty():
			return "the transparent %s-sprite probe ray missed the unmasked quad" % stage
		if float(swap_controller.call("_model_ray_hit_depth", sprite.get_parent(),
				miss_ray[0], miss_ray[1])) >= 0.0:
			return "camera-ray picking counted a transparent %s-sprite pixel" % stage
		return ""
	var site_sprite := site_model.get_node_or_null("SiteSprite") as Sprite3D
	var rise_sprite := site_model.get_node_or_null("RiseSprite") as Sprite3D
	if site_sprite == null or rise_sprite == null:
		_fail("an unfinished Depot Model is missing its SiteSprite or RiseSprite")
		return
	var site_pick_error: String = sprite_pick_error.call(site_sprite, "site")
	if not site_pick_error.is_empty():
		_fail(site_pick_error)
		return
	# Prime the outer _building_hit_at picker while the site Model is active:
	# an opaque site pixel must hit site_view at finite depth, and a pixel
	# transparent in the site sprite must miss before completion.
	var site_top: Vector2 = view_script.opaque_top_pixels(site_sprite.texture)
	var site_opaque_ray: Array = ray_for_pixel.call(site_sprite, site_top + Vector2(0.0, 0.5))
	var site_outer_hit: Dictionary = swap_controller.call("_building_hit_at", site_opaque_ray[2], 0)
	if site_outer_hit.get("view") != site_view or is_inf(float(site_outer_hit.get("depth", INF))):
		_fail("outer _building_hit_at missed the active site sprite: %s" % str(site_outer_hit))
		return
	# HPA-1206 mid-build reveal: a Depot-opaque, site-transparent texel whose
	# row lies between the 0.35 and 0.65 cuts must stay unpickable before the
	# clipped rise uncovers it and pick the same in-place Model after.
	var view_span: Vector2i = view_script.opaque_vertical_span(rise_sprite.texture)
	if view_span.x < 0 or view_span.y < view_span.x:
		_fail("the Depot texture exposes no opaque vertical span for the reveal probe")
		return
	var cut_at := func(progress: float) -> int:
		return clampi(int(roundf(lerpf(float(view_span.y + 1), float(view_span.x), progress))), view_span.x, view_span.y + 1)
	var low_cut: int = cut_at.call(0.35)
	var high_cut: int = cut_at.call(0.65)
	if high_cut >= low_cut:
		_fail("the Depot reveal cuts did not separate at 0.35/0.65: %d/%d" % [low_cut, high_cut])
		return
	var mid_depot_mask: BitMap = view_script.alpha_mask(rise_sprite.texture)
	var mid_site_mask: BitMap = view_script.alpha_mask(site_sprite.texture)
	var reveal_pixel := Vector2.INF
	if mid_depot_mask != null and mid_site_mask != null:
		var mask_size := mid_depot_mask.get_size()
		var site_size := mid_site_mask.get_size()
		# Keep the sampled texel a few rows clear of both cuts so the ray
		# probe cannot graze the clip boundary.
		var first_row := high_cut + 4
		var last_row := low_cut - 4
		if first_row >= last_row:
			first_row = high_cut
			last_row = low_cut
		for row in range(maxi(first_row, 0), mini(last_row, int(mask_size.y))):
			for col in range(0, int(mask_size.x)):
				if col >= int(site_size.x) or row >= int(site_size.y):
					continue
				if mid_depot_mask.get_bitv(Vector2i(col, row)) \
						and not mid_site_mask.get_bitv(Vector2i(col, row)):
					reveal_pixel = Vector2(col, row) + Vector2(0.5, 0.5)
					break
			if reveal_pixel != Vector2.INF:
				break
	if reveal_pixel == Vector2.INF:
		_fail("no Depot-opaque, site-transparent texel lies between the 0.35 and 0.65 reveal cuts")
		return
	site_view.set_state(false, false, 0.35, false)
	await get_tree().process_frame
	var low_rise := site_model.get_node_or_null("RiseSprite") as Sprite3D
	if site_view.get_node("Model") != site_model or site_view.is_processing() \
			or low_rise == null or low_rise != rise_sprite or not low_rise.visible \
			or low_rise.region_rect.position.y != float(low_cut):
		_fail("the Depot mid-build push at 0.35 did not clip the rise sprite in place")
		return
	var reveal_world: Vector3 = rise_sprite.global_transform \
			* view_script.sprite_local_from_pixel(rise_sprite, reveal_pixel)
	var reveal_screen := camera.unproject_position(reveal_world)
	var low_hit: Dictionary = swap_controller.call("_building_hit_at", reveal_screen, 0)
	if low_hit.get("view") != null and not is_inf(float(low_hit.get("depth", INF))):
		_fail("mid-build picking hit a texel the unrevealed clipped rise does not draw: %s" % str(low_hit))
		return
	var low_region_height := low_rise.region_rect.size.y
	site_view.set_state(false, false, 0.65, false)
	await get_tree().process_frame
	var high_rise := site_model.get_node_or_null("RiseSprite") as Sprite3D
	if site_view.get_node("Model") != site_model or site_view.is_processing() \
			or high_rise == null or high_rise != low_rise \
			or high_rise.region_rect.position.y != float(high_cut) \
			or high_rise.region_rect.size.y <= low_region_height:
		_fail("the Depot mid-build reveal did not grow in place across 0.35 -> 0.65")
		return
	var high_hit: Dictionary = swap_controller.call("_building_hit_at", reveal_screen, 0)
	if high_hit.get("view") != site_view or is_inf(float(high_hit.get("depth", INF))):
		_fail("outer _building_hit_at missed the revealed Depot texel on the same Model: %s" % str(high_hit))
		return
	var mid_art_error := SmokeHelpers.view_art_error(site_view)
	if not mid_art_error.is_empty():
		_fail("the mid-build Depot art escaped its footprint: %s" % mid_art_error)
		return
	var mid_model_error := SmokeHelpers.building_model_error(site_view, "Depot", false)
	if not mid_model_error.is_empty():
		_fail("the mid-build Depot view broke the unfinished-sprite contract: %s" % mid_model_error)
		return
	var expected_seat := _view_art_top_local(site_view)
	if expected_seat == Vector3.INF:
		_fail("the mid-build Depot probe found no rendered art top to seat its bar stack")
		return
	var mid_seat_error := _unfinished_bar_seat_error(site_view, expected_seat, "Depot")
	if not mid_seat_error.is_empty():
		_fail("the mid-build Depot bar stack broke the camera-up seat contract: %s" % mid_seat_error)
		return
	# Transparent in both layers: the unmasked site quad still hits, while the
	# alpha-aware picker and outer hit reject it.
	var transparent_in_both := Vector2.INF
	if mid_depot_mask != null and mid_site_mask != null:
		var both_size := mid_depot_mask.get_size()
		var both_site_size := mid_site_mask.get_size()
		for row in range(maxi(high_cut + 2, 0), int(both_size.y), 2):
			for col in range(0, int(both_size.x), 2):
				if col >= int(both_site_size.x) or row >= int(both_site_size.y):
					continue
				var both_point := Vector2i(col, row)
				if not mid_depot_mask.get_bitv(both_point) and not mid_site_mask.get_bitv(both_point):
					transparent_in_both = Vector2(col, row) + Vector2(0.5, 0.5)
					break
			if transparent_in_both != Vector2.INF:
				break
	if transparent_in_both == Vector2.INF:
		_fail("no texel is transparent in both the Depot and construction-site masks")
		return
	var both_ray: Array = ray_for_pixel.call(site_sprite, transparent_in_both)
	var both_inverse := site_sprite.global_transform.affine_inverse()
	var both_quad_hit: Variant = site_sprite.generate_triangle_mesh().intersect_ray(
			both_inverse * both_ray[0], (both_inverse.basis * both_ray[1]).normalized())
	if both_quad_hit.is_empty():
		_fail("the transparent-in-both-layers probe ray missed the unmasked site quad")
		return
	if float(swap_controller.call("_model_ray_hit_depth", site_model,
			both_ray[0], both_ray[1])) >= 0.0:
		_fail("mid-build picking counted a texel transparent in both site and Depot layers")
		return
	var both_outer_hit: Dictionary = swap_controller.call("_building_hit_at", both_ray[2], 0)
	if both_outer_hit.get("view") != null and not is_inf(float(both_outer_hit.get("depth", INF))):
		_fail("outer _building_hit_at hit a texel transparent in both layers: %s" % str(both_outer_hit))
		return
	if SmokeHelpers.capture_enabled():
		# Checkpoint B early render risk check: one opt-in 1280x720 still of
		# the staged Depot reveal itself at 0.65, framed close-up (the 2x2
		# footprint is ~180 px tall) with its full silhouette clear of fog,
		# HUD and viewport edges. Headless runs skip this block entirely.
		var capture_saved_position := camera.position
		var capture_saved_size := camera.size
		var capture_saved_transform := camera.global_transform
		camera.size = 8.0
		var capture_center_screen := viewport_size * 0.5
		var capture_origin := camera.project_ray_origin(capture_center_screen)
		var capture_direction := camera.project_ray_normal(capture_center_screen)
		if capture_direction.y >= -0.0001:
			_fail("the Depot capture camera ray never reaches the ground")
			site_view.free()
			return
		var capture_ground := capture_origin + capture_direction * (-capture_origin.y / capture_direction.y)
		var probe_center_ground := Vector3(
				float(depot_anchor.x) + depot_width * 0.5,
				0.0,
				float(depot_anchor.y) + depot_depth * 0.5)
		camera.position.x += probe_center_ground.x - capture_ground.x
		camera.position.z += probe_center_ground.z - capture_ground.z
		camera.reset_physics_interpolation()
		if not await _wait_until(func():
				return camera.get_global_transform_interpolated().is_equal_approx(camera.global_transform),
				2.0, "the Depot capture camera never settled on its framed transform"):
			site_view.free()
			return
		var framed_rect := _projected_world_aabb(camera, _staged_view_bounds(site_view))
		var framed_bounds := Rect2(Vector2(8.0, 8.0), viewport_size - Vector2(16.0, 16.0))
		var framed_ok := framed_bounds.encloses(framed_rect) \
				and not depot_hud_rects.any(func(rect: Rect2) -> bool: return rect.intersects(framed_rect))
		if not framed_ok:
			camera.size = capture_saved_size
			camera.position = capture_saved_position
			camera.reset_physics_interpolation()
			_fail("the framed Depot capture silhouette %s is not fully on-screen and HUD-clear" % str(framed_rect))
			site_view.free()
			return
		var depot_capture := await SmokeHelpers.capture_frame(get_tree(), "construction-rise-depot-0.65")
		camera.size = capture_saved_size
		camera.position = capture_saved_position
		camera.reset_physics_interpolation()
		if not depot_capture.is_empty():
			_fail(depot_capture)
			site_view.free()
			return
		if not await _wait_until(func():
				return camera.get_global_transform_interpolated().is_equal_approx(capture_saved_transform),
				2.0, "the Depot capture did not restore the rendered camera framing"):
			site_view.free()
			return
	site_view.set_state(true, false, 1.0, false)
	var finished_model := site_view.get_node_or_null("Model") as Node3D
	var finished_error := SmokeHelpers.building_model_error(site_view, "Depot", true)
	if finished_model == null or finished_model == site_model or not finished_error.is_empty():
		_fail("a post-styling set_state did not swap the site sprite for the Depot sprite: %s" % finished_error)
		return
	if site_view.is_processing():
		_fail("a live Depot completion re-enabled _process")
		return
	var fading_site := site_view.get_node_or_null("FadingSite") as Node3D
	var fading_sprite: Sprite3D = null
	if fading_site != null:
		var fading_sprites := fading_site.find_children("*", "Sprite3D", true, false)
		if not fading_sprites.is_empty():
			fading_sprite = fading_sprites[0] as Sprite3D
	if fading_site == null or fading_site.get_parent() != site_view or fading_sprite == null \
			or fading_sprite.render_priority != -1 \
			or fading_sprite.texture == null \
			or not fading_sprite.texture.resource_path.ends_with("painted/construction_site.png"):
		_fail("a live Depot completion did not spawn the fading sibling site sprite")
		return
	var finished_sprite: Sprite3D = finished_model.find_children("*", "Sprite3D", true, false)[0]
	var finished_pick_error: String = sprite_pick_error.call(finished_sprite, "finished Depot")
	if not finished_pick_error.is_empty():
		_fail(finished_pick_error)
		return
	# Find a pixel that transitioned from site-transparent to finished Depot
	# opaque (both sprites share the 512x512 quad AABB, so Depot art lies
	# within the quad while differing in opaque coverage) and verify
	# _building_hit_at hits finished Depot art after the swap.
	var exposed_pixel := Vector2.INF
	var depot_mask: BitMap = view_script.alpha_mask(finished_sprite.texture)
	var site_mask: BitMap = view_script.alpha_mask(site_sprite.texture)
	if depot_mask != null and site_mask != null:
		var dsize := depot_mask.get_size()
		for row in range(0, int(dsize.y), 2):
			for col in range(0, int(dsize.x), 2):
				var p := Vector2i(col, row)
				if depot_mask.get_bitv(p) and not site_mask.get_bitv(p):
					exposed_pixel = Vector2(col, row) + Vector2(0.5, 0.5)
					break
			if exposed_pixel != Vector2.INF:
				break
	if exposed_pixel == Vector2.INF:
		_fail("no Depot opaque pixel differs from the construction-site sprite mask")
		return
	var exposed_ray: Array = ray_for_pixel.call(finished_sprite, exposed_pixel)
	var finished_outer_hit: Dictionary = swap_controller.call("_building_hit_at", exposed_ray[2], 0)
	if finished_outer_hit.get("view") != site_view or is_inf(float(finished_outer_hit.get("depth", INF))):
		_fail("outer _building_hit_at rejected newly exposed Depot art after Model swap: %s" % str(finished_outer_hit))
		return
	if not await _wait_until(func():
			return site_view.get_node_or_null("FadingSite") == null,
			3.0, "the Depot FadingSite never freed after its fade"):
		return
	if site_view.is_processing():
		_fail("the Depot completion fade re-enabled _process")
		return
	site_view.set_state(true, false, 1.0, false)
	if site_view.get_node("Model") != finished_model \
			or site_view.get_node_or_null("FadingSite") != null:
		_fail("the completion swap fired more than once or respawned FadingSite")
		return
	var twin_view := building_view_scene.instantiate() as Node3D
	twin_view.set_meta("building_kind", "Depot")
	add_child(twin_view)
	await get_tree().process_frame
	await get_tree().process_frame
	twin_view.set_state(true, true, 1.0, false)
	var twin_model := twin_view.get_node_or_null("Model") as Node3D
	if twin_model == null:
		_fail("the repeated same-kind view attached no model")
		return
	var twin_tint: Variant = twin_view.get_script().get("COLD_TINT")
	for node in twin_model.find_children("*", "SpriteBase3D", true, false):
		if (node as SpriteBase3D).modulate != (twin_tint as Color):
			_fail("a repeated same-kind view does not read the one shared cold tint")
			return
	twin_view.free()
	site_view.free()
	# HPA-1206 Checkpoint C staged probes: always-on damaged-site bar-stack
	# checks for the 2x2 Bunkhouse and 3x3 Barracks footprints plus the opt-in
	# eight-still staged construction captures. The 2x2 reuses the Depot
	# probe's verified visible unobstructed ground; the 3x3 scans its own.
	if not await _run_staged_construction_probe(building_view_scene, "Bunkhouse",
			depot_anchor, camera, viewport_size, depot_hud_rects):
		return
	var barracks_anchor := _staged_construction_anchor("Barracks", 3, 3,
			depot_anchor, depot_vis, depot_hud_rects, camera, viewport_size)
	if barracks_anchor.x < 0:
		_fail("no on-screen, visible, unobstructed 3x3 ground pair exists for the Barracks staged probe")
		return
	if not await _run_staged_construction_probe(building_view_scene, "Barracks",
			barracks_anchor, camera, viewport_size, depot_hud_rects):
		return
	# HPA-1108 painted Wall/Gate construction probe: unfinished sites show the
	# shared SiteSprite plus a shape-textured RiseSprite; a mid-rise
	# set_wall_shape swaps the sheet in place without replacing Model or
	# losing the rise clip; completion settles on the painted sprite and
	# cleans up its fading site.
	for structure_kind in ["Wall", "Gate"]:
		var structure_probe := building_view_scene.instantiate() as Node3D
		structure_probe.set_meta("building_kind", structure_kind)
		structure_probe.set_state(false, false, 0.35, false)
		add_child(structure_probe)
		var structure_site_model := structure_probe.get_node_or_null("Model") as Node3D
		for _frame in 4:
			if structure_site_model != null and not structure_probe.is_processing():
				break
			await get_tree().process_frame
			structure_site_model = structure_probe.get_node_or_null("Model") as Node3D
		var structure_site_error := SmokeHelpers.building_model_error(structure_probe, structure_kind, false)
		var structure_site: Sprite3D = null
		var structure_rise: Sprite3D = null
		if structure_site_model != null:
			structure_site = structure_site_model.get_node_or_null("SiteSprite") as Sprite3D
			structure_rise = structure_site_model.get_node_or_null("RiseSprite") as Sprite3D
		var horizontal_path := BuildingView.painted_texture_path(structure_kind, "horizontal")
		if structure_site_model == null or structure_probe.is_processing() \
				or not structure_site_error.is_empty() or structure_site == null \
				or structure_rise == null or not structure_rise.visible \
				or structure_rise.texture == null \
				or structure_rise.texture.resource_path != horizontal_path:
			_fail("%s unfinished view must show SiteSprite plus its horizontal RiseSprite: %s site=%s rise=%s rise_visible=%s path=%s processing=%s" % [
				structure_kind, structure_site_error, str(structure_site), str(structure_rise),
				str(structure_rise.visible) if structure_rise != null else "missing",
				structure_rise.texture.resource_path if structure_rise != null and structure_rise.texture != null else "missing",
				str(structure_probe.is_processing())])
			structure_probe.free()
			return
		structure_probe.call("set_wall_shape", "vertical")
		var structure_shape_error := SmokeHelpers.building_model_error(structure_probe, structure_kind, false)
		var vertical_path := BuildingView.painted_texture_path(structure_kind, "vertical")
		if structure_probe.get_node_or_null("Model") != structure_site_model \
				or str(structure_probe.get("wall_shape")) != "vertical" \
				or structure_rise.texture.resource_path != vertical_path \
				or not structure_rise.region_enabled \
				or not structure_rise.visible \
				or not structure_shape_error.is_empty():
			_fail("%s mid-rise set_wall_shape(vertical) did not swap the sheet in place: %s" % [
				structure_kind, structure_shape_error])
			structure_probe.free()
			return
		structure_probe.set_state(true, false, 1.0, false)
		var structure_finished_model := structure_probe.get_node_or_null("Model") as Node3D
		var structure_finished_error := SmokeHelpers.building_model_error(structure_probe, structure_kind, true)
		var finished_sprites: Array = []
		if structure_finished_model != null:
			finished_sprites = structure_finished_model.find_children("*", "Sprite3D", true, false)
		var structure_fading_site := structure_probe.get_node_or_null("FadingSite") as Node3D
		if structure_finished_model == null or structure_finished_model == structure_site_model \
				or structure_probe.is_processing() \
				or structure_finished_error != "" or finished_sprites.size() != 1 \
				or (finished_sprites[0] as Sprite3D).texture.resource_path != vertical_path \
				or structure_fading_site == null:
			_fail("%s completion must show its painted vertical sprite and spawn a fading site: %s" % [
				structure_kind, structure_finished_error])
			structure_probe.free()
			return
		if not await _wait_until(func():
				return structure_probe.get_node_or_null("FadingSite") == null,
				3.0, "%s FadingSite never freed after its fade" % structure_kind):
			structure_probe.free()
			return
		if structure_probe.get_node_or_null("Model") != structure_finished_model \
				or not SmokeHelpers.building_model_error(structure_probe, structure_kind, true).is_empty():
			_fail("%s fade cleanup disturbed the completed painted Model" % structure_kind)
			structure_probe.free()
			return
		structure_probe.free()
	# Finding 14 & 15: a BuildingView whose kind lands before its footprint
	# scale updates its holder counter-scale when the root transform changes,
	# and its painted quad pitch matches the live Camera3D pitch.
	var rescaled_view := building_view_scene.instantiate() as Node3D
	rescaled_view.set_meta("building_kind", "ResearchCenter")
	# On-screen beside the city — the lance probe's anchor scan already
	# proved this ground free, framed and HUD-clear — and explicitly
	# visible: _building_hit_at skips off-screen and invisible views, and
	# the bridge's fog-driven visibility pass never reaches standalone
	# probe views (the lance probe mirrors the explored case the same way).
	rescaled_view.position = Vector3(float(lance_anchor.x) + 1.0, 0.0, float(lance_anchor.y) + 1.0)
	add_child(rescaled_view)
	rescaled_view.visible = true
	await get_tree().process_frame
	rescaled_view.set_state(true, false, 1.0, false)
	# Let the painted sprite draw once at 1x1, then grow the footprint and
	# query bounds inside the stale window (the layout notification and
	# the sprite AABB both update in deferred flushes): the pre-resize
	# quad is a legitimate answer here, but it must never be persisted —
	# a cached stale silhouette would outlive the resize until the next
	# footprint change.
	await get_tree().process_frame
	# The post-redraw pick below lands on new art OUTSIDE this pre-resize
	# rectangle — the exact click a frozen stale silhouette cache drops at
	# _projected_art_rect before the alpha test ever runs.
	var pre_resize_rect: Rect2 = get_node("Main").call("_projected_art_rect",
			rescaled_view, rescaled_view.get_node("Model"))
	rescaled_view.scale = Vector3(4.0, 1.0, 4.0)
	var rescaled_model_probe := rescaled_view.get_node("Model") as Node3D
	get_node("Main").call("_view_art_bounds", rescaled_view, rescaled_model_probe)
	if not await _wait_until(func():
			return (get_node("Main").call("_view_art_bounds", rescaled_view, rescaled_model_probe) as AABB).size.y >= 2.0,
			5.0, "a pre-redraw bounds query froze the 1x1 sprite AABB in the Model cache"):
		rescaled_view.free()
		return
	# Querying _view_art_bounds on a freshly attached Sprite3D before its
	# first redraw must not permanently cache undersized bounds.
	var uncached_probe := building_view_scene.instantiate() as Node3D
	uncached_probe.set_meta("building_kind", "ResearchCenter")
	uncached_probe.scale = Vector3(4.0, 1.0, 4.0)
	uncached_probe.position = Vector3(12.0, 0.0, 12.0)
	add_child(uncached_probe)
	uncached_probe.set_state(true, false, 1.0, false)
	uncached_probe._process(0.0)
	var early_bounds: AABB = get_node("Main").call("_view_art_bounds", uncached_probe, uncached_probe.get_node("Model"))
	if not early_bounds.size.is_finite():
		_fail("early _view_art_bounds returned invalid bounds")
		uncached_probe.free()
		rescaled_view.free()
		return
	await get_tree().process_frame
	var settled_bounds: AABB = get_node("Main").call("_view_art_bounds", uncached_probe, uncached_probe.get_node("Model"))
	if settled_bounds.size.y < 2.0:
		_fail("early _view_art_bounds cached the 1x1 fallback over the 4x4 sprite: %s" % settled_bounds)
		uncached_probe.free()
		rescaled_view.free()
		return
	uncached_probe.free()
	var rescaled_error := SmokeHelpers.view_art_error(rescaled_view)
	if not rescaled_error.is_empty():
		_fail("building view did not recompute holder counter-scale on root transform change: %s" % rescaled_error)
		rescaled_view.free()
		return
	var rescaled_model := rescaled_view.get_node_or_null("Model") as Node3D
	var rescaled_sprites := rescaled_model.find_children("*", "SpriteBase3D", true, false) if rescaled_model != null else []
	if rescaled_sprites.is_empty():
		_fail("rescaled Research Center has no SpriteBase3D under Model")
		rescaled_view.free()
		return
	var rescaled_sprite := rescaled_sprites[0] as SpriteBase3D
	if not rescaled_sprite.global_basis.z.is_equal_approx(camera.global_basis.z):
		_fail("painted sprite pitch %s does not match Camera3D pitch %s" % [rescaled_sprite.global_basis.z, camera.global_basis.z])
		rescaled_view.free()
		return
	# The pick path itself must reach the post-redraw silhouette: scan the
	# new opaque art for a screen point OUTSIDE the pre-resize rectangle —
	# a stale frozen _view_art_bounds cache drops that click at
	# _projected_art_rect before _model_ray_hit_depth's alpha test runs.
	var rescaled_sprite3d := rescaled_sprite as Sprite3D
	var rescaled_mask: BitMap = null
	if rescaled_sprite3d != null:
		rescaled_mask = view_script.alpha_mask(rescaled_sprite3d.texture)
	var outside_pick := Vector2.INF
	if rescaled_mask != null:
		var rescaled_mask_size := rescaled_mask.get_size()
		for row in range(0, int(rescaled_mask_size.y), 8):
			for col in range(0, int(rescaled_mask_size.x), 8):
				if not rescaled_mask.get_bitv(Vector2i(col, row)):
					continue
				var candidate: Vector2 = camera.unproject_position(rescaled_sprite3d.global_transform *
						view_script.sprite_local_from_pixel(rescaled_sprite3d, Vector2(col, row) + Vector2(0.5, 0.5)))
				if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
						or pre_resize_rect.has_point(candidate):
					continue
				var rescaled_hit: Dictionary = get_node("Main").call("_building_hit_at", candidate, 0)
				if (rescaled_hit.get("view") as Node3D) == rescaled_view \
						and not is_inf(float(rescaled_hit.get("depth", INF))):
					outside_pick = candidate
					break
			if outside_pick != Vector2.INF:
				break
	if outside_pick == Vector2.INF:
		_fail("no post-redraw pick on new art outside the pre-resize rect returned the rescaled view")
		rescaled_view.free()
		return
	rescaled_view.free()
	# Same editor-binary gate as the painted import source check above: an
	# export compiles building_view.gd to .gdc inside the PCK, so a
	# source-text poll is meaningless there — and an unreadable file must
	# fail, never pass vacuously.
	if OS.has_feature("editor"):
		var view_source := FileAccess.get_file_as_string("res://scripts/building_view.gd")
		if view_source.is_empty():
			_fail("building_view.gd source is unreadable under the editor binary")
			return
		if view_source.contains("GrusBridge"):
			_fail("building_view.gd reads the bridge — state must arrive only via set_state pushes")
			return

	var size_before_zoom := camera.size
	_mouse_click(Vector2(640.0, 360.0), MOUSE_BUTTON_WHEEL_UP)
	await get_tree().process_frame
	if camera.size >= size_before_zoom:
		_fail("mouse wheel did not zoom the orthographic camera")
		return

	var camera_before_pan := Vector2(camera.position.x, camera.position.z)
	_mouse_drag(Vector2(640.0, 360.0), Vector2(680.0, 385.0), MOUSE_BUTTON_MIDDLE)
	await get_tree().process_frame
	var camera_after_pan := Vector2(camera.position.x, camera.position.z)
	if camera_after_pan.distance_to(camera_before_pan) <= 0.1:
		_fail("middle-drag did not pan the camera")
		return

	# HPA-1350 right-button gesture: a world press only arms a potential
	# drag, the release owns the short-click dispatch at the press point,
	# and a >= 6 px travel latches a pan that never selects or dispatches.
	# Every click point below is derived from the live frame (HUD rects and
	# the real pick paths), never a hard-coded world coordinate.
	var gesture_controller := get_node("Main")
	var gesture_camera_position := camera.position
	# Select the live worker through the real left-click path and pin it idle
	# with a real Stop: with an empty selection an accidental ground command
	# is silent (_issue_move returns before any feedback), so the
	# exact-threshold drag must prove selection, task and feedback all survive.
	_push_sync_mouse_click(camera.unproject_position(unit_one.global_position), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var drag_ids: Array = (gesture_controller.get("selected_ids") as Array).duplicate()
	var drag_unit_id := int(unit_one.get_meta("unit_id", -1))
	if drag_ids.size() != 1 or int(drag_ids[0]) != drag_unit_id:
		_fail("the gesture probe could not select worker 1: %s" % [drag_ids])
		return
	var drag_stop_revision := int(GrusBridge.command_feedback_revision())
	# push_input dispatches synchronously: a buffered tap plus frame waits
	# can let a fixed tick accept the Stop and the feedback mirror overwrite
	# the label before the read.
	var drag_stop_press := InputEventKey.new()
	drag_stop_press.keycode = KEY_E
	drag_stop_press.physical_keycode = KEY_E
	drag_stop_press.pressed = true
	get_tree().root.push_input(drag_stop_press)
	var drag_stop_release := InputEventKey.new()
	drag_stop_release.keycode = KEY_E
	drag_stop_release.physical_keycode = KEY_E
	drag_stop_release.pressed = false
	get_tree().root.push_input(drag_stop_release)
	if command_status.text != "Stop command queued":
		_fail("the gesture drag probe could not stop worker 1: %s" % command_status.text)
		return
	if not await _wait_until(func():
				return int(GrusBridge.command_feedback_revision()) > drag_stop_revision \
					and str(GrusBridge.command_feedback()).begins_with("Command accepted") \
					and str(GrusBridge.unit_task_snapshot(drag_unit_id).get("task", "")) == "Idle",
				10.0, "the gesture drag probe's stop never settled worker 1 idle"):
		return
	# Scan the drag point only now: the selection just raised the
	# SelectionPanel, so a pixel chosen before it appeared can sit under a
	# HUD rect at press time and never reach the world.
	var gesture_ground := _gesture_ground_point(viewport_size, gesture_controller)
	if gesture_ground == Vector2.INF:
		_fail("no clear ground point for the right-gesture probes")
		return
	# A 6 px right drag pans once and issues nothing: the selected worker's
	# task, selection, the feedback revision and the status sentinel must
	# all come through unchanged — asserted only after a drained tick, so a
	# queued leak cannot land its batch after the read.
	var drag_task: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
	var gesture_revision := int(GrusBridge.command_feedback_revision())
	var gesture_camera := Vector2(camera.position.x, camera.position.z)
	if not await _await_status_mirror(gesture_controller, "the 6 px right drag probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	# The exact-threshold drag must route press→motion→release in order, so
	# it uses the synchronous push primitives: parse_input_event defers
	# motion events past the release (accumulated-input ordering), which a
	# stateful gesture cannot survive.
	# The drain baseline anchors here, with no await between it and the
	# pushes: the mirror wait above can span several fixed steps at low
	# frame rates, and an earlier baseline could drain before any tick
	# processed the gesture under test.
	var drag_tick0 := int(GrusBridge.sim_tick())
	_push_right_press(gesture_ground)
	_push_right_motion(gesture_ground, gesture_ground + Vector2(6.0, 0.0))
	_push_right_release(gesture_ground + Vector2(6.0, 0.0))
	await get_tree().process_frame
	var gesture_panned := Vector2(camera.position.x, camera.position.z)
	if gesture_panned.distance_to(gesture_camera) <= 0.3:
		_fail("a 6 px right drag did not pan the camera: %s vs %s" % [gesture_camera, gesture_panned])
		return
	if not await _wait_sim_drain(drag_tick0, "the 6 px right drag probe's sim never drained past the release"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != gesture_revision \
			or GrusBridge.unit_task_snapshot(drag_unit_id).hash() != drag_task.hash() \
			or (gesture_controller.get("selected_ids") as Array) != drag_ids:
		_fail("a 6 px right drag leaked a command, a task change or a selection change: %s" % command_status.text)
		return

	# The short-click dispatch: the worker above is still selected, and the
	# press/release pair must project to different walkable cells — a
	# dispatch aimed at the release would then land on another valid cell,
	# so the task's move goal tells origin targeting and one dispatch apart
	# from any second command inside the same drained batch (a +1 revision
	# alone cannot, the bridge publishes only the latest batch feedback).
	var short_click := _gesture_ground_point(viewport_size, gesture_controller, Vector2(5.0, 0.0), true)
	if short_click == Vector2.INF:
		_fail("no clear ground pair across a cell boundary for the right short-click probe")
		return
	var short_revision := int(GrusBridge.command_feedback_revision())
	if not await _await_status_mirror(gesture_controller, "the 5 px short-click probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	# Same no-await baseline as the 6 px probe above: the mirror wait must
	# not skew the drain window ahead of the press it guards.
	var short_tick0 := int(GrusBridge.sim_tick())
	_push_right_press(short_click)
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != short_revision \
			or gesture_controller.get("_right_pressed") != true:
		_fail("the world right press dispatched a command or failed to arm the gesture: %s" % command_status.text)
		return
	# The press must not queue anything either: only a drained tick makes
	# that provable, because a queued leak publishes its feedback batch at
	# the start of the next fixed step.
	if not await _wait_sim_drain(short_tick0, "the 5 px short-click probe's sim never drained past the press"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != short_revision:
		_fail("the world right press dispatched a command that survived a drained tick: %s" % command_status.text)
		return
	_push_right_motion(short_click, short_click + Vector2(5.0, 0.0))
	if gesture_controller.get("_right_drag_latched") == true:
		_fail("a 5 px travel latched the right gesture below the 6 px threshold")
		return
	_push_right_release(short_click + Vector2(5.0, 0.0))
	if command_status.text != "Move command queued":
		_fail("the 5 px right short-click did not dispatch one move on release: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(short_revision), 10.0,
			"the 5 px short-click move was not accepted by the sim"):
		return
	if int(GrusBridge.command_feedback_revision()) != short_revision + 1:
		_fail("the 5 px short-click settled more than one feedback batch: %d -> %d" % [
			short_revision, int(GrusBridge.command_feedback_revision())])
		return
	var short_ground: Vector2 = gesture_controller.call("_ground_target", short_click)
	var short_release_ground: Vector2 = gesture_controller.call("_ground_target", short_click + Vector2(5.0, 0.0))
	var short_task: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
	if int(short_task.get("move_goal_x", -1)) != floori(short_ground.x) \
			or int(short_task.get("move_goal_y", -1)) != floori(short_ground.y) \
			or (int(short_task.get("move_goal_x", -1)) == floori(short_release_ground.x) \
				and int(short_task.get("move_goal_y", -1)) == floori(short_release_ground.y)):
		_fail("the short-click move did not target the press cell exactly once: task=%s press=%s release=%s" % [
			str(short_task), str(short_ground), str(short_release_ground)])
		return

	# A key-pan or zoom while the right button is held must not retarget the
	# click: the release reuses the ground point and picks resolved at press.
	var pan_click := _gesture_ground_point(viewport_size, gesture_controller)
	if pan_click == Vector2.INF:
		_fail("no clear ground point for the panned right-click probe")
		return
	var press_ground = gesture_controller.call("_ground_target", pan_click)
	if press_ground == null:
		_fail("the panned right-click probe's press point has no ground target")
		return
	var pan_revision := int(GrusBridge.command_feedback_revision())
	if not await _await_status_mirror(gesture_controller, "the panned right-click probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	var pan_home := camera.position
	_push_right_press(pan_click)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the panned right-click probe's press never acquired the gesture")
		return
	var key_pan_moved: Vector2 = await _held_pan_displacement([KEY_D], 4)
	if key_pan_moved.x <= 0.5:
		_fail("holding D during the right press did not pan the camera far enough: %s" % [key_pan_moved])
		return
	var release_ground = gesture_controller.call("_ground_target", pan_click)
	if release_ground == null:
		_fail("the panned right-click probe's release frame has no ground target")
		return
	var pan_press_cell := Vector2i(floori(press_ground.x), floori(press_ground.y))
	var pan_release_cell := Vector2i(floori(release_ground.x), floori(release_ground.y))
	if pan_press_cell == pan_release_cell:
		_fail("the panned right-click probe never separated its press and release cells: %s" % [pan_press_cell])
		return
	_push_right_release(pan_click)
	if command_status.text != "Move command queued":
		_fail("the panned right-click did not dispatch one move on release: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(pan_revision), 10.0,
			"the panned right-click move was not accepted by the sim"):
		return
	camera.position = pan_home
	camera.reset_physics_interpolation()
	await get_tree().process_frame
	# The press-target move can finish before a single late snapshot reads
	# it: poll the task until either the live MoveOrder names the press
	# cell or the completed march stands inside it. goal == press_cell can
	# only come from this click's press-time pick — press and release cells
	# were proven distinct above — and a finished worker must be standing
	# IN the press cell: a radius around its center can overlap the adjacent
	# release cell and let a release-targeted move pass.
	var pan_task_box := {"task": {}}
	var pan_ok := await _wait_until(func():
			pan_task_box["task"] = GrusBridge.unit_task_snapshot(drag_unit_id)
			var pan_task: Dictionary = pan_task_box["task"]
			var gx := int(pan_task.get("move_goal_x", -1))
			var gy := int(pan_task.get("move_goal_y", -1))
			if gx == pan_press_cell.x and gy == pan_press_cell.y:
				return true
			if gx < 0:
				return Vector2i(
						int(floorf(float(pan_task.get("pos_x", 0.0)))),
						int(floorf(float(pan_task.get("pos_y", 0.0))))) == pan_press_cell
			return false,
			15.0, "the panned right-click's press-time move never reached the worker task",
			func(): return "task=%s press=%s release=%s" % [str(pan_task_box["task"]), str(pan_press_cell), str(pan_release_cell)])
	if not pan_ok:
		return

	# HPA-1350 worker no-order legs: with worker 1 selected and marching, the
	# physical A/S keys pan and must never arm or dispatch — the orders live
	# on Q/E now. The sim slows to 0.25x for the window so the march is
	# still live across both holds (the camera pan itself is process-driven,
	# so sim speed only paces the march and the drain); every hold releases
	# its key before the asserts; each leg proves the march live first —
	# goal set, authoritative position advancing across two sim ticks, safely
	# short of the goal, else a fresh long move through the real right-click
	# path — and every no-order assert waits for two sim ticks past the
	# release so a queued leak cannot land its batch after the read. Every
	# verdict restores the captured entry camera and entry speed before
	# reporting: _fail quits without touching either.
	var wasd_entry_speed := Engine.time_scale
	var wasd_camera: Vector3 = camera.position
	var wasd_fail := func(message: String) -> void:
		camera.position = wasd_camera
		camera.reset_physics_interpolation()
		GrusBridge.set_sim_speed(wasd_entry_speed)
		_fail(message)
	if not GrusBridge.set_sim_speed(0.25):
		wasd_fail.call("failed to slow the sim for the A/S no-order probes")
		return
	for leg in [[KEY_A, "x", -1.0], [KEY_S, "z", 1.0]]:
		# Liveness: the goal must be set, the position must advance across two
		# sim ticks and the worker must stay well short of the goal — a
		# finished or nearly finished march would let a no-op key pass on an
		# already cleared goal, so it gets a fresh long move instead.
		var wasd_sample0: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
		var liveness_tick0 := int(GrusBridge.sim_tick())
		if not await _wait_sim_ticks(liveness_tick0, 2, 10.0):
			wasd_fail.call("the A/S no-order probes' sim never drained past the liveness sample (waited 10s)")
			return
		var wasd_task: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
		var wasd_goal := Vector2i(
			int(wasd_task.get("move_goal_x", -1)), int(wasd_task.get("move_goal_y", -1)))
		var wasd_pos := Vector2(
			float(wasd_task.get("pos_x", 0.0)), float(wasd_task.get("pos_y", 0.0)))
		var wasd_goal_center := Vector2(float(wasd_goal.x) + 0.5, float(wasd_goal.y) + 0.5)
		var march_live := wasd_goal.x >= 0 \
				and wasd_goal_center.distance_to(wasd_pos) > 3.0 \
				and wasd_pos != Vector2(
					float(wasd_sample0.get("pos_x", 0.0)), float(wasd_sample0.get("pos_y", 0.0)))
		if not march_live:
			wasd_task = await _fresh_march_snapshot(drag_unit_id, viewport_size)
			if wasd_task.is_empty():
				wasd_fail.call("the A/S no-order probes could not re-establish a live worker march")
				return
		# Whatever snapshot the leg proceeds with — fresh or not — must itself
		# prove the live march: goal set and well short of the goal cell.
		var held_goal := Vector2i(
			int(wasd_task.get("move_goal_x", -1)), int(wasd_task.get("move_goal_y", -1)))
		if held_goal.x < 0 \
				or Vector2(float(held_goal.x) + 0.5, float(held_goal.y) + 0.5).distance_to(
						Vector2(float(wasd_task.get("pos_x", 0.0)), float(wasd_task.get("pos_y", 0.0)))) <= 3.0:
			wasd_fail.call("the A/S no-order probes proceeded without a live march goal: %s" % [wasd_task])
			return
		# The two settles let the interpolated unit-view transforms and the
		# camera settle after the preceding pan before the next real click
		# is projected; the sentinel is guarded separately by the mirror
		# wait below.
		await get_tree().process_frame
		await get_tree().process_frame
		var wasd_revision := int(GrusBridge.command_feedback_revision())
		if not await _await_status_mirror(gesture_controller, "the A/S no-order probes' status mirror never settled"):
			return
		command_status.text = "<no command issued>"
		var wasd_moved: Vector2 = await _held_pan_displacement([leg[0]], 4)
		var wasd_axis: float = wasd_moved.x if leg[1] == "x" else wasd_moved.y
		if wasd_axis * float(leg[2]) <= 0.0:
			wasd_fail.call("holding physical %s while Playing did not pan the camera: %s" % [str(leg[0]), wasd_moved])
			return
		# The drain baseline anchors AFTER the release: a baseline taken
		# before the hold cannot prove the hold's own leak drained.
		var wasd_tick0 := int(GrusBridge.sim_tick())
		if not await _wait_sim_ticks(wasd_tick0, 2, 10.0):
			wasd_fail.call("the A/S no-order probe's sim never drained past the release (waited 10s)")
			return
		var wasd_now: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
		var wasd_task_plain: Dictionary = wasd_task.duplicate()
		wasd_task_plain.erase("pos_x")
		wasd_task_plain.erase("pos_y")
		var wasd_now_plain: Dictionary = wasd_now.duplicate()
		wasd_now_plain.erase("pos_x")
		wasd_now_plain.erase("pos_y")
		if command_status.text != "<no command issued>" \
				or int(GrusBridge.command_feedback_revision()) != wasd_revision \
				or str(gesture_controller.get("_armed_order")) != "" \
				or int(wasd_now.get("move_goal_x", -1)) < 0 \
				or int(wasd_now.get("move_goal_x", -1)) != int(wasd_task.get("move_goal_x", -1)) \
				or int(wasd_now.get("move_goal_y", -1)) != int(wasd_task.get("move_goal_y", -1)) \
				or wasd_now_plain != wasd_task_plain:
			wasd_fail.call("a held A/S key panned but also dispatched or disturbed worker 1: status=%s armed=%s task=%s -> %s" % [
				command_status.text, str(gesture_controller.get("_armed_order")),
				str(wasd_task), str(wasd_now)])
			return
		camera.position = wasd_camera
		camera.reset_physics_interpolation()
		await get_tree().process_frame
	camera.position = wasd_camera
	camera.reset_physics_interpolation()
	if not GrusBridge.set_sim_speed(wasd_entry_speed):
		_fail("failed to restore the sim speed after the A/S no-order probes")
		return

	# A drag that crosses the STOP HUD control and returns to its origin
	# stays latched: only the _input motion observation sees an excursion
	# the all-unhandled path misses, so the release dispatches nothing.
	var stop_button := get_node("Main/HUD/CommandPanel/OrderGrid/StopButton") as Button
	if stop_button == null or not stop_button.is_visible_in_tree():
		_fail("the STOP tile is missing for the right-gesture excursion probe")
		return
	var excursion_press := _gesture_ground_point(viewport_size, gesture_controller)
	if excursion_press == Vector2.INF:
		_fail("no clear ground point for the right-gesture excursion probe")
		return
	var excursion_apex := stop_button.get_global_rect().get_center()
	if excursion_press.distance_to(excursion_apex) < 20.0:
		_fail("the excursion press point sits inside the STOP tile's drag reach: %s" % str(excursion_press))
		return
	var excursion_revision := int(GrusBridge.command_feedback_revision())
	var excursion_camera := camera.position
	if not await _await_status_mirror(gesture_controller, "the right-gesture excursion probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(excursion_press)
	_push_right_motion(excursion_press, excursion_apex)
	_push_right_motion(excursion_apex, excursion_press)
	_push_right_release(excursion_press)
	var excursion_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(excursion_tick0, "the excursion probe's sim never drained past the drag"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != excursion_revision:
		_fail("a right drag crossing the STOP tile and back lost its latch and dispatched: %s" % command_status.text)
		return
	if not camera.position.is_equal_approx(excursion_camera):
		_fail("the out-and-back right drag left the camera displaced: %s vs %s" % [
			excursion_camera, camera.position])
		return

	# Godot 4.7.1 viewport routing: GUI mouse focus is chosen on press, so a
	# world press leaves no focus and the release reaches _unhandled_input
	# even over a STOP control. Behavioral proof: a short click pressed on
	# clear world ground and released over a visible STOP control must
	# dispatch exactly once, at the press position. The release pixel is
	# chosen so its own ground cell differs from the press cell (or is off
	# the map entirely): a second dispatch would then move the goal to the
	# release cell or settle a rejected verdict instead.
	var hud_stop_controls: Array[Control] = []
	for node in get_node("Main/HUD").find_children("*", "Control", true, false):
		var control := node as Control
		if control != null and control.is_visible_in_tree() \
				and control.mouse_filter == Control.MOUSE_FILTER_STOP:
			hud_stop_controls.append(control)
	var hud_press := Vector2.INF
	var hud_release := Vector2.INF
	var hud_press_cell := Vector2i(-1, -1)
	for control in hud_stop_controls:
		var control_rect := control.get_global_rect()
		for offset in [1.0, 2.0, 3.0, 4.0]:
			var edge_points: Array[Vector2] = []
			for px in range(int(control_rect.position.x) + 4, int(control_rect.end.x) - 4, 8):
				edge_points.append(Vector2(float(px), control_rect.end.y + offset))
				edge_points.append(Vector2(float(px), control_rect.position.y - offset))
			for py in range(int(control_rect.position.y) + 4, int(control_rect.end.y) - 4, 8):
				edge_points.append(Vector2(control_rect.position.x - offset, float(py)))
				edge_points.append(Vector2(control_rect.end.x + offset, float(py)))
			for edge_point in edge_points:
				if not _gesture_point_clear(viewport_size, gesture_controller, edge_point):
					continue
				var edge_cell := _gesture_ground_cell(gesture_controller, edge_point)
				if edge_cell.x < 0:
					continue
				var edge_release := Vector2(
						clampf(edge_point.x, control_rect.position.x + 1.0, control_rect.end.x - 1.0),
						clampf(edge_point.y, control_rect.position.y + 1.0, control_rect.end.y - 1.0))
				var release_cell := _gesture_ground_cell(gesture_controller, edge_release)
				if release_cell.x >= 0 and release_cell == edge_cell:
					continue
				hud_press = edge_point
				hud_release = edge_release
				hud_press_cell = edge_cell
				break
			if hud_press != Vector2.INF:
				break
		if hud_press != Vector2.INF:
			break
	if hud_press == Vector2.INF:
		_fail("no STOP HUD control within 6 px of a clean world pixel for the HUD-release routing probe")
		return
	# The two settles let the interpolated unit-view transforms and the
	# camera settle after the preceding pan before the re-selection click
	# is projected — the pick hits the rendered view, which can lag the
	# authoritative position the projection reads. The sentinel is guarded
	# separately by the mirror wait below.
	await get_tree().process_frame
	await get_tree().process_frame
	var hud_select_point := camera.unproject_position(unit_one.global_position)
	_push_sync_mouse_click(hud_select_point, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var hud_ids: Array = (gesture_controller.get("selected_ids") as Array).duplicate()
	if hud_ids.size() != 1 or int(hud_ids[0]) != drag_unit_id:
		_fail("the HUD-release probe could not select worker 1: %s" % [hud_ids])
		return
	var hud_revision := int(GrusBridge.command_feedback_revision())
	if not await _await_status_mirror(gesture_controller, "the HUD-release probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	var hud_tick0 := int(GrusBridge.sim_tick())
	_push_right_press(hud_press)
	if gesture_controller.get("_right_pressed") != true \
			or command_status.text != "<no command issued>":
		_fail("the HUD-release probe's world press dispatched a command or did not acquire the gesture: %s" % command_status.text)
		return
	# The press must not dispatch either: assert only after a drained tick
	# so a queued leak cannot slip between the pushes and the read.
	if not await _wait_sim_drain(hud_tick0, "the HUD-release probe's sim never drained past the press"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != hud_revision:
		_fail("the HUD-release probe's world press dispatched a command that survived a drained tick: %s" % command_status.text)
		return
	_push_right_release(hud_release)
	if command_status.text != "Move command queued":
		_fail("the world-press release over the STOP control did not dispatch at the origin: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(hud_revision), 10.0,
			"the HUD-release move was not accepted by the sim"):
		return
	if int(GrusBridge.command_feedback_revision()) != hud_revision + 1:
		_fail("the HUD-release release settled more than one feedback batch: %d -> %d" % [
			hud_revision, int(GrusBridge.command_feedback_revision())])
		return
	var hud_task: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
	if int(hud_task.get("move_goal_x", -1)) != hud_press_cell.x \
			or int(hud_task.get("move_goal_y", -1)) != hud_press_cell.y:
		_fail("the HUD-release dispatch did not target the press cell exactly once: task=%s press_cell=%s" % [
			str(hud_task), str(hud_press_cell)])
		return

	# A right-drag pan clamps at the map edge instead of leaving the view off
	# the battlefield until the next key/edge pan snaps it back.
	var clamp_home := camera.position
	_push_right_press(gesture_ground)
	_push_right_motion(gesture_ground, gesture_ground + Vector2(3000.0, 0.0))
	await get_tree().process_frame
	if camera.position.is_equal_approx(clamp_home):
		_fail("the right-drag clamp probe never moved the camera")
		return
	var clamped_edge_camera := camera.position
	# Isolate the next motion from the first clamped step: process_frame can
	# resume before the controller clears this flag in its own _process.
	await get_tree().process_frame
	_push_right_motion(gesture_ground + Vector2(3000.0, 0.0), gesture_ground + Vector2(3100.0, 0.0))
	if not camera.position.is_equal_approx(clamped_edge_camera) \
			or bool(gesture_controller.get("_camera_drag_moved")):
		_fail("a fully clamped right-drag motion still flagged camera movement: %s vs %s" % [
			camera.position, clamped_edge_camera])
		return
	var clamped_center = gesture_controller.call("_ground_target", viewport_size * 0.5)
	var clamped_dims := SmokeHelpers.map_dims()
	_push_right_release(gesture_ground + Vector2(3100.0, 0.0))
	if clamped_center == null \
			or clamped_center.x < 0.0 or clamped_center.x > float(clamped_dims.x) \
			or clamped_center.y < 0.0 or clamped_center.y > float(clamped_dims.y):
		_fail("a right drag panned the viewport center off the map: %s" % [clamped_center])
		return
	camera.position = clamp_home
	camera.reset_physics_interpolation()
	await get_tree().process_frame

	# An armed attack-move survives a right drag and is consumed only by
	# the next short click. The worker is pinned idle first so the
	# settled verdict can prove no second dispatch leaked a move order: a
	# same-batch plain move after the armed dispatch would leave the task
	# Idle with move_goal -1 only when nothing leaked.
	var armed_stop_revision := int(GrusBridge.command_feedback_revision())
	# Synchronous push like the script's other E probe: buffered taps plus
	# frame waits can let a fixed tick accept the Stop and the feedback
	# mirror overwrite the label before the read.
	var armed_stop_press := InputEventKey.new()
	armed_stop_press.keycode = KEY_E
	armed_stop_press.physical_keycode = KEY_E
	armed_stop_press.pressed = true
	get_tree().root.push_input(armed_stop_press)
	var armed_stop_release := InputEventKey.new()
	armed_stop_release.keycode = KEY_E
	armed_stop_release.physical_keycode = KEY_E
	armed_stop_release.pressed = false
	get_tree().root.push_input(armed_stop_release)
	if command_status.text != "Stop command queued":
		_fail("the armed-order probe could not stop worker 1: %s" % command_status.text)
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > armed_stop_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted") \
				and str(GrusBridge.unit_task_snapshot(drag_unit_id).get("task", "")) == "Idle" \
				and int(GrusBridge.unit_task_snapshot(drag_unit_id).get("move_goal_x", -1)) == -1 \
				and int(GrusBridge.unit_task_snapshot(drag_unit_id).get("move_goal_y", -1)) == -1,
			10.0, "the armed-order probe's stop never settled worker 1 idle"):
		return
	# Let _process consume the stop's feedback label before Q rewrites it:
	# a pending status-label refresh must never land after the armed hint.
	await get_tree().process_frame
	# Non-QWERTY proof: a logical Q produced at the physical A position (the
	# AZERTY conflict from the review) must not arm attack-move; the order key
	# is the physical Q position, the same key space WASD panning uses.
	var logical_q_press := InputEventKey.new()
	logical_q_press.keycode = KEY_Q
	logical_q_press.physical_keycode = KEY_A
	logical_q_press.pressed = true
	get_tree().root.push_input(logical_q_press)
	var logical_q_release := InputEventKey.new()
	logical_q_release.keycode = KEY_Q
	logical_q_release.physical_keycode = KEY_A
	logical_q_release.pressed = false
	get_tree().root.push_input(logical_q_release)
	if str(gesture_controller.get("_armed_order")) != "":
		_fail("logical Q at the physical A position armed attack-move: %s" % [
			str(gesture_controller.get("_armed_order"))])
		return
	_key_tap(KEY_Q)
	# Two process frames again: the buffered Q flushes at the start of the
	# next iteration before the arm is readable.
	await get_tree().process_frame
	await get_tree().process_frame
	if str(gesture_controller.get("_armed_order")) != "attack_move":
		_fail("the gesture probe could not arm attack-move with Q: %s" % [
			str(gesture_controller.get("_armed_order"))])
		return
	var armed_press := _gesture_ground_point(viewport_size, gesture_controller)
	if armed_press == Vector2.INF:
		_fail("no clear ground point for the armed right-drag probe")
		return
	var armed_revision := int(GrusBridge.command_feedback_revision())
	_push_right_press(armed_press)
	_push_right_motion(armed_press, armed_press + Vector2(10.0, 0.0))
	_push_right_release(armed_press + Vector2(10.0, 0.0))
	await get_tree().process_frame
	if str(gesture_controller.get("_armed_order")) != "attack_move" \
			or command_status.text != "Attack-move: right-click a ground target":
		_fail("an armed attack-move did not survive a latched right drag: order=%s status=%s" % [
			str(gesture_controller.get("_armed_order")), command_status.text])
		return
	# The drag panned the view, so the consuming short click re-derives its
	# ground target from the live frame before dispatching.
	var armed_click := _gesture_ground_point(viewport_size, gesture_controller)
	if armed_click == Vector2.INF:
		_fail("no clear ground point for the post-drag armed short click")
		return
	SmokeHelpers.push_mouse_click(get_tree(), armed_click, MOUSE_BUTTON_RIGHT)
	if str(gesture_controller.get("_armed_order")) != "" \
			or command_status.text != "Attack-move queued":
		_fail("the short click after the drag did not consume the armed order: order=%s status=%s" % [
			str(gesture_controller.get("_armed_order")), command_status.text])
		return
	# The queue is the controller contract; an all-Worker attack-move
	# settles as the sim's authoritative non-combatant rejection, and that
	# verdict must land as exactly one feedback batch before the next probe
	# baselines its own revision.
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) == armed_revision + 1,
			10.0, "the post-drag armed attack-move never settled a sim verdict",
			func(): return str(GrusBridge.command_feedback())):
		return
	if not str(GrusBridge.command_feedback()).contains("that unit can't fight"):
		_fail("the post-drag armed attack-move settled an unexpected verdict: %s" % GrusBridge.command_feedback())
		return
	var armed_task: Dictionary = GrusBridge.unit_task_snapshot(drag_unit_id)
	if str(armed_task.get("task", "")) != "Idle" \
			or int(armed_task.get("move_goal_x", -1)) != -1 \
			or int(armed_task.get("move_goal_y", -1)) != -1:
		_fail("the armed short click leaked a second dispatch's move order: task=%s" % str(armed_task))
		return

	# One motion without the right mask cancels the active gesture: a lost
	# release can never turn a later release into a dispatch or a pan.
	var lost_press := _gesture_ground_point(viewport_size, gesture_controller)
	if lost_press == Vector2.INF:
		_fail("no clear ground point for the lost-mask right-gesture probe")
		return
	var lost_revision := int(GrusBridge.command_feedback_revision())
	var lost_camera := camera.position
	if not await _await_status_mirror(gesture_controller, "the lost-mask probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(lost_press)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the lost-mask probe's press never acquired the right gesture")
		return
	_push_right_motion(lost_press, lost_press + Vector2(8.0, 0.0), false)
	if gesture_controller.get("_right_pressed") == true:
		_fail("a motion without the right mask kept the gesture alive")
		return
	if not camera.position.is_equal_approx(lost_camera):
		_fail("the missing-mask motion panned the cleared gesture's camera")
		return
	_push_right_release(lost_press)
	var lost_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(lost_tick0, "the lost-mask probe's sim never drained past the release"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != lost_revision:
		_fail("a release after a missing-mask motion dispatched a command: %s" % command_status.text)
		return

	# An active build placement survives a right drag (ghost follows the
	# panned view, no spend, no generation bump) and a short right click
	# still cancels it without closing the Defense submenu.
	var gesture_turret_tile := get_node("Main/HUD/CommandPanel/BuildGrid/GunTurretButton") as Button
	if gesture_turret_tile == null:
		_fail("the GunTurret build tile is missing for the placement right-drag probe")
		return
	if not await _arm_defense(gesture_controller, gesture_turret_tile, "GunTurret"):
		return
	var placement_generation := int(gesture_controller.get("_placement_generation"))
	var placement_revision := int(GrusBridge.command_feedback_revision())
	var placement_press := _gesture_ground_point(viewport_size, gesture_controller, Vector2(5.0, 0.0), true)
	if placement_press == Vector2.INF:
		_fail("no clear ground point for the placement right-drag probe")
		return
	var ghost_box := gesture_controller.get("_preview_box") as Node3D
	var placement_food := int(GrusBridge.economy_snapshot().get("food", -1))
	var placement_scrap := int(GrusBridge.economy_snapshot().get("scrap", -1))
	var placement_coal := int(GrusBridge.economy_snapshot().get("coal", -1))
	var placement_crystals := int(GrusBridge.economy_snapshot().get("crystals", -1))
	_push_right_press(placement_press)
	# A sub-threshold move is not yet a drag: it keeps the ordinary motion
	# route, so the armed ghost follows the pointer across this cell boundary.
	var placement_small := placement_press + Vector2(5.0, 0.0)
	var ghost_before_small := ghost_box.position
	_push_right_motion(placement_press, placement_small)
	await get_tree().process_frame
	if ghost_box.position.is_equal_approx(ghost_before_small):
		_fail("a sub-threshold right-button move swallowed the armed placement ghost's pointer update")
		return
	var placement_parked := placement_press + Vector2(60.0, 0.0)
	_push_right_motion(placement_small, placement_parked)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(gesture_controller.get("_placement_kind")) != "GunTurret" \
			or int(gesture_controller.get("_placement_generation")) != placement_generation \
			or int(GrusBridge.command_feedback_revision()) != placement_revision \
			or ghost_box == null or not ghost_box.visible:
		_fail("a right drag canceled the armed placement or hid its ghost: kind=%s ghost=%s" % [
			str(gesture_controller.get("_placement_kind")),
			str(ghost_box != null and ghost_box.visible)])
		return
	# The controller refreshes the ghost from its own live pointer source
	# (get_viewport().get_mouse_position()), so the expectation reads that
	# same pointer: the ghost must be the panned projection at it, not a
	# stale pre-drag anchor. The pointer is fixed for both motions, so only
	# the camera can move the ghost between them.
	var ghost_pointer := get_viewport().get_mouse_position()
	var ghost_cell := _gesture_ground_cell(gesture_controller, ghost_pointer)
	if ghost_cell.x < 0:
		_fail("the ghost pointer left the map: %s" % [ghost_pointer])
		return
	var ghost_preview: Dictionary = GrusBridge.placement_preview("GunTurret", ghost_cell.x, ghost_cell.y)
	var ghost_expected := Vector3(
			float(ghost_preview.get("anchor_x", 0.0)) + float(ghost_preview.get("width", 1.0)) * 0.5,
			0.02,
			float(ghost_preview.get("anchor_y", 0.0)) + float(ghost_preview.get("height", 1.0)) * 0.5)
	if ghost_preview.is_empty() or not ghost_box.visible \
			or not ghost_box.position.is_equal_approx(ghost_expected):
		_fail("the placement ghost is not the panned projection at the live pointer: ghost=%s expected=%s" % [
			str(ghost_box.position), str(ghost_expected)])
		return
	var ghost_after_drag := ghost_box.position
	var placement_parked2 := placement_parked + Vector2(30.0, 0.0)
	_push_right_motion(placement_parked, placement_parked2)
	await get_tree().process_frame
	await get_tree().process_frame
	var ghost_cell2 := _gesture_ground_cell(gesture_controller, ghost_pointer)
	if ghost_cell2.x < 0:
		_fail("the ghost pointer left the map after the second pan: %s" % [ghost_pointer])
		return
	var ghost_preview2: Dictionary = GrusBridge.placement_preview("GunTurret", ghost_cell2.x, ghost_cell2.y)
	var ghost_expected2 := Vector3(
			float(ghost_preview2.get("anchor_x", 0.0)) + float(ghost_preview2.get("width", 1.0)) * 0.5,
			0.02,
			float(ghost_preview2.get("anchor_y", 0.0)) + float(ghost_preview2.get("height", 1.0)) * 0.5)
	if ghost_preview2.is_empty() or not ghost_box.visible \
			or not ghost_box.position.is_equal_approx(ghost_expected2) \
			or ghost_box.position.is_equal_approx(ghost_after_drag):
		_fail("the placement ghost did not follow the drag's panned view at the fixed pointer: ghost=%s expected=%s" % [
			str(ghost_box.position), str(ghost_expected2)])
		return
	var placement_release_tick0 := int(GrusBridge.sim_tick())
	_push_right_release(placement_parked2)
	if str(gesture_controller.get("_placement_kind")) != "GunTurret":
		_fail("the latched placement drag release canceled the mode")
		return
	# No-spend must hold past a drained tick: a placement queued on release
	# would be charged and publish its feedback batch within two sim ticks.
	if not await _wait_sim_drain(placement_release_tick0, "the placement release probe's sim never drained past the release"):
		return
	var placement_economy: Dictionary = GrusBridge.economy_snapshot()
	if int(placement_economy.get("food", -1)) != placement_food \
			or int(placement_economy.get("scrap", -1)) != placement_scrap \
			or int(placement_economy.get("coal", -1)) != placement_coal \
			or int(placement_economy.get("crystals", -1)) != placement_crystals \
			or int(GrusBridge.command_feedback_revision()) != placement_revision \
			or int(gesture_controller.get("_placement_generation")) != placement_generation \
			or ghost_box == null or not ghost_box.visible:
		_fail("the placement drag or its release spent resources or leaked feedback: %s" % [placement_economy])
		return
	# `_cancel_placement()` writes no status text, so the sentinel is the
	# discriminator: a second dispatch in the same batch would fall through
	# to a plain move and overwrite it with "Move command queued".
	if not await _await_status_mirror(gesture_controller, "the placement cancel probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	var placement_cancel_tick0 := int(GrusBridge.sim_tick())
	SmokeHelpers.push_mouse_click(get_tree(), placement_press, MOUSE_BUTTON_RIGHT)
	if str(gesture_controller.get("_placement_kind")) != "" \
			or str(gesture_controller.get("_menu")) != "defense" \
			or ghost_box.visible \
			or command_status.text != "<no command issued>":
		_fail("the short right click did not cancel the placement exactly once inside the Defense submenu: kind=%s menu=%s status=%s" % [
			str(gesture_controller.get("_placement_kind")), str(gesture_controller.get("_menu")), command_status.text])
		return
	if not await _wait_sim_drain(placement_cancel_tick0, "the placement cancel probe's sim never drained past the click"):
		return
	var cancel_economy: Dictionary = GrusBridge.economy_snapshot()
	if int(cancel_economy.get("food", -1)) != placement_food \
			or int(cancel_economy.get("scrap", -1)) != placement_scrap \
			or int(cancel_economy.get("coal", -1)) != placement_coal \
			or int(cancel_economy.get("crystals", -1)) != placement_crystals \
			or int(GrusBridge.command_feedback_revision()) != placement_revision \
			or str(gesture_controller.get("_menu")) != "defense":
		_fail("the placement cancel click leaked a dispatch after a drained tick: menu=%s economy=%s revision=%d" % [
			str(gesture_controller.get("_menu")), str(cancel_economy),
			int(GrusBridge.command_feedback_revision())])
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		(get_node("Main/HUD/CommandPanel/BackButton") as Button).get_global_rect().get_center(),
		MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(gesture_controller.get("_menu")) != "root":
		_fail("Back did not restore the root row after the placement cancel: %s" % [
			str(gesture_controller.get("_menu"))])
		return

	# Phase edges kill the gesture: a Playing press dies at the pause edge
	# (no masked pan, no release dispatch), while a Paused press may pan and
	# still dies at the resume edge before its release. The worker is pinned
	# idle first so its move goal is a stable -1 only a real dispatch could
	# change.
	var gesture_stop_revision := int(GrusBridge.command_feedback_revision())
	# Synchronous push like the script's other E probe: buffered taps plus
	# frame waits can let a fixed tick accept the Stop and the feedback
	# mirror overwrite the label before the read.
	var gesture_stop_press := InputEventKey.new()
	gesture_stop_press.keycode = KEY_E
	gesture_stop_press.physical_keycode = KEY_E
	gesture_stop_press.pressed = true
	get_tree().root.push_input(gesture_stop_press)
	var gesture_stop_release := InputEventKey.new()
	gesture_stop_release.keycode = KEY_E
	gesture_stop_release.physical_keycode = KEY_E
	gesture_stop_release.pressed = false
	get_tree().root.push_input(gesture_stop_release)
	if command_status.text != "Stop command queued":
		_fail("the gesture phase probe could not stop worker 1: %s" % command_status.text)
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > gesture_stop_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted") \
				and str(GrusBridge.unit_task_snapshot(int(unit_one.get_meta("unit_id", -1))).get("task", "")) == "Idle",
			10.0, "the gesture phase probe's stop never settled worker 1 idle"):
		return
	# Scan the shared phase-press point under the PAUSED HUD: the centered
	# Pause card exists only while paused, and this point is pressed again
	# in Paused below — a Playing-time scan can land under that card and be
	# eaten by the GUI before _unhandled_input. Paused rects are the
	# superset (the card is the only additive surface), so a Paused-clean
	# point is Playing-clean too. The bridge phase can read Paused a physics
	# step before the controller's _process refreshes the HUD, so wait until
	# the HUD itself shows the Pause card (session_label visible in tree)
	# plus one layout frame before scanning — otherwise the scan can still
	# pick a point under the not-yet-visible card.
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused",
			10.0, "Esc did not pause for the phase-press scan"):
		return
	var phase_hud := get_node("Main/HUD")
	if not await _wait_until(func():
			var paused_label := phase_hud.get("session_label") as Label
			return paused_label != null and paused_label.is_visible_in_tree(),
			10.0, "the HUD never showed the Pause card for the phase-press scan"):
		return
	await get_tree().process_frame
	var phase_press := _gesture_ground_point(viewport_size, gesture_controller)
	if phase_press == Vector2.INF:
		_fail("no clear ground point for the phase-edge gesture probes")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			10.0, "Esc did not resume after the phase-press scan"):
		return
	# Same edge race as below: consume the phase transition first.
	await get_tree().process_frame
	await get_tree().process_frame
	var phase_camera := camera.position
	var phase_revision := int(GrusBridge.command_feedback_revision())
	var phase_task: Dictionary = GrusBridge.unit_task_snapshot(int(unit_one.get_meta("unit_id", -1)))
	if not await _await_status_mirror(gesture_controller, "the phase-edge gesture probes' status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(phase_press)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the Playing world press did not acquire the phase-edge gesture")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused",
			10.0, "Esc did not pause for the gesture phase probe"):
		return
	if not await _wait_until(func():
			return str(gesture_controller.get("_session_phase")) == "Paused",
			10.0, "the controller never observed Paused before the right press"):
		return
	# The bridge snapshot can read the new phase a physics step before
	# _refresh_session consumes the edge (and process_frame fires before
	# _process), so two frames must pass before the gesture read.
	await get_tree().process_frame
	await get_tree().process_frame
	if gesture_controller.get("_right_pressed") == true:
		_fail("the Playing->Paused phase edge did not clear the active right gesture")
		return
	_push_right_motion(phase_press, phase_press + Vector2(12.0, 0.0))
	if not camera.position.is_equal_approx(phase_camera):
		_fail("a masked motion after the phase edge panned a dead gesture")
		return
	_push_right_release(phase_press + Vector2(12.0, 0.0))
	var pause_edge_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(pause_edge_tick0, "the pause-edge release probe's sim never drained past the release"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != phase_revision:
		_fail("the release after the pause edge dispatched a command: %s" % command_status.text)
		return
	var paused_camera := camera.position
	_push_right_press(phase_press)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the Paused press did not acquire the gesture")
		return
	var paused_scan: Dictionary = gesture_controller.get("_right_press_scan")
	if not paused_scan.is_empty():
		_fail("a Paused right press paid for gameplay picking it cannot use: %s" % [paused_scan])
		return
	_push_right_motion(phase_press, phase_press + Vector2(40.0, 0.0))
	if camera.position.is_equal_approx(paused_camera):
		_fail("a right drag in Paused did not pan the camera")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			10.0, "Esc did not resume for the gesture phase probe"):
		return
	# Same edge race as above: consume the phase transition first.
	await get_tree().process_frame
	await get_tree().process_frame
	if gesture_controller.get("_right_pressed") == true:
		_fail("the Paused->Playing resume edge did not clear the Paused-acquired gesture")
		return
	_push_right_release(phase_press + Vector2(40.0, 0.0))
	var resume_edge_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(resume_edge_tick0, "the resume-edge release probe's sim never drained past the release"):
		return
	var resumed_task: Dictionary = GrusBridge.unit_task_snapshot(int(unit_one.get_meta("unit_id", -1)))
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != phase_revision \
			or int(resumed_task.get("move_goal_x", -1)) != int(phase_task.get("move_goal_x", -1)) \
			or int(resumed_task.get("move_goal_y", -1)) != int(phase_task.get("move_goal_y", -1)):
		_fail("the Paused press became a Playing order across resume: status=%s revision=%d->%d task=%s->%s" % [
			command_status.text, phase_revision, int(GrusBridge.command_feedback_revision()),
			str(phase_task), str(resumed_task)])
		return
	# A click-eligible Paused press across the same real resume: no motion
	# ever latches or strays it, so the release at the original clear point
	# would dispatch an order unless the resume edge (or the release gate)
	# stops it — the 40 px probe above cannot prove that on its own.
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused",
			10.0, "Esc did not pause for the motion-free Paused gesture probe"):
		return
	if not await _wait_until(func():
			return str(gesture_controller.get("_session_phase")) == "Paused",
			10.0, "the controller never observed Paused before the right press"):
		return
	if not await _await_status_mirror(gesture_controller, "the motion-free Paused press probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(phase_press)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the motion-free Paused press did not acquire the gesture")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			10.0, "Esc did not resume for the motion-free Paused gesture probe"):
		return
	# Same edge race as above: consume the phase transition first.
	await get_tree().process_frame
	await get_tree().process_frame
	if gesture_controller.get("_right_pressed") == true:
		_fail("the resume edge did not clear the motion-free Paused gesture")
		return
	_push_right_release(phase_press)
	var resume_free_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(resume_free_tick0, "the motion-free resume release probe's sim never drained past the release"):
		return
	var resumed_free_task: Dictionary = GrusBridge.unit_task_snapshot(int(unit_one.get_meta("unit_id", -1)))
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != phase_revision \
			or int(resumed_free_task.get("move_goal_x", -1)) != int(phase_task.get("move_goal_x", -1)) \
			or int(resumed_free_task.get("move_goal_y", -1)) != int(phase_task.get("move_goal_y", -1)):
		_fail("the motion-free Paused press became a Playing order across resume: status=%s revision=%d->%d task=%s->%s" % [
			command_status.text, phase_revision, int(GrusBridge.command_feedback_revision()),
			str(phase_task), str(resumed_free_task)])
		return
	camera.position = gesture_camera_position
	camera.reset_physics_interpolation()
	await get_tree().process_frame

	# The select click projects the worker's live view position, and the
	# A/S no-order probes deliberately preserve its fresh long march: a
	# buffered click aimed at where the worker was lands where it is not.
	# Wait for the authoritative march to finish, then settle on RENDER
	# frames: the view transform syncs in _process, so three physics ticks
	# can land inside one rendered frame on a starved host and leave the
	# view a tick behind the authoritative stop, exactly where the click
	# misses. Require the authoritative position and the view position
	# unchanged across three process frames, click through the synchronous
	# path so pick and projection share a moment (the same primitive batch
	# staging uses for moving feet). Then fan the real click around the
	# projected centre (centre first, then the ±8/±16 px cardinals, 9 max):
	# on some hosts the preserved march endpoint / pick geometry puts the
	# single projected point off the worker mesh or behind a building/HUD
	# for depth arbitration. Each fan point is re-projected from the live
	# view position and cheaply re-checked for stillness (full 3-frame
	# re-settle only if the view moved), stopping at the first ring, all
	# inside the same one 10 s envelope clamped to the smoke deadline.
	var select_uid := int(unit_one.get_meta("unit_id", -1))
	if not await _wait_until(func():
			return int(GrusBridge.unit_task_snapshot(select_uid).get("move_goal_x", -1)) < 0,
			30.0, "worker 1's preserved march never finished before the select click"):
		return
	var select_settle_deadline := mini(Time.get_ticks_msec() + 10000, _smoke_deadline_msec)
	var stable_auth_pos := Vector2(INF, INF)
	var stable_view_pos := Vector3(INF, INF, INF)
	var stable_frames := 0
	while Time.get_ticks_msec() < select_settle_deadline and stable_frames < 3:
		await get_tree().process_frame
		var task: Dictionary = GrusBridge.unit_task_snapshot(select_uid)
		var auth_pos := Vector2(float(task.get("pos_x", 0.0)), float(task.get("pos_y", 0.0)))
		var view_pos := unit_one.global_position
		if int(task.get("move_goal_x", -1)) < 0 and auth_pos == stable_auth_pos \
				and view_pos == stable_view_pos:
			stable_frames += 1
		else:
			stable_frames = 0
		stable_auth_pos = auth_pos
		stable_view_pos = view_pos
	var select_clicked := false
	# Diagnostics for the failure message: the last attempt's data.
	var select_attempts := 0
	var select_last_offset := Vector2.ZERO
	var select_last_screen := Vector2.ZERO
	var select_last_auth_pos := stable_auth_pos
	var select_last_view_pos := stable_view_pos
	var select_last_selected_ids: Array = []
	var select_last_building_id := -1
	var select_offsets: Array[Vector2] = [
		Vector2.ZERO,
		Vector2(8.0, 0.0), Vector2(-8.0, 0.0), Vector2(0.0, 8.0), Vector2(0.0, -8.0),
		Vector2(16.0, 0.0), Vector2(-16.0, 0.0), Vector2(0.0, 16.0), Vector2(0.0, -16.0),
	]
	if stable_frames >= 3:
		for offset in select_offsets:
			if Time.get_ticks_msec() >= select_settle_deadline:
				break
			# Cheap stillness re-check: only a moved view (or a resumed
			# march) pays for a full 3-frame re-settle.
			await get_tree().process_frame
			var check_task: Dictionary = GrusBridge.unit_task_snapshot(select_uid)
			var check_auth_pos := Vector2(float(check_task.get("pos_x", 0.0)), float(check_task.get("pos_y", 0.0)))
			var check_view_pos := unit_one.global_position
			if int(check_task.get("move_goal_x", -1)) >= 0 \
					or check_auth_pos != stable_auth_pos or check_view_pos != stable_view_pos:
				var resettle_frames := 0
				var resettle_auth_pos := Vector2(INF, INF)
				var resettle_view_pos := Vector3(INF, INF, INF)
				while Time.get_ticks_msec() < select_settle_deadline and resettle_frames < 3:
					await get_tree().process_frame
					var resettle_task: Dictionary = GrusBridge.unit_task_snapshot(select_uid)
					var resettle_auth := Vector2(float(resettle_task.get("pos_x", 0.0)), float(resettle_task.get("pos_y", 0.0)))
					var resettle_view := unit_one.global_position
					if int(resettle_task.get("move_goal_x", -1)) < 0 and resettle_auth == resettle_auth_pos \
							and resettle_view == resettle_view_pos:
						resettle_frames += 1
					else:
						resettle_frames = 0
					resettle_auth_pos = resettle_auth
					resettle_view_pos = resettle_view
				if resettle_frames < 3:
					break
				stable_auth_pos = resettle_auth_pos
				stable_view_pos = resettle_view_pos
			if Time.get_ticks_msec() >= select_settle_deadline:
				break
			select_last_view_pos = unit_one.global_position
			select_last_screen = camera.unproject_position(select_last_view_pos) + offset
			select_last_offset = offset
			select_attempts += 1
			_push_sync_mouse_click(select_last_screen, MOUSE_BUTTON_LEFT)
			await get_tree().process_frame
			var after_task: Dictionary = GrusBridge.unit_task_snapshot(select_uid)
			select_last_auth_pos = Vector2(float(after_task.get("pos_x", 0.0)), float(after_task.get("pos_y", 0.0)))
			select_last_view_pos = unit_one.global_position
			select_last_selected_ids = (gesture_controller.get("selected_ids") as Array).duplicate()
			select_last_building_id = int(gesture_controller.get("selected_building_id"))
			if _ring(unit_one).visible:
				select_clicked = true
				break
	if not select_clicked:
		_fail("left-click input did not select friendly unit 1 after camera pan/zoom: attempts=%d offset=%s auth_pos=(%s,%s) view=%s screen=%s selected_ids=%s selected_building_id=%d" % [
			select_attempts, select_last_offset,
			select_last_auth_pos.x, select_last_auth_pos.y,
			select_last_view_pos, select_last_screen,
			select_last_selected_ids, select_last_building_id])
		return

	# HPA-698 selection detail: one live worker shows exact current/max HP
	# derived from its live view ratio and the Rust catalogue max_health, a
	# worker task line and the Rust carry limit. A mixed selection must hide
	# every per-unit number rather than invent an aggregate.
	var selection_panel := get_node_or_null("Main/HUD/SelectionPanel") as Panel
	var selection_name := get_node_or_null("Main/HUD/SelectionPanel/SelectionName") as Label
	var selection_health := get_node_or_null("Main/HUD/SelectionPanel/HealthBar") as ProgressBar
	var selection_health_label := get_node_or_null("Main/HUD/SelectionPanel/HealthLabel") as Label
	var selection_task := get_node_or_null("Main/HUD/SelectionPanel/SelectionLabel") as Label
	var carry_bar := get_node_or_null("Main/HUD/SelectionPanel/CarryBar") as ProgressBar
	var carry_label := get_node_or_null("Main/HUD/SelectionPanel/CarryLabel") as RichTextLabel
	if selection_panel == null or selection_name == null or selection_health == null \
			or selection_health_label == null or selection_task == null \
			or carry_bar == null or carry_label == null:
		_fail("selection detail nodes are missing under HUD/SelectionPanel")
		return
	var worker_entry: Dictionary = GrusBridge.catalogue_snapshot().get("units", {}).get("Worker", {})
	var worker_max_health := int(worker_entry.get("max_health", 0))
	var worker_health := clampi(roundi(float(unit_one.call("health_ratio")) * worker_max_health), 0, worker_max_health)
	if worker_max_health <= 0:
		_fail("catalogue exposes no Worker max_health for the selection detail")
		return
	if not await _wait_until(func():
			return selection_health.visible \
				and is_equal_approx(selection_health.max_value, float(worker_max_health)) \
				and is_equal_approx(selection_health.value, float(worker_health)) \
				and selection_name.text.to_lower().contains("worker") \
				and selection_health_label.text.contains("%d / %d" % [worker_health, worker_max_health]) \
				and carry_bar.max_value == float(GrusBridge.catalogue_snapshot().get("carry_limit", -1)),
			5.0, "single Worker selection does not render catalogue-backed HP/carry detail"):
		return
	if not selection_panel.tooltip_text.contains("HP: %d" % worker_max_health) \
			or not selection_panel.tooltip_text.contains("Train: %ds" % int(worker_entry.get("seconds", 0))):
		_fail("Worker selection tooltip is missing its catalogue HP/train stats: %s" % [selection_panel.tooltip_text])
		return

	# Resource gathering through real input only: at maximum zoom, a
	# right-click on the farthest-projected art corner of every visible
	# resource must queue a gather — the pick target scales with the cell,
	# not with a fixed pixel radius.
	var controller := get_node("Main")
	var gather_zoom_start := camera.size
	var gather_camera_position := camera.position
	# Freeze the leg's test set before any await advances the sim: only
	# resources visible at leg start may be targeted, never ones the earlier
	# minimap and gather waits reveal later.
	var gather_resources: Array[Node3D] = []
	var gather_snapshot_kinds := {}
	for gather_node in get_tree().get_nodes_in_group("resource_views"):
		var gather_resource := gather_node as Node3D
		if gather_resource != null and gather_resource.is_visible_in_tree():
			gather_resources.append(gather_resource)
			gather_snapshot_kinds[str(gather_resource.get_meta("resource_kind", ""))] = true
	if gather_resources.is_empty() or not gather_snapshot_kinds.has("Food") \
			or not gather_snapshot_kinds.has("Scrap") or not gather_snapshot_kinds.has("Coal"):
		_fail("the min-zoom gather leg did not start with a visible Food/Scrap/Coal snapshot: %d resources, kinds %s" % [
			gather_resources.size(), gather_snapshot_kinds.keys()])
		return
	var gather_min_zoom := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, controller.MIN_CAMERA_SIZE)
	if not gather_min_zoom or not is_equal_approx(camera.size, controller.MIN_CAMERA_SIZE):
		_fail("wheel zoom never reached the minimum camera size: %s" % camera.size)
		return
	# Every Food/Scrap/Coal model kind needs at least one targeted pick —
	# their imported bounds differ, so a silhouette that picks nothing or
	# the wrong neighbour can no longer pass on a stale status label.
	var gathered := {}
	var gathered_ids := {}
	var alien_gather_probe_done := false
	# Click points must reach _unhandled_input: skip any spot a HUD Control
	# would consume (top bar, minimap, panels, buttons).
	var hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var gather_minimap := get_node("Main/HUD/Minimap") as Control
	for resource in gather_resources:
		# At the 18.0 minimum a visible resource can sit wholly behind the
		# bottom HUD or off-frame; recenter on it through the real minimap
		# click path before projecting art corners, then wait until the view
		# has settled on it.
		SmokeHelpers.push_mouse_click(get_tree(),
			_minimap_click_point(gather_minimap,
				Vector2(resource.global_position.x, resource.global_position.z)),
			MOUSE_BUTTON_LEFT)
		await get_tree().process_frame
		await get_tree().process_frame
		if not await _wait_until(func():
				return camera.unproject_position(resource.global_position) \
					.distance_to(viewport_size * 0.5) <= 60.0,
				5.0, "the minimap recenter never centered resource %d for the gather pick" % [
					int(resource.get_meta("resource_id", -1))]):
			return
		var center_px := camera.unproject_position(resource.global_position)
		var art_bounds := _art_bounds(resource)
		var farthest := Vector2.ZERO
		var farthest_distance := -1.0
		for x in [art_bounds.position.x, art_bounds.end.x]:
			for y in [art_bounds.position.y, art_bounds.end.y]:
				for z in [art_bounds.position.z, art_bounds.end.z]:
					var point := camera.unproject_position(
						resource.global_transform * Vector3(x, y, z))
					var on_hud := hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(point))
					var distance := center_px.distance_to(point)
					if distance > farthest_distance and not on_hud \
							and Rect2(Vector2.ZERO, viewport_size).has_point(point):
						farthest = point
						farthest_distance = distance
		if farthest_distance < 0.0:
			continue
		var resource_id := int(resource.get_meta("resource_id", -1))
		var click_at := center_px + (farthest - center_px) * 0.95
		# Sentinel reset: only a fresh _issue_context_command write replaces
		# it, so input swallowed before _unhandled_input fails here instead
		# of passing on the previous click's stale "Gather command queued".
		if not await _await_status_mirror(controller, "the min-zoom gather pick's status mirror never settled"):
			return
		command_status.text = "<no command issued>"
		var feedback_before := int(GrusBridge.command_feedback_revision())
		# push_input dispatches through the same window->viewport routing a
		# real click takes, synchronously: "Gather command queued" is set by
		# _issue_context_command and read before the bridge feedback text
		# overwrites the label. A pick miss would read "Move command queued"
		# instead, so the assertion discriminates gather from ground move.
		var gather_press := InputEventMouseButton.new()
		gather_press.button_index = MOUSE_BUTTON_RIGHT
		gather_press.position = click_at
		gather_press.pressed = true
		get_tree().root.push_input(gather_press)
		var gather_release := InputEventMouseButton.new()
		gather_release.button_index = MOUSE_BUTTON_RIGHT
		gather_release.position = click_at
		gather_release.pressed = false
		get_tree().root.push_input(gather_release)
		if command_status.text != "Gather command queued":
			_fail("right-click on resource %s art queued no gather: %s" % [
				resource.get_meta("resource_kind", "?"), command_status.text])
			return
		# Queued is not accepted, and a gather accepted for any resource is
		# not this one: the feedback revision must advance past the click's
		# baseline with an accept, then every commanded worker's task must
		# name this resource's own id.
		if not await _wait_until(_accepted_since.bind(feedback_before), 10.0,
				"gather queued on resource %d was not accepted by the sim" % resource_id):
			return
		for worker_id in controller.selected_ids:
			var task: Dictionary = GrusBridge.unit_task_snapshot(worker_id)
			if int(task.get("source", -1)) != resource_id:
				_fail("right-click on resource %d tasked worker %d with %s" % [
					resource_id, worker_id, task])
				return
		var gathered_kind := str(resource.get_meta("resource_kind", "?"))
		gathered[gathered_kind] = resource_id
		if not gathered_ids.has(gathered_kind):
			gathered_ids[gathered_kind] = PackedStringArray()
		gathered_ids[gathered_kind].append(str(resource_id))
		# A neighbouring enemy must not swallow a worker's gather click:
		# park a synthetic team-2 unit ~12 px from this click — inside the
		# 20 px fallback radius but carrying no Model the pick ray could
		# hit — so only the radius fallback can ever nominate it. A
		# regression that lets a fallback pick consume the click queues a
		# rejected attack and reads "Attack command queued" here instead.
		if not alien_gather_probe_done:
			alien_gather_probe_done = true
			var alien := Node3D.new()
			alien.set_meta("team_id", 2)
			alien.set_meta("unit_id", 9301)
			alien.add_to_group("unit_views")
			add_child(alien)
			var alien_ground = controller.call("_ground_target", click_at + Vector2(12.0, 0.0))
			if alien_ground == null:
				alien.free()
				_fail("the alien fallback probe found no ground point beside the resource click")
				return
			alien.global_position = Vector3(alien_ground.x, 0.0, alien_ground.y)
			# The press scan always computes an enemy candidate now, but the
			# dispatch weighs it only when a combatant is selected. A hidden
			# staged Guard joins the selection so
			# the fallback alien competes with the gather target on the real
			# dispatch path — invisible, it can never join the pick itself.
			var probe_guard := _cover_probe_unit(9212, 1, "Guard")
			probe_guard.visible = false
			controller.call("_index_views")
			var workers_only: Array[int] = controller.selected_ids.duplicate()
			controller.selected_ids.append(9212)
			var staged_pick: Dictionary = controller.call("_enemy_pick_at", click_at)
			if (staged_pick.get("view") as Node3D) != alien \
					or bool(staged_pick.get("direct", true)):
				alien.free()
				probe_guard.free()
				controller.selected_ids = workers_only
				_fail("the staged alien did not read as a fallback-only enemy pick beside the resource click: %s" % staged_pick)
				return
			if not await _await_status_mirror(controller, "the alien-adjacent gather probe's status mirror never settled"):
				return
			command_status.text = "<no command issued>"
			var alien_feedback := int(GrusBridge.command_feedback_revision())
			var alien_press := InputEventMouseButton.new()
			alien_press.button_index = MOUSE_BUTTON_RIGHT
			alien_press.position = click_at
			alien_press.pressed = true
			get_tree().root.push_input(alien_press)
			var alien_release := InputEventMouseButton.new()
			alien_release.button_index = MOUSE_BUTTON_RIGHT
			alien_release.position = click_at
			alien_release.pressed = false
			get_tree().root.push_input(alien_release)
			alien.free()
			probe_guard.free()
			controller.selected_ids = workers_only
			if command_status.text != "Gather command queued":
				_fail("a fallback-only alien within 20 px swallowed a worker gather right-click: %s" % command_status.text)
				return
			if not await _wait_until(_accepted_since.bind(alien_feedback), 10.0,
					"the alien-adjacent gather click was not accepted by the sim"):
				return
			for probe_worker_id in controller.selected_ids:
				var probe_task: Dictionary = GrusBridge.unit_task_snapshot(probe_worker_id)
				if int(probe_task.get("source", -1)) != resource_id:
					_fail("the alien-adjacent gather click tasked worker %d with %s" % [probe_worker_id, probe_task])
					return
			# Mixed-selection depth arbitration against a direct enemy mesh:
			# find a HUD-clear point hitting this resource's mesh, then test
			# both depth orders with Worker + Guard selected.
			var res_mesh_click := Vector2.INF
			var res_depth := -1.0
			for dy in range(-24, 25, 4):
				for dx in range(-24, 25, 4):
					var cand := center_px + Vector2(float(dx), float(dy))
					if not Rect2(Vector2.ZERO, viewport_size).has_point(cand) \
							or hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(cand)):
						continue
					var d := float(controller.call("_model_ray_hit_depth", resource,
							camera.project_ray_origin(cand), camera.project_ray_normal(cand)))
					if d >= 0.0:
						res_mesh_click = cand
						res_depth = d
						break
				if res_mesh_click != Vector2.INF:
					break
			if res_mesh_click == Vector2.INF:
				_fail("no HUD-clear ray hit the resource mesh for the depth-arbitration gather probe")
				return
			var res_origin := camera.project_ray_origin(res_mesh_click)
			var res_dir := camera.project_ray_normal(res_mesh_click)
			var depth_alien := _cover_probe_unit(9302, 2, "")
			var depth_guard := _cover_probe_unit(9213, 1, "Guard")
			depth_guard.visible = false
			controller.call("_index_views")
			var depth_workers_only: Array[int] = controller.selected_ids.duplicate()
			controller.selected_ids.append(9213)
			# Behind resource: resource_depth < enemy_depth -> Gather wins.
			depth_alien.global_position = res_origin + res_dir * (res_depth + 1.5)
			var behind_pick: Dictionary = controller.call("_enemy_pick_at", res_mesh_click)
			if (behind_pick.get("view") as Node3D) != depth_alien or not bool(behind_pick.get("direct", false)):
				depth_alien.free()
				depth_guard.free()
				controller.selected_ids = depth_workers_only
				_fail("behind-resource alien was not a direct enemy pick: %s" % behind_pick)
				return
			if not await _await_status_mirror(controller, "the behind-resource depth probe's status mirror never settled"):
				return
			command_status.text = "<no command issued>"
			var behind_feedback := int(GrusBridge.command_feedback_revision())
			SmokeHelpers.push_mouse_click(get_tree(), res_mesh_click, MOUSE_BUTTON_RIGHT)
			if command_status.text != "Gather command queued":
				depth_alien.free()
				depth_guard.free()
				controller.selected_ids = depth_workers_only
				_fail("an enemy behind a visible resource stole a mixed-selection gather click: %s" % command_status.text)
				return
			if not await _wait_until(_accepted_since.bind(behind_feedback), 10.0,
					"the resource-ahead-of-enemy gather click was not accepted by the sim"):
				depth_alien.free()
				depth_guard.free()
				controller.selected_ids = depth_workers_only
				return
			# In front of resource: enemy_depth < resource_depth -> Attack wins.
			depth_alien.global_position = res_origin + res_dir * maxf(1.0, res_depth - 1.5)
			if not await _await_status_mirror(controller, "the in-front-of-resource depth probe's status mirror never settled"):
				return
			command_status.text = "<no command issued>"
			SmokeHelpers.push_mouse_click(get_tree(), res_mesh_click, MOUSE_BUTTON_RIGHT)
			var front_status := command_status.text
			depth_alien.free()
			depth_guard.free()
			controller.selected_ids = depth_workers_only
			if front_status != "Attack command queued":
				_fail("an enemy in front of a resource did not take Attack over Gather: %s" % front_status)
				return
	for kind in resource_models:
		if not gathered.has(kind):
			_fail("no %s resource art accepted a targeted gather pick" % kind)
			return
	var gather_report := PackedStringArray()
	for kind in resource_models:
		gather_report.append("%s=%s" % [kind, ",".join(gathered_ids[kind])])
	print("SMOKE_MIN_ZOOM_GATHER %s" % " ".join(gather_report))
	# Restore the pre-leg framing through real input plus the documented
	# presentation-only position restore: later legs unproject targets that
	# only land inside the viewport at this camera size and position.
	var gather_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, gather_zoom_start)
	if not gather_zoom_restored or camera.size != gather_zoom_start:
		_fail("wheel zoom never restored the pre-gather camera size: %s" % camera.size)
		return
	camera.position = gather_camera_position
	camera.reset_physics_interpolation()
	await get_tree().process_frame
	if not await _wait_until(func():
			return camera.get_global_transform_interpolated().is_equal_approx(camera.global_transform),
			2.0, "the gather leg left the rendered camera projection stale"):
		return

	var start := unit_one.global_position
	# Open ground west of the core, RC-relative so the probe target tracks
	# the authored layout at any map size. The migrated target must still
	# project to open clickable ground at the restored framing — a bare
	# unproject click would silently land on HUD or off-viewport ground.
	var move_rc := SmokeHelpers.research_center()
	var target := Vector3(move_rc.x - 33.5, 0.0, move_rc.y + 0.5)
	if SmokeHelpers.default_view_clearance(camera, get_node("Main/HUD"), target) < 0.0:
		_fail("the unit-1 move probe target is not clickable at the restored framing")
		return
	_mouse_click(camera.unproject_position(target), MOUSE_BUTTON_RIGHT)

	for _frame in range(80):
		await get_tree().physics_frame

	if unit_one.global_position.distance_to(start) <= 0.5:
		_fail("right-click input did not move unit 1 through ECS")
		return

	# Shift-add must target a physically pickable unit: under slow windowed
	# pacing another worker can stop on top of unit_two's feet, and the
	# frontmost silhouette correctly wins that pick. Choose a friendly unit
	# whose own projected point the real pick path resolves to itself, then
	# assert that unit's ring through the additive/clear/recall journey.
	_modifier_event(KEY_SHIFT, true)
	await get_tree().process_frame
	var shift_target: Node3D = null
	var shift_point := Vector2.ZERO
	for candidate in [unit_two, unit_three, _unit_view(4)]:
		if candidate == null:
			continue
		var preflight := _unit_pick_preflight(camera, controller, candidate)
		if bool(preflight.get("pickable", false)):
			shift_target = candidate
			shift_point = preflight.get("point")
			break
	if shift_target == null:
		_fail("no HUD-clear physically pickable friendly unit is available for the Shift-click probe")
		return
	_push_sync_mouse_click(shift_point, MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	_modifier_event(KEY_SHIFT, false)
	await get_tree().process_frame
	if not _ring(unit_one).visible or not _ring(shift_target).visible:
		_fail("Shift-click did not add a second friendly unit after camera pan/zoom")
		return
	await get_tree().process_frame
	if selection_health.visible or carry_bar.visible \
			or not selection_name.text.contains("×2"):
		_fail("mixed selection invented aggregate HP/carry numbers: name=%s hp=%s carry=%s" % [
			selection_name.text, selection_health.visible, carry_bar.visible])
		return

	_modifier_event(KEY_CTRL, true)
	await get_tree().process_frame
	_key_tap(KEY_1, true)
	await get_tree().process_frame
	_modifier_event(KEY_CTRL, false)
	await get_tree().process_frame
	_mouse_click(clear_screen, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if _ring(unit_one).visible or _ring(shift_target).visible:
		_fail("clicking outside friendly units did not clear selection")
		return
	_key_tap(KEY_1)
	await get_tree().process_frame
	if not _ring(unit_one).visible or not _ring(shift_target).visible:
		_fail("control-group recall did not restore selected stable IDs after camera pan/zoom")
		return

	_mouse_click(clear_screen, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var screen_two := camera.unproject_position(unit_two.global_position)
	var screen_three := camera.unproject_position(unit_three.global_position)
	var box_start := Vector2(minf(screen_two.x, screen_three.x) - 10.0, minf(screen_two.y, screen_three.y) - 10.0)
	var box_end := Vector2(maxf(screen_two.x, screen_three.x) + 10.0, maxf(screen_two.y, screen_three.y) + 10.0)
	_mouse_drag(box_start, box_end, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not _ring(unit_two).visible or not _ring(unit_three).visible:
		_fail("box selection did not include projected friendly units after camera pan/zoom")
		return

	# Narrow the box selection to one physically pickable worker. Another
	# worker can stand in front of unit_two's feet under slow windowed pacing,
	# and the frontmost silhouette correctly wins that pick; use the unit the
	# real pick path names instead of asserting an occluded one. Project and
	# dispatch in one frame, then wait on the actual selection outcome.
	var stop_unit: Node3D = null
	var stop_click := Vector2.ZERO
	for candidate in [unit_two, unit_three]:
		var preflight := _unit_pick_preflight(camera, controller, candidate)
		if bool(preflight.get("pickable", false)):
			stop_unit = candidate
			stop_click = preflight.get("point")
			break
	if stop_unit == null:
		_fail("no HUD-clear physically pickable worker is available for the stop probe")
		return
	var stop_worker_id := int(stop_unit.get_meta("unit_id", -1))
	_push_sync_mouse_click(stop_click, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (controller.selected_ids as Array) == [stop_worker_id],
			5.0, "the stop probe's worker click did not select worker %d" % stop_worker_id,
			func():
				return "selection=%s click=%s" % [
					str(controller.selected_ids), str(stop_click)]):
		return
	# Stop-probe move goal on open ground south-west of the core,
	# RC-relative like every other choreography target.
	var stop_target := Vector3(
		SmokeHelpers.research_center().x - 23.5, 0.0,
		SmokeHelpers.research_center().y - 3.5)
	var stop_cell := Vector2i(floori(stop_target.x), floori(stop_target.z))
	# A unit standing on or already routed to the clicked cell reserves it,
	# and the sim assigns a neighbour slot instead; wait out any transient
	# passer-by so the accepted goal is the clicked cell itself.
	if not await _wait_until(func():
			for node in get_tree().get_nodes_in_group("unit_views"):
				var unit_id := int(node.get_meta("unit_id", -1))
				if unit_id <= 0:
					continue
				var task: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
				if task.is_empty():
					continue
				var cell := Vector2i(
					floori(float(task.get("pos_x", 0.0))),
					floori(float(task.get("pos_y", 0.0))))
				if cell == stop_cell:
					return false
				if int(task.get("move_goal_x", -1)) == stop_cell.x \
						and int(task.get("move_goal_y", -1)) == stop_cell.y:
					return false
			return true,
			10.0, "the stop probe's target cell never became unreserved"):
		return
	var setup_move_revision := int(GrusBridge.command_feedback_revision())
	_mouse_click(camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	var stop_start_task: Dictionary = GrusBridge.unit_task_snapshot(stop_worker_id)
	var stop_authoritative_start := Vector2(
		float(stop_start_task.get("pos_x", 0.0)), float(stop_start_task.get("pos_y", 0.0)))
	# A buffered parse_input_event click is delivered on the next rendered
	# frame; at low windowed frame rates that can be many physics ticks after
	# this call. Wait for the sim's own accepted verdict for the clicked cell
	# before judging the march, so undelivered input is never read as a dead
	# click. The bound is a failure timeout, not a gameplay deadline.
	if not await _wait_until(func():
			var pending: Dictionary = GrusBridge.unit_task_snapshot(stop_worker_id)
			return _accepted_since(setup_move_revision) \
				and int(pending.get("move_goal_x", -1)) == stop_cell.x \
				and int(pending.get("move_goal_y", -1)) == stop_cell.y,
			10.0, "the stop probe's setup move was never accepted for the clicked cell",
			func():
				return "revision=%d/%d feedback=%s reject=%d selection=%s task=%s click=%s" % [
					int(GrusBridge.command_feedback_revision()), setup_move_revision,
					GrusBridge.command_feedback(), int(GrusBridge.last_reject_code()),
					str(controller.selected_ids), str(GrusBridge.unit_task_snapshot(stop_worker_id)),
					str(camera.unproject_position(stop_target))]):
		return
	# A reserved click cell gets a neighbouring destination slot, so reaching
	# the assigned goal short of the clicked point would still read as a
	# stop. The accepted goal must be the clicked cell, and idle (which
	# excludes MoveOrder owners) must be false while that order is live.
	var stop_task: Dictionary = GrusBridge.unit_task_snapshot(stop_worker_id)
	if int(stop_task.get("move_goal_x", -1)) != stop_cell.x \
			or int(stop_task.get("move_goal_y", -1)) != stop_cell.y:
		_fail("the stop probe's accepted move goal is not the clicked cell: %s vs %s" % [
			str(stop_task), str(stop_cell)])
		return
	if _unit_idle(stop_unit):
		_fail("the stop probe worker was idle before E — no live order to interrupt")
		return
	# E must interrupt a live march: a click that never issued the move
	# leaves the worker parked and the settle check below passes on a no-op
	# key, and a worker that already reached the target passes on a finished
	# march — both read as a working stop. Wait for the first authoritative
	# step while the exact accepted goal is still live; a lagging interpolated
	# view can look short of the goal after Rust already arrived.
	if not await _wait_until(func():
			var live_march: Dictionary = GrusBridge.unit_task_snapshot(stop_worker_id)
			var live_position := Vector2(
				float(live_march.get("pos_x", 0.0)), float(live_march.get("pos_y", 0.0)))
			return int(live_march.get("move_goal_x", -1)) == stop_cell.x \
				and int(live_march.get("move_goal_y", -1)) == stop_cell.y \
				and live_position.distance_to(stop_authoritative_start) >= 0.2 \
				and live_position.distance_to(Vector2(stop_target.x, stop_target.z)) >= 2.0,
			5.0, "the stop probe's accepted move never entered a live march",
			func():
				return "task=%s" % str(GrusBridge.unit_task_snapshot(stop_worker_id))):
		return
	# Queued is not accepted, and the Stop accept below is attributable only
	# once the Move's own verdict has settled: the pre-press baseline must
	# sit past every earlier command's feedback.
	var stop_feedback := int(GrusBridge.command_feedback_revision())
	# A live march only proves E had something to interrupt; the label
	# verdict is the one signal a dead key cannot fake — a no-op press
	# leaves the right-click's "Move command queued" standing, and neither
	# arrival nor a mid-march replan ever writes "Stop command queued".
	# push_input dispatches synchronously so the verdict is read before the
	# sim's own accept overwrites the label through the feedback mirror.
	var stop_press := InputEventKey.new()
	stop_press.keycode = KEY_E
	stop_press.physical_keycode = KEY_E
	stop_press.pressed = true
	get_tree().root.push_input(stop_press)
	var stop_release := InputEventKey.new()
	stop_release.keycode = KEY_E
	stop_release.physical_keycode = KEY_E
	stop_release.pressed = false
	get_tree().root.push_input(stop_release)
	if str(command_status.text) != "Stop command queued":
		_fail("the stop probe's E press did not dispatch through _issue_stop: %s" % command_status.text)
		return
	# Dispatch is not application either: a queued-but-rejected Stop would
	# still clear the label check while the march ran on and arrival cleared
	# the order. The Move's accept already settled above and nothing else
	# was dispatched since, so the first accepted revision past the baseline
	# is this Stop's own sim verdict.
	if not await _wait_until(_accepted_since.bind(stop_feedback), 10.0,
			"the stop probe's queued Stop was never accepted by the sim"):
		return
	# Stop-specific acceptance: idle (which excludes MoveOrder owners) must be
	# true and the goal gone once E lands. Arrival also clears both, but the
	# pre-key goal pin plus the outside-cell verdict below reject a worker
	# that got there on its own.
	if not await _wait_until(_unit_idle.bind(stop_unit), 5.0,
			"Stop left the worker busy — the move order survived E"):
		return
	var stopped_snapshot: Dictionary = GrusBridge.unit_task_snapshot(stop_worker_id)
	if int(stopped_snapshot.get("move_goal_x", -1)) != -1:
		_fail("Stop left a move goal on the worker")
		return
	# Settled is not stopped: a worker that simply finished the march would
	# pass the checks above on a dead key. Every arrival path ends inside
	# the assigned goal cell — normal pathing consumes the cell-centre
	# waypoint, and a map-revision replan drops a plain move order only
	# when the unit already stands in that cell — so a worker still
	# outside it could only have been halted by this Stop. The verdict reads
	# the authoritative sim position, never the view: the hand-rolled
	# interpolation can lag the sim, and a stationary render only proves the
	# view stopped moving — not that the position it renders is current.
	if Vector2i(floori(float(stopped_snapshot.get("pos_x", 0.0))),
			floori(float(stopped_snapshot.get("pos_y", 0.0)))) == stop_cell:
		_fail("the stopped worker entered its goal cell — E interrupted no live march")
		return

	if not await _await_status_mirror(gesture_controller, "the cross-team cover probe's status mirror never settled"):
		return
	if not _assert_cross_team_unit_cover(controller, camera, viewport_size):
		return

	# HPA-698 modal orders: one controller-owned _armed_order string, armed by
	# a real order-tile click, dispatched by the next real right-click and
	# consumed exactly once. An armed Move must outrank the contextual Gather
	# pick, and Cancel/Esc clear without dispatching or pausing.
	var order_grid := get_node_or_null("Main/HUD/CommandPanel/OrderGrid") as Container
	if order_grid == null:
		_fail("HUD/CommandPanel/OrderGrid is missing")
		return
	var order_buttons := {}
	for order_name in ["MoveButton", "StopButton", "AttackMoveButton", "GatherButton", "RallyButton", "CancelButton"]:
		var order_button := order_grid.get_node_or_null(order_name) as Button
		if order_button == null:
			_fail("order tile %s is missing from OrderGrid" % order_name)
			return
		order_buttons[order_name] = order_button
	for spec in [["MoveButton", "move"], ["StopButton", "stop"], ["AttackMoveButton", "attack_move"],
			["GatherButton", "gather"], ["RallyButton", "rally"], ["CancelButton", "cancel"]]:
		var button: Button = order_buttons[spec[0]]
		var icon_name: String = "cancel" if str(spec[1]) == "cancel" else str(spec[1])
		if spec[1] != "cancel" \
				and (button.icon == null or not button.icon.resource_path.ends_with("actions/%s.png" % icon_name)):
			_fail("%s does not use the painted actions/%s icon" % [spec[0], icon_name])
			return
		if button.tooltip_text.is_empty():
			_fail("%s has no action tooltip" % spec[0])
			return
		if button.size.x < 56.0 or absf(button.size.x - button.size.y) > 0.5:
			_fail("%s does not render the round order plate square: %s" % [spec[0], button.size])
			return
	# HPA-1350: the tiles must advertise the real keys — A/S are camera
	# keys now, so tooltip and accessibility name carry Q/E/Esc verbatim.
	var order_key_hints := HudHelpers.physical_key_hints()
	for key_spec in [["AttackMoveButton", "Attack-move: arm, then right-click a ground target (%s)" % str(order_key_hints["q"]), "Attack-move (%s)" % str(order_key_hints["q"])],
			["StopButton", "Stop immediately (%s)" % str(order_key_hints["e"]), "Stop (%s)" % str(order_key_hints["e"])],
			["CancelButton", "Cancel placement or armed order (Esc)", "Cancel (Esc)"]]:
		var key_button: Button = order_buttons[key_spec[0]]
		if key_button.tooltip_text != key_spec[1] or key_button.accessibility_name != key_spec[2]:
			_fail("%s must advertise '%s' / '%s': tooltip='%s' accessibility='%s'" % [
				key_spec[0], key_spec[1], key_spec[2],
				key_button.tooltip_text, key_button.accessibility_name])
			return
	var fallback_resource := Vector2.INF
	var fallback_resource_id := -1
	var hud_surfaces := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	for resource in get_tree().get_nodes_in_group("resource_views"):
		if not resource.is_visible_in_tree():
			continue
		var resource_screen := camera.unproject_position(resource.global_position)
		if not Rect2(Vector2.ZERO, viewport_size).has_point(resource_screen) \
				or hud_surfaces.any(func(rect: Rect2) -> bool: return rect.has_point(resource_screen)):
			continue
		fallback_resource = resource_screen
		fallback_resource_id = int(resource.get_meta("resource_id", -1))
		break
	if fallback_resource == Vector2.INF:
		_fail("no HUD-clear visible resource for the armed-order fallback probe")
		return
	var move_button: Button = order_buttons["MoveButton"]
	# push_input dispatches the select synchronously — a queued press can lag
	# the frame boundary and leave the order tile reading "Select units first".
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(unit_two.global_position), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(get_node("Main").get("_armed_order")) != "move" or not move_button.button_pressed:
		_fail("Move tile did not arm the one controller order state or render pressed")
		return
	var move_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Move command queued" \
			or str(get_node("Main").get("_armed_order")) != "":
		_fail("armed Move was not consumed by the ground right-click: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(move_revision), 10.0,
			"armed Move on open ground was not accepted by the sim"):
		return
	# With Move armed against a resource art target the modal order still
	# wins: the status must be Move, never the contextual Gather fallback.
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), fallback_resource, MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Move command queued" \
			or str(get_node("Main").get("_armed_order")) != "":
		_fail("armed Move fell back to Gather or was not consumed by the resource right-click: %s" % command_status.text)
		return
	# Attack-move tile: same modal dispatch through the existing bridge path.
	var attack_button: Button = order_buttons["AttackMoveButton"]
	SmokeHelpers.push_mouse_click(get_tree(), attack_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(get_node("Main").get("_armed_order")) != "attack_move" or not attack_button.button_pressed \
			or move_button.button_pressed:
		_fail("Attack-move tile did not replace the armed order or light only its own tile")
		return
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Attack-move queued" \
			or str(get_node("Main").get("_armed_order")) != "":
		_fail("armed Attack-move did not consume into the attack-move command: %s" % command_status.text)
		return
	# Gather tile: requires selected workers and a real resource target.
	_mouse_click(camera.unproject_position(unit_one.global_position), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not _ring(unit_one).visible:
		_fail("could not reselect Worker 1 for the armed Gather tile")
		return
	var gather_button: Button = order_buttons["GatherButton"]
	SmokeHelpers.push_mouse_click(get_tree(), gather_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(get_node("Main").get("_armed_order")) != "gather" or not gather_button.button_pressed:
		_fail("Gather tile did not arm gather")
		return
	SmokeHelpers.push_mouse_click(get_tree(), fallback_resource, MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Gather command queued" \
			or str(get_node("Main").get("_armed_order")) != "":
		_fail("armed Gather did not consume into a gather command: %s" % command_status.text)
		return
	# Armed Gather against empty ground rejects: the click still consumes the
	# arming, dispatches no bridge command, and never falls back to Move.
	SmokeHelpers.push_mouse_click(get_tree(), gather_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(get_node("Main").get("_armed_order")) != "gather":
		_fail("Gather tile did not re-arm for the invalid-target regression")
		return
	var invalid_gather_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Gather command rejected" \
			or str(get_node("Main").get("_armed_order")) != "" \
			or int(GrusBridge.command_feedback_revision()) != invalid_gather_revision:
		_fail("armed Gather on empty ground did not reject without a command or Move fallback: %s" % command_status.text)
		return
	await get_tree().process_frame
	if gather_button.button_pressed:
		_fail("rejected armed Gather left its tile lit")
		return
	# Cancel clears the armed order without a bridge command or a pause.
	if not await _wait_until(_unit_idle.bind(unit_two), 30.0,
			"unit 2 never settled after the armed-order probes"):
		return
	# Select a physically pickable idle worker for the Stop tile probe; an
	# occluding worker can front unit_two's feet under slow pacing.
	var tile_unit: Node3D = null
	var tile_click := Vector2.ZERO
	for candidate in [unit_two, unit_three, _unit_view(4)]:
		if candidate == null or not _unit_idle(candidate):
			continue
		var preflight := _unit_pick_preflight(camera, controller, candidate)
		if bool(preflight.get("pickable", false)):
			tile_unit = candidate
			tile_click = preflight.get("point")
			break
	if tile_unit == null:
		_fail("no HUD-clear physically pickable idle worker is available for the Stop tile probe")
		return
	var tile_worker_id := int(tile_unit.get_meta("unit_id", -1))
	_push_sync_mouse_click(tile_click, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (controller.selected_ids as Array) == [tile_worker_id],
			5.0, "the Stop tile probe's worker click did not select worker %d" % tile_worker_id,
			func():
				return "selection=%s click=%s" % [
					str(controller.selected_ids), str(tile_click)]):
		return
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var cancel_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), order_buttons["CancelButton"].get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if str(get_node("Main").get("_armed_order")) != "" \
			or str(command_status.text) != "Order canceled" \
			or int(GrusBridge.command_feedback_revision()) != cancel_revision:
		_fail("Cancel did not clear the armed order without dispatching a command")
		return
	await get_tree().process_frame
	if move_button.button_pressed or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("Cancel left its armed tile lit or paused the session")
		return
	# Esc clears the armed order before it can pause the Playing session.
	SmokeHelpers.push_mouse_click(get_tree(), attack_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	_key_tap(KEY_ESCAPE)
	await get_tree().process_frame
	if str(get_node("Main").get("_armed_order")) != "" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("Esc did not clear the armed order before pausing")
		return
	# Stop tile executes immediately through the existing stop path — but
	# only a live order proves the tile can interrupt one: the worker settled
	# idle above, so a dead tile could queue Stop, be accepted, and still
	# pass the settle check on a no-op. Issue a fresh Move through real
	# input, confirm its acceptance and goal, then require the tile to
	# clear that order before the worker reaches its assigned goal.
	var tile_move_revision := int(GrusBridge.command_feedback_revision())
	# Same RC-relative open-ground goal family as the stop probe above.
	var tile_move_target := Vector3(
		SmokeHelpers.research_center().x - 27.5, 0.0,
		SmokeHelpers.research_center().y - 3.5)
	var tile_move_cell := Vector2i(floori(tile_move_target.x), floori(tile_move_target.z))
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(tile_move_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Move command queued":
		_fail("the Stop tile probe's setup move did not queue: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(tile_move_revision), 10.0,
			"the Stop tile probe's setup move was never accepted by the sim"):
		return
	var tile_task: Dictionary = GrusBridge.unit_task_snapshot(tile_worker_id)
	# Still ≥2.0 short of the goal pins the march mid-flight: the dispatch
	# window below carries the worker well under a cell further, so a real
	# interrupt cannot reach the assigned cell — any in-cell finish is an
	# arrival, never this Stop. The distance is authoritative, not the view:
	# a lagging render can overstate the march remaining and pass a worker
	# already near arrival.
	var tile_task_pos := Vector2(
		float(tile_task.get("pos_x", 0.0)), float(tile_task.get("pos_y", 0.0)))
	if int(tile_task.get("move_goal_x", -1)) != tile_move_cell.x \
			or int(tile_task.get("move_goal_y", -1)) != tile_move_cell.y \
			or _unit_idle(tile_unit) \
			or tile_task_pos.distance_to(Vector2(tile_move_target.x, tile_move_target.z)) < 2.0:
		_fail("the Stop tile probe has no live march to interrupt: %s" % str(tile_task))
		return
	# The verdict is pinned to the stop dispatch itself: the settled feedback
	# must be an acceptance (not just any later revision bump) and the tile
	# worker must settle idle — ordinary arrival at an old goal must never
	# read as this probe's pass.
	var stop_revision := int(GrusBridge.command_feedback_revision())
	# HPA-1350: this dispatch lands on the E badge's own rect — the badge
	# must pass the press through to the tile, which queues the Stop.
	var stop_badge := order_buttons["StopButton"].get_node_or_null("ShortcutBadge") as Label
	if stop_badge == null:
		_fail("StopButton is missing its ShortcutBadge for the pass-through click probe")
		return
	SmokeHelpers.push_mouse_click(get_tree(), stop_badge.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if str(command_status.text) != "Stop command queued" \
			or str(get_node("Main").get("_armed_order")) != "":
		_fail("Stop tile did not execute immediately: %s" % command_status.text)
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > stop_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			5.0, "Stop command never settled an accepted authoritative verdict"):
		return
	if not await _wait_until(_unit_idle.bind(tile_unit), 5.0,
			"the Stop tile worker never settled after the Stop dispatch"):
		return
	# Cleared means cleared: no leftover goal, and no arrival either. Every
	# arrival path ends inside the assigned goal cell — normal pathing
	# consumes the cell-centre waypoint, and a map-revision replan drops a
	# plain move order only when the unit already stands in that cell — so
	# the stopped worker must stand outside it or the verdict is a finished
	# march the tile never interrupted. The cell read is authoritative, not
	# the view: _unit_idle settles on the sim snapshot while the hand-rolled
	# interpolation can lag it, and a stationary render only proves the view
	# stopped moving — never that the position it renders is current.
	var tile_stop_snapshot: Dictionary = GrusBridge.unit_task_snapshot(tile_worker_id)
	if int(tile_stop_snapshot.get("move_goal_x", -1)) != -1:
		_fail("the Stop tile left a move goal on the worker")
		return
	if Vector2i(floori(float(tile_stop_snapshot.get("pos_x", 0.0))),
			floori(float(tile_stop_snapshot.get("pos_y", 0.0)))) == tile_move_cell:
		_fail("the Stop tile worker entered its goal cell — the tile interrupted no live march")
		return
	# Losing the selection clears a modal order instead of leaving it armed.
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	_mouse_click(clear_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func(): return int(get_node("Main").get("selected_building_id")) == -1 \
			and (get_node("Main").get("selected_ids") as Array).is_empty() \
			and str(get_node("Main").get("_armed_order")) == "",
			5.0, "selection loss left a modal order armed"):
		return
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(unit_two.global_position), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func(): return _ring(unit_two).visible,
			5.0, "Worker 2 did not reselect before the placement/order crossover probes"):
		return

	# HPA-1349 build menu: root shows City/Defense only, a real category click
	# opens that authored submenu with Back focused, and a hidden tile can
	# neither take the click nor take keyboard focus. Navigation issues no
	# command and changes no selection.
	var crossover_main := get_node("Main") as Node3D
	var bunkhouse_tile := get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button
	var wall_tile := get_node("Main/HUD/CommandPanel/BuildGrid/WallButton") as Button
	var coal_furnace_tile := get_node("Main/HUD/CommandPanel/BuildGrid/CoalFurnaceButton") as Button
	var depot_tile := get_node("Main/HUD/CommandPanel/BuildGrid/DepotButton") as Button
	var flame_tile := get_node("Main/HUD/CommandPanel/BuildGrid/FlameTowerButton") as Button
	var lance_tile := get_node("Main/HUD/CommandPanel/BuildGrid/CrystalLanceButton") as Button
	var build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as Container
	var root_row := get_node("Main/HUD/CommandPanel/RootRow") as Container
	var heading := get_node("Main/HUD/CommandPanel/BuildHeading") as Label
	var city_button := get_node("Main/HUD/CommandPanel/RootRow/CityButton") as Button
	var defense_button := get_node("Main/HUD/CommandPanel/RootRow/DefenseButton") as Button
	var back_button := get_node("Main/HUD/CommandPanel/BackButton") as Button
	if str(crossover_main.get("_menu")) != "root" \
			or not city_button.is_visible_in_tree() or not defense_button.is_visible_in_tree() \
			or not root_row.is_visible_in_tree() or build_grid.is_visible_in_tree() \
			or back_button.is_visible_in_tree() or heading.text != "BUILD":
		_fail("build menu does not open on the root City/Defense row")
		return
	for node in build_grid.get_children():
		if (node as Button).is_visible_in_tree():
			_fail("root build menu still shows the %s tile" % node.name)
			return
	# HPA-1350: the Q/E/Esc badges must read and sit right with the root
	# row visible, and a badge's surface must never intercept the pointer —
	# real motion onto the badge centre leaves the tile itself hovered.
	var badge_error := _shortcut_badge_error(order_buttons)
	if not badge_error.is_empty():
		_fail(badge_error)
		return
	var attack_badge := order_buttons["AttackMoveButton"].get_node("ShortcutBadge") as Label
	var badge_hover := InputEventMouseMotion.new()
	badge_hover.position = attack_badge.get_global_rect().get_center()
	get_tree().root.push_input(badge_hover)
	await get_tree().process_frame
	if not (order_buttons["AttackMoveButton"] as Button).is_hovered():
		_fail("motion onto the AttackMove badge centre did not leave its tile hovered")
		return
	var badge_clear := InputEventMouseMotion.new()
	badge_clear.position = Vector2(TEST_VIEWPORT_SIZE) * 0.5
	get_tree().root.push_input(badge_clear)
	await get_tree().process_frame
	var menu_revision := int(GrusBridge.command_feedback_revision())
	var menu_selection := (crossover_main.get("selected_ids") as Array).duplicate()
	# A click at a hidden tile's last laid-out rect must reach no build control:
	# the point sits over the root row's blank lower region.
	SmokeHelpers.push_mouse_click(get_tree(), coal_furnace_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" \
			or str(crossover_main.get("_menu")) != "root" \
			or int(GrusBridge.command_feedback_revision()) != menu_revision \
			or not _ring(unit_two).visible:
		_fail("a hidden build tile intercepted the root-row click")
		return
	# Mouse-only menu navigation must not leave GUI focus behind for arrow keys
	# or Space/Enter. The focus contract is only for a player who already had
	# panel focus before the transition.
	get_viewport().gui_release_focus()
	SmokeHelpers.push_mouse_click(get_tree(), city_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "city" \
			or get_viewport().gui_get_focus_owner() != null:
		_fail("mouse-only City navigation left GUI focus active: menu=%s focus=%s" % [
			crossover_main.get("_menu"), get_viewport().gui_get_focus_owner()])
		return
	_key_tap(KEY_ESCAPE)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "root" \
			or get_viewport().gui_get_focus_owner() != null:
		_fail("Esc after mouse-only navigation restored unwanted GUI focus: menu=%s focus=%s" % [
			crossover_main.get("_menu"), get_viewport().gui_get_focus_owner()])
		return

	# A real double-click's second press must not fall through the overlapping
	# rows: City onto Bunkhouse, Defense onto Gun Turret, or Back onto City.
	SmokeHelpers.push_mouse_click(get_tree(), city_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), city_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" or str(crossover_main.get("_menu")) != "city":
		_fail("a City double-click fell through to the City build row: placement=%s menu=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_menu")])
		return
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" or str(crossover_main.get("_menu")) != "defense":
		_fail("a Defense double-click fell through to the Defense build row: placement=%s menu=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_menu")])
		return
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT, true)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "root":
		_fail("a Back double-click fell through and reopened a submenu: menu=%s" % crossover_main.get("_menu"))
		return

	# The visible root row is the only row keyboard focus can walk into.
	city_button.grab_focus()
	await get_tree().process_frame
	_key_tap(KEY_RIGHT)
	await get_tree().process_frame
	await get_tree().process_frame
	if get_viewport().gui_get_focus_owner() != defense_button:
		_fail("root keyboard focus did not move from City to Defense")
		return
	_key_tap(KEY_RIGHT)
	await get_tree().process_frame
	await get_tree().process_frame
	var root_focus: Control = get_viewport().gui_get_focus_owner()
	for node in build_grid.get_children():
		if root_focus == node:
			_fail("a hidden %s build tile took keyboard focus at root" % node.name)
			return
	# City opens through a real click: Back first, only the four city tiles.
	SmokeHelpers.push_mouse_click(get_tree(), city_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "city" or back_button.is_visible_in_tree() == false \
			or root_row.is_visible_in_tree() or not build_grid.is_visible_in_tree() \
			or heading.text != "BUILD / CITY" \
			or get_viewport().gui_get_focus_owner() != back_button:
		_fail("City did not open its submenu with Back focused: menu=%s heading=%s focus=%s" % [
			crossover_main.get("_menu"), heading.text, get_viewport().gui_get_focus_owner()])
		return
	var visible_city: Array[String] = []
	for node in build_grid.get_children():
		if (node as Button).is_visible_in_tree():
			visible_city.append(str(node.get_meta("kind", "")))
	if visible_city != ["Bunkhouse", "Depot", "Barracks", "CoalFurnace"]:
		_fail("City submenu shows %s" % [visible_city])
		return
	if int(GrusBridge.command_feedback_revision()) != menu_revision \
			or (crossover_main.get("selected_ids") as Array) != menu_selection:
		_fail("opening City dispatched a command or changed the selection")
		return
	# Back returns to root and restores the originating category's focus.
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "root" or back_button.is_visible_in_tree() \
			or not root_row.is_visible_in_tree() or build_grid.is_visible_in_tree() \
			or heading.text != "BUILD" \
			or get_viewport().gui_get_focus_owner() != city_button \
			or int(GrusBridge.command_feedback_revision()) != menu_revision \
			or (crossover_main.get("selected_ids") as Array) != menu_selection:
		_fail("Back did not restore root and the originating City focus")
		return
	# Defense opens with Back first and its five authored tiles in order.
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "defense" or not back_button.is_visible_in_tree() \
			or root_row.is_visible_in_tree() or not build_grid.is_visible_in_tree() \
			or heading.text != "BUILD / DEFENSE" \
			or get_viewport().gui_get_focus_owner() != back_button:
		_fail("Defense did not open its submenu with Back focused")
		return
	var visible_defense: Array[String] = []
	for node in build_grid.get_children():
		if (node as Button).is_visible_in_tree():
			visible_defense.append(str(node.get_meta("kind", "")))
	if visible_defense != ["Wall", "Gate", "GunTurret", "FlameTower", "CrystalLance"]:
		_fail("Defense submenu shows %s" % [visible_defense])
		return
	# Locked towers are visible and painted locked, but a real click on each
	# must dispatch nothing and leave the selection and feedback revision alone.
	if not flame_tile.disabled or not lance_tile.disabled:
		_fail("advanced towers are not the live locks at the opening stockpile")
		return
	var locked_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), flame_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), lance_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" \
			or int(GrusBridge.command_feedback_revision()) != locked_revision \
			or (crossover_main.get("selected_ids") as Array) != menu_selection \
			or not _ring(unit_two).visible or str(crossover_main.get("_menu")) != "defense":
		_fail("locked build tile dispatched a command, armed placement, changed selection or closed its submenu")
		return
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_menu")) != "root" \
			or get_viewport().gui_get_focus_owner() != defense_button:
		_fail("Back from Defense did not restore root and the Defense focus")
		return
	# Return to City as needed before the armed-tile probes.
	var city_menu_error = await SmokeHelpers.open_build_menu(get_tree(), bunkhouse_tile)
	if not city_menu_error.is_empty():
		_fail(city_menu_error)
		return
	# HPA-1350: the same badge contract with the City submenu open.
	var city_badge_error := _shortcut_badge_error(order_buttons)
	if not city_badge_error.is_empty():
		_fail(city_badge_error)
		return
	# HPA-698 command-tile states through the real control tree: the idle
	# field is the quiet plate, a true lock keeps the painted locked frame,
	# and a real click on that lock must not arm or dispatch anything.
	var locked_card := flame_tile.get_theme_stylebox("disabled") as StyleBoxTexture
	if bunkhouse_tile.disabled or bunkhouse_tile.theme_type_variation != &"CommandTile" \
			or not flame_tile.disabled or locked_card == null or locked_card.texture == null \
			or not locked_card.texture.resource_path.ends_with("tile_locked.png"):
		_fail("command tiles do not present the quiet idle plate and painted lock: bunkhouse=%s disabled=%s flame_disabled=%s lock_plate=%s" % [
			bunkhouse_tile.theme_type_variation, bunkhouse_tile.disabled,
			flame_tile.disabled, locked_card])
		return
	# The normal-state frame keeps its one test-set focus removed: a ring on an
	# unrelated control would misread as a command-tile focus state.
	if SmokeHelpers.capture_enabled():
		get_viewport().gui_release_focus()
	var normal_tile_capture := await SmokeHelpers.capture_frame(get_tree(), "command-tiles-normal")
	if not normal_tile_capture.is_empty():
		_fail(normal_tile_capture)
		return
	# Pointer-hover evidence on the quiet plate: real motion over the still
	# affordable Depot tile, captured after the frame settles.
	if SmokeHelpers.capture_enabled():
		var hover_motion := InputEventMouseMotion.new()
		hover_motion.position = depot_tile.get_global_rect().get_center()
		get_tree().root.push_input(hover_motion)
		await get_tree().process_frame
		await get_tree().process_frame
	var hover_tile_capture := await SmokeHelpers.capture_frame(get_tree(), "command-tiles-hover")
	if not hover_tile_capture.is_empty():
		_fail(hover_tile_capture)
		return
	if not await _arm_defense(crossover_main, bunkhouse_tile, "Bunkhouse"):
		return
	# A navigation request for another already-visible City tile must be a
	# no-op: no Back round trip, no canceled targeting and no focus change.
	var armed_generation := int(crossover_main.get("_placement_generation"))
	var armed_focus := get_viewport().gui_get_focus_owner()
	var same_menu_error = await SmokeHelpers.open_build_menu(get_tree(), depot_tile)
	if not same_menu_error.is_empty():
		_fail(same_menu_error)
		return
	if str(crossover_main.get("_placement_kind")) != "Bunkhouse" \
			or int(crossover_main.get("_placement_generation")) != armed_generation \
			or str(crossover_main.get("_menu")) != "city" \
			or get_viewport().gui_get_focus_owner() != armed_focus:
		_fail("a visible same-category navigation request cancelled armed City targeting, changed generation or moved focus")
		return
	move_button.grab_focus()
	await get_tree().process_frame
	await get_tree().process_frame
	if not bunkhouse_tile.button_pressed or wall_tile.button_pressed:
		_fail("armed Bunkhouse tile lost or shared its placement state after focus moved")
		return
	# Focus must read as its own bright ring outside the plate — never as the
	# armed cyan frame or the quiet hover edge — while the Bunkhouse stays the
	# one armed tile. HPA-698 fix round: the focused tile is reached with real
	# keyboard navigation within City, not grab_focus. Nonadjacent Depot is
	# the unfocused comparison so the four-pixel outside band cannot sample a
	# neighbouring focus ring (Barracks sits between Depot and CoalFurnace).
	bunkhouse_tile.grab_focus()
	await get_tree().process_frame
	var focus_owner: Control = get_viewport().gui_get_focus_owner()
	for _step in 4:
		if focus_owner == coal_furnace_tile:
			break
		_key_tap(KEY_RIGHT)
		await get_tree().process_frame
		focus_owner = get_viewport().gui_get_focus_owner()
	var focus_ring := coal_furnace_tile.get_theme_stylebox("focus") as StyleBoxFlat
	if focus_owner != coal_furnace_tile \
			or focus_ring == null or focus_ring.draw_center \
			or focus_ring.border_width_left < 2 \
			or focus_ring.get_expand_margin(SIDE_LEFT) < 2.0 \
			or SmokeHelpers.linear_luminance(focus_ring.border_color) < 0.8 \
			or not bunkhouse_tile.button_pressed or coal_furnace_tile.button_pressed \
			or str(crossover_main.get("_placement_kind")) != "Bunkhouse":
		_fail("real keyboard navigation did not reach CoalFurnace with a bright ring while Bunkhouse stayed armed: owner=%s ring=%s placement=%s" % [
			focus_owner, focus_ring, str(crossover_main.get("_placement_kind"))])
		return
	# HPA-698 readability follow-up: the price band stays legible in the armed
	# and keyboard-focused tile states, not only the normal field.
	var armed_price := SmokeHelpers.command_price_error(bunkhouse_tile, "armed Bunkhouse")
	if not armed_price.is_empty():
		_fail(armed_price)
		return
	var focused_price := SmokeHelpers.command_price_error(coal_furnace_tile, "focused CoalFurnace")
	if not focused_price.is_empty():
		_fail(focused_price)
		return
	# HPA-698 fix round: where a real renderer exists, prove the configured
	# focus ring is actually painted outside the focused plate while an
	# unfocused, nonadjacent tile's same outside band stays dark. Headless has
	# no viewport pixels; the windowed run prints the counts.
	var rendered_focus := await _rendered_focus_error(coal_furnace_tile, depot_tile,
		"keyboard-focused CoalFurnace")
	if not rendered_focus.is_empty():
		_fail(rendered_focus)
		return
	# Opt-in labelled evidence of the real keyboard-navigation focus state.
	var keyboard_focus_capture := await SmokeHelpers.capture_frame(get_tree(),
		"command-tiles-keyboard-focus")
	if not keyboard_focus_capture.is_empty():
		_fail(keyboard_focus_capture)
		return
	# Rendered evidence case: the controller's real long armed hint must keep
	# its scoped dark edge and fit while it crosses snowy ground above the card.
	var armed_status := crossover_main.get("command_status") as Label
	if armed_status == null \
			or armed_status.text != "Placing Bunkhouse: left-click to place, right-click or Esc to cancel":
		_fail("armed hint is not the controller's real placement text: %s" % [
			armed_status.text if armed_status != null else "<missing>"])
		return
	var armed_readability := _command_status_readability_error(armed_status, "armed hint")
	if not armed_readability.is_empty():
		_fail(armed_readability)
		return
	var armed_tile_capture := await SmokeHelpers.capture_frame(get_tree(), "command-tiles-armed")
	if not armed_tile_capture.is_empty():
		_fail(armed_tile_capture)
		return
	_key_tap(KEY_1)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "Bunkhouse" \
			or not bunkhouse_tile.button_pressed or not _ring(unit_one).visible \
			or str(crossover_main.get("_menu")) != "city":
		_fail("real selection transition cleared the armed build tile or its placement")
		return
	# Back while placement is armed cancels it (ghost and generation bump),
	# restores the City focus and issues no command; the Wall tile is then
	# reached through a real Defense click.
	var tile_transition_revision := int(GrusBridge.command_feedback_revision())
	var generation_before_back := int(crossover_main.get("_placement_generation"))
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" \
			or int(crossover_main.get("_placement_generation")) <= generation_before_back \
			or (crossover_main.get("_preview_box") as Node3D).visible \
			or str(crossover_main.get("_menu")) != "root" \
			or get_viewport().gui_get_focus_owner() != city_button \
			or int(GrusBridge.command_feedback_revision()) != tile_transition_revision \
			or command_status.text != "Placement mode cleared":
		_fail("Back while armed did not clear placement, replace its hint, restore root focus or leave feedback alone: %s" % command_status.text)
		return
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), wall_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "Wall" \
			or not wall_tile.button_pressed or bunkhouse_tile.button_pressed \
			or int(GrusBridge.command_feedback_revision()) != tile_transition_revision:
		_fail("build-tile transition left the previous tile lit or dispatched a command")
		return
	SmokeHelpers.push_mouse_click(get_tree(), order_buttons["CancelButton"].get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" or wall_tile.button_pressed \
			or bunkhouse_tile.button_pressed or command_status.text != "Placement canceled" \
			or int(GrusBridge.command_feedback_revision()) != tile_transition_revision \
			or str(crossover_main.get("_menu")) != "defense" \
			or not back_button.is_visible_in_tree():
		_fail("Cancel left an armed build tile lit, dispatched a command or closed the submenu")
		return

	# HPA-698 targeting modes are mutually exclusive. A build tile and an
	# armed order may not coexist, in either entry order, and keyboard Q must
	# leave placement before arming Attack-move. The next right-click must
	# execute the modal order rather than merely canceling placement.
	if not _ring(shift_target).visible:
		_fail("the selected second worker is not selected before the placement/order crossover probes")
		return
	var crossover_menu_error = await SmokeHelpers.open_build_menu(get_tree(), bunkhouse_tile)
	if not crossover_menu_error.is_empty():
		_fail(crossover_menu_error)
		return
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "Bunkhouse" or str(crossover_main.get("_armed_order")) != "":
		_fail("build tile did not enter placement exclusively: placement=%s order=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_armed_order")])
		return
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" or str(crossover_main.get("_armed_order")) != "move":
		_fail("Move after Build left both targeting modes active: placement=%s order=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_armed_order")])
		return
	var crossover_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Move command queued" \
			or str(crossover_main.get("_placement_kind")) != "" \
			or str(crossover_main.get("_armed_order")) != "":
		_fail("Build→Move right-click canceled placement instead of executing Move: %s" % command_status.text)
		return
	if not await _wait_until(_accepted_since.bind(crossover_revision), 10.0,
			"Build→Move crossover was not accepted by the sim"):
		return
	# Reverse: arming Move first, then entering placement must clear the order.
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "Bunkhouse" or str(crossover_main.get("_armed_order")) != "":
		_fail("Build after Move left a latent armed order: placement=%s order=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_armed_order")])
		return
	var placement_cancel_revision := int(GrusBridge.command_feedback_revision())
	command_status.text = "<placement right-click>"
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(stop_target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "<placement right-click>" \
			or str(crossover_main.get("_placement_kind")) != "" \
			or str(crossover_main.get("_armed_order")) != "" \
			or int(GrusBridge.command_feedback_revision()) != placement_cancel_revision:
		_fail("placement right-click dispatched a latent order or changed feedback")
		return
	# Keyboard Q while placement is active must cancel placement first.
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	_key_tap(KEY_Q)
	await get_tree().process_frame
	if str(crossover_main.get("_placement_kind")) != "" or str(crossover_main.get("_armed_order")) != "attack_move":
		_fail("keyboard Q did not leave placement before arming attack-move: placement=%s order=%s" % [
			crossover_main.get("_placement_kind"), crossover_main.get("_armed_order")])
		return
	var crossover_attack_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), camera.unproject_position(target), MOUSE_BUTTON_RIGHT)
	if str(command_status.text) != "Attack-move queued" \
			or str(crossover_main.get("_armed_order")) != "":
		_fail("Q armed attack-move did not win the placement crossover: %s" % command_status.text)
		return
	# The worker is a non-combatant, so the authoritative outcome of this
	# intentional Attack-move is the typed NotCombatant reject — still a
	# legitimate command that advances the feedback revision. Settle that
	# verdict before the panel-leak probes capture their own baseline,
	# otherwise a fixed tick during either panel check looks exactly like UI
	# leakage. (An accepted unit attack-move is covered by the Guard journey in
	# combat_lifecycle_smoke_test.)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > crossover_attack_revision \
				and int(GrusBridge.last_reject_code()) == REJECT_NOT_COMBATANT \
				and str(GrusBridge.command_feedback()).contains("that unit can't fight"),
			10.0, "Q armed attack-move crossover feedback did not settle"):
		return

	# The obsolete InputShield rectangle is gone: the full-width top bar's own
	# STOP panel is the shield, and clicking its empty face must never select a
	# world object or queue a command.
	if get_node_or_null("Main/HUD/InputShield") != null:
		_fail("obsolete HUD InputShield still exists beside the full-width top bar")
		return
	var top_bar := get_node_or_null("Main/HUD/EconomyPanel") as Control
	if top_bar == null or not top_bar.is_visible_in_tree() \
			or not is_equal_approx(top_bar.get_global_rect().size.x, viewport_size.x):
		_fail("HUD top bar is missing or not the full-width STOP surface")
		return
	var feedback_before_ui := int(GrusBridge.command_feedback_revision())
	_mouse_click(top_bar.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not _ring(shift_target).visible or int(GrusBridge.command_feedback_revision()) != feedback_before_ui:
		_fail("top-bar click leaked into world controls")
		return

	# ResearchPanel shares the upper band with the full-width top bar; its
	# STOP filter must likewise keep panel clicks from clearing selection or
	# queuing orders.
	var research_panel_leak := get_node_or_null("Main/HUD/ResearchPanel") as Panel
	if research_panel_leak == null:
		_fail("research HUD panel is missing")
		return
	_mouse_click(research_panel_leak.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not _ring(shift_target).visible or int(GrusBridge.command_feedback_revision()) != feedback_before_ui:
		_fail("research panel click leaked into world controls")
		return

	# A genuinely blocked destination: a bridge-reported ruin cell whose
	# center projects to open, HUD-free, entity-free world — real impassable
	# terrain, never the friendly Research Center. The helper picks and
	# verifies the cell against the live camera/HUD/pick state, so no ruin
	# quad index is copied here and an unclickable layout fails loudly.
	var blocked_cell := SmokeHelpers.blocked_ruin_cell(
		camera, get_node("Main/HUD"), get_node("Main"))
	if blocked_cell.x < 0:
		_fail("no bridge-reported ruin cell projects to an open clickable point")
		return
	var blocked_target := Vector3(
		blocked_cell.x + 0.5, 0.0, blocked_cell.y + 0.5)
	_mouse_click(camera.unproject_position(blocked_target), MOUSE_BUTTON_RIGHT)
	# The unreachable verdict arrives via the bridge feedback poll, so wait
	# on the settled status rather than a fixed frame count that slow
	# windowed rendering can burn inside one rendered frame.
	if not await _wait_until(func():
			return command_status.text.to_lower().contains("unreachable"),
			10.0, "blocked destination did not surface unreachable feedback"):
		return

	var cadence_start := unit_three.global_position
	# The cadence march goal sits just south-west of the core — the same
	# RC-relative offset family as the move probes above.
	if not GrusBridge.move_units(PackedInt32Array([3]),
			SmokeHelpers.research_center() + Vector2(-27.5, -3.5)):
		_fail("20 Hz cadence probe move was rejected")
		return
	var cadence_tick_start := int(GrusBridge.sim_tick())
	var cadence_started_ms := Time.get_ticks_msec()
	var previous_visual := unit_three.global_position
	var previous_visual_ms := cadence_started_ms
	var step_deltas: Array[float] = []
	var step_elapsed_s: Array[float] = []
	var visual_changes := 0
	var frames_observed := 0
	while Time.get_ticks_msec() - cadence_started_ms < 1000:
		await get_tree().process_frame
		frames_observed += 1
		# The timestamp belongs to this exact position sample: taking it at
		# the read keeps each displacement paired with the interval that
		# produced it instead of a shorter one measured after the fact.
		var visual_position := unit_three.global_position
		var visual_ms := Time.get_ticks_msec()
		var visual_step := visual_position.distance_to(previous_visual)
		if visual_step > 0.0001:
			visual_changes += 1
			step_deltas.append(visual_step)
			step_elapsed_s.append(float(visual_ms - previous_visual_ms) / 1000.0)
		previous_visual = visual_position
		previous_visual_ms = visual_ms

	var cadence_distance := unit_three.global_position.distance_to(cadence_start)
	if cadence_distance < 4.0 or cadence_distance > 8.0:
		_fail("authoritative simulation is not running near 20 Hz: speed-6 unit moved %.2f units in one second" % cadence_distance)
		return
	# Speed reference per applied tick, not per wall second: at a 44 ms
	# frame cadence a ~1.0 s sample can contain 21 applied ticks, so raw
	# cadence_distance over-reads the speed by a whole boundary tick —
	# enough to lift the snap threshold above a real full-tick 0.30 jump.
	var cadence_ticks := maxf(1.0, float(int(GrusBridge.sim_tick()) - cadence_tick_start))
	var cadence_speed := cadence_distance / (cadence_ticks * 0.05)
	var window_elapsed_s := float(Time.get_ticks_msec() - cadence_started_ms) / 1000.0
	var mean_frame_s := window_elapsed_s / maxf(1.0, float(frames_observed))
	var metrics := _cadence_interpolation_metrics(
		step_deltas, step_elapsed_s, cadence_speed, frames_observed, visual_changes, mean_frame_s)
	var worst_excess := float(metrics.get("worst_excess", 0.0))
	var max_subtick_step := float(metrics.get("max_subtick_step", 0.0))
	var worst_snap_step := float(metrics.get("worst_snap_step", 0.0))
	print("GRUS_CADENCE_MOTION frames=%d changes=%d mean_frame_s=%.4f worst_excess=%.3f max_subtick_step=%.3f worst_snap_step=%.3f" % [
		frames_observed, visual_changes, mean_frame_s, worst_excess, max_subtick_step, worst_snap_step])
	var cadence_error := str(metrics.get("error", ""))
	if not cadence_error.is_empty():
		_fail(cadence_error)
		return
	# Cover the mixed 46/16 ms cadence regression: 20 snap-only 0.30 jumps on
	# 46 ms frames plus 5 held 16 ms frames yields 80% motion and 0.040 s mean,
	# which must fail, while smooth interpolated steps at that same 46/16 ms
	# cadence (0.276 / 0.096) must pass.
	var snap_deltas: Array[float] = []
	var snap_elapsed: Array[float] = []
	var smooth_deltas: Array[float] = []
	var smooth_elapsed: Array[float] = []
	for _k in range(20):
		snap_deltas.append(0.30)
		snap_elapsed.append(0.046)
		smooth_deltas.append(0.276)
		smooth_elapsed.append(0.046)
	for _k in range(5):
		smooth_deltas.append(0.096)
		smooth_elapsed.append(0.016)
	var snap_verdict := _cadence_interpolation_metrics(snap_deltas, snap_elapsed, 6.0, 25, 20, 0.040)
	if str(snap_verdict.get("error", "")).is_empty():
		_fail("cadence check failed to reject a mixed 46/16 ms snap-only trace")
		return
	var smooth_verdict := _cadence_interpolation_metrics(smooth_deltas, smooth_elapsed, 6.0, 25, 25, 0.040)
	if not str(smooth_verdict.get("error", "")).is_empty():
		_fail("cadence check rejected a smooth 46/16 ms interpolated trace: %s" % str(smooth_verdict.get("error", "")))
		return
	# The same trap one band lower: twenty 0.30 snaps on 48 ms frames plus
	# five held 8 ms frames keeps the 0.040 s mean and exactly 80% motion
	# while each snap frame is still sub-tick. It must fail; smooth 0.288
	# steps at 48 ms (0.048 on the 8 ms frames) must still pass.
	var snap48_deltas: Array[float] = []
	var snap48_elapsed: Array[float] = []
	var smooth48_deltas: Array[float] = []
	var smooth48_elapsed: Array[float] = []
	for _k in range(20):
		snap48_deltas.append(0.30)
		snap48_elapsed.append(0.048)
		smooth48_deltas.append(0.288)
		smooth48_elapsed.append(0.048)
	for _k in range(5):
		smooth48_deltas.append(0.048)
		smooth48_elapsed.append(0.008)
	var snap48_verdict := _cadence_interpolation_metrics(snap48_deltas, snap48_elapsed, 6.0, 25, 20, 0.040)
	if str(snap48_verdict.get("error", "")).is_empty():
		_fail("cadence check failed to reject a mixed 48/8 ms snap-only trace")
		return
	var smooth48_verdict := _cadence_interpolation_metrics(smooth48_deltas, smooth48_elapsed, 6.0, 25, 25, 0.040)
	if not str(smooth48_verdict.get("error", "")).is_empty():
		_fail("cadence check rejected a smooth 48/8 ms interpolated trace: %s" % str(smooth48_verdict.get("error", "")))
		return

	# A human scout — worker 4, untouched by the choreography above — reveals
	# an expansion resource, then leaves its vision. Fog tiles and explored
	# resources follow the scout, while no aliens or enemy markers exist
	# before wave 1. Alien visibility is covered by the dedicated wave smoke.
	if not GrusBridge.set_sim_speed(20.0):
		_fail("failed to accelerate the sim for the scouting leg")
		return
	var main := get_node("Main") as Node3D
	var minimap := get_node("Main/HUD/Minimap") as Control
	# Mockup framing: the interactive map fills a readable 4:3 frame at the
	# bottom left; its normalized click mapping keeps one cell per pixel
	# semantic (see _minimap_click_point and minimap.gd).
	if minimap.size.x < 180.0 or minimap.size.y < 135.0 \
			or absf(minimap.size.x / minimap.size.y - 4.0 / 3.0) > 0.01:
		_fail("minimap is not the readable 4:3 framed map: %s" % minimap.size)
		return
	# The framed control says nothing about the fog bitmap underneath it:
	# the image must be exactly the live layout's W×H pixels.
	var minimap_image: Image = minimap.get("_image")
	var bitmap_dims := SmokeHelpers.map_dims()
	if minimap_image == null \
			or minimap_image.get_width() != bitmap_dims.x \
			or minimap_image.get_height() != bitmap_dims.y:
		_fail("minimap fog bitmap is not the live %dx%d layout: %s" % [
			bitmap_dims.x, bitmap_dims.y,
			"missing" if minimap_image == null
				else "%dx%d" % [minimap_image.get_width(), minimap_image.get_height()]])
		return

	# The exterior scout target derives from its live view so the choreography
	# tracks the authored layout instead of a copied coordinate list. It sits
	# beyond the ring's vision band, so it starts Unexplored.
	var exterior_salvage := _resource_view(EXTERIOR_SALVAGE_ID)
	if exterior_salvage == null:
		_fail("exterior scout deposit %d view is missing" % [EXTERIOR_SALVAGE_ID])
		return
	var salvage_cell := Vector2i(int(exterior_salvage.global_position.x), int(exterior_salvage.global_position.z))
	# March beside the exterior deposit (its own cell is blocked), then back
	# toward the live home base so its explored fog remains out of vision.
	var salvage_vantage := Vector2(exterior_salvage.global_position.x + 1.5, exterior_salvage.global_position.z + 1.5)
	var home := _building_view(1)
	if home == null:
		_fail("home Research Center view is missing before the scout leg")
		return
	var home_cell := Vector2(home.global_position.x - 18.5, home.global_position.z - 3.5)

	# Pre-scout baseline: the exterior salvage remains Unexplored and hidden;
	# no wave has launched and the fog-gated enemy marker set stays empty.
	var pre_snap: Dictionary = GrusBridge.visibility_snapshot()
	var pre_states: PackedInt32Array = pre_snap.get("states", PackedInt32Array())
	if pre_states.size() != bitmap_dims.x * bitmap_dims.y:
		_fail("visibility snapshot payload is not the live %dx%d layout: %d" % [
			bitmap_dims.x, bitmap_dims.y, pre_states.size()])
		return
	if _cell_state(pre_snap, salvage_cell) != 0:
		_fail("exterior salvage did not stay Unexplored before the leg")
		return
	if not _hidden(exterior_salvage):
		_fail("exterior salvage view was not hidden before the scout leg")
		return
	var wave_error := SmokeHelpers.no_launched_wave_error("general smoke before scout")
	if not wave_error.is_empty():
		_fail(wave_error)
		return
	if int(minimap.enemy_marker_count) != 0:
		_fail("minimap drew alien markers before wave 1")
		return
	if int(minimap.friendly_marker_count) < 4:
		_fail("minimap lost friendly markers")
		return

	# The discrete tile overlay itself: buffers must mirror the fog states
	# exactly and stay explicitly non-interpolated under the project's
	# global physics interpolation — see _assert_fog_overlay.
	var fog_snap_pre := await _settled_fog_snapshot("pre-scout")
	if fog_snap_pre.is_empty() or not _assert_fog_overlay("pre-scout", fog_snap_pre):
		return

	# Scout leg 1: reveal the exterior salvage.
	if not await _move_scout(4, salvage_vantage, "salvage scout"):
		return
	if not await _wait_until(func(): return _shown(exterior_salvage), 60.0,
			"scout never revealed the exterior salvage"):
		return

	# Reveal transition: the compacted buffers must track the live states
	# with no lerped tiles; the check samples the overlay's settled revision.
	var fog_snap_revealed := await _settled_fog_snapshot("revealed")
	if fog_snap_revealed.is_empty() or not _assert_fog_overlay("revealed", fog_snap_revealed):
		return

	# March home — vision shrinks and exploration persists.
	if not await _move_scout(4, home_cell, "return march"):
		return
	if not await _wait_until(func():
			var snap: Dictionary = GrusBridge.visibility_snapshot()
			var states: PackedInt32Array = snap.get("states", PackedInt32Array())
			return states.size() == bitmap_dims.x * bitmap_dims.y \
				and _cell_state(snap, salvage_cell) == 1,
			60.0, "the scouted exterior salvage never returned to Explored"):
		return
	if not _shown(exterior_salvage):
		_fail("explored exterior salvage lost its persistent view after the scout left")
		return
	# The return wait above proves the explored state persisted, not that the
	# scout arrived: `_move_scout` only waits for command acceptance, and a
	# still-moving vision contributor rewrites fog states every tick — every
	# fog comparison below would race it. Require the scout's move order to
	# clear AND its authoritative position to hold across physics frames
	# before touching the payload. Every living unit is a vision origin, but
	# vision is a union: once the scout rejoins the base blob the remaining
	# contributors sit inside already-visible coverage, so their gather
	# cycles cannot flip a state.
	var scout_last := Vector2(INF, INF)
	var scout_still := 0
	var scout_settled := false
	var scout_deadline := mini(Time.get_ticks_msec() + 30000, smoke_deadline)
	while Time.get_ticks_msec() < scout_deadline:
		var scout_task: Dictionary = GrusBridge.unit_task_snapshot(4)
		var scout_pos := Vector2(float(scout_task.get("pos_x", 0.0)), float(scout_task.get("pos_y", 0.0)))
		if int(scout_task.get("move_goal_x", -1)) < 0 and scout_pos == scout_last:
			scout_still += 1
			if scout_still >= 4:
				scout_settled = true
				break
		else:
			scout_still = 0
		scout_last = scout_pos
		await get_tree().physics_frame
	if not scout_settled:
		_fail("the return scout never settled at home: %s" % str(GrusBridge.unit_task_snapshot(4)))
		return
	for _frame in 2:
		await get_tree().process_frame
	if int(minimap.enemy_marker_count) != 0:
		_fail("minimap drew alien markers before wave 1")
		return
	# The fog data agrees: scouted cells keep Explored instead of snapping
	# back to Unexplored.
	var fog_snap: Dictionary = GrusBridge.visibility_snapshot()
	var fog_states: PackedInt32Array = fog_snap.get("states", PackedInt32Array())
	if fog_states.size() != bitmap_dims.x * bitmap_dims.y:
		_fail("visibility snapshot lost its payload")
		return
	if _cell_state(fog_snap, salvage_cell) != 1:
		_fail("explored resource fog did not persist after the scout left")
		return

	# Seeded-Gate crossing: the settled scout crosses the live North Gate
	# (derived from the Gate views) to an exterior objective and returns,
	# driven only by real selection clicks, minimap camera jumps and
	# ground right-clicks — arrival is the authoritative sim position. Slow
	# to 4x while sampling: at most 0.6 cell per physics frame means the
	# 1x1 selected Gate cell cannot be skipped between occupancy samples, so
	# recording it on both legs proves the route used that Gate (not the
	# West Gate or a detour around the ring).
	if not GrusBridge.set_sim_speed(4.0):
		_fail("could not slow the sim for the seeded-Gate crossing")
		return
	var crossing_gate_seen := {"outbound": false, "return": false}
	var crossing_gate: Node3D = null
	var crossing_gate_anchor := Vector2i(-1, -1)
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) != "Gate":
			continue
		var anchor := SmokeHelpers.footprint_anchor(node as Node3D)
		if crossing_gate == null or anchor.y < crossing_gate_anchor.y:
			crossing_gate = node as Node3D
			crossing_gate_anchor = anchor
	if crossing_gate == null:
		_fail("no live North Gate view for the seeded-gate crossing")
		return
	var crossing_target := Vector2(crossing_gate_anchor.x + 0.5, float(crossing_gate_anchor.y - 6) + 0.5)
	var crossing_worker := _unit_view(4)
	if crossing_worker == null:
		_fail("the crossing scout view is missing")
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, Vector2(crossing_worker.global_position.x, crossing_worker.global_position.z)),
		MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), camera):
		_fail("the crossing selection jump never settled the camera")
		return
	_mouse_click(camera.unproject_position(crossing_worker.global_position), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return main.selected_ids == [4] and int(main.selected_building_id) == -1,
			5.0, "real click did not select only the crossing scout"):
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, crossing_target), MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), camera):
		_fail("the crossing target jump never settled the camera")
		return
	var gate_crossing_revision := int(GrusBridge.command_feedback_revision())
	_mouse_click(camera.unproject_position(Vector3(crossing_target.x, 0.0, crossing_target.y)), MOUSE_BUTTON_RIGHT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > gate_crossing_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "the exterior crossing move was not accepted by the sim"):
		return
	if not await _wait_until(func():
			var snap: Dictionary = GrusBridge.unit_task_snapshot(4)
			var sim_pos := Vector2(float(snap.get("pos_x", 0.0)), float(snap.get("pos_y", 0.0)))
			if Vector2i(floori(sim_pos.x), floori(sim_pos.y)) == crossing_gate_anchor:
				crossing_gate_seen["outbound"] = true
			return sim_pos.distance_to(crossing_target) < 1.5,
			30.0, "the scout never arrived at the exterior objective past the North Gate"):
		return
	if not bool(crossing_gate_seen["outbound"]):
		_fail("the outbound exterior crossing never occupied the selected North Gate cell %s: %s" % [
			str(crossing_gate_anchor), str(GrusBridge.unit_task_snapshot(4))])
		return
	var exterior_snap: Dictionary = GrusBridge.unit_task_snapshot(4)
	if float(exterior_snap.get("pos_y", 0.0)) >= float(crossing_gate_anchor.y):
		_fail("the scout never actually crossed north of the seeded Gate row: %s" % [exterior_snap])
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, home_cell), MOUSE_BUTTON_LEFT)
	if not await SmokeHelpers.camera_settled(get_tree(), camera):
		_fail("the crossing return jump never settled the camera")
		return
	var gate_return_revision := int(GrusBridge.command_feedback_revision())
	_mouse_click(camera.unproject_position(Vector3(home_cell.x, 0.0, home_cell.y)), MOUSE_BUTTON_RIGHT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > gate_return_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			10.0, "the return crossing move was not accepted by the sim"):
		return
	if not await _wait_until(func():
			var snap: Dictionary = GrusBridge.unit_task_snapshot(4)
			var sim_pos := Vector2(float(snap.get("pos_x", 0.0)), float(snap.get("pos_y", 0.0)))
			if Vector2i(floori(sim_pos.x), floori(sim_pos.y)) == crossing_gate_anchor:
				crossing_gate_seen["return"] = true
			return int(snap.get("move_goal_x", -1)) < 0 \
				and sim_pos.distance_to(home_cell) < 1.5,
			30.0, "the scout never returned inside the North Gate"):
		return
	if not bool(crossing_gate_seen["return"]):
		_fail("the return crossing never occupied the selected North Gate cell %s: %s" % [
			str(crossing_gate_anchor), str(GrusBridge.unit_task_snapshot(4))])
		return
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not restore sim speed after the seeded-Gate crossing")
		return
	var clear_after_crossing := _clear_click_point(viewport_size, main)
	if clear_after_crossing != Vector2.INF:
		_mouse_click(clear_after_crossing, MOUSE_BUTTON_LEFT)
		await get_tree().process_frame

	# Hide transition: exploration persists as state 1 tiles — same exact
	# buffer contract on the other side of the reveal.
	var fog_snap_hidden := await _settled_fog_snapshot("hidden")
	if fog_snap_hidden.is_empty() or not _assert_fog_overlay("hidden", fog_snap_hidden):
		return

	# Window A — Paused settle for the rendered-state contract: at 20x every
	# living unit is a vision origin and gather cycles keep workers moving,
	# so ANY unpaused frame lets legitimate vision churn rewrite fog states
	# and marker positions mid-comparison. Pausing settles every contributor
	# at once for the pixel/marker/drawn-position asserts.
	GrusBridge.set_paused(true)
	for _frame in 3:
		await get_tree().process_frame
	var rendered_snap: Dictionary = await _settled_fog_snapshot("rendered")
	var rendered_ok := false
	if not rendered_snap.is_empty():
		rendered_ok = await _assert_minimap_rendered_state("post-scout", minimap, rendered_snap)
	GrusBridge.set_paused(false)
	if not rendered_ok:
		return

	# Window B — Playing: the honest input-coverage half. The controller
	# suppresses gameplay dispatch outside Playing, so these clicks MUST
	# run unpaused — delivered while Paused they could never leak a command
	# and the verdict below would be vacuous. BOTH observers must confirm
	# Playing before the first probe: the bridge flips at unpause but the
	# controller caches _session_phase in its own _process refresh, so a
	# click squeezed between them hits the still-Paused dispatch gate and
	# proves nothing.
	if not await _wait_until(func() -> bool:
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing" \
				and str(main.get("_session_phase")) == "Playing",
			5.0, "bridge and controller never both observed Playing after resume"):
		return
	# Settle EVERY vision contributor before the click probes: slowing the
	# sim cannot stop a unit already mid-stride from crossing a cell
	# boundary, and gather cycles keep workers moving at any speed. Before
	# wave 1 the only contributors are the team-1 workers, so a real Stop
	# order parks them all — Idle with no move order they cannot drift, and
	# the fog payload becomes genuinely frozen while dispatch stays live.
	# Their pre-stop tasks are recorded and re-issued after Window C so the
	# defense/economy legs see the same gather cycles they were tuned on.
	var parked_orders := {}
	var contributor_ids := PackedInt32Array()
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		if view == null or int(node.get_meta("team_id", -1)) != 1:
			continue
		var contributor_id := int(node.get_meta("unit_id", -1))
		if contributor_id <= 0:
			continue
		var contributor_task: Dictionary = GrusBridge.unit_task_snapshot(contributor_id)
		if contributor_task.is_empty():
			# Synthetic probe views and non-worker units carry no
			# WorkerTask — neither is a sim contributor the stop can park.
			continue
		contributor_ids.append(contributor_id)
		parked_orders[contributor_id] = {
			"task": str(contributor_task.get("task", "")),
			"source": int(contributor_task.get("source", -1)),
			"building": int(contributor_task.get("building", -1)),
			"goal_x": int(contributor_task.get("move_goal_x", -1)),
			"goal_y": int(contributor_task.get("move_goal_y", -1)),
		}
	if contributor_ids.is_empty():
		_fail("no team-1 contributors found to settle for the minimap probes")
		return
	var settle_stop_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.stop_units(contributor_ids):
		_fail("could not queue the contributor settle stop")
		return
	if not await _wait_until(func() -> bool:
			return int(GrusBridge.command_feedback_revision()) > settle_stop_revision,
			10.0, "the contributor settle stop produced no sim verdict"):
		return
	# Settled means every contributor reads Idle with no live move goal and
	# holds its position across consecutive physics frames — the scout
	# settle's contract applied to the whole contributor set.
	var settle_positions := {}
	var settle_still := 0
	var settle_deadline := mini(Time.get_ticks_msec() + 15000, smoke_deadline)
	while Time.get_ticks_msec() < settle_deadline:
		var all_settled := true
		for contributor_id in contributor_ids:
			var task: Dictionary = GrusBridge.unit_task_snapshot(contributor_id)
			if task.is_empty() or str(task.get("task", "")) != "Idle" \
					or int(task.get("move_goal_x", -1)) >= 0:
				all_settled = false
				break
			var pos := Vector2(float(task.get("pos_x", 0.0)), float(task.get("pos_y", 0.0)))
			if settle_positions.has(contributor_id) and settle_positions[contributor_id] != pos:
				all_settled = false
			settle_positions[contributor_id] = pos
		if all_settled:
			settle_still += 1
			if settle_still >= 4:
				break
		else:
			settle_still = 0
		await get_tree().physics_frame
	if settle_still < 4:
		_fail("minimap probe contributors never settled after the stop")
		return
	# Nearly freeze the wave clock for the click span: the phase stays
	# Playing so dispatch stays live, and the parked contributors cannot
	# move at any speed — the slowdown only keeps a wave launch (and its
	# new vision origins) out of the probe window.
	if not GrusBridge.set_sim_speed(0.01):
		_fail("could not slow the sim for the minimap click probes")
		return
	var fog_probe_before: PackedInt32Array = GrusBridge.visibility_snapshot().get(
		"states", PackedInt32Array())
	# The monotonic visibility revision is the authoritative no-change
	# signal across the click span: endpoint packed-state equality reads
	# only the payload, while the revision moves on any effective Team-1
	# visibility/exploration change — the check the endpoint compare
	# alone cannot make.
	var visibility_rev_before := int(GrusBridge.visibility_revision())
	var feedback_revision := int(GrusBridge.command_feedback_revision())
	var click_at := _minimap_click_point(minimap, Vector2(20, 80))
	var press := InputEventMouseButton.new()
	press.button_index = MOUSE_BUTTON_LEFT
	press.position = click_at
	press.pressed = true
	# push_input drives the same Window->Viewport GUI routing an OS click
	# takes; parse_input_event's buffered path is unreliable at this depth in
	# headless runs.
	get_tree().root.push_input(press)
	var release := InputEventMouseButton.new()
	release.button_index = MOUSE_BUTTON_LEFT
	release.position = click_at
	release.pressed = false
	get_tree().root.push_input(release)
	await get_tree().process_frame
	await get_tree().process_frame
	# The camera is pitched down: the click must center the *viewed* ground
	# cell — where the view axis hits y=0 — computed from the logical
	# transform because `project_ray_*` read the physics-interpolated one.
	var forward := -camera.global_transform.basis.z.normalized()
	var ground_hit := camera.global_position + forward * (-camera.global_position.y / forward.y)
	if not Vector2(ground_hit.x, ground_hit.z).is_equal_approx(Vector2(20.5, 80.5)):
		_fail("minimap click did not center the clicked ground cell: %s" % [ground_hit])
		return
	# Independent normalized-frame probes: raw fractions of the visible
	# minimap rect, never routed through cell_to_global, so a scaling error
	# shared by the forward helper and the inverse _gui_input cannot round
	# trip unnoticed. Each fraction must center the cell that fraction
	# names under the live layout dims — center and a near-corner both.
	var probe_dims := SmokeHelpers.map_dims()
	var mm_rect := minimap.get_global_rect()
	for probe in [["center", Vector2(0.5, 0.5)], ["corner", Vector2(0.02, 0.98)]]:
		var norm: Vector2 = probe[1]
		SmokeHelpers.push_mouse_click(get_tree(),
			mm_rect.position + norm * mm_rect.size, MOUSE_BUTTON_LEFT)
		await get_tree().process_frame
		await get_tree().process_frame
		var probe_forward := -camera.global_transform.basis.z.normalized()
		var probe_hit := camera.global_position + probe_forward * (-camera.global_position.y / probe_forward.y)
		var want_cell := Vector2(
			floori(norm.x * float(probe_dims.x)) + 0.5,
			floori(norm.y * float(probe_dims.y)) + 0.5)
		if not Vector2(probe_hit.x, probe_hit.z).is_equal_approx(want_cell):
			_fail("minimap %s click at normalized %s centered %s, expected %s" % [
				probe[0], norm, Vector2(probe_hit.x, probe_hit.z), want_cell])
			return
	if not GrusBridge.set_sim_speed(20.0):
		_fail("failed to restore sim speed after the minimap probes")
		return
	# Post-click drain BEFORE any verdict: a command a click leaked applies
	# on the next fixed step, so its revision bump — and any fog reveal it
	# causes — only lands after ticks pass. Ten genuinely post-click ticks
	# at full speed cover both the leak check and the deferred-reveal
	# window the fog compare below must include. (SimTick advances during
	# Paused as well as Playing — advance_sim increments before step_tick's
	# phase gate — so the tick baseline is only meaningful once captured
	# here, after the clicks.)
	var leak_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_ticks(leak_tick0, 10, 10.0):
		_fail("the sim never drained after the minimap probes")
		return
	# No-reveal verdict, taken only after the drain: every contributor was
	# verified Idle with no move order before the clicks and cannot have
	# moved since, so the fog payload must be bit-identical across the
	# whole click-plus-drain span — a single flipped cell is click-caused,
	# never legitimate vision churn.
	var fog_probe_after: PackedInt32Array = GrusBridge.visibility_snapshot().get(
		"states", PackedInt32Array())
	if fog_probe_after != fog_probe_before:
		_fail("minimap camera clicks changed the fog payload")
		return
	if int(GrusBridge.visibility_revision()) != visibility_rev_before:
		_fail("minimap camera clicks changed the visibility revision")
		return
	if int(GrusBridge.command_feedback_revision()) != feedback_revision:
		_fail("minimap click leaked a gameplay command")
		return

	# Window C — Paused settle for the post-input rendered-state assert.
	# The settled-contributor no-reveal compare above only covers the
	# click-plus-drain span itself; re-running the full rendered contract
	# after real input proves the fog/marker pipeline is still end-to-end
	# consistent once contributors resume — pixels, texture, drawn
	# positions.
	GrusBridge.set_paused(true)
	for _frame in 3:
		await get_tree().process_frame
	var rendered_snap_after: Dictionary = await _settled_fog_snapshot("post-click")
	var rendered_after_ok := false
	if not rendered_snap_after.is_empty():
		rendered_after_ok = await _assert_minimap_rendered_state("post-click", minimap, rendered_snap_after)
	GrusBridge.set_paused(false)
	if not rendered_after_ok:
		return

	# Re-issue the orders the contributor settle parked: the defense and
	# economy legs below were tuned on these workers cycling their gather
	# sources, so leaving them Idle would starve the scrap ledger their
	# placement costs assume. Gather sources resume the full cycle; a
	# recorded move goal re-issues its destination cell. A restore is
	# issued only where it is still valid — the unit must still answer a
	# task snapshot and the record must name a restorable order — and the
	# drained state must then read back the recorded task exactly: a
	# silently dropped or redirected order would starve those legs
	# without a named failure here.
	#
	# Each restore is issued ALONE and must publish its own accepted
	# verdict before the next is queued: apply_pending_commands emits one
	# feedback revision per drained batch carrying only the LAST command's
	# text, so batching the restores would leave every verdict but the
	# last uncertified — and a worker already standing inside its recorded
	# goal cell would satisfy the post-drain state read even if its move
	# had been rejected. Three probes ahead of the loop pin the verdict
	# channel on this same unit-command path, each awaiting its own
	# feedback revision and requiring an exact verdict string: a move to
	# the probe unit's own demonstrably unreserved cell is the
	# already-satisfied goal — accepted with an empty route, the only
	# verdict consistent with a post-probe idle read; a bogus
	# out-of-bounds move must surface the exact unreachable verdict; and
	# an unknown unit id must surface the exact missing-unit verdict — a
	# negative case proving the channel reports distinct reject kinds
	# instead of a generic non-accept. All are state no-ops for the
	# restores below, which still own the real orders. The probes are
	# mandatory whenever a parked contributor can host one — Idle
	# records qualify too, since the verdict channel does not care which
	# order the unit carried. "Demonstrably unreserved" mirrors the
	# Move seeding: no other visible unit stands on the cell (the
	# position snapshot applies the same team-1 visibility rule as
	# unit_counts_as_occupancy) and no same-team unit already routes
	# its MoveOrder goal there — production reserves goals only for
	# the issuer's own team, so foreign route intent never counts; the
	# post-probe read below still fails loudly if some unobservable
	# reservation slipped through.
	var snapshots := {}
	var positions := {}
	var unit_teams := {}
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view_id := int(node.get_meta("unit_id", -1))
		if view_id <= 0:
			continue
		unit_teams[view_id] = int(node.get_meta("team_id", -1))
		var pos_snap: Dictionary = GrusBridge.unit_position_snapshot(view_id)
		if not pos_snap.is_empty():
			positions[view_id] = pos_snap
		var view_snap: Dictionary = GrusBridge.unit_task_snapshot(view_id)
		if not view_snap.is_empty():
			snapshots[view_id] = view_snap
	var probe_unit := -1
	var probe_cell := Vector2i.ZERO
	for unit_id in parked_orders:
		var snap: Dictionary = snapshots.get(int(unit_id), {})
		if snap.is_empty():
			continue
		var cell := Vector2i(
			int(floor(float(snap.get("pos_x", 0.0)))),
			int(floor(float(snap.get("pos_y", 0.0)))))
		var reserved := false
		for other_id in positions:
			if int(other_id) == int(unit_id):
				continue
			var other_pos: Dictionary = positions[other_id]
			if Vector2i(
					int(floor(float(other_pos.get("pos_x", 0.0)))),
					int(floor(float(other_pos.get("pos_y", 0.0))))) == cell:
				reserved = true
				break
		for other_id in snapshots:
			if reserved or int(other_id) == int(unit_id):
				continue
			# Production reserves a MoveOrder goal only for the issuer's
			# own team — move_goal_counts_as_occupancy treats a foreign
			# goal as private intent that never seeds a reject, so a
			# visible foreign unit's route cannot block this cell. Only
			# same-team goals count here, mirroring that rule exactly.
			if int(unit_teams.get(int(other_id), -1)) \
					!= int(unit_teams.get(int(unit_id), -1)):
				continue
			var other: Dictionary = snapshots[other_id]
			var goal_x := int(other.get("move_goal_x", -1))
			var goal_y := int(other.get("move_goal_y", -1))
			if goal_x >= 0 and goal_y >= 0 and Vector2i(goal_x, goal_y) == cell:
				reserved = true
				break
		if not reserved:
			probe_unit = int(unit_id)
			probe_cell = cell
			break
	if probe_unit <= 0:
		_fail("no parked contributor offers a demonstrably unreserved probe cell")
		return
	var own_cell := Vector2(probe_cell.x + 0.5, probe_cell.y + 0.5)
	var probe_verdicts := PackedStringArray()
	var probe_rev := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([probe_unit]), own_cell):
		_fail("could not queue the already-in-goal verdict probe")
		return
	if not await _wait_until(func() -> bool:
			return int(GrusBridge.command_feedback_revision()) > probe_rev, 10.0,
			"the already-in-goal probe never published a verdict"):
		return
	probe_verdicts.append(str(GrusBridge.command_feedback()))
	if str(GrusBridge.command_feedback()) != "Command accepted for 1 unit(s)":
		_fail("the already-in-goal probe was not accepted: %s" % GrusBridge.command_feedback())
		return
	# The accepted verdict alone cannot certify a no-op: an unobserved
	# reservation can redirect the move onto a neighbor slot, and at the
	# 20x speed restored above that route can finish before this
	# snapshot — a completed move leaves no live goal either, so the
	# goal read alone would pass even though the worker moved. Require
	# the full idle signature instead: a live snapshot, an Idle task,
	# no move goal, and the authoritative position untouched. Any
	# residual unobservable reservation (a same-team goal the bridge
	# does not expose, a unit spawning mid-window) now fails loudly
	# here rather than passing silently.
	var probe_before: Dictionary = snapshots.get(probe_unit, {})
	var after_probe: Dictionary = GrusBridge.unit_task_snapshot(probe_unit)
	if after_probe.is_empty():
		_fail("the probe unit %d no longer answers a task snapshot" % probe_unit)
		return
	if str(after_probe.get("task", "")) != "Idle" \
			or int(after_probe.get("move_goal_x", -1)) >= 0:
		_fail("the already-in-goal probe left live work on unit %d: %s" % [
			probe_unit, after_probe])
		return
	if float(after_probe.get("pos_x", -1.0)) != float(probe_before.get("pos_x", -2.0)) \
			or float(after_probe.get("pos_y", -1.0)) != float(probe_before.get("pos_y", -2.0)):
		_fail("the already-in-goal probe moved unit %d off %s: %s" % [
			probe_unit, probe_before, after_probe])
		return
	probe_rev = int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([probe_unit]), Vector2(-999.0, -999.0)):
		_fail("could not queue the restore-rejection probe")
		return
	if not await _wait_until(func() -> bool:
			return int(GrusBridge.command_feedback_revision()) > probe_rev, 10.0,
			"the restore-rejection probe never published a verdict"):
		return
	probe_verdicts.append(str(GrusBridge.command_feedback()))
	var want_unreachable := "Destination unreachable for 1 unit(s)"
	if str(GrusBridge.command_feedback()) != want_unreachable:
		_fail("restore-rejection verdict was %s" % GrusBridge.command_feedback())
		return
	probe_rev = int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([99999999]), own_cell):
		_fail("could not queue the missing-unit verdict probe")
		return
	if not await _wait_until(func() -> bool:
			return int(GrusBridge.command_feedback_revision()) > probe_rev, 10.0,
			"the missing-unit probe never published a verdict"):
		return
	probe_verdicts.append(str(GrusBridge.command_feedback()))
	var want_missing := "Command: 0 accepted, 0 unreachable, 0 not owned, 1 missing"
	if str(GrusBridge.command_feedback()) != want_missing:
		_fail("missing-unit verdict was %s" % GrusBridge.command_feedback())
		return
	print("SMOKE_RESTORE_PROBES unit=%d cell=%s verdicts=%s" % [
		probe_unit, str(probe_cell), str(probe_verdicts)])
	# The live probes certify the verdict channel; this block certifies
	# the guard itself — through the identical production path. The
	# restore loop's post-drain decision for every issued restore IS
	# _restore_outcome_error (the per-command pre-drain verdict gate
	# stays for fail-fast), so these synthetic drives exercise the same
	# composed verdict-then-state judgment the loop applies, on
	# outcomes the live window cannot stage. An already-satisfied move goal (the
	# unit stands on the recorded cell, so a clean accept installs no
	# route and reads back "arrived") paired with a REJECTED verdict
	# must fail: the verdict gate fires before the state read. The same
	# record with a clean accept and an arrived snapshot must pass —
	# and a redirected live goal must fail — proving the guard
	# discriminates instead of failing everything or passing vacuously.
	var sat_cell := Vector2i(11, 17)
	var sat_rec := {
		"task": "Idle", "source": -1,
		"goal_x": sat_cell.x, "goal_y": sat_cell.y}
	var sat_arrived := {
		"task": "Idle", "source": -1,
		"move_goal_x": -1, "move_goal_y": -1,
		"pos_x": float(sat_cell.x) + 0.5, "pos_y": float(sat_cell.y) + 0.5}
	if _restore_outcome_error(sat_rec, "Destination unreachable for 1 unit(s)", sat_arrived) == "":
		_fail("restore guard passed an already-satisfied goal with a rejected verdict")
		return
	if _restore_outcome_error(sat_rec, "Command accepted for 1 unit(s)", sat_arrived) != "":
		_fail("restore guard rejected an already-satisfied goal with a clean accept")
		return
	var sat_redirected := sat_arrived.duplicate()
	sat_redirected["move_goal_x"] = sat_cell.x + 1
	sat_redirected["move_goal_y"] = sat_cell.y
	if _restore_outcome_error(sat_rec, "Command accepted for 1 unit(s)", sat_redirected) == "":
		_fail("restore guard passed a redirected move goal")
		return
	print("SMOKE_RESTORE_GUARD satisfied+rejected=fail satisfied+accepted=pass redirected=fail")
	# Each issued restore's published verdict is recorded here so the
	# post-drain read-back below judges it through _restore_outcome_error
	# — the same composed decision the synthetic probes above drive.
	var restore_verdicts := {}
	for unit_id in parked_orders:
		var rec: Dictionary = parked_orders[unit_id]
		var task := str(rec.get("task", ""))
		var source := int(rec.get("source", -1))
		var goal_x := int(rec.get("goal_x", -1))
		# Gather cycles restore through Gather and a plain move order
		# through Move; Idle needs nothing re-issued. Construction
		# assignments — and any other recorded task without a restore
		# path — fail loudly rather than silently dropping the
		# contributor's assignment.
		if task == "ToConstruction" or task == "Constructing" \
				or (source <= 0 and goal_x < 0 and task != "Idle"):
			_fail("parked contributor %d held unrestorable task %s (building %d)" % [
				unit_id, task, int(rec.get("building", -1))])
			return
		if source <= 0 and goal_x < 0:
			continue
		if GrusBridge.unit_task_snapshot(unit_id).is_empty():
			_fail("parked contributor %d no longer answers a task snapshot" % unit_id)
			return
		var restore_rev := int(GrusBridge.command_feedback_revision())
		var queued := false
		if source > 0:
			queued = GrusBridge.gather(PackedInt32Array([unit_id]), source)
		else:
			queued = GrusBridge.move_units(PackedInt32Array([unit_id]),
				Vector2(float(goal_x) + 0.5, float(rec.get("goal_y", -1)) + 0.5))
		if not queued:
			_fail("could not queue the restore order for contributor %d" % unit_id)
			return
		if not await _wait_until(func() -> bool:
				return int(GrusBridge.command_feedback_revision()) > restore_rev, 10.0,
				"contributor %d restore never published a verdict" % unit_id):
			return
		# This command's own verdict, kept for the post-drain outcome
		# below; the pre-drain gate still fails fast on a rejection.
		var verdict := str(GrusBridge.command_feedback())
		restore_verdicts[unit_id] = verdict
		var verdict_err := _restore_verdict_error(verdict)
		if verdict_err != "":
			_fail("contributor %d restore %s" % [unit_id, verdict_err])
			return
	var restore_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_ticks(restore_tick0, 3, 5.0):
		_fail("the restored contributor orders never drained a tick")
		return
	# Exact restored task state, read back per contributor after the drain:
	# a gather restore must name the recorded source again (ToSource /
	# Gathering / ToDropoff all report it), a move restore must hold the
	# recorded goal cell — or have already completed inside it — and an
	# Idle record must still be Idle with no order. The batch feedback
	# verdict cannot certify this per unit: one drained batch publishes
	# only its last command's text.
	for unit_id in parked_orders:
		var rec: Dictionary = parked_orders[unit_id]
		var restored: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
		# Issued restores are judged by _restore_outcome_error — the
		# same composed verdict-then-state decision the synthetic probes
		# drive — so production and the probes share one guard path. The
		# verdict was already gated per command before the drain; the
		# outcome re-judges the recorded string inside that shared path.
		# Pure-Idle records issued no command and carry no verdict, so
		# only the state read-back applies to them.
		var outcome_err := ""
		if restore_verdicts.has(unit_id):
			outcome_err = _restore_outcome_error(
				rec, str(restore_verdicts[unit_id]), restored)
		else:
			outcome_err = _restore_state_error(rec, restored)
		if outcome_err != "":
			_fail("restored contributor %d %s" % [unit_id, outcome_err])
			return

	# The corner probe just landed the camera on a distant edge sector —
	# fog-hidden terrain included — so the opt-in real-render capture takes
	# its evidence here, after resume so it records Playing presentation.
	if SmokeHelpers.capture_enabled():
		var sector_capture := await SmokeHelpers.capture_frame(get_tree(), "smoke-minimap-edge-sector")
		if not sector_capture.is_empty():
			_fail(sector_capture)
			return

	if not GrusBridge.set_sim_speed(1.0):
		_fail("failed to restore sim speed")
		return

	# Defense placement runs through the visible build buttons and real world
	# input. The minimap leg left the camera on the southwest corner where the
	# re-laid-out bottom cards now cover Worker 1; recenter through the same
	# real minimap path first, then click the unit at the clear viewport centre.
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, Vector2(unit_one.global_position.x, unit_one.global_position.z)),
		MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	_mouse_click(camera.unproject_position(unit_one.global_position), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if not _ring(unit_one).visible:
		_fail("defense placement smoke could not select Worker 1")
		return
	var building_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {})
	for listed_kind in ["Wall", "Gate", "GunTurret"]:
		var entry: Dictionary = building_catalogue.get(listed_kind, {})
		var catalogue_button := get_node("Main/HUD/CommandPanel/BuildGrid/%sButton" % listed_kind) as Button
		if entry.is_empty() or catalogue_button == null:
			_fail("%s build button/catalogue entry is missing" % listed_kind)
			return
		if not catalogue_button.tooltip_text.contains("Build:") \
				or not catalogue_button.tooltip_text.contains(str(int(entry.get("scrap", 0)))):
			_fail("%s build button does not display its catalogue cost/time: %s" % [listed_kind, catalogue_button.tooltip_text])
			return

	# Queue an ordinary building, then choose another City build mode before
	# the authoritative result arrives. The older acceptance must not replace
	# the player's newer mode or its status text. Both tiles are in City, so no
	# hidden cross-category click and no frame yield between the world click
	# and the replacement tile click.
	var bunkhouse_button := get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button
	if not await _arm_defense(main, bunkhouse_button, "Bunkhouse"):
		return
	var stale_anchor := _defense_placement_anchor(1, "Bunkhouse")
	if stale_anchor.x < 0:
		_fail("could not find a valid Bunkhouse anchor for the stale-response probe")
		return
	var buildings_before_stale := get_tree().get_nodes_in_group("building_views").size()
	SmokeHelpers.push_mouse_click(get_tree(),
		camera.unproject_position(Vector3(stale_anchor.x + 0.25, 0.0, stale_anchor.y + 0.25)),
		MOUSE_BUTTON_LEFT)
	if str(main.get("_placement_kind")) != "Bunkhouse":
		_fail("ordinary placement cancelled before its authoritative response")
		return
	var depot_button := get_node("Main/HUD/CommandPanel/BuildGrid/DepotButton") as Button
	SmokeHelpers.push_mouse_click(get_tree(), depot_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	var depot_selection_status := command_status.text
	if str(main.get("_placement_kind")) != "Depot" or not depot_selection_status.begins_with("Placing Depot"):
		_fail("the newer Depot selection did not replace the pending Bunkhouse placement")
		return
	if not await _wait_until(
			func(): return get_tree().get_nodes_in_group("building_views").size() == buildings_before_stale + 1 \
				and main.get("_pending_placement_requests").is_empty(),
			10.0, "queued Bunkhouse was not authoritatively accepted"):
		return
	if str(main.get("_placement_kind")) != "Depot" or command_status.text != depot_selection_status:
		_fail("the old Bunkhouse acceptance overrode the newer Depot selection")
		return

	# With no later selection, an ordinary placement remains armed while
	# queued, then cancels only after its authoritative acceptance.
	if not await _arm_defense(main, bunkhouse_button, "Bunkhouse"):
		return
	var one_shot_anchor := _defense_placement_anchor(1, "Bunkhouse")
	if one_shot_anchor.x < 0:
		_fail("could not find a second valid Bunkhouse anchor for the one-shot probe")
		return
	var buildings_before_one_shot := get_tree().get_nodes_in_group("building_views").size()
	SmokeHelpers.push_mouse_click(get_tree(),
		camera.unproject_position(Vector3(one_shot_anchor.x + 0.25, 0.0, one_shot_anchor.y + 0.25)),
		MOUSE_BUTTON_LEFT)
	if str(main.get("_placement_kind")) != "Bunkhouse":
		_fail("ordinary Bunkhouse placement cancelled before authoritative acceptance")
		return
	if not await _wait_until(
			func(): return get_tree().get_nodes_in_group("building_views").size() == buildings_before_one_shot + 1 \
				and main.get("_pending_placement_requests").is_empty() \
				and str(main.get("_placement_kind")) == "",
			10.0, "ordinary Bunkhouse placement did not cancel after authoritative acceptance"):
		return

	# Back while an authoritative placement result is still pending: Back must
	# bump the request generation and clear the ghost at once, the old
	# acceptance must not rearm or overwrite the newer Wall mode reached
	# through real category/tile clicks, and the accepted site must persist.
	# A Wall keeps the pending site cheap so the later one-turret stock probe
	# still starts with the stock it expects.
	if not await _arm_defense(main, wall_tile, "Wall"):
		return
	var pending_anchor := _defense_placement_anchor(1, "Wall")
	if pending_anchor.x < 0:
		_fail("could not find a valid Wall anchor for the Back-pending probe")
		return
	var pending_screen := camera.unproject_position(
		Vector3(pending_anchor.x + 0.25, 0.0, pending_anchor.y + 0.25))
	var pending_hover := InputEventMouseMotion.new()
	pending_hover.position = pending_screen
	get_tree().root.push_input(pending_hover)
	await get_tree().process_frame
	await get_tree().process_frame
	if not (main.get("_preview_box") as Node3D).visible:
		_fail("placement ghost was not visible before the Back-pending probe")
		return
	var buildings_before_pending := get_tree().get_nodes_in_group("building_views").size()
	var pending_generation := int(main.get("_placement_generation"))
	SmokeHelpers.push_mouse_click(get_tree(), pending_screen, MOUSE_BUTTON_LEFT)
	if (main.get("_pending_placement_requests") as Array).is_empty() \
			or str(main.get("_placement_kind")) != "Wall":
		_fail("Back-pending probe did not queue a Wall placement")
		return
	var back_revision := int(GrusBridge.command_feedback_revision())
	# No frame yield between the queued world click and the newer Wall mode:
	# the authoritative result is still pending when Wall arms.
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if str(main.get("_placement_kind")) != "" \
			or int(main.get("_placement_generation")) <= pending_generation \
			or (main.get("_preview_box") as Node3D).visible:
		_fail("Back did not immediately bump the generation and clear the ghost")
		return
	if str(main.get("_menu")) != "root" or get_viewport().gui_get_focus_owner() != defense_button:
		_fail("Back from the pending placement did not restore root and Defense focus")
		return
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	SmokeHelpers.push_mouse_click(get_tree(), wall_tile.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if str(main.get("_placement_kind")) != "Wall" \
			or (main.get("_pending_placement_requests") as Array).is_empty() \
			or int(GrusBridge.command_feedback_revision()) != back_revision:
		_fail("the newer Wall mode did not take over while the old placement result was pending: menu=%s placement=%s pending=%d revision=%d->%d" % [
			main.get("_menu"), main.get("_placement_kind"),
			(main.get("_pending_placement_requests") as Array).size(),
			back_revision, int(GrusBridge.command_feedback_revision())])
		return
	var wall_status := command_status.text
	if not wall_status.begins_with("Placing Wall") \
			or str(main.get("_menu")) != "defense" or not back_button.is_visible_in_tree():
		_fail("Back-pending navigation did not land on Defense with Wall armed: %s" % wall_status)
		return
	if not await _wait_until(
			func(): return get_tree().get_nodes_in_group("building_views").size() == buildings_before_pending + 1 \
				and main.get("_pending_placement_requests").is_empty(),
			10.0, "the old Wall placement was not authoritatively accepted"):
		return
	if str(main.get("_placement_kind")) != "Wall" or not wall_tile.button_pressed \
			or command_status.text != wall_status or str(main.get("_menu")) != "defense" \
			or get_tree().get_nodes_in_group("building_views").size() != buildings_before_pending + 1:
		_fail("the old Wall acceptance rearmed, overwrote Wall or dropped the accepted site: placement=%s status=%s" % [
			main.get("_placement_kind"), command_status.text])
		return

	var ids_before_defense_placements := SmokeHelpers.building_ids(get_tree())
	for defense_kind in ["Wall", "Gate"]:
		var build_button := get_node("Main/HUD/CommandPanel/BuildGrid/%sButton" % defense_kind) as Button
		if not await _arm_defense(main, build_button, defense_kind):
			return
		for _placement in range(2):
			var anchor := _defense_placement_anchor(1, defense_kind)
			if anchor.x < 0:
				_fail("could not find a valid %s anchor near the live Worker view" % defense_kind)
				return
			if not await _place_defense_at(main, camera, defense_kind, anchor):
				return
		if defense_kind == "Wall":
			var cancel_anchor := _defense_placement_anchor(1, defense_kind)
			if cancel_anchor.x < 0:
				_fail("could not find open ground for the right-click cancellation probe")
				return
			var status_before_right_click := command_status.text
			var revision_before_right_click := int(GrusBridge.command_feedback_revision())
			SmokeHelpers.push_mouse_click(get_tree(),
				camera.unproject_position(Vector3(cancel_anchor.x + 0.25, 0.0, cancel_anchor.y + 0.25)),
				MOUSE_BUTTON_RIGHT)
			for _frame in range(5):
				await get_tree().physics_frame
			if str(main.get("_placement_kind")) != "" \
					or int(GrusBridge.command_feedback_revision()) != revision_before_right_click \
					or command_status.text != status_before_right_click \
					or str(main.get("_menu")) != "defense" \
					or not back_button.is_visible_in_tree():
				_fail("right-click while placing did not cancel without a contextual command or closed the submenu")
				return

	# HPA-291/HPA-697: an unfinished building renders the shared painted
	# construction-site sprite until Rust pushes complete — the freshest
	# Gate (8s build) is still mid-construction here.
	var freshest_gate: Node3D = null
	var freshest_gate_bid := -1
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) != "Gate":
			continue
		var node_id := int(node.get_meta("building_id", -1))
		if node_id > freshest_gate_bid and not ids_before_defense_placements.has(node_id):
			freshest_gate = node as Node3D
			freshest_gate_bid = node_id
	if freshest_gate == null:
		_fail("placed Gate view is missing for the construction-site check")
		return
	if not await _wait_until(func():
			return freshest_gate.get_node_or_null("Model") != null, 5.0,
			"placed Gate view never attached its construction model"):
		return
	var freshest_gate_id := int(freshest_gate.get_meta("building_id"))
	var gate_site_error := SmokeHelpers.building_model_error(freshest_gate, "Gate", false)
	if bool(GrusBridge.building_snapshot(freshest_gate_id).get("complete", false)) \
				or not gate_site_error.is_empty():
		_fail("unfinished Gate does not show the generic construction site: %s" % gate_site_error)
		return
	# Opt-in real-render evidence of the shared construction-site sprite.
	var site_capture := await SmokeHelpers.capture_frame(get_tree(), "construction-site")
	if not site_capture.is_empty():
		_fail(site_capture)
		return

	# Ghost clarity: arming a Gun Turret shows its painted sprite and the
	# catalogue range ring immediately; the footprint tint answers validity
	# (green valid, red blocked) and Esc hides the whole ghost.
	var gun_turret_button := get_node("Main/HUD/CommandPanel/BuildGrid/GunTurretButton") as Button
	if not await _arm_defense(main, gun_turret_button, "GunTurret"):
		return
	var ghost_root := get_node("Main/PlacementPreview") as Node3D
	var ghost_footprint := get_node("Main/PlacementPreview/Footprint") as MeshInstance3D
	var ghost_sprite := get_node("Main/PlacementPreview/Body/Sprite") as Sprite3D
	var ghost_ring := get_node("Main/PlacementPreview/Body/RangeRing") as MeshInstance3D
	var ghost_range_label := get_node("Main/PlacementPreview/Body/RangeLabel") as Label3D
	var ghost_range_chip := get_node("Main/PlacementPreview/Body/RangeChip") as Sprite3D
	if not ghost_root.visible or not ghost_footprint.visible:
		_fail("arming Gun Turret did not show the placement ghost immediately")
		return
	# Recenter through the real minimap click so the RC-relative anchor search
	# runs on a known on-screen framing rather than the previous leg's camera.
	var ghost_rc_view := _building_view(1)
	var ghost_minimap := get_node("Main/HUD/Minimap") as Control
	SmokeHelpers.push_mouse_click(get_tree(), _minimap_click_point(ghost_minimap,
		Vector2(ghost_rc_view.global_position.x, ghost_rc_view.global_position.z)), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if not await SmokeHelpers.camera_settled(get_tree(), camera):
		_fail("the ghost leg's minimap recenter never settled the camera")
		return
	var ghost_anchor := SmokeHelpers.ring_anchor("GunTurret", ghost_rc_view,
		camera, get_node("Main/HUD"))
	if ghost_anchor.x < 0:
		_fail("no valid on-screen GunTurret cell for the ghost leg")
		return
	var ghost_motion := InputEventMouseMotion.new()
	ghost_motion.position = camera.unproject_position(
		Vector3(ghost_anchor.x + 0.25, 0.0, ghost_anchor.y + 0.25))
	get_tree().root.push_input(ghost_motion)
	await get_tree().process_frame
	await get_tree().process_frame
	var valid_ghost_preview: Dictionary = GrusBridge.placement_preview(
		"GunTurret", ghost_anchor.x, ghost_anchor.y)
	var ghost_material := ghost_footprint.material_override as StandardMaterial3D
	if not bool(valid_ghost_preview.get("valid", false)) \
			or not ghost_footprint.visible or ghost_material == null \
			or not (ghost_material.albedo_color.g > 0.7 and ghost_material.albedo_color.r < 0.5):
		_fail("valid GunTurret ghost is not the green footprint: %s" % [
			ghost_material.albedo_color if ghost_material != null else null])
		return
	if not is_equal_approx(ghost_footprint.position.y, 0.02):
		_fail("placement footprint y is %.3f; expected the flat quad at 0.02" % ghost_footprint.position.y)
		return
	var turret_entry: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get("GunTurret", {})
	var expected_range := float(turret_entry.get("range", 0.0))
	var expected_texture := BuildingView.painted_texture_path("GunTurret", "horizontal")
	if expected_range != 8.0 or expected_texture != "res://assets/structures/painted/gun_turret.png":
		_fail("catalogue GunTurret ghost data drifted: range=%f texture=%s" % [
			expected_range, expected_texture])
		return
	if ghost_sprite.texture == null \
			or ghost_sprite.texture.resource_path != expected_texture \
			or not ghost_sprite.visible \
			or not is_equal_approx(ghost_sprite.modulate.a, 0.6):
		_fail("ghost sprite is not the 60%% alpha %s: %s" % [
			expected_texture,
			ghost_sprite.texture.resource_path if ghost_sprite.texture != null else "<null>"])
		return
	var ring_mesh := ghost_ring.mesh as QuadMesh
	var ring_material := ghost_ring.material_override as ShaderMaterial
	var ring_footprint_half := Vector2.ZERO
	var ring_quad_half := Vector2.ZERO
	var ring_shader_range := 0.0
	var ring_thickness := 0.0
	var ring_dashes := 0.0
	var ring_color := Color.WHITE
	if ring_material != null:
		var raw_footprint_half = ring_material.get_shader_parameter("footprint_half")
		var raw_quad_half = ring_material.get_shader_parameter("quad_half")
		var raw_range = ring_material.get_shader_parameter("range")
		var raw_thickness = ring_material.get_shader_parameter("thickness")
		var raw_dashes = ring_material.get_shader_parameter("dashes")
		var raw_color = ring_material.get_shader_parameter("ring_color")
		if raw_footprint_half is Vector2:
			ring_footprint_half = raw_footprint_half
		if raw_quad_half is Vector2:
			ring_quad_half = raw_quad_half
		if raw_range is float or raw_range is int:
			ring_shader_range = float(raw_range)
		if raw_thickness is float or raw_thickness is int:
			ring_thickness = float(raw_thickness)
		if raw_dashes is float or raw_dashes is int:
			ring_dashes = float(raw_dashes)
		if raw_color is Color:
			ring_color = raw_color
	var ring_mesh_quad_half := Vector2.ZERO
	if ring_mesh != null:
		ring_mesh_quad_half = Vector2(
			ring_mesh.size.x * 0.5 * ghost_ring.scale.x,
			ring_mesh.size.y * 0.5 * ghost_ring.scale.z)
	var expected_footprint_half := Vector2(
		float(turret_entry.get("width", 0.0)) * 0.5,
		float(turret_entry.get("height", 0.0)) * 0.5)
	# The combat metric clamps the target point to the building rectangle;
	# express that same closest-point calculation around the footprint centre.
	var rectangle_distance := func(point: Vector2) -> float:
		var closest := Vector2(
			clampf(point.x, -expected_footprint_half.x, expected_footprint_half.x),
			clampf(point.y, -expected_footprint_half.y, expected_footprint_half.y))
		return closest.distance_to(point)
	var axial_point := Vector2(expected_footprint_half.x + expected_range, 0.0)
	var diagonal_point := expected_footprint_half + Vector2(1.0, 1.0).normalized() * expected_range
	var axial_distance := float(rectangle_distance.call(axial_point))
	var diagonal_distance := float(rectangle_distance.call(diagonal_point))
	if ring_mesh == null or ring_mesh.orientation != PlaneMesh.FACE_Y \
			or ring_material == null \
			or ring_shader_range <= 0.0 or not is_equal_approx(ring_shader_range, expected_range) \
			or not ring_footprint_half.is_equal_approx(expected_footprint_half) \
			or not ring_mesh_quad_half.is_equal_approx(ring_quad_half) \
			or axial_point.x > ring_quad_half.x + 0.001 \
			or diagonal_point.x > ring_quad_half.x + 0.001 \
			or diagonal_point.y > ring_quad_half.y + 0.001 \
			or absf(axial_distance - expected_range) > 0.001 \
			or absf(diagonal_distance - expected_range) > 0.001 \
			or ring_thickness <= 0.0 or ring_thickness > 0.06 or ring_dashes < 60.0 \
			or ring_color.g <= ring_color.r + 0.2 or ring_color.g <= ring_color.b + 0.2 \
			or ring_color.a < 0.5 \
			or not ghost_ring.visible \
			or not ghost_range_label.visible or ghost_range_label.text != "Range 8" \
			or not ghost_range_chip.is_visible_in_tree() or ghost_range_chip.texture == null \
			or not ghost_range_chip.billboard or not ghost_range_chip.no_depth_test \
			or not ghost_range_label.billboard or not ghost_range_label.no_depth_test \
			or ghost_range_chip.render_priority >= ghost_range_label.render_priority \
			or ghost_range_label.position.distance_to(ghost_range_chip.position) > 0.01:
		_fail("ghost range ring is not the fine green footprint-distance ring with a Range 8 chip: half=%s/%s quad=%s/%s range=%f axial=%f diagonal=%f thickness=%f dashes=%f color=%s label=%s chip=%s priority=%d/%d" % [
			ring_footprint_half, expected_footprint_half, ring_quad_half, ring_mesh_quad_half,
			ring_shader_range, axial_distance, diagonal_distance, ring_thickness, ring_dashes,
			ring_color, ghost_range_label.text, ghost_range_chip.texture != null,
			ghost_range_chip.render_priority, ghost_range_label.render_priority])
		return
	if ghost_material.render_priority <= 0 or ghost_sprite.render_priority <= 0 \
			or ring_material.render_priority <= 0:
		_fail("placement ghost does not sort above fog: footprint=%d sprite=%d ring=%d" % [
			ghost_material.render_priority, ghost_sprite.render_priority, ring_material.render_priority])
		return
	var ghost_sprite_rect := _node_projected_rect(camera, ghost_sprite)
	var ghost_chip_rect := _billboard_sprite_screen_rect(camera, ghost_range_chip)
	if not ghost_sprite_rect.has_area() or not ghost_chip_rect.has_area() \
			or ghost_chip_rect.intersects(ghost_sprite_rect):
		_fail("Range chip %s covers the ghost sprite %s" % [ghost_chip_rect, ghost_sprite_rect])
		return
	var ghost_blocked_cell := Vector2i(-1, -1)
	var ghost_blocked_screen := Vector2.ZERO
	var ghost_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	for radius in range(1, 9):
		for offset in [Vector2i(radius, 0), Vector2i(-radius, 0),
				Vector2i(0, radius), Vector2i(0, -radius),
				Vector2i(radius, radius), Vector2i(-radius, radius),
				Vector2i(radius, -radius), Vector2i(-radius, -radius)]:
			var candidate: Vector2i = ghost_anchor + offset
			var candidate_preview: Dictionary = GrusBridge.placement_preview(
				"GunTurret", candidate.x, candidate.y)
			if bool(candidate_preview.get("valid", true)):
				continue
			var world_point := Vector3(candidate.x + 0.25, 0.0, candidate.y + 0.25)
			if camera.is_position_behind(world_point):
				continue
			var screen := camera.unproject_position(world_point)
			if not Rect2(Vector2.ZERO, get_viewport().get_visible_rect().size).has_point(screen):
				continue
			if ghost_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(screen)):
				continue
			ghost_blocked_cell = candidate
			ghost_blocked_screen = screen
			break
		if ghost_blocked_cell.x >= 0:
			break
	if ghost_blocked_cell.x < 0:
		_fail("no on-screen blocked GunTurret cell for the ghost leg")
		return
	ghost_motion = InputEventMouseMotion.new()
	ghost_motion.position = ghost_blocked_screen
	get_tree().root.push_input(ghost_motion)
	await get_tree().process_frame
	await get_tree().process_frame
	ghost_material = ghost_footprint.material_override as StandardMaterial3D
	var blocked_preview: Dictionary = GrusBridge.placement_preview(
		"GunTurret", ghost_blocked_cell.x, ghost_blocked_cell.y)
	if bool(blocked_preview.get("valid", true)) \
			or not (ghost_material.albedo_color.r > 0.8 and ghost_material.albedo_color.g < 0.5):
		_fail("blocked GunTurret hover is not the red footprint: %s (preview=%s)" % [
			ghost_material.albedo_color, blocked_preview])
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func(): return str(main.get("_placement_kind")) == "",
			10.0, "Esc did not cancel the ghost leg's GunTurret placement"):
		return
	await get_tree().process_frame
	await get_tree().process_frame
	if ghost_root.visible or ghost_footprint.visible:
		_fail("Esc left the placement ghost visible: root=%s footprint=%s" % [
			ghost_root.visible, ghost_footprint.visible])
		return

	# Each preview is affordable against the current stockpile. Queue one
	# turret for another worker, then submit the visible-button placement before
	# the next fixed tick. The first spend makes the second command fail with
	# InsufficientResources, and the rejected ordinary mode must stay armed.
	if not await _arm_defense(main, gun_turret_button, "GunTurret"):
		return
	var turret_cost := int(building_catalogue.get("GunTurret", {}).get("scrap", 0))
	var current_scrap := int(GrusBridge.economy_snapshot().get("scrap", 0))
	if turret_cost <= 0 or current_scrap < turret_cost or current_scrap >= turret_cost * 2:
		_fail("delayed rejection probe expected stock for one turret only: scrap=%d cost=%d" % [current_scrap, turret_cost])
		return
	var spending_anchor := _defense_placement_anchor(2, "GunTurret")
	if spending_anchor.x < 0:
		_fail("could not find a valid pre-spend GunTurret anchor for Worker 2")
		return
	var spending_preview: Dictionary = GrusBridge.placement_preview("GunTurret", spending_anchor.x, spending_anchor.y)
	var reserved_footprints: Array[Rect2i] = [Rect2i(
		Vector2i(int(spending_preview.get("anchor_x", spending_anchor.x)), int(spending_preview.get("anchor_y", spending_anchor.y))),
		Vector2i(int(spending_preview.get("width", 1)), int(spending_preview.get("height", 1))))]
	var rejected_anchor := _defense_placement_anchor(1, "GunTurret", reserved_footprints)
	if rejected_anchor.x < 0:
		_fail("could not find a non-overlapping valid GunTurret anchor for the delayed rejection probe")
		return
	var rejected_preview: Dictionary = GrusBridge.placement_preview("GunTurret", rejected_anchor.x, rejected_anchor.y)
	if not bool(spending_preview.get("valid", false)) or not bool(rejected_preview.get("valid", false)):
		_fail("both turret previews must be valid before the queued spend executes")
		return
	var buildings_before_delayed_reject := get_tree().get_nodes_in_group("building_views").size()
	if not GrusBridge.place_building("GunTurret", spending_anchor.x, spending_anchor.y):
		_fail("pre-spend GunTurret command was not queued")
		return
	var feedback_before_delayed_reject := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(),
		camera.unproject_position(Vector3(rejected_anchor.x + 0.25, 0.0, rejected_anchor.y + 0.25)),
		MOUSE_BUTTON_LEFT)
	if str(main.get("_placement_kind")) != "GunTurret" \
			or int(GrusBridge.command_feedback_revision()) != feedback_before_delayed_reject:
		_fail("ordinary placement did not remain armed while awaiting delayed rejection")
		return
	if not await _wait_until(
			func(): return get_tree().get_nodes_in_group("building_views").size() == buildings_before_delayed_reject + 1 \
				and main.get("_pending_placement_requests").is_empty() \
				and command_status.text == "Can't build there: not enough resources",
			10.0, "preview-valid GunTurret placement was not retained after authoritative resource rejection"):
		return
	if str(main.get("_placement_kind")) != "GunTurret":
		_fail("authoritative placement rejection cancelled the ordinary GunTurret mode")
		return

	var phase_before_escape := str(GrusBridge.session_snapshot().get("phase", ""))
	var status_before_escape := command_status.text
	var revision_before_escape := int(GrusBridge.command_feedback_revision())
	if str(main.get("_placement_kind")) != "GunTurret" \
			or str(main.get("_menu")) != "defense" or not back_button.is_visible_in_tree():
		_fail("Esc chain does not start in Defense with GunTurret armed")
		return
	gun_turret_button.grab_focus()
	await get_tree().process_frame
	_key_tap(KEY_ESCAPE)
	# The Esc key flushes with the next process frame, so wait on the
	# placement mode clearing rather than a fixed physics-frame count that
	# slow windowed rendering can burn before the flush.
	if not await _wait_until(func():
			return str(main.get("_placement_kind")) == "",
			10.0, "Esc did not cancel GunTurret placement"):
		return
	for _frame in range(3):
		await get_tree().physics_frame
	if str(main.get("_placement_kind")) != "" \
			or phase_before_escape != "Playing" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing" \
			or str(main.get("_menu")) != "defense" or not back_button.is_visible_in_tree() \
			or not (get_node("Main/HUD/PauseButton") as Button).visible \
			or (get_node("Main/HUD/SessionPanel") as Control).visible \
			or int(GrusBridge.command_feedback_revision()) != revision_before_escape \
			or command_status.text != status_before_escape:
		_fail("Esc did not clear placement while keeping the Defense submenu and Playing phase")
		return
	# A held-key echo must not peel a second layer.
	var echo := InputEventKey.new()
	echo.keycode = KEY_ESCAPE
	echo.pressed = true
	echo.echo = true
	Input.parse_input_event(echo)
	for _frame in range(4):
		await get_tree().physics_frame
	if str(main.get("_menu")) != "defense" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing" \
			or str(main.get("_placement_kind")) != "" or str(main.get("_armed_order")) != "":
		_fail("Esc echo peeled an extra layer of the cancel/submenu/pause chain")
		return
	# The next press independently clears an armed order and keeps the menu.
	SmokeHelpers.push_mouse_click(get_tree(), move_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	if str(main.get("_armed_order")) != "move" or str(main.get("_menu")) != "defense":
		_fail("Move order did not arm inside the open Defense submenu")
		return
	# Back is UI-only: it returns to root and leaves the visible armed order
	# alone; re-entering Defense preserves it until Esc consumes it.
	SmokeHelpers.push_mouse_click(get_tree(), back_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "root" or str(main.get("_armed_order")) != "move" \
			or str(main.get("_placement_kind")) != "" \
			or get_viewport().gui_get_focus_owner() != defense_button \
			or command_status.text != "Move: right-click a ground target":
		_fail("Back cleared the armed order, changed its hint, or only left the submenu: %s" % command_status.text)
		return
	SmokeHelpers.push_mouse_click(get_tree(), defense_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if str(main.get("_menu")) != "defense" or str(main.get("_armed_order")) != "move" \
			or get_viewport().gui_get_focus_owner() != back_button:
		_fail("re-entering Defense lost the still-armed order or Back focus")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func(): return str(main.get("_armed_order")) == "",
			10.0, "Esc did not clear the armed order"):
		return
	for _frame in range(3):
		await get_tree().physics_frame
	if str(main.get("_placement_kind")) != "" or str(main.get("_menu")) != "defense" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing":
		_fail("disarming the order also closed the submenu or paused")
		return
	# The next press closes the submenu back to root; one more pauses; the
	# Paused Esc resumes through the existing cancel/resume branch.
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func(): return str(main.get("_menu")) == "root",
			10.0, "Esc did not close the Defense submenu"):
		return
	for _frame in range(3):
		await get_tree().physics_frame
	if str(GrusBridge.session_snapshot().get("phase", "")) != "Playing" \
			or not root_row.is_visible_in_tree() or build_grid.is_visible_in_tree() \
			or back_button.is_visible_in_tree() \
			or get_viewport().gui_get_focus_owner() != defense_button:
		_fail("closing the submenu did not restore root, Playing and the Defense focus")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Paused",
			10.0, "Esc did not pause after the submenu closed"):
		return
	if str(main.get("_menu")) != "root" or not root_row.is_visible_in_tree():
		_fail("Paused did not preserve the root build menu")
		return
	_key_tap(KEY_ESCAPE)
	if not await _wait_until(func():
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			10.0, "Paused Esc did not resume"):
		return
	if str(main.get("_menu")) != "root" or str(main.get("_placement_kind")) != "" \
			or str(main.get("_armed_order")) != "":
		_fail("resume did not preserve the root menu and clear targeting")
		return

	# Static research catalogue: the panel's own target, the serialized
	# four-currency Analyze price and the per-conversion point reward.
	var research_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("research", {})
	var target_points := int(research_catalogue.get("target_points", 0))
	var analyze_cost: Dictionary = research_catalogue.get("analyze_cost", {})
	var analyze_gain := int(research_catalogue.get("analyze_gain_points", 0))
	if target_points <= 0 or int(analyze_cost.get("crystals", 0)) <= 0 or analyze_gain <= 0:
		_fail("catalogue research block is incomplete: %s" % [research_catalogue])
		return
	# The wave-growth marker is the Rust `unlock_points(75%)` milestone:
	# 26,250 of the 35,000-point victory target, past the two tower
	# unlocks.
	var wave_growth_points := int(research_catalogue.get("wave_growth_points", 0))
	if wave_growth_points != 26250:
		_fail("catalogue wave_growth_points is not the Rust wave-boost milestone: %s" % [research_catalogue])
		return
	if not analyze_button.text.contains(str(int(analyze_cost.get("crystals", -1)))) \
			or not analyze_button.text.contains(str(analyze_gain)):
		_fail("Analyze button does not render the catalogue cost/gain: %s" % [analyze_button.text])
		return

	# BuildGrid is one HBox; scene metadata owns the exact City/Defense
	# memberships and order, and root hides the whole grid. The two advanced
	# towers keep their catalogue unlock thresholds; every other kind binds
	# zero.
	var hbox_build_grid := get_node("Main/HUD/CommandPanel/BuildGrid") as HBoxContainer
	if hbox_build_grid == null or hbox_build_grid.get_child_count() != 9:
		_fail("BuildGrid is not the nine-tile HBox")
		return
	var city_members: Array[String] = []
	var defense_members: Array[String] = []
	for node in hbox_build_grid.get_children():
		var member_button := node as Button
		if member_button == null:
			_fail("BuildGrid contains a non-Button child %s" % node.name)
			return
		var member := str(member_button.get_meta("kind", ""))
		match str(member_button.get_meta("category", "")):
			"city":
				city_members.append(member)
			"defense":
				defense_members.append(member)
			_:
				_fail("%s has no city/defense scene category" % member_button.name)
				return
	if city_members != ["Bunkhouse", "Depot", "Barracks", "CoalFurnace"] \
			or defense_members != ["Wall", "Gate", "GunTurret", "FlameTower", "CrystalLance"]:
		_fail("BuildGrid categories are not the authored memberships: city=%s defense=%s" % [
			city_members, defense_members])
		return
	var menu_root := get_node("Main/HUD/CommandPanel/RootRow") as Container
	var menu_back := get_node("Main/HUD/CommandPanel/BackButton") as Button
	if str(main.get("_menu")) != "root" or not menu_root.is_visible_in_tree() \
			or hbox_build_grid.is_visible_in_tree() or menu_back.is_visible_in_tree() \
			or not hbox_build_grid.get_global_rect().size.is_equal_approx(Vector2(454.0, 72.0)) \
			or not is_equal_approx(hbox_build_grid.get_global_rect().position.y,
				menu_back.get_global_rect().position.y):
		_fail("root build menu is not the hidden 454 px grid beside Back")
		return
	for node in hbox_build_grid.get_children():
		if (node as Button).is_visible_in_tree():
			_fail("%s is visible on the root build row" % node.name)
			return
	for tower_kind in ["FlameTower", "CrystalLance"]:
		var tower_button := get_node("Main/HUD/CommandPanel/BuildGrid/%sButton" % tower_kind) as Button
		var tower_entry: Dictionary = building_catalogue.get(tower_kind, {})
		var unlock := int(tower_entry.get("unlock_points", 0))
		if tower_button == null or tower_entry.is_empty() \
				or unlock <= 0 or unlock >= target_points:
			_fail("%s button/catalogue unlock metadata is missing or malformed: %s" % [tower_kind, tower_entry])
			return
		if int(tower_button.get_meta("unlock_points", -1)) != unlock \
				or not tower_button.tooltip_text.contains(str(unlock)):
			_fail("%s button does not present its catalogue unlock threshold: meta=%s tooltip=%s" % [tower_kind, tower_button.get_meta("unlock_points", "?"), tower_button.tooltip_text])
			return
	if int(building_catalogue.get("Wall", {}).get("unlock_points", -1)) != 0 \
			or int(building_catalogue.get("CrystalLance", {}).get("unlock_points", 0)) \
				<= int(building_catalogue.get("FlameTower", {}).get("unlock_points", 0)):
		_fail("catalogue unlock thresholds are not the always-zero / 25-before-50 contract: %s" % [
			{"Wall": building_catalogue.get("Wall", {}), "Flame": building_catalogue.get("FlameTower", {}), "Lance": building_catalogue.get("CrystalLance", {})}])
		return

	# The dynamic surface is exactly the three live fields — no milestone
	# flags, costs or independent unlock state may leak beside them.
	var research: Dictionary = GrusBridge.research_snapshot()
	if research.size() != 3 or not research.has("points") \
			or not research.has("rate_per_second") or not research.has("eta_seconds"):
		_fail("research_snapshot surface is not exactly points/rate_per_second/eta_seconds: %s" % [research])
		return
	# Raw Variant types first: a string payload would silently coerce in the
	# float() reads below, so every live field must arrive numeric and finite
	# before any conversion touches it.
	for field in ["points", "rate_per_second", "eta_seconds"]:
		var raw: Variant = research[field]
		if typeof(raw) != TYPE_FLOAT and typeof(raw) != TYPE_INT:
			_fail("research_snapshot %s is not a numeric Variant: %s" % [field, research])
			return
		if is_nan(raw) or is_inf(raw):
			_fail("research_snapshot %s is not finite: %s" % [field, research])
			return
	var live_points := float(research.get("points", -1.0))
	var live_rate := float(research.get("rate_per_second", -1.0))
	var live_eta := float(research.get("eta_seconds", -2.0))
	if live_points < 0.0 or live_rate <= 0.0 or live_eta < 0.0:
		_fail("Playing research snapshot is not numeric/positive: %s" % [research])
		return
	# Lock presentation is a per-frame rule: every build button is disabled
	# exactly while the live points fall short of its catalogue threshold.
	for grid_button in hbox_build_grid.get_children():
		var required := float(grid_button.get_meta("unlock_points", 0))
		var want_disabled := required > 0.0 and live_points < required
		if grid_button.disabled != want_disabled:
			_fail("build button %s lock %s mismatches live points %f vs threshold %f" % [grid_button.get_meta("kind"), grid_button.disabled, live_points, required])
			return
	# The bar and label track the live snapshot — points, floor-truncated
	# percent (never an early 100%) and a rendered ETA.
	if absf(research_bar.value - live_points) > 5.0 \
			or not is_equal_approx(research_bar.max_value, float(target_points)):
		_fail("research bar does not track the live snapshot: value=%f points=%f max=%f target=%d" % [research_bar.value, live_points, research_bar.max_value, target_points])
		return
	var pct := floori(live_points / float(target_points) * 100.0)
	if pct >= 100 or not research_label.text.contains("%d%%" % pct) \
			or research_label.text.contains("100%") \
			or research_label.text.ends_with("—"):
		_fail("research label mis-renders live progress: %s (points=%f)" % [research_label.text, live_points])
		return
	# The ETA is a live estimate: the bridge value must shrink as sim time
	# passes, and each rendered second line must agree with the snapshot it was
	# drawn from — the ETA countdown below 5,400 s, the rate line at or above
	# it. Sampling is per-snapshot so a threshold crossing between the two
	# samples (rate -> ETA or ETA -> rate) never compares one state's -1
	# sentinel with the other state's value. At 1x ten physics frames move
	# only ~0.17 sim-seconds, below the label's whole-second ceil()
	# granularity, so a displayed countdown may legitimately hold — it must
	# never tick up or drift beyond one rendered frame plus rounding (±5 s).
	var before_label_text := research_label.text
	var before_label_error := SmokeHelpers.research_label_snapshot_error(
		before_label_text, research, "live research label before sample")
	if not before_label_error.is_empty():
		_fail(before_label_error)
		return
	var label_eta_before := SmokeHelpers.research_label_eta_seconds(before_label_text)
	for _frame in 10:
		await get_tree().physics_frame
	var snapshot_after: Dictionary = GrusBridge.research_snapshot()
	var eta_after := float(snapshot_after.get("eta_seconds", -1.0))
	if eta_after < 0.0 or eta_after >= live_eta:
		_fail("research ETA did not decrease over ten sim ticks: %f -> %f" % [live_eta, eta_after])
		return
	var after_label_error := SmokeHelpers.research_label_snapshot_error(
		research_label.text, snapshot_after, "live research label after sample")
	if not after_label_error.is_empty():
		_fail("%s (eta %f -> %f, label before=%s)" % [
			after_label_error, live_eta, eta_after,
			before_label_text.replace("\n", "\\n")])
		return
	var label_eta_after := SmokeHelpers.research_label_eta_seconds(research_label.text)
	# Only two displayed countdown labels are directly comparable; a lagging
	# rate label parses as -1 and skips the paired comparison even when both
	# snapshots sit below 5,400 s.
	var countdown_error := SmokeHelpers.research_countdown_ticked_up_error(
		label_eta_before, label_eta_after, "live research label")
	if not countdown_error.is_empty():
		_fail("%s (snapshot %f -> %f, label before=%s after=%s)" % [
			countdown_error, live_eta, eta_after,
			before_label_text.replace("\n", "\\n"),
			research_label.text.replace("\n", "\\n")])
		return

	# Real input dispatch: recenter the camera on the live Research Center
	# through the minimap's own click path — the earlier minimap leg left
	# the view on the southwest corner, where the core projects under the
	# HUD panels and swallows any world click. The click lands on the live
	# view's world X/Z (the minimap maps 1 px per cell), so a fixture
	# relocation cannot strand it on a stale coordinate.
	var rc_view := _building_view(1)
	if rc_view == null:
		_fail("live Research Center view is missing before the Analyze leg")
		return
	var feedback_before_minimap := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, Vector2(rc_view.global_position.x, rc_view.global_position.z)),
		MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	if int(GrusBridge.command_feedback_revision()) != feedback_before_minimap:
		_fail("minimap recenter for the Analyze leg leaked a command")
		return
	# The core pick needs a clear screen neighborhood: wave casualties have no
	# view to clear, so every surviving Team-1 unit counts. One high-id worker
	# is deliberately placed on the live core perimeter so the normal journey
	# always exercises the not-clear staging: only unclear workers march, to
	# live core-ring cells with whole-formation clearance — never to another
	# worker's cell (a Gate, a covered site or a barely-clear spot) and never
	# to an unchecked fixed offset.
	var rc_screen := camera.unproject_position(rc_view.global_position)
	if not Rect2(Vector2.ZERO, viewport_size).has_point(rc_screen):
		_fail("Research Center does not project inside the viewport after the minimap recenter: %s" % rc_screen)
		return
	var live_units: Array[Node3D] = []
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		var unit_view := unit_node as Node3D
		if unit_view != null and int(unit_view.get_meta("team_id", -1)) == 1 \
				and str(unit_view.get_meta("unit_kind", "")) == "Worker":
			live_units.append(unit_view)
	if live_units.is_empty():
		_fail("no live Team-1 workers remain to clear the Research Center pick radius")
		return
	var clear_of_core := func() -> bool:
		for unit_node in get_tree().get_nodes_in_group("unit_views"):
			var unit_view := unit_node as Node3D
			if unit_view == null or int(unit_view.get_meta("team_id", -1)) != 1:
				continue
			if camera.unproject_position(unit_view.global_position).distance_to(rc_screen) <= 40.0:
				return false
		return true
	# Put one high-id worker (the later resume crew picks the lowest ids) on
	# the live core's east perimeter through a real Move, wait for its
	# authoritative arrival, then stage it before the next idle staffing
	# pulse. This keeps the not-clear branch under regression in the normal
	# journey without a hold loop or moving the resume crew.
	var setup_anchor := SmokeHelpers.footprint_anchor(rc_view)
	var setup_width := int(building_catalogue.get("ResearchCenter", {}).get("width", 0))
	var setup_height := int(building_catalogue.get("ResearchCenter", {}).get("height", 0))
	if setup_width <= 0 or setup_height <= 0:
		_fail("catalogue exposes no Research Center footprint for the forced near-core regression")
		return
	var setup_worker_id := -1
	for unit_view in live_units:
		setup_worker_id = maxi(setup_worker_id, int(unit_view.get_meta("unit_id", -1)))
	var setup_target := Vector2(
		setup_anchor.x + setup_width + 0.5,
		setup_anchor.y + floori(float(setup_height) * 0.5) + 0.5)
	if not GrusBridge.set_sim_speed(4.0):
		_fail("could not accelerate the forced near-core regression")
		return
	var setup_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([setup_worker_id]), setup_target):
		_fail("forced near-core regression move was not queued")
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > setup_revision,
			10.0, "forced near-core regression move produced no sim verdict",
			func():
				return "feedback=%s reject=%d task=%s" % [
					GrusBridge.command_feedback(), int(GrusBridge.last_reject_code()),
					str(GrusBridge.unit_task_snapshot(setup_worker_id))]):
		return
	if str(GrusBridge.command_feedback()) != "Command accepted for 1 unit(s)":
		_fail("forced near-core regression move was not accepted: %s" % GrusBridge.command_feedback())
		return
	if not await _wait_until(func():
			var position: Dictionary = GrusBridge.unit_position_snapshot(setup_worker_id)
			return not position.is_empty() and Vector2(
				float(position.get("pos_x", 0.0)),
				float(position.get("pos_y", 0.0))).distance_to(setup_target) <= 0.9,
			20.0, "forced near-core regression worker never arrived",
			func():
				return "position=%s target=%s task=%s" % [
					str(GrusBridge.unit_position_snapshot(setup_worker_id)),
					str(setup_target), str(GrusBridge.unit_task_snapshot(setup_worker_id))]):
		return
	var setup_view := _unit_view(setup_worker_id)
	if not await _wait_until(func():
			return setup_view != null and camera.unproject_position(
				setup_view.global_position).distance_to(rc_screen) <= 40.0,
			5.0, "forced near-core regression worker never rendered inside the pick radius",
			func():
				if setup_view == null:
					return "worker %d has no view" % setup_worker_id
				return "view=%s screen=%s" % [
					str(setup_view.global_position),
					str(camera.unproject_position(setup_view.global_position))]):
		return
	var already_clear: bool = clear_of_core.call()
	if already_clear:
		_fail("the forced near-core regression did not leave a worker inside the pick radius")
		return
	var clear_target := Vector2.INF
	var staged_candidates := PackedStringArray()
	var accepted_goals := {}
	var first_attempt_rejected := false
	# The blocked RC footprint cell is the retained regression's invalid first
	# destination: Rust rejects the whole batch when the target is not
	# walkable, proving the retry path in the normally run smoke.
	var staging_candidates: Array[Vector2i] = [setup_anchor]
	staging_candidates.append_array(_analyze_staging_candidates(
		camera, rc_screen, rc_view))
	var staged_ids := PackedInt32Array()
	for unit_view in live_units:
		if camera.unproject_position(unit_view.global_position).distance_to(
				rc_screen) <= 40.0:
			staged_ids.append(int(unit_view.get_meta("unit_id", -1)))
	if staged_ids.is_empty():
		_fail("the forced near-core regression left no unclear worker to stage")
		return
	if not GrusBridge.set_sim_speed(4.0):
		_fail("could not accelerate the worker clear-out for the Analyze leg")
		return
	for attempt_index in staging_candidates.size():
		var candidate := staging_candidates[attempt_index]
		var clear_revision := int(GrusBridge.command_feedback_revision())
		if not GrusBridge.move_units(staged_ids, Vector2(candidate) + Vector2(0.5, 0.5)):
			_fail("worker clear-out move for %s was not queued" % candidate)
			return
		if not await _wait_until(func():
				return int(GrusBridge.command_feedback_revision()) > clear_revision,
				10.0, "worker clear-out move produced no sim verdict",
				func():
					var task_report := PackedStringArray()
					for id in staged_ids:
						task_report.append("%d:%s" % [id, str(GrusBridge.unit_task_snapshot(id))])
					return "feedback=%s reject=%d revision=%d/%d speed=%s tasks=%s" % [
						GrusBridge.command_feedback(), int(GrusBridge.last_reject_code()),
						int(GrusBridge.command_feedback_revision()), clear_revision,
						str(Engine.time_scale), " | ".join(task_report)]):
			return
		var verdict := str(GrusBridge.command_feedback())
		staged_candidates.append("%s: %s" % [candidate, verdict])
		var accepted := verdict == "Command accepted for %d unit(s)" % staged_ids.size()
		if attempt_index == 0:
			first_attempt_rejected = verdict.begins_with("Can't do that") \
				or verdict == "Destination unreachable for %d unit(s)" % staged_ids.size() \
				or verdict.begins_with("Command: 0 accepted,")
		if not accepted:
			continue
		# A full acceptance is not enough: validate the actual assigned
		# formation goals, then retry if any is inside the pick radius or
		# outside the five-cell arrival window (e.g. a ring-4 spill).
		var goals := _staged_goal_cells(staged_ids)
		var candidate_target := Vector2(candidate) + Vector2(0.5, 0.5)
		if not _staged_goals_suitable(goals, candidate_target, camera, rc_screen):
			staged_candidates[staged_candidates.size() - 1] = \
				"%s: %s (assigned goals unsuitable: %s)" % [
					candidate, verdict, str(goals)]
			continue
		clear_target = candidate_target
		accepted_goals = goals
		break
	if clear_target == Vector2.INF:
		_fail("no live staging destination accepted every unclear worker: %s" % [
			" | ".join(staged_candidates)])
		return
	# The retry criterion itself: a ring-4 diagonal assigned goal (5.66 cells
	# from the click) must be rejected even though Rust accepted the move,
	# while a ring-1 goal is suitable. The open fixture does not naturally
	# spill, so pin the predicate against the live target.
	var target_cell := Vector2i(floori(clear_target.x), floori(clear_target.y))
	if _staged_goals_suitable(
			{0: target_cell + Vector2i(4, 4)}, clear_target, camera, rc_screen) \
			or not _staged_goals_suitable(
				{0: target_cell + Vector2i(1, 1)}, clear_target, camera, rc_screen):
		_fail("the assigned-goal retry criterion does not separate a ring-4 diagonal from a ring-1 goal")
		return
	if not first_attempt_rejected or staged_candidates.size() < 2:
		_fail("the staging retry did not reject the blocked first destination: %s" % [
			" | ".join(staged_candidates)])
		return
	# Authoritative arrival pins: an adjacent cell centre (exactly 1.0 from
	# the goal centre) is not arrival, the same staging goal still active is
	# not arrival, and a same-tick staffing order to a different goal after
	# the worker is in the goal cell is arrival.
	var arrival_position := {
		"pos_x": float(target_cell.x) + 0.5, "pos_y": float(target_cell.y) + 0.5}
	var adjacent_position := {
		"pos_x": float(target_cell.x) - 0.5, "pos_y": float(target_cell.y) + 0.5}
	if _staged_arrived(adjacent_position,
			{"move_goal_x": -1, "move_goal_y": -1}, target_cell) \
			or _staged_arrived(arrival_position,
				{"move_goal_x": target_cell.x, "move_goal_y": target_cell.y}, target_cell) \
			or not _staged_arrived(arrival_position,
				{"move_goal_x": target_cell.x - 3, "move_goal_y": target_cell.y}, target_cell) \
			or not _staged_arrived(arrival_position,
				{"move_goal_x": -1, "move_goal_y": -1}, target_cell):
		_fail("authoritative arrival accepts an adjacent cell or the active staging order, or rejects a same-tick staffing order")
		return
	# Authoritative arrival at the assigned goal cells with the staging order
	# complete; a same-tick staffing goal to another cell is still arrival.
	# Record each observed arrival: the staffing sweep may walk an early
	# finisher off its goal before a later worker reaches its own.
	var arrived_ids := {}
	if not await _wait_until(func():
			for id in staged_ids:
				if not arrived_ids.has(id) and _staged_arrived(
						GrusBridge.unit_position_snapshot(id),
						GrusBridge.unit_task_snapshot(id),
						accepted_goals[id]):
					arrived_ids[id] = true
			return arrived_ids.size() == staged_ids.size(),
			20.0, "staged workers never reached their assigned goal cells with the staging order complete",
			func():
				var states := PackedStringArray()
				for id in staged_ids:
					states.append("%d:pos=%s task=%s goal=%s" % [id,
						str(GrusBridge.unit_position_snapshot(id)),
						str(GrusBridge.unit_task_snapshot(id)),
						str(accepted_goals[id])])
				return " | ".join(states)):
		return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the clear-out")
		return
	# The rendered clearance is a separate check: the real pick sees the
	# view's screen position, not the authoritative cell.
	if not await _wait_until(clear_of_core, 5.0,
			"staged workers never rendered clear of the Research Center",
			func():
				var states := PackedStringArray()
				for unit_node in get_tree().get_nodes_in_group("unit_views"):
					var unit_view := unit_node as Node3D
					if unit_view == null or int(unit_view.get_meta("team_id", -1)) != 1:
						continue
					states.append("%d@%s screen=%.2f" % [
						int(unit_view.get_meta("unit_id")),
						str(unit_view.global_position),
						camera.unproject_position(unit_view.global_position).distance_to(rc_screen)])
				return " | ".join(states)):
		return
	print("SMOKE_ANALYZE_CLEAR units=%d already_clear=%s target=%s attempts=%s goals=%s" % [
		live_units.size(), str(already_clear), str(clear_target),
		" | ".join(staged_candidates), str(accepted_goals)])

	# parse_input_event clicks are buffered across iterations — poll the
	# selection outcome rather than guessing a fixed frame count.
	_mouse_click(rc_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == 1 \
				and main.selected_ids.is_empty(),
			5.0, "left-click on the Research Center view did not select building 1"):
		return
	# The same single-selection HP contract applies to a live building: the
	# view ratio times the catalogue max_health, never a stored duplicate.
	var rc_entry: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get("ResearchCenter", {})
	var rc_max_health := int(rc_entry.get("max_health", 0))
	var rc_health := clampi(roundi(float(rc_view.call("health_ratio")) * rc_max_health), 0, rc_max_health)
	if not await _wait_until(func():
			return selection_health.visible \
				and is_equal_approx(selection_health.max_value, float(rc_max_health)) \
				and is_equal_approx(selection_health.value, float(rc_health)) \
				and selection_name.text.to_lower().contains("research") \
				and selection_health_label.text.contains("%d / %d" % [rc_health, rc_max_health]) \
				and selection_panel.tooltip_text.contains("HP: %d" % rc_max_health) \
				and selection_panel.tooltip_text.contains("Heat:"),
			5.0, "single Research Center selection does not render catalogue-backed HP/heat detail"):
		return
	# Opt-in real-render evidence: the selected painted Research Center with
	# its HUD HP/heat detail over the recentred world art.
	var selected_capture := await SmokeHelpers.capture_frame(get_tree(), "selected-building")
	if not selected_capture.is_empty():
		_fail(selected_capture)
		return
	# HPA-291 silhouette picking: a click inside the model's projected art
	# rect — beyond the old 20 px center-radius — must select the same
	# building. The point derives from the live view's active Model bounds
	# (the HealthBar is scoped out of the pick), so it tracks whatever art
	# is attached.
	var rc_model := rc_view.get_node_or_null("Model") as Node3D
	if rc_model == null:
		_fail("Research Center view has no Model for the silhouette pick")
		return
	var silhouette_point := _roof_pick_point(rc_view, camera, viewport_size, main)
	if silhouette_point == Vector2.INF:
		_fail("Research Center roof mesh exposes no upward triangle projecting beyond the old center radius")
		return
	_mouse_click(clear_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func(): return int(main.selected_building_id) == -1,
			5.0, "Research Center did not deselect before the silhouette pick"):
		return
	_mouse_click(silhouette_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == 1 \
				and main.selected_ids.is_empty(),
			5.0, "left-click on the Research Center's projected art did not select building 1"):
		return
	# The enabled state follows the session+selection contract: Playing with
	# the owned, completed Research Center selected — never Crystal cost.
	if not await _wait_until(func(): return not analyze_button.disabled,
			5.0, "Analyze stayed disabled with the owned Research Center selected while Playing"):
		return
	var points_before_click := float(GrusBridge.research_snapshot().get("points", -1.0))
	var crystals_before := int(GrusBridge.economy_snapshot().get("crystals", -1))
	var analyze_price := int(analyze_cost.get("crystals", 0))
	var analyze_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), analyze_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	# Dispatch evidence is the sim's own verdict: the controller's transient
	# "Analyze queued" text is overwritten by command_feedback() on the
	# revision bump. Affordability decides which verdict — either way the
	# press reached Rust through the controller and the economy/research
	# ledgers moved exactly as the catalogue price and gain dictate.
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > analyze_revision,
			10.0, "Analyze button press produced no sim verdict"):
		return
	var crystals_after := int(GrusBridge.economy_snapshot().get("crystals", -1))
	var points_after := float(GrusBridge.research_snapshot().get("points", -1.0))
	if crystals_before < analyze_price:
		# Unaffordable: the existing typed reject, code 8, spends nothing
		# and banks no point jump.
		if int(GrusBridge.last_reject_code()) != 8 \
				or str(GrusBridge.command_feedback()) != "Can't do that: not enough resources":
			_fail("unaffordable Analyze did not surface the typed InsufficientResources reject: code=%d feedback=%s" % [int(GrusBridge.last_reject_code()), GrusBridge.command_feedback()])
			return
		if crystals_after != crystals_before:
			_fail("rejected Analyze changed the Crystal ledger: %d -> %d" % [crystals_before, crystals_after])
			return
		if points_after - points_before_click >= float(analyze_gain):
			_fail("rejected Analyze banked the point reward: before=%f now=%f" % [points_before_click, points_after])
			return
	else:
		# Affordable: the conversion lands — exactly the catalogue price
		# leaves the ledger (the no-launched-wave sentinel below already
		# pins this leg free of kill rewards) and the banked points jump by
		# the catalogue gain (passive accrual only ever adds more on top).
		if not str(GrusBridge.command_feedback()).begins_with("Command accepted"):
			_fail("affordable Analyze was not accepted: %s" % GrusBridge.command_feedback())
			return
		if crystals_after != crystals_before - analyze_price:
			_fail("accepted Analyze did not spend exactly the catalogue price: %d -> %d (price %d)" % [crystals_before, crystals_after, analyze_price])
			return
		if points_after - points_before_click < float(analyze_gain):
			_fail("accepted Analyze did not bank the +%d reward: before=%f now=%f" % [analyze_gain, points_before_click, points_after])
			return
	# Deselect on open ground: Analyze intentionally remains enabled while
	# Playing with a living Research Center, and a real click still queues the
	# command for the controller-resolved live core. With zero Crystals the
	# sim's typed InsufficientResources verdict is the only honest outcome.
	_mouse_click(clear_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 \
				and main.selected_ids.is_empty() and not analyze_button.disabled,
			5.0, "Analyze disabled after deselection while Playing with a live Research Center"):
		return
	var crystals_before_deselected := int(GrusBridge.economy_snapshot().get("crystals", -1))
	var points_before_deselected := float(GrusBridge.research_snapshot().get("points", -1.0))
	var revision_before_deselected := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), analyze_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > revision_before_deselected,
			10.0, "selection-free Analyze press produced no sim verdict"):
		return
	if crystals_before_deselected < analyze_price:
		if int(GrusBridge.last_reject_code()) != 8 \
				or str(GrusBridge.command_feedback()) != "Can't do that: not enough resources":
			_fail("selection-free zero-Crystal Analyze did not surface code 8: code=%d feedback=%s" % [
				int(GrusBridge.last_reject_code()), GrusBridge.command_feedback()])
			return
		if int(GrusBridge.economy_snapshot().get("crystals", -1)) != crystals_before_deselected:
			_fail("selection-free rejected Analyze changed the Crystal ledger")
			return
		if float(GrusBridge.research_snapshot().get("points", -1.0)) - points_before_deselected >= float(analyze_gain):
			_fail("selection-free rejected Analyze banked the point reward")
			return
	elif not str(GrusBridge.command_feedback()).begins_with("Command accepted"):
		_fail("selection-free affordable Analyze was not accepted: %s" % GrusBridge.command_feedback())
		return

	# Required real-input batch resume. Auto-staffing can already own some of
	# a site's builder slots under slow windowed pacing, so choose a site with
	# room for two more workers and a crew that is not already assigned to it;
	# the resume itself remains the real right-click below.
	var builder_cap := int(GrusBridge.catalogue_snapshot().get("max_builders_per_site", 0))
	if builder_cap < 2:
		_fail("catalogue exposes no builder cap for a two-worker resume")
		return
	var batch_target: Node3D = _batch_resume_site(builder_cap, 2)
	if batch_target == null:
		_fail("no incomplete site with room for two workers exists for the batch resume")
		return
	var batch_target_id := int(batch_target.get_meta("building_id"))
	var batch_workers: Array[int] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		var id := int(view.get_meta("unit_id", -1)) if view != null else -1
		if id > 0 and int(view.get_meta("team_id", -1)) == 1 \
				and str(view.get_meta("unit_kind", "")) == "Worker" \
				and int(GrusBridge.unit_task_snapshot(id).get("building", -1)) != batch_target_id:
			batch_workers.append(id)
	batch_workers.sort()
	if batch_workers.size() < 2:
		_fail("batch resume needs two live Worker views not already assigned to site %d, found %s" % [
			batch_target_id, str(batch_workers)])
		return
	var batch_crew: Array[int] = [batch_workers[0], batch_workers[1]]
	var assigned_before := _assigned_builder_count(batch_target_id)
	if assigned_before + batch_crew.size() > builder_cap:
		_fail("batch-resume site %d has %d free builder slot(s) for %d workers" % [
			batch_target_id, builder_cap - assigned_before, batch_crew.size()])
		return
	for unit_id in batch_crew:
		if int(GrusBridge.unit_task_snapshot(unit_id).get("building", -1)) == batch_target_id:
			_fail("worker %d was already assigned to the batch-resume site" % unit_id)
			return
	# Select both workers through real input. Both crew positions get the
	# same preflight: recenter on each candidate through the real minimap
	# path and accept only a worker whose own projected point the real pick
	# path resolves to itself. The staging clicks use the synchronous
	# Window->Viewport push path so a buffered click cannot lag a moving
	# worker's feet by a rendered frame; the single-select and additive-select
	# waits below still assert the actual clicks. Both crew picks AND any
	# relocation staging share ONE remaining-time budget drawn from the
	# smoke-wide deadline — candidate scans, stillness waits and real-input
	# staging cannot each spend their own allowance, and the final selection
	# clicks below only run after BOTH workers are staged: a staging
	# box-select replaces the selection, so selecting first here would let
	# the second staging discard it before the Shift-click pair is built.
	var crew_pick_deadline := mini(Time.get_ticks_msec() + 45000, smoke_deadline)
	var first_pick: Dictionary = await _pick_verified_batch_worker(
		camera, controller, minimap, batch_workers, -1, crew_pick_deadline)
	if (first_pick.get("view") as Node3D) == null:
		_fail("no physically pickable first batch-resume worker is available: %s" % [
			str(first_pick.get("report"))])
		return
	var first_batch_worker := first_pick.get("view") as Node3D
	batch_crew[0] = int(first_pick.get("unit_id"))
	var second_pick: Dictionary = await _pick_verified_batch_worker(
		camera, controller, minimap, batch_workers, batch_crew[0], crew_pick_deadline)
	if (second_pick.get("view") as Node3D) == null:
		_fail("no physically pickable second batch-resume worker is available: %s" % [
			str(second_pick.get("report"))])
		return
	batch_crew[1] = int(second_pick.get("unit_id"))
	# Staging is complete — but the points the picks verified are already
	# stale (the second pick's scans and any relocation staging gave the
	# first worker time to march), and a staging box-select would discard
	# an earlier selection anyway. Each crew member gets a FRESH verified
	# point immediately before its own click — the preflight point is only
	# valid under the camera that produced it, so verify and click must
	# interleave per worker. Staging stays off for these passes: a box-select
	# would wipe the first worker's selection, and a worker that cannot be
	# picked without relocation fails loudly instead.
	var first_only: Array[int] = [batch_crew[0]]
	var first_fresh: Dictionary = await _pick_verified_batch_worker(
		camera, controller, minimap, first_only, -1, crew_pick_deadline, false)
	if (first_fresh.get("view") as Node3D) == null:
		_fail("the first batch-resume worker moved out of real-input reach after staging: %s" % [
			str(first_fresh.get("report"))])
		return
	# Deselect through real input before the fresh first click: if this
	# worker was staged during its original pick, that staging box-select
	# may already hold it selected — the single-click assertion below would
	# then pass even if the click were dropped. Clearing first makes the
	# empty→{crew} transition the click's own doing.
	if not await _deselect_through_real_input(controller, crew_pick_deadline):
		_fail("could not deselect through real input before the batch clicks")
		return
	_push_sync_mouse_click(first_fresh.get("point"), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (main.selected_ids as Array) == [batch_crew[0]],
			5.0, "real click did not select the first batch-resume worker",
			func():
				var click_point: Vector2 = camera.unproject_position(first_batch_worker.global_position)
				var batch_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
				var pick: Dictionary = controller.call("_unit_pick_view", click_point, 1,
					controller.call("_building_hit_at", click_point, 0))
				return "selection=%s crew=%s click=%s in_vp=%s hud=%s pick=%s camera=%s" % [
					str(main.selected_ids), str(batch_crew), str(click_point),
					Rect2(Vector2.ZERO, viewport_size).has_point(click_point),
					batch_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(click_point)),
					str(pick.get("view")), str(camera.position)]):
		return
	var second_only: Array[int] = [batch_crew[1]]
	var second_fresh: Dictionary = await _pick_verified_batch_worker(
		camera, controller, minimap, second_only, -1, crew_pick_deadline, false)
	if (second_fresh.get("view") as Node3D) == null:
		_fail("the second batch-resume worker moved out of real-input reach after staging: %s" % [
			str(second_fresh.get("report"))])
		return
	var second_point: Vector2 = second_fresh.get("point")
	_push_sync_mouse_click(second_point, MOUSE_BUTTON_LEFT, true)
	if not await _wait_until(func():
			return _selected_crew_matches(main.selected_ids, batch_crew),
			5.0, "real Shift-click did not add the second batch-resume worker",
			func():
				return "selection=%s crew=%s click=%s" % [
					str(main.selected_ids), str(batch_crew), str(second_point)]):
		return
	# Regression: the controller rebuilds selected_ids in live-view order, so
	# clicking [second, first] can return [first, second]. Pin the set
	# predicate for a reversed correct pair and reject wrong sets even when
	# this run's own click order happens to match batch_crew.
	var reversed_crew: Array[int] = [batch_crew[1], batch_crew[0]]
	if not _selected_crew_matches(reversed_crew, batch_crew):
		_fail("the batch crew selection assertion rejected a reversed correct pair")
		return
	for wrong_selection in [
			[batch_crew[0]],
			[batch_crew[0], batch_crew[1], batch_crew[0] + 100],
			[batch_crew[0], batch_crew[0]]]:
		if _selected_crew_matches(wrong_selection, batch_crew):
			_fail("the batch crew selection assertion accepted a wrong selection: %s" % [
				str(wrong_selection)])
			return

	# The idle sweep must not be able to satisfy the resume assertion. Give
	# the selected crew a real gathering job first: the sweep is idle-only,
	# while an explicit resume may pull gatherers. This is controlled staging;
	# the resume itself remains the real right-click below.
	var gather_source_id := -1
	var gather_source_distance := INF
	var crew_anchor := Vector2(first_batch_worker.global_position.x, first_batch_worker.global_position.z)
	for node in get_tree().get_nodes_in_group("resource_views"):
		var source := node as Node3D
		if source == null or not source.is_visible_in_tree():
			continue
		var source_id := int(source.get_meta("resource_id", -1))
		var distance := crew_anchor.distance_squared_to(Vector2(source.global_position.x, source.global_position.z))
		if source_id > 0 and distance < gather_source_distance:
			gather_source_id = source_id
			gather_source_distance = distance
	if gather_source_id < 0:
		_fail("no visible resource exists for the batch-resume sweep guard")
		return
	var gather_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.gather(PackedInt32Array(batch_crew), gather_source_id):
		_fail("batch-resume sweep-guard gather was not queued")
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > gather_revision,
			10.0, "batch-resume sweep-guard gather produced no sim verdict"):
		return
	if GrusBridge.command_feedback() != "Command accepted for 2 unit(s)":
		_fail("batch-resume sweep-guard gather was not accepted for both workers: %s" % GrusBridge.command_feedback())
		return
	for unit_id in batch_crew:
		if int(GrusBridge.unit_task_snapshot(unit_id).get("source", -1)) != gather_source_id:
			_fail("sweep-guard gather did not task worker %d with source %d: %s" % [
				unit_id, gather_source_id, GrusBridge.unit_task_snapshot(unit_id)])
			return
	# Staging takes several frame waits; the idle sweep may have filled a slot
	# or completed the census site. Recenter on a qualifying target through the
	# real minimap path, then re-prove it immediately before the right-click.
	# A stale target falls back to another qualifying site instead of ending
	# the journey before the resume input it is meant to exercise.
	var resume_snapshot := {}
	var resume_free_slots := 0
	var resume_attempts := PackedStringArray()
	var resume_target_ready := false
	var resume_scan_attempts := 0
	while not resume_target_ready and resume_scan_attempts < 8:
		resume_scan_attempts += 1
		batch_target = _batch_resume_site(builder_cap, batch_crew.size())
		if batch_target == null:
			break
		batch_target_id = int(batch_target.get_meta("building_id"))
		SmokeHelpers.push_mouse_click(get_tree(),
			_minimap_click_point(minimap, Vector2(batch_target.global_position.x, batch_target.global_position.z)),
			MOUSE_BUTTON_LEFT)
		await get_tree().process_frame
		await get_tree().process_frame
		resume_snapshot = GrusBridge.building_snapshot(batch_target_id)
		resume_free_slots = builder_cap - _assigned_builder_count(batch_target_id)
		if not resume_snapshot.is_empty() \
				and not bool(resume_snapshot.get("complete", true)) \
				and resume_free_slots >= batch_crew.size():
			resume_target_ready = true
		else:
			resume_attempts.append("%d:complete=%s free=%d" % [
				batch_target_id, str(resume_snapshot.get("complete", true)), resume_free_slots])
	if not resume_target_ready:
		_fail("no incomplete site with room for %d workers remained available immediately before the resume click: %s" % [
			batch_crew.size(), " | ".join(resume_attempts)])
		return
	for unit_id in batch_crew:
		if int(GrusBridge.unit_task_snapshot(unit_id).get("building", -1)) == batch_target_id:
			_fail("worker %d was already assigned to the batch-resume site before the click" % unit_id)
			return
	# Negative control: the unrelated Gather already produced the same fresh
	# "accepted for 2" feedback a successful resume will produce. It must not
	# satisfy the final target's resume verdict without both construction
	# assignments.
	if _batch_resume_verdict_matches(gather_revision, batch_crew, batch_target_id):
		_fail("the unrelated accepted gather satisfied the batch-resume verdict")
		return
	var resume_revision := int(GrusBridge.command_feedback_revision())
	if not await _await_status_mirror(gesture_controller, "the batch-resume negative control's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	SmokeHelpers.push_mouse_click(get_tree(),
		camera.unproject_position(batch_target.global_position), MOUSE_BUTTON_RIGHT)
	if command_status.text != "Construction resume queued":
		_fail("multi-worker right-click did not queue the construction resume: %s" % command_status.text)
		return
	if not await _wait_until(
			_batch_resume_verdict_matches.bind(resume_revision, batch_crew, batch_target_id),
			10.0, "right-click resume did not assign both staged workers at its accepted verdict",
			func():
				return "workers=%s site=%d feedback=%s tasks=%s/%s" % [
					str(batch_crew), batch_target_id, GrusBridge.command_feedback(),
					str(GrusBridge.unit_task_snapshot(batch_crew[0])),
					str(GrusBridge.unit_task_snapshot(batch_crew[1]))]):
		return
	print("SMOKE_BATCH_RESUME site=%d workers=%s feedback=%s" % [
		batch_target_id, str(batch_crew), GrusBridge.command_feedback()])
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the batch-resume site completion")
		return
	if not await _wait_until(func():
			return bool(GrusBridge.building_snapshot(batch_target_id).get("complete", false)),
			5.0, "batch-resume site never completed at 20x",
			func():
				var snap: Dictionary = GrusBridge.building_snapshot(batch_target_id)
				return "phase=%s wave_elapsed=%s progress=%s builders=%d feedback=%s tasks=%s/%s" % [
					str(GrusBridge.session_snapshot().get("phase", "")),
					str(GrusBridge.wave_snapshot().get("elapsed_seconds")),
					str(snap.get("construction_progress")), _assigned_builder_count(batch_target_id),
					GrusBridge.command_feedback(),
					str(GrusBridge.unit_task_snapshot(batch_crew[0])),
					str(GrusBridge.unit_task_snapshot(batch_crew[1]))]):
		return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the batch-resume completion")
		return

	var roof_bunkhouse := _completed_building("Bunkhouse")
	if roof_bunkhouse == null:
		# No Bunkhouse finished before this leg; let any assignment still in
		# flight finish without issuing another resume.
		if not GrusBridge.set_sim_speed(20.0):
			_fail("could not accelerate the remaining Bunkhouse completion")
			return
		if not await _wait_until(func(): return _completed_building("Bunkhouse") != null,
				5.0, "no Bunkhouse completed for the roof silhouette pick",
				func():
					var states := PackedStringArray()
					for node in get_tree().get_nodes_in_group("building_views"):
						var view := node as Node3D
						if str(view.get_meta("building_kind", "")) != "Bunkhouse":
							continue
						var id := int(view.get_meta("building_id", -1))
						var snap: Dictionary = GrusBridge.building_snapshot(id)
						states.append("%d:complete=%s progress=%s builders=%d" % [
							id, str(snap.get("complete")), str(snap.get("construction_progress")),
							_assigned_builder_count(id)])
					return "phase=%s wave_elapsed=%s bunkhouses=%s" % [
						str(GrusBridge.session_snapshot().get("phase", "")),
						str(GrusBridge.wave_snapshot().get("elapsed_seconds")), str(states)]):
			return
		if not GrusBridge.set_sim_speed(1.0):
			_fail("could not restore sim speed after the Bunkhouse completion")
			return
		roof_bunkhouse = _completed_building("Bunkhouse")
	if roof_bunkhouse == null:
		_fail("no placed Bunkhouse exists for the roof silhouette pick")
		return
	var roof_bunkhouse_id := int(roof_bunkhouse.get_meta("building_id", -1))
	if not await _wait_until(func():
			return SmokeHelpers.building_model_error(roof_bunkhouse, "Bunkhouse", true).is_empty(),
			10.0, "completed Bunkhouse never displayed its painted sprite"):
		return
	# The 2x2 cabin is too small at the wide 54 framing to probe a point
	# past the old 20 px center radius, so frame it like the resource-pick
	# leg: minimap-recenter the view onto it and wheel-zoom to the minimum
	# size. Both are the real input paths the game itself handles.
	var bunkhouse_zoom_start := camera.size
	var bunkhouse_world := roof_bunkhouse.global_position
	var viewport_center := viewport_size * 0.5
	var minimap_point := _minimap_click_point(minimap, Vector2(bunkhouse_world.x, bunkhouse_world.z))
	SmokeHelpers.push_mouse_click(get_tree(), minimap_point, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	var bunkhouse_screen := camera.unproject_position(roof_bunkhouse.global_position)
	if bunkhouse_screen.distance_to(viewport_center) > 60.0:
		_fail("minimap recenter never centered the roof-pick Bunkhouse: %s" % bunkhouse_screen)
		return
	var bunkhouse_min_zoom := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, controller.MIN_CAMERA_SIZE)
	if not bunkhouse_min_zoom or not is_equal_approx(camera.size, controller.MIN_CAMERA_SIZE):
		_fail("wheel zoom never reached the minimum camera size: %s" % camera.size)
		return
	bunkhouse_screen = camera.unproject_position(roof_bunkhouse.global_position)
	var roof_point := _roof_pick_point(roof_bunkhouse, camera, viewport_size, main)
	if roof_point == Vector2.INF:
		_fail("Bunkhouse painted silhouette exposes no opaque art pixel beyond the old center radius")
		return
	_mouse_click(roof_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == roof_bunkhouse_id \
				and main.selected_ids.is_empty(),
			5.0, "left-click on the Bunkhouse's projected roof did not select its building"):
		return

	# The same geometry-proven pick on the seeded 4x4 Research Center
	# painted sprite, still at minimum zoom: recenter through the real
	# minimap path, click a live opaque art pixel beyond the old center
	# radius.
	var rc_roof_world := rc_view.global_position
	var rc_minimap_point := _minimap_click_point(minimap, Vector2(rc_roof_world.x, rc_roof_world.z))
	SmokeHelpers.push_mouse_click(get_tree(), rc_minimap_point, MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	var rc_screen_zoomed := camera.unproject_position(rc_view.global_position)
	if rc_screen_zoomed.distance_to(viewport_center) > 60.0:
		_fail("minimap recenter never centered the Research Center for the roof pick: %s" % rc_screen_zoomed)
		return
	# At this framing at least one visible bounding-box corner must be empty.
	var rc_art_rect: Rect2 = main.call("_projected_art_rect", rc_view, rc_model)
	var empty_corner := Vector2.INF
	for corner in [rc_art_rect.position + Vector2(1, 1),
			Vector2(rc_art_rect.end.x - 1, rc_art_rect.position.y + 1),
			Vector2(rc_art_rect.position.x + 1, rc_art_rect.end.y - 1),
			rc_art_rect.end - Vector2(1, 1)]:
		if Rect2(Vector2.ZERO, viewport_size).has_point(corner) \
				and rc_screen_zoomed.distance_to(corner) > main.CLICK_RADIUS + 5.0 \
				and float(main.call("_model_ray_hit_depth", rc_model,
						camera.project_ray_origin(corner), camera.project_ray_normal(corner))) < 0.0:
			empty_corner = corner
			break
	if empty_corner == Vector2.INF:
		_fail("no visible empty corner exists in the Research Center's projected bounds")
		return
	if main.call("_building_at", empty_corner, 0) == rc_view:
		_fail("empty ground in the Research Center's bounding box selected the Research Center")
		return
	# HPA-697 fix round 1: the transparent corner must also lose to an
	# overlapping eligible unit through a real left-click. Assert the setup
	# first — the corner yields no building hit at all (no opaque art, no
	# 20px fallback) — then hop a worker under the projected bounds and
	# require the click to select only that worker.
	var corner_hit: Dictionary = main.call("_building_hit_at", empty_corner, 0)
	if corner_hit.get("view") != null or not is_inf(float(corner_hit.get("depth", INF))):
		_fail("the Research Center empty corner is not a transparent miss: hit=%s" % str(corner_hit))
		return
	# Parked-worker leg: drain every incomplete site first so the idle sweep
	# cannot hire the hopped worker the moment its move order completes.
	if not await _drain_construction_sites("transparent-corner"):
		return
	var corner_workers: Array[Node3D] = []
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		var view := unit_node as Node3D
		if view != null and int(view.get_meta("team_id", -1)) == 1:
			corner_workers.append(view)
	if corner_workers.is_empty():
		_fail("no Team-1 worker remains for the transparent-corner click leg")
		return
	var corner_origin := camera.project_ray_origin(empty_corner)
	var corner_dir := camera.project_ray_normal(empty_corner)
	var corner_ground := corner_origin + corner_dir * (-corner_origin.y / corner_dir.y)
	var corner_cells: Array[Vector2] = []
	for offset in [Vector2.ZERO, Vector2(1, 0), Vector2(-1, 0), Vector2(0, 1), Vector2(0, -1),
			Vector2(2, 0), Vector2(-2, 0), Vector2(0, 2), Vector2(0, -2)]:
		corner_cells.append(Vector2(floori(corner_ground.x) + 0.5, floori(corner_ground.z) + 0.5) + offset)
	var corner_worker: Node3D = corner_workers[0]
	if await _hop_worker_to_first_cell(corner_worker, corner_cells, 0.45, "transparent-corner") == Vector2.INF:
		return
	var corner_unit_screen := camera.unproject_position(corner_worker.global_position)
	var corner_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	var rc_sprites := rc_model.find_children("*", "Sprite3D", true, false)
	if rc_sprites.is_empty():
		_fail("Research Center Model carries no Sprite3D for the transparent-corner quad check")
		return
	var rc_sprite := rc_sprites[0] as Sprite3D
	var rc_quad_tris := rc_sprite.generate_triangle_mesh()
	var rc_quad_inv := rc_sprite.global_transform.affine_inverse()
	var corner_click := Vector2.INF
	for dy in range(-16, 17, 4):
		for dx in range(-16, 17, 4):
			var candidate := corner_unit_screen + Vector2(float(dx), float(dy))
			if candidate.distance_to(corner_unit_screen) > main.CLICK_RADIUS - 2.0:
				continue
			if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate) \
					or corner_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(candidate)):
				continue
			var probe_hit: Dictionary = main.call("_building_hit_at", candidate, 0)
			if probe_hit.get("view") != null or not is_inf(float(probe_hit.get("depth", INF))):
				continue
			if not rc_art_rect.has_point(candidate):
				continue
			var cand_origin := camera.project_ray_origin(candidate)
			var cand_dir := camera.project_ray_normal(candidate)
			# Ensure the ray crosses the unmasked sprite quad so only alpha
			# masking explains why _model_ray_hit_depth misses.
			var quad_hit: Variant = rc_quad_tris.intersect_ray(
					rc_quad_inv * cand_origin, (rc_quad_inv.basis * cand_dir).normalized())
			if quad_hit.is_empty():
				continue
			if float(main.call("_model_ray_hit_depth", rc_model, cand_origin, cand_dir)) >= 0.0:
				continue
			if (main.call("_unit_pick_at", candidate, 1, probe_hit) as Node3D) != corner_worker:
				continue
			corner_click = candidate
			break
		if corner_click != Vector2.INF:
			break
	if corner_click == Vector2.INF:
		_fail("no transparent in-bounds pixel overlaps the hopped worker for the transparent-corner click")
		return
	# Synchronous dispatch: the probe above validated this exact pixel
	# against the live frame; a buffered click would let a frame pass
	# before the pick runs against a changed frame.
	_push_sync_mouse_click(corner_click, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (main.selected_ids as Array).size() == 1 \
				and int(main.selected_ids[0]) == int(corner_worker.get_meta("unit_id", -1)) \
				and int(main.selected_building_id) == -1,
			5.0, "the transparent corner click inside the Research Center's bounds did not select only the overlapping worker (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	# Park the spent worker south of the footprint so the roof-pick scans
	# below keep their unit-free pixels.
	var rc_catalogue: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get("ResearchCenter", {})
	var rc_half_depth := float(rc_catalogue.get("height", 0)) * 0.5
	var park_cells: Array[Vector2] = []
	for south in [2.0, 3.0, 4.0, 5.0]:
		park_cells.append(Vector2(floori(rc_view.global_position.x) + 0.5, floori(rc_view.global_position.z + rc_half_depth + south) + 0.5))
	if await _hop_worker_to_first_cell(corner_worker, park_cells, 0.9, "transparent-corner park") == Vector2.INF:
		return
	var rc_roof_point := _roof_pick_point(rc_view, camera, viewport_size, main)
	if rc_roof_point == Vector2.INF:
		_fail("Research Center painted silhouette exposes no opaque art pixel beyond the old center radius")
		return
	var clear_point := _clear_click_point(viewport_size, main)
	if clear_point == Vector2.INF:
		_fail("no empty pixel exists for the pre-pick deselection at maximum zoom")
		return
	_mouse_click(clear_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 and main.selected_ids.is_empty(),
			5.0, "the pre-pick deselection click did not clear the Bunkhouse selection"):
		return
	_mouse_click(rc_roof_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == 1 \
				and main.selected_ids.is_empty(),
			5.0, "left-click on the Research Center's projected roof did not select building 1"):
		return

	# Restore the prior zoom through real input like the gather leg — the
	# reset and any later camera-dependent probes keep their framing.
	var bunkhouse_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, bunkhouse_zoom_start)
	if not bunkhouse_zoom_restored or camera.size != bunkhouse_zoom_start:
		_fail("wheel zoom never restored the pre-pick camera size: %s" % camera.size)
		return

	# HPA-291/HPA-697 model state leg: every building view carries a Model
	# — the shared painted construction-site sprite exactly while the
	# snapshot reports incomplete, its painted kind sprite (Wall/Gate with
	# their directional sheet) once complete. The seeded-complete Research
	# Center guarantees a finished-model proof regardless of how far the
	# construction queue drained before the clear-out move leg;
	# economy_smoke owns the full site→sprite completion-swap journey.
	var model_offender := ["none"]
	if not await _wait_until(func():
			model_offender[0] = "a building view has no Model"
			var finished := 0
			for node in get_tree().get_nodes_in_group("building_views"):
				var view := node as Node3D
				var id := int(view.get_meta("building_id", -1))
				var kind := str(view.get_meta("building_kind", ""))
				if view.get_node_or_null("Model") == null:
					model_offender[0] = "%s %d has no Model" % [kind, id]
					return false
				if view.is_processing():
					model_offender[0] = "%s %d still polls _process after styling" % [kind, id]
					return false
				var complete := bool(GrusBridge.building_snapshot(id).get("complete", false))
				var model_error := SmokeHelpers.building_model_error(view, kind, complete)
				if not model_error.is_empty():
					model_offender[0] = "%s %d complete=%s: %s" % [kind, id, complete, model_error]
					return false
				var art_error := SmokeHelpers.view_art_error(view)
				if not art_error.is_empty():
					model_offender[0] = "%s %d: %s" % [kind, id, art_error]
					return false
				if complete:
					finished += 1
			model_offender[0] = "no completed building views yet"
			return finished >= 1,
			30.0, "building views never satisfied the site/finished model contract"):
		_fail("building-model offender: %s" % model_offender[0])
		return

	# HPA-1350 forbidden-phase gesture leg, folded into this restart's real
	# Playing->Start transition: the gesture acquired below must die on the
	# transition, and in Start — the forbidden camera phase — no press may
	# acquire, no masked motion may pan and no release may dispatch. The
	# existing start_match below reopens the match for the radius-steal leg.
	var forbidden_press := _gesture_ground_point(viewport_size, gesture_controller)
	if forbidden_press == Vector2.INF:
		_fail("no clear ground point for the forbidden-phase gesture probe")
		return
	if not await _await_status_mirror(gesture_controller, "the forbidden-phase gesture probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(forbidden_press)
	if gesture_controller.get("_right_pressed") != true:
		_fail("the Playing press before the restart did not acquire the gesture")
		return
	var restart_action := gesture_controller.get_node_or_null("HUD/SessionPanel/RestartButton") as Button
	if restart_action == null:
		_fail("main HUD has no Restart button for the restart shape check")
		return
	var restart_pre_evidence := _ring_restart_evidence()
	restart_action.pressed.emit()
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 10.0, _smoke_deadline_msec):
		_fail("restart did not restore the settled survival fixture after defense placement")
		return
	if not await _wait_until(
			func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Start",
			10.0, "restart did not return to Start after defense placement"):
		return
	# HPA-1108 restart check: the reseeded ring's vertical Walls and corners
	# must have their neighbour-rule shapes again on the fresh view nodes.
	var ring_shape_probe := ["ring Wall/Gate shapes not applied yet"]
	if not await _wait_until(func():
			ring_shape_probe[0] = _ring_shape_error()
			return ring_shape_probe[0].is_empty(),
			10.0, "restart did not restore the ring's Wall/Gate shapes",
			func(): return ring_shape_probe[0]):
		return
	# The bridge snapshot can read Start a physics step before
	# _refresh_session consumes the edge (and process_frame fires before
	# _process), so two frames must pass before the gesture read.
	await get_tree().process_frame
	await get_tree().process_frame
	if gesture_controller.get("_right_pressed") == true:
		_fail("the real transition to the forbidden Start phase kept the gesture alive")
		return
	var forbidden_revision := int(GrusBridge.command_feedback_revision())
	var forbidden_camera := camera.position
	if not await _await_status_mirror(gesture_controller, "the forbidden Start-phase press probe's status mirror never settled"):
		return
	command_status.text = "<no command issued>"
	_push_right_press(forbidden_press)
	if gesture_controller.get("_right_pressed") == true:
		_fail("a press inside the forbidden Start phase acquired a gesture")
		return
	_push_right_motion(forbidden_press, forbidden_press + Vector2(12.0, 0.0))
	if not camera.position.is_equal_approx(forbidden_camera):
		_fail("a masked motion inside the forbidden Start phase panned the camera")
		return
	_push_right_release(forbidden_press + Vector2(12.0, 0.0))
	var forbidden_tick0 := int(GrusBridge.sim_tick())
	if not await _wait_sim_drain(forbidden_tick0, "the forbidden Start-phase release probe's sim never drained past the release"):
		return
	if command_status.text != "<no command issued>" \
			or int(GrusBridge.command_feedback_revision()) != forbidden_revision:
		_fail("a release inside the forbidden Start phase dispatched a command: %s" % command_status.text)
		return
	if not await _wait_until(func():
			var restarted_view := _building_view(1)
			return restarted_view != null \
				and str(restarted_view.get_meta("building_kind", "")) == "ResearchCenter" \
				and SmokeHelpers.building_model_error(restarted_view, "ResearchCenter", true).is_empty(),
			5.0, "restart left the new Research Center without its painted sprite"):
		return
	# Restart wipes banked research with the match: the dynamic snapshot and
	# the HUD both read zero, and Analyze disables outside Playing.
	if float(GrusBridge.research_snapshot().get("points", -1.0)) != 0.0:
		_fail("restart did not reset research points: %s" % [GrusBridge.research_snapshot()])
		return
	if not await _wait_until(func():
			return research_bar.value == 0.0 and analyze_button.disabled,
			5.0, "restart left stale research HUD progress or an enabled Analyze"):
		return

	wave_error = SmokeHelpers.no_launched_wave_error("general smoke")
	if not wave_error.is_empty():
		_fail(wave_error)
		return

	if not GrusBridge.start_match():
		_fail("radius-steal leg could not reopen the match")
		return
	if SmokeHelpers.capture_enabled() and not await _capture_ring_after_restart(camera, restart_pre_evidence):
		return
	var steal_rc := _building_view(1)
	if steal_rc == null or (steal_rc.get_node_or_null("Model") as Node3D) == null:
		_fail("restarted Research Center view is missing its model for the radius-steal leg")
		return
	var rc_footprint_depth := float(building_catalogue.get("ResearchCenter", {}).get("height", 0))
	if rc_footprint_depth <= 0.0:
		_fail("catalogue exposes no Research Center height for the radius-steal leg")
		return
	var steal_row := floori(steal_rc.global_position.z - rc_footprint_depth * 0.5) - 2
	var anchor_x_min := floori(steal_rc.global_position.x - rc_footprint_depth * 0.5)
	var anchor_candidates: Array[Vector2i] = []
	for x in range(anchor_x_min - 1, anchor_x_min + int(rc_footprint_depth) + 2):
		anchor_candidates.append(Vector2i(x, steal_row))
	var rc_ground_x := steal_rc.global_position.x
	anchor_candidates.sort_custom(func(a: Vector2i, b: Vector2i) -> bool:
		return absf(a.x + 0.5 - rc_ground_x) < absf(b.x + 0.5 - rc_ground_x))
	var wall_anchor := Vector2i(-1, -1)
	for candidate_anchor in anchor_candidates:
		var anchor_preview: Dictionary = GrusBridge.placement_preview("Wall", candidate_anchor.x, candidate_anchor.y)
		if bool(anchor_preview.get("valid", false)):
			wall_anchor = candidate_anchor
			break
	if wall_anchor.x < 0:
		_fail("no valid Wall anchor along the Research Center's north edge")
		return
	var buildings_before_wall := SmokeHelpers.building_ids(get_tree())
	if not GrusBridge.place_building("Wall", wall_anchor.x, wall_anchor.y):
		_fail("radius-steal Wall placement was not queued")
		return
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the radius-steal Wall construction")
		return
	# One shared 30s envelope for view-appear + completion (the original
	# single _wait_until budget), also capped by the smoke-wide deadline:
	# the completion wait gets only the time the view wait did not use.
	var steal_wall_deadline := mini(Time.get_ticks_msec() + 30000, _smoke_deadline_msec)
	var steal_wall_id := await SmokeHelpers.wait_new_building_id(get_tree(),
		buildings_before_wall, "Wall", wall_anchor, 1200, 30.0, steal_wall_deadline)
	if steal_wall_id < 0:
		_fail("the radius-steal Wall view never appeared")
		return
	if not await _wait_until(func():
			var view := _building_view(steal_wall_id)
			return view != null \
				and bool(GrusBridge.building_snapshot(steal_wall_id).get("complete", false)) \
				and SmokeHelpers.building_model_error(view, "Wall", true).is_empty(),
			_budget_left_s(steal_wall_deadline), "the placed Wall never completed with its styled model"):
		return
	var steal_wall := _building_view(steal_wall_id)
	if steal_wall == null:
		_fail("the completed radius-steal Wall view disappeared")
		return
	var park_ids := PackedInt32Array()
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		if int(unit_node.get_meta("team_id", -1)) == 1:
			park_ids.append(int(unit_node.get_meta("unit_id")))
	if park_ids.is_empty():
		_fail("no Team-1 workers remain for the radius-steal park")
		return
	var park_target := Vector2(steal_rc.global_position.x - 27.5, steal_rc.global_position.z - 3.5)
	var park_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(park_ids, park_target):
		_fail("radius-steal worker park move was not queued")
		return
	if not await _wait_until(_accepted_since.bind(park_revision), 10.0,
			"the radius-steal park move was not accepted by the sim"):
		return
	# Stationary-gate regression probe: the 27-cell park march keeps every
	# worker under a live MoveOrder across several 20 Hz ticks even at 20x,
	# and a marching worker keeps WorkerTask::Idle — so an Idle gate that
	# reads the task snapshot alone reports a mover "idle". The gate must
	# consult economy_snapshot's idle set (Worker + Idle + no MoveOrder).
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		var marching := unit_node as Node3D
		if marching != null and int(marching.get_meta("team_id", -1)) == 1 \
				and _unit_idle(marching):
			_fail("the stationary gate reported worker %d idle mid-march on the radius-steal park" % int(marching.get_meta("unit_id", -1)))
			return
	if not await _wait_until(func():
			for unit_node in get_tree().get_nodes_in_group("unit_views"):
				var unit := unit_node as Node3D
				if unit == null or int(unit.get_meta("team_id", -1)) != 1:
					continue
				if unit.global_position.distance_to(Vector3(park_target.x, 0.0, park_target.y)) > 5.0:
					return false
			return true,
			30.0, "radius-steal workers never parked clear of the Research Center"):
		return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the radius-steal park")
		return
	SmokeHelpers.push_mouse_click(get_tree(),
		_minimap_click_point(minimap, Vector2(steal_rc.global_position.x, steal_rc.global_position.z)),
		MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	await get_tree().process_frame
	var steal_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, wide_camera_size)
	if not steal_zoom_restored or not is_equal_approx(camera.size, wide_camera_size):
		_fail("wheel zoom never restored the wide camera size for the radius-steal pick: %s" % camera.size)
		return
	var steal_point := _radius_steal_pick_point(steal_rc, steal_wall, camera, viewport_size, main)
	if steal_point == Vector2.INF:
		_fail("no Research Center opaque art pixel lands inside the Wall's center radius while staying outside its art rect")
		return
	var wall_screen := camera.unproject_position(steal_wall.global_position)
	var rc_screen_steal := camera.unproject_position(steal_rc.global_position)
	var radius_hit := main.call("_building_at", steal_point, 1) as Node3D
	if radius_hit != steal_rc:
		_fail("a Research Center roof pixel %.2fpx from the Wall center and %.2fpx from the Research Center center picked %s — the legacy center radius let the neighbor steal the click" % [
			wall_screen.distance_to(steal_point), rc_screen_steal.distance_to(steal_point),
			str(radius_hit.get_meta("building_kind", radius_hit)) if radius_hit != null else "nothing"])
		return
	# Opt-in real-render evidence of the unit/building overlap framing.
	var steal_capture := await SmokeHelpers.capture_frame(get_tree(), "radius-steal-framing")
	if not steal_capture.is_empty():
		_fail(steal_capture)
		return
	var deselect_screen := _clear_click_point(viewport_size, main)
	if deselect_screen == Vector2.INF:
		_fail("no empty pixel exists for the pre-steal deselection")
		return
	_mouse_click(deselect_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 and main.selected_ids.is_empty(),
			5.0, "the pre-steal deselection click did not clear the selection"):
		return
	_mouse_click(steal_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == 1 and main.selected_ids.is_empty(),
			5.0, "left-click on the Research Center roof beside the styled Wall selected building %d units=%s" % [
				int(main.selected_building_id), main.selected_ids]):
		return
	var fallback_screen := _clear_click_point(viewport_size, main)
	if fallback_screen == Vector2.INF:
		_fail("no empty pixel exists for the unstyled-view fallback probe")
		return
	var fallback_origin := camera.project_ray_origin(fallback_screen)
	var fallback_direction := camera.project_ray_normal(fallback_screen)
	if absf(fallback_direction.y) < 0.0001:
		_fail("the fallback-probe camera ray never reaches the ground")
		return
	var fallback_ground := fallback_origin + fallback_direction * (-fallback_origin.y / fallback_direction.y)
	var unready_view := building_view_scene.instantiate() as Node3D
	unready_view.set_meta("team_id", 1)
	unready_view.position = Vector3(fallback_ground.x, 0.0, fallback_ground.z)
	unready_view.visible = true
	add_child(unready_view)
	await get_tree().process_frame
	if (main.call("_building_at", fallback_screen, 0) as Node3D) != unready_view:
		_fail("the center-radius fallback did not pick the unstyled building view")
		return
	var fallback_side := Vector2(signf(viewport_center.x - fallback_screen.x) * (main.CLICK_RADIUS + 5.0), 0.0)
	if (main.call("_building_at", fallback_screen + fallback_side, 0) as Node3D) == unready_view:
		_fail("the unstyled view was picked beyond its center-radius fallback")
		return
	# HPA-697 fix round 1: the fallback must be proven as such — the view is
	# returned with INF depth, never an opaque hit — and a real left-click
	# with an eligible unit on the same pixel must select only that unit.
	var fallback_setup: Dictionary = main.call("_building_hit_at", fallback_screen, 0)
	if fallback_setup.get("view") != unready_view or not is_inf(float(fallback_setup.get("depth", INF))):
		_fail("the unstyled-view probe point is not a genuine fallback hit (view with INF depth): hit=%s" % str(fallback_setup))
		return
	var fallback_workers: Array[Node3D] = []
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		var view := unit_node as Node3D
		if view != null and int(view.get_meta("team_id", -1)) == 1:
			fallback_workers.append(view)
	if fallback_workers.is_empty():
		_fail("no Team-1 worker remains for the fallback-vs-unit click leg")
		return
	# Commit only to cells whose arrival can keep the worker inside the
	# fallback pixel: the 0.45-unit arrival tolerance is ~6 px at this
	# framing, so a cell projecting beyond CLICK_RADIUS - 2.0 - 6px could
	# be committed by the hop helper only to fail the post-hop check.
	var fallback_px_per_unit := viewport_size.y / maxf(camera.size, 0.001)
	var fallback_margin_px: float = main.CLICK_RADIUS - 2.0 - 0.45 * fallback_px_per_unit
	var fallback_cells: Array[Vector2] = []
	for offset in [Vector2.ZERO, Vector2(1, 0), Vector2(-1, 0), Vector2(0, 1), Vector2(0, -1),
			Vector2(2, 0), Vector2(-2, 0), Vector2(0, 2), Vector2(0, -2)]:
		var cell: Vector2 = Vector2(floori(fallback_ground.x) + 0.5, floori(fallback_ground.z) + 0.5) + offset
		var arrival_screen: Vector2 = camera.unproject_position(Vector3(cell.x, 0.0, cell.y))
		if arrival_screen.distance_to(fallback_screen) <= fallback_margin_px:
			fallback_cells.append(cell)
	if fallback_cells.is_empty():
		_fail("no fallback cell projects inside the pick margin at this framing")
		return
	var fallback_worker: Node3D = fallback_workers[0]
	if await _hop_worker_to_first_cell(fallback_worker, fallback_cells, 0.45, "fallback-vs-unit") == Vector2.INF:
		return
	var fallback_unit_screen := camera.unproject_position(fallback_worker.global_position)
	if fallback_unit_screen.distance_to(fallback_screen) > main.CLICK_RADIUS - 2.0:
		_fail("the hopped fallback worker's projection left the fallback pixel (%.1fpx)" % fallback_unit_screen.distance_to(fallback_screen))
		return
	_mouse_click(fallback_screen, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return (main.selected_ids as Array).size() == 1 \
				and int(main.selected_ids[0]) == int(fallback_worker.get_meta("unit_id", -1)) \
				and int(main.selected_building_id) == -1,
			5.0, "the 20px fallback building stole the left-click from the overlapping unit (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	unready_view.free()

	# HPA-697 Step 2 unit/building overlap legs through real input. The
	# radius-steal park keeps every other worker clear, so each hop leaves
	# exactly one eligible unit near the Research Center's scanned pixels.
	# The overlap probes and their restore target all assume the wide 54
	# framing the radius-steal leg left behind; an intervening zoom would let
	# the checks run at the wrong size yet still pass a self-sampled restore.
	if not is_equal_approx(camera.size, wide_camera_size):
		_fail("the overlap legs did not start at the wide %.1f framing: %.1f" % [
			wide_camera_size, camera.size])
		return
	var overlap_workers: Array[Node3D] = []
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		var view := unit_node as Node3D
		if view != null and int(view.get_meta("team_id", -1)) == 1:
			overlap_workers.append(view)
	overlap_workers.sort_custom(func(a: Node3D, b: Node3D) -> bool:
		return int(a.get_meta("unit_id", -1)) < int(b.get_meta("unit_id", -1)))
	if overlap_workers.size() < 3:
		_fail("fewer than three Team-1 workers remain for the overlap legs")
		return
	var overlap_rc := steal_rc
	var rc_center := overlap_rc.global_position
	# Unit in front of the painted facade keeps the click: hop a worker just
	# south of the footprint and click an opaque pixel deeper than its +0.15
	# body reference.
	var south_spot := Vector2(floori(rc_center.x) + 0.5, floori(rc_center.z + rc_footprint_depth * 0.5 + 1.0) + 0.5)
	if not await _hop_worker(overlap_workers[0], south_spot, 1.6, "overlap-front"):
		return
	var front_point := _overlap_pick_point(overlap_rc, overlap_workers[0], true, camera, viewport_size, main)
	if front_point == Vector2.INF:
		_fail("no opaque Research Center pixel sits deeper than the south worker's body reference")
		return
	if (main.call("_unit_pick_at", front_point, 1, main.call("_building_hit_at", front_point, 0)) as Node3D) != overlap_workers[0]:
		_fail("the front worker left the scanned overlap pick point before the click")
		return
	# The fallback leg can leave this same Worker selected — a verdict poll
	# sampling that stale selection would pass without the front click ever
	# being read. Deselect through real input first, as the beam and
	# zoom-out legs already do.
	var front_clear := _clear_click_point(viewport_size, main)
	if front_clear == Vector2.INF:
		_fail("no empty pixel exists to deselect before the front-overlap click")
		return
	_mouse_click(front_clear, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 and (main.selected_ids as Array).is_empty(),
			5.0, "the pre-front-overlap deselection click did not clear the selection"):
		return
	_mouse_click(front_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(overlap_workers[0].get_meta("unit_id", -1)) in main.selected_ids \
				and int(main.selected_building_id) == -1,
			5.0, "the Research Center facade stole the click from the worker in front of it (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	# Opt-in real-render evidence: the selected worker stands in front of the
	# painted facade it just out-competed for this click.
	if SmokeHelpers.capture_enabled():
		var overlap_front_capture := await SmokeHelpers.capture_frame(get_tree(), "overlap-front")
		if not overlap_front_capture.is_empty():
			_fail(overlap_front_capture)
			return
	# Far unit behind the opaque roof loses: hop a second worker just north
	# of the footprint and click an opaque pixel strictly in front of that
	# body reference — the silhouette must win the click.
	var north_spot := Vector2(floori(rc_center.x) + 0.5, floori(rc_center.z - rc_footprint_depth * 0.5 - 1.0) + 0.5)
	if not await _hop_worker(overlap_workers[1], north_spot, 1.6, "overlap-behind"):
		return
	var behind_point := _overlap_pick_point(overlap_rc, overlap_workers[1], false, camera, viewport_size, main)
	if behind_point == Vector2.INF:
		_fail("no opaque Research Center pixel sits in front of the north worker's body reference")
		return
	if (main.call("_unit_pick_at", behind_point, 1) as Node3D) != overlap_workers[1]:
		_fail("the behind worker left the scanned overlap pick point before the click")
		return
	_mouse_click(behind_point, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == int(overlap_rc.get_meta("building_id", -1)) \
				and (main.selected_ids as Array).is_empty(),
			5.0, "the unit behind the opaque roof stole the facade click (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	# Opt-in real-render evidence: the opaque painted roof won this click over
	# the worker standing behind it, so the frame shows the selected Research
	# Center with the occluded worker hidden by the art.
	if SmokeHelpers.capture_enabled():
		var overlap_behind_capture := await SmokeHelpers.capture_frame(get_tree(), "overlap-behind")
		if not overlap_behind_capture.is_empty():
			_fail(overlap_behind_capture)
			return
	# The depth contract holds at both authored framings (spec): repeat the
	# behind-roof click at the wheel-zoomed-out prior 72 view through real
	# input, then restore the wide 54 size for the later legs.
	var overlap_zoom_reached := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, PRIOR_CAMERA_SIZE)
	if not overlap_zoom_reached or not is_equal_approx(camera.size, PRIOR_CAMERA_SIZE):
		_fail("wheel-out never reached the %.1f zoom-out overlap framing: %.1f" % [
			PRIOR_CAMERA_SIZE, camera.size])
		return
	var zoomout_clear := _clear_click_point(viewport_size, main)
	if zoomout_clear == Vector2.INF:
		_fail("no empty pixel exists to deselect before the zoom-out overlap click")
		return
	_mouse_click(zoomout_clear, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 and (main.selected_ids as Array).is_empty(),
			5.0, "the pre-zoom-out deselection click did not clear the selection"):
		return
	var behind_point_zoomout := _overlap_pick_point(overlap_rc, overlap_workers[1], false, camera, viewport_size, main)
	if behind_point_zoomout == Vector2.INF:
		_fail("no opaque Research Center pixel sits in front of the north worker at the zoom-out framing")
		return
	if (main.call("_unit_pick_at", behind_point_zoomout, 1) as Node3D) != overlap_workers[1]:
		_fail("the behind worker left the zoom-out overlap pick point before the click")
		return
	_mouse_click(behind_point_zoomout, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == int(overlap_rc.get_meta("building_id", -1)) \
				and (main.selected_ids as Array).is_empty(),
			5.0, "the zoom-out behind-roof click did not select the Research Center (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	# Opt-in real-render evidence: the same opaque-roof-wins verdict at the
	# zoomed-out framing.
	if SmokeHelpers.capture_enabled():
		var overlap_zoomout_capture := await SmokeHelpers.capture_frame(get_tree(), "overlap-behind-zoomout")
		if not overlap_zoomout_capture.is_empty():
			_fail(overlap_zoomout_capture)
			return
	# The spec's overlap contract spans both directions at both framings, so
	# the south worker's facade click must also win while still zoomed out:
	# deselect, then click the same front-of-silhouette pixel class.
	var zoomout_front_clear := _clear_click_point(viewport_size, main)
	if zoomout_front_clear == Vector2.INF:
		_fail("no empty pixel exists to deselect before the zoom-out front-worker click")
		return
	_mouse_click(zoomout_front_clear, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(main.selected_building_id) == -1 and (main.selected_ids as Array).is_empty(),
			5.0, "the pre-zoom-out-front deselection click did not clear the selection"):
		return
	var front_point_zoomout := _overlap_pick_point(overlap_rc, overlap_workers[0], true, camera, viewport_size, main)
	if front_point_zoomout == Vector2.INF:
		_fail("no opaque Research Center pixel sits deeper than the south worker's body reference at the zoom-out framing")
		return
	if (main.call("_unit_pick_at", front_point_zoomout, 1, main.call("_building_hit_at", front_point_zoomout, 0)) as Node3D) != overlap_workers[0]:
		_fail("the front worker left the zoom-out overlap pick point before the click")
		return
	_mouse_click(front_point_zoomout, MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(overlap_workers[0].get_meta("unit_id", -1)) in main.selected_ids \
				and int(main.selected_building_id) == -1,
			5.0, "the Research Center facade stole the zoom-out click from the worker in front of it (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return
	# Opt-in real-render evidence: the front-worker-wins verdict at the
	# zoomed-out framing.
	if SmokeHelpers.capture_enabled():
		var overlap_front_zoomout_capture := await SmokeHelpers.capture_frame(get_tree(), "overlap-front-zoomout")
		if not overlap_front_zoomout_capture.is_empty():
			_fail(overlap_front_zoomout_capture)
			return
	var overlap_zoom_restored := await SmokeHelpers.wheel_to_camera_size(
		get_tree(), camera, wide_camera_size)
	if not overlap_zoom_restored or not is_equal_approx(camera.size, wide_camera_size):
		_fail("wheel zoom never restored the wide %.1f framing after the zoom-out overlap leg: %.1f" % [
			wide_camera_size, camera.size])
		return
	# A completed Gate's shallow plinth must not take a Worker's click: place
	# a real Gate through the bridge, march a worker into its corridor cell
	# and click the worker's own projection.
	var gate_anchor := Vector2i(-1, -1)
	var gate_hud_rects := SmokeHelpers.hud_rects(get_node("Main/HUD"))
	for dy in range(2, 9):
		for dx in range(-6, 7):
			var candidate := Vector2i(floori(rc_center.x) + dx, floori(rc_center.z + rc_footprint_depth * 0.5) + dy)
			var near_unit := false
			for unit_node in get_tree().get_nodes_in_group("unit_views"):
				var unit_view := unit_node as Node3D
				if unit_view != null and Vector2(unit_view.global_position.x, unit_view.global_position.z) \
						.distance_to(Vector2(float(candidate.x) + 0.5, float(candidate.y) + 0.5)) < 1.5:
					near_unit = true
					break
			if near_unit:
				continue
			var preview: Dictionary = GrusBridge.placement_preview("Gate", candidate.x, candidate.y)
			if not bool(preview.get("valid", false)):
				continue
			var cell_screen := camera.unproject_position(Vector3(float(candidate.x) + 0.5, 0.0, float(candidate.y) + 0.5))
			if not Rect2(Vector2.ZERO, viewport_size).has_point(cell_screen) \
					or gate_hud_rects.any(func(rect: Rect2) -> bool: return rect.has_point(cell_screen)):
				continue
			gate_anchor = candidate
			break
		if gate_anchor.x >= 0:
			break
	if gate_anchor.x < 0:
		_fail("no valid on-screen Gate anchor south of the Research Center for the corridor click")
		return
	var buildings_before_gate := SmokeHelpers.building_ids(get_tree())
	if not GrusBridge.place_building("Gate", gate_anchor.x, gate_anchor.y):
		_fail("the corridor-click Gate placement was not queued")
		return
	var gate_id := await SmokeHelpers.wait_new_building_id(get_tree(),
		buildings_before_gate, "Gate", gate_anchor, 1200, 10.0, _smoke_deadline_msec)
	if gate_id < 0:
		_fail("the placed Gate never produced a building view")
		return
	var gate_view := _building_view(gate_id)
	if gate_view == null:
		_fail("the placed Gate view disappeared before completion")
		return
	if not await _wait_until(func():
			return bool(GrusBridge.building_snapshot(gate_id).get("complete", false)) \
				and SmokeHelpers.building_model_error(gate_view, "Gate", true).is_empty(),
			30.0, "the corridor-click Gate never completed with its styled model"):
		return
	var crossing_cell := Vector2i(gate_anchor.x, gate_anchor.y - 1)
	var crossing_goal := Vector2(crossing_cell.x + 0.5, crossing_cell.y + 0.5)
	# A released builder can idle on the direct north cell. Use that worker
	# for the crossing when present: staging it south clears the blocking cell
	# instead of accepting a lateral route that never enters the Gate.
	var gate_worker: Node3D = overlap_workers[2]
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		if view == null or int(view.get_meta("team_id", -1)) != 1 \
				or str(view.get_meta("unit_kind", "")) != "Worker":
			continue
		var id := int(view.get_meta("unit_id", -1))
		var snapshot: Dictionary = GrusBridge.unit_task_snapshot(id)
		if floori(float(snapshot.get("pos_x", 0.0))) == crossing_cell.x \
				and floori(float(snapshot.get("pos_y", 0.0))) == crossing_cell.y:
			gate_worker = view
			break
	# A Gate cell rejects move goals (the sim only clears it as a waypoint),
	# so stage the worker south of the Gate, march it THROUGH the corridor
	# and stop it inside — then click its own projection like a crossing
	# Worker's click.
	var gate_center := Vector2(gate_view.global_position.x, gate_view.global_position.z)
	var stage_cell := Vector2(float(gate_anchor.x) + 0.5, float(gate_anchor.y) + 2.5)
	var gate_worker_id := int(gate_worker.get_meta("unit_id", -1))
	if not await _hop_worker(gate_worker, stage_cell, 1.0, "gate-stage"):
		return
	var staged_snapshot: Dictionary = GrusBridge.unit_task_snapshot(gate_worker_id)
	if floori(float(staged_snapshot.get("pos_x", 0.0))) != gate_anchor.x \
			or floori(float(staged_snapshot.get("pos_y", 0.0))) != gate_anchor.y + 2:
		_fail("the gate-stage worker did not settle due south of the Gate: target=%s snapshot=%s" % [
			str(stage_cell), str(staged_snapshot)])
		return
	# The Worker moves 6 cells/s (0.3 per 20 Hz tick): at windowed
	# software-render frame rates the synced view advances further than the
	# 0.3-cell entry window between two rendered samples, so the mid-corridor
	# transit is only catchable at a reduced sim rate. The corridor sample
	# below reads the authoritative sim position each physics tick, never the
	# interpolated view; the march speed itself never changes.
	if not GrusBridge.set_sim_speed(0.25):
		_fail("could not slow the sim for the gate corridor crossing")
		return
	# Only the direct north cell proves the corridor route: the staged start
	# is due south, so its shortest path must pass through the Gate. Lateral
	# goals can go around it, and an occupied direct cell lets the sim
	# substitute a neighbour, so both cases must fail loudly here.
	var crossing_revision := int(GrusBridge.command_feedback_revision())
	if not GrusBridge.move_units(PackedInt32Array([gate_worker_id]), crossing_goal):
		_fail("the direct gate crossing move to %s was not queued" % str(crossing_goal))
		return
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > crossing_revision,
			10.0, "the direct gate crossing move produced no authoritative verdict",
			func(): return "feedback=%s code=%d" % [
				GrusBridge.command_feedback(), int(GrusBridge.last_reject_code())]):
		return
	var crossing_verdict := str(GrusBridge.command_feedback())
	if not crossing_verdict.begins_with("Command accepted"):
		_fail("the direct gate crossing move was rejected: %s (code %d)" % [
			crossing_verdict, int(GrusBridge.last_reject_code())])
		return
	var goal_snapshot: Dictionary = GrusBridge.unit_task_snapshot(gate_worker_id)
	if int(goal_snapshot.get("move_goal_x", -1)) != crossing_cell.x \
			or int(goal_snapshot.get("move_goal_y", -1)) != crossing_cell.y:
		_fail("the direct gate crossing cell was not assignable; a neighbour cannot prove the corridor route: verdict=%s snapshot=%s" % [
			crossing_verdict, str(goal_snapshot)])
		return
	# Entry evidence is authoritative-sim, not the exact view center: a
	# separation push or a starved host's sampling can keep the closest
	# sampled approach ~0.35 from the center (CI x86 Linux timed out on the
	# old 0.15 view-center radius while the local run passed). Accept the
	# worker inside the Gate cell within 0.45 of the cell center — the same
	# radius the stop-inside leg below requires, so the stop can hold — or
	# the legacy 0.15 view-center sample. A sample north of the cell cannot
	# pass: stopping there would leave the worker outside the stop-inside
	# radius, so the corridor wait must not accept a skipped cell.
	var gate_cell_center := Vector2(float(gate_anchor.x) + 0.5, float(gate_anchor.y) + 0.5)
	if not await _wait_until(func():
			var snap: Dictionary = GrusBridge.unit_task_snapshot(gate_worker_id)
			var sim_pos := Vector2(float(snap.get("pos_x", 0.0)), float(snap.get("pos_y", 0.0)))
			var in_gate_cell := Vector2i(floori(sim_pos.x), floori(sim_pos.y)) == gate_anchor
			return (in_gate_cell and sim_pos.distance_to(gate_cell_center) <= 0.45) \
				or sim_pos.distance_to(Vector2(gate_center.x, gate_center.y)) <= 0.15,
			10.0, "the crossing worker never entered the Gate corridor",
			func():
				var view := _unit_view(gate_worker_id)
				var snap: Dictionary = GrusBridge.unit_task_snapshot(gate_worker_id)
				return "id=%d task=%s sim=(%s,%s) view=%s gate=%s anchor=%s" % [
					gate_worker_id, str(snap),
					str(snap.get("pos_x", 0.0)), str(snap.get("pos_y", 0.0)),
					str(Vector2(view.global_position.x, view.global_position.z)) if view != null else "gone",
					str(gate_center), str(gate_anchor)]):
		return
	if not GrusBridge.stop_units(PackedInt32Array([gate_worker_id])):
		_fail("the corridor stop was not queued")
		return
	if not await _wait_until(func():
			var view := _unit_view(gate_worker_id)
			return view != null and _unit_idle(view) \
				and Vector2(view.global_position.x, view.global_position.z).distance_to(gate_center) <= 0.45,
			5.0, "the corridor worker never settled inside the Gate cell"):
		return
	for _settle in 3:
		await get_tree().process_frame
	# Opt-in real-render evidence: a Worker stopped inside the finished Gate's
	# corridor — the clickable crossing the depth contract protects.
	if SmokeHelpers.capture_enabled():
		var gate_crossing_capture := await SmokeHelpers.capture_frame(get_tree(), "gate-crossing")
		if not gate_crossing_capture.is_empty():
			_fail(gate_crossing_capture)
			return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the gate corridor crossing")
		return
	# The +0.15 body anchor is what keeps a crossing Worker selectable: at
	# this framing the painted Gate art yields a real hit just behind the
	# anchor, so pin the exact comparison — a loosened anchor or a flipped
	# rule would hand the click to the Gate and fail both this check and the
	# real selection below.
	var anchor_screen: Vector2 = camera.unproject_position(gate_worker.global_position)
	var anchor_hit: Dictionary = main.call("_building_hit_at", anchor_screen, 1)
	var anchor_origin: Vector3 = camera.project_ray_origin(anchor_screen)
	var anchor_dir: Vector3 = camera.project_ray_normal(anchor_screen)
	var anchor_unit_depth: float = (gate_worker.global_position + Vector3(0.0, 0.15, 0.0) - anchor_origin).dot(anchor_dir)
	var anchor_building_depth: float = float(anchor_hit.get("depth", INF))
	if anchor_hit.get("view") != gate_view or anchor_building_depth >= INF:
		_fail("the corridor click no longer yields a real Gate plinth hit for the +0.15 anchor check (view=%s depth=%s)" % [str(anchor_hit.get("view")), str(anchor_building_depth)])
		return
	if anchor_building_depth <= anchor_unit_depth:
		_fail("the Gate plinth hit is no longer strictly behind the Worker's +0.15 body anchor (plinth=%.3f anchor=%.3f)" % [anchor_building_depth, anchor_unit_depth])
		return
	# The +0.15 rule only decides a pick whose ray misses the unit mesh —
	# the centred click can resolve through the mesh path instead. Feed
	# the real plinth hit to the controller's comparison along a ray that
	# provably misses the Worker mesh, so the mesh-miss branch and the
	# real anchor constant are what get exercised — not a test-local copy.
	var anchor_rule_checked := false
	for offset in [Vector2(6, 0), Vector2(-6, 0), Vector2(0, 6), Vector2(0, -6),
			Vector2(9, 0), Vector2(-9, 0), Vector2(0, 9), Vector2(0, -9),
			Vector2(12, 0), Vector2(-12, 0), Vector2(15, 0), Vector2(-15, 0)]:
		var anchor_probe_screen: Vector2 = anchor_screen + offset
		if (main.call("_unit_mesh_hit_at", anchor_probe_screen).get("view") as Node3D) != null:
			continue
		var anchor_probe_origin: Vector3 = camera.project_ray_origin(anchor_probe_screen)
		var anchor_probe_direction: Vector3 = camera.project_ray_normal(anchor_probe_screen)
		if bool(main.call("_building_beats_unit", anchor_hit, gate_worker, anchor_probe_origin, anchor_probe_direction)):
			_fail("the Gate plinth outranks the Worker's body anchor on a mesh-miss pick inside its corridor")
			return
		anchor_rule_checked = true
		break
	if not anchor_rule_checked:
		_fail("no mesh-miss ray beside the Worker exercised the controller's +0.15 body-anchor rule")
		return
	_mouse_click(camera.unproject_position(gate_worker.global_position), MOUSE_BUTTON_LEFT)
	if not await _wait_until(func():
			return int(gate_worker.get_meta("unit_id", -1)) in main.selected_ids \
				and int(main.selected_building_id) == -1,
			5.0, "the completed Gate stole the click from the Worker inside its corridor (units=%s building=%s)" % [str(main.selected_ids), str(main.selected_building_id)]):
		return

	# The plinth click above covers only the shallow threshold: a completed
	# Gate also spans an overhead beam ring across the corridor, and a
	# Worker parked just inside its rear half projects its upper body over
	# beam pixels the beam can be nearer than the feet anchor yet still sit
	# behind — the one place the feet-reference rule could hand the click to
	# the Gate although the Worker's mesh occludes the beam there. Sample
	# the parked position the corridor leg just left the Worker in (the
	# march starts there, so the first in-band scan is the parked scan) and
	# then both march directions through the corridor at 0.05x, scanning
	# once per distinct view position inside the Gate cell per direction:
	# rescanning the same interpolated transform every frame only starves
	# a slow host. (The parked sample is also the arch-stable one: the
	# walk bob/waddle settle to zero at rest, and a north/south march
	# never flips the sprite, so rest geometry depends only on position.) The
	# verdict click fires only on a pick re-derived at the post-deselect
	# position, so march drift can never slide the ray off the mesh edge
	# into the anchor rule it is meant to discriminate. The deselection
	# click first empties the selection so the verdict can only ever come
	# from the beam click itself, never a stale selection.
	var beam_verdict := false
	var beam_gate_depth := -1.0
	var beam_unit_depth := -1.0
	var beam_click := Vector2.INF
	var beam_scans := 0
	var beam_last_scan_pos := Vector2.INF
	var beam_z_min := INF
	var beam_z_max := -INF
	if not GrusBridge.set_sim_speed(0.05):
		_fail("could not slow the sim for the beam-overlap transit")
		return
	# Reserve the tail: clamp to 1.5 s before the smoke deadline so a verdict
	# landing at the deadline edge still leaves stop/idle/print some budget
	# (the direct idle pre-check below covers an already-idle worker).
	var beam_deadline := mini(Time.get_ticks_msec() + 15000, _smoke_deadline_msec - 1500)
	for beam_goal in [Vector2(gate_center.x, gate_center.y - 2.0),
			Vector2(gate_center.x, gate_center.y + 2.0)]:
		if beam_verdict or Time.get_ticks_msec() >= beam_deadline:
			break
		var beam_revision := int(GrusBridge.command_feedback_revision())
		if not GrusBridge.move_units(PackedInt32Array([gate_worker_id]), beam_goal):
			_fail("the beam-overlap transit move was not queued")
			return
		if not await _wait_until(_accepted_since.bind(beam_revision),
				minf(10.0, _budget_left_s(beam_deadline)),
				"the beam-overlap transit move was not accepted by the sim"):
			return
		# Each direction rescans: the walk-bob phase at a given position
		# differs northbound vs southbound, so samples are not shared.
		beam_last_scan_pos = Vector2.INF
		while not beam_verdict and Time.get_ticks_msec() < beam_deadline:
			var transit_view := _unit_view(gate_worker_id)
			if transit_view == null:
				break
			var transit_z := transit_view.global_position.z
			var transit_pos := Vector2(transit_view.global_position.x, transit_z)
			# Scan once per distinct position inside the whole Gate cell
			# (gate_center is the cell centre, so the cell is ±0.5; the
			# north edge keeps the previous -0.55 reach): the first scan
			# of a march is the parked position the corridor leg left, and
			# positions the interpolated view merely repeats between
			# scans would only re-derive the identical pick at full cost.
			var in_beam_band := transit_z > gate_center.y - 0.55 \
					and transit_z < gate_center.y + 0.5
			if in_beam_band and (beam_last_scan_pos == Vector2.INF \
					or transit_pos.distance_to(beam_last_scan_pos) >= 0.05):
				beam_last_scan_pos = transit_pos
				beam_scans += 1
				beam_z_min = minf(beam_z_min, transit_z)
				beam_z_max = maxf(beam_z_max, transit_z)
				var transit_model := transit_view.get_node_or_null("Model") as Node3D
				if transit_model != null:
					var beam_pick := _beam_overlap_pick(transit_view, transit_model,
							camera, main, gate_view)
					if not beam_pick.is_empty():
						var beam_clear := _clear_click_point(viewport_size, main)
						if beam_clear == Vector2.INF:
							_fail("no empty pixel exists to deselect before the beam-overlap click")
							return
						_mouse_click(beam_clear, MOUSE_BUTTON_LEFT)
						# The deselection must land before the verdict click:
						# the corridor click already selected this Worker, and
						# a verdict poll that samples the stale selection
						# would pass without the beam click ever being read.
						if not await _wait_until(func():
								return int(main.selected_building_id) == -1 \
									and (main.selected_ids as Array).is_empty(),
								3.0, "the pre-beam deselection click did not clear the selection"):
							return
						# Re-verify at the post-deselect position: the march
						# moved the view meanwhile, so the interior pixel is
						# re-derived — never the stale first sample.
						var verify_view := _unit_view(gate_worker_id)
						if verify_view != null:
							var verify_model := verify_view.get_node_or_null("Model") as Node3D
							if verify_model != null:
								beam_pick = _beam_overlap_pick(verify_view, verify_model,
										camera, main, gate_view)
						if not beam_pick.is_empty():
							beam_click = beam_pick[0]
							beam_gate_depth = float(beam_pick[1])
							beam_unit_depth = float(beam_pick[2])
							# Dispatch synchronously through the viewport input
							# path and read the verdict before yielding so march
							# drift cannot carry the Worker out of the sampled
							# overlap into the 20 px fallback.
							SmokeHelpers.push_mouse_click(get_tree(), beam_click, MOUSE_BUTTON_LEFT)
							if gate_worker_id in (main.selected_ids as Array) \
									and int(main.selected_building_id) == -1:
								beam_verdict = true
								break
							if int(main.selected_building_id) == gate_id:
								_fail("the Gate's rear beam stole the upper-body click from the corridor Worker (beam=%.3f worker=%.3f units=%s building=%s)" % [
									beam_gate_depth, beam_unit_depth, str(main.selected_ids), str(main.selected_building_id)])
								return
							_fail("the beam-overlap click selected neither the corridor Worker nor the Gate (beam=%.3f worker=%.3f units=%s building=%s)" % [
								beam_gate_depth, beam_unit_depth, str(main.selected_ids), str(main.selected_building_id)])
							return
			# The transit ends at the far cell edge (or when the accepted
			# route ends early): sampling past it would only starve the
			# other direction's own march. An idle worker inside the band
			# was scanned above at this same position before breaking.
			if (beam_goal.y < gate_center.y and transit_z <= gate_center.y - 0.55) \
					or (beam_goal.y > gate_center.y and transit_z >= gate_center.y + 0.5) \
					or _unit_idle(transit_view):
				break
			await get_tree().physics_frame
	if not GrusBridge.stop_units(PackedInt32Array([gate_worker_id])):
		_fail("the beam-overlap stop was not queued")
		return
	if not GrusBridge.set_sim_speed(1.0):
		_fail("could not restore sim speed after the beam-overlap click")
		return
	if not beam_verdict:
		_fail("the corridor transits never produced a Worker-in-front-of-beam overlap pixel (scans=%d sampled_z=[%.2f,%.2f] gate_z=%.2f)" % [
			beam_scans, beam_z_min, beam_z_max, gate_center.y])
		return
	# Direct pre-check first: an already-idle worker needs no budget, so a
	# verdict on the deadline edge cannot fail here with a 0 s budget. A
	# still-moving worker falls through to the deadline-gated _wait_until.
	if not _unit_idle(gate_worker):
		if not await _wait_until(_unit_idle.bind(gate_worker), 10.0,
				"the corridor worker never idled after the beam-overlap stop"):
			return

	print("GRUS_GODOT_SMOKE_OK units=4 controls=input-derived camera=pan-zoomed framing=27_wide54_zoomout72 unreachable=feedback cadence=20hz interpolation=worst_excess_%.3f fog=scout_reveal_hide explored_persist=true markers=fog_gated recenter=command_free pre_wave=true winter_art=gltf_exact_cover_input_gather structures=painted_catalogue_hookup wall_shape=neighbour_rule ruins=painted_sprites push_contract=cached_once silhouette_pick=opaque_sprite_rc radius_steal=rect_scoped unstyled_fallback=center_radius overlap_pick=depth_scoped_right_click presentation_overlap=labelled_probe" % worst_excess)
	var quit_controller = get_node("Main")
	await quit_controller.request_quit()
