extends Control

## Minimap: a W×H ImageTexture of the Team-1 fog states (1 px per cell),
## refreshed from the bridge only when the sim visibility revision changes.
## Overlay drawing reads the live scene views: friendly unit/building
## markers always, enemy markers only while their view is visible in tree,
## explored standalone resource markers, plus the camera viewport. Clicks
## recenter the existing camera; they never issue gameplay commands and the
## minimap owns no gameplay state.

const COLOR_UNEXPLORED := Color(0.05, 0.06, 0.09)
const COLOR_EXPLORED := Color(0.17, 0.2, 0.27)
const COLOR_VISIBLE := Color(0.5, 0.57, 0.64)
const FRIENDLY_COLOR := Color(0.3, 0.6, 1.0)
const ENEMY_COLOR := Color(1.0, 0.35, 0.3)
const RESOURCE_COLOR := Color(0.95, 0.8, 0.3)
const CAMERA_COLOR := Color(1, 1, 1, 0.85)
const WAVE_PING_COLOR := Color(1.0, 0.82, 0.32, 0.9)
const HIT_PING_COLOR := Color(1.0, 0.45, 0.3, 0.95)
## A friendly building hit pings for this long; hits within MERGE_CELLS of a
## live ping refresh it instead of stacking a new ring.
const HIT_PING_SECONDS := 4.0
const HIT_PING_MERGE_CELLS := 6.0

## Live marker counts for smoke/telemetry reads.
var friendly_marker_count := 0
var enemy_marker_count := 0
var resource_marker_count := 0
var incoming_ping_points := PackedVector2Array()
## Opt-in smoke instrumentation (off in production): when true, _draw also
## records the exact control-local marker positions and fog texture rect it
## submitted — what is actually displayed, not just the map-space marker
## arrays behind it. While false the redraw allocates and fills nothing
## extra.
var debug_draw_telemetry := false
var debug_marker_draw_points := {
	"friendly": PackedVector2Array(),
	"enemy": PackedVector2Array(),
	"resource": PackedVector2Array(),
}
## The texture RID and rect actually submitted to draw_texture_rect on the
## last _draw — invalid/empty when no fog texture was drawn, so a null
## _texture can never masquerade as a displayed one.
var debug_fog_draw_texture_rid := RID()
var debug_fog_draw_rect := Rect2()

var _revision := -1
var _image: Image
var _texture: ImageTexture
## Cached authored map shape from the static layout snapshot — every
## pixel/cell mapping below derives from it, read once at ready.
var _map_width := 0
var _map_height := 0
var _friendly_points := PackedVector2Array()
var _enemy_points := PackedVector2Array()
var _resource_points := PackedVector2Array()
var _wave_snapshot: Dictionary = {}
var _hit_pings: Array[Dictionary] = []

@onready var _camera: Camera3D = get_node("../../Camera3D")

func _ready() -> void:
	var layout: Dictionary = GrusBridge.map_layout_snapshot()
	_map_width = int(layout.get("width", 0))
	_map_height = int(layout.get("height", 0))
	assert(_map_width > 0 and _map_height > 0,
		"map_layout_snapshot must carry positive dimensions")
	_image = Image.create(_map_width, _map_height, false, Image.FORMAT_RGB8)
	_texture = ImageTexture.create_from_image(_image)

## The battlefield controller pushes the same wave_snapshot it renders on
## the HUD each frame, so the minimap never calls the bridge itself and the
## pings and HUD text share one read — they can never disagree.
func set_wave_snapshot(wave: Dictionary) -> void:
	_wave_snapshot = wave

## Presentation only: a friendly building was hit at this map cell.
func ping_friendly_hit(cell: Vector2) -> void:
	var until := Time.get_ticks_msec() + int(HIT_PING_SECONDS * 1000.0)
	for ping in _hit_pings:
		if (ping["cell"] as Vector2).distance_to(cell) <= HIT_PING_MERGE_CELLS:
			ping["until"] = until
			return
	_hit_pings.append({"cell": cell, "until": until})

## A restarted match must not show the last match's attack locations.
func clear_pings() -> void:
	_hit_pings.clear()

func _process(_delta: float) -> void:
	var revision := int(GrusBridge.visibility_revision())
	# A rejected payload skips this frame's marker/redraw work too: in
	# builds without assertions the push_error is the only signal, so the
	# stale bitmap must not keep presenting as current.
	if revision != _revision and not _apply_visibility(revision):
		return
	_refresh_markers()
	queue_redraw()

