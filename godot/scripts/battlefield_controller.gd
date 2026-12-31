extends Node3D

const HudHelpers := preload("res://scripts/hud_helpers.gd")
## The cue tables live on the CombatFx script; the controller routes events
## through them without instantiating anything.
const CombatFx := preload("res://scripts/combat_fx.gd")
## Static access to building_view.gd's shared sprite alpha cache and
## art-geometry predicate — the one cache used by both health-bar seating
## and camera-ray silhouette picking.
const BuildingView := preload("res://scripts/building_view.gd")
const StoryIntro := preload("res://scripts/story_intro.gd")
const I18n := preload("res://scripts/i18n.gd")

const CLICK_RADIUS := 20.0
const DRAG_THRESHOLD := 6.0
const MIN_CAMERA_SIZE := 18.0
const MAX_CAMERA_SIZE := 117.0
const ZOOM_STEP := 9.0
## Arrow keys or WASD pan at this many camera heights per second, so the
## apparent speed stays constant at every zoom level; same-axis aliases do
## not add speed and opposing keys cancel. Q (attack-move) and E (stop) are
## unit orders read in the same physical key space, so WASD itself carries
## none and non-QWERTY layouts cannot overlap the two bindings.
const PAN_SPEED := 0.9
const EDGE_PAN_MARGIN := 3.0
const RC_ALERT_SECONDS := 5.0
## One Coal fuels a furnace for only two seconds; a shorter warm pulse is
## fuel flicker, not a recovered surface.
const FREEZE_REARM_SECONDS := 5.0
## Normalized (u, v) muzzle coordinates on painted combat-tower sprites
## (top-down texture space, matching BuildingView.sprite_local_from_pixel).
const PAINTED_MUZZLE_UV := {
	"GunTurret": Vector2(0.40, 0.50),
	"FlameTower": Vector2(0.68, 0.44),
	"CrystalLance": Vector2(0.50, 0.14),
}

@onready var camera: Camera3D = $Camera3D
## Rendering lives on the HUD CanvasLayer's own script; it holds no gameplay
## state, so the controller stays the single owner of every snapshot read.
@onready var _hud = $HUD
@onready var _build_tray = $HUD/CityHud/BuildTray
@onready var analyze_button: Button = _hud.top_bar.research.analyze_button
@onready var idle_button: Button = _hud.bottom_bar.idle_button
@onready var _preview_root: Node3D = $PlacementPreview
@onready var _preview_box: MeshInstance3D = $PlacementPreview/Footprint
@onready var _preview_body: Node3D = $PlacementPreview/Body
@onready var _preview_sprite: Sprite3D = $PlacementPreview/Body/Sprite
@onready var _preview_ring: MeshInstance3D = $PlacementPreview/Body/RangeRing
@onready var _fx: Node3D = $CombatFx
@onready var pause_button: Button = _hud.top_bar.pause_button
@onready var underground_button = _hud.bottom_bar.underground_button
## The full-screen underground keeps the armed room itself; Tab/Esc, the
## Playing gate and the commands stay here.
@onready var _underground = $HUD/Underground
## The HPA-1208 story intro overlay; this controller decides when it plays
## and keeps the wind loop under it.
@onready var _intro: StoryIntro = $HUD/StoryIntro

var selected_ids: Array[int] = []
var selected_building_id := -1
## The alien shown in the bottom bar: looked at only, never ordered.
var selected_enemy_id := -1
var _control_groups: Dictionary = {}
var _feedback_revision := -1
## Cached authored map shape from the static layout snapshot — the center-ray
## clamp's outer ground bounds, read once at ready like every scene consumer.
var _map_width := 0.0
var _map_height := 0.0
var _left_press_position := Vector2.ZERO
var _left_pressed := false
## The last single left press was on a button that hides or replaces another.
var _menu_pressed := false
## Controller-local right-button gesture: acquired on a world press,
## motion-observed in _input, dispatched or discarded on release. Injected
## (pushed) input never updates the Input singleton, so recognition polls
## no global button state.
var _right_pressed := false
var _right_press_position := Vector2.ZERO
var _right_drag_latched := false
## Spatial picks resolved when the press lands; the release reuses them so a
## camera pan or zoom during the held click cannot retarget it. Empty in
## Paused, where gameplay dispatch cannot use them.
var _right_press_scan := {}
## Set by every actual _pan_camera movement; _process folds it into the
## placement ghost refresh and clears it.
var _camera_drag_moved := false
var _scrolled_last_frame := false
var _placement_kind := ""
## Where the ghost stands on screen, and the tick it was last checked in.
var _ghost_at := Vector2.ZERO
var _ghost_tick := -1
var _placement_generation := 0
var _pending_placement_requests: Array[Dictionary] = []
## This generation's click-time refusal; the ghost shows why, so no toast.
var _last_placement_refusal := {}
## Latest completed placement ticket verdict ({id, generation, kind, accepted,
## feedback}), for observers after _consume_placement_results.
var _last_placement_verdict := {}
## Price of the last thing pressed, so a refusal can show what is missing.
var _pressed_cost: Dictionary = {}
## Revision read when the latest Reinforce queued; it changes after that queue drains.
var _reinforce_queued_revision := -1
var _idle_cursor := 0
var _session_phase := ""
var _session_winner := -2
## Wave number cached from the HUD snapshot read each frame for the music
## target (set_music runs beside the wind reconcile after the HUD refresh).
var _wave_number := 0
## Snapshot-derived rising edges for the wave horn and the freeze warning;
## the cold latch re-arms only after sustained warmth so fuel flicker cannot
## flap the alarm.
var _was_warning: bool = false
var _was_cold: bool = false
var _freeze_warm_seconds := 0.0
var _research_center_view: Node3D = null
## Real-time end of the "under attack" window after the Research Center is hit.
var _rc_alert_until_msec := 0
const QUIT_FALLBACK_SECONDS := 1.0

var _unit_kinds: Dictionary = {}
var _previous_unit_kinds: Dictionary = {}
var _building_kinds: Dictionary = {}
var _unit_views: Dictionary = {}
var _building_views: Dictionary = {}
var _friendly_unit_views: Array[Node3D] = []
var _views_indexed := false
## Signature of live Wall/Gate view nodes (count plus summed instance id):
## changes when views appear, disappear or are replaced by a restart, so
## shapes are recomputed once per structure topology change.
var _structure_signature := ""
## One controller-owned modal order: "", "attack_move", "gather", "rally".
## Build placement stays a separate `_placement_kind` because it has
## its own preview/queued-placement lifecycle.
var _armed_order := ""
## Producer building kinds come from the Rust catalogue via
## catalogue_snapshot — GDScript hardcodes no gameplay data.
var _producer_kinds: Array[String] = []
var _units: Dictionary = {}
var _buildings: Dictionary = {}
var _rooms: Dictionary = {}
var _analyze_cost: Dictionary = {}
## Catalogue combat range and footprint rows keyed by building kind; kinds
## without `range` have no entry and no ghost range ring.
var _building_ranges: Dictionary = {}
## The kind currently configured on the placement ghost's sprite and ring.
var _ghost_kind := ""
## The selected building's snapshot, fetched once per frame by _refresh_hud
## and shared with _selected_producer_kind; a mid-frame selection change
## refetches once so clicks never read the previous building.
var _selected_building_snap: Dictionary = {}
var _selected_building_snap_id := -1
## Tick/phase markers behind the per-tick refresh gate: the snapshot can
## only change inside a fixed tick, and the lock line only on a phase
## change, so anything fresher is a wasted rebuild.
var _ug_last_tick := -1
var _ug_last_phase := ""
## One-way flag for the single quit path; it also freezes session refreshes so
## no cue or the ambience restarts during the audio drain.
var _shutting_down := false
var _quit_finished := false
var _previous_auto_accept_quit := true
## HPA-1208: START plays the story intro first, and the match begins when it
## closes. On only in the launched game: smoke and benchmark scenes instance
## main.tscn under their own root and the BEVY_E2E boot path stays
## deterministic (any value of the variable counts), so START begins the match
## at once there. A smoke that tests the intro turns it on itself.
var intro_on_start := false
## START was pressed and the intro is playing; the match begins when it closes.
var _start_after_intro := false

func _ready() -> void:
	# Quit must go through request_quit so the audio drain runs; the OS close
	# request is handled below instead of SceneTree's implicit quit.
	var tree := get_tree()
	_previous_auto_accept_quit = tree.auto_accept_quit
	tree.auto_accept_quit = false
	# main.tscn stores the camera as a core-relative offset so the Phase B
	# core move never edits the scene; resolve it once against the authored
	# core center. A reset reseeds the same fixture in place — the offset
	# must never be applied twice, and there is no restart recentering.
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	_map_width = float(layout.get("width", 0))
	_map_height = float(layout.get("height", 0))
	assert(_map_width > 0.0 and _map_height > 0.0,
		"map_layout_snapshot must carry positive dimensions")
	camera.position.x += float(layout.get("research_center_x", 0.0))
	camera.position.z += float(layout.get("research_center_y", 0.0))
	camera.reset_physics_interpolation()
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	_units = catalogue.get("units", {})
	_buildings = catalogue.get("buildings", {})
	_rooms = (catalogue.get("underground", {}) as Dictionary).get("rooms", {})
	_analyze_cost = (catalogue.get("research", {}) as Dictionary).get("analyze_cost", {})
	_producer_kinds = HudHelpers.producer_kinds(_units)
	for kind in _buildings:
		var entry: Dictionary = _buildings[kind]
		if entry.has("range"):
			_building_ranges[kind] = {
				"range": float(entry.get("range", 0.0)),
				"width": float(entry.get("width", 1.0)),
				"height": float(entry.get("height", 1.0)),
			}
	# Smokes, benchmark and e2e instance this scene and stay in English; only
	# the launched game picks a language (and plays the intro after START).
	var launched_game := tree.current_scene == self and not OS.has_environment("BEVY_E2E")
	I18n.apply_startup_locale(launched_game)
	_feedback_revision = int(GrusBridge.command_feedback_revision())
	_underground.setup(catalogue)
	_underground.room_requested.connect(_on_room_requested)
	_underground.excavate_requested.connect(_on_excavate_requested)
	_underground.city_requested.connect(_close_underground)
	_build_tray.build_pressed.connect(_on_build_pressed)
	_build_tray.train_pressed.connect(_on_train_pressed)
	_build_tray.reinforce_pressed.connect(_on_reinforce_requested)
	# The armed card leaves the screen with its tab, so it is put down.
	_build_tray.tab_pressed.connect(_cancel_placement)
	_hud.bottom_bar.selection.order_pressed.connect(_on_order_pressed)
	$HUD/Minimap.recentred.connect(_close_underground)
	analyze_button.pressed.connect(_on_analyze_pressed)
	idle_button.pressed.connect(_on_idle_pressed)
	var session = _hud.session
	session.start_requested.connect(_on_start_pressed)
	session.story_requested.connect(_on_story_pressed)
	session.resume_requested.connect(_on_resume_pressed)
	session.restart_requested.connect(_on_restart_pressed)
	session.quit_requested.connect(_on_quit_pressed)
	pause_button.pressed.connect(_on_pause_pressed)
	underground_button.pressed.connect(_toggle_underground)
	_intro.closed.connect(_on_intro_closed)
	intro_on_start = launched_game

