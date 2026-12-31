extends "res://scripts/combat_lifecycle_smoke_test.gd"

## HPA-450 integrated journey. Defences are placed through the real build UI;
## only the wave clock is accelerated, through the normal sim-speed bridge.

## RejectReason declaration order; moving-worker occupancy can be transient
## while a perimeter cell is being placed.
const REJECT_OCCUPIED := 10

var _defense_ids: Array[int] = []
var _outer_ring_ids: Array[int] = []
var _turret_view_ref: Node3D = null
var _ring_min := Vector2i.ZERO
var _ring_max := Vector2i.ZERO
var _gate_cell := Vector2i.ZERO
var _health_at_gate_breach: Dictionary = {}
var _turret_tracer_seen := false
var _turret_crystal_kill_seen := false

func _run() -> void:
	var journey_start_msec := Time.get_ticks_msec()
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE
	await get_tree().process_frame
	_main = get_node("Main") as Node3D
	_fx = _main.get_node("CombatFx") as Node3D
	_minimap = _main.get_node("HUD/Minimap") as Control

	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate the defense journey")
		return
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 20.0):
		_fail("survival fixture did not settle before defense placement")
		return
	# The seeded outer ring (the survival fixture's Wall/Gate views),
	# tracked separately from the paid inner ring this journey builds:
	# the wave must breach the outer ring before it can touch the inner.
	for node in get_tree().get_nodes_in_group("building_views"):
		var kind := str(node.get_meta("building_kind", ""))
		if kind == "Wall" or kind == "Gate":
			_outer_ring_ids.append(int(node.get_meta("building_id", -1)))
	_outer_ring_ids.sort()
	if _outer_ring_ids.size() != SmokeHelpers.survival_building_count() - 1:
		_fail("seeded outer ring census is %d, expected %d" % [
			_outer_ring_ids.size(), SmokeHelpers.survival_building_count() - 1])
		return
	if not GrusBridge.start_match():
		_fail("Start did not enter Playing")
		return
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "session did not enter Playing"):
		return

	var research_center := _building_view(1)
	var builder := _find_view("unit_views", "unit_id", 4)
	if research_center == null or builder == null:
		_fail("live Research Center or Worker view is missing")
		return
	var catalog: Dictionary = GrusBridge.catalogue_snapshot().get("buildings", {})
	var wall_spec: Dictionary = catalog.get("Wall", {})
	var gate_spec: Dictionary = catalog.get("Gate", {})
	var turret_spec: Dictionary = catalog.get("GunTurret", {})
	if wall_spec.is_empty() or gate_spec.is_empty() or turret_spec.is_empty():
		_fail("catalogue snapshot omitted a defensive building")
		return

	var rc_anchor := SmokeHelpers.footprint_anchor(research_center)
	_ring_min = rc_anchor - Vector2i(2, 2)
	_ring_max = rc_anchor + Vector2i(int(research_center.scale.x) + 1, int(research_center.scale.z) + 1)
	_gate_cell = Vector2i(
		rc_anchor.x + floori(research_center.scale.x / 2.0), _ring_min.y)
	# Reproduce a 20x interpolation cutting through a corner: the sim is
	# outside, but the rendered view is inside.
	var actual_min := _ring_min
	var actual_max := _ring_max
	var builder_snapshot: Dictionary = GrusBridge.unit_task_snapshot(int(builder.get_meta("unit_id", -1)))
	if not builder_snapshot.has("pos_x") or not builder_snapshot.has("pos_y"):
		_fail("builder snapshot did not expose its authoritative position")
		return
	var sim_x := floori(float(builder_snapshot.get("pos_x", 0.0)))
	var sim_y := floori(float(builder_snapshot.get("pos_y", 0.0)))
	_ring_min = Vector2i(sim_x - 7, sim_y - 1)
	_ring_max = Vector2i(sim_x - 1, sim_y + 6)
	var actual_view_position := builder.global_position
	builder.global_position = Vector3(_ring_max.x - 0.5, 0.0, sim_y + 0.5)
	var false_breach := _alien_inside_ring(builder)
	_ring_min = Vector2i(sim_x - 2, sim_y - 2)
	_ring_max = Vector2i(sim_x + 2, sim_y + 2)
	builder.global_position = Vector3(sim_x + 3.0, 0.0, sim_y + 0.5)
	var missed_breach := not _alien_inside_ring(builder)
	builder.global_position = actual_view_position
	_ring_min = actual_min
	_ring_max = actual_max
	if false_breach:
		_fail("interpolated view inside the ring falsely reported an authoritative breach")
		return
	if missed_breach:
		_fail("rendered view outside the ring hid an authoritative breach")
		return
	var ring_cells := _perimeter_cells()
	var required_scrap := int(gate_spec.get("scrap", 0)) \
		+ (ring_cells.size() - 1) * int(wall_spec.get("scrap", 0))
	if int(GrusBridge.economy_snapshot().get("scrap", 0)) < required_scrap:
		_fail("fixture scrap cannot afford the authored wall ring: need %d" % required_scrap)
		return
	var builder_id := int(builder.get_meta("unit_id", -1))
	var gatherer := _other_friendly_worker(builder_id)
	if gatherer == null:
		_fail("a second friendly Worker is required for concurrent gathering")
		return
	var scrap_source := _scrap_source_view(gatherer)
	if scrap_source == null:
		_fail("a visible Scrap source is required for concurrent gathering")
		return
	var scrap_source_id := int(scrap_source.get_meta("resource_id", -1))
	var gatherer_id := int(gatherer.get_meta("unit_id", -1))
	var turret_scrap := int(turret_spec.get("scrap", 0))
	if gatherer_id == builder_id:
		_fail("Gun Turret Scrap gatherer must be independent from the construction Worker")
		return

	# Start the second Worker gathering before construction. The ring spends all
	# 300 starting Scrap, so delaying this command until the ring completes can
	# make the turret miss the first-wave deadline even with frame-perfect input.
	if not await _select_worker(gatherer):
		return
	var gather_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), _main.camera.unproject_position(scrap_source.global_position), MOUSE_BUTTON_RIGHT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > gather_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			8.0, "the independent Worker's Scrap gather command was rejected"):
		return
	if int(GrusBridge.unit_task_snapshot(gatherer_id).get("source", -1)) != scrap_source_id:
		_fail("the real right-click did not send the Worker to the Scrap source: %s" % [
			GrusBridge.unit_task_snapshot(gatherer_id)])
		return
	if not await _wait_for_gatherer_settled(gatherer, scrap_source, 8.0):
		return

	if not await _select_worker(builder):
		return
	if not await _arm_build("Gate"):
		return
	var gate_id := await _place_armed_defense("Gate", _gate_cell, 8.0)
	if gate_id < 0:
		return
	_defense_ids.append(gate_id)
	if str(_main._placement_kind) != "Gate":
		_fail("successful Gate placement did not keep placement armed")
		return
	# Panning with an arrow key while placement is armed must re-aim the ghost at
	# the pointer's new ground point, or a click would build away from it.
	var pan_camera: Camera3D = _main.camera
	var pan_home := pan_camera.position
	var pan_key := InputEventKey.new()
	pan_key.keycode = KEY_RIGHT
	pan_key.physical_keycode = KEY_RIGHT
	pan_key.pressed = true
	Input.parse_input_event(pan_key)
	for _frame in range(6):
		await get_tree().process_frame
	pan_key.pressed = false
	Input.parse_input_event(pan_key)
	for _frame in range(3):
		await get_tree().process_frame
	var pan_moved := pan_camera.position.distance_to(pan_home)
	var pan_preview_position: Vector3 = _main._preview_box.position
	var pan_preview_visible: bool = _main._preview_box.visible
	_main._update_placement_preview(_main.get_viewport().get_mouse_position())
	var pan_stale: bool = _main._preview_box.position != pan_preview_position \
			or _main._preview_box.visible != pan_preview_visible
	pan_camera.position = pan_home
	pan_camera.reset_physics_interpolation()
	if pan_moved < 1.0:
		_fail("arrow-key pan did not move the camera while placement was armed (moved %.2f)" % pan_moved)
		return
	if pan_stale:
		_fail("placement ghost was not refreshed after the camera panned with a still pointer")
		return
	var placement_revision := int(GrusBridge.command_feedback_revision())
	await _click_cell(_gate_cell + Vector2i(0, -3), MOUSE_BUTTON_RIGHT)
	if str(_main._placement_kind) != "" \
			or int(GrusBridge.command_feedback_revision()) != placement_revision \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing" \
			or str(_build_tray().showing()) != "defense":
		_fail("right-click while placing Gate did not cancel cleanly without a command, pause or closed submenu")
		return

	if not await _arm_build("Wall"):
		return
	# GRUS-45: the placement hint draws after the tray, so parking the pointer
	# beside the reinforcement button must move or trim its pieces instead of
	# covering the button; away from it the hint is whole again.
	var hint := _main.get_node("HUD/CityHud/PlacementHint") as Control
	var pill := hint.get_node("MousePill") as Control
	var cross := hint.get_node("GhostCross") as Control
	var reason := hint.get_node("GhostReason") as Control
	var reinforce_rect := (_build_tray().get_node("ReinforceButton") as Control).get_global_rect()
	var reinforce_avoid_rects: Array = _build_tray().call("reinforce_rects")
	if reinforce_avoid_rects.is_empty():
		_fail("reinforce_rects is empty while the Defense tab shows the reinforcement button")
		return
	var reinforce_avoid: Rect2 = reinforce_avoid_rects[0]
	if not reinforce_avoid.encloses(reinforce_rect.grow(9.0)):
		_fail("reinforce_rects misses the drawn ring, badge or focus overhang: %s does not enclose %s" % [
			reinforce_avoid, reinforce_rect.grow(9.0)])
		return
	# The clear wait must not pass vacuously: demand the hint is up after
	# arming, and give each buffered motion a frame to land before waiting.
	if not await _wait_until(func(): return hint.is_visible_in_tree(), 5.0,
			"the placement hint never showed after arming Wall placement"):
		return
	var beside := reinforce_rect.position + Vector2(-8.0, reinforce_rect.size.y * 0.5)
	var motion := InputEventMouseMotion.new()
	motion.position = beside
	Input.parse_input_event(motion)
	await get_tree().process_frame
	if not await _wait_until(func(): return pill.is_visible_in_tree() \
			and _hint_overlap_error(hint).is_empty(), 5.0,
			"the placement hint did not stay visible and clear beside the reinforce button"):
		return
	motion.position = Vector2(640.0, 300.0)
	Input.parse_input_event(motion)
	await get_tree().process_frame
	if not await _wait_until(func(): return pill.is_visible_in_tree() \
			and _hint_overlap_error(hint).is_empty(), 5.0,
			"the placement hint never came back away from the reinforce button"):
		return
	# The pill is not the only half that can cover the button: the cross and
	# the reason line can too, while the pill sits clear. Staged through the
	# facade (the API the controller calls, like the i18n walk stages its
	# reads): a 27×27 footprint inside the button — pushed right of the price
	# chip and low enough that the reason line tops out below it — puts only
	# the cross on a reinforce rect, so only the cross hides; far from the
	# button, with the same parts, the whole hint shows.
	var chip_rect := (_build_tray().get_node("ReinforcePrice") as Control).get_global_rect()
	var centre := reinforce_rect.get_center()
	centre.x = maxf(centre.x + 6.0, chip_rect.end.x - 30.0)
	centre.y = maxf(centre.y + 9.0, chip_rect.end.y - 58.0)
	_main.get_node("HUD").call("show_placement_hint",
		Rect2(centre - Vector2(13.5, 13.5), Vector2(27, 27)),
		[], REJECT_OCCUPIED, {})
	if not hint.is_visible_in_tree() or not pill.is_visible_in_tree() \
			or not reason.is_visible_in_tree() or cross.is_visible_in_tree():
		_fail("the placement hint did not hide only its cross over the reinforce button")
		return
	var overlap_error := _hint_overlap_error(hint)
	if not overlap_error.is_empty():
		_fail(overlap_error)
		return
	# A reason chip that hits the control below the ghost tries above the ghost
	# before hiding. This footprint leaves the pill and cross clear either way.
	var above_centre := Vector2(820.0, 460.0)
	_main.get_node("HUD").call("show_placement_hint",
		Rect2(above_centre - Vector2(13.5, 13.5), Vector2(27, 27)),
		[], REJECT_OCCUPIED, {})
	if not hint.is_visible_in_tree() or not pill.is_visible_in_tree() \
			or not cross.is_visible_in_tree() or not reason.is_visible_in_tree():
		_fail("the placement hint hid its reason instead of moving it above the ghost")
		return
	if reason.get_global_rect().end.y > above_centre.y - 13.5:
		_fail("the placement hint reason did not flip above the ghost: %s" % reason.get_global_rect())
		return
	overlap_error = _hint_overlap_error(hint)
	if not overlap_error.is_empty():
		_fail(overlap_error)
		return
	_main.get_node("HUD").call("show_placement_hint",
		Rect2(Vector2(640.0, 300.0) - Vector2(13.5, 13.5), Vector2(27, 27)),
		[], REJECT_OCCUPIED, {})
	if not hint.is_visible_in_tree() or not pill.is_visible_in_tree() \
			or not cross.is_visible_in_tree() or not reason.is_visible_in_tree():
		_fail("the placement hint stayed hidden away from the reinforce button")
		return
	for cell in ring_cells:
		if cell == _gate_cell:
			continue
		var wall_id := await _place_armed_defense("Wall", cell, 8.0)
		if wall_id < 0:
			return
		_defense_ids.append(wall_id)
		if str(_main._placement_kind) != "Wall":
			_fail("successful Wall placement did not keep placement armed")
			return
	if _defense_ids.size() != ring_cells.size():
		_fail("paid inner ring census is incomplete: %d of %d" % [_defense_ids.size(), ring_cells.size()])
		return

	# Esc must cancel the armed Wall tool before the normal pause action.
	var esc_march := _slow_for_input()
	await _key_tap(KEY_ESCAPE)
	_restore_march(esc_march)
	if str(_main._placement_kind) != "" \
			or str(GrusBridge.session_snapshot().get("phase", "")) != "Playing" \
			or str(_build_tray().showing()) != "defense":
		_fail("Esc did not cancel Wall placement while keeping the match Playing and Defense open")
		return

	# One builder constructs every defense sequentially (5 s per wall, 8 s
	# for the Gate, plus slot walks), so the completion budget is sized for
	# the builder-paced tail after the last placement, not for a single
	# building time — and it must stay inside the 300-s wave preparation.
	if not await _wait_until(_all_defenses_complete, 220.0,
			"the Worker did not finish the placed wall ring"):
		return
	var gate_view := _building_view(gate_id)
	if gate_view == null:
		_fail("completed Gate view disappeared before the wave")
		return

	# Every completed defense carries a visible Model in its finished
	# representation — the painted kind sprite, Wall/Gate with their
	# directional sheet — never the construction site, scaled and grounded
	# inside its catalogue footprint.
	for id in _defense_ids:
		var defense_view := _building_view(id)
		if defense_view == null:
			_fail("completed defense %d lost its view" % id)
			return
		var defense_kind := str(defense_view.get_meta("building_kind", ""))
		if not await _wait_until_at_1x(func():
				var model := defense_view.get_node_or_null("Model") as Node3D
				return model != null and model.is_visible_in_tree() \
						and SmokeHelpers.building_model_error(defense_view, defense_kind, true).is_empty(),
				10.0, "completed %s %d never displayed its final model" % [defense_kind, id]):
			return
		var defense_model := defense_view.get_node_or_null("Model") as Node3D
		if defense_model == null or not defense_model.is_visible_in_tree():
			_fail("completed defense %d has no visible model" % id)
			return
		var defense_model_error := SmokeHelpers.building_model_error(defense_view, defense_kind, true)
		if not defense_model_error.is_empty():
			_fail("completed %s %d does not render its finished representation: %s" % [
				defense_kind, id, defense_model_error])
			return
		var defense_art_error := SmokeHelpers.view_art_error(defense_view)
		if not defense_art_error.is_empty():
			_fail("completed %s %d fails the catalogue geometry contract: %s" % [
				defense_kind, id, defense_art_error])
			return

	# This ground goal is outside the one-cell Gate. With the ring closed, a
	# successful route proves humans traverse the Gate while it is complete.
	# Stage the builder deterministically inside the paid ring first:
	# automatic staffing and the concurrent gatherer both move through
	# the interior, so a transient inside position proves nothing — the
	# measured move below starts from this settled interior cell.
	var outside_gate := Vector2i(_gate_cell.x - 2, _gate_cell.y - 1)
	var inside_cell := Vector2i(_ring_min.x + 1, _ring_min.y + 1)
	if not GrusBridge.move_units(PackedInt32Array([builder_id]),
			Vector2(inside_cell.x + 0.5, inside_cell.y + 0.5)):
		_fail("could not stage the builder inside the paid ring for the traversal proof")
		return
	if not await _wait_until(_traversal_settled_inside.bind(builder_id), 15.0,
			"the builder never settled inside the paid ring before the measured move"):
		return
	var traverser := _find_view("unit_views", "unit_id", builder_id)
	if traverser == null:
		_fail("the staged builder view vanished before the traversal proof")
		return
	if not await _select_worker(traverser):
		return
	# The measured move must start strictly inside: cancel any leftover
	# completion-handoff order and require a settled, order-free authoritative
	# sim position inside the ring before taking the dispatch baseline. The
	# rendered view can still hold the previous physics tick's position, so
	# both checks read `unit_task_snapshot` (pos_x/pos_y = SimPosition.current,
	# move_goal = -1 when no MoveOrder) instead of the interpolated transform.
	var traverser_id := int(traverser.get_meta("unit_id", -1))
	if not GrusBridge.stop_units(PackedInt32Array([traverser_id])):
		_fail("could not stop the traversal Worker before the measured move")
		return
	if not await _wait_until(_traversal_settled_inside.bind(traverser_id), 5.0,
			"the traversal Worker did not settle inside the ring before the measured move"):
		return
	if not _traversal_settled_inside(traverser_id):
		_fail("the traversal Worker left the ring or kept an order before the measured move")
		return
	var move_revision := int(GrusBridge.command_feedback_revision())
	SmokeHelpers.push_mouse_click(get_tree(), _cell_screen(outside_gate), MOUSE_BUTTON_RIGHT)
	if not await _wait_until(func():
			return int(GrusBridge.command_feedback_revision()) > move_revision \
				and str(GrusBridge.command_feedback()).begins_with("Command accepted"),
			8.0, "the Gate traversal move was rejected"):
		return
	if not await _wait_until(func():
			return traverser.global_position.distance_to(_cell_world(outside_gate)) < 0.8,
			8.0, "the Worker did not cross the completed Gate"):
		return

	# Automatic staffing pulls gatherers into the ring build, and a builder
	# cut off by a later ring cell can idle with a partial load. Now that the
	# traversal proof has its measured interior start, retask every worker to
	# the scrap source through the real bridge command so the turret funding
	# leg has actual gatherers.
	if not GrusBridge.gather(PackedInt32Array([1, 2, 3, 4]), scrap_source_id):
		_fail("could not retask the completed ring's workers to gather for the turret")
		return
	if not await _wait_until(func(): return int(GrusBridge.economy_snapshot().get("scrap", 0)) >= turret_scrap,
			8.0, "the independent Worker did not gather enough Scrap during wall construction"):
		return
	var turret_anchor := Vector2i(rc_anchor.x - 1, _ring_max.y + 3)
	var turret_preview: Dictionary = GrusBridge.placement_preview(
		"GunTurret", turret_anchor.x, turret_anchor.y)
	if not bool(turret_preview.get("valid", false)):
		_fail("derived southern turret site is not reachable: %s" % [turret_preview])
		return
	if not await _arm_build("GunTurret"):
		return
	var turret_id := await _place_armed_defense("GunTurret", turret_anchor, 8.0)
	if turret_id < 0:
		return
	if not await _wait_until(_building_complete.bind(turret_id), 20.0,
			"Gun Turret did not complete before the first wave"):
		return
	var done_turret_view := _building_view(turret_id)
	_turret_view_ref = done_turret_view
	if done_turret_view == null:
		_fail("completed Gun Turret view is missing")
		return
	if not await _wait_until_at_1x(func():
			var model := done_turret_view.get_node_or_null("Model") as Node3D
			return model != null and model.is_visible_in_tree() \
					and SmokeHelpers.building_model_error(done_turret_view, "GunTurret", true).is_empty(),
			10.0, "completed Gun Turret never displayed its final model"):
		return
	var turret_model := done_turret_view.get_node_or_null("Model") as Node3D
	var turret_model_error := SmokeHelpers.building_model_error(done_turret_view, "GunTurret", true)
	if turret_model == null or not turret_model.is_visible_in_tree() or not turret_model_error.is_empty():
		_fail("completed Gun Turret does not render its painted sprite: %s" % [
			turret_model_error if not turret_model_error.is_empty() else "invisible"])
		return
	var turret_art_error := SmokeHelpers.view_art_error(done_turret_view)
	if not turret_art_error.is_empty():
		_fail("completed Gun Turret fails the catalogue geometry contract: %s" % turret_art_error)
		return

	var initial_wave: Dictionary = GrusBridge.wave_snapshot()
	if int(initial_wave.get("wave", -1)) != 0 or int(initial_wave.get("next_wave", -1)) != 1:
		_fail("defense setup overran the first wave clock: %s" % [initial_wave])
		return
	var crystals_before_wave := int(GrusBridge.economy_snapshot().get("crystals", 0))
	_fx.child_entered_tree.connect(_on_fx_child_entered.bind(turret_id, crystals_before_wave))
	var wave_launch := {"msec": 0}
	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			if int(snapshot.get("wave", 0)) < 1 or int(snapshot.get("live_aliens", 0)) < 10:
				return false
			wave_launch["msec"] = Time.get_ticks_msec()
			# Pause rather than slow: at 20x each iteration can advance ~1
			# sim-s through catch-up physics ticks, so even a same-frame
			# speed drop cannot freeze the wave before the swarmers cross
			# the ~34 cells to ring vision. With the session paused the
			# fixed steps no-op while Update still attaches views and stamps
			# visibility, keeping the spawn-time hidden state observable.
			GrusBridge.set_paused(true)
			return true,
			35.0, "the first wave did not reach ten live aliens"):
		return
	if int(GrusBridge.wave_snapshot().get("wave", -1)) != 1:
		_fail("defense smoke missed the first wave before pausing")
		return
	if not await _wait_until(func():
			return _alien_views().size() >= 10, 5.0,
			"live wave aliens never reached the Godot view tree"):
		return
	if _hidden_alien_count() == 0:
		_fail("the first wave spawned without any alien hidden by authoritative Team-1 fog")
		return
	# Fresh North entrants are beyond the 10-cell unit vision radius from the
	# Gate; the fallback must carry their AttackMove to an approach slot.
	var distant_hidden_alien := false
	for alien in _alien_views():
		if not alien.is_visible_in_tree():
			if not GrusBridge.unit_position_snapshot(int(alien.get_meta("unit_id", -1))).is_empty():
				_fail("position snapshot exposed a fog-hidden alien")
				return
			if alien.global_position.distance_to(gate_view.global_position) > 10.0:
				distant_hidden_alien = true
	if not distant_hidden_alien:
		_fail("the North wave did not begin with a hidden alien more than ten cells from the Gate")
		return
	GrusBridge.set_paused(false)
	var first_launch_msec := int(wave_launch["msec"])

	# Two-ring breach, outer loss strictly before inner loss. The
	# authoritative checks are simulation snapshots, not views: at 20x a
	# single tick both destroys a defence and carries waiting aliens
	# through the gap, so entry on the destruction tick is allowed — a
	# still-live view node would read as "inside before destroyed" for a
	# poll. Phase A waits for a seeded OUTER segment to fall (any
	# segment — wall-chewing is the intended fallback, not a
	# Gate-specific contract) while no alien is inside the paid INNER
	# ring; phase B then requires further damage to a surviving inner
	# structure or the core (health captured at the first inner-ring loss).
	# Destruction is read from the authoritative snapshot (empty exactly
	# when the Team-1 building is gone — Team-1 buildings are never
	# fog-hidden), not from views: a destroyed segment's view is hidden
	# by the fog pass before it is freed, so view validity lags or never
	# reports the loss. The snapshot sweep runs every poll; its
	# authoritative health scan stops once damage is seen.
	var outer_breach_state := {"damaged": false, "polls": 0}
	if not await _wait_until(func():
			outer_breach_state["polls"] = int(outer_breach_state["polls"]) + 1
			_observe_turret(turret_id, crystals_before_wave)
			var destroyed := false
			var damaged := bool(outer_breach_state["damaged"])
			for id in _outer_ring_ids:
				var snap: Dictionary = GrusBridge.building_snapshot(id)
				if snap.is_empty():
					destroyed = true
					damaged = true
					continue
				if not damaged and int(snap.get("health", -1)) >= 0 \
						and int(snap.get("health", 0)) < int(snap.get("max_health", 0)):
					damaged = true
			outer_breach_state["damaged"] = damaged
			if destroyed:
				# First outer-loss sample: record the authoritative inner
				# baseline and prove nothing inner was already lost —
				# every paid defence and the core must still exist at
				# this sample, or outer-before-inner ordering is unproven.
				for bid in _defense_ids:
					if GrusBridge.building_snapshot(bid).is_empty():
						_fail("inner defence %d was already lost at the first outer-loss sample — outer-before-inner ordering unproven" % bid)
						return false
				if GrusBridge.building_snapshot(1).is_empty():
					_fail("the core was already lost at the first outer-loss sample — outer-before-inner ordering unproven")
					return false
				return damaged
			for alien in _alien_views():
				if _alien_inside_ring(alien):
					_fail("alien entered the inner ring before any outer defence was destroyed")
					return false
			return false,
			45.0, "aliens did not AttackMove to and destroy an outer ring defence"):
		return
	if not bool(outer_breach_state["damaged"]):
		_fail("the outer ring breach was never observed: damaged=%s" % [outer_breach_state["damaged"]])
		return
	# This check runs INSIDE the shared breach envelope: its polls are
	# deducted below exactly like the outer-breach wait's, so it cannot
	# grant the inner breach time the envelope did not have.
	if not await _wait_until(func():
			outer_breach_state["polls"] = int(outer_breach_state["polls"]) + 1
			for alien in _alien_views():
				var snapshot: Dictionary = GrusBridge.unit_position_snapshot(int(alien.get_meta("unit_id", -1)))
				if snapshot.has("pos_x") and snapshot.has("pos_y"):
					return true
			return false, 10.0, "no visible alien exposed an authoritative position"):
		return

	# Inner destruction is the second breach and SHARES the original
	# breach envelope with the outer one: one 45s frame budget from the
	# outer-breach wait's start covers both ring losses — no new breach
	# allowance. The follow-on after it is the original post-breach
	# wait at its original 20s budget: subsequent damage on a baseline
	# structure that still survives (snapshot present, authoritative
	# health below its inner-loss baseline; paid defence or core).
	# Destruction alone never satisfies the follow-on.
	var breach_budget_frames := int(ceilf(45.0 * float(Engine.physics_ticks_per_second)))
	var breach_left_s := maxf(0.0, float(breach_budget_frames - int(outer_breach_state["polls"])) \
		/ float(Engine.physics_ticks_per_second))
	if not await _wait_until(func():
			_observe_turret(turret_id, crystals_before_wave)
			for bid in _defense_ids:
				if GrusBridge.building_snapshot(bid).is_empty():
					_capture_health_at_gate_breach()
					return true
			for alien in _alien_views():
				if _alien_inside_ring(alien):
					_fail("alien entered the inner ring before any inner defence was destroyed")
					return false
			return false,
			breach_left_s, "aliens did not destroy an inner ring defence within the shared breach envelope"):
		return
	if not await _wait_until(func():
			_observe_turret(turret_id, crystals_before_wave)
			for bid in _health_at_gate_breach:
				var snap: Dictionary = GrusBridge.building_snapshot(bid)
				if snap.is_empty():
					continue
				if int(snap.get("health", -1)) < int(_health_at_gate_breach[bid]):
					return true
			return false,
			20.0, "aliens dealt no further damage to a surviving inner structure or the core after the first inner-ring loss"):
		return
	if not await _wait_until(func():
			_observe_turret(turret_id, crystals_before_wave)
			return _turret_crystal_kill_seen,
			10.0, "the completed Gun Turret did not kill a visible alien for Crystals"):
		return
	# Combat events are cosmetics staged per tick into a frame-scoped queue
	# the controller drains once per rendered frame, so at 20x every strike
	# renders. But a tracer lives 0.1 real seconds — shorter than a frame
	# under battle load — so _on_fx_child_entered is the observation point:
	# it checks each spawned mesh at frame end while the transient still
	# exists, instead of polling for it afterward. The crystal kill above is
	# authoritative state; the tracer check needs its own window only if the
	# hook somehow never fired while the turret was shooting.
	if not _turret_tracer_seen and not await _wait_until(func():
			_observe_turret(turret_id, crystals_before_wave)
			var turret_view := _building_view(turret_id)
			return turret_view != null and _turret_tracer_from(turret_view),
			10.0, "Gun Turret combat event did not render a tracer from the building view"):
		return
	var cue_counts: Dictionary = _fx.get("cue_counts")
	if int(cue_counts.get("gun_turret_fire", 0)) <= 0:
		_fail("real Gun Turret combat did not trigger its pilot cue: %s" % [cue_counts])
		return
	if int(cue_counts.get("swarmer_death", 0)) <= 0:
		_fail("real Swarmer combat did not trigger its death cue: %s" % [cue_counts])
		return

	# Automatic Gate rebuilds keep the outer ring sealed into later waves,
	# extending the journey past the old 60s budget.
	var elapsed := float(Time.get_ticks_msec() - first_launch_msec) / 1000.0
	if elapsed > 120.0:
		_fail("defense journey exceeded its post-wave time budget: %.1fs" % elapsed)
		return
	# GRUS-41: clean post-restart leg proving a destroyed inner Gate rebuilds
	# automatically without any player placement or resume order.
	if not GrusBridge.restart_match():
		_fail("restart_match rejected before inner Gate rebuild leg")
		return
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Start",
			5.0, "session did not return to Start for inner Gate rebuild leg"):
		return
	if not GrusBridge.set_sim_speed(20.0):
		_fail("could not accelerate inner Gate rebuild leg")
		return
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 20.0):
		_fail("survival fixture did not settle for inner Gate rebuild leg")
		return
	if not GrusBridge.start_match():
		_fail("start_match rejected for inner Gate rebuild leg")
		return
	if not await _wait_until(func(): return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			5.0, "session did not enter Playing for inner Gate rebuild leg"):
		return
	var outer_north_gate := _north_gate_view()
	if outer_north_gate == null:
		_fail("North Gate view is missing for inner Gate rebuild leg")
		return
	var north_gate_anchor := SmokeHelpers.footprint_anchor(outer_north_gate)
	var inner_gate_cell := Vector2i(north_gate_anchor.x, north_gate_anchor.y + 4)
	var post_worker := _find_view("unit_views", "unit_id", 1)
	if post_worker == null:
		_fail("Worker 1 view is missing for inner Gate rebuild leg")
		return
	var post_scrap := _scrap_source_view(post_worker)
	if post_scrap == null:
		_fail("visible Scrap source is missing for inner Gate rebuild leg")
		return
	var post_scrap_id := int(post_scrap.get_meta("resource_id", -1))
	if not GrusBridge.gather(PackedInt32Array([1, 2, 3, 4]), post_scrap_id):
		_fail("could not assign all four workers to gather Scrap for inner Gate rebuild leg")
		return
	var before_inner := SmokeHelpers.building_ids(get_tree())
	if not GrusBridge.place_building("Gate", inner_gate_cell.x, inner_gate_cell.y):
		_fail("could not place inner Gate at %s for rebuild leg" % [inner_gate_cell])
		return
	var inner_gate_id := await SmokeHelpers.wait_new_building_id(get_tree(),
		before_inner, "Gate", inner_gate_cell, 1200, 20.0)
	if inner_gate_id < 0:
		_fail("inner Gate view at %s never appeared" % [inner_gate_cell])
		return
	var turret_anchors := [
		Vector2i(north_gate_anchor.x - 4, north_gate_anchor.y + 12),
		Vector2i(north_gate_anchor.x - 1, north_gate_anchor.y + 12),
		Vector2i(north_gate_anchor.x + 2, north_gate_anchor.y + 12),
	]
	var post_turret_ids: Array[int] = []
	for t_index in turret_anchors.size():
		if t_index == 2:
			if not await _wait_until(func(): return int(GrusBridge.economy_snapshot().get("scrap", 0)) >= 100,
					30.0, "workers did not gather 100 Scrap for the third flanking turret"):
				return
		var t_anchor: Vector2i = turret_anchors[t_index]
		var before_turret := SmokeHelpers.building_ids(get_tree())
		if not GrusBridge.place_building("GunTurret", t_anchor.x, t_anchor.y):
			_fail("could not place flanking GunTurret %d at %s" % [t_index, t_anchor])
			return
		var t_id := await SmokeHelpers.wait_new_building_id(get_tree(),
			before_turret, "GunTurret", t_anchor, 1200, 20.0)
		if t_id < 0:
			_fail("flanking GunTurret %d view at %s never appeared" % [t_index, t_anchor])
			return
		post_turret_ids.append(t_id)
	if not await _wait_until(_building_complete.bind(inner_gate_id),
			30.0, "inner Gate %d at %s never completed" % [inner_gate_id, inner_gate_cell]):
		return
	for t_id in post_turret_ids:
		if not await _wait_until(_building_complete.bind(t_id),
				30.0, "flanking GunTurret %d never completed" % t_id):
			return
	var idle_after_build: PackedInt32Array = GrusBridge.economy_snapshot().get("idle_worker_ids", PackedInt32Array())
	if not idle_after_build.is_empty():
		if not GrusBridge.gather(idle_after_build, post_scrap_id):
			_fail("could not resume idle workers on Scrap before Wave 1")
			return
	if not await _wait_until(func(): return GrusBridge.building_snapshot(inner_gate_id).is_empty(),
			45.0, "aliens never destroyed inner Gate %d at %s" % [inner_gate_id, inner_gate_cell]):
		return
	var rebuilt_box := {"id": -1}
	if not await _wait_until(func():
			for node in get_tree().get_nodes_in_group("building_views"):
				var id := int(node.get_meta("building_id", -1))
				if id != inner_gate_id and str(node.get_meta("building_kind", "")) == "Gate" \
						and SmokeHelpers.footprint_anchor(node as Node3D) == inner_gate_cell:
					rebuilt_box["id"] = id
					return true
			return false,
			30.0, "destroyed inner Gate at %s did not start rebuilding without an order" % [inner_gate_cell]):
		return
	var rebuilt_gate_id := int(rebuilt_box["id"])
	if not await _wait_until(_building_complete.bind(rebuilt_gate_id),
			30.0, "rebuilt inner Gate %d at %s never completed" % [rebuilt_gate_id, inner_gate_cell]):
		return
	GrusBridge.set_sim_speed(1.0)
	print("GRUS_DEFENSE_SMOKE_OK wall_ring=%d concurrent_gatherer=%d builder=%d gather_source=%d gate_human_traversal=true alien_ring_breach=true post_breach_structure_damage=true turret_crystal_kill=true turret_tracer_origin=building_view fog=hidden_distant_fallback=true defense_models=representation_aware inner_gate_rebuilt=%d setup_s=%.1f post_wave_s=%.1f" % [ring_cells.size(), gatherer_id, builder_id, scrap_source_id, rebuilt_gate_id, float(first_launch_msec - journey_start_msec) / 1000.0, elapsed])
	var quit_controller = get_node("Main")
	await quit_controller.request_quit()

