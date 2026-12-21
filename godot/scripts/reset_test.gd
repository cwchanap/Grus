extends Node

const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")

func _visible_text(control: Control) -> String:
	if control is RichTextLabel:
		return (control as RichTextLabel).get_parsed_text()
	return str(control.get("text"))

func _rich_text_has_icon(control: Control, resource_path: String) -> bool:
	return control is RichTextLabel and (control as RichTextLabel).text.contains(resource_path)

func _ready() -> void:
	call_deferred("_run")

func _fail(message: String) -> void:
	push_error(message)
	get_tree().quit(1)

func _building_view(id: int) -> Node3D:
	return SmokeHelpers.building_view(get_tree(), id)

## The controller mints one ticket per dispatched placement click and keeps it
## until the bridge returns that request's result. The armed-reset probe needs
## exactly the Bunkhouse ticket it just queued.
func _pending_ticket_probe(main: Node3D) -> bool:
	var requests: Array = main.get("_pending_placement_requests")
	return requests.size() == 1 and str(requests[0].get("kind", "")) == "Bunkhouse"

## Normal gameplay must actually carry visibility state: a revision >= 1
## (initial refresh ran), a packed payload covering the live layout dims,
## the own Research Center
## cell (stable BuildingId 1) Visible and the far bulk of the map still
## Unexplored — the remote-cell probe the removed enemy-base check gave.
## Authored entry anchors stay pinned in the sim's visibility tests;
## fixture coordinates are never re-typed into test scripts. If the
## runtime ever lost its VisibilityMap, the absent-resource fallback
## would silently run full-information — these assertions make that a
## loud failure.
func _assert_runtime_visibility(where: String) -> bool:
	if not GrusBridge.has_method("visibility_revision") \
			or not GrusBridge.has_method("visibility_snapshot"):
		_fail("%s: visibility bridge methods are missing" % where)
		return false
	var own := _building_view(1)
	var wave: Dictionary = GrusBridge.wave_snapshot()
	if own == null or wave.is_empty() or not wave.has("incoming_zones"):
		_fail("%s: Research Center or wave snapshot missing for the fog cells" % where)
		return false
	var revision := int(GrusBridge.visibility_revision())
	if revision < 1:
		_fail("%s: runtime visibility state absent (revision %d) — runtime must not run full-info" % [where, revision])
		return false
	var dims := SmokeHelpers.map_dims()
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	if int(snap.get("revision", -1)) != revision \
			or int(snap.get("width", -1)) != dims.x or int(snap.get("height", -1)) != dims.y:
		_fail("%s: visibility snapshot metadata mismatch: %s" % [where, snap.keys()])
		return false
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if states.size() != dims.x * dims.y:
		_fail("%s: visibility snapshot payload is not the live %dx%d layout: %d" % [where, dims.x, dims.y, states.size()])
		return false
	var own_cell := SmokeHelpers.cell_of(own)
	var stride := int(snap.get("width", 0))
	if stride <= 0 or own_cell.x < 0 or own_cell.y < 0 \
			or own_cell.x >= stride or own_cell.y >= states.size() / stride \
			or states[own_cell.y * stride + own_cell.x] != 2:
		_fail("%s: own Research Center cell %s is not Visible" % [where, own_cell])
		return false
	# The starting ring's radius-10 band is Visible at Start — the live
	# North Gate (smallest-anchor-y Gate view) and its outward band edge —
	# while one cell beyond the band stays Unexplored, and the exterior
	# scout deposit (authored ResourceId 23) is still hidden: its view exists
	# but the fog must not show it.
	var gate_cell := Vector2i(-1, -1)
	for node in get_tree().get_nodes_in_group("building_views"):
		if str(node.get_meta("building_kind", "")) == "Gate":
			var anchor := SmokeHelpers.footprint_anchor(node as Node3D)
			if gate_cell.x < 0 or anchor.y < gate_cell.y:
				gate_cell = anchor
	if gate_cell.x < 0:
		_fail("%s: no live Gate view to probe the ring band" % where)
		return false
	var band_edge_outside := Vector2i(gate_cell.x, gate_cell.y - 10)
	var beyond_band := Vector2i(gate_cell.x, gate_cell.y - 11)
	if states[gate_cell.y * stride + gate_cell.x] != 2 \
			or states[band_edge_outside.y * stride + band_edge_outside.x] != 2 \
			or states[beyond_band.y * stride + beyond_band.x] != 0:
		_fail("%s: North Gate band at %s is not Visible-to-Unexplored at the radius-10 edge" % [where, gate_cell])
		return false
	var scout_view: Node3D = null
	for node in get_tree().get_nodes_in_group("resource_views"):
		if int(node.get_meta("resource_id", -1)) == 23:
			scout_view = node as Node3D
			break
	if scout_view == null or scout_view.visible:
		_fail("%s: exterior scout deposit 23 is not hidden at the fresh fixture" % where)
		return false
	# The explored walled city covers the middle of the map, but at least
	# two thirds of the map must still be Unexplored — an all-Visible
	# full-info payload cannot pass.
	var unexplored := 0
	for value in states:
		if value == 0:
			unexplored += 1
	if unexplored * 3 < states.size() * 2:
		_fail("%s: only %d of %d cells are Unexplored — fog is not hiding remote cells" % [where, unexplored, states.size()])
		return false
	# Before the warning window, zone anchors must not leak through the wave
	# snapshot; sim tests pin the authored anchors' walkability/reachability.
	if not wave.get("incoming_zones", []).is_empty():
		_fail("%s: wave snapshot exposed zones before the warning" % where)
		return false
	if int(wave.get("wave", -1)) != 0 or int(wave.get("live_aliens", -1)) != 0:
		_fail("%s: fresh setup is not pre-wave: %s" % [where, wave])
		return false

	# The discrete tile overlay must mirror the same states exactly —
	# compacted row-major instance transforms, visible only while non-empty
	# — and stay explicitly non-interpolated: setup/reset/reveal/hide
	# rebuilds all run in _process while the project enables physics
	# interpolation globally, so inherited interpolation would lerp
	# reassigned tile indices and warn on the outside-physics writes. All
	# three visibility consumers — fog, ruins and minimap — must have
	# consumed the live revision, each recording `_revision` only after
	# validating and applying the payload.
	var fog := get_node("Main/Battlefield/FogOfWar")
	var ruins := get_node("Main/Battlefield/Ruins")
	var minimap := get_node("Main/HUD/Minimap")
	var synced := false
	for _frame in range(30):
		var revision_now := int(GrusBridge.visibility_revision())
		snap = GrusBridge.visibility_snapshot()
		if int(snap.get("revision", -1)) == revision_now \
				and int(fog.get("_revision")) == revision_now \
				and int(ruins.get("_revision")) == revision_now \
				and int(minimap.get("_revision")) == revision_now:
			synced = true
			break
		await get_tree().process_frame
	if not synced:
		_fail("%s: visibility consumers never consumed the bridge revision" % where)
		return false
	# The buffer-layout contract lives in SmokeHelpers.fog_overlay_error —
	# shared with smoke_test's fog legs.
	var overlay_error := SmokeHelpers.fog_overlay_error(where, fog, snap)
	if not overlay_error.is_empty():
		_fail(overlay_error)
		return false
	return true

