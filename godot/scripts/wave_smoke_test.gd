extends "res://scripts/combat_lifecycle_smoke_test.gd"

## Stage 5 presentation checks layered over the real survival journey. The
## parent smoke owns all gameplay; this scene checks its HUD/minimap rendering.

const STAGE5_ALIEN_KINDS := ["Swarmer", "Spitter", "Brute", "Behemoth"]
const UNIT_MODEL_KINDS := ["Worker", "Guard", "Rifleman"] + STAGE5_ALIEN_KINDS
const UNIT_VIEW_SCENE := preload("res://scenes/unit_view.tscn")
const BuildingView := preload("res://scripts/building_view.gd")
const HudStyle := preload("res://scripts/hud/hud_style.gd")
const WaveMedal := preload("res://scripts/hud/wave_medal.gd")
const DIRECTIONS := ["North", "East", "South", "West"]

var _stage5_passed := false
var _wave: WaveMedal
var _incoming_glow: Control

func _ring_matches(snapshot: Dictionary) -> bool:
	var total := float(snapshot.get("timer_total_seconds", 0.0))
	if total <= 0.0:
		return false
	var expected := clampf(float(snapshot.get("seconds_remaining", 0.0)) / total, 0.0, 1.0)
	return absf(float(_wave.medal.ring_ratio) - expected) <= 0.05

## Cardinal edge-midpoint anchor for a copied warning probe, derived from
## the live layout dims — the same convention the sim's ENTRY_ZONES table
## authors (North (w/2,0), East (w-1,h/2), South (w/2,h-1), West (0,h/2)),
## so the probes track the map at any size. The live fixture's own anchors
## are asserted separately below.
func _zone_anchor(zone_name: String) -> Vector2i:
	var dims := SmokeHelpers.map_dims()
	match zone_name:
		"North":
			return Vector2i(dims.x / 2, 0)
		"East":
			return Vector2i(dims.x - 1, dims.y / 2)
		"South":
			return Vector2i(dims.x / 2, dims.y - 1)
		"West":
			return Vector2i(0, dims.y / 2)
	return Vector2i(-1, -1)

## A copied warning snapshot that matches the wave director's own rotation: the
## authored wave 20 is three zones and the regular interval is 100 s, so the
## probe keeps wave/next/timer internally consistent instead of "wave 1 with
## wave-20 zones". Never sent to the sim.
func _wave_warning_probe(snapshot: Dictionary, wave: int, next_wave: int,
		zone_names: Array) -> Dictionary:
	var probe: Dictionary = snapshot.duplicate(true)
	probe["wave"] = wave
	probe["next_wave"] = next_wave
	probe["timer_total_seconds"] = 100.0
	probe["seconds_remaining"] = 29.0
	probe["live_aliens"] = 0
	var zones: Array = []
	for zone_name in zone_names:
		var anchor := _zone_anchor(zone_name)
		zones.append({"name": zone_name, "anchor_x": anchor.x, "anchor_y": anchor.y})
	probe["incoming_zones"] = zones
	return probe

## A copied non-warning snapshot for one wave index. `zone_names` empty leaves
## the incoming warning cleared.
func _wave_idle_probe(snapshot: Dictionary, wave: int, next_wave: int) -> Dictionary:
	return _wave_warning_probe(snapshot, wave, next_wave, [])