func _perimeter_cells() -> Array[Vector2i]:
	var cells: Array[Vector2i] = [_gate_cell]
	for x in range(_ring_min.x, _ring_max.x + 1):
		var top := Vector2i(x, _ring_min.y)
		var bottom := Vector2i(x, _ring_max.y)
		if top != _gate_cell:
			cells.append(top)
		cells.append(bottom)
	for y in range(_ring_min.y + 1, _ring_max.y):
		cells.append(Vector2i(_ring_min.x, y))
		cells.append(Vector2i(_ring_max.x, y))
	return cells

func _other_friendly_worker(excluding_id: int) -> Node3D:
	var candidate: Node3D = null
	for node in get_tree().get_nodes_in_group("unit_views"):
		if str(node.get_meta("unit_kind", "")) != "Worker" \
				or int(node.get_meta("team_id", -1)) != 1 \
				or int(node.get_meta("unit_id", -1)) == excluding_id:
			continue
		if candidate == null \
				or int(node.get_meta("unit_id", -1)) < int(candidate.get_meta("unit_id", -1)):
			candidate = node as Node3D
	return candidate

## The authoritative snapshot says the unit is settled for the measured move:
## `Idle`, no `MoveOrder` (`move_goal_x`/`move_goal_y` are -1), and its sim
## position (`pos_x`/`pos_y`; sim y is the ring's grid y) is inside the ring.
## The rendered view lags the sim by up to one physics tick, so a settled
## check must not read the interpolated transform.
func _traversal_settled_inside(unit_id: int) -> bool:
	var snapshot: Dictionary = GrusBridge.unit_task_snapshot(unit_id)
	return str(snapshot.get("task", "")) == "Idle" \
		and int(snapshot.get("move_goal_x", 0)) == -1 \
		and int(snapshot.get("move_goal_y", 0)) == -1 \
		and _snapshot_inside_ring(snapshot)

