extends RefCounted

## Shared checks and live-view derivations for the headless smoke scenes.
## Coordinates come from live views and read-only bridge probes — fixture
## cells are never re-typed into test scripts.

## Static access to building_view.gd's shared sprite alpha helpers and
## art-geometry predicate — the same cache the live picking uses.
const BuildingView := preload("res://scripts/building_view.gd")
const BattlefieldController := preload("res://scripts/battlefield_controller.gd")

## The pre-HPA-1350 authored default (camera size 54): the framing every
## legacy journey's projected pick was written against. A journey wheels to
## it once, with real wheel input, when its match first reaches Playing.
const LEGACY_WIDE_CAMERA_SIZE := 54.0

## The grid cell under a live view's origin — the sim's world_to_cell.
static func cell_of(view: Node3D) -> Vector2i:
	return Vector2i(int(view.global_position.x), int(view.global_position.z))

## A building view's footprint anchor (northwest cell): the bridge stamps
## the view at the footprint center and scales it by the footprint size.
static func footprint_anchor(view: Node3D) -> Vector2i:
	return Vector2i(
		int(view.global_position.x - view.scale.x * 0.5),
		int(view.global_position.z - view.scale.z * 0.5))

## The authored map shape (width, height) from the bridge's static layout
## snapshot — fixture constants, identical pre-seed and after every reset,
## so dimension-coupled checks derive from it instead of copying numbers.
static func map_dims() -> Vector2i:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	return Vector2i(int(layout.get("width", 0)), int(layout.get("height", 0)))

## The authored finite-resource census from the same static layout
## snapshot — the single count every fixture census must equal, never a
## copied fixture number.
static func resource_count() -> int:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	return int(layout.get("resource_count", 0))

## The Research Center footprint center in world coordinates — the layout
## snapshot's research_center_x/y. Core-relative choreography derives its
## anchors from this point so the same offsets hold at any map size.
static func research_center() -> Vector2:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	return Vector2(float(layout.get("research_center_x", 0.0)),
		float(layout.get("research_center_y", 0.0)))

## The survival fixture census from the bridge — bare base plus the
## completed starting ring — never a copied literal.
static func survival_building_count() -> int:
	if not GrusBridge.has_method("survival_building_count"):
		return -1
	return int(GrusBridge.survival_building_count())

## The live building view carrying `id` in its stamped metadata, or null.
static func building_view(tree: SceneTree, id: int) -> Node3D:
	for node in tree.get_nodes_in_group("building_views"):
		if int(node.get_meta("building_id", -1)) == id:
			return node as Node3D
	return null

## Snapshot set of positive building-view metadata IDs currently live.
static func building_ids(tree: SceneTree) -> Dictionary:
	var ids := {}
	for node in tree.get_nodes_in_group("building_views"):
		var id := int(node.get_meta("building_id", -1))
		if id > 0:
			ids[id] = true
	return ids

## Waits until the fresh survival fixture's views have settled: positive,
## unique metadata IDs on the expected buildings (the bridge survival
## census), exactly four Workers, and every authored resource. Views join
## the group at instantiation but their metadata lands a bridge update
## later, so counts alone settle early. Bounded by ALL of: the frame
## count, the caller's wall-clock `timeout_s` (>0), and an absolute
## `deadline_msec` when >0 — callers pass the budget of the time-bounded
## wait this replaces, so no helper wait outlives its caller's envelope.
## False on any bound expiry.
static func fixture_views_settled(tree: SceneTree, frames := 600, timeout_s := 20.0,
		deadline_msec := 0) -> bool:
	var expected_buildings := survival_building_count()
	var expected_resources := resource_count()
	if expected_buildings <= 0 or expected_resources <= 0:
		return false
	var start_msec := Time.get_ticks_msec()
	var budget_msec := int(timeout_s * 1000.0) if timeout_s > 0.0 else 0
	for _frame in range(frames):
		if budget_msec > 0 and Time.get_ticks_msec() - start_msec > budget_msec:
			return false
		if deadline_msec > 0 and Time.get_ticks_msec() >= deadline_msec:
			return false
		await tree.physics_frame
		await tree.process_frame
		var units := tree.get_nodes_in_group("unit_views")
		var buildings := tree.get_nodes_in_group("building_views")
		var resources := tree.get_nodes_in_group("resource_views")
		if units.size() != 4 or buildings.size() != expected_buildings \
				or resources.size() != expected_resources:
			continue
		var unit_ids := {}
		var building_seen := {}
		var resource_ids := {}
		var settled := true
		for unit in units:
			var unit_id := int(unit.get_meta("unit_id", -1))
			if unit_id <= 0 or unit_ids.has(unit_id):
				settled = false
				break
			unit_ids[unit_id] = true
		if not settled:
			continue
		for building in buildings:
			var building_id := int(building.get_meta("building_id", -1))
			if building_id <= 0 or building_seen.has(building_id) \
					or str(building.get_meta("building_kind", "")).is_empty():
				settled = false
				break
			building_seen[building_id] = true
		if not settled:
			continue
		for resource in resources:
			var resource_id := int(resource.get_meta("resource_id", -1))
			if resource_id <= 0 or resource_ids.has(resource_id):
				settled = false
				break
			resource_ids[resource_id] = true
		if settled:
			# Recheck after the awaited frames: success accepted only
			# inside the caller's bounds, never past them.
			if budget_msec > 0 and Time.get_ticks_msec() - start_msec > budget_msec:
				return false
			if deadline_msec > 0 and Time.get_ticks_msec() >= deadline_msec:
				return false
			return true
	return false

## The fresh-Start contract on the seeded Research Center: view ID 1 of
## kind ResearchCenter, complete at full health, with the untouched
## 200/300/150/0 stockpile. Phase checks stay with callers — some resets
## enter Playing immediately. Returns "" when the fixture is fresh.
static func fresh_start_error(tree: SceneTree) -> String:
	var rc := building_view(tree, 1)
	if rc == null:
		return "fresh fixture has no Research Center view (id 1)"
	if str(rc.get_meta("building_kind", "")) != "ResearchCenter":
		return "view id 1 is %s, not the ResearchCenter" % str(rc.get_meta("building_kind", ""))
	var snap: Dictionary = GrusBridge.building_snapshot(1)
	if snap.is_empty() or not bool(snap.get("complete", false)):
		return "fresh Research Center is not complete: %s" % [snap]
	if absf(float(rc.call("health_ratio")) - 1.0) > 0.001:
		return "fresh Research Center is not at full health: ratio=%s" % str(rc.call("health_ratio"))
	var economy: Dictionary = GrusBridge.economy_snapshot()
	if int(economy.get("food", -1)) != 200 or int(economy.get("scrap", -1)) != 300 \
			or int(economy.get("coal", -1)) != 150 or int(economy.get("crystals", -1)) != 0:
		return "fresh stockpile is not 200/300/150/0: %s" % [economy]
	return ""