## The next-wave medal against one (live or copied) snapshot: number, clock and
## ring, amber once the sim names the sides, an arrow and edge glow per named
## side, and the faces and counts of who comes.
func _wave_medal_error(snapshot: Dictionary, where: String) -> String:
	var medal := _wave.medal
	var zones: Array = (snapshot.get("incoming_zones", []) as Array).map(
		func(zone: Dictionary) -> String: return str(zone.get("name", "")))
	var hot := not zones.is_empty()
	var next_wave := int(snapshot.get("next_wave", -1))
	if not medal.is_visible_in_tree() or medal.badge_text != str(next_wave) \
			or medal.tooltip_text != "Wave %d" % next_wave or medal.accessibility_name.is_empty():
		return "%s medal does not name wave %d: badge=%s hover=%s" % [
			where, next_wave, medal.badge_text, medal.tooltip_text]
	# A live clock can be one refresh behind the snapshot.
	var parts := _wave.time.text.split(":")
	var remaining := ceili(maxf(float(snapshot.get("seconds_remaining", 0.0)), 0.0))
	if parts.size() != 2 or absi(int(parts[0]) * 60 + int(parts[1]) - remaining) > 1 \
			or not _ring_matches(snapshot):
		return "%s countdown %s / ring %s does not match %d s" % [
			where, _wave.time.text, medal.ring_ratio, remaining]
	if medal.ring_color != (HudStyle.AMBER if hot else HudStyle.CYAN) \
			or medal.family != (HudStyle.Family.HOT if hot else HudStyle.Family.WAVE):
		return "%s medal is %s amber with zones %s" % [where, "not" if hot else "still", zones]
	for direction: String in DIRECTIONS:
		var arrow: Control = _wave.arrows[direction]
		# Only a lit arrow has a name and takes the mouse.
		var named := "Incoming Zone: %s" % direction if zones.has(direction) else ""
		if bool(arrow.get("lit")) != zones.has(direction) or arrow.tooltip_text != named \
				or (arrow.mouse_filter == Control.MOUSE_FILTER_IGNORE) == zones.has(direction):
			return "%s %s arrow lit=%s with zones %s" % [where, direction, arrow.get("lit"), zones]
		if (_incoming_glow.get_node(direction) as Control).is_visible_in_tree() != zones.has(direction):
			return "%s %s edge glow does not match zones %s" % [where, direction, zones]
	var roster: Array = snapshot.get("next_roster", [])
	for index in _wave.roster.size():
		var box := _wave.roster[index]
		if box.visible != (index < roster.size()):
			return "%s roster shows the wrong number of kinds for %s" % [where, roster]
		if index >= roster.size():
			continue
		var kind := str(roster[index].get("kind", ""))
		if box.kind != kind or box.count != int(roster[index].get("count", -1)) \
				or box.tooltip_text != HudHelpers.local_name(kind):
			return "%s roster box %d shows %d %s, the snapshot %s" % [
				where, index, box.count, box.kind, roster[index]]
	# The roster is weakest first; the medal wears the strongest face.
	if not roster.is_empty() and medal.art != HudStyle.kind_art(str(roster.back().get("kind", ""))):
		return "%s medal face is not the strongest of %s" % [where, roster]
	return ""

## The medal, a lit arrow and a roster box are what the pointer really hits.
func _wave_hover_error() -> String:
	for control: Control in [_wave.medal, _wave.arrows["North"], _wave.roster[0]]:
		var motion := InputEventMouseMotion.new()
		motion.position = control.get_global_rect().get_center()
		get_tree().root.push_input(motion)
		await get_tree().process_frame
		if get_viewport().gui_get_hovered_control() != control or control.tooltip_text.is_empty():
			return "%s is not the real hover target: %s" % [
				control.name, get_viewport().gui_get_hovered_control()]
	return ""

## The wave that launches has exactly the roster the medal announced.
func _launched_roster_error(announced: Array) -> String:
	var expected := {}
	var total := 0
	for entry: Dictionary in announced:
		expected[str(entry.get("kind", ""))] = int(entry.get("count", 0))
		total += int(entry.get("count", 0))
	var seen := {}
	if total <= 0 or not await _wait_until(func():
			if int(GrusBridge.wave_snapshot().get("wave", 0)) < 1:
				return false
			for alien in _alien_views():
				var id := int(alien.get_meta("unit_id", -1))
				if id > 0:
					seen[id] = str(alien.get_meta("unit_kind", ""))
			return seen.size() >= total,
			60.0, "the announced wave never launched in full"):
		return "no launched wave for the roster %s" % [announced]
	var launched := {}
	for kind: String in seen.values():
		launched[kind] = int(launched.get(kind, 0)) + 1
	if launched != expected or int(GrusBridge.wave_snapshot().get("wave", 0)) != 1:
		return "wave 1 launched %s, the medal announced %s" % [launched, expected]
	return ""