func _snapshot_inside_ring(snapshot: Dictionary) -> bool:
	if not snapshot.has("pos_x") or not snapshot.has("pos_y"):
		return false
	var x := float(snapshot.get("pos_x", 0.0))
	var y := float(snapshot.get("pos_y", 0.0))
	return x >= _ring_min.x + 1 and x < _ring_max.x \
		and y >= _ring_min.y + 1 and y < _ring_max.y

func _scrap_source_view(worker: Node3D) -> Node3D:
	var source: Node3D = null
	var nearest_distance := INF
	for node in get_tree().get_nodes_in_group("resource_views"):
		if str(node.get_meta("resource_kind", "")) != "Scrap" or not node.is_visible_in_tree():
			continue
		var view := node as Node3D
		var distance := worker.global_position.distance_squared_to(view.global_position)
		if distance < nearest_distance:
			nearest_distance = distance
			source = view
	return source

func _wait_for_gatherer_settled(worker: Node3D, source: Node3D, timeout_s: float) -> bool:
	var settled := {"position": worker.global_position, "frames": 0}
	return await _wait_until(func():
			var current := worker.global_position
			var previous: Vector3 = settled["position"]
			if current.distance_to(source.global_position) <= 1.6 \
					and current.distance_to(previous) < 0.05:
				settled["frames"] = int(settled["frames"]) + 1
			else:
				settled["frames"] = 0
			settled["position"] = current
			return int(settled["frames"]) >= 2,
		timeout_s, "independent Worker did not settle beside the visible Scrap source")