func _exit_tree() -> void:
	var tree := get_tree()
	if tree != null:
		tree.auto_accept_quit = _previous_auto_accept_quit

func _process(delta: float) -> void:
	var revision := int(GrusBridge.command_feedback_revision())
	# The revision goes first: reading the feedback builds the whole sentence.
	if revision != _feedback_revision and GrusBridge.command_feedback() == "Ready":
		_feedback_revision = revision
		_clear_reset_state()
	var scrolled := _scroll_camera(delta) or _camera_drag_moved
	_camera_drag_moved = false
	_index_views()
	if _fx != null:
		_fx.listener_focus = _camera_focus()
		_fx.listener_radius = _listener_radius()
	var placement_feedback_handled := _consume_placement_results()
	if revision != _feedback_revision:
		_feedback_revision = revision
		if not placement_feedback_handled:
			_show_feedback()
	_refresh_session()
	_previous_unit_kinds = _unit_kinds
	_reconcile_selection()
	# The HUD refresh reads this frame's economy first — the underground
	# screen and the tray see this frame's figures — and the tick snapshots
	# then install the reinforcement price and re-run the tray's
	# affordability, so a bought step's disc, chip and arrow never show the
	# previous price for a frame.
	_refresh_hud(delta)
	_refresh_tick_snapshots()
	_refresh_ghost(scrolled)
	# Reconcile the wind and music every frame so a direct reset+start without
	# a visible phase edge still restarts them.
	if not _shutting_down:
		var phase := _wind_phase()
		_fx.set_wind_phase(phase)
		_fx.set_music(phase, _wave_number)

## The ghost follows the pointer's ground point, which moves with the camera
## even when the pointer is still. The camera's projection only catches up on
## the frame after it moves, so it follows once more after the last scrolling
## frame. A still ghost is checked again every tick: a new building, a unit
## walking under it or spent stock can turn a good spot bad.
func _refresh_ghost(scrolled: bool) -> void:
	var follow := scrolled or _scrolled_last_frame
	_scrolled_last_frame = scrolled
	if _placement_kind == "":
		return
	if follow:
		_update_placement_preview(get_viewport().get_mouse_position())
	elif int(GrusBridge.sim_tick()) != _ghost_tick:
		_update_placement_preview(_ghost_at)

## Spec §6 neighbour rule for Wall/Gate shapes. `cells` maps every live
## Wall/Gate cell (sites included) to its kind: a Wall with only E/W
## neighbours is horizontal, only N/S is vertical, and anything else —
## corner, T-junction, cross or lone wall — is corner. A Gate with only
## N/S neighbours is vertical; otherwise horizontal.
static func wall_shape_for(kind: String, cell: Vector2i, cells: Dictionary) -> String:
	var has_ew := cells.has(cell + Vector2i.LEFT) or cells.has(cell + Vector2i.RIGHT)
	var has_ns := cells.has(cell + Vector2i.UP) or cells.has(cell + Vector2i.DOWN)
	if kind == "Gate":
		return "vertical" if has_ns and not has_ew else "horizontal"
	if has_ew and not has_ns:
		return "horizontal"
	if has_ns and not has_ew:
		return "vertical"
	return "corner"

func _index_views() -> void:
	var unit_kinds := {}
	var unit_views := {}
	var friendly_units: Array[Node3D] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		var id := int(node.get_meta("unit_id", -1))
		unit_kinds[id] = str(node.get_meta("unit_kind", ""))
		var view := node as Node3D
		if view != null:
			unit_views[id] = view
			if int(view.get_meta("team_id", -1)) == 1:
				friendly_units.append(view)
	var building_kinds := {}
	var building_views := {}
	var structure_views: Array[Node3D] = []
	var structure_cells := {}
	var structure_position_parts: Array[String] = []
	for node in get_tree().get_nodes_in_group("building_views"):
		var id := int(node.get_meta("building_id", -1))
		var kind := str(node.get_meta("building_kind", ""))
		building_kinds[id] = kind
		var view := node as Node3D
		if view != null:
			building_views[id] = view
			if id > 0 and (kind == "Wall" or kind == "Gate"):
				structure_views.append(view)
				var structure_cell := Vector2i(floori(view.global_position.x), floori(view.global_position.z))
				structure_cells[structure_cell] = kind
				structure_position_parts.append("%d,%d,%s" % [structure_cell.x, structure_cell.y, kind])
	_unit_kinds = unit_kinds
	_unit_views = unit_views
	_friendly_unit_views = friendly_units
	_building_kinds = building_kinds
	_building_views = building_views
	_views_indexed = true
	var id_sum := 0
	for view in structure_views:
		id_sum += view.get_instance_id()
	var signature := "%d:%d:%s" % [structure_views.size(), id_sum, ";".join(structure_position_parts)]
	if signature != _structure_signature:
		_structure_signature = signature
		for view in structure_views:
			var kind := str(view.get_meta("building_kind", ""))
			var cell := Vector2i(floori(view.global_position.x), floori(view.global_position.z))
			view.call("set_wall_shape", wall_shape_for(kind, cell, structure_cells))

func _consume_placement_results() -> bool:
	var unresolved: Array[Dictionary] = []
	var handled_feedback := false
	for request in _pending_placement_requests:
		var result: Dictionary = GrusBridge.take_placement_command_result(int(request.get("id", -1)))
		if not bool(result.get("complete", false)):
			unresolved.append(request)
			continue
		var request_id := int(request.get("id", -1))
		var request_generation := int(request.get("generation", -1))
		var request_kind := str(request.get("kind", ""))
		var accepted := bool(result.get("accepted", false))
		var feedback := str(result.get("feedback", "Placement rejected"))
		_last_placement_verdict = {
			"id": request_id,
			"generation": request_generation,
			"kind": request_kind,
			"accepted": accepted,
			"feedback": feedback,
		}
		if request_generation != _placement_generation \
				or request_kind != _placement_kind:
			# A dropped result must mask only its own echo: the shared channel
			# keeps the last command's text per tick, so identical text is this
			# stale acceptance while a different text is unrelated feedback
			# (a move/route rejection) that still applies.
			if feedback == str(GrusBridge.command_feedback()):
				handled_feedback = true
			continue
		handled_feedback = true
		if not accepted:
			var message: Array = result.get("message", [])
			var code := int(GrusBridge.last_reject_code()) \
					if feedback == str(GrusBridge.command_feedback()) else -1
			if message.is_empty():
				_hud.refuse_text("Can't build there")
			else:
				_refuse(message, code, _buildings.get(request_kind, {}))
			continue
		_hud.clear_refusal()
		if _placement_kind != "Wall" and _placement_kind != "Gate":
			_cancel_placement()
	_pending_placement_requests = unresolved
	return handled_feedback

## Reads the session once per frame: drives the overlay and drains
## current-tick combat events while Playing — plus once on the first Result
## frame, whose buffer still holds the settle tick's killing blow (strike
## records the hit and resolves the match in the same fixed tick). Paused
## leftovers stay unreadable: those stale events must never replay as fresh
## effects.
func _refresh_session() -> void:
	if _shutting_down:
		return
	var snap: Dictionary = GrusBridge.session_snapshot()
	var previous_phase := _session_phase
	_session_phase = str(snap.get("phase", ""))
	if _session_phase == "Result":
		# Result owns the screen.
		_close_underground()
	if _session_phase != "Playing":
		_armed_order = ""
	var winner_team := int(snap.get("winner_team", -1))
	if _session_phase != previous_phase:
		# Every phase edge clears an in-flight right gesture: a Paused press
		# must never turn into a Playing order after resume, and Start/Result
		# own the screen anyway.
		_clear_right_gesture()
		# A bridge-originated Start/Result edge clears placement (ghost and
		# generation). Paused keeps targeting.
		if _session_phase == "Start" or _session_phase == "Result":
			_cancel_placement()
			# Only a reset reseeds the world and clears the bridge result map.
			# Result leaves queued/ticket results intact so the existing poll
			# can drain their SessionLocked verdicts and suppress the stale
			# shared-feedback echo.
			if _session_phase == "Start":
				_pending_placement_requests.clear()
		_fx.set_wind_phase(_wind_phase())
	if _session_phase != previous_phase or winner_team != _session_winner:
		_session_winner = winner_team
		_hud.show_phase(_session_phase, winner_team)
	var result_frame := _session_phase == "Result" and previous_phase != "Result"
	if _session_phase != "Playing" and not result_frame:
		return
	var events: Array = GrusBridge.drain_combat_events()
	for event in events:
		_dispatch_combat_event(event)
	# First Result frame: the drain above consumed the settle tick's killing
	# blow (its own cue is untouched), so the outcome stinger lands after it.
	if result_frame:
		_fx.play_result_cue(winner_team)

## Gameplay orders only ever leave Godot while the session is Playing and no
## quit is pending.
func _playing() -> bool:
	return not _shutting_down and _session_phase == "Playing"

## Cosmetics only: reads the event payload, never touches combat state.
## A unit attacker strikes in its action pose facing the hit before any
## tracer leaves its (action-pose) muzzle; a killed unit's death effect
## topples the corpse its freed view handed to CombatFx.
func _dispatch_combat_event(event: Dictionary) -> void:
	var event_at := Vector2(float(event.get("x", 0.0)), float(event.get("y", 0.0)))
	var hit := Vector3(event_at.x, 1.0, event_at.y)
	var attacker: Node3D = null
	var attacker_id := int(event.get("attacker", -1))
	var attacker_kind := str(event.get("attacker_kind", ""))
	match attacker_kind:
		"unit":
			attacker = _unit_view(attacker_id)
			if attacker != null and attacker.has_method("play_action"):
				attacker.call("play_action", hit.x)
		"building":
			attacker = _building_view(attacker_id)
	if bool(event.get("ranged", false)) and attacker != null:
		_fx.spawn_tracer(_attacker_muzzle_position(attacker, attacker_kind), hit)
	_fx.spawn_hit(hit)
	_note_friendly_building_hit(event)
	if bool(event.get("killed", false)):
		var unit_target := str(event.get("target_kind", "")) == "unit"
		_fx.spawn_death(hit, int(event.get("target_id", -1)) if unit_target else -1)
		if unit_target:
			var target_id := int(event.get("target_id", -1))
			var target_kind := str(_unit_kinds.get(target_id, _previous_unit_kinds.get(target_id, "")))
			var death_cue := str(CombatFx.DEATH_CUES.get(target_kind, ""))
			if death_cue != "":
				_fx.play_cue(death_cue, event_at)
	# Attack cues need a positive attacker id and an explicit payload type;
	# unknown kinds and missing identities stay silent.
	if attacker_id > 0:
		match attacker_kind:
			"unit":
				var attack_cue := str(CombatFx.ATTACK_CUES.get(str(_unit_kinds.get(attacker_id, "")), ""))
				if attack_cue != "":
					_fx.play_cue(attack_cue, event_at)
			"building":
				var attack_cue := str(CombatFx.ATTACK_CUES.get(str(_building_kinds.get(attacker_id, "")), ""))
				if attack_cue != "":
					_fx.play_cue(attack_cue, event_at)