func _run() -> void:
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE
	await get_tree().process_frame
	var main := get_node_or_null("Main") as Node3D
	if main == null:
		_stage5_fail("main scene is missing")
		return
	_wave = main.get_node_or_null("HUD/TopBar/Wave") as WaveMedal
	_incoming_glow = main.get_node_or_null("HUD/IncomingGlow")
	if _wave == null or _incoming_glow == null:
		_stage5_fail("wave medal or incoming edge glow is missing")
		return
	if _incoming_glow.mouse_filter != Control.MOUSE_FILTER_IGNORE:
		_stage5_fail("incoming edge glow is interactive instead of mouse IGNORE")
		return
	var glow_specs := {
		"North": [0.0, 0.0, 0.0, 130.0, true],
		"South": [1.0, 1.0, -130.0, 0.0, true],
		"West": [0.0, 0.0, 0.0, 130.0, false],
		"East": [1.0, 1.0, -130.0, 0.0, false],
	}
	for edge_name: String in glow_specs:
		var edge := _incoming_glow.get_node_or_null(edge_name) as Control
		var spec: Array = glow_specs[edge_name]
		if edge == null:
			_stage5_fail("incoming glow edge %s is missing" % edge_name)
			return
		var vertical: bool = spec[4]
		var a0: float = edge.anchor_top if vertical else edge.anchor_left
		var a1: float = edge.anchor_bottom if vertical else edge.anchor_right
		var o0: float = edge.offset_top if vertical else edge.offset_left
		var o1: float = edge.offset_bottom if vertical else edge.offset_right
		if not is_equal_approx(a0, spec[0]) or not is_equal_approx(a1, spec[1]) \
				or not is_equal_approx(o0, spec[2]) or not is_equal_approx(o1, spec[3]):
			_stage5_fail("incoming glow %s does not touch its edge at 130 px depth: anchors=(%.1f,%.1f) offsets=(%.1f,%.1f)" % [
				edge_name, a0, a1, o0, o1])
			return
	# The medal must render a live bridge read, not an empty scene state.
	for _frame in 8:
		if _wave.medal.badge_text == str(int(GrusBridge.wave_snapshot().get("next_wave", -1))):
			break
		await get_tree().process_frame
	var medal_error := _wave_medal_error(GrusBridge.wave_snapshot(), "Start")
	if not medal_error.is_empty():
		_stage5_fail(medal_error)
		return
	if not await _probe_alien_roles():
		return

	var initial_wave: Dictionary = GrusBridge.wave_snapshot()
	if int(initial_wave.get("wave", -1)) != 0 or int(initial_wave.get("next_wave", -1)) != 1 \
			or not initial_wave.get("incoming_zones", []).is_empty():
		_stage5_fail("fresh Start wave snapshot is not the expected public surface: %s" % [initial_wave])
		return
	var minimap := main.get_node_or_null("HUD/Minimap") as Control
	if minimap == null or not _has_property(minimap, "incoming_ping_points"):
		_stage5_fail("minimap does not expose the wave-snapshot ping points")
		return
	var initial_pings: PackedVector2Array = minimap.get("incoming_ping_points")
	if not initial_pings.is_empty():
		_stage5_fail("minimap exposed an unannounced zone ping during Start: %s" % [initial_pings])
		return

	if not GrusBridge.set_sim_speed(20.0):
		_stage5_fail("could not accelerate Start timer freeze check")
		return
	for _frame in 12:
		await get_tree().physics_frame
	var after_start_wait: Dictionary = GrusBridge.wave_snapshot()
	if not is_equal_approx(float(after_start_wait.get("seconds_remaining", -1.0)), float(initial_wave.get("seconds_remaining", -2.0))):
		_stage5_fail("Start advanced the wave clock: before=%s after=%s" % [initial_wave, after_start_wait])
		return

	call_deferred("_verify_warning_presentation", main)
	await super._run()