## The paid placement's identity: the one live view whose ID is absent
## from the pre-command baseline, of the requested kind, at the intended
## footprint. The seeded outer ring's IDs are always in the baseline, so
## a seeded segment can never satisfy a paid-placement check. -1 absent.
func _new_defense_id(kind: String, cell: Vector2i, before_ids: Dictionary) -> int:
	for node in get_tree().get_nodes_in_group("building_views"):
		var id := int(node.get_meta("building_id", -1))
		if id > 0 and not before_ids.has(id) \
				and str(node.get_meta("building_kind", "")) == kind \
				and SmokeHelpers.footprint_anchor(node as Node3D) == cell:
			return id
	return -1

## Places one armed defense and returns its paid building ID (or -1 via
## the _fail paths, which quit). The baseline ID set is captured before
## the first click of this attempt, so retries inside the attempt still
## match only the placement they issued.
func _place_armed_defense(kind: String, cell: Vector2i, timeout_s: float) -> int:
	# The placement polls (request drain, census, view sync) must not burn
	# march seconds: at 20x each awaited physics step advances ~1 sim-s under
	# the windowed renderer, which is how 29 placements once consumed the
	# whole 300-s wave preparation. Slow the whole armed-placement attempt to
	# 1x; every buffered click inside already rides 1x on its own. The _fail
	# paths quit the process, so only the success paths restore the march.
	var before_ids := SmokeHelpers.building_ids(get_tree())
	var march := _slow_for_input()
	var deadline_msec := Time.get_ticks_msec() + int(timeout_s * 1000.0)
	var last_preview: Dictionary = {}
	while Time.get_ticks_msec() < deadline_msec:
		var placed_id := _new_defense_id(kind, cell, before_ids)
		if placed_id > 0:
			_restore_march(march)
			return placed_id
		last_preview = GrusBridge.placement_preview(kind, cell.x, cell.y)
		if not bool(last_preview.get("valid", false)):
			var reject_code := int(last_preview.get("reject_code", -1))
			if reject_code != REJECT_OCCUPIED:
				_fail("%s preview at %s failed with non-transient code %d: %s" % [kind, cell, reject_code, last_preview])
				return -1
			await get_tree().physics_frame
			continue

		await _click_cell(cell, MOUSE_BUTTON_LEFT)
		while Time.get_ticks_msec() < deadline_msec \
				and not _main._pending_placement_requests.is_empty():
			await get_tree().physics_frame
		if not _main._pending_placement_requests.is_empty():
			_fail("%s placement at %s never returned an authoritative result" % [kind, cell])
			return -1
		placed_id = _new_defense_id(kind, cell, before_ids)
		if placed_id > 0:
			_restore_march(march)
			return placed_id
		# A queued request clears the local refusal; its verdict is the sim's.
		var refusal: Dictionary = _main._last_placement_refusal
		var verdict: Dictionary = _main._last_placement_verdict
		if refusal.is_empty() and bool(verdict.get("accepted", false)):
			while Time.get_ticks_msec() < deadline_msec \
					and _new_defense_id(kind, cell, before_ids) < 0:
				await get_tree().physics_frame
			placed_id = _new_defense_id(kind, cell, before_ids)
			if placed_id > 0:
				_restore_march(march)
				return placed_id
			var orphan_preview: Dictionary = GrusBridge.placement_preview(kind, cell.x, cell.y)
			_fail("simulation accepted %s placement at %s but its view never appeared (preview_now=%s verdict=%s)" % [
				kind, cell, orphan_preview, verdict])
			return -1
		var reason := str(refusal.get("text", verdict.get("feedback", "")))
		if not (reason.begins_with("Can't build there") and reason.ends_with("is in the way")):
			_fail("%s placement at %s was rejected or not queued: %s; preview=%s" % [
				kind, cell, reason, GrusBridge.placement_preview(kind, cell.x, cell.y)])
			return -1
		await get_tree().physics_frame

	_fail("%s placement at %s did not become valid and reach the simulation: %s" % [kind, cell, last_preview])
	return -1