## Applies one visibility revision to the fog bitmap. A nonnegative payload
## must carry this revision on the cached map shape — width, height and the
## packed state count — before any pixel write or `_revision` record, so a
## stale or foreign snapshot stays unconsumed and the next frame retries
## instead of acknowledging a revision the bitmap never drew. Returns
## false on validation mismatch so the caller skips this frame's draws.
func _apply_visibility(revision: int) -> bool:
	if revision < 0:
		# No visibility state (visibility-free benchmark): plain terrain.
		_image.fill(COLOR_VISIBLE)
		_texture.update(_image)
		_revision = revision
		return true
	var snap: Dictionary = GrusBridge.visibility_snapshot()
	var snap_revision := int(snap.get("revision", -1))
	var width := int(snap.get("width", -1))
	var height := int(snap.get("height", -1))
	var states: PackedInt32Array = snap.get("states", PackedInt32Array())
	if snap_revision != revision or width != _map_width or height != _map_height \
			or states.size() != _map_width * _map_height:
		push_error("minimap visibility payload mismatch: expected revision %d on a %dx%d map (%d states); got revision %d on %dx%d (%d states)" % [
			revision, _map_width, _map_height, _map_width * _map_height,
			snap_revision, width, height, states.size()])
		assert(false, "minimap visibility payload does not match the cached map layout")
		return false
	_paint_states(states)
	_revision = revision
	return true

func _paint_states(states: PackedInt32Array) -> void:
	var x := 0
	var y := 0
	for value in states:
		match value:
			2:
				_image.set_pixel(x, y, COLOR_VISIBLE)
			1:
				_image.set_pixel(x, y, COLOR_EXPLORED)
			_:
				_image.set_pixel(x, y, COLOR_UNEXPLORED)
		x += 1
		if x >= _map_width:
			x = 0
			y += 1
	_texture.update(_image)

func _refresh_markers() -> void:
	_friendly_points.clear()
	_enemy_points.clear()
	_resource_points.clear()
	incoming_ping_points.clear()
	# The controller pushes the same snapshot it renders on the HUD — one
	# bridge read per frame, and the timer owns the gate: show only the
	# first six simulated seconds of the warning.
	if float(_wave_snapshot.get("seconds_remaining", 0.0)) >= 24.0:
		for zone in _wave_snapshot.get("incoming_zones", []):
			incoming_ping_points.append(Vector2(
				float(zone.get("anchor_x", -1)),
				float(zone.get("anchor_y", -1))))
	for node in get_tree().get_nodes_in_group("unit_views"):
		_add_marker(node)
	for node in get_tree().get_nodes_in_group("building_views"):
		_add_marker(node)
	for node in get_tree().get_nodes_in_group("resource_views"):
		var view := node as Node3D
		if view != null and view.is_visible_in_tree():
			_resource_points.append(_point_of(view))
	friendly_marker_count = _friendly_points.size()
	enemy_marker_count = _enemy_points.size()
	resource_marker_count = _resource_points.size()

## Friendly views always mark; enemy views only while presented (a hidden
## enemy view must never become a minimap marker).
func _add_marker(node: Node) -> void:
	var view := node as Node3D
	if view == null:
		return
	var team := int(node.get_meta("team_id", -1))
	if team == 1:
		_friendly_points.append(_point_of(view))
	elif view.is_visible_in_tree():
		_enemy_points.append(_point_of(view))

func _point_of(view: Node3D) -> Vector2:
	return Vector2(
		clampf(view.global_position.x, 0.0, float(_map_width) - 1.0),
		clampf(view.global_position.z, 0.0, float(_map_height) - 1.0))