## A friendly building took damage: ping the minimap, and open the Research
## Center alert window when it was the Research Center (the only lose
## condition). The sim keeps combat authority; this reads the event payload.
func _note_friendly_building_hit(event: Dictionary) -> void:
	if str(event.get("target_kind", "")) != "building":
		return
	var target_id := int(event.get("target_id", -1))
	var view := _building_view(target_id)
	if view == null or int(view.get_meta("team_id", -1)) != 1:
		return
	_hud.friendly_building_hit(Vector2(float(event.get("x", 0.0)), float(event.get("y", 0.0))))
	if target_id == _research_center_id():
		_rc_alert_until_msec = Time.get_ticks_msec() + int(RC_ALERT_SECONDS * 1000.0)

func _attacker_muzzle_position(attacker: Node3D, attacker_kind: String) -> Vector3:
	if attacker_kind == "unit" and attacker.has_method("muzzle_position"):
		return attacker.call("muzzle_position")
	var height := 0.8
	if attacker_kind == "building":
		var building_kind := str(attacker.get_meta("building_kind", ""))
		# Painted combat towers anchor their muzzle on the sprite plane via
		# sprite_local_from_pixel so tracers never originate behind the quad;
		# unstyled views fall back to world-Y offsets.
		if PAINTED_MUZZLE_UV.has(building_kind):
			var model := attacker.get_node_or_null("Model") as Node3D
			if model != null:
				var sprites := model.find_children("*", "Sprite3D", true, false)
				if not sprites.is_empty():
					var sprite := sprites[0] as Sprite3D
					if sprite != null and sprite.texture != null:
						var uv: Vector2 = PAINTED_MUZZLE_UV[building_kind]
						var pixel: Vector2 = uv * sprite.texture.get_size()
						return sprite.global_transform * BuildingView.sprite_local_from_pixel(sprite, pixel)
		match building_kind:
			"GunTurret":
				height = 0.62
			"FlameTower":
				height = 0.9
			"CrystalLance":
				height = 1.8
	return attacker.global_position + Vector3(0.0, height, 0.0)

## Selection truth is the live view tree, never the cosmetic event buffer:
## step_combat clears CombatEvents on every non-Result tick, so a kill can
## be wiped before this drain ever sees it. Once per frame, drop stable ids
## with no live view from the selection and every control group — then
## reconcile rings and attack-move arming only when something changed.
func _reconcile_selection() -> void:
	var live_ids := {}
	for unit in _friendly_units():
		live_ids[int(unit.get_meta("unit_id", -1))] = true
	var changed := false
	for i in range(selected_ids.size() - 1, -1, -1):
		if not live_ids.has(selected_ids[i]):
			selected_ids.remove_at(i)
			changed = true
	for group in _control_groups:
		var ids: Array = _control_groups[group]
		for i in range(ids.size() - 1, -1, -1):
			if not live_ids.has(int(ids[i])):
				ids.remove_at(i)
				changed = true
	if selected_building_id > 0:
		var view := _building_view(selected_building_id)
		if view == null or not view.is_visible_in_tree():
			# A dead OR fog-hidden enemy building is dropped from the
			# selection the moment it stops being presented.
			selected_building_id = -1
			changed = true
	if changed:
		_apply_selection()
	if selected_enemy_id > 0:
		var enemy := _unit_view(selected_enemy_id)
		if enemy == null or not enemy.is_visible_in_tree():
			_set_enemy(-1)

## Returns true only on a cold rising edge. A warm snapshot re-arms that edge
## only after it stays warm through FREEZE_REARM_SECONDS; the state still
## updates in every phase so a paused/start observation never replays on resume.
func _update_freeze_cold(cold: bool, delta: float) -> bool:
	if cold:
		_freeze_warm_seconds = 0.0
		var edge := not _was_cold
		_was_cold = true
		return edge
	if _was_cold:
		_freeze_warm_seconds += delta
		if _freeze_warm_seconds >= FREEZE_REARM_SECONDS:
			_was_cold = false
			_freeze_warm_seconds = 0.0
	return false

## One read of each HUD snapshot per frame, handed straight to the HUD view;
## the controller keeps the selection/session context the render needs and
## never keeps a second copy of the rendered values.
func _refresh_hud(delta: float) -> void:
	var economy: Dictionary = GrusBridge.economy_snapshot()
	var wave: Dictionary = GrusBridge.wave_snapshot()
	_wave_number = int(wave.get("wave", 0))
	_hud.refresh_economy(economy)
	_hud.refresh_wave(wave)
	# Rising-edge alerts off the same snapshots the HUD just rendered: the
	# horn only when a wave turns announced and the freeze warning only when
	# the surface turns cold, both while Playing. The horn re-arms on the next
	# clear snapshot; the freeze edge re-arms only after sustained warmth.
	var incoming_zones: Array = wave.get("incoming_zones", [])
	var warning: bool = not incoming_zones.is_empty()
	if _session_phase == "Playing" and warning and not _was_warning \
			and _fx != null and not _shutting_down:
		_fx.play_cue("wave_horn")
	_was_warning = warning
	var cold: bool = float(economy.get("surface_efficiency", 1.0)) < 1.0
	# Heat is frozen outside Playing, so the sustained-warm clock is too.
	var freeze_edge := _update_freeze_cold(cold, delta if _session_phase == "Playing" else 0.0)
	if _session_phase == "Playing" and freeze_edge \
			and _fx != null and not _shutting_down:
		_fx.play_cue("freeze_warning")
	var building: Dictionary = {}
	var building_health := -1.0
	if selected_building_id > 0:
		building = GrusBridge.building_snapshot(selected_building_id)
		var building_view := _building_view(selected_building_id)
		if building_view != null:
			building_health = float(building_view.call("health_ratio"))
	_selected_building_snap = building
	_selected_building_snap_id = selected_building_id
	var producer := _selected_producer_kind()
	_hud.refresh_selection(_selection_data(building, building_health),
		producer if _producer_kinds.has(producer) else "", selected_building_id,
		_placement_kind != "")
	_clear_invalid_armed_order()
	_hud.refresh_orders(_armed_order, _playing())
	var core_id := _research_center_id()
	_hud.refresh_research(GrusBridge.research_snapshot(), _playing(), core_id > 0)
	_hud.refresh_placement(_placement_kind)
	var core_health := -1.0
	if core_id > 0 and _research_center_view.has_method("health_ratio"):
		core_health = float(_research_center_view.call("health_ratio"))
	_hud.refresh_core(core_health, Time.get_ticks_msec() < _rc_alert_until_msec)

## This frame's selection for the bottom bar.
func _selection_data(building: Dictionary, building_health: float) -> Dictionary:
	var units: Array[Dictionary] = []
	for id in selected_ids:
		var view := _unit_view(id)
		units.append({"kind": _unit_kind(id),
			"health": float(view.call("health_ratio")) if view != null else 1.0})
	var data := {"units": units, "building": building, "building_health": building_health}
	if selected_ids.size() == 1:
		var task: Dictionary = GrusBridge.unit_task_snapshot(selected_ids[0])
		data["task"] = task
		data["task_resource"] = _resource_kind(int(task.get("source", -1)))
		data["task_building"] = str(_building_kinds.get(int(task.get("building", -1)), ""))
	if selected_enemy_id > 0:
		var enemy: Dictionary = GrusBridge.unit_stats_snapshot(selected_enemy_id)
		if enemy.is_empty():
			_set_enemy(-1)
		data["enemy"] = enemy
	return data

func _resource_kind(resource_id: int) -> String:
	if resource_id > 0:
		for node in get_tree().get_nodes_in_group("resource_views"):
			if int(node.get_meta("resource_id", -1)) == resource_id:
				return str(node.get_meta("resource_kind", ""))
	return ""

## Buttons that hide or replace each other when pressed. A double-click's second
## press can land on whichever took the first one's place, or on the world, so
## `_input` swallows it before GUI routing. Training cards are not included:
## repeated clicks there queue more units.
func _is_menu_target(position: Vector2) -> bool:
	if _shutting_down or _intro.is_visible_in_tree() \
			or (_session_phase != "Playing" and _session_phase != "Paused"):
		return false
	if underground_button.covers(position) or _underground.city_button.covers(position):
		return true
	# Underground, a minimap click goes back up and grows the map under the pointer.
	if _underground_open() and $HUD/Minimap.get_global_rect().has_point(position):
		return true
	return _build_tray.is_menu_click_target(position)

func _clear_right_gesture() -> void:
	_right_pressed = false
	_right_drag_latched = false
	_right_press_scan = {}

## Tab and Esc-while-underground route through `_input` (not
## `_unhandled_input`) and mark the event handled: `ui_focus_next` would
## otherwise consume Tab once a button holds keyboard focus. Every Tab event — press, echo and release
## — is handled, since holding Tab repeats echo events that would
## otherwise walk GUI focus onto the panel's buttons. Every other key
## keeps its existing `_unhandled_input` route.
func _input(event: InputEvent) -> void:
	if _shutting_down:
		get_viewport().set_input_as_handled()
		return
	if event is InputEventMouseButton:
		var mouse := event as InputEventMouseButton
		if mouse.button_index == MOUSE_BUTTON_LEFT and mouse.pressed:
			var on_menu := _is_menu_target(mouse.position)
			if not mouse.double_click:
				_menu_pressed = on_menu
			elif _menu_pressed or on_menu:
				get_viewport().set_input_as_handled()
		return
	if event is InputEventMouseMotion:
		var motion := event as InputEventMouseMotion
		if _right_pressed:
			# A GUI STOP control consumes motion after _input, so only this
			# observation sees a drag crossing HUD cards and returning. A
			# missing mask (lost release) or a forbidden phase drops the
			# gesture and lets ordinary motion route unchanged.
			if not _camera_input_allowed() \
					or not (motion.button_mask & MOUSE_BUTTON_MASK_RIGHT):
				_clear_right_gesture()
			else:
				if not _right_drag_latched \
						and _right_press_position.distance_to(motion.position) >= DRAG_THRESHOLD:
					_right_drag_latched = true
					_pan_camera(motion.position - _right_press_position, true)
				elif _right_drag_latched:
					_pan_camera(motion.relative, true)
				# Consume motion only once the gesture owns it as a drag; a
				# sub-threshold move keeps the ordinary placement-preview route.
				if _right_drag_latched:
					get_viewport().set_input_as_handled()
		return
	if not event is InputEventKey:
		return
	var key := event as InputEventKey
	if key.keycode == KEY_TAB:
		if key.pressed and not key.echo:
			_toggle_underground()
		get_viewport().set_input_as_handled()
		return
	if not key.pressed or key.echo:
		return
	if key.keycode == KEY_ESCAPE and _underground_open():
		_handle_escape()
		get_viewport().set_input_as_handled()