## The static `map_layout_snapshot` payload must be exactly the five ruled
## keys — width/height/resource_count as ints, research_center_x/y as
## floats — describing the live world: its dimensions equal the running
## visibility payload's, the packed fog covers width*height cells, the
## census equals the live resource views, and the Research Center center
## sits on the map midpoint. The payload is static fixture data, so the
## same assertions hold on setup and every reset; dimension literals are
## never re-typed — everything compares against live bridge state or the
## midpoint relationship that survives the Phase B flip.
func _assert_map_layout(where: String, live_resources: int) -> bool:
	if not GrusBridge.has_method("map_layout_snapshot"):
		_fail("%s: map layout bridge method is missing" % where)
		return false
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	if layout.size() != 5:
		_fail("%s: map layout payload is not five keys: %s" % [where, layout.keys()])
		return false
	for key in ["width", "height", "research_center_x", "research_center_y", "resource_count"]:
		if not layout.has(key):
			_fail("%s: map layout payload missing key %s: %s" % [where, key, layout.keys()])
			return false
	if typeof(layout["width"]) != TYPE_INT or typeof(layout["height"]) != TYPE_INT \
			or typeof(layout["resource_count"]) != TYPE_INT:
		_fail("%s: map layout dimensions/census are not ints: %s" % [where, layout])
		return false
	if typeof(layout["research_center_x"]) != TYPE_FLOAT \
			or typeof(layout["research_center_y"]) != TYPE_FLOAT:
		_fail("%s: map layout core center is not float: %s" % [where, layout])
		return false
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	if int(layout["width"]) != int(snap.get("width", -1)) \
			or int(layout["height"]) != int(snap.get("height", -1)):
		_fail("%s: map layout disagrees with live fog dimensions: %s vs %s" % [where, layout, snap])
		return false
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	var cells := int(layout["width"]) * int(layout["height"])
	if states.size() != cells:
		_fail("%s: fog pack does not cover the layout shape: %d cells vs %d" % [where, states.size(), cells])
		return false
	if int(layout["resource_count"]) != live_resources:
		_fail("%s: map layout census disagrees with live resources: %d vs %d" % [where, int(layout["resource_count"]), live_resources])
		return false
	# The authored 4x4 Research Center footprint centers on the map midpoint
	# — the static relationship that holds on any map size. Exact compare:
	# the serialized center is `width/2`/`height/2` bit-for-bit (both are
	# small dyadic values), and `!=` also rejects NaN where a tolerance
	# check would fail open.
	if float(layout["research_center_x"]) != float(layout["width"]) / 2.0 \
			or float(layout["research_center_y"]) != float(layout["height"]) / 2.0:
		_fail("%s: Research Center center is not the map midpoint: %s" % [where, layout])
		return false
	return true