## Waits for a paid placement to appear: a building-view ID absent from
## the pre-command `before` set, of the requested kind, at the intended
## footprint anchor. Returns its ID, or -1 on timeout. The seeded ring
## can never satisfy this — its IDs are always in the baseline. Bounded
## by frame count, the caller's wall-clock `timeout_s`, and an absolute
## `deadline_msec` when >0, exactly like `fixture_views_settled`.
static func wait_new_building_id(tree: SceneTree, before: Dictionary, kind: String,
		anchor: Vector2i, frames := 600, timeout_s := 20.0, deadline_msec := 0) -> int:
	var start_msec := Time.get_ticks_msec()
	var budget_msec := int(timeout_s * 1000.0) if timeout_s > 0.0 else 0
	for _frame in range(frames):
		if budget_msec > 0 and Time.get_ticks_msec() - start_msec > budget_msec:
			return -1
		if deadline_msec > 0 and Time.get_ticks_msec() >= deadline_msec:
			return -1
		for node in tree.get_nodes_in_group("building_views"):
			var id := int(node.get_meta("building_id", -1))
			if id > 0 and not before.has(id) \
					and str(node.get_meta("building_kind", "")) == kind \
					and footprint_anchor(node as Node3D) == anchor:
				# Recheck after any awaited frames before accepting.
				if budget_msec > 0 and Time.get_ticks_msec() - start_msec > budget_msec:
					return -1
				if deadline_msec > 0 and Time.get_ticks_msec() >= deadline_msec:
					return -1
				return id
		await tree.process_frame
	return -1

## A genuinely blocked map cell whose in-cell click point projects to an
## open, clickable world point: inside a bridge-reported ruin rectangle, in
## front of the camera, inside the viewport, clear of every HUD surface, and
## resolving through the controller's own `_scan_context_click` pick path to
## an unreachable Move — no enemy/unit silhouette pick, no resource, no
## resumable site, and a ground hit inside a reported ruin. `in_cell_offset`
## is the caller's real click convention (0.5 cell-center, 0.25 quarter), so
## the validated point is the point actually dispatched. Returns (-1,-1)
## when no reported cell qualifies so the caller fails loudly instead of
## silently skipping the probe.
static func blocked_ruin_cell(camera: Camera3D, hud: Node, main: Node,
		in_cell_offset := 0.5) -> Vector2i:
	var rects: PackedInt32Array = GrusBridge.obstacle_rects()
	if rects.is_empty() or rects.size() % 4 != 0:
		return Vector2i(-1, -1)
	for i in range(0, rects.size(), 4):
		for y in range(rects[i + 1], rects[i + 3] + 1):
			for x in range(rects[i], rects[i + 2] + 1):
				var cell := Vector2i(x, y)
				if main == null:
					var point := Vector3(cell.x + in_cell_offset, 0.0,
						cell.y + in_cell_offset)
					if default_view_clearance(camera, hud, point) > 0.0:
						return cell
					continue
				if _ruin_click_clear(main, camera, hud, cell, in_cell_offset, rects):
					return cell
	return Vector2i(-1, -1)

## Dispatch-time re-validation for a cell `blocked_ruin_cell` already chose:
## the same real pick-path check at the caller's actual in-cell click
## offset, meant to run after any intervening selection awaits — unit,
## building, resource and HUD picks can all have moved since the picker
## scanned. False means the click would not reach the unreachable-Move
## path; callers fail loudly rather than send a command that proves nothing.
static func blocked_click_clear(main: Node, camera: Camera3D, hud: Node,
		cell: Vector2i, in_cell_offset: float) -> bool:
	if cell.x < 0 or main == null:
		return false
	var rects: PackedInt32Array = GrusBridge.obstacle_rects()
	if rects.is_empty() or rects.size() % 4 != 0:
		return false
	return _ruin_click_clear(main, camera, hud, cell, in_cell_offset, rects)

## One cell's full clickability check: view clearance on the actual click
## point, then the controller's own `_scan_context_click` — the same scan a
## real right-click dispatches from — must yield no enemy pick, no resource,
## no resumable friendly site, and a ground hit inside a reported ruin.
static func _ruin_click_clear(main: Node, camera: Camera3D, hud: Node,
		cell: Vector2i, in_cell_offset: float, rects: PackedInt32Array) -> bool:
	var point := Vector3(cell.x + in_cell_offset, 0.0, cell.y + in_cell_offset)
	if default_view_clearance(camera, hud, point) <= 0.0:
		return false
	var screen := camera.unproject_position(point)
	var scan: Variant = main.call("_scan_context_click", screen)
	if not (scan is Dictionary):
		return false
	var s: Dictionary = scan
	# A real right-click attacks any enemy pick, gathers a resource, or
	# resumes an unfinished friendly site before it ever reaches Move —
	# only an empty pick context produces the unreachable verdict.
	if int(s.get("enemy_id", -1)) > 0 or int(s.get("resource_id", -1)) > 0:
		return false
	var site_id := int(s.get("site_id", -1))
	if site_id > 0 and int(s.get("site_team", -1)) == 1 \
			and not bool(main.call("_building_complete", site_id)):
		return false
	# The context scan only reports enemy/resource/site picks; friendly
	# units and every building — completed friendly included — never enter
	# it, yet they still own the real click point. A unit pick turns the
	# intended unreachable-Move into a select or a different command, and
	# any building hit means the ground beneath is not the open ruin.
	var building_hit: Variant = main.call("_building_hit_at", screen, 0)
	if not (building_hit is Dictionary):
		return false
	var hit_dict: Dictionary = building_hit
	if hit_dict.get("view") != null:
		return false
	if main.call("_unit_pick_at", screen, 0, hit_dict) != null:
		return false
	var ground: Variant = s.get("ground")
	if not (ground is Vector2):
		return false
	var hit: Vector2 = ground
	return _cell_in_obstacle_rects(
		Vector2i(floori(hit.x), floori(hit.y)), rects)

## Waits until the camera's rendered (physics-interpolated) transform matches
## its logical transform — the settled state a minimap jump's snapped
## position reaches. At least two process frames are awaited so a
## just-pushed click gets its dispatch frame before the comparison can pass
## trivially on an unmoved camera, then up to `frames` total. False on
## timeout: callers must fail rather than project or click on a camera
## whose rendered and logical transforms still disagree.
static func camera_settled(tree: SceneTree, camera: Camera3D, frames := 30) -> bool:
	for _frame in range(frames):
		await tree.process_frame
		if _frame >= 1 and camera.get_global_transform_interpolated() \
				.is_equal_approx(camera.global_transform):
			return true
	return false

static func _cell_in_obstacle_rects(cell: Vector2i, rects: PackedInt32Array) -> bool:
	for i in range(0, rects.size(), 4):
		if cell.x >= rects[i] and cell.x <= rects[i + 2] \
				and cell.y >= rects[i + 1] and cell.y <= rects[i + 3]:
			return true
	return false

## Pre-wave Playing smokes must finish before the first 300 simulated-second
## preparation countdown expires. A launched wave means the fixture choreo-
## graphy ran long enough for alien combat to intrude, which is a smoke
## contract failure even if the scripted interaction otherwise passed.
static func no_launched_wave_error(where: String) -> String:
	if not GrusBridge.has_method("wave_snapshot"):
		return "%s: wave_snapshot bridge method is missing" % where
	var snapshot: Dictionary = GrusBridge.wave_snapshot()
	if snapshot.is_empty() or not snapshot.has("wave"):
		return "%s: wave_snapshot is missing the launched wave number" % where
	if int(snapshot.get("wave", 0)) >= 1:
		return "smoke overran wave prep"
	return ""