## HPA-1198 painted unit contract, probed on all seven kinds through the
## real unit_view scene: one unshaded, depth-tested, shadowless Sprite3D in
## the kind's painted base pose (imported with mipmaps), the figure sized by
## the SIZES table, the action pose with a facing flip on play_action, a red
## hurt flash on a health drop, flip-aware texel picking, and a toppling
## corpse handed to CombatFx on death. The real wave journey below still
## uses bridge-authored unit metadata.
func _probe_alien_roles() -> bool:
	var probes: Array[Node3D] = []
	for index in UNIT_MODEL_KINDS.size():
		var probe := UNIT_VIEW_SCENE.instantiate() as Node3D
		probe.name = "RoleProbe%d" % index
		probe.visible = true
		probe.set_meta("unit_id", 900 + index)
		probe.set_meta("team_id", 1 if index < 3 else 2)
		probe.set_meta("unit_kind", UNIT_MODEL_KINDS[index])
		add_child(probe)
		probe.global_position = Vector3(10.0 + 4.0 * index, 0.0, 10.0)
		probes.append(probe)
	await get_tree().process_frame
	await get_tree().process_frame

	var error := ""
	var textures := {}
	for index in probes.size():
		error = _painted_unit_error(probes[index], str(UNIT_MODEL_KINDS[index]), textures)
		if not error.is_empty():
			break
	if error.is_empty():
		error = _painted_unit_corpse_error(probes.pop_front())
	if error.is_empty():
		error = await _painted_unit_occlusion_error()
	for probe in probes:
		probe.queue_free()
	await get_tree().process_frame
	await get_tree().process_frame
	if not error.is_empty():
		_stage5_fail(error)
		return false
	return true

func _painted_unit_error(probe: Node3D, kind: String, textures: Dictionary) -> String:
	var model := probe.get_node_or_null("Model") as Node3D
	var sprites := model.find_children("*", "Sprite3D", true, false) if model != null else []
	if sprites.size() != 1 or not model.find_children("*", "MeshInstance3D", true, false).is_empty():
		return "unit %s did not attach exactly one painted sprite" % kind
	var sprite := sprites[0] as Sprite3D
	var base_path := "res://assets/units/painted/%s.png" % kind.to_snake_case()
	if sprite.texture == null or sprite.texture.resource_path != base_path or textures.has(sprite.texture):
		return "unit %s does not show its own painted base pose %s" % [kind, base_path]
	textures[sprite.texture] = true
	if sprite.shaded or sprite.no_depth_test or sprite.billboard != BaseMaterial3D.BILLBOARD_DISABLED \
			or sprite.cast_shadow != GeometryInstance3D.SHADOW_CASTING_SETTING_OFF:
		return "unit %s sprite breaks the painted presentation rules" % kind
	for path in [base_path, base_path.replace(".png", "_action.png")]:
		var image := (load(path) as Texture2D).get_image()
		if image == null or not image.has_mipmaps() or image.is_compressed():
			return "unit sprite %s is not imported lossless with mipmaps" % path
	var size: Array = UnitView.SIZES[kind]
	var top: Vector2 = BuildingView.opaque_top_pixels(sprite.texture)
	var figure: float = sprite.pixel_size * (sprite.texture.get_height() * (1.0 - UnitView.FEET_FROM_BOTTOM) - top.y)
	if absf(figure - float(size[0])) > 0.01 or not (probe.get_node("SelectionRing") as Node3D).scale.is_equal_approx(Vector3.ONE * float(size[1])):
		return "unit %s figure %.3f / ring do not match SIZES %s" % [kind, figure, size]
	# The painted feet row (and baked shadow) sits on the unit's pivot.
	var feet_pixel := Vector2(0.5 * sprite.texture.get_width(), sprite.texture.get_height() * (1.0 - UnitView.FEET_FROM_BOTTOM))
	var feet_local: Vector3 = BuildingView.sprite_local_from_pixel(sprite, feet_pixel)
	if absf(feet_local.x) > 0.001 or absf(feet_local.y) > 0.001:
		return "unit %s feet row sits at sprite-local %s, not on the unit pivot" % [kind, feet_local]
	# Action pose facing left of the unit, then flip-aware texel picking: an
	# opaque texel maps to the mirrored sprite-local point and back.
	probe.call("play_action", probe.global_position.x - 3.0)
	var action_path := base_path.replace(".png", "_action.png")
	if sprite.texture.resource_path != action_path or not sprite.flip_h or not bool(probe.call("facing_left")):
		return "unit %s play_action did not show %s facing the target" % [kind, action_path]
	# Sample the middle of the first opaque run on a mid-body row, so the
	# round trip never straddles a run edge.
	var mask: BitMap = BuildingView.alpha_mask(sprite.texture)
	var row := int(mask.get_size().y * 0.6)
	var run_start := -1
	var run_end := -1
	for col in mask.get_size().x:
		if mask.get_bitv(Vector2i(col, row)):
			run_end = col
			if run_start < 0:
				run_start = col
		elif run_start >= 0:
			break
	if run_start < 0:
		return "unit %s action pose has no opaque texel on its middle row" % kind
	var pixel := Vector2(floorf((run_start + run_end) * 0.5) + 0.5, row + 0.5)
	var local: Vector3 = BuildingView.sprite_local_from_pixel(sprite, pixel)
	var expected_x := sprite.pixel_size * (sprite.get_item_rect().position.x + sprite.get_item_rect().size.x - pixel.x)
	if not is_equal_approx(local.x, expected_x) \
			or BuildingView.sprite_pixel_from_local(sprite, local).distance_to(pixel) > 0.01 \
			or not BuildingView.pixel_opaque(sprite.texture, BuildingView.sprite_pixel_from_local(sprite, local)):
		return "unit %s flipped sprite does not mirror its texel picking" % kind
	probe.call("set_health_ratio", 0.5)
	if not (probe.get_node("HealthBar") as Node3D).visible or sprite.modulate.is_equal_approx(Color.WHITE):
		return "unit %s health drop did not show the bar and a hurt flash" % kind
	return ""