func _draw() -> void:
	var fog_rect := Rect2(Vector2.ZERO, size)
	if _texture != null:
		draw_texture_rect(_texture, fog_rect, false)
	# Markers are circles while positions stretch per axis, so the radius
	# follows the smaller of the two cell scales — a non-4:3 frame can
	# never draw a dot that spills its cell on the tight axis.
	var unit := maxf(minf(size.x / float(_map_width), size.y / float(_map_height)), 0.1)
	for point in _resource_points:
		draw_circle(_cell_to_local(point), 1.5 * unit, RESOURCE_COLOR)
	for point in _enemy_points:
		draw_circle(_cell_to_local(point), 2.0 * unit, ENEMY_COLOR)
	for point in _friendly_points:
		draw_circle(_cell_to_local(point), 2.0 * unit, FRIENDLY_COLOR)
	# Opt-in telemetry only: a record pass over the same pure _cell_to_local
	# mapping the draw calls just used, so the recorded positions are exactly
	# what was submitted — and the fog rect/RID record what draw_texture_rect
	# was actually handed (nothing when _texture is null). Production
	# redraws skip it entirely.
	if debug_draw_telemetry:
		if _texture != null:
			debug_fog_draw_texture_rid = _texture.get_rid()
			debug_fog_draw_rect = fog_rect
		else:
			debug_fog_draw_texture_rid = RID()
			debug_fog_draw_rect = Rect2()
		debug_marker_draw_points["resource"] = _marker_locals(_resource_points)
		debug_marker_draw_points["enemy"] = _marker_locals(_enemy_points)
		debug_marker_draw_points["friendly"] = _marker_locals(_friendly_points)
	for point in incoming_ping_points:
		var local := _cell_to_local(point)
		draw_circle(local, 1.6 * unit, WAVE_PING_COLOR)
		draw_arc(local, 5.0 * unit, 0.0, TAU, 20, WAVE_PING_COLOR, 1.0)
	var now := Time.get_ticks_msec()
	_hit_pings = _hit_pings.filter(func(ping): return int(ping["until"]) > now)
	for ping in _hit_pings:
		var local := _cell_to_local(ping["cell"])
		var pulse := fmod(float(now) / 1000.0, 1.0)
		draw_arc(local, (3.0 + 5.0 * pulse) * unit, 0.0, TAU, 20, HIT_PING_COLOR, 1.5)
	var corners := _camera_ground_corners()
	if corners.size() == 4:
		var local_corners := PackedVector2Array()
		for corner in corners:
			local_corners.append(_cell_to_local(corner))
		draw_polyline(local_corners + PackedVector2Array([local_corners[0]]), CAMERA_COLOR, 1.0)

## The W×H world bitmap is stretched across the whole control; tests and
## clicks convert cells with the same normalized scale, preserving the
## one-bitmap-pixel-per-cell mapping at any framed size.
func _cell_to_local(point: Vector2) -> Vector2:
	return Vector2(point.x / _map_width * size.x, point.y / _map_height * size.y)

## Control-local positions for a marker set — the telemetry record pass,
## identical to what the draw loops submit through _cell_to_local.
func _marker_locals(points: PackedVector2Array) -> PackedVector2Array:
	var locals := PackedVector2Array()
	locals.resize(points.size())
	for i in points.size():
		locals[i] = _cell_to_local(points[i])
	return locals

## A map-space point (world x/z, i.e. cell coordinates) in this control's
## global canvas coordinates — the same normalized mapping _cell_to_local
## uses, exposed for real-input click probes. The Control's global
## transform carries any canvas scale/rotation the rect-origin shortcut
## would drop.
func cell_to_global(cell: Vector2) -> Vector2:
	return get_global_transform() * _cell_to_local(cell)

## The camera frustum's intersection with the ground plane, minimap-space.
func _camera_ground_corners() -> PackedVector2Array:
	var viewport_size := get_viewport().get_visible_rect().size
	var corners := PackedVector2Array()
	for screen_point in [Vector2.ZERO, Vector2(viewport_size.x, 0.0), viewport_size, Vector2(0.0, viewport_size.y)]:
		var origin := _camera.project_ray_origin(screen_point)
		var direction := _camera.project_ray_normal(screen_point)
		if absf(direction.y) < 0.0001:
			continue
		var distance := -origin.y / direction.y
		if distance < 0.0:
			continue
		var hit := origin + direction * distance
		corners.append(Vector2(
			clampf(hit.x, 0.0, float(_map_width) - 1.0),
			clampf(hit.z, 0.0, float(_map_height) - 1.0)))
	return corners

func _gui_input(event: InputEvent) -> void:
	var click := event as InputEventMouseButton
	if click == null or click.button_index != MOUSE_BUTTON_LEFT or not click.pressed:
		return
	var map_size := size.max(Vector2.ONE)
	var cell := Vector2i(
		clampi(int(click.position.x / map_size.x * _map_width), 0, _map_width - 1),
		clampi(int(click.position.y / map_size.y * _map_height), 0, _map_height - 1))
	# The camera is pitched down, so its position is not its viewed ground
	# point: shift the camera by the difference between the clicked cell and
	# where the viewport-center ray currently hits the ground. The center
	# ray is computed from the logical transform — `project_ray_*` read the
	# physics-interpolated transform, which lags a fresh jump by a frame.
	var forward := -_camera.global_transform.basis.z.normalized()
	if absf(forward.y) >= 0.0001:
		var hit := _camera.global_position + forward * (-_camera.global_position.y / forward.y)
		_camera.position.x += (cell.x + 0.5) - hit.x
		_camera.position.z += (cell.y + 0.5) - hit.z
		_camera.reset_physics_interpolation()
	accept_event()