func _unhandled_input(event: InputEvent) -> void:
	if _shutting_down:
		get_viewport().set_input_as_handled()
		return
	if event is InputEventKey:
		_handle_key(event as InputEventKey)
		return
	# Underground the city takes no orders.
	if _underground_open():
		return
	if event is InputEventMouseMotion:
		var motion := event as InputEventMouseMotion
		if _placement_kind != "":
			_update_placement_preview(motion.position)
			return
		if motion.button_mask & MOUSE_BUTTON_MASK_MIDDLE and _camera_input_allowed():
			_pan_camera(motion.relative)
		return
	if not event is InputEventMouseButton:
		return
	var mouse_event := event as InputEventMouseButton

	if mouse_event.button_index == MOUSE_BUTTON_WHEEL_UP \
			or mouse_event.button_index == MOUSE_BUTTON_WHEEL_DOWN:
		if mouse_event.pressed and _camera_input_allowed():
			var step := ZOOM_STEP if mouse_event.button_index == MOUSE_BUTTON_WHEEL_DOWN \
					else -ZOOM_STEP
			camera.size = clampf(camera.size + step, MIN_CAMERA_SIZE, MAX_CAMERA_SIZE)
			_camera_drag_moved = true
		return

	if mouse_event.button_index == MOUSE_BUTTON_LEFT:
		if _placement_kind != "":
			if mouse_event.pressed:
				_try_placement(mouse_event.position)
			return
		if mouse_event.pressed:
			_left_pressed = true
			_left_press_position = mouse_event.position
			_select_at(mouse_event.position, mouse_event.shift_pressed)
		elif _left_pressed:
			_left_pressed = false
			if _left_press_position.distance_to(mouse_event.position) >= DRAG_THRESHOLD:
				_select_box(_left_press_position, mouse_event.position, mouse_event.shift_pressed)
		return

	if mouse_event.button_index == MOUSE_BUTTON_RIGHT:
		if mouse_event.pressed:
			# A world press only begins a potential gesture: no gameplay
			# dispatch until the release.
			if _camera_input_allowed():
				_right_pressed = true
				_right_press_position = mouse_event.position
				_right_drag_latched = false
				_right_press_scan = _scan_context_click(mouse_event.position) if _playing() else {}
			return
		# Clear first, then dispatch the short click with the targets resolved
		# when the world press landed: release routing over a HUD Control never
		# proves the pointer is over the world, and a camera moved during the
		# held click must not retarget it.
		var was_active := _right_pressed
		var latched := _right_drag_latched
		var origin := _right_press_position
		var press_scan := _right_press_scan
		_clear_right_gesture()
		if was_active and _camera_input_allowed() and not latched \
				and origin.distance_to(mouse_event.position) < DRAG_THRESHOLD:
			_issue_context_command_from_scan(press_scan)
		return

func _handle_key(event: InputEventKey) -> void:
	if not event.pressed or event.echo:
		return
	if event.keycode == KEY_ESCAPE:
		_handle_escape()
		return
	# Underground and behind the session screens the city takes no orders.
	if _underground_open() or not _playing():
		return
	# Real key events carry both codes; injected smoke events sometimes carry
	# only keycode. Orders use the physical position when it exists so WASD
	# panning and Q/E stay in one key space on non-QWERTY layouts.
	var order_key := event.physical_keycode if event.physical_keycode != 0 else event.keycode
	if order_key == KEY_E:
		_armed_order = ""
		_issue_stop()
		return
	if order_key == KEY_Q:
		if _playing() and _selected_worker_ids().size() < selected_ids.size():
			if _placement_kind != "":
				_cancel_placement()
			_armed_order = "attack_move"
		return
	if event.keycode < KEY_1 or event.keycode > KEY_9:
		return

	var group := int(event.keycode - KEY_1 + 1)
	if event.ctrl_pressed:
		_control_groups[group] = selected_ids.duplicate()
		return
	if not _control_groups.has(group):
		return

	selected_ids.clear()
	for id in _control_groups[group]:
		selected_ids.append(int(id))
	selected_building_id = -1
	_set_enemy(-1)
	_apply_selection()

## Esc does one thing at a time.
func _handle_escape() -> void:
	if _hud.session.handle_escape():
		return
	if _session_phase == "Paused":
		GrusBridge.set_paused(false)
	elif _underground_open():
		_close_underground()
	elif _placement_kind != "":
		_cancel_placement()
	elif _armed_order != "":
		_armed_order = ""
	elif _session_phase == "Playing" and not _build_tray.close_tab():
		GrusBridge.set_paused(true)

## Continuous camera pan (edge/keys) and the right-drag gesture share one
## gate. Start, Pause and Result own the screen, so a held key, an
## edge-resting pointer or a drag must not drift the view out from under them.
func _camera_input_allowed() -> bool:
	return not _shutting_down and not _underground_open() and _playing()

## Arrow keys or WASD, and a mouse resting on the window edge, pan the
## camera. The edge only counts while the window is focused, the pointer is
## inside the viewport and no drag is in progress. A headless display server
## reports the pointer parked at (0, 0), so it never edge-scrolls and smokes
## keep a still camera. Same-axis aliases OR instead of add, so holding D
## and Right pans no faster than either alone; opposing keys still cancel
## through the subtraction. Returns whether the camera moved this frame.
func _scroll_camera(delta: float) -> bool:
	if not _camera_input_allowed():
		return false
	var direction := Vector2.ZERO
	direction.x = float(Input.is_physical_key_pressed(KEY_RIGHT) or Input.is_physical_key_pressed(KEY_D)) \
			- float(Input.is_physical_key_pressed(KEY_LEFT) or Input.is_physical_key_pressed(KEY_A))
	direction.y = float(Input.is_physical_key_pressed(KEY_DOWN) or Input.is_physical_key_pressed(KEY_S)) \
			- float(Input.is_physical_key_pressed(KEY_UP) or Input.is_physical_key_pressed(KEY_W))
	if direction == Vector2.ZERO and not _left_pressed and not _right_pressed \
			and not Input.is_mouse_button_pressed(MOUSE_BUTTON_MIDDLE) \
			and not Input.is_mouse_button_pressed(MOUSE_BUTTON_RIGHT) \
			and DisplayServer.get_name() != "headless" and DisplayServer.window_is_focused():
		direction = _edge_direction(get_viewport().get_mouse_position())
	if direction == Vector2.ZERO:
		return false
	var before := camera.position
	var step := camera.size * PAN_SPEED * delta
	camera.position.x += direction.x * step
	camera.position.z += direction.y * step
	_clamp_camera_to_map()
	# Pinned at the map edge the clamp cancels the whole step: report no
	# movement so the placement ghost is not revalidated every frame.
	if camera.position.is_equal_approx(before):
		return false
	camera.reset_physics_interpolation()
	return true

## Camera ground focus (the viewport center's ground point clamped onto the
## map): the listener position for positional cues.
func _camera_focus() -> Vector2:
	var forward := -camera.global_transform.basis.z.normalized()
	if absf(forward.y) < 0.0001:
		return Vector2(clampf(camera.position.x, 0.0, _map_width),
			clampf(camera.position.z, 0.0, _map_height))
	var hit := camera.global_position + forward * (-camera.global_position.y / forward.y)
	return Vector2(clampf(hit.x, 0.0, _map_width), clampf(hit.z, 0.0, _map_height))

## Half the visible ground width at the current zoom/aspect.
func _listener_radius() -> float:
	var viewport := get_viewport().get_visible_rect().size
	return camera.size * (viewport.x / maxf(viewport.y, 1.0)) * 0.5

## Keep the ground point under the viewport center on the map, so a resting
## edge or a held key cannot scroll the battlefield out of view.
func _clamp_camera_to_map() -> void:
	var forward := -camera.global_transform.basis.z.normalized()
	if absf(forward.y) < 0.0001:
		return
	var hit := camera.global_position + forward * (-camera.global_position.y / forward.y)
	var focus := _camera_focus()
	camera.position.x += focus.x - hit.x
	camera.position.z += focus.y - hit.z

func _edge_direction(mouse: Vector2) -> Vector2:
	var rect := get_viewport().get_visible_rect()
	if not rect.has_point(mouse):
		return Vector2.ZERO
	var direction := Vector2.ZERO
	if mouse.x <= rect.position.x + EDGE_PAN_MARGIN:
		direction.x = -1.0
	elif mouse.x >= rect.end.x - EDGE_PAN_MARGIN:
		direction.x = 1.0
	if mouse.y <= rect.position.y + EDGE_PAN_MARGIN:
		direction.y = -1.0
	elif mouse.y >= rect.end.y - EDGE_PAN_MARGIN:
		direction.y = 1.0
	return direction

func _pan_camera(relative: Vector2, clamp_to_map := false) -> void:
	# A held drag can deliver a zero-relative motion: that is no movement,
	# so it must not resync interpolation or flag the ghost refresh.
	if relative == Vector2.ZERO:
		return
	var viewport_height := maxf(get_viewport().get_visible_rect().size.y, 1.0)
	var world_per_pixel := camera.size / viewport_height
	var before := camera.position
	camera.position.x -= relative.x * world_per_pixel
	camera.position.z -= relative.y * world_per_pixel
	# The new right-drag pan keeps the center on the map; middle drag keeps
	# the legacy direct-drag bounds called out in the HPA-1350 contract.
	if clamp_to_map:
		_clamp_camera_to_map()
	# Pinned at the map edge the clamp cancels the whole drag step: that is
	# no movement, matching _scroll_camera's no-op report.
	if camera.position.is_equal_approx(before):
		return
	# The renderer reads the physics-interpolated transform, so every actual
	# movement must resync it, and _process needs to know the view moved
	# even when edge/key scrolling did not.
	camera.reset_physics_interpolation()
	_camera_drag_moved = true

func _select_at(screen_position: Vector2, additive: bool) -> void:
	var all_building_hit := _building_hit_at(screen_position, 0)
	var unit_pick := _unit_pick_view(screen_position, 1, all_building_hit)
	var nearest := unit_pick.get("view") as Node3D
	if nearest != null:
		if not additive:
			selected_ids.clear()
		selected_building_id = -1
		_set_enemy(-1)
		var id := int(nearest.get_meta("unit_id", -1))
		if id > 0 and not selected_ids.has(id):
			selected_ids.append(id)
		_apply_selection()
		return
	var building := _select_building_from_hit(screen_position, all_building_hit, 1)
	# An enemy body covering the click hides a friendly building behind it —
	# left-clicking through that cover selects nothing, not the building.
	if building != null and not bool(unit_pick.get("covered", false)):
		selected_ids.clear()
		selected_building_id = int(building.get_meta("building_id", -1))
		_set_enemy(-1)
		_apply_selection()
		return
	if not additive:
		selected_ids.clear()
		# Nothing of ours under the click: a visible alien is shown instead.
		var enemy := _unit_pick_view(screen_position, 2, all_building_hit).get("view") as Node3D
		_set_enemy(int(enemy.get_meta("unit_id", -1)) if enemy != null else -1)
	selected_building_id = -1
	_apply_selection()