## Depth order against the real 1×1 structures. A painted unit just in front
## of a completed Wall or Gate covers it, and one just behind it, or behind a
## 1×1 construction site, stays hidden wherever the structure overlaps it.
## The test casts real camera rays through the unit's opaque texels and reads
## depth from the controller's own picking ray test (the planes the renderer
## depth-tests), so click priority follows the drawn order too.
func _painted_unit_occlusion_error() -> String:
	var main := get_node("Main")
	var camera := get_viewport().get_camera_3d()
	var structure_scene := load("res://scenes/building_view.tscn") as PackedScene
	for structure in [["Wall", true], ["Gate", true], ["Wall", false]]:
		var view := structure_scene.instantiate() as Node3D
		view.set_meta("building_kind", structure[0])
		view.position = Vector3(60.5, 0.0, 20.5)
		add_child(view)
		var complete: bool = structure[1]
		view.call("set_state", complete, false, 1.0 if complete else 0.0, false)
		await get_tree().process_frame
		var structure_model := view.get_node_or_null("Model") as Node3D
		var label := "%s %s" % [structure[0], "complete" if structure[1] else "site"]
		# Just behind the north cell edge (the wall's north edge) or just in
		# front of the south cell edge.
		for side in ([-0.5, 0.6] if structure[1] else [-0.5]):
			var overlaps := 0
			for index in UNIT_MODEL_KINDS.size():
				var kind := str(UNIT_MODEL_KINDS[index])
				var probe := UNIT_VIEW_SCENE.instantiate() as Node3D
				probe.set_meta("unit_id", 950 + index)
				probe.set_meta("team_id", 1)
				probe.set_meta("unit_kind", kind)
				add_child(probe)
				probe.global_position = view.position + Vector3(0.0, 0.0, side)
				await get_tree().process_frame
				await get_tree().process_frame
				var sprite: Sprite3D = probe.call("sprite")
				var unit_model := probe.get_node_or_null("Model") as Node3D
				var wrong := ""
				for py in range(0, sprite.texture.get_height(), 16):
					for px in range(0, sprite.texture.get_width(), 16):
						var pixel := Vector2(px + 0.5, py + 0.5)
						if structure_model == null or sprite == null \
								or not BuildingView.pixel_opaque(sprite.texture, pixel):
							continue
						var screen := camera.unproject_position(
								sprite.global_transform * BuildingView.sprite_local_from_pixel(sprite, pixel))
						var origin := camera.project_ray_origin(screen)
						var direction := camera.project_ray_normal(screen)
						var unit_depth := float(main.call("_model_ray_hit_depth", unit_model, origin, direction))
						var structure_depth := float(main.call("_model_ray_hit_depth", structure_model, origin, direction))
						if unit_depth < 0.0 or structure_depth < 0.0:
							continue
						overlaps += 1
						if (unit_depth < structure_depth) != (side > 0.0) and wrong.is_empty():
							wrong = "unit %s %s the %s at texel %s (unit %.3f, structure %.3f)" % [
								kind, "behind draws over" if side < 0.0 else "in front is hidden by",
								label, pixel, unit_depth, structure_depth]
				probe.free()
				if not wrong.is_empty():
					view.free()
					return wrong
			# The 488 px wall art hides the lowest ~6 px of a unit standing
			# on the north cell edge (133+ overlapping texels on this grid
			# across the seven unit kinds), while a unit centred behind it
			# clears the wall; require a real covered band, not one texel.
			if overlaps < 100:
				view.free()
				return "%s occlusion probe at z%+.1f found only %d overlapping texels" % [label, side, overlaps]
		view.free()
	return ""

