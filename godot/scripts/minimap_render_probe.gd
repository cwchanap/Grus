extends "res://scripts/smoke_test.gd"

## Renderer-backed evidence path for _assert_minimap_rendered_state. The
## committed smoke skips framebuffer sampling under --headless, so this
## probe runs the SAME committed assertion — dim toggle, unobscured
## viewport readback, interior overlay-clear reps, marker telemetry —
## against a live main.tscn under a real renderer:
##
##   xvfb-run -a godot --path godot res://scenes/minimap_render_probe.tscn
##
## It inherits every smoke helper unchanged; only _ready/_probe differ.
## The journey is the minimum needed to reach a settled three-state fog
## payload: boot, start the match, march worker 4 toward the expansion
## salvage (the vision shift is what turns vacated base coverage
## Explored — state 1 cannot exist while every contributor stands still),
## then pause and hand the committed assertion the settled snapshot.

func _ready() -> void:
	_smoke_deadline_msec = Time.get_ticks_msec() + 600000
	call_deferred("_probe")

func _probe() -> void:
	for _frame in range(160):
		await get_tree().physics_frame
		if get_tree().get_nodes_in_group("unit_views").size() == 4:
			break
	if get_tree().get_nodes_in_group("unit_views").size() != 4:
		_fail("render probe: expected 4 unit views after boot")
		return
	var boot: Dictionary = GrusBridge.session_snapshot()
	if str(boot.get("phase", "")) != "Start":
		_fail("render probe: session did not boot into Start: %s" % [boot])
		return
	if not GrusBridge.start_match():
		_fail("render probe: start_match was rejected")
		return
	if not await _wait_until(func() -> bool:
			return str(GrusBridge.session_snapshot().get("phase", "")) == "Playing",
			10.0, "render probe: match never reached Playing"):
		return
	if not GrusBridge.set_sim_speed(20.0):
		_fail("render probe: could not accelerate the sim")
		return
	# Resource views populate asynchronously after the match opens — the
	# smoke's own scout leg waits the same way before touching the target.
	var salvage: Node3D = null
	for _frame in range(120):
		salvage = _resource_view(EXPANSION_SALVAGE_ID)
		if salvage != null:
			break
		await get_tree().process_frame
	var scout := _unit_view(4)
	if scout == null or salvage == null:
		_fail("render probe: scout worker or expansion salvage view is missing")
		return
	# March beside the expansion ruin — its own cell is blocked, the same
	# vantage the smoke's scout leg uses.
	var vantage := Vector2(
		salvage.global_position.x + 1.5, salvage.global_position.z + 1.5)
	if not await _move_scout(4, vantage, "render probe scout"):
		return
	# Let the scout actually arrive: pausing mid-march leaves Explored as a
	# one-cell sliver at the vision edge with no 3x3 interior, and the
	# committed assertion's degenerate fallback would sample a boundary
	# blend. A completed march leaves the vacated base blob plus the whole
	# corridor explored — real interior cells for every state.
	if not await _wait_until(func() -> bool:
			var pos: Dictionary = GrusBridge.unit_position_snapshot(4)
			return not pos.is_empty() \
				and Vector2(float(pos.get("pos_x", 0.0)), float(pos.get("pos_y", 0.0))) \
					.distance_to(vantage) < 3.0,
			60.0, "render probe: scout never reached the expansion vantage"):
		return
	var dims := SmokeHelpers.map_dims()
	var states_ready := await _wait_until(func() -> bool:
		var snap: Dictionary = GrusBridge.visibility_snapshot()
		var states: PackedInt32Array = snap.get("states", PackedInt32Array())
		if states.size() != dims.x * dims.y:
			return false
		var seen := {}
		for state in states:
			seen[int(state)] = true
		return seen.has(0) and seen.has(1) and seen.has(2),
		60.0, "render probe: fog never populated all three states")
	if not states_ready:
		return
	GrusBridge.set_paused(true)
	for _frame in 3:
		await get_tree().process_frame
	var snap: Dictionary = await _settled_fog_snapshot("render-probe")
	if snap.is_empty():
		return
	var minimap := get_node("Main/HUD/Minimap") as Control
	if not await _assert_minimap_rendered_state("render-probe", minimap, snap):
		return
	print("MINIMAP_RENDER_PROBE_OK")
	get_tree().quit(0)