func _run() -> void:
	# The reset journey now drives real build-menu clicks, so it needs the
	# same 1280x720 logical viewport every other real-input smoke uses.
	get_window().content_scale_size = Vector2i(1280, 720)
	get_window().size = Vector2i(1280, 720)
	await get_tree().process_frame
	var units: Array[Node] = []
	var buildings: Array[Node] = []
	var resources: Array[Node] = []
	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 10.0):
		units = get_tree().get_nodes_in_group("unit_views")
		buildings = get_tree().get_nodes_in_group("building_views")
		resources = get_tree().get_nodes_in_group("resource_views")
		_fail("skirmish startup expected 4 units, %d buildings, %d resources settled; found %d/%d/%d" % [SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count(), units.size(), buildings.size(), resources.size()])
		return
	units = get_tree().get_nodes_in_group("unit_views")
	buildings = get_tree().get_nodes_in_group("building_views")
	resources = get_tree().get_nodes_in_group("resource_views")
	var fresh_error := SmokeHelpers.fresh_start_error(get_tree())
	if not fresh_error.is_empty():
		_fail("skirmish startup: %s" % fresh_error)
		return
	if not GrusBridge.has_method("reset_fixture"):
		_fail("fixture reset bridge is missing")
		return
	var seeded_error := SmokeHelpers.building_model_error(_building_view(1), "ResearchCenter", true)
	if not seeded_error.is_empty():
		_fail("seeded Research Center does not render its painted sprite: %s" % seeded_error)
		return
	var seeded_art_error := SmokeHelpers.view_art_error(_building_view(1))
	if not seeded_art_error.is_empty():
		_fail("seeded Research Center fails the catalogue geometry contract: %s" % seeded_art_error)
		return
	if not await _assert_runtime_visibility("setup"):
		return
	if not _assert_map_layout("setup", resources.size()):
		return
	var wave_error := SmokeHelpers.no_launched_wave_error("reset smoke before reset")
	if not wave_error.is_empty():
		_fail(wave_error)
		return
	# HPA-1349: a bridge-originated Start followed by a bridge reset from an
	# armed placement must clear the placement/ghost and land the build menu on
	# root — not only the controller's own Restart path.
	if not GrusBridge.start_match():
		_fail("bridge Start before the armed-reset probe was rejected")
		return
	var main := get_node("Main") as Node3D
	var playing := false
	for _frame in range(120):
		await get_tree().process_frame
		if str(GrusBridge.session_snapshot().get("phase", "")) == "Playing" \
				and str(main.get("_session_phase")) == "Playing":
			playing = true
			break
	if not playing:
		_fail("bridge Start never reached Playing for the armed-reset probe")
		return
	# Advance the live visibility revision before the armed-reset probe and
	# the reset below: a reseeded VisibilityMap restarts at revision 1, so
	# if the consumers' last consumed revision already equals the post-reset
	# live one the restart check would pass without anyone consuming the
	# reset snapshot. One accepted Move churns the visible set — crossing
	# a cell boundary bumps the change-driven revision — and waiting for
	# every consumer to consume it leaves them holding a revision the
	# reset's reseed cannot reproduce.
	var fog_unit: Node3D = null
	for unit_node in get_tree().get_nodes_in_group("unit_views"):
		if int(unit_node.get_meta("unit_id", -1)) == 4:
			fog_unit = unit_node as Node3D
			break
	if fog_unit == null:
		_fail("no worker view for the pre-reset fog advance")
		return
	var fog_baseline := int(GrusBridge.visibility_revision())
	if not GrusBridge.move_units(PackedInt32Array([4]),
			Vector2(fog_unit.global_position.x + 2.5, fog_unit.global_position.z)):
		_fail("pre-reset fog advance move was not queued")
		return
	var fog_advanced := false
	for _frame in range(600):
		await get_tree().physics_frame
		var revision_now := int(GrusBridge.visibility_revision())
		if revision_now > fog_baseline \
				and int(get_node("Main/Battlefield/FogOfWar").get("_revision")) == revision_now \
				and int(get_node("Main/Battlefield/Ruins").get("_revision")) == revision_now \
				and int(get_node("Main/HUD/Minimap").get("_revision")) == revision_now:
			fog_advanced = true
			break
	if not fog_advanced:
		_fail("pre-reset fog advance never reached a consumer-synced revision past %d" % fog_baseline)
		return
	var bunkhouse := get_node("Main/HUD/CommandPanel/BuildGrid/BunkhouseButton") as Button
	var menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), bunkhouse)
	if not menu_error.is_empty():
		_fail(menu_error)
		return
	SmokeHelpers.push_mouse_click(get_tree(), bunkhouse.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await get_tree().process_frame
	var camera := get_node("Main/Camera3D") as Camera3D
	var anchor := SmokeHelpers.ring_anchor("Bunkhouse", _building_view(1), camera, get_node("Main/HUD"))
	if anchor.x < 0:
		_fail("no valid visible Bunkhouse cell outside the HUD for the armed-reset probe")
		return
	var hover := InputEventMouseMotion.new()
	hover.position = camera.unproject_position(Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25))
	get_tree().root.push_input(hover)
	await get_tree().process_frame
	await get_tree().process_frame
	var preview := get_node("Main/PlacementPreview/Footprint") as MeshInstance3D
	var armed_generation := int(main.get("_placement_generation"))
	if str(main.get("_placement_kind")) != "Bunkhouse" \
			or str(main.get("_menu")) != "city" \
			or preview == null or not preview.visible:
		_fail("could not arm a Bunkhouse placement for the bridge reset: placement=%s menu=%s ghost=%s" % [
			str(main.get("_placement_kind")), str(main.get("_menu")),
			str(preview != null and preview.visible)])
		return
	# Queue the placement and reset before the next fixed step applies it: the
	# bridge reset must also drop the in-flight request ticket, not just the
	# ghost and menu. No frame may run between these calls; the synchronous
	# start hides the Start phase edge the controller otherwise uses.
	SmokeHelpers.push_mouse_click(get_tree(),
		camera.unproject_position(Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25)),
		MOUSE_BUTTON_LEFT)
	if not _pending_ticket_probe(main):
		_fail("the armed-reset probe did not queue a placement request ticket")
		return
	wave_error = SmokeHelpers.no_launched_wave_error("reset smoke immediately before reset")
	if not wave_error.is_empty():
		_fail(wave_error)
		return
	if not GrusBridge.reset_fixture():
		_fail("fixture reset bridge rejected reset")
		return
	if not GrusBridge.start_match():
		_fail("synchronous post-reset Start was rejected")
		return

	var unique_ids: Dictionary = {}
	var building_ids: Dictionary = {}
	var resource_ids: Dictionary = {}
	for _frame in range(160):
		await get_tree().physics_frame
		await get_tree().process_frame
		units = get_tree().get_nodes_in_group("unit_views")
		buildings = get_tree().get_nodes_in_group("building_views")
		resources = get_tree().get_nodes_in_group("resource_views")
		unique_ids.clear()
		building_ids.clear()
		resource_ids.clear()
		for unit in units:
			var id := int(unit.get_meta("unit_id", -1))
			if id > 0:
				unique_ids[id] = true
		for building in buildings:
			var id := int(building.get_meta("building_id", -1))
			if id > 0:
				building_ids[id] = true
		for resource in resources:
			var id := int(resource.get_meta("resource_id", -1))
			if id > 0:
				resource_ids[id] = true
		if units.size() == 4 and unique_ids.size() == 4 \
				and buildings.size() == SmokeHelpers.survival_building_count() \
				and building_ids.size() == SmokeHelpers.survival_building_count() \
				and resources.size() == SmokeHelpers.resource_count() \
				and resource_ids.size() == SmokeHelpers.resource_count():
			break

	if units.size() != 4 or unique_ids.size() != 4:
		_fail("fixture reset left duplicate/stale unit views: nodes=%d unique_ids=%d" % [units.size(), unique_ids.size()])
		return
	if buildings.size() != SmokeHelpers.survival_building_count() \
			or building_ids.size() != SmokeHelpers.survival_building_count():
		_fail("fixture reset expected %d unique building views: nodes=%d unique_ids=%d" % [SmokeHelpers.survival_building_count(), buildings.size(), building_ids.size()])
		return
	if resources.size() != SmokeHelpers.resource_count() \
			or resource_ids.size() != SmokeHelpers.resource_count():
		_fail("fixture reset expected %d unique resource views: nodes=%d unique_ids=%d" % [SmokeHelpers.resource_count(), resources.size(), resource_ids.size()])
		return
	for _frame in range(60):
		if str(main.get("_menu")) == "root" \
				and str(main.get("_placement_kind")) == "" \
				and not preview.visible:
			break
		await get_tree().process_frame
	var focus_owner := get_viewport().gui_get_focus_owner()
	if str(main.get("_menu")) != "root" \
			or str(main.get("_placement_kind")) != "" \
			or preview.visible \
			or int(main.get("_placement_generation")) <= armed_generation \
			or not (main.get("_pending_placement_requests") as Array).is_empty() \
			or (get_node("Main/HUD/CommandPanel/BuildGrid") as Control).is_visible_in_tree() \
			or (get_node("Main/HUD/CommandPanel/BackButton") as Control).is_visible_in_tree() \
			or not (get_node("Main/HUD/CommandPanel/RootRow") as Control).is_visible_in_tree() \
			or focus_owner == get_node("Main/HUD/CommandPanel/RootRow/CityButton") \
			or focus_owner == get_node("Main/HUD/CommandPanel/RootRow/DefenseButton"):
		_fail("bridge reset did not clear the armed placement/ghost and restore the unfocused root build menu: menu=%s placement=%s ghost=%s generation=%d->%d pending=%s focus=%s" % [
			str(main.get("_menu")), str(main.get("_placement_kind")), str(preview.visible),
			armed_generation, int(main.get("_placement_generation")),
			str(main.get("_pending_placement_requests")), str(focus_owner)])
		return
	for id in range(1, 5):
		if not unique_ids.has(id):
			_fail("fixture reset lost stable UnitId %d" % id)
			return
	for id in range(1, SmokeHelpers.survival_building_count() + 1):
		if not building_ids.has(id):
			_fail("fixture reset lost stable BuildingId %d" % id)
			return
	for id in range(1, SmokeHelpers.resource_count() + 1):
		if not resource_ids.has(id):
			_fail("fixture reset lost stable ResourceId %d" % id)
			return
	var research_centers := 0
	for building in buildings:
		var kind := str(building.get_meta("building_kind", ""))
		if kind == "ResearchCenter":
			research_centers += 1
			if int(building.get_meta("building_id", -1)) != 1:
				_fail("Research Center view %d does not carry stable BuildingId 1" % int(building.get_meta("building_id", -1)))
				return
		elif kind != "Wall" and kind != "Gate":
			_fail("building view %d has unexpected kind %s after reset" % [int(building.get_meta("building_id", -1)), kind])
			return
	if research_centers != 1:
		_fail("fixture reset expected exactly one Research Center view, found %d" % research_centers)
		return
	# Restart must restyle a fresh view from scratch: the reseeded Research
	# Center carries its painted sprite — never a stale construction site
	# or a model orphaned from the pre-reset view.
	var restarted_model: Node3D = null
	for _frame in range(30):
		var restarted_view := _building_view(1)
		if restarted_view != null:
			restarted_model = restarted_view.get_node_or_null("Model") as Node3D
		if restarted_model != null \
				and SmokeHelpers.building_model_error(restarted_view, "ResearchCenter", true).is_empty():
			break
		await get_tree().process_frame
	if restarted_model == null:
		_fail("restarted Research Center does not render its painted sprite: no model")
		return
	var restarted_sprite_error := SmokeHelpers.building_model_error(_building_view(1), "ResearchCenter", true)
	if not restarted_sprite_error.is_empty():
		_fail("restarted Research Center does not render its painted sprite: %s" % restarted_sprite_error)
		return
	var restarted_error := SmokeHelpers.view_art_error(_building_view(1))
	if not restarted_error.is_empty():
		_fail("restarted Research Center fails the catalogue geometry contract: %s" % restarted_error)
		return
	# Post-reset fog rides the settled view tree: the fresh fixture must
	# boot the same live-layout visibility payload as the first setup.
	if not await _assert_runtime_visibility("restart"):
		return
	if not _assert_map_layout("restart", resources.size()):
		return

	# The regression probe deliberately hid the Start edge with a synchronous
	# reset+start. Reset once more without that start so the normal
	# reset-to-Start contract below is still exercised.
	if not GrusBridge.reset_fixture():
		_fail("fixture reset bridge rejected the post-probe reset")
		return
	# Let one fixed tick republish heat/visibility after this reseed before
	# the remaining post-reset assertions.
	await get_tree().physics_frame
	await get_tree().process_frame

	# A normal-skirmish reset returns the session to Start.
	if not GrusBridge.has_method("session_snapshot"):
		_fail("session snapshot bridge is missing")
		return
	var session: Dictionary = GrusBridge.session_snapshot()
	if str(session.get("phase", "")) != "Start":
		_fail("reset did not return the session to Start: %s" % [session])
		return

	if not await SmokeHelpers.fixture_views_settled(get_tree(), 600, 10.0):
		_fail("post-probe reset views never settled")
		return
	fresh_error = SmokeHelpers.fresh_start_error(get_tree())
	if not fresh_error.is_empty():
		_fail("reset to Start: %s" % fresh_error)
		return
	var economy: Dictionary = GrusBridge.economy_snapshot()
	if int(economy.get("food", -1)) != 200 or int(economy.get("scrap", -1)) != 300 or int(economy.get("coal", -1)) != 150 or int(economy.get("crystals", -1)) != 0:
		_fail("Team 1 stockpile after reset is not 200/300/150/0: %s" % [economy])
		return
	if int(economy.get("population_used", -1)) != 4 or int(economy.get("population_cap", -1)) != 10:
		_fail("Team 1 population after reset is not 4/10: %s" % [economy])
		return
	# HPA-181: a fresh fixture reports the warm Research Center heat baseline
	# — 15 supply / 10 demand at full efficiency — on the snapshot and the
	# HUD's third line; the reset-seeded HeatState replaces any burn state.
	# The label is polled: the reset's synchronous reseed leaves one frame
	# whose _process write still shows the default 0/0 HeatState.
	if int(economy.get("heat_supply", -1)) != 15 or int(economy.get("heat_demand", -1)) != 10 \
			or absf(float(economy.get("surface_efficiency", 0.0)) - 1.0) > 0.0001:
		_fail("heat baseline after reset is not 15 supply / 10 demand at 100 percent: %s" % [economy])
		return
	var heat_label_text := ""
	for _frame in range(30):
		var economy_label := get_node("Main/HUD/EconomyPanel/EconomyLabel") as Control
		heat_label_text = _visible_text(economy_label)
		if heat_label_text.contains("15 / 10 · surface 100%"):
			break
		await get_tree().process_frame
	if not heat_label_text.contains("15 / 10 · surface 100%"):
		_fail("reset smoke HUD does not show the warm heat baseline: \"%s\"" % heat_label_text)
		return
	var reset_economy_label := get_node("Main/HUD/EconomyPanel/EconomyLabel") as Control
	for icon_name in ["food", "scrap", "coal", "crystals", "heat"]:
		if not _rich_text_has_icon(reset_economy_label, "res://assets/ui/icons/resources/%s.png" % icon_name):
			_fail("reset HUD is missing resource icon %s" % icon_name)
			return
	var reset_heat_bar := get_node_or_null("Main/HUD/EconomyPanel/HeatBar") as ProgressBar
	var reset_cold_chip := get_node_or_null("Main/HUD/EconomyPanel/ColdChip") as Control
	if reset_heat_bar == null or reset_cold_chip == null:
		_fail("reset HUD is missing the heat bar/cold chip")
		return
	if reset_heat_bar.visible or reset_cold_chip.visible:
		_fail("reset HUD shows the cold bar/chip at full efficiency")
		return
	if _rich_text_has_icon(reset_economy_label, "res://assets/ui/icons/status/surface_cold.png"):
		_fail("reset HUD shows an incorrect cold warning at 100% efficiency")
		return
	wave_error = SmokeHelpers.no_launched_wave_error("reset smoke")
	if not wave_error.is_empty():
		_fail(wave_error)
		return

	var marker_dims := SmokeHelpers.map_dims()
	print("GRUS_RESET_SMOKE_OK units=4 buildings=%d resources=%d stockpile=200/300/150/0 population=4/10 fog=%dx%d pre_wave=true heat=15/10/100%%" % [
		SmokeHelpers.survival_building_count(), SmokeHelpers.resource_count(), marker_dims.x, marker_dims.y])
	get_tree().quit(0)