func _all_defenses_complete() -> bool:
	for id in _defense_ids:
		if not _building_complete(id):
			return false
	return true

func _capture_health_at_gate_breach() -> void:
	# Authoritative baseline: bridge snapshot health at the breach
	# sample for the core and every paid defence. View ratios are never
	# captured — a delayed view sync could make damage dealt before the
	# outer loss look later than it was.
	_health_at_gate_breach.clear()
	for bid in [1] + _defense_ids:
		var snap: Dictionary = GrusBridge.building_snapshot(bid)
		if not snap.is_empty():
			_health_at_gate_breach[bid] = int(snap.get("health", -1))

func _on_fx_child_entered(node: Node, turret_id: int, crystals_before_wave: int) -> void:
	if _turret_tracer_seen or not (node is MeshInstance3D and node.mesh is BoxMesh):
		return
	# The spawn happens mid-frame and look_at lands right after add_child —
	# deferred to frame end the transform is set and the 0.1 s transient
	# still lives.
	_observe_turret.call_deferred(turret_id, crystals_before_wave)

func _observe_turret(turret_id: int, crystals_before_wave: int) -> void:
	var turret := _turret_view_ref
	if turret == null or not is_instance_valid(turret):
		turret = _building_view(turret_id)
		_turret_view_ref = turret
	if not _turret_tracer_seen and is_instance_valid(turret) and _turret_tracer_from(turret):
		_turret_tracer_seen = true
	if not _turret_crystal_kill_seen \
			and int(GrusBridge.economy_snapshot().get("crystals", 0)) > crystals_before_wave:
		_turret_crystal_kill_seen = true