func _select_box(start: Vector2, finish: Vector2, additive: bool) -> void:
	var top_left := Vector2(minf(start.x, finish.x), minf(start.y, finish.y))
	var size := Vector2(absf(finish.x - start.x), absf(finish.y - start.y))
	var selection_rect := Rect2(top_left, size)

	if not additive:
		selected_ids.clear()
	selected_building_id = -1
	_set_enemy(-1)
	for unit in _friendly_units():
		if camera.is_position_behind(unit.global_position):
			continue
		if not selection_rect.has_point(camera.unproject_position(unit.global_position)):
			continue
		var id := int(unit.get_meta("unit_id", -1))
		if id > 0 and not selected_ids.has(id):
			selected_ids.append(id)
	_apply_selection()

func _apply_selection() -> void:
	var live_selected: Array[int] = []
	for unit in _friendly_units():
		var id := int(unit.get_meta("unit_id", -1))
		var selected := selected_ids.has(id)
		if unit.has_method("set_selected"):
			unit.call("set_selected", selected)
		if selected:
			live_selected.append(id)
	selected_ids = live_selected
	_clear_invalid_armed_order()

## Shows or drops the looked-at alien's ring.
func _set_enemy(unit_id: int) -> void:
	for id in [selected_enemy_id, unit_id]:
		var view := _unit_view(id) if id > 0 else null
		if view != null and view.has_method("set_selected"):
			view.call("set_selected", id == unit_id)
	selected_enemy_id = unit_id

## One modal order outlives a selection only while its context still exists:
## soldiers for attack-move, workers for Gather, a selected producer's Rally
## button for Rally. Lost selection/context clears it, never a hidden fallback.
func _clear_invalid_armed_order() -> void:
	match _armed_order:
		"":
			return
		"rally":
			# An open build tab hides the Rally button.
			if not _producer_kinds.has(_selected_producer_kind()) \
					or _build_tray.showing() != "training":
				_armed_order = ""
		"gather":
			if _selected_worker_ids().is_empty():
				_armed_order = ""
		"attack_move":
			if _selected_worker_ids().size() == selected_ids.size():
				_armed_order = ""

func _scan_context_click(screen_position: Vector2) -> Dictionary:
	var all_building_hit := _building_hit_at(screen_position, 0)
	var resource := _resource_at(screen_position)
	var resource_id := -1
	var resource_depth := -1.0
	if resource != null:
		resource_id = int(resource.get_meta("resource_id", -1))
		var ray_origin := camera.project_ray_origin(screen_position)
		var ray_direction := camera.project_ray_normal(screen_position)
		resource_depth = _model_ray_hit_depth(resource, ray_origin, ray_direction)
	var site := all_building_hit.get("view") as Node3D
	var enemy_pick := _enemy_pick_at(screen_position, all_building_hit)
	var enemy := enemy_pick.get("view") as Node3D
	var scan := {
		"ground": _ground_target(screen_position),
		"resource_id": resource_id,
		"resource_depth": resource_depth,
		"site_id": -1,
		"site_team": -1,
		"enemy_id": -1,
		"enemy_kind": "",
		"enemy_direct": bool(enemy_pick.get("direct", false)),
		"enemy_depth": float(enemy_pick.get("depth", INF)),
	}
	if site != null:
		scan["site_id"] = int(site.get_meta("building_id", -1))
		scan["site_team"] = int(site.get_meta("team_id", -1))
	if enemy != null:
		scan["enemy_kind"] = "unit" if enemy.is_in_group("unit_views") else "building"
		scan["enemy_id"] = int(enemy.get_meta("unit_id", enemy.get_meta("building_id", -1)))
	return scan

func _issue_context_command(screen_position: Vector2) -> void:
	_issue_context_command_from_scan(_scan_context_click(screen_position))

func _issue_context_command_from_scan(scan: Dictionary) -> void:
	if not _playing():
		return
	if _placement_kind != "":
		_cancel_placement()
		return
	# An armed order is modal: it outranks every contextual pick and is
	# consumed by this one right-click, even when its target is invalid.
	if _armed_order != "":
		var armed := _armed_order
		_armed_order = ""
		_dispatch_armed_order(armed, scan)
		return
	# A right-click on an enemy unit/building attacks it with the whole
	# selection; the sim rejects noncombatants per unit. The pick consumes
	# the click only when the selection holds a combatant — any selected
	# unit that is not a Worker, the kind split _selected_worker_ids already
	# single-sources — and, when the click names an actionable worker
	# target, only when the enemy pick is a direct silhouette hit: an alien
	# in front of a site is still attacked over resuming it, but a 20 px
	# fallback pick can no longer swallow a gather/resume click it merely
	# neighbours. The fallback still fires when no worker target exists,
	# and an enemy hidden behind the site's opaque sprite still falls
	# through.
	var workers := _selected_worker_ids()
	var resource_id := -1
	var resumable_id := -1
	if not workers.is_empty():
		resource_id = int(scan.get("resource_id", -1))
		if resource_id <= 0:
			var site_id := int(scan.get("site_id", -1))
			if int(scan.get("site_team", -1)) == 1 and not _building_complete(site_id):
				resumable_id = site_id
	if workers.size() != selected_ids.size():
		var enemy_id := int(scan.get("enemy_id", -1))
		var enemy_wins := false
		if enemy_id > 0:
			if bool(scan.get("enemy_direct", false)):
				enemy_wins = true
				# A visible resource nearer on the click ray than the enemy
				# behind it keeps Gather priority for mixed selections; an
				# enemy in front of the resource still takes Attack.
				if resource_id > 0:
					var resource_depth := float(scan.get("resource_depth", -1.0))
					var enemy_depth := float(scan.get("enemy_depth", INF))
					if resource_depth >= 0.0 and resource_depth < enemy_depth:
						enemy_wins = false
			elif resource_id <= 0 and resumable_id <= 0:
				enemy_wins = true
		if enemy_wins:
			GrusBridge.attack_units(_selected_soldier_ids(), str(scan.get("enemy_kind", "")), enemy_id)
			return
	if resource_id > 0:
		_issue_gather(workers, resource_id)
		return
	if resumable_id > 0:
		GrusBridge.resume_construction(PackedInt32Array(workers), resumable_id)
		return
	var ground = scan.get("ground")
	if _producer_kinds.has(_selected_producer_kind()):
		if ground != null:
			_issue_rally(ground)
			return
	_issue_move_target(ground)

## The one modal-order dispatch table. Each branch reuses the existing bridge
## operation and never falls through to a generic contextual pick.
func _dispatch_armed_order(order: String, scan: Dictionary) -> void:
	match order:
		"attack_move":
			var target = scan.get("ground")
			var soldiers := _selected_soldier_ids()
			if target != null and not soldiers.is_empty():
				GrusBridge.attack_move_units(soldiers, target)
		"gather":
			var workers := _selected_worker_ids()
			var resource_id := int(scan.get("resource_id", -1))
			if workers.is_empty() or resource_id <= 0:
				_hud.refuse_text("Gather command rejected")
				return
			_issue_gather(workers, resource_id)
		"rally":
			var target = scan.get("ground")
			if target != null and _producer_kinds.has(_selected_producer_kind()):
				_issue_rally(target)

func _issue_gather(workers: Array[int], resource_id: int) -> void:
	GrusBridge.gather(PackedInt32Array(workers), resource_id)

func _issue_rally(target: Vector2) -> void:
	GrusBridge.set_rally(selected_building_id, floori(target.x), floori(target.y))

func _issue_move_target(target) -> void:
	if _playing() and target != null and not selected_ids.is_empty():
		GrusBridge.move_units(PackedInt32Array(selected_ids), target)

func _issue_stop() -> void:
	if _playing() and not selected_ids.is_empty():
		GrusBridge.stop_units(PackedInt32Array(selected_ids))

func _ground_target(screen_position: Vector2):
	var origin := camera.project_ray_origin(screen_position)
	var direction := camera.project_ray_normal(screen_position)
	if absf(direction.y) < 0.0001:
		return null
	var distance := -origin.y / direction.y
	if distance < 0.0:
		return null
	var hit := origin + direction * distance
	return Vector2(hit.x, hit.z)

## Unit pick eligibility is the unit's own silhouette first: a click on the
## visible body (torso, head) selects the unit even beyond the feet-projection
## radius, which stays only as the affordance for near-miss clicks on empty
## ground. The silhouette search runs across teams before the caller's team
## rule — a visible body of the other team covers the click, so neither the
## occluded unit's mesh nor the 20 px fallback may pick through it. When a
## foreground building occludes the mesh-hit unit the team rule is moot —
## the body never covered the click — so the pick falls back to
## `_nearest_view` in either team order and a visible unit within 20 px
## beside the building is still considered before giving the click to the
## building.
func _unit_pick_at(screen_position: Vector2, team_filter: int, building_hit: Dictionary = {}) -> Node3D:
	return _unit_pick_view(screen_position, team_filter, building_hit).get("view") as Node3D

## `_unit_pick_at` plus pick provenance: `direct` is true only for a real
## Model mesh hit that survived the foreground-building check, false for the
## 20 px feet-radius fallback — so a caller weighing the pick against an
## actionable worker order can tell a body click from a near miss. A click
## covered by a foreground unit of another team yields neither, while a
## building-hidden body of another team blocks neither — the occlusion
## check runs before the team rule.
func _unit_pick_view(screen_position: Vector2, team_filter: int, building_hit: Dictionary = {}) -> Dictionary:
	var mesh_hit := _unit_mesh_hit_at(screen_position)
	var mesh_view := mesh_hit.get("view") as Node3D
	if mesh_view != null:
		var building_depth := float(building_hit.get("depth", INF))
		var mesh_depth := float(mesh_hit.get("depth", INF))
		var occluded := building_depth < INF and building_depth < mesh_depth
		if not occluded:
			if team_filter != 0 and int(mesh_view.get_meta("team_id", -1)) != team_filter:
				# A wrong-team body still covers the click: callers must
				# suppress whatever it hides (a nearer opaque building hit
				# would already have taken the occluded branch above).
				return {"view": null, "direct": false, "covered": true, "depth": INF}
			return {"view": mesh_view, "direct": true, "depth": mesh_depth}
	return {"view": _nearest_view("unit_views", screen_position, team_filter, CLICK_RADIUS, building_hit), "direct": false, "depth": INF}

## The frontmost visible unit body on the pick ray across every team — the
## team rule is the caller's, because a click covered by another team's mesh
## is covered ground, not a pick of whatever sits behind it.
func _unit_mesh_hit_at(screen_position: Vector2) -> Dictionary:
	var ray_origin := camera.project_ray_origin(screen_position)
	var ray_direction := camera.project_ray_normal(screen_position)
	var nearest_hit_view: Node3D = null
	var nearest_hit_depth := INF
	for node in get_tree().get_nodes_in_group("unit_views"):
		var view := node as Node3D
		if view == null or not view.is_visible_in_tree() \
				or camera.is_position_behind(view.global_position):
			continue
		var model := view.get_node_or_null("Model") as Node3D
		if model == null:
			continue
		if not _projected_art_rect(view, model).has_point(screen_position):
			continue
		var depth := _model_ray_hit_depth(model, ray_origin, ray_direction)
		if depth >= 0.0 and depth < nearest_hit_depth:
			nearest_hit_view = view
			nearest_hit_depth = depth
	return {"view": nearest_hit_view, "depth": nearest_hit_depth}

