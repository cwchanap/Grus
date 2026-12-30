extends CanvasLayer

## The HUD's thin facade: the controller reads each snapshot once a frame and
## this hands it to the views. It holds no gameplay state.

const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RefusalToast := preload("res://scripts/hud/refusal_toast.gd")
## The minimap's size while the underground screen is up.
const COMPACT_MINIMAP := 0.75

@onready var top_bar = $TopBar
@onready var bottom_bar = $BottomBar
@onready var build_tray = $CityHud/BuildTray
@onready var hover_card = $CityHud/HoverCard
@onready var placement_hint = $CityHud/PlacementHint
@onready var toast = $RefusalToast
@onready var session = $Session
@onready var _underground_view = $Underground
@onready var _city_hud: Control = $CityHud
@onready var _incoming_glow: Control = $IncomingGlow
@onready var _frost: TextureRect = $Atmosphere/FrostOverlay
@onready var _vignette: TextureRect = $Vignette
@onready var _minimap_frame: Panel = $MinimapFrame
@onready var _minimap: Control = $Minimap

var _economy: Dictionary = {}
var _research_points := 0.0
var _research_target := 0.0
## This frame's figures for the Result screen.
var _stats: Dictionary = {}
var _placement_kind := ""
var _phase := ""
var _victory := false
## The match just ended: Result opens once this frame's last figures are in.
var _result_due := false
var _underground := false

func _ready() -> void:
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	top_bar.setup(catalogue)
	bottom_bar.setup(catalogue)
	build_tray.setup(catalogue)
	hover_card.setup(catalogue)
	_research_target = float((catalogue.get("research", {}) as Dictionary).get("target_points", 0))
	build_tray.hovered.connect(hover_card.show_kind)
	_style_minimap_frame()
	_build_glow_textures()
	_build_vignette()

func refresh_economy(economy: Dictionary) -> void:
	_economy = economy
	top_bar.refresh_economy(economy)
	bottom_bar.refresh_economy(economy)
	_frost.visible = float(economy.get("surface_efficiency", 1.0)) < 1.0 and _phase != "Result"
	_stats["population"] = int(economy.get("population_used", 0))
	_stats["population_cap"] = int(economy.get("population_cap", 0))
	_stats["crystals"] = int(economy.get("crystals", 0))

func refresh_wave(wave: Dictionary) -> void:
	top_bar.wave.refresh(wave)
	bottom_bar.refresh_wave(wave)
	var zones := (wave.get("incoming_zones", []) as Array).map(
		func(zone: Dictionary) -> String: return str(zone.get("name", "")))
	for edge: Control in _incoming_glow.get_children():
		edge.visible = zones.has(str(edge.name))
	_minimap.set_wave_snapshot(wave)
	if _phase == "Start":
		session.setup({"prep_seconds": float(wave.get("timer_total_seconds", 0.0)),
			"research_target": _research_target})
	_stats["wave"] = int(wave.get("wave", 0))
	_stats["elapsed_seconds"] = float(wave.get("elapsed_seconds", 0.0))

func refresh_research(research: Dictionary, playing: bool, core_available: bool) -> void:
	_research_points = float(research.get("points", 0.0))
	top_bar.refresh_research(research, playing, core_available)
	_stats["research_ratio"] = _research_points / maxf(_research_target, 1.0)
	if _result_due:
		_result_due = false
		session.show_result(_victory, _stats)

## `health_ratio` is below 0 when no Research Center is in view.
func refresh_core(health_ratio: float, under_attack: bool) -> void:
	top_bar.research.refresh_core(health_ratio, under_attack)

func refresh_underground(depth: int) -> void:
	bottom_bar.refresh_underground(depth)

func refresh_underground_view(underground: Dictionary, playing: bool) -> void:
	_underground_view.refresh(underground, _economy, playing)

## The reinforcement read: the Defense tray's button and the hover card's
## page (and live Wall/Gate health) share it.
func refresh_reinforcement(reinforcement: Dictionary) -> void:
	build_tray.refresh_reinforcement(reinforcement)
	# The price is fresher than the affordability read above it: re-run the
	# tray so disc, chip and arrow read this stock against this price.
	build_tray.refresh(_economy, _research_points, _placement_kind)
	hover_card.refresh_reinforcement(reinforcement)

## `selection` as SelectionView.show_selection takes it; `producer` is the
## selected, finished producer's kind or ""; `placing` is a building in hand.
func refresh_selection(selection: Dictionary, producer: String, producer_id: int,
		placing := false) -> void:
	build_tray.set_producer(producer, producer_id if producer != "" else -1, placing)
	bottom_bar.selection.set_tray(build_tray.left_edge(),
		producer != "" and build_tray.showing() != "training")
	bottom_bar.selection.show_selection(selection, _economy)

func refresh_orders(armed_order: String, playing: bool) -> void:
	bottom_bar.selection.set_armed(armed_order, playing)

func refresh_placement(placement_kind: String) -> void:
	if placement_kind != _placement_kind:
		_placement_kind = placement_kind
		if placement_kind == "":
			placement_hint.clear()
		else:
			placement_hint.name_pill(placement_kind)
	build_tray.refresh(_economy, _research_points, placement_kind)
	if _pointer_on_tray():
		placement_hint.clear()