func _select_worker(worker: Node3D) -> bool:
	# HPA-697 depth-scoped picking: an overlapping completed wall can own the
	# worker's own projection, so click the nearest eligible pixel inside the
	# 20px radius with no opaque building hit in front of the body reference
	# — the exact projection whenever it is unobstructed. Auto-recruited
	# workers keep moving between the pick scan and the click, so each attempt
	# re-projects the live view (no stale coordinate is retried).
	var worker_id := int(worker.get_meta("unit_id", -1))
	for _attempt in 3:
		var click_point := _worker_pick_point(worker)
		if click_point == Vector2.INF:
			_fail("no unobstructed pixel exists inside Worker %d's pick radius" % worker_id)
			return false
		var march := _slow_for_input()
		await _mouse_click(click_point, MOUSE_BUTTON_LEFT)
		_restore_march(march)
		if _main.selected_ids.size() == 1 and _main.selected_ids.has(worker_id):
			return true
		await get_tree().process_frame
	_fail("real controller input did not select only Worker %d: %s" % [worker_id, _main.selected_ids])
	return false

func _worker_pick_point(worker: Node3D) -> Vector2:
	var center: Vector2 = _main.camera.unproject_position(worker.global_position)
	var viewport_size := get_viewport().get_visible_rect().size
	var best := Vector2.INF
	var best_distance := -1.0
	for offset_y in range(-16, 17, 8):
		for offset_x in range(-16, 17, 8):
			var candidate := center + Vector2(float(offset_x), float(offset_y))
			if not Rect2(Vector2.ZERO, viewport_size).has_point(candidate):
				continue
			var hit: Dictionary = _main.call("_building_hit_at", candidate, 0)
			if (_main.call("_unit_pick_at", candidate, 1, hit) as Node3D) != worker:
				continue
			var origin: Vector3 = _main.camera.project_ray_origin(candidate)
			var direction: Vector3 = _main.camera.project_ray_normal(candidate)
			if bool(_main.call("_building_beats_unit", hit, worker, origin, direction)):
				continue
			var distance := center.distance_to(candidate)
			if best_distance < 0.0 or distance < best_distance:
				best = candidate
				best_distance = distance
	return best