func _nearest_view(group: String, screen_position: Vector2, team_filter := 0, radius := CLICK_RADIUS, occluding_hit: Dictionary = {}) -> Node3D:
	var nearest: Node3D = null
	var nearest_distance := radius
	var check_occlusion := not occluding_hit.is_empty()
	var ray_origin := camera.project_ray_origin(screen_position) if check_occlusion else Vector3.ZERO
	var ray_direction := camera.project_ray_normal(screen_position) if check_occlusion else Vector3.ZERO
	for node in get_tree().get_nodes_in_group(group):
		if not node.is_visible_in_tree():
			# Fog is a gameplay contract, not a rendering detail: a hidden view
			# (hidden enemy, unexplored resource) must never be picked.
			continue
		if team_filter != 0 and int(node.get_meta("team_id", -1)) != team_filter:
			continue
		var view := node as Node3D
		if view == null or camera.is_position_behind(view.global_position):
			continue
		var distance := _view_distance(view, screen_position)
		if distance <= nearest_distance:
			if check_occlusion and _building_beats_unit(occluding_hit, view, ray_origin, ray_direction):
				continue
			nearest = view
			nearest_distance = distance
	return nearest

## Resolve the building for `team_filter` after occlusion by any team's
## opaque foreground silhouette: a real foreground hit blocks buildings
## behind it (even of `team_filter`) and suppresses fallback-only hits,
## while a fallback-only hit leaves the team-filtered 20 px fallback eligible.
func _select_building_from_hit(screen_position: Vector2, all_building_hit: Dictionary, team_filter: int) -> Node3D:
	if float(all_building_hit.get("depth", INF)) < INF:
		var hit_view := all_building_hit.get("view") as Node3D
		if hit_view != null and int(hit_view.get_meta("team_id", -1)) == team_filter:
			return hit_view
		return null
	if all_building_hit.has("fallback_by_team"):
		var fallbacks: Dictionary = all_building_hit.get("fallback_by_team", {})
		return fallbacks.get(team_filter, null) as Node3D
	return _building_at(screen_position, team_filter)

## Compare the nearest eligible enemy with the silhouette-picked building:
## an overlapping enemy loses to a real opaque building hit in front of its
## body reference — of either team, because a friendly roof hides the body
## pixels the mesh picker accepts — while only an unoccluded enemy building
## can be the returned attack target. Fallback-only building hits never
## outrank a unit and never pierce an opaque foreground roof.
func _nearest_enemy_view(screen_position: Vector2) -> Node3D:
	return _enemy_pick_at(screen_position).get("view") as Node3D

## `_nearest_enemy_view` plus pick provenance under the same arbitration
## rules: `direct` is true only when the returned enemy carried a real
## silhouette hit — an unoccluded unit mesh or a real enemy-building face —
## while the 20 px fallback reports false so a gather/resume click can
## refuse to yield to a near miss.
func _enemy_pick_at(screen_position: Vector2, precomputed_building_hit: Dictionary = {}) -> Dictionary:
	var all_building_hit := precomputed_building_hit if not precomputed_building_hit.is_empty() else _building_hit_at(screen_position, 0)
	var unit_pick := _unit_pick_view(screen_position, 2, all_building_hit)
	var unit := unit_pick.get("view") as Node3D
	var enemy_building := _select_building_from_hit(screen_position, all_building_hit, 2)
	var building_depth := float(all_building_hit.get("depth", INF))
	var building_direct := enemy_building != null and building_depth < INF
	if unit == null:
		# A friendly body covering the click hides every enemy building
		# behind it — no attack through the cover. A nearer opaque hit
		# would have occluded the unit inside _unit_pick_view already.
		if bool(unit_pick.get("covered", false)):
			return {"view": null, "direct": false, "depth": INF}
		return {"view": enemy_building, "direct": building_direct, "depth": building_depth if building_direct else INF}
	return {"view": unit, "direct": bool(unit_pick.get("direct", false)), "depth": float(unit_pick.get("depth", INF))}

## A building only steals an overlapping unit's pick on a real opaque
## silhouette hit strictly in front of the unit's visible geometry: when the
## pick ray meets the unit's own Model (head, torso) that mesh depth decides,
## so a finished Gate's overhead beam cannot take a click the Worker's body
## occludes; a ray that misses the unit's mesh falls back to the small
## ground-level body reference (+0.15 y), so the shallow plinth still never
## takes a Worker's click and a tall unit behind a painted roof never steals
## the roof click. A fallback-only hit (depth INF) never outranks the unit.
func _building_beats_unit(building_hit: Dictionary, unit: Node3D, ray_origin: Vector3, ray_direction: Vector3) -> bool:
	var building_depth: float = building_hit.get("depth", INF)
	if building_depth >= INF:
		return false
	var unit_model := unit.get_node_or_null("Model") as Node3D
	if unit_model != null:
		var unit_hit := _model_ray_hit_depth(unit_model, ray_origin, ray_direction)
		if unit_hit >= 0.0:
			return building_depth < unit_hit
	var unit_depth := (unit.global_position + Vector3(0.0, 0.15, 0.0) - ray_origin).dot(ray_direction)
	return building_depth < unit_depth

func _view_distance(view: Node3D, screen_position: Vector2) -> float:
	return camera.unproject_position(view.global_position).distance_to(screen_position)

## Building picking tests the projected silhouette of the view's active
## Model (health bar excluded) via ray-triangle intersection, with closest-hit
## depth sorting along the camera ray so foreground geometry wins over background
## structures. The center-radius floor stays as the fallback when no silhouette
## is hit (e.g. for small buildings at wide zoom or unstyled views). Hidden
## (fogged) views are never picked. Returns {view, depth}; depth is INF for a
## 20px fallback-only hit so unit overlap comparisons can never let a
## fallback outrank an eligible unit.
func _building_hit_at(screen_position: Vector2, team_filter := 0) -> Dictionary:
	var ray_origin := camera.project_ray_origin(screen_position)
	var ray_direction := camera.project_ray_normal(screen_position)
	var nearest_hit_view: Node3D = null
	var nearest_hit_depth := INF
	var fallback: Node3D = null
	var fallback_distance := CLICK_RADIUS
	var fallback_by_team := {}
	var fallback_dist_by_team := {}
	for node in get_tree().get_nodes_in_group("building_views"):
		var view := node as Node3D
		if view == null or not view.is_visible_in_tree() \
				or camera.is_position_behind(view.global_position):
			continue
		var view_team := int(view.get_meta("team_id", -1))
		if team_filter != 0 and view_team != team_filter:
			continue
		var center_px := camera.unproject_position(view.global_position)
		var distance := center_px.distance_to(screen_position)
		if distance <= fallback_distance:
			fallback = view
			fallback_distance = distance
		if team_filter == 0 and distance <= float(fallback_dist_by_team.get(view_team, CLICK_RADIUS)):
			fallback_by_team[view_team] = view
			fallback_dist_by_team[view_team] = distance
		var model := view.get_node_or_null("Model") as Node3D
		if model == null:
			continue
		var rect := _projected_art_rect(view, model)
		if not rect.has_point(screen_position):
			continue
		var depth := _model_ray_hit_depth(model, ray_origin, ray_direction)
		if depth >= 0.0 and depth < nearest_hit_depth:
			nearest_hit_view = view
			nearest_hit_depth = depth
	if nearest_hit_view != null:
		return {"view": nearest_hit_view, "depth": nearest_hit_depth}
	var result := {"view": fallback, "depth": INF}
	if team_filter == 0:
		result["fallback_by_team"] = fallback_by_team
	return result

func _building_at(screen_position: Vector2, team_filter := 0) -> Node3D:
	return _building_hit_at(screen_position, team_filter).get("view") as Node3D

func _model_ray_hit_depth(model: Node3D, ray_origin: Vector3, ray_dir: Vector3) -> float:
	var min_depth := INF
	for node in model.find_children("*", "GeometryInstance3D", true, false):
		var art: GeometryInstance3D = BuildingView.art_geometry(node)
		# Silhouette picking tests rendered geometry only: a hidden mesh
		# still carries triangles and must not select or cover a click. The
		# view root's own visibility stays the caller's contract — every
		# caller already checked it before scanning the model.
		if art == null or not BuildingView.art_rendered(art, model):
			continue
		# Both paths yield a TriangleMesh with intersect_ray: painted sprites
		# generate their quad directly, meshes go through Mesh.generate_triangle_mesh.
		var triangles: Variant = null
		if art is SpriteBase3D:
			triangles = (art as SpriteBase3D).generate_triangle_mesh()
		else:
			var mesh_instance := art as MeshInstance3D
			if mesh_instance.mesh != null:
				triangles = mesh_instance.mesh.generate_triangle_mesh()
		if triangles == null:
			continue
		var inverse := art.global_transform.affine_inverse()
		var hit: Variant = triangles.intersect_ray(inverse * ray_origin, (inverse.basis * ray_dir).normalized())
		if hit.is_empty():
			continue
		if art is SpriteBase3D:
			# Painted silhouette: the quad triangle only counts when the
			# texel under the hit is opaque — transparent corners must not
			# pick the building. Hit-local point → image row (top-down
			# flip) → the same shared BitMap the health bar used.
			var sprite := art as SpriteBase3D
			var pixel: Vector2 = BuildingView.sprite_pixel_from_local(sprite, hit["position"])
			if not BuildingView.pixel_opaque(sprite.texture, pixel):
				continue
		var world_hit: Vector3 = art.global_transform * hit["position"]
		min_depth = minf(min_depth, (world_hit - ray_origin).dot(ray_dir))
	return min_depth if min_depth < INF else -1.0

func _friendly_units() -> Array[Node3D]:
	if _views_indexed:
		var live: Array[Node3D] = []
		for view in _friendly_unit_views:
			if is_instance_valid(view):
				live.append(view)
		return live
	var result: Array[Node3D] = []
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("team_id", -1)) == 1:
			result.append(node as Node3D)
	return result

func _unit_kind(unit_id: int) -> String:
	if _views_indexed:
		return str(_unit_kinds.get(unit_id, ""))
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("unit_id", -1)) == unit_id:
			return str(node.get_meta("unit_kind", ""))
	return ""

func _unit_view(unit_id: int) -> Node3D:
	if _views_indexed:
		# Same freed-view race as _building_view: validity before the cast.
		var cached: Variant = _unit_views.get(unit_id, null)
		if not is_instance_valid(cached):
			return null
		return cached as Node3D
	for node in get_tree().get_nodes_in_group("unit_views"):
		if int(node.get_meta("unit_id", -1)) == unit_id:
			return node as Node3D
	return null

func _building_view(building_id: int) -> Node3D:
	if _views_indexed:
		# The index snapshots live views once per refresh: a view freed since
		# then must fail validity BEFORE the `as` cast, which itself errors
		# on a freed object.
		var cached: Variant = _building_views.get(building_id, null)
		if not is_instance_valid(cached):
			return null
		return cached as Node3D
	for node in get_tree().get_nodes_in_group("building_views"):
		if int(node.get_meta("building_id", -1)) == building_id:
			return node as Node3D
	return null