## The ghost's screen rect, and why it cannot go there (empty when it can).
func show_placement_hint(footprint: Rect2, message: Array, reject_code: int,
		cost: Dictionary) -> void:
	# Right after a card press the hint would sit on the cards.
	if _pointer_on_tray():
		return
	var parts: Array[Dictionary] = []
	if reject_code >= 0:
		parts = RefusalToast.describe(message, reject_code, cost, _economy)
	placement_hint.show_at(footprint, parts)
	# The hint draws after the tray, so a pointer merely beside the
	# reinforcement button or its price chip can still park the pill, the
	# cross or the reason over them.
	for rect: Rect2 in build_tray.reinforce_rects():
		for part: Control in [placement_hint.pill, placement_hint.cross,
				placement_hint.reason]:
			if part.visible and rect.intersects(part.get_global_rect()):
				placement_hint.clear()
				return

func hide_placement_hint() -> void:
	placement_hint.clear()

func _pointer_on_tray() -> bool:
	return build_tray.covers(build_tray.get_global_mouse_position())

## An order was refused: what is missing as pictures, else the sentence.
func refuse(message: Array, reject_code: int, cost: Dictionary = {}) -> void:
	toast.refuse(RefusalToast.describe(message, reject_code, cost, _economy))

## A refusal the controller words itself; `text` has a strings.csv row.
func refuse_text(text: String) -> void:
	var parts: Array[Dictionary] = [{"text": tr(text)}]
	toast.refuse(parts)

func clear_refusal() -> void:
	toast.clear()

## A friendly building took a hit: ping its cell on the minimap.
func friendly_building_hit(cell: Vector2) -> void:
	_minimap.ping_friendly_hit(cell)

## Back to a fresh match: nothing refused, the City tab.
func reset() -> void:
	_minimap.clear_pings()
	build_tray.reset()
	toast.clear()
	placement_hint.clear()

## Result owns the screen, so the match HUD goes; Start and Pause cover it.
func show_phase(phase: String, winner_team: int) -> void:
	_phase = phase
	_result_due = phase == "Result"
	_victory = winner_team == 1
	match phase:
		"Start":
			session.show_start()
		"Paused":
			session.show_pause()
		"Playing":
			session.hide_all()
	_show_city()
	for node: CanvasItem in [top_bar, _minimap_frame, _minimap, _incoming_glow]:
		node.visible = _phase != "Result"
	if _phase == "Result":
		_frost.visible = false
		toast.clear()

## The underground screen takes the city's HUD and keeps a smaller minimap in
## the corner.
func set_underground_open(open: bool) -> void:
	_underground = open
	_show_city()
	var factor := Vector2.ONE * (COMPACT_MINIMAP if open else 1.0)
	for node: Control in [_minimap_frame, _minimap]:
		# Shrinks toward the screen's bottom-left corner.
		node.pivot_offset = Vector2(-node.position.x,
			node.get_viewport_rect().size.y - node.position.y)
		node.scale = factor

## The bottom bar draws over the minimap, so it sits outside CityHud.
func _show_city() -> void:
	for node: CanvasItem in [_city_hud, bottom_bar]:
		node.visible = _phase != "Result" and not _underground

func _style_minimap_frame() -> void:
	var box := StyleBoxFlat.new()
	box.bg_color = Color("070c12")
	box.border_color = Color("6b8296")
	box.set_border_width_all(3)
	box.set_corner_radius_all(8)
	box.shadow_color = Color("111a23")
	box.shadow_size = 2
	_minimap_frame.add_theme_stylebox_override("panel", box)

## One amber gradient per screen edge, faded inward; only the zone names in
## the live wave snapshot show them.
func _build_glow_textures() -> void:
	var directions := {
		"North": [Vector2(0.5, 0.0), Vector2(0.5, 1.0)],
		"South": [Vector2(0.5, 1.0), Vector2(0.5, 0.0)],
		"West": [Vector2(0.0, 0.5), Vector2(1.0, 0.5)],
		"East": [Vector2(1.0, 0.5), Vector2(0.0, 0.5)],
	}
	for direction in directions:
		var gradient := Gradient.new()
		gradient.set_color(0, Color(0.96, 0.58, 0.16, 0.45))
		gradient.set_color(1, Color(0.96, 0.58, 0.16, 0.0))
		var texture := GradientTexture2D.new()
		texture.gradient = gradient
		texture.width = 64
		texture.height = 64
		texture.fill = GradientTexture2D.FILL_LINEAR
		texture.fill_from = directions[direction][0]
		texture.fill_to = directions[direction][1]
		(_incoming_glow.get_node(direction) as TextureRect).texture = texture

## Always-on unobtrusive vignette: it darkens the screen corners only.
func _build_vignette() -> void:
	var gradient := Gradient.new()
	gradient.set_color(0, Color(0.01, 0.02, 0.04, 0.0))
	gradient.set_color(1, Color(0.01, 0.02, 0.04, 0.52))
	gradient.add_point(0.55, Color(0.01, 0.02, 0.04, 0.0))
	var texture := GradientTexture2D.new()
	texture.gradient = gradient
	texture.width = 256
	texture.height = 144
	texture.fill = GradientTexture2D.FILL_RADIAL
	texture.fill_from = Vector2(0.5, 0.5)
	texture.fill_to = Vector2(1.0, 0.5)
	_vignette.texture = texture