## A kill frees the unit view before the event drain: the freed view hands
## its presentation to CombatFx, and the kill's death effect topples a copy
## of its base pose with the same facing. Consumes (frees) `probe`.
func _painted_unit_corpse_error(probe: Node3D) -> String:
	var fx := get_node("Main/CombatFx")
	var before := int(fx.get("corpses_spawned"))
	var effects := int(fx.call("effect_count"))
	var position := probe.global_position
	var facing_left := bool(probe.call("facing_left"))
	var base_path := "res://assets/units/painted/%s.png" % str(probe.get_meta("unit_kind")).to_snake_case()
	var id := int(probe.get_meta("unit_id"))
	probe.free()
	fx.call("spawn_death", position, id)
	if int(fx.get("corpses_spawned")) != before + 1 or int(fx.call("effect_count")) != effects + 2:
		return "death effect did not topple the freed unit's corpse beside the burst"
	var corpse: Sprite3D = null
	for node in fx.find_children("*", "Sprite3D", true, false):
		corpse = node as Sprite3D
	if corpse == null or corpse.texture.resource_path != base_path or corpse.flip_h != facing_left:
		return "death corpse does not copy the unit's base pose and facing"
	return ""

func _verify_warning_presentation(main: Node3D) -> void:
	var warning_box := {"snapshot": {}}
	# This coroutine is deferred at journey boot, but the wave-1 warning
	# window (the last ~3 physics ticks of the 300 s preparation at the
	# 20x march) sits behind the whole Start phase and every pre-warning
	# leg. Those legs are wall-clock-bound, so on a slow renderer a
	# window-sized tick budget started at boot always expires first —
	# observed as repeated "waited 30s" failures on llvmpipe where the
	# budget died during Start, before the wave clock ever ran. Gate the
	# tight catch on the published wave clock instead: next_wave==1 with
	# seconds_remaining<=40 means wave 1's window opens within ~10
	# simulated seconds, which the unchanged 30 s catch budget below
	# covers at any sim speed this journey uses (>=1x here). The lead-in
	# budget only has to outlast the journey itself; the parent's own
	# bounded waits remain the real deadline, and a wave clock that never
	# approaches still fails loudly instead of hanging.
	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			return int(snapshot.get("next_wave", -1)) == 1 \
					and float(snapshot.get("seconds_remaining", 300.0)) <= 40.0,
			600.0, "wave clock never approached the first warning window"):
		_stage5_passed = false
		return
	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			if not snapshot.get("incoming_zones", []).is_empty() \
					and float(snapshot.get("seconds_remaining", 0.0)) >= 27.0:
				warning_box["snapshot"] = snapshot
				return true
			return false,
			30.0, "warning never reached the wave presentation smoke"):
		_stage5_passed = false
		return
	await get_tree().process_frame
	await get_tree().process_frame
	var warning: Dictionary = warning_box["snapshot"]
	var zones: Array = warning.get("incoming_zones", [])
	if int(warning.get("wave", -1)) != 0 or int(warning.get("next_wave", -1)) != 1 \
			or zones.size() != 1 or str(zones[0].get("name", "")) != "North":
		_stage5_fail("warning snapshot is not the first authored zone: %s" % [warning])
		return
	var live_error := _wave_medal_error(warning, "live North warning")
	if not live_error.is_empty():
		_stage5_fail(live_error)
		return
	# Live pings read before the synthetic probes: the parent holds a 5x
	# clock, and the probe/session frame waits must not age the warning past
	# the ping window (minimap.gd shows pings only at seconds_remaining >= 24).
	var minimap := main.get_node("HUD/Minimap") as Control
	var pings: PackedVector2Array = minimap.get("incoming_ping_points")
	if pings.size() != zones.size():
		_stage5_fail("minimap ping count differs from announced zones: pings=%s zones=%s" % [pings, zones])
		return
	for index in zones.size():
		var zone: Dictionary = zones[index]
		# The live fixture's announced anchor must reproduce the same
		# cardinal edge-midpoint convention _zone_anchor derives from the
		# map dims — agreeing with the snapshot alone would not catch an
		# authored anchor drifting off the edge midpoint.
		var expected := _zone_anchor(str(zone.get("name", "")))
		if expected.x < 0 \
				or int(zone.get("anchor_x", -1)) != expected.x \
				or int(zone.get("anchor_y", -1)) != expected.y:
			_stage5_fail("live %s zone anchor is not the map-derived edge midpoint: %s" % [
				str(zone.get("name", "")), zone])
			return
		var anchor := Vector2(float(zone.get("anchor_x", -1)), float(zone.get("anchor_y", -1)))
		if not pings[index].is_equal_approx(anchor):
			_stage5_fail("minimap ping did not use the fixture anchor: got=%s expected=%s" % [pings[index], anchor])
			return
	if int(warning.get("live_aliens", -1)) != 0 or int(minimap.get("enemy_marker_count")) != 0:
		_stage5_fail("public zone ping was conflated with individual enemy markers: snapshot=%s" % [warning])
		return
	# Live ping expiry, still inside the warning window and still read-only:
	# the border ping must age out while the authoritative HUD warning stays.
	if not await _wait_until(func():
			var snapshot: Dictionary = GrusBridge.wave_snapshot()
			return float(snapshot.get("seconds_remaining", 30.0)) < 24.0 \
					and not snapshot.get("incoming_zones", []).is_empty(),
			6.0, "wave border ping never expired inside its warning window"):
		_stage5_passed = false
		return
	await get_tree().process_frame
	await get_tree().process_frame
	var expired_pings: PackedVector2Array = minimap.get("incoming_ping_points")
	if not expired_pings.is_empty():
		_stage5_fail("short-lived border ping did not expire: %s" % [expired_pings])
		return
	var still_error := _wave_medal_error(GrusBridge.wave_snapshot(), "warning after the ping")
	if not still_error.is_empty():
		_stage5_fail(still_error)
		return
	# Real-render evidence of the live North warning while it is still the
	# authoritative display: after the first wave launches this snapshot is
	# stale, so the capture must happen here, before the gate.
	var warning_capture := await SmokeHelpers.capture_frame(get_tree(), "wave-warning")
	if not warning_capture.is_empty():
		_stage5_fail(warning_capture)
		return
	var launch_error := await _launched_roster_error(warning.get("next_roster", []))
	if not launch_error.is_empty():
		_stage5_fail(launch_error)
		return
	await get_tree().process_frame
	await get_tree().process_frame
	var next_error := _wave_medal_error(GrusBridge.wave_snapshot(), "after the launch")
	if not next_error.is_empty():
		_stage5_fail(next_error)
		return

	# Everything below mutates presentation state or injects a pointer event.
	# It may only run while the parent journey sits in its bridge-only defeat
	# wait — the stretch that polls session phase and never touches the HUD
	# or real input — or it can swallow a held gesture / cover a live click
	# exactly like a player input would. The parent waits for this coroutine
	# to park with the gate still CLOSED, freezes the sim, confirms the
	# session reads Paused, and only then opens `_defeat_wait_open`; it
	# resumes the defeat wait after `_stage5_probes_done` — a stable-phase
	# handshake, so the probes can never overlap Playing/Result or the
	# parent's Result asserts. No deadline: every parent await is bounded,
	# so the parent's own CI-sized journey is the budget — if the window
	# never opens the parent's empty-marker quit(1) reports first.
	_stage5_parked = true
	while not _defeat_wait_open:
		# Paused is a normal mid-journey state (the parent's real pause legs
		# and its probe-window freeze); only Start/Result mean the defeat
		# window can never open.
		var phase := str(GrusBridge.session_snapshot().get("phase", ""))
		if phase != "Playing" and phase != "Paused":
			_stage5_fail("the stage-5 probe window never opened: session left the match (%s)" % phase)
			return
		await get_tree().physics_frame

	# Presentation-only copied snapshots: wave 20's authored three-zone
	# rotation with all four kinds, its cleared state and a three-digit wave.
	# The controller's per-frame refresh is suspended so each probe survives
	# its frames. No command, sim state or gameplay data changes.
	var three_zone := _wave_warning_probe(warning, 19, 20, ["West", "North", "East"])
	three_zone["next_roster"] = [{"kind": "Swarmer", "count": 40}, {"kind": "Spitter", "count": 12},
		{"kind": "Brute", "count": 6}, {"kind": "Behemoth", "count": 1}]
	var probe_errors := PackedStringArray()
	var hud := main.get_node("HUD") as Node
	main.set_process(false)
	for probe in [["wave-20 three-zone warning", three_zone],
			["cleared warning", _wave_idle_probe(warning, 19, 20)],
			["three-digit wave", _wave_idle_probe(warning, 123, 124)]]:
		hud.call("refresh_wave", probe[1])
		await get_tree().process_frame
		await get_tree().process_frame
		var probe_error := _wave_medal_error(probe[1], probe[0])
		if not probe_error.is_empty():
			probe_errors.append(probe_error)
	# R1: the controller's frame order is `_refresh_session` then `_refresh_hud`
	# (so `show_phase` then `refresh_wave`). A frozen warning must not outlive
	# the Result hide-list, and the same order must restore it while
	# Playing/Paused and clear it after a restart-shaped surface.
	for order_case in [["Result", 1, false], ["Playing", -1, true], ["Paused", -1, true]]:
		var order_phase := str(order_case[0])
		var want_visible: bool = order_case[2]
		hud.call("show_phase", order_phase, int(order_case[1]))
		hud.call("refresh_wave", three_zone)
		await get_tree().process_frame
		await get_tree().process_frame
		if _wave.medal.is_visible_in_tree() != want_visible \
				or (_incoming_glow.get_node("North") as Control).is_visible_in_tree() != want_visible:
			probe_errors.append("%s after the session→wave order: warning visible=%s, want %s" % [
				order_phase, _wave.medal.is_visible_in_tree(), want_visible])
		if order_phase == "Playing":
			var hover_error := await _wave_hover_error()
			if not hover_error.is_empty():
				probe_errors.append(hover_error)
			# Opt-in evidence of the authored wave-20 three-zone medal; a
			# synthetic copied snapshot, never a real wave 20.
			var probe_capture := await SmokeHelpers.capture_frame(get_tree(),
				"wave-warning-three-zone-probe")
			if not probe_capture.is_empty():
				probe_errors.append(probe_capture)
	# Restart-shaped cleared surface through the same production order.
	var restart_shape := _wave_idle_probe(warning, 0, 1)
	hud.call("show_phase", "Playing", -1)
	hud.call("refresh_wave", restart_shape)
	await get_tree().process_frame
	await get_tree().process_frame
	var restart_error := _wave_medal_error(restart_shape, "restart-shaped surface")
	if not restart_error.is_empty():
		probe_errors.append(restart_error)
	# Give the parent its paused screen back; the next controller frame
	# refreshes the medal.
	hud.call("show_phase", "Paused", -1)
	main.set_process(true)
	await get_tree().process_frame
	if not probe_errors.is_empty():
		_stage5_fail(probe_errors[0])
		return
	if not _defeat_wait_open:
		_stage5_fail("the defeat window closed before the stage-5 probes finished")
		return
	# Handshake completion: every mutating probe has returned, so the parent
	# may unpause and let the core die without overlap.
	_stage5_probes_done = true
	_stage5_passed = true

func _success_marker() -> String:
	if not _stage5_passed:
		return ""
	return "GRUS_WAVE_SMOKE_OK start_pause_clock_frozen=true warning_hud=true snapshot_anchor_pings=true roster_launched=true fog_markers_gated=true role_probes=white_box journey=kill_crystal_defeat_restart"

func _stage5_fail(message: String) -> void:
	_stage5_passed = false
	_fail("wave presentation smoke: " + message)

func _has_property(object: Object, property_name: String) -> bool:
	for property in object.get_property_list():
		if str(property.get("name", "")) == property_name:
			return true
	return false