## START plays the story intro on every new game (the first START of a launch
## and every START after a restart), then begins the match once the intro
## closes, whether it ran to the end, SKIP or Esc cut it short. The sim stays
## frozen in Start underneath, so the intro costs no preparation time.
func _on_start_pressed() -> void:
	if _shutting_down or _intro.visible:
		return
	if intro_on_start:
		_start_after_intro = true
		_play_intro()
	else:
		GrusBridge.start_match()

## STORY on Start replays the intro and lands back on Start.
func _on_story_pressed() -> void:
	if _shutting_down:
		return
	_play_intro()

func _play_intro() -> void:
	if _shutting_down:
		return
	_intro.play()
	_fx.set_wind_phase(_wind_phase())

func _on_intro_closed() -> void:
	if _start_after_intro:
		_start_after_intro = false
		# A quit closes the intro too (request_quit); it must not start a match.
		if not _shutting_down:
			GrusBridge.start_match()
			# Read the new phase now, so the wind loop runs on from the intro
			# into the match instead of stopping for a frame on a stale Start.
			_refresh_session()
	# The intro also closes on the quit path: never start audio mid-drain.
	if not _shutting_down:
		_fx.set_wind_phase(_wind_phase())

## The winter wind loop plays under the intro as it does in a match.
func _wind_phase() -> String:
	return "Intro" if _intro.visible else _session_phase

func _on_pause_pressed() -> void:
	if _shutting_down:
		return
	GrusBridge.set_paused(true)

func _on_resume_pressed() -> void:
	if _shutting_down:
		return
	GrusBridge.set_paused(false)

func _on_restart_pressed() -> void:
	if _shutting_down:
		return
	_restart_match()

func _on_quit_pressed() -> void:
	request_quit()

## The single quit path (OS window close and the Result button): close the
## story intro, stop the ambience/cues and give the audio mixer a bounded best-effort window before
## the engine tears down (see CombatFx.stop_and_drain). A Playing match is
## frozen through the existing Rust pause seam so the final frames cannot
## mutate the authoritative session; engine and audio processing keep running.
func request_quit() -> void:
	if _shutting_down:
		return
	_shutting_down = true
	_clear_right_gesture()
	var tree := get_tree()
	if tree == null:
		return
	# The intro's voice and clip players are not CombatFx cues, so the drain
	# below does not stop them: close the intro first and synchronously, which
	# also ends its processing, so no pending voice line can start mid-drain.
	if is_instance_valid(_intro):
		_intro.close()
	# Unconditional: Rust leaves Start/Paused/Result and a session-free
	# benchmark unchanged, and this also covers a Start/Resume whose phase the
	# frame cache has not seen yet.
	GrusBridge.set_paused(true)
	# Guarantee quit and auto_accept_quit restoration even if the drain coroutine fails.
	var fallback := tree.create_timer(QUIT_FALLBACK_SECONDS, true, false, true)
	fallback.timeout.connect(_finish_quit.bind(tree), CONNECT_ONE_SHOT)
	if is_instance_valid(_fx):
		var drained = await _fx.stop_and_drain()
		if not drained:
			push_warning("audio shutdown drain hit its deadline; playbacks may still be live")
	_finish_quit(tree)

func _finish_quit(tree: SceneTree) -> void:
	if _quit_finished:
		return
	_quit_finished = true
	if tree != null:
		tree.auto_accept_quit = _previous_auto_accept_quit
		tree.quit(0)

func _notification(what: int) -> void:
	if what == NOTIFICATION_WM_CLOSE_REQUEST:
		request_quit()

## Restart clears every transient Godot-side fact while the bridge reseeds:
## selection, control groups, placement, attack-move arming, the armed
## underground room kind, and live combat effects. No dead stable ids
## survive the reset. The feedback "Ready" bump is the bridge reset epoch:
## it also reaches this path when a harness reset+start hides the Start edge.
func _clear_reset_state() -> void:
	selected_ids.clear()
	selected_building_id = -1
	selected_enemy_id = -1
	_pressed_cost = {}
	_reinforce_queued_revision = -1
	_selected_building_snap = {}
	_selected_building_snap_id = -1
	_research_center_view = null
	_rc_alert_until_msec = 0
	_was_cold = false
	_freeze_warm_seconds = 0.0
	_unit_kinds = {}
	_previous_unit_kinds = {}
	_building_kinds = {}
	_unit_views = {}
	_building_views = {}
	_friendly_unit_views = []
	_views_indexed = false
	_structure_signature = ""
	_control_groups.clear()
	_idle_cursor = 0
	_armed_order = ""
	_clear_right_gesture()
	_close_underground()
	_ug_last_tick = -1
	_pending_placement_requests.clear()
	_last_placement_refusal = {}
	_last_placement_verdict = {}
	_cancel_placement()
	_fx.clear_all()
	_hud.reset()

func _restart_match() -> void:
	if _shutting_down:
		return
	GrusBridge.restart_match()
	_feedback_revision = int(GrusBridge.command_feedback_revision())
	_clear_reset_state()

func _selected_worker_ids() -> Array[int]:
	var workers: Array[int] = []
	for id in selected_ids:
		if _unit_kind(id) == "Worker":
			workers.append(id)
	workers.sort()
	return workers

## Everyone who can fight: workers sit out an attack order.
func _selected_soldier_ids() -> PackedInt32Array:
	var soldiers := PackedInt32Array()
	for id in selected_ids:
		if _unit_kind(id) != "Worker":
			soldiers.append(id)
	return soldiers

## A resource is gathered by clicking an opaque pixel of its art, or inside
## the projected-cell radius floor that keeps zoomed-out picking forgiving.
## Its transparent margin leaves the click to whatever is behind it. Nearest
## center wins on overlap, like _nearest_view.
func _resource_at(screen_position: Vector2) -> Node3D:
	var ray_origin := camera.project_ray_origin(screen_position)
	var ray_direction := camera.project_ray_normal(screen_position)
	var nearest: Node3D = null
	var nearest_distance := INF
	for node in get_tree().get_nodes_in_group("resource_views"):
		var view := node as Node3D
		if view == null or not view.is_visible_in_tree() \
				or camera.is_position_behind(view.global_position):
			continue
		var center_px := camera.unproject_position(view.global_position)
		var distance := center_px.distance_to(screen_position)
		var hit := distance <= _resource_pick_radius() \
				or (_projected_art_rect(view).has_point(screen_position)
					and _model_ray_hit_depth(view, ray_origin, ray_direction) >= 0.0)
		if hit and distance < nearest_distance:
			nearest = view
			nearest_distance = distance
	return nearest

func _resource_pick_radius() -> float:
	var viewport_height := maxf(get_viewport().get_visible_rect().size.y, 1.0)
	var pixels_per_unit := viewport_height / maxf(camera.size, 0.001)
	return maxf(CLICK_RADIUS, pixels_per_unit * sqrt(0.5) + 1.0)

func _projected_art_rect(view: Node3D, art_root: Node3D = null) -> Rect2:
	var bounds := _view_art_bounds(view, art_root)
	var rect := Rect2()
	var first := true
	for x in [bounds.position.x, bounds.end.x]:
		for y in [bounds.position.y, bounds.end.y]:
			for z in [bounds.position.z, bounds.end.z]:
				var point := camera.unproject_position(view.global_transform * Vector3(x, y, z))
				rect = Rect2(point, Vector2.ZERO) if first else rect.expand(point)
				first = false
	return rect

## art_root scopes the art scan — passing a building view's active Model
## keeps its sibling HealthBar out of the pick silhouette, while a missing
## root still walks the whole view (resource models are the view). Meshes
## and painted sprites both count; both expose get_aabb().
func _view_art_bounds(view: Node3D, art_root: Node3D = null) -> AABB:
	if art_root != null and art_root.has_meta("_cached_art_bounds"):
		return art_root.get_meta("_cached_art_bounds") as AABB
	var bounds := AABB()
	var first := true
	var deferred_art := false
	for node in (art_root if art_root != null else view).find_children("*", "GeometryInstance3D", true, false):
		var art: GeometryInstance3D = BuildingView.art_geometry(node)
		if art == null or not BuildingView.art_rendered(art, art_root if art_root != null else view):
			continue
		# Sprite layout and AABB both update inside deferred flushes: a
		# query between a footprint change and the next redraw returns the
		# pre-resize quad, so sprite bounds are recomputed every call —
		# caching would freeze the stale silhouette until the next resize.
		if art is SpriteBase3D:
			deferred_art = true
		var local: AABB = view.global_transform.affine_inverse() * art.global_transform * art.get_aabb()
		bounds = local if first else bounds.merge(local)
		first = false
	if bounds.size.length() < 0.001:
		# No art yet (kind meta arrives a frame late, or Sprite3D's deferred
		# _im_update has not computed its AABB yet): fall back to the cell
		# without caching so real art bounds replace it on the next query.
		return AABB(Vector3(-0.5, 0.0, -0.5), Vector3(1.0, 1.0, 1.0))
	if art_root != null and not deferred_art:
		art_root.set_meta("_cached_art_bounds", bounds)
	return bounds

func _building_complete(building_id: int) -> bool:
	if building_id <= 0:
		return true
	var snapshot: Dictionary = GrusBridge.building_snapshot(building_id)
	if snapshot.is_empty():
		return true
	return bool(snapshot.get("complete", true))

## The selected building's kind only while it can take rally/train context:
## friendly (team 1), construction complete, and alive in the shared
## per-frame snapshot. An enemy, hidden or unfinished producer reports "".
func _selected_producer_kind() -> String:
	if selected_building_id <= 0:
		return ""
	if _selected_building_snap_id != selected_building_id:
		_selected_building_snap = GrusBridge.building_snapshot(selected_building_id)
		_selected_building_snap_id = selected_building_id
	if int(_selected_building_snap.get("team_id", -1)) != 1 \
			or not bool(_selected_building_snap.get("complete", false)):
		return ""
	return str(_selected_building_snap.get("kind", ""))

func _on_build_pressed(kind: String) -> void:
	if not _playing():
		return
	# Placement and a modal order are mutually exclusive targeting modes.
	_armed_order = ""
	_placement_generation += 1
	_placement_kind = kind
	_hud.clear_refusal()
	_configure_ghost(kind)
	_update_placement_preview(get_viewport().get_mouse_position())

## A real order-button click arms the one modal order after checking its
## context; clicking the armed button again disarms it, and Stop runs
## immediately.
func _on_order_pressed(order: String) -> void:
	if not _playing():
		return
	if _armed_order == order:
		_armed_order = ""
		return
	if order == "stop":
		_armed_order = ""
		_issue_stop()
		return
	# Entering a targeting order leaves placement first; the reverse entry
	# (`_on_build_pressed`) clears a modal order. The two never coexist.
	if _placement_kind != "":
		_cancel_placement()
	_armed_order = order
	_clear_invalid_armed_order()