func _build_tray() -> Control:
	return _main.get_node("HUD/CityHud/BuildTray") as Control

## "" while every visible placement-hint piece clears the reinforcement
## button and price chip.
func _hint_overlap_error(hint: Control) -> String:
	var rects: Array = _build_tray().call("reinforce_rects")
	for part_name: String in ["MousePill", "GhostCross", "GhostReason"]:
		var part := hint.get_node(part_name) as Control
		if not part.is_visible_in_tree():
			continue
		for rect: Rect2 in rects:
			if rect.intersects(part.get_global_rect()):
				return "%s still overlaps the reinforcement control at %s" % [
					part_name, part.get_global_rect()]
	return ""

func _arm_build(kind: String) -> bool:
	var button := _build_tray().get_node("%sButton" % kind) as Button
	var march := _slow_for_input()
	var menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), button)
	if not menu_error.is_empty():
		_restore_march(march)
		_fail(menu_error)
		return false
	await _mouse_click(button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	_restore_march(march)
	if str(_main._placement_kind) != kind:
		_fail("real build-button input did not arm %s placement" % kind)
		return false
	return true

func _cell_world(cell: Vector2i) -> Vector3:
	return Vector3(cell.x + 0.5, 0.0, cell.y + 0.5)

func _cell_screen(cell: Vector2i) -> Vector2:
	return _main.camera.unproject_position(_cell_world(cell))

func _click_cell(cell: Vector2i, button: int) -> void:
	# Each buffered click rides 1x so it costs ~0.2 sim-s instead of the ~4
	# sim-s a 20x catch-up frame burns under the windowed renderer; the ring's
	# placement reliability must not depend on click pacing.
	var march := _slow_for_input()
	await _mouse_click(_cell_screen(cell), button)
	_restore_march(march)

## The journey keeps the 20x march on every host because its construction is
## wave-raced by design (one builder must finish the ring before the 300-s
## preparation expires), so a slowed march could not fit the builder-paced
## tail inside the wave clock the smoke asserts. Buffered inputs and the
## armed-placement polls below ride 1x instead, which is what actually
## burns match time per awaited frame.
func _slow_for_input() -> float:
	var march := Engine.time_scale
	if not is_equal_approx(march, 1.0) and not GrusBridge.set_sim_speed(1.0):
		_fail("could not slow the sim for a buffered input await")
	return march

func _restore_march(march: float) -> void:
	if not is_equal_approx(Engine.time_scale, march) \
			and not GrusBridge.set_sim_speed(march):
		_fail("could not restore the march speed after a buffered input await")

## Render-paced waits (model swaps pushed per rendered frame) ride 1x: at
## 20x under the windowed renderer each awaited frame burns ~4 match-seconds
## of the wave-preparation budget. The condition is unchanged.
func _wait_until_at_1x(condition: Callable, timeout_s: float, message: String) -> bool:
	var march := _slow_for_input()
	var ok := await _wait_until(condition, timeout_s, message)
	_restore_march(march)
	return ok

func _alien_inside_ring(alien: Node3D) -> bool:
	return _snapshot_inside_ring(GrusBridge.unit_position_snapshot(int(alien.get_meta("unit_id", -1))))

func _turret_tracer_from(turret: Node3D) -> bool:
	var expected_muzzle: Vector3 = _main.call("_attacker_muzzle_position", turret, "building")
	for child in _fx.get_children():
		var view := child as MeshInstance3D
		if view == null or not (view.mesh is BoxMesh):
			continue
		var mesh := view.mesh as BoxMesh
		if not is_equal_approx(mesh.size.x, 0.08):
			continue
		var origin := view.global_position + view.global_basis.z * (mesh.size.z * 0.5)
		if origin.distance_to(expected_muzzle) < 0.05:
			return true
	return false