## A press+release pair through push_input: it dispatches the same
## Window->Viewport GUI routing a real OS click takes, synchronously — the
## reliable path for HUD controls in headless runs (the buffered
## parse_input_event path can be unreliable for GUI clicks there).
static func push_mouse_click(tree: SceneTree, position: Vector2, button: int, double_click := false) -> void:
	var press := InputEventMouseButton.new()
	press.button_index = button
	press.position = position
	press.pressed = true
	press.double_click = double_click
	tree.root.push_input(press)
	var release := InputEventMouseButton.new()
	release.button_index = button
	release.position = position
	release.pressed = false
	tree.root.push_input(release)

## The command panel that owns a real build tile (BuildGrid -> CommandPanel).
static func build_menu_panel(tile: Button) -> Control:
	var node: Node = tile
	while node != null and not node.has_node("BackButton"):
		node = node.get_parent()
	return node as Control

## Real GUI navigation to the authored submenu that owns `tile`: click Back
## when another submenu is open, then the tile's scene-category button. It
## never clicks the tile itself. Returns "" once the tile is visible and laid
## out, else an explicit error.
static func open_build_menu(tree: SceneTree, tile: Button) -> String:
	var category := str(tile.get_meta("category", ""))
	if category != "city" and category != "defense":
		return "%s has no city/defense scene category" % tile.name
	var panel := build_menu_panel(tile)
	if panel == null:
		return "%s has no command panel" % tile.name
	var back := panel.get_node_or_null("BackButton") as Button
	var category_button := panel.get_node_or_null(
		"RootRow/%sButton" % category.capitalize()) as Button
	if back == null or category_button == null:
		return "build category navigation controls are missing"
	if not tile.is_visible_in_tree() and back.is_visible_in_tree():
		push_mouse_click(tree, back.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
		for _frame in 30:
			await tree.process_frame
			if not back.is_visible_in_tree():
				break
		if back.is_visible_in_tree():
			return "Back did not return the build menu to root"
	if not tile.is_visible_in_tree():
		if not category_button.is_visible_in_tree():
			return "%s category button is hidden at root" % category
		push_mouse_click(tree, category_button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
		for _frame in 30:
			await tree.process_frame
			if tile.is_visible_in_tree():
				break
	if not tile.is_visible_in_tree():
		return "%s never became visible in its %s submenu" % [tile.name, category]
	for _frame in 30:
		var minimum := tile.get_combined_minimum_size()
		if tile.size.x > 0.0 and tile.size.y > 0.0 \
				and absf(tile.size.x - minimum.x) < 0.5 and absf(tile.size.y - minimum.y) < 0.5:
			return ""
		await tree.process_frame
	return "%s was never laid out in its %s submenu: %s" % [tile.name, category, tile.size]


## The research label renders "Research P/T · N% · ETA M:SS" below the rate
## threshold and "Research P/T · N% · R.R points/s" at or above it from the
## live snapshot's ceil-ed eta_seconds (frostline_hud.refresh_research_controls).
## Parse that countdown back to whole seconds so smokes compare the displayed
## value — not just the bridge field — against the snapshot and across an
## advancing interval. Returns -1 for the rate state, the "—" placeholder or
## any malformed component.
static func research_label_eta_seconds(text: String) -> int:
	var marker := text.rfind("ETA ")
	if marker < 0:
		return -1
	var parts := text.substr(marker + 4).strip_edges().split(":")
	if parts.size() != 2 or not parts[0].is_valid_int() or not parts[1].is_valid_int():
		return -1
	return int(parts[0]) * 60 + int(parts[1])

## The rate shown on the research label's rate-state second line
## ("N% · R.R points/s"), or -1.0 when the card displays an ETA or placeholder.
static func research_label_rate_points_per_second(text: String) -> float:
	var lines := text.split("\n")
	if lines.size() < 2:
		return -1.0
	var marker := " · "
	var second := lines[1]
	var split_at := second.find(marker)
	if split_at < 0:
		return -1.0
	var tail := second.substr(split_at + marker.length()).strip_edges()
	if not tail.ends_with(" points/s"):
		return -1.0
	var raw := tail.trim_suffix(" points/s")
	if not raw.is_valid_float():
		return -1.0
	return float(raw)

## A paired-sample countdown check using the two parsed label values: only
## when both displayed labels are countdowns (>= 0) can the second be compared
## with the first. A parsed rate sentinel (-1) in either position skips the
## comparison, so a lagging rate label followed by a countdown never fails.
static func research_countdown_ticked_up_error(before_eta: int, after_eta: int,
		where := "research label") -> String:
	if before_eta < 0 or after_eta < 0:
		return ""
	if after_eta > before_eta:
		return "%s countdown ticked up: %d -> %d" % [where, before_eta, after_eta]
	return ""

## The research card's second line must agree with the snapshot it was drawn
## from: the rate line while eta_seconds >= 5400 and the countdown below it.
## Each sample is validated on its own so a rate -> ETA (or ETA -> rate)
## transition between samples never compares the two parsers' -1 sentinel
## against the other state's value; the shared ±5 s rounding tolerance also
## accepts a single display-lag frame straddling the threshold.
static func research_label_snapshot_error(text: String, snapshot: Dictionary,
		where := "research label") -> String:
	var lines := text.split("\n")
	if lines.size() != 2:
		return "%s is not the two-line card: %s" % [where, text]
	var eta := float(snapshot.get("eta_seconds", -1.0))
	var rate := float(snapshot.get("rate_per_second", -1.0))
	if eta < 0.0 or rate <= 0.0:
		return "%s snapshot is not numeric/positive: %s" % [where, snapshot]
	var shown_eta := research_label_eta_seconds(text)
	var shown_rate := research_label_rate_points_per_second(text)
	if shown_eta >= 0 and shown_rate >= 0.0:
		return "%s shows both an ETA and a rate: %s" % [where, text]
	if shown_rate >= 0.0:
		if text.contains("ETA ") or shown_eta != -1:
			return "%s mixes the rate line with ETA text: %s" % [where, text]
		if eta < 5400.0 - 5.0:
			return "%s shows a rate at eta %.2f s: %s" % [where, eta, text]
		if absf(shown_rate - rate) > 0.1:
			return "%s rate %.2f does not match snapshot %.2f: %s" % [
				where, shown_rate, rate, text]
		return ""
	if shown_eta < 0:
		return "%s has neither a countdown nor a rate: %s" % [where, text]
	if text.contains("points/s"):
		return "%s mixes the countdown with rate text: %s" % [where, text]
	if eta > 5400.0 + 5.0:
		return "%s shows a countdown at eta %.2f s: %s" % [where, eta, text]
	if absi(shown_eta - int(ceilf(eta))) > 5:
		return "%s ETA %d does not match snapshot %.2f s: %s" % [
			where, shown_eta, eta, text]
	return ""

## A valid Barracks anchor in the ring slot just west of the Research
## Center, probed through the read-only placement preview starting from the
## live view's footprint — never a copied fixture coordinate. Returns
## (-1,-1) when no candidate validates so the caller can fail loudly.
static func barracks_anchor(research_center: Node3D) -> Vector2i:
	var rc_anchor := footprint_anchor(research_center)
	for offset in range(4, 12):
		var candidate := Vector2i(rc_anchor.x - offset, rc_anchor.y)
		var preview: Dictionary = GrusBridge.placement_preview(
			"Barracks", candidate.x, candidate.y)
		if bool(preview.get("valid", false)):
			return candidate
	return Vector2i(-1, -1)

## World-space triangle AABBs of a building view's active Model —
## elevated-seam and corridor probes measure the rendered geometry rather
## than trusting the catalogue transform alone. Returns [] when the view
## carries no Model or a mesh cannot be read.
static func world_triangles(view: Node3D) -> Array:
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return []
	var tool := MeshDataTool.new()
	var triangles := []
	for node in model.find_children("*", "MeshInstance3D", true, false):
		var mesh_node := node as MeshInstance3D
		if mesh_node == null or mesh_node.mesh == null:
			continue
		for surface in mesh_node.mesh.get_surface_count():
			if tool.create_from_surface(mesh_node.mesh, surface) != OK:
				return []
			for face in tool.get_face_count():
				var triangle := AABB(mesh_node.global_transform * tool.get_vertex(tool.get_face_vertex(face, 0)), Vector3.ZERO)
				triangle = triangle.expand(mesh_node.global_transform * tool.get_vertex(tool.get_face_vertex(face, 1)))
				triangle = triangle.expand(mesh_node.global_transform * tool.get_vertex(tool.get_face_vertex(face, 2)))
				triangles.append(triangle)
	return triangles

## The pinned RichTextLabel parser reads `alt="..."` from an image's opening
## tag and uses it as that ROLE_IMAGE's accessibility name. GDScript cannot
## read the engine accessibility tree, so this checks the exact BBCode the
## engine parses: every inline image must carry a non-empty alternative, and
## `expected` pins the path-to-alternative vocabulary where the caller knows
## it. No screen-reader behavior is claimed from this check.
static func inline_image_alt_error(label: RichTextLabel, expected: Dictionary,
		where := "RichTextLabel") -> String:
	var text := label.text
	var cursor := 0
	var seen := {}
	while true:
		var open := text.find("[img", cursor)
		if open == -1:
			break
		var close := text.find("]", open)
		if close == -1:
			return "%s has an unterminated image tag" % where
		var tag := text.substr(open, close - open + 1)
		var alt_marker := tag.find("alt=\"")
		var alt := ""
		if alt_marker >= 0:
			var alt_end := tag.find("\"", alt_marker + 5)
			if alt_end >= 0:
				alt = tag.substr(alt_marker + 5, alt_end - alt_marker - 5)
		var path_start := close + 1
		var path_end := text.find("[", path_start)
		if path_end == -1:
			return "%s has an unterminated image element: %s" % [where, tag]
		var image_path := text.substr(path_start, path_end - path_start).strip_edges()
		if alt.is_empty():
			return "%s image %s has no alt alternative: %s" % [where, image_path, tag]
		if expected.has(image_path) and alt != str(expected[image_path]):
			return "%s image %s has alt \"%s\", not the catalogue \"%s\"" % [
				where, image_path, alt, expected[image_path]]
		seen[image_path] = true
		cursor = path_end
	for image_path in expected:
		if not seen.has(image_path):
			return "%s is missing the expected image %s" % [where, image_path]
	if seen.size() != expected.size():
		return "%s has %d images with alternatives, expected %d" % [
			where, seen.size(), expected.size()]
	return ""

## The bright primary plate reads only with dark ink: every reachable
## interactive state of Start/Resume/Restart must clear ordinary-text
## contrast on that plate, and focus must be a thick ring expanded outside the
## plate rather than a recolouring of its own cyan edge. Labels, wording,
## geometry and commands stay the caller's contract.
static func primary_ink_focus_error(buttons: Array, where: String) -> String:
	for entry in buttons:
		var button := entry as Button
		var plate := button.get_theme_stylebox("normal") as StyleBoxFlat
		if plate == null:
			return "%s: %s has no primary plate" % [where, button.text]
		for state in ["font_color", "font_hover_color", "font_pressed_color",
				"font_focus_color"]:
			var ratio := contrast_ratio(button.get_theme_color(state), plate.bg_color)
			if ratio < 4.5:
				return "%s: %s %s contrast on the primary plate is %.2f:1" % [
					where, button.text, state, ratio]
		var focus := button.get_theme_stylebox("focus") as StyleBoxFlat
		if focus == null or focus.draw_center \
				or focus.border_width_left < 3 or focus.border_width_top < 3 \
				or focus.border_width_right < 3 or focus.border_width_bottom < 3:
			return "%s: %s focus is not a thick outline: %s" % [where, button.text, focus]
		for side in [SIDE_LEFT, SIDE_TOP, SIDE_RIGHT, SIDE_BOTTOM]:
			if focus.get_expand_margin(side) < 2.0:
				return "%s: %s focus does not expand outside the primary plate" % [
					where, button.text]
		var ring := contrast_ratio(focus.border_color, Color(0.05, 0.07, 0.09))
		if ring < 4.5:
			return "%s: %s focus ring contrast is %.2f:1" % [where, button.text, ring]
	return ""

## Reference sRGB contrast for the two colours the renderer actually draws.
static func contrast_ratio(a: Color, b: Color) -> float:
	var la := linear_luminance(a)
	var lb := linear_luminance(b)
	return (maxf(la, lb) + 0.05) / (minf(la, lb) + 0.05)

static func linear_luminance(color: Color) -> float:
	return 0.2126 * linear_channel(color.r) \
			+ 0.7152 * linear_channel(color.g) + 0.0722 * linear_channel(color.b)

static func linear_channel(value: float) -> float:
	return value / 12.92 if value <= 0.04045 else pow((value + 0.055) / 1.055, 2.4)

## Shaped size of a Label's current text with its own theme font and size —
## the measured text a fixed label rect must contain.
static func shaped_text_size(label: Label) -> Vector2:
	var paragraph := TextParagraph.new()
	paragraph.set_break_flags(TextServer.BREAK_MANDATORY)
	paragraph.set_direction(TextServer.DIRECTION_LTR)
	paragraph.add_string(label.text, label.get_theme_font("font"),
		label.get_theme_font_size("font_size"), "")
	return paragraph.get_size()

## HPA-698 readability follow-up: every command tile keeps its catalogue price
## on the mockup's dark bottom band, with the shaped price inside that band and
## the band clear of the icon. The tile's own plate still carries the state.
static func command_price_error(button: Button, where: String) -> String:
	var cost := button.get_node_or_null("Cost") as RichTextLabel
	if cost == null:
		return "%s lost its price label" % where
	var font_size := cost.get_theme_font_size("normal_font_size")
	if font_size < 15:
		return "%s price is %d px, smaller than 15" % [where, font_size]
	var band := cost.get_theme_stylebox("normal") as StyleBoxFlat
	if band == null or band.bg_color.a < 0.8 \
			or linear_luminance(band.bg_color) > 0.02:
		return "%s price has no dark quiet band: %s" % [where, band]
	var tile_rect := button.get_global_rect()
	var cost_rect := cost.get_global_rect()
	if not tile_rect.encloses(cost_rect):
		return "%s price band leaves its tile" % where
	if cost_rect.position.y < tile_rect.position.y + tile_rect.size.y * 0.6:
		return "%s price band competes with the tile icon" % where
	if cost.get_content_width() > cost_rect.size.x + 0.5 \
			or cost.get_content_height() > cost_rect.size.y + 0.5:
		return "%s price text does not fit its band: content=%s band=%s" % [
			where, Vector2(cost.get_content_width(), cost.get_content_height()), cost_rect.size]
	var cost_entry: Dictionary = button.get_meta("cost", {})
	return price_markup_error(cost.text, cost_entry, where)

## A cost label's markup is one `[img]<icon path>[/img]<amount>` part per
## charged resource, and the icon path basename names that resource. Checking
## the raw BBCode pairs — not the parsed text — keeps a shared amount from
## covering a sibling: a catalogue 50 must fail on a shown 150, on a Scrap
## icon that never appears, and on amounts swapped between icons.
static func price_markup_error(text: String, cost_entry: Dictionary, where: String) -> String:
	var shown := {}
	var cursor := 0
	while true:
		var open := text.find("[img", cursor)
		if open == -1:
			break
		var close := text.find("]", open)
		if close == -1:
			break
		var tag_end := text.find("[/img]", close)
		if tag_end == -1:
			break
		var resource := text.substr(close + 1, tag_end - close - 1).get_file().get_basename()
		var amount_start := tag_end + 6
		var amount_end := amount_start
		while amount_end < text.length() \
				and text.substr(amount_end, 1) >= "0" \
				and text.substr(amount_end, 1) <= "9":
			amount_end += 1
		if amount_end > amount_start:
			shown[resource] = int(text.substr(amount_start, amount_end - amount_start))
		cursor = amount_end
	for resource in ["food", "scrap", "coal", "crystals"]:
		var amount := int(cost_entry.get(resource, 0))
		if amount <= 0:
			continue
		if not shown.has(resource):
			return "%s price is missing its %s icon" % [where, resource]
		if int(shown[resource]) != amount:
			return "%s price shows %s %d, not the catalogue %d" % [
				where, resource, int(shown[resource]), amount]
	for resource in shown:
		if int(cost_entry.get(resource, 0)) <= 0:
			return "%s price charges %s the catalogue does not" % [where, resource]
	return ""

## Clickable HUD rectangles from visible Controls with non-ignore mouse filter.
static func hud_rects(hud_root: Node) -> Array[Rect2]:
	var rects: Array[Rect2] = []
	if hud_root == null:
		return rects
	for node in hud_root.find_children("*", "Control", true, false):
		var control := node as Control
		if control != null and control.is_visible_in_tree() \
				and control.mouse_filter != Control.MOUSE_FILTER_IGNORE:
			rects.append(control.get_global_rect())
	return rects

## HPA-698 opening access: the per-axis distance from a world target's
## projected point to the nearest viewport edge or visible clickable HUD
## surface, under the given camera. -1.0 when the point is behind the camera,
## off screen, or under a HUD surface — the number a click probe needs, not
## just "not covered". HUD rects come from the live Controls, never a table.
static func default_view_clearance(camera: Camera3D, hud: Node, world_point: Vector3) -> float:
	if camera.is_position_behind(world_point):
		return -1.0
	var screen := camera.unproject_position(world_point)
	var viewport := Rect2(Vector2.ZERO, camera.get_viewport().get_visible_rect().size)
	if not viewport.has_point(screen):
		return -1.0
	var clearance := minf(minf(screen.x, viewport.end.x - screen.x),
		minf(screen.y, viewport.end.y - screen.y))
	for rect in hud_rects(hud):
		if rect.has_point(screen):
			return -1.0
		clearance = minf(clearance, maxf(
			maxf(rect.position.x - screen.x, screen.x - rect.end.x),
			maxf(rect.position.y - screen.y, screen.y - rect.end.y)))
	return clearance

## HPA-698: the closer authored framing can leave a far world target behind a
## HUD card. Real wheel zoom-out at the viewport center restores the former
## coverage until every world point is clickable again — visibility is
## default_view_clearance >= 0, so behind-camera, off-screen and under-HUD
## points all read as covered — without panning. Bounded by the controller's
## own range and step with a no-progress break, and every point is re-checked
## after the final click. Returns the authored camera size for
## wheel_to_camera_size, or -1.0 when the points stay covered at the maximum
## zoom. Presentation-only: no gameplay, selection or camera position is
## written.
static func zoom_until_visible(tree: SceneTree, camera: Camera3D, hud: Node,
		world_points: Array) -> float:
	var authored_size := camera.size
	var step := BattlefieldController.ZOOM_STEP
	var max_steps := int((BattlefieldController.MAX_CAMERA_SIZE
			- BattlefieldController.MIN_CAMERA_SIZE) / step)
	for _click in max_steps:
		var clear := true
		for point in world_points:
			if default_view_clearance(camera, hud, point as Vector3) < 0.0:
				clear = false
				break
		if clear:
			return authored_size
		var before := camera.size
		push_mouse_click(tree, tree.root.get_visible_rect().size * 0.5, MOUSE_BUTTON_WHEEL_DOWN)
		await tree.process_frame
		if is_equal_approx(camera.size, before):
			return -1.0
	for point in world_points:
		if default_view_clearance(camera, hud, point as Vector3) < 0.0:
			return -1.0
	return authored_size

## Real wheel clicks at the viewport center until the camera reaches `size`
## exactly, in either direction. Bounded by the controller's own range and
## step: at most (MAX_CAMERA_SIZE - MIN_CAMERA_SIZE) / ZOOM_STEP clicks, and
## a click that leaves the size unchanged, or carries it past the target —
## an unreachable size, since reachable sizes are exact step multiples —
## fails at once. Returns true only when camera.size equals `size` at the
## end, so an unreachable target, a dead wheel or a wrong direction all read
## as false.
static func wheel_to_camera_size(tree: SceneTree, camera: Camera3D, size: float) -> bool:
	if size < BattlefieldController.MIN_CAMERA_SIZE \
			or size > BattlefieldController.MAX_CAMERA_SIZE:
		return false
	if camera.size == size:
		return true
	var button := MOUSE_BUTTON_WHEEL_DOWN if size > camera.size else MOUSE_BUTTON_WHEEL_UP
	var step := BattlefieldController.ZOOM_STEP
	var max_steps := int((BattlefieldController.MAX_CAMERA_SIZE
			- BattlefieldController.MIN_CAMERA_SIZE) / step)
	for _click in max_steps:
		var before := camera.size
		push_mouse_click(tree, tree.root.get_visible_rect().size * 0.5, button)
		await tree.process_frame
		if camera.size == before:
			return false
		if (button == MOUSE_BUTTON_WHEEL_DOWN and camera.size > size) \
				or (button == MOUSE_BUTTON_WHEEL_UP and camera.size < size):
			return false
		if camera.size == size:
			return true
	return camera.size == size

## Backing-pixel size captures validate against: the logical visible rect
## times the root stretch transform. A same-aspect window resize leaves the
## visible rect unchanged, so the visible rect alone never proves a resize.
static func backing_pixel_size(tree: SceneTree) -> Vector2i:
	return Vector2i((tree.root.get_visible_rect().size \
			* tree.root.get_stretch_transform().get_scale()).round())

static func _wait_backing_size(tree: SceneTree, requested: Vector2i, timeout_s := 5.0) -> bool:
	var deadline := Time.get_ticks_msec() + int(ceilf(timeout_s * 1000.0))
	while true:
		if backing_pixel_size(tree) == requested:
			return true
		if Time.get_ticks_msec() >= deadline:
			return false
		await tree.physics_frame
	return backing_pixel_size(tree) == requested

## HPA-1349/HPA-1108: one captured state at both ticket resolutions on the
## single 1280x720 logical layout. Only the window size moves between frames,
## and the requested backing size, logical viewport and board predicate are
## rechecked after every save so a capture for a wrong size/state can never
## count. Returns "" on success or an explicit error the caller fails with.
static func capture_pair(tree: SceneTree, file_name: String, state_error: Callable) -> String:
	var window := tree.root
	var baseline := Vector2i(1280, 720)
	var hd := Vector2i(1920, 1080)
	var logical := Vector2(baseline)
	var verify_capture := func(requested: Vector2i) -> String:
		if backing_pixel_size(tree) != requested:
			return "capture %s saved for %s backing pixels, not the requested %s" % [
				file_name, backing_pixel_size(tree), requested]
		if window.content_scale_size != baseline:
			return "capture %s content scale changed to %s" % [file_name, window.content_scale_size]
		if tree.root.get_visible_rect().size != logical:
			return "capture %s logical viewport changed to %s" % [
				file_name, tree.root.get_visible_rect().size]
		return str(state_error.call())
	if window.content_scale_size != baseline:
		return "capture content scale is %s, not the 1280x720 baseline" % window.content_scale_size
	if backing_pixel_size(tree) != baseline:
		return "baseline renders %s backing pixels, not 1280x720" % backing_pixel_size(tree)
	var error := str(state_error.call())
	if error.is_empty():
		error = await capture_frame(tree, "%s-%dx%d" % [file_name, baseline.x, baseline.y])
	if not error.is_empty():
		return error
	error = str(verify_capture.call(baseline))
	if not error.is_empty():
		return error
	window.size = hd
	if not await _wait_backing_size(tree, hd):
		return "window resize to 1920x1080 did not settle"
	if tree.root.get_visible_rect().size != logical:
		return "logical viewport changed to %s with the 1920x1080 window" % tree.root.get_visible_rect().size
	error = str(state_error.call())
	if error.is_empty():
		error = await capture_frame(tree, "%s-%dx%d" % [file_name, hd.x, hd.y])
	if not error.is_empty():
		return error
	error = str(verify_capture.call(hd))
	if not error.is_empty():
		return error
	window.size = baseline
	if not await _wait_backing_size(tree, baseline):
		return "window restore to 1280x720 did not settle"
	return str(verify_capture.call(baseline))

## The real hover tooltip Godot is showing for `owner`, or "". The viewport
## attaches its embedded TooltipPanel PopupPanel as a child of the control
## that owns the tooltip text and renders it inside the same root frame, so
## the shown text is read from that popup rather than from tooltip_text.
static func hover_tooltip_text(owner: Control) -> String:
	if owner == null:
		return ""
	for child in owner.get_children():
		var popup := child as PopupPanel
		if popup == null or not popup.visible:
			continue
		for node in popup.find_children("*", "Label", true, false):
			var label := node as Label
			if label != null and not label.text.is_empty():
				return label.text
	return ""

## Whether this run is an opt-in real-render capture. Journey points that only
## exist to produce a frame (the map-edge camera pan) must gate on this, so a
## headless or uncaptured smoke never mutates presentation for a frame nobody
## asked for.
static func capture_enabled() -> bool:
	return not OS.get_environment("GRUS_CAPTURE_DIR").is_empty() \
			and DisplayServer.get_name() != "headless"

## Opt-in real-render capture at an existing smoke journey point. Nothing is
## written unless GRUS_CAPTURE_DIR names a directory; the headless dummy
## renderer returns before waiting on any render signal. Returns "" on success
## (or when disabled) and an explicit error string the caller can fail with.
## The saved image must match the root viewport's rendered pixels exactly: a
## different size would mean the frame was stretched, not rendered at the
## requested content size.
## Presentation only: it reads the current frame and never touches gameplay.
static func capture_frame(tree: SceneTree, file_name: String) -> String:
	if not capture_enabled():
		return ""
	var directory := OS.get_environment("GRUS_CAPTURE_DIR")
	var directory_error := DirAccess.make_dir_recursive_absolute(directory)
	if directory_error != OK:
		return "cannot create GRUS_CAPTURE_DIR %s: %s" % [directory, error_string(directory_error)]
	await RenderingServer.frame_post_draw
	var image := tree.root.get_texture().get_image()
	# get_visible_rect is in logical content units while the texture is backing
	# pixels; the root stretch transform carries the content-scale conversion.
	var viewport_size := Vector2i(
		(tree.root.get_visible_rect().size * tree.root.get_stretch_transform().get_scale()).round())
	if Vector2i(image.get_width(), image.get_height()) != viewport_size:
		return "capture %s is %dx%d but the root viewport renders %dx%d pixels (no upscaling)" % [
			file_name, image.get_width(), image.get_height(), viewport_size.x, viewport_size.y]
	var path := directory.path_join("%s.png" % file_name)
	var save_error := image.save_png(path)
	if save_error != OK:
		return "cannot save capture %s: %s" % [path, error_string(save_error)]
	print("GRUS_CAPTURE %s %dx%d" % [path, image.get_width(), image.get_height()])
	return ""

## The map-edge seam contract: the 3D default clear color behind the ground
## must equal the opaque unexplored fog color the overlay paints on the map.
## A value check only — the opt-in captured frames prove the pixels.
static func fog_clear_color_error(fog: Node) -> String:
	if fog == null or not fog.has_method("unexplored_color"):
		return "fog overlay does not expose its unexplored color"
	var fog_color: Color = fog.call("unexplored_color")
	if fog_color.a < 1.0:
		return "unexplored fog color %s is not opaque" % fog_color
	var clear_color := RenderingServer.get_default_clear_color()
	if not fog_color.is_equal_approx(clear_color):
		return "default clear color %s does not match the unexplored fog color %s" % [clear_color, fog_color]
	return ""

## Representation-aware model identity (HPA-697/HPA-1206/HPA-1108): every
## catalogue kind renders its painted PNG through a Sprite3D under the Model —
## unfinished ones as SiteSprite plus the region-clipped RiseSprite, finished
## ones as a single unclipped sprite. Wall and Gate pick their directional
## sheet through `BuildingView.painted_texture_path(kind, view wall_shape)`.
## A missing view is an error, never a crash. Returns "" when the view matches
## its representation, else the failure message.
static func _sprite_art_error(kind: String, view: Node3D, sprite: Sprite3D,
		expected_path: String, require_visible: bool) -> String:
	# A matching texture under a hidden node is not rendered art: every
	# ancestor through Model must be visible. The building root's own
	# visibility stays the caller's call — the fog pass owns it, and
	# standalone probes inspect views whose root was never shown. The clipped
	# RiseSprite is hidden at 0% progress, so it checks only its ancestors.
	var ancestor: Node = sprite if require_visible else sprite.get_parent()
	while ancestor != null and ancestor != view:
		if ancestor is Node3D and not (ancestor as Node3D).visible:
			return "%s sprite art hidden at %s" % [kind, ancestor.name]
		ancestor = ancestor.get_parent()
	var texture: Texture2D = sprite.texture
	var path: String = texture.resource_path if texture != null else ""
	if path != expected_path:
		return "%s sprite texture %s != expected %s" % [kind, path, expected_path]
	if sprite.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF:
		return "%s painted sprite cast_shadow=%d (expected SHADOW_CASTING_SETTING_OFF)" % [
			kind, sprite.cast_shadow]
	if sprite.shaded:
		return "%s painted sprite must have shaded=false" % kind
	if sprite.billboard != BaseMaterial3D.BILLBOARD_DISABLED:
		return "%s painted sprite billboard=%d (expected BILLBOARD_DISABLED)" % [
			kind, sprite.billboard]
	if sprite.alpha_cut != SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS:
		return "%s painted sprite alpha_cut=%d (expected ALPHA_CUT_OPAQUE_PREPASS)" % [
			kind, sprite.alpha_cut]
	return ""

static func _unexpected_mesh_error(kind: String, model: Node3D) -> String:
	# A painted or construction-site Model must carry no visible MeshInstance3D
	# descendants: a leftover GLB mesh would intercept renders/clicks behind
	# transparent sprite pixels. Hidden descendants remain ignored.
	for node in model.find_children("*", "MeshInstance3D", true, false):
		var art := BuildingView.art_geometry(node)
		if art != null and BuildingView.art_rendered(art, model):
			return "%s painted/site model carries unexpected rendered mesh %s" % [kind, node.name]
	return ""

static func building_model_error(view: Node3D, kind: String, complete: bool) -> String:
	if view == null:
		return "%s view is missing" % kind
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return "%s view has no Model" % kind
	var shape_value: Variant = view.get("wall_shape")
	var shape := "horizontal" if shape_value == null else str(shape_value)
	var expected_sprite := BuildingView.painted_texture_path(kind, shape)
	if expected_sprite.is_empty():
		return "%s has no painted texture path" % kind
	var expected_site := "res://assets/structures/painted/construction_site.png"
	# Sprite3D only: AnimatedSprite3D has no texture property, so widening
	# the query to SpriteBase3D would script-error instead of diagnosing.
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if not complete:
		if sprites.size() != 2:
			return "%s unfinished Model carries %d Sprite3D nodes (expected SiteSprite and RiseSprite)" % [kind, sprites.size()]
		var site := model.get_node_or_null("SiteSprite") as Sprite3D
		var rise := model.get_node_or_null("RiseSprite") as Sprite3D
		if site == null or rise == null:
			return "%s unfinished Model is missing SiteSprite or RiseSprite" % kind
		var error := _sprite_art_error(kind, view, site, expected_site, true)
		if not error.is_empty():
			return error
		error = _sprite_art_error(kind, view, rise, expected_sprite, false)
		if not error.is_empty():
			return error
		if not rise.region_enabled:
			return "%s RiseSprite must clip via region_enabled" % kind
		var progress_value: Variant = view.get("_progress")
		var progress := 0.0
		if progress_value != null:
			progress = float(progress_value)
		if rise.visible != (progress > 0.0):
			return "%s RiseSprite visibility %s does not match progress %.2f" % [
				kind, str(rise.visible), progress]
		var span: Vector2i = BuildingView.opaque_vertical_span(rise.texture)
		if span.x < 0 or span.y < span.x:
			return "%s RiseSprite texture exposes no opaque vertical span" % kind
		var cut_y := clampi(int(roundf(lerpf(float(span.y + 1),
				float(span.x), progress))), span.x, span.y + 1)
		var expected_rect := Rect2(0.0, float(cut_y),
				float(rise.texture.get_width()), float(rise.texture.get_height() - cut_y))
		if not rise.region_rect.is_equal_approx(expected_rect):
			return "%s RiseSprite region_rect %s != expected %s at progress %.2f" % [
				kind, str(rise.region_rect), str(expected_rect), progress]
		if site.render_priority != 0 or rise.render_priority != 1:
			return "%s site/rise render_priority %d/%d (expected 0/1)" % [
				kind, site.render_priority, rise.render_priority]
		if site.sorting_use_aabb_center or rise.sorting_use_aabb_center:
			return "%s site/rise sorting_use_aabb_center %s/%s (expected false/false)" % [
				kind, str(site.sorting_use_aabb_center), str(rise.sorting_use_aabb_center)]
		return _unexpected_mesh_error(kind, model)
	if model.get_node_or_null("SiteSprite") != null or model.get_node_or_null("RiseSprite") != null:
		return "%s completed Model kept a site or rise sprite" % kind
	if sprites.size() != 1:
		return "%s completed Model carries %d Sprite3D nodes (expected one finished Sprite3D)" % [kind, sprites.size()]
	var sprite := sprites[0] as Sprite3D
	var error := _sprite_art_error(kind, view, sprite, expected_sprite, true)
	if not error.is_empty():
		return error
	if sprite.region_enabled:
		return "%s finished painted sprite must not be region-clipped" % kind
	return _unexpected_mesh_error(kind, model)

## The live-view geometry contract behind `building_view_transform`: the
## bridge scales the view to the catalogue footprint and centers it, and
## the attached Model — construction-site or painted sprite, Wall/Gate
## included — must sit inside that footprint with its base on the ground
## plane (a floating base fails just like one sunk below it). All sizes
## come from `catalogue_snapshot`, never a copied table. Returns "" on
## success, else the failure message.
static func view_art_error(view: Node3D) -> String:
	if view == null:
		return "view is missing"
	var kind := str(view.get_meta("building_kind", ""))
	var spec: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {}).get(kind, {})
	var spec_width := float(spec.get("width", 0))
	var spec_height := float(spec.get("height", 0))
	if spec_width <= 0.0 or spec_height <= 0.0:
		return "%s has no catalogue footprint" % kind
	if absf(view.scale.x - spec_width) > 0.001 or absf(view.scale.z - spec_height) > 0.001:
		return "%s view scale %s does not match the %sx%s catalogue footprint" % [
			kind, view.scale, spec_width, spec_height]
	var model := view.get_node_or_null("Model") as Node3D
	if model == null:
		return "%s has no Model" % kind
	var bounds := AABB()
	var first := true
	for node in model.find_children("*", "GeometryInstance3D", true, false):
		var art: GeometryInstance3D = BuildingView.art_geometry(node)
		# Hidden art cannot be the rendered building — a hidden mesh under
		# Model must not supply the ground plane for a floating sprite. The
		# view root's own visibility stays the caller's call: fog and
		# standalone probes inspect views whose root was never shown.
		if art == null or not BuildingView.art_rendered(art, model):
			continue
		var world_bounds: AABB = art.global_transform * art.get_aabb()
		bounds = world_bounds if first else bounds.merge(world_bounds)
		first = false
	if first:
		return "%s Model carries no supported art" % kind
	var origin := view.global_position
	if bounds.position.y < origin.y - 0.02:
		return "%s art sinks below ground: %s" % [kind, bounds]
	if bounds.position.y > origin.y + 0.02:
		return "%s art floats %.4f above ground" % [kind, bounds.position.y - origin.y]
	var half := Vector2(spec_width, spec_height) * 0.5
	if bounds.position.x < origin.x - half.x - 0.05 or bounds.end.x > origin.x + half.x + 0.05 \
			or bounds.position.z < origin.z - half.y - 0.05 or bounds.end.z > origin.z + half.y + 0.05:
		return "%s art escapes its %sx%s footprint: %s" % [kind, spec_width, spec_height, bounds]
	return ""

## A valid anchor for `kind` probed through the read-only placement preview
## in a ring around the live Research Center footprint — the heat leg's
## Depot/Gun Turret/Coal Furnace slots: barracks_anchor generalized to any
## building kind and all four directions. Placements already on the ground
## invalidate their own cells, so successive probes never collide. Returns
## (-1,-1) when no candidate validates so the caller can fail loudly.
static func ring_anchor(kind: String, research_center: Node3D,
		camera: Camera3D = null, hud: Node = null) -> Vector2i:
	var rc_anchor := footprint_anchor(research_center)
	for offset in range(3, 14):
		for direction in [Vector2i.RIGHT, Vector2i.LEFT, Vector2i.DOWN, Vector2i.UP]:
			var candidate: Vector2i = rc_anchor + (direction as Vector2i) * offset
			var preview: Dictionary = GrusBridge.placement_preview(
				kind, candidate.x, candidate.y)
			if not bool(preview.get("valid", false)):
				continue
			if camera != null and default_view_clearance(camera, hud,
					Vector3(candidate.x + 0.25, 0.0, candidate.y + 0.25)) < 0.0:
				continue
			return candidate
	return Vector2i(-1, -1)

## HPA-698 live unaffordable command tile: an unaffordable action stays
## clickable (Rust is the final validator), keeps the shipped unaffordable
## frame, answers the pointer with a lifted variant of that frame, and its
## catalogue price clears ordinary contrast on the frame's own interior.
## Requires the tile's per-frame affordability refresh to have settled.
static func unaffordable_tile_error(button: Button) -> String:
	if button == null:
		return "the unaffordable command tile is missing"
	if button.disabled:
		return "%s is disabled; an unaffordable action must stay clickable" % button.name
	if button.theme_type_variation != &"UnaffordableTile":
		return "%s presents %s instead of the unaffordable state" % [
			button.name, button.theme_type_variation]
	var normal := button.get_theme_stylebox("normal") as StyleBoxTexture
	var hover := button.get_theme_stylebox("hover") as StyleBoxTexture
	if normal == null or normal.texture == null \
			or not normal.texture.resource_path.ends_with("tile_unaffordable.png"):
		return "%s does not paint the shipped unaffordable frame" % button.name
	if hover == null or hover.texture == null \
			or not hover.texture.resource_path.ends_with("tile_unaffordable.png") \
			or linear_luminance(hover.modulate_color) <= linear_luminance(Color.WHITE):
		return "%s hover does not lift off its unaffordable plate" % button.name
	var cost := button.get_node_or_null("Cost") as RichTextLabel
	if cost == null:
		return "%s has no catalogue price label" % button.name
	var image := normal.texture.get_image()
	var interior := image.get_pixel(image.get_width() / 2, image.get_height() / 2)
	var ratio := contrast_ratio(cost.get_theme_color("default_color"), interior)
	if ratio < 4.5:
		return "%s price contrast is %.2f:1 over the unaffordable frame" % [button.name, ratio]
	return ""

## Fog overlay contract: the two MultiMesh layers are discrete tiles
## compacted in row-major order by state — Unexplored (opaque) and
## Explored (translucent); Visible cells draw no tile. The buffers must
## equal the snapshot exactly — instance count, packed per-tile transform
## floats, layer visibility — and under the project's globally enabled
## physics interpolation each layer must be explicitly non-interpolated:
## a rebuild reassigns instance indices to different cells rather than
## moving a mesh, so an interpolated tile is a wrong tile, and buffer
## writes from _process trip the engine's outside-physics-transform
## warning. Returns "" on success, else the failure message.
static func fog_overlay_error(where: String, fog: Node, snap: Dictionary) -> String:
	var layers: Array[MultiMeshInstance3D] = [fog.get("_unexplored"), fog.get("_explored")]
	if layers[0] == null or layers[1] == null:
		return "%s: fog overlay layers are missing" % where
	if not bool(ProjectSettings.get_setting("physics/common/physics_interpolation", false)):
		return "%s: project physics interpolation is disabled — the non-interpolated overlay contract requires the global setting" % where
	for layer in layers:
		if layer.physics_interpolation_mode != Node.PHYSICS_INTERPOLATION_MODE_OFF:
			return "%s: fog overlay layer is not explicitly non-interpolated (physics_interpolation_mode=%d)" % [where, layer.physics_interpolation_mode]
		if layer.is_physics_interpolated_and_enabled():
			return "%s: fog overlay layer is still physics-interpolated — compacted tiles would lerp between unrelated cells" % where
	var width := int(snap.get("width", 0))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if width <= 0 or states.is_empty() or states.size() % width != 0:
		return "%s: malformed visibility snapshot for the overlay check: %s" % [where, snap.keys()]
	for state in layers.size():
		var layer := layers[state]
		var multimesh := layer.multimesh
		var expected := 0
		for value in states:
			if value == state:
				expected += 1
		if multimesh.instance_count != expected:
			return "%s: fog layer %d drew %d tiles; snapshot has %d state-%d cells" % [where, state, multimesh.instance_count, expected, state]
		if layer.visible != (expected > 0):
			return "%s: fog layer %d visibility is %s; expected %s for %d tiles" % [where, state, layer.visible, expected > 0, expected]
		if expected == 0:
			continue
		# Exact tile buffer: 12 floats per TRANSFORM_3D tile — identity
		# basis (offsets 0/5/10) and the cell-center origin (offsets
		# 3/7/11) in the same row-major compaction order the Rust payload writes.
		# get_buffer round-trips through the stored multimesh data on every
		# renderer, including the headless dummy driver.
		var buffer: PackedFloat32Array = multimesh.get_buffer()
		if buffer.size() != expected * 12:
			return "%s: fog layer %d buffer is %d floats; expected %d for %d tiles" % [where, state, buffer.size(), expected * 12, expected]
		var index := 0
		var x := 0
		var y := 0
		for value in states:
			if value == state:
				var o := index * 12
				var want_origin := Vector3(x + 0.5, float(fog.FOG_Y), y + 0.5)
				var got_origin := Vector3(buffer[o + 3], buffer[o + 7], buffer[o + 11])
				var basis_ok := is_equal_approx(buffer[o], 1.0) and is_zero_approx(buffer[o + 1]) \
						and is_zero_approx(buffer[o + 2]) and is_zero_approx(buffer[o + 4]) \
						and is_equal_approx(buffer[o + 5], 1.0) and is_zero_approx(buffer[o + 6]) \
						and is_zero_approx(buffer[o + 8]) and is_zero_approx(buffer[o + 9]) \
						and is_equal_approx(buffer[o + 10], 1.0)
				if not basis_ok or not got_origin.is_equal_approx(want_origin):
					return "%s: fog layer %d tile %d origin %s != cell (%d, %d) at %s" % [where, state, index, got_origin, x, y, want_origin]
				index += 1
			x += 1
			if x >= width:
				x = 0
				y += 1
	return ""