func _cancel_placement() -> void:
	_placement_generation += 1
	_placement_kind = ""
	_set_ghost_visible(false)

## A new command verdict: a refusal shows what is missing or why, anything
## else clears the last one.
func _show_feedback() -> void:
	var code := int(GrusBridge.last_reject_code())
	if code < 0:
		_hud.clear_refusal()
	else:
		_refuse(GrusBridge.command_feedback_message(), code, _pressed_cost)

## The chips name what is short now, so the HUD takes this stock first: the
## refused command may share its tick with the spend that emptied it.
func _refuse(message: Array, code: int, cost: Dictionary) -> void:
	_hud.refresh_economy(GrusBridge.economy_snapshot())
	_hud.refuse(message, code, cost)

func _set_ghost_visible(shown: bool) -> void:
	_preview_root.visible = shown
	_preview_box.visible = shown
	if not shown:
		_hud.hide_placement_hint()

## Load the kind's painted sprite and catalogue range once per armed kind;
## the per-frame preview update only moves and tints the configured ghost.
func _configure_ghost(kind: String) -> void:
	if kind == _ghost_kind:
		return
	_ghost_kind = kind
	var path := BuildingView.painted_texture_path(kind, "horizontal")
	var texture: Texture2D = load(path) as Texture2D if path != "" else null
	_preview_sprite.texture = texture
	_preview_sprite.modulate = Color(1.0, 1.0, 1.0, 0.6)
	_preview_sprite.visible = texture != null
	var range_shape: Dictionary = _building_ranges.get(kind, {})
	var range_value := float(range_shape.get("range", 0.0))
	_preview_ring.visible = range_value > 0.0
	if range_value > 0.0:
		# Combat measures building range from the closest footprint point, so
		# the shader draws the rectangle offset curve rather than a centre
		# circle. The quad covers that curve plus the line's finite thickness.
		var footprint_half := Vector2(
			float(range_shape.get("width", 1.0)) * 0.5,
			float(range_shape.get("height", 1.0)) * 0.5)
		var ring_material := _preview_ring.material_override as ShaderMaterial
		var line_padding := 0.24
		if ring_material != null:
			var raw_thickness = ring_material.get_shader_parameter("thickness")
			if raw_thickness is float or raw_thickness is int:
				line_padding = float(raw_thickness) + 0.2
		var quad_half := footprint_half + Vector2(
			range_value + line_padding, range_value + line_padding)
		if ring_material != null:
			ring_material.set_shader_parameter("footprint_half", footprint_half)
			ring_material.set_shader_parameter("quad_half", quad_half)
			ring_material.set_shader_parameter("range", range_value)
		_preview_ring.scale = Vector3(quad_half.x, 1.0, quad_half.y)

func _update_placement_preview(screen_position: Vector2) -> void:
	_ghost_at = screen_position
	_ghost_tick = int(GrusBridge.sim_tick())
	var target = _ground_target(screen_position)
	if target == null:
		_set_ghost_visible(false)
		return
	var preview: Dictionary = GrusBridge.placement_preview(
		_placement_kind, floori(target.x), floori(target.y))
	if preview.is_empty():
		_set_ghost_visible(false)
		return
	var width := float(preview.get("width", 1))
	var height := float(preview.get("height", 1))
	var anchor_x := float(preview.get("anchor_x", 0))
	var anchor_y := float(preview.get("anchor_y", 0))
	var center := Vector3(anchor_x + width * 0.5, 0.0, anchor_y + height * 0.5)
	_configure_ghost(_placement_kind)
	_set_ghost_visible(true)
	_preview_box.position = Vector3(center.x, 0.02, center.z)
	_preview_box.scale = Vector3(width, 1.0, height)
	_preview_body.position = center
	if _preview_sprite.texture != null:
		BuildingView.layout_painted_sprite(_preview_sprite, width, height,
			BuildingView.sprite_pitch_degrees(get_viewport()))
	var material := _preview_box.material_override as StandardMaterial3D
	var valid := bool(preview.get("valid", false))
	material.albedo_color = Color(0.133, 0.776, 0.863, 0.35) if valid \
			else Color(0.9, 0.25, 0.2, 0.4)
	var footprint := Rect2(camera.unproject_position(Vector3(anchor_x, 0.0, anchor_y)), Vector2.ZERO)
	for corner: Vector2 in [Vector2(width, 0.0), Vector2(0.0, height), Vector2(width, height)]:
		footprint = footprint.expand(camera.unproject_position(
			Vector3(anchor_x + corner.x, 0.0, anchor_y + corner.y)))
	_hud.show_placement_hint(footprint, preview.get("reject_message", []),
		-1 if valid else int(preview.get("reject_code", -1)), _buildings.get(_placement_kind, {}))

func _try_placement(screen_position: Vector2) -> void:
	if not _playing():
		return
	var target = _ground_target(screen_position)
	if target == null:
		return
	for request in _pending_placement_requests:
		if int(request.get("generation", -1)) == _placement_generation:
			return
	var anchor_x := floori(target.x)
	var anchor_y := floori(target.y)
	var preview: Dictionary = GrusBridge.placement_preview(_placement_kind, anchor_x, anchor_y)
	if not bool(preview.get("valid", false)):
		var refusal := I18n.render(preview.get("reject_message", []))
		if refusal.is_empty():
			refusal = tr("Can't build there")
		_last_placement_refusal = {"generation": _placement_generation, "text": refusal}
		_update_placement_preview(screen_position)
		return
	var request_id := int(GrusBridge.next_placement_request_id())
	var kind := _placement_kind
	_pressed_cost = _buildings.get(kind, {})
	if GrusBridge.place_building_request(kind, anchor_x, anchor_y, request_id):
		_last_placement_refusal = {}
		_last_placement_verdict = {}
		_pending_placement_requests.append({
			"id": request_id,
			"generation": _placement_generation,
			"kind": kind,
		})

func _on_train_pressed(kind: String) -> void:
	if not _playing() or selected_building_id <= 0:
		return
	_pressed_cost = _units.get(kind, {})
	GrusBridge.enqueue_unit(selected_building_id, kind)

## The live friendly Research Center view id, resolved from the existing
## building_views metadata (kind/team/id) and cached until the view becomes
## invalid or hidden — never a hardcoded building id and never a per-frame scan.
func _research_center_id() -> int:
	if is_instance_valid(_research_center_view) \
			and _research_center_view.is_inside_tree() \
			and _research_center_view.is_visible_in_tree() \
			and int(_research_center_view.get_meta("team_id", -1)) == 1 \
			and str(_research_center_view.get_meta("building_kind", "")) == "ResearchCenter":
		var cached_id := int(_research_center_view.get_meta("building_id", -1))
		if cached_id > 0:
			return cached_id
	_research_center_view = null
	# Skip the group scan entirely when this frame's kind map holds no
	# Research Center (destroyed, or a fixture without one): otherwise the
	# rescan would repeat every frame until one appears.
	var any_center := false
	for id in _building_kinds:
		if _building_kinds[id] == "ResearchCenter":
			any_center = true
			break
	if not any_center:
		return -1
	for node in get_tree().get_nodes_in_group("building_views"):
		var view := node as Node3D
		if view == null or not view.is_visible_in_tree():
			continue
		if int(view.get_meta("team_id", -1)) != 1 \
				or str(view.get_meta("building_kind", "")) != "ResearchCenter":
			continue
		var id := int(view.get_meta("building_id", -1))
		if id > 0:
			_research_center_view = view
			return id
	return -1

## One Analyze conversion on the live Team-1 Research Center, independent of
## the current selection. The button's enabled state encodes Playing + core
## presence; the sim stays the final validator for ownership, completion and
## Crystals.
func _on_analyze_pressed() -> void:
	if not _playing():
		return
	var core_id := _research_center_id()
	if core_id > 0:
		_pressed_cost = _analyze_cost
		GrusBridge.analyze(core_id)

func _on_idle_pressed() -> void:
	if _shutting_down:
		return
	var economy: Dictionary = GrusBridge.economy_snapshot()
	var ids: PackedInt32Array = economy.get("idle_worker_ids", PackedInt32Array())
	if ids.is_empty():
		return
	if _idle_cursor >= ids.size():
		_idle_cursor = 0
	var worker_id := int(ids[_idle_cursor])
	_idle_cursor += 1
	selected_ids.clear()
	selected_ids.append(worker_id)
	selected_building_id = -1
	_set_enemy(-1)
	_apply_selection()
	var view := _unit_view(worker_id)
	if view != null:
		# The pitched camera looks north of where it stands: move its focus.
		_clamp_camera_to_map()
		var focus := _camera_focus()
		camera.position.x += view.global_position.x - focus.x
		camera.position.z += view.global_position.z - focus.y
		camera.reset_physics_interpolation()

## Tab goes down and back up, only during a match.
func _toggle_underground() -> void:
	if _session_phase != "Playing":
		return
	if _underground_open():
		_close_underground()
	else:
		_open_underground()

## The one way down: placement and any armed order end here.
func _open_underground() -> void:
	_cancel_placement()
	_armed_order = ""
	_clear_right_gesture()
	_left_pressed = false
	_hud.clear_refusal()
	_hud.set_underground_open(true)
	_underground.open()
	_ug_last_tick = -1
	_refresh_tick_snapshots()

func _underground_open() -> bool:
	return _underground.visible

func _close_underground() -> void:
	if _underground_open():
		_underground.close()
		_hud.set_underground_open(false)

## The underground and reinforcement snapshots only change inside a fixed
## tick, and the underground's buttons with the phase; only the depth badge,
## the open screen and the Defense tray read them.
func _refresh_tick_snapshots() -> void:
	var tick := int(GrusBridge.sim_tick())
	if tick == _ug_last_tick and _session_phase == _ug_last_phase:
		return
	_ug_last_tick = tick
	_ug_last_phase = _session_phase
	var snap: Dictionary = GrusBridge.underground_snapshot()
	_hud.refresh_underground(int(snap.get("depth", 0)))
	if _underground_open():
		_hud.refresh_underground_view(snap, _playing())
	_hud.refresh_reinforcement(GrusBridge.reinforcement_snapshot())

## One paid excavation intent; the sim owns the single-dig rule and
## affordability.
func _on_excavate_requested() -> void:
	if not _playing():
		return
	_pressed_cost = GrusBridge.underground_snapshot().get("next_cost", {})
	GrusBridge.excavate()

## One city-wide reinforcement intent; Rust owns affordability and the step
## limit, and the refusal names what is missing.
func _on_reinforce_requested() -> void:
	var revision := int(GrusBridge.command_feedback_revision())
	if not _playing() or revision == _reinforce_queued_revision:
		return
	_pressed_cost = GrusBridge.reinforcement_snapshot().get("cost", {})
	if GrusBridge.reinforce():
		_reinforce_queued_revision = revision

## An eligible empty-slot intent carries the kind with its 1-based level and
## 0-based slot; Rust revalidates everything authoritatively.
func _on_room_requested(level: int, slot: int, kind: String) -> void:
	if not _playing() or kind == "":
		return
	_pressed_cost = _rooms.get(kind, {})
	GrusBridge.build_room(level, slot, kind)
