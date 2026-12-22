extends CanvasLayer

## Presentation-only HUD view attached directly to the existing HUD
## CanvasLayer. The battlefield controller stays the one owner of selection,
## session, snapshots and command feedback: it reads the read-only bridge
## snapshots once per frame and hands them to these render calls. This script
## caches no snapshot and never issues a command; the one static catalogue
## read in _ready exists only to render fixed display text and tooltips.

const HudHelpers := preload("res://scripts/hud_helpers.gd")

@onready var wave_label: RichTextLabel = $WaveLabel
@onready var wave_warning: RichTextLabel = $WaveWarning
@onready var wave_ring: Control = $WaveRing
@onready var wave_clock: TextureRect = $WaveRing/ClockIcon
@onready var wave_number_label: Label = $WaveRing/WaveNumber
@onready var incoming_glow: Control = $IncomingGlow
@onready var research_panel: Panel = $ResearchPanel
@onready var rc_alert: Panel = $RcAlert
@onready var rc_alert_label: Label = $RcAlert/RcAlertLabel
@onready var rc_health_bar: ProgressBar = $RcAlert/RcHealthBar
@onready var research_bar: ProgressBar = $ResearchPanel/ResearchBar
@onready var research_label: Label = $ResearchPanel/ResearchLabel
@onready var research_markers: RichTextLabel = $ResearchPanel/ResearchMarkers
@onready var research_icon: TextureRect = $ResearchPanel/ResearchIcon
@onready var analyze_button: Button = $ResearchPanel/AnalyzeButton
@onready var economy_label: RichTextLabel = $EconomyPanel/EconomyLabel
@onready var economy_panel: Panel = $EconomyPanel
@onready var command_panel: Panel = $CommandPanel
@onready var command_status: Label = $CommandStatus
@onready var wave_panel: Panel = $WavePanel
@onready var heat_bar: ProgressBar = $EconomyPanel/HeatBar
@onready var cold_chip: RichTextLabel = $EconomyPanel/ColdChip
@onready var idle_button: Button = $EconomyPanel/IdleButton
@onready var selection_label: Label = $SelectionPanel/SelectionLabel
@onready var selection_name: Label = $SelectionPanel/SelectionName
@onready var selection_panel: Panel = $SelectionPanel
@onready var portrait_icon: TextureRect = $SelectionPanel/PortraitIcon
@onready var health_bar: ProgressBar = $SelectionPanel/HealthBar
@onready var health_label: Label = $SelectionPanel/HealthLabel
@onready var carry_bar: ProgressBar = $SelectionPanel/CarryBar
@onready var carry_label: RichTextLabel = $SelectionPanel/CarryLabel
@onready var queue_sockets: Container = $SelectionPanel/QueueSockets
@onready var session_panel: Panel = $SessionPanel
@onready var session_label: Label = $SessionPanel/SessionLabel
@onready var language_picker: Control = $SessionPanel/LanguagePicker
@onready var session_emblem: TextureRect = $SessionPanel/SessionEmblem
@onready var session_title: Label = $SessionPanel/SessionTitle
@onready var session_subtitle: Label = $SessionPanel/SessionSubtitle
@onready var controls_label: RichTextLabel = $SessionPanel/ControlsLabel
@onready var objectives: VBoxContainer = $SessionPanel/Objectives
@onready var survive_detail: Label = $SessionPanel/Objectives/Survive/Text/Detail
@onready var research_detail: Label = $SessionPanel/Objectives/Research/Text/Detail
@onready var session_backdrop: Control = $SessionBackdrop
@onready var start_art: TextureRect = $SessionBackdrop/StartArt
## Snow and drifting fog over the Start key art (weather.tscn).
@onready var start_weather: Control = $SessionBackdrop/StartWeather
@onready var session_dim: ColorRect = $SessionBackdrop/Dim
@onready var result_banner: TextureRect = $SessionBackdrop/ResultBanner
@onready var result_title: Label = $SessionBackdrop/ResultTitle
@onready var result_bar: Panel = $ResultBar
@onready var result_stats: RichTextLabel = $ResultBar/ResultStats
@onready var frost_overlay: TextureRect = $Atmosphere/FrostOverlay
@onready var vignette: TextureRect = $Vignette
@onready var start_button: Button = $SessionPanel/StartButton
@onready var story_button: Button = $SessionPanel/StoryButton
@onready var resume_button: Button = $SessionPanel/ResumeButton
@onready var restart_button: Button = $SessionPanel/RestartButton
@onready var quit_button: Button = $SessionPanel/QuitButton
@onready var underground_button: Button = $UndergroundButton
@onready var pause_button: Button = $PauseButton
@onready var _build_grid: Container = $CommandPanel/BuildGrid
@onready var _build_heading: Label = $CommandPanel/BuildHeading
@onready var _back_button: Button = $CommandPanel/BackButton
@onready var _root_row: Container = $CommandPanel/RootRow
@onready var _city_button: Button = $CommandPanel/RootRow/CityButton
@onready var _defense_button: Button = $CommandPanel/RootRow/DefenseButton
@onready var _train_grid: Container = $CommandPanel/RootRow/TrainGrid
@onready var _order_grid: Container = $CommandPanel/OrderGrid
@onready var minimap_frame: Panel = $MinimapFrame
@onready var _minimap: Control = $Minimap
## Static research tuning, cached once from the catalogue's "research" block
## for the bar's maximum; live points/rate/ETA arrive per frame through
## refresh_research_controls — never a mirrored mutable copy.
var _research_target_points := 0
var _banner_cache: Dictionary = {}
## Static catalogue milestones: the two tower unlock thresholds plus the
## `RESEARCH_WAVE_BOOST_PERCENT` wave-growth point total. Live reached state
## is a per-frame comparison, never a stored flag.
var _research_marker_entries: Array[Dictionary] = []
## Static catalogue rows (price/time/HP/combat/producer), read once for
## display text and tooltips; live values keep arriving per frame.
var _unit_entries: Dictionary = {}
var _building_entries: Dictionary = {}
var _carry_limit := 0
## Static catalogue builder cap beside the live `builder_count`; the HUD
## only formats the Rust snapshot with it.
var _max_builders_per_site := 0
var _producer_kinds: Array[String] = []
## Five queue sockets plus one overflow chip, built once and reused; the
## live FIFO arrives through the selected building's read-only snapshot.
const QUEUE_SOCKET_COUNT := 5
## Normalized centers of the two shipped banners' painted cloth, measured
## from the PNGs themselves: the readable title must sit on each cloth, not
## on the shared TextureRect box (the cloths sit at different heights).
const RESULT_TITLE_ANCHORS := {
	"victory": Vector2(0.5, 0.575),
	"defeat": Vector2(0.5, 0.525),
}
const STORY_FONT_SIZE := 20
## One shared backdrop alpha: Pause keeps the neutral wash, while Result tints
## it with the outcome cloth's own warm/cold vocabulary.
const SESSION_DIM_COLOR := Color(0.02, 0.03, 0.05, 0.5)
const RESULT_DIM_TINTS := {
	"victory": Color(0.03, 0.11, 0.14, 0.5),
	"defeat": Color(0.16, 0.035, 0.03, 0.5),
}
## The wave card's tooltip keeps the full incoming names as a second pointer
## surface. The visible warning row and the readout's accessible description
## carry the same snapshot-derived wording without hover.
## The inline clock icon plus its trailing space, for the exact/compact wave
## index decision only.
const WAVE_ICON_WIDTH := 22.0
var _socket_panels: Array[Panel] = []
var _socket_icons: Array[TextureRect] = []
var _socket_times: Array[Label] = []
var _socket_progress: Array[ProgressBar] = []
var _queue_overflow: Label
## Socket plates: empties keep a hand-built recessed square; queued jobs keep
## the theme's painted square Tile normal style, while the active FIFO head
## owns a flat bright-edged cell with its own dark timer backing so its
## portrait never reads as one more queued frame.
var _socket_empty_style := StyleBoxFlat.new()
var _socket_queued_style: StyleBox
var _socket_head_style := StyleBoxFlat.new()
var _socket_time_chip := StyleBoxFlat.new()
## Last producer kind the train grid was filtered for, so visibility only
## changes when the selection context does.
var _train_producer_kind := "<unset>"
## One transparent panel style for the Start/Result art screens; Paused keeps
## the themed plate.
var _transparent_panel := StyleBoxEmpty.new()
## Result-bar values are copied only from the per-frame read-only snapshots
## that already drive the live HUD; no derived or invented match statistics.
var _result_wave_text := ""
var _result_research_text := ""
var _result_population_text := ""
var _result_crystals_text := ""
var _result_time_text := ""
## The scene's controls strip, kept as the translation key with its
## `{attack}`, `{stop}` and `{camera}` key blanks.
var _controls_template := ""
## Catalogue rows behind the research card's one-time texts, re-rendered when
## the language changes.
var _analyze_crystals := 0
var _analyze_gain := 0
## Settled Result phase flag from refresh_session: per-frame refreshers that
## re-assert visibility (the frost overlay) gate on it so the outcome
## composition stays uncovered.
var _result_phase := false
## Pause owns a compact, centered card; Start and Result keep the scene's full
## composition. The untouched rects are captured once so every non-Paused
## phase restores them exactly.
## The authored layout size; project.godot stretches larger windows from it.
const DESIGN_VIEWPORT := Vector2(1280, 720)
const PAUSE_CARD_SIZE := Vector2(360, 208)
var _start_card_rect := Rect2()
var _start_label_rect := Rect2()
var _start_resume_rect := Rect2()
var _start_label_font := 0
var _pause_layout := false

func _ready() -> void:
	_controls_template = controls_label.text
	_start_card_rect = Rect2(session_panel.position, session_panel.size)
	_start_label_rect = Rect2(session_label.position, session_label.size)
	_start_resume_rect = Rect2(resume_button.position, resume_button.size)
	_start_label_font = session_label.get_theme_font_size("font_size")
	# The controller refreshes the session HUD only when the phase or winner
	# changes, so a live resize reaches the Pause card through the viewport.
	get_viewport().size_changed.connect(_on_viewport_resized)
	var research_progress_icon := HudHelpers.icon_for_kind("status", "ResearchProgress")
	research_icon.texture = research_progress_icon
	research_icon.visible = research_progress_icon != null
	var catalogue: Dictionary = GrusBridge.catalogue_snapshot()
	var buildings: Dictionary = catalogue.get("buildings", {})
	var units: Dictionary = catalogue.get("units", {})
	var research_catalogue: Dictionary = catalogue.get("research", {})
	_building_entries = buildings
	_unit_entries = units
	_carry_limit = int(catalogue.get("carry_limit", 0))
	_max_builders_per_site = int(catalogue.get("max_builders_per_site", 0))
	_producer_kinds = HudHelpers.producer_kinds(units)
	_build_common_tiles(buildings, units)
	_city_button.icon = HudHelpers.icon_for_kind("buildings", "ResearchCenter")
	_defense_button.icon = HudHelpers.icon_for_kind("buildings", "GunTurret")
	for button in [_city_button, _defense_button]:
		button.add_theme_constant_override("icon_max_width", 32)
	_build_order_tiles()
	_watch_tile_tooltips()
	_build_queue_sockets()
	wave_clock.texture = HudHelpers.icon_for_kind("status", "WaveCountdown")
	_build_glow_textures()
	_build_vignette()
	_research_target_points = int(research_catalogue.get("target_points", 0))
	for marker_kind in ["FlameTower", "CrystalLance"]:
		var marker_entry: Dictionary = buildings.get(marker_kind, {})
		var points := int(marker_entry.get("unlock_points", 0))
		var icon := HudHelpers.icon_for_kind("buildings", marker_kind)
		if points > 0 and icon != null:
			# English here; translated when drawn.
			_research_marker_entries.append({
				"label": HudHelpers.display_name(marker_kind),
				"short": "Flame" if marker_kind == "FlameTower" else "Lance",
				"points": points,
				"icon": icon.resource_path,
			})
	var wave_growth_points := int(research_catalogue.get("wave_growth_points", 0))
	var wave_icon := HudHelpers.icon_for_kind("status", "IncomingZone")
	if wave_growth_points > 0 and wave_icon != null:
		_research_marker_entries.append({
			"label": "Wave growth",
			"short": "Wave",
			"points": wave_growth_points,
			"icon": wave_icon.resource_path,
		})
	var analyze_cost: Dictionary = research_catalogue.get("analyze_cost", {})
	_analyze_crystals = int(analyze_cost.get("crystals", 0))
	_analyze_gain = int(research_catalogue.get("analyze_gain_points", 0))
	research_bar.max_value = maxf(float(_research_target_points), 1.0)
	# The reflowed card keeps Analyze inside the research card while the Tab
	# drawer is open; a two-line label preserves the catalogue price/gain.
	analyze_button.add_theme_font_size_override("font_size", 12)
	analyze_button.icon = HudHelpers.icon_for_kind("status", "ResearchRate")
	analyze_button.add_theme_constant_override("icon_max_width", 20)
	pause_button.icon = HudHelpers.icon_for_kind("actions", "Pause")
	pause_button.add_theme_constant_override("icon_max_width", 30)
	pause_button.text = ""
	idle_button.icon = HudHelpers.icon_for_kind("status", "IdleWorkers")
	idle_button.add_theme_constant_override("icon_max_width", 22)
	# The Start, Paused and Result primary actions read as the mockup's bright
	# cyan call to action instead of the neutral steel button.
	var start_style := StyleBoxFlat.new()
	start_style.bg_color = Color(0.09, 0.62, 0.72, 1.0)
	start_style.border_color = Color(0.68, 0.98, 1.0, 1.0)
	start_style.set_border_width_all(2)
	start_style.set_corner_radius_all(4)
	start_style.shadow_color = Color(0.01, 0.03, 0.05, 0.9)
	start_style.shadow_size = 3
	start_style.shadow_offset = Vector2(0.0, 3.0)
	for button in [start_button, resume_button, restart_button]:
		for state in ["normal", "hover", "pressed"]:
			button.add_theme_stylebox_override(state, start_style)
	# One painted band behind the documented key instructions; the label stays
	# the single text source and only its Start-phase visibility applies.
	var controls_strip := StyleBoxFlat.new()
	controls_strip.bg_color = Color(0.04, 0.06, 0.08, 0.86)
	controls_strip.border_color = Color(0.3, 0.4, 0.47, 0.85)
	controls_strip.set_border_width_all(1)
	controls_strip.set_corner_radius_all(3)
	controls_strip.content_margin_left = 12.0
	controls_strip.content_margin_right = 12.0
	controls_strip.content_margin_top = 6.0
	controls_strip.content_margin_bottom = 6.0
	controls_label.add_theme_stylebox_override("normal", controls_strip)
	start_button.add_theme_font_size_override("font_size", 22)
	start_button.text = "START"
	resume_button.add_theme_font_size_override("font_size", 22)
	# The bright primary plate needs dark ink on every primary action: the
	# light theme ink only reaches 2.78:1 on this cyan. Focus gets a thick
	# white ring expanded outside the plate's cyan edge, so keyboard focus is
	# spatially distinct rather than a recolouring of that edge.
	var primary_focus := StyleBoxFlat.new()
	primary_focus.draw_center = false
	primary_focus.border_color = Color(0.98, 0.99, 1.0)
	primary_focus.set_border_width_all(3)
	primary_focus.set_corner_radius_all(7)
	primary_focus.set_expand_margin_all(4.0)
	for button in [start_button, resume_button, restart_button]:
		for state in ["font_color", "font_hover_color", "font_pressed_color",
				"font_hover_pressed_color", "font_focus_color"]:
			button.add_theme_color_override(state, Color(0.02, 0.05, 0.07))
		button.add_theme_stylebox_override("focus", primary_focus)
	restart_button.add_theme_font_size_override("font_size", 22)
	restart_button.text = "RESTART"
	quit_button.add_theme_font_size_override("font_size", 18)
	quit_button.text = "QUIT"
	_style_story_button()
	_render_static_texts()

## Every text built from a template, once at load and again when the language
## changes. Literal texts are translated by Godot itself, and the per-frame
## refreshers pick the new language up on their next pass.
func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_render_static_texts()

func _render_static_texts() -> void:
	_render_key_hints()
	_render_tile_texts()
	var target_text := _format_int(_research_target_points)
	research_panel.tooltip_text = tr("Research points toward the %s-point victory target") % target_text
	research_detail.text = tr("%s to win") % target_text
	var marker_tooltip := PackedStringArray()
	for marker in _research_marker_entries:
		marker_tooltip.append(tr("%s at %d research") % [tr(marker["label"]), marker["points"]])
	research_markers.tooltip_text = " · ".join(marker_tooltip)
	analyze_button.text = tr("Analyze\n%d→+%d") % [_analyze_crystals, _analyze_gain]
	analyze_button.tooltip_text = tr("Convert %d Crystals into %d research points") % [
		_analyze_crystals, _analyze_gain]
	# Deferred: the button reshapes its new word after this node hears of the
	# language change, and would stretch around the old one.
	_center_story_button.call_deferred()

## The controller binds WASD panning and Q/E orders by physical key position.
## Show the keycap those positions have in the active layout (AZERTY reads
## ZQSD/A/E); positions with empty or multi-character key names keep the
## one-character QWERTY fallback rather than overflowing the keycaps.
func _render_key_hints() -> void:
	var key_hints := HudHelpers.physical_key_hints()
	var q_text := str(key_hints["q"])
	var e_text := str(key_hints["e"])
	var attack_button := get_node("CommandPanel/OrderGrid/AttackMoveButton") as Button
	var stop_button := get_node("CommandPanel/OrderGrid/StopButton") as Button
	(attack_button.get_node("ShortcutBadge") as Label).text = q_text
	attack_button.tooltip_text = tr("Attack-move: arm, then right-click a ground target (%s)") % q_text
	attack_button.accessibility_name = tr("Attack-move (%s)") % q_text
	(stop_button.get_node("ShortcutBadge") as Label).text = e_text
	stop_button.tooltip_text = tr("Stop immediately (%s)") % e_text
	stop_button.accessibility_name = tr("Stop (%s)") % e_text
	controls_label.text = tr(_controls_template).format(
		{"attack": q_text, "stop": e_text, "camera": str(key_hints["wasd"])})

## STORY replays the intro (HPA-1208): a dark steel secondary action with a
## cyan edge and play mark under the bright START, as in the intro mockup.
func _style_story_button() -> void:
	for state in ["normal", "hover", "pressed"]:
		var plate := StyleBoxFlat.new()
		plate.bg_color = Color(0.13, 0.16, 0.19) if state == "normal" else Color(0.18, 0.22, 0.26)
		plate.border_color = Color(0.22, 0.83, 0.9)
		plate.set_border_width_all(2)
		plate.set_corner_radius_all(4)
		plate.shadow_color = Color(0.22, 0.83, 0.9, 0.25)
		plate.shadow_size = 7
		story_button.add_theme_stylebox_override(state, plate)
	story_button.add_theme_font_size_override("font_size", STORY_FONT_SIZE)
	story_button.add_theme_constant_override("h_separation", 10)
	var mark := Image.new()
	mark.load_svg_from_string('<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16">'
		+ '<path d="M3 2l11 6-11 6z" fill="#38d3e6"/></svg>')
	story_button.icon = ImageTexture.create_from_image(mark)
	story_button.text = "STORY"

## A Button puts a left icon at the content edge, so equal side margins centre
## the mark and the translated word together.
func _center_story_button() -> void:
	var label_width := story_button.get_theme_font("font").get_string_size(
		tr("STORY"), HORIZONTAL_ALIGNMENT_LEFT, -1, STORY_FONT_SIZE).x
	# The authored width: a wider word from the last language may still be
	# stretching the button.
	var width := story_button.offset_right - story_button.offset_left
	var side := floorf(maxf(width - (16.0 + 10.0 + label_width), 0.0) * 0.5)
	for state in ["normal", "hover", "pressed"]:
		var plate := story_button.get_theme_stylebox(state) as StyleBoxFlat
		plate.content_margin_left = side
		plate.content_margin_right = side

## The engine adds each embedded tooltip PopupPanel as a child of the
## hovered Control. Build/training tiles sit along the bottom edge, so place
## any tile tooltip just above its row (left-aligned with the tile and clamped
## inside the viewport) for every pointer position; the authored tooltip_text
## and TooltipPanel theme still supply the text and plate.
func _watch_tile_tooltips() -> void:
	for grid in [_build_grid, _train_grid]:
		for node in grid.get_children():
			var button := node as Button
			if button != null:
				button.child_entered_tree.connect(_on_tile_child_entered)

func _on_tile_child_entered(child: Node) -> void:
	if child is PopupPanel:
		call_deferred("_place_tile_tooltips")

func _process(_delta: float) -> void:
	_place_tile_tooltips()

func _place_tile_tooltips() -> void:
	var viewport_width := get_viewport().get_visible_rect().size.x
	for grid in [_build_grid, _train_grid]:
		if not grid.is_visible_in_tree():
			continue
		var row_top := (grid as Control).get_global_rect().position.y
		for node in grid.get_children():
			var button := node as Button
			if button == null or not button.is_visible_in_tree():
				continue
			for child in button.get_children():
				var popup := child as PopupPanel
				if popup == null or not popup.visible:
					continue
				var tile_rect := button.get_global_rect()
				var maximum_x := maxf(8.0, viewport_width - float(popup.size.x) - 8.0)
				var target := Vector2i(
					roundi(clampf(tile_rect.position.x, 8.0, maximum_x)),
					roundi(maxf(8.0, row_top - float(popup.size.y) - 8.0)))
				if popup.position != target:
					popup.position = target

func _build_order_tiles() -> void:
	for button in _order_grid.get_children():
		if not button is Button:
			continue
		var order := str(button.get_meta("order", ""))
		if order == "cancel":
			button.text = "✕"
			button.add_theme_font_size_override("font_size", 22)
			continue
		var icon := HudHelpers.icon_for_kind("actions", order)
		button.icon = icon
		button.add_theme_constant_override("icon_max_width", 26)

## The HUD only mirrors the controller's one armed-order string: pressed tile
## for the modal order, disabled outside Playing. It never stores the state.
func refresh_orders(armed_order: String, playing: bool) -> void:
	for button in _order_grid.get_children():
		if not button is Button:
			continue
		var order := str(button.get_meta("order", ""))
		button.disabled = not playing
		if button.toggle_mode:
			button.set_pressed_no_signal(order == armed_order)

## Build tiles mirror the controller's one placement kind so the armed tile
## stays lit independently of focus; cancel, acceptance and phase transitions
## only ever change that controller state.
func refresh_build_placement(placement_kind: String) -> void:
	for button in _build_grid.get_children():
		if button is Button:
			button.set_pressed_no_signal(str(button.get_meta("kind", "")) == placement_kind)

## The controller's one menu state ("root", "city", "defense") drives the
## heading and which authored lower row is shown. Hidden HBox children take no
## space, and the catalogue loops keep refreshing every tile's state. Training
## stays owned by _set_train_producer: its hidden ancestor row suppresses it
## while a submenu is open without touching the producer state.
func render_build_menu(menu: String) -> void:
	_build_heading.text = "BUILD" if menu == "root" \
			else ("BUILD / CITY" if menu == "city" else "BUILD / DEFENSE")
	_root_row.visible = menu == "root"
	_build_grid.visible = menu != "root"
	_back_button.visible = menu != "root"
	for button in _build_grid.get_children():
		if button is Button:
			button.visible = menu != "root" and str(button.get_meta("category", "")) == menu

func _build_common_tiles(buildings: Dictionary, units: Dictionary) -> void:
	for button in _build_grid.get_children():
		# A build tile renders the controller's persistent placement kind, so
		# its pressed plate is not just transient click focus. The quiet
		# CommandTile variation is scoped to the command grids: its repeated
		# normal/hover plates are flat, while pressed/disabled keep the shipped
		# painted frames, and the drawer's shared Tile art stays untouched.
		button.theme_type_variation = &"CommandTile"
		button.toggle_mode = true
		var kind := str(button.get_meta("kind"))
		var entry: Dictionary = buildings.get(kind, {})
		var building_icon := HudHelpers.icon_for_kind("buildings", kind)
		if building_icon != null:
			button.icon = building_icon
			button.add_theme_constant_override("icon_max_width", 28)
		button.set_meta("cost", entry)
		_set_tile_cost(button, entry)
		# The catalogue-derived research threshold rides the button meta; the
		# per-frame lock refresh compares it against the live point total.
		button.set_meta("unlock_points", int(entry.get("unlock_points", 0)))
		_add_counter_icon(button, entry)
	for button in _train_grid.get_children():
		button.theme_type_variation = &"CommandTile"
		var kind := str(button.get_meta("kind"))
		var entry: Dictionary = units.get(kind, {})
		var unit_icon := HudHelpers.icon_for_kind("units", kind)
		if unit_icon != null:
			button.icon = unit_icon
			button.add_theme_constant_override("icon_max_width", 28)
		button.set_meta("cost", entry)
		button.set_meta("producer", str(entry.get("producer", "")))
		_set_tile_cost(button, entry)
		_add_counter_icon(button, entry)

## Names and tooltips of the build and train tiles.
func _render_tile_texts() -> void:
	for grid in [_build_grid, _train_grid]:
		for button in grid.get_children():
			var kind := str(button.get_meta("kind"))
			var building: bool = grid == _build_grid
			var entry: Dictionary = (_building_entries if building else _unit_entries).get(kind, {})
			var shown := HudHelpers.local_name(kind)
			var name_label := button.get_node_or_null("Name") as Label
			if name_label != null:
				name_label.text = shown
			button.tooltip_text = "%s\n%s" % [
				shown, _building_tooltip(entry) if building else _unit_tooltip(entry)]
			button.accessibility_name = (tr("Build %s") if building else tr("Train %s")) % shown
			var unlock_points := int(entry.get("unlock_points", 0))
			if building and unlock_points > 0:
				button.tooltip_text += tr("\nUnlocks at %d research") % unlock_points
			var counter := button.get_node_or_null("CounterIcon") as TextureRect
			if counter != null:
				counter.tooltip_text = _counter_text(entry)

func _counter_text(entry: Dictionary) -> String:
	return tr("Strong vs %s (+%d)") % [
		HudHelpers.local_name(str(entry.get("counter_target", ""))),
		int(entry.get("counter_bonus", 0))]

## The HPA-695 action-tile scene draws its catalogue price under the icon;
## the markup keeps the painted resource vocabulary without a second cost
## table. The tile stays a plain Button and the tooltip keeps the full text.
func _set_tile_cost(button: Button, cost: Dictionary) -> void:
	var label := button.get_node_or_null("Cost") as RichTextLabel
	if label == null:
		return
	_set_bbcode(label, "[center]%s[/center]" % HudHelpers.cost_markup(cost, 15))

## Optional combat/counter row shared by unit and building tooltips.
func _combat_line(entry: Dictionary) -> String:
	if not entry.has("damage"):
		return ""
	var line := tr("\nDamage %d · Range %s") % [
		int(entry.get("damage", 0)), _number(float(entry.get("range", 0.0)))]
	var target := str(entry.get("counter_target", ""))
	if target != "":
		line += tr(" · Strong vs %s (+%d)") % [
			HudHelpers.local_name(target), int(entry.get("counter_bonus", 0))]
	return line

func _number(value: float) -> String:
	return String.num(value, 1).trim_suffix(".0")

func _unit_tooltip(entry: Dictionary) -> String:
	return tr("Cost: %s\nTrain: %ds\nHP: %d%s") % [
		HudHelpers.cost_text(entry), int(entry.get("seconds", 0)),
		int(entry.get("max_health", 0)), _combat_line(entry)]

func _building_tooltip(entry: Dictionary) -> String:
	var text := tr("Cost: %s\nBuild: %ds\nHP: %d") % [
		HudHelpers.cost_text(entry), int(entry.get("seconds", 0)), int(entry.get("max_health", 0))]
	var supply := int(entry.get("heat_supply", 0))
	var demand := int(entry.get("heat_demand", 0))
	if supply > 0 or demand > 0:
		text += tr("\nHeat: +%d supply · %d demand") % [supply, demand]
	text += _combat_line(entry)
	return text

## Guard/Rifleman and combat buildings illustrate their catalogue counter
## with the already-shipped alien icon in the tile's right icon gap: below the
## 18 px Name strip, above the 24 px Cost band and clear of the centred icon.
func _add_counter_icon(button: Button, entry: Dictionary) -> void:
	var target := str(entry.get("counter_target", ""))
	if target == "" or not entry.has("damage"):
		return
	var icon := HudHelpers.icon_for_kind("units", target)
	if icon == null:
		return
	var rect := TextureRect.new()
	rect.name = "CounterIcon"
	rect.texture = icon
	rect.mouse_filter = Control.MOUSE_FILTER_IGNORE
	rect.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	rect.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	rect.set_anchors_preset(Control.PRESET_TOP_RIGHT)
	rect.offset_left = -26.0
	rect.offset_top = 19.0
	rect.offset_right = -4.0
	rect.offset_bottom = 41.0
	button.add_child(rect)

## Static queue sockets: five FIFO frames and a "+N" overflow chip built
## once, never per frame. The live icons/times/progress update on refresh.
## Sockets are laid out at the mockup's prominent size (64 px minimum) inside
## the selection panel's bottom strip; the active head is a wider, flat cyan
## cell so its portrait separates from the painted queued frames.
func _build_queue_sockets() -> void:
	_socket_empty_style.bg_color = Color(0.05, 0.07, 0.09, 0.92)
	_socket_empty_style.border_color = Color(0.24, 0.3, 0.35, 0.8)
	_socket_empty_style.set_border_width_all(1)
	_socket_empty_style.set_corner_radius_all(5)
	_socket_queued_style = selection_panel.get_theme_stylebox("normal", "Tile")
	_socket_head_style.bg_color = Color(0.15, 0.24, 0.27, 0.98)
	_socket_head_style.border_color = Color(0.35, 0.9, 0.98, 1.0)
	_socket_head_style.set_border_width_all(2)
	_socket_head_style.set_corner_radius_all(5)
	_socket_head_style.shadow_color = Color(0.3, 0.85, 0.95, 0.3)
	_socket_head_style.shadow_size = 4
	_socket_time_chip.bg_color = Color(0.02, 0.04, 0.06, 0.88)
	_socket_time_chip.set_corner_radius_all(3)
	_socket_time_chip.content_margin_left = 4.0
	_socket_time_chip.content_margin_right = 4.0
	_socket_time_chip.content_margin_top = 2.0
	_socket_time_chip.content_margin_bottom = 2.0
	for index in QUEUE_SOCKET_COUNT:
		var socket := Panel.new()
		socket.name = "Socket%d" % (index + 1)
		socket.custom_minimum_size = Vector2(72, 64) if index == 0 else Vector2(64, 64)
		socket.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		socket.mouse_filter = Control.MOUSE_FILTER_IGNORE
		socket.add_theme_stylebox_override("panel", _socket_empty_style)
		var icon := TextureRect.new()
		icon.name = "Icon"
		icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
		icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
		icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
		icon.set_anchors_preset(Control.PRESET_FULL_RECT)
		# The active portrait is the widest object in the row: a 3 px inset
		# (one less than the queued frames) gives its art a little more room
		# over the lifted head plate without touching the timer chip.
		var icon_inset := 3.0 if index == 0 else 4.0
		icon.offset_left = icon_inset
		icon.offset_top = icon_inset
		icon.offset_right = -icon_inset
		icon.offset_bottom = -icon_inset
		socket.add_child(icon)
		var time := Label.new()
		time.name = "Time"
		time.mouse_filter = Control.MOUSE_FILTER_IGNORE
		time.horizontal_alignment = HORIZONTAL_ALIGNMENT_RIGHT
		# The head timer is the one live number in the row: the theme's bold
		# condensed face at 16 px with a bright frost tint on its own dark
		# chip, so the digits never sit raw on the portrait art.
		time.add_theme_font_override("font", selection_panel.get_theme_font("font", "Header"))
		time.add_theme_font_size_override("font_size", 16)
		time.add_theme_color_override("font_color", Color(0.93, 0.99, 1.0))
		# Fixed box: the smoke measures the live text against it, so the timer
		# can never silently grow over the socket artwork. The head chip stays
		# compact so it covers less of the portrait than the queued frames.
		time.clip_text = true
		time.set_anchors_preset(Control.PRESET_TOP_RIGHT)
		time.offset_left = -46.0 if index == 0 else -52.0
		time.offset_top = 3.0 if index == 0 else 4.0
		time.offset_right = -4.0
		time.offset_bottom = 29.0 if index == 0 else 32.0
		if index == 0:
			time.add_theme_stylebox_override("normal", _socket_time_chip)
		socket.add_child(time)
		var progress := ProgressBar.new()
		progress.name = "Progress"
		progress.mouse_filter = Control.MOUSE_FILTER_IGNORE
		progress.show_percentage = false
		progress.visible = false
		progress.set_anchors_preset(Control.PRESET_BOTTOM_WIDE)
		progress.offset_left = 4.0
		progress.offset_top = -9.0
		progress.offset_right = -4.0
		progress.offset_bottom = -3.0
		var track := StyleBoxFlat.new()
		track.bg_color = Color(0.01, 0.03, 0.05, 0.9)
		track.set_corner_radius_all(2)
		progress.add_theme_stylebox_override("background", track)
		var fill := StyleBoxFlat.new()
		fill.bg_color = Color(0.35, 0.86, 0.94, 0.95)
		fill.set_corner_radius_all(2)
		progress.add_theme_stylebox_override("fill", fill)
		socket.add_child(progress)
		queue_sockets.add_child(socket)
		_socket_panels.append(socket)
		_socket_icons.append(icon)
		_socket_times.append(time)
		_socket_progress.append(progress)
	_queue_overflow = Label.new()
	_queue_overflow.name = "OverflowChip"
	_queue_overflow.custom_minimum_size = Vector2(36, 64)
	_queue_overflow.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_queue_overflow.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	_queue_overflow.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	_queue_overflow.add_theme_font_size_override("font_size", 14)
	_queue_overflow.add_theme_color_override("font_color", Color(0.98, 0.78, 0.45))
	var chip := StyleBoxFlat.new()
	chip.bg_color = Color(0.16, 0.12, 0.07, 0.96)
	chip.border_color = Color(0.93, 0.55, 0.22, 0.9)
	chip.set_border_width_all(1)
	chip.set_corner_radius_all(5)
	_queue_overflow.add_theme_stylebox_override("normal", chip)
	queue_sockets.add_child(_queue_overflow)

## One amber gradient per screen edge, faded inward. The four overlays are
## noninteractive and only the zone names in the live wave snapshot show them.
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
		var edge := incoming_glow.get_node(direction) as TextureRect
		edge.texture = texture
		edge.mouse_filter = Control.MOUSE_FILTER_IGNORE

## Always-on unobtrusive vignette: a radial runtime gradient, not generated
## raster art. It darkens the screen corners only and never intercepts input.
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
	vignette.texture = texture
	vignette.mouse_filter = Control.MOUSE_FILTER_IGNORE

## Resource bar plus the idle-worker jump label, straight off the controller's
## once-per-frame economy snapshot. One horizontal icon-first row: painted
## 28 px resource/population/heat icons with live values, matching the
## approved top bar instead of a compressed text block.
func refresh_economy(economy: Dictionary) -> void:
	var surface := float(economy.get("surface_efficiency", 1.0))
	var surface_percent := roundi(surface * 100.0)
	# A real deficit must never display as a full 100%: clamp the rounded
	# value down to 99 while the sim reports any efficiency shortfall.
	if surface_percent >= 100 and surface < 1.0:
		surface_percent = 99
	_set_bbcode(economy_label, tr("%s%d   %s%d   %s%d   %s%d   %s%d / %d   %s%d / %d · surface %d%%") % [
		_inline_icon("resources", "Food", 28),
		int(economy.get("food", 0)),
		_inline_icon("resources", "Scrap", 28),
		int(economy.get("scrap", 0)),
		_inline_icon("resources", "Coal", 28),
		int(economy.get("coal", 0)),
		_inline_icon("resources", "Crystals", 28),
		int(economy.get("crystals", 0)),
		_inline_icon("status", "Population", 28),
		int(economy.get("population_used", 0)),
		int(economy.get("population_cap", 0)),
		_inline_icon("resources", "Heat", 28),
		int(economy.get("heat_supply", 0)),
		int(economy.get("heat_demand", 0)),
		surface_percent,
	])
	# The supply-versus-demand bar and cold chip are display-only projections
	# of the same live snapshot; both are hidden at full surface efficiency.
	var supply := int(economy.get("heat_supply", 0))
	var demand := int(economy.get("heat_demand", 0))
	var deficit := surface < 1.0
	heat_bar.visible = deficit
	cold_chip.visible = deficit
	frost_overlay.visible = deficit and not _result_phase
	if deficit:
		var denominator := maxi(demand, 1)
		heat_bar.max_value = float(denominator)
		heat_bar.value = float(mini(supply, denominator))
		var detail := tr("Heat supply %d / demand %d · surface %d%%") % [
			supply, demand, surface_percent]
		heat_bar.tooltip_text = detail
		cold_chip.tooltip_text = detail
		_set_bbcode(cold_chip, "%s %d%%" % [
			_inline_icon("status", "SurfaceCold", 20).strip_edges(), surface_percent])
	idle_button.text = tr("Idle: %d — Next") % int(economy.get("idle_workers", 0))
	_result_population_text = tr("%sPop %d") % [
		_inline_icon("status", "Population", 26),
		int(economy.get("population_used", 0)),
	]
	_result_crystals_text = tr("%sCrystals %d") % [
		_inline_icon("resources", "Crystals", 26),
		int(economy.get("crystals", 0)),
	]
	_render_result_stats()
	_refresh_affordability(economy)

## Display-only affordability hint, derived from the catalogue prices already
## on each tile and the live economy snapshot. The tile stays enabled: Rust
## remains the final validator and must surface InsufficientResources. The
## command grids swap between the quiet CommandTile plate and the painted
## unaffordable one; no other HUD tile shares either variation.
func _refresh_affordability(economy: Dictionary) -> void:
	for grid in [_build_grid, _train_grid]:
		for button in grid.get_children():
			var cost: Dictionary = button.get_meta("cost", {})
			var variation: StringName = &"CommandTile" if HudHelpers.can_afford(cost, economy) else &"UnaffordableTile"
			if button.theme_type_variation != variation:
				button.theme_type_variation = variation

## Wave line and the minimap pings: one controller read per frame feeds both,
## so HUD text and incoming pings can never disagree. The countdown ring is
## exactly seconds_remaining / timer_total_seconds and its amber state plus
## the directional edge glows are exactly "incoming_zones is nonempty".
func refresh_wave(wave: Dictionary) -> void:
	var remaining := maxi(ceili(float(wave.get("seconds_remaining", 0.0))), 0)
	var remaining_seconds := maxf(float(wave.get("seconds_remaining", 0.0)), 0.0)
	var total_seconds := maxf(float(wave.get("timer_total_seconds", 0.0)), 1.0)
	# Start's SURVIVE objective repeats the frozen opening preparation from
	# the snapshot's own total; the regular-wave interval is not projected.
	var prep_seconds := int(roundf(float(wave.get("timer_total_seconds", 0.0))))
	if prep_seconds > 0 and int(wave.get("wave", 0)) == 0:
		survive_detail.text = tr("First wave in %d:%02d") % [prep_seconds / 60, prep_seconds % 60]
	var incoming_names := PackedStringArray()
	for zone in wave.get("incoming_zones", []):
		incoming_names.append(str(zone.get("name", "")))
	var warning := not incoming_names.is_empty()
	wave_ring.set_state(remaining_seconds / total_seconds, warning)
	for direction in ["North", "East", "South", "West"]:
		(incoming_glow.get_node(direction) as TextureRect).visible = \
			incoming_names.has(direction)
	var wave_number := int(wave.get("wave", 0))
	# The medallion shows the clock through preparation and the current wave
	# number once waves run; an index too wide for the ring keeps the clock.
	var show_number := wave_number > 0 and wave_number < 1000
	wave_number_label.visible = show_number
	wave_clock.visible = not show_number
	if show_number:
		wave_number_label.text = str(wave_number)
	var next_wave := int(wave.get("next_wave", 1))
	var live_aliens := int(wave.get("live_aliens", 0))
	# Wave indices are projected as i64; the compact card cannot show every
	# digit. Show the exact index while the composed line fits the readout, then
	# a short scientific form; the exact indices stay in the readout's
	# accessible description (the card tooltip carries the full incoming names
	# as a second pointer surface, not the indices).
	var current_text := tr("Prep")
	if wave_number != 0:
		current_text = tr("Wave %d") % wave_number
		if _wave_line_width(current_text) > wave_label.size.x:
			current_text = tr("Wave %s") % _compact_wave_index(wave_number)
	var next_text := tr("Next wave %d in %d:%02d") % [next_wave, int(remaining / 60), remaining % 60]
	if _wave_line_width(next_text) + WAVE_ICON_WIDTH > wave_label.size.x:
		next_text = tr("Next wave %s in %d:%02d") % [
			_compact_wave_index(next_wave), int(remaining / 60), remaining % 60]
	_set_bbcode(wave_label, "\n".join(PackedStringArray([
		current_text,
		"%s%s" % [_inline_icon("status", "WaveCountdown"), next_text],
		tr("Aliens %d") % live_aliens,
	])))
	# The incoming directions own a visible readout of their own, so the full
	# names never become tooltip-only. The card tooltip keeps them as a second
	# pointer surface and the edge glows mark the same directions. The row is a
	# HUD sibling of the card, so the session gate must also bound it: Result
	# hides the card first, then this refresh runs with frozen warning zones.
	var in_match_hud := wave_panel.visible
	wave_warning.visible = warning and in_match_hud
	var shown_names := PackedStringArray()
	for zone_name in incoming_names:
		shown_names.append(tr(zone_name))
	var zones := tr(", ").join(shown_names)
	var warning_text := tr("%sIncoming: %s") % [
		_inline_icon("status", "IncomingZone"), zones] if warning else ""
	_set_bbcode(wave_warning, warning_text)
	# Full snapshot semantics without hover: the exact indices always, plus the
	# full direction names while announced and the in-match HUD is visible.
	# These are the properties an accessibility consumer reads; this project
	# tests the values, not a reader.
	var description := tr("Wave %d, next wave %d, %d aliens") % [wave_number, next_wave, live_aliens]
	if warning and in_match_hud:
		description = tr("Wave {wave}, next wave {next_wave}, {aliens} aliens, incoming from {zones}").format(
			{"wave": wave_number, "next_wave": next_wave, "aliens": live_aliens, "zones": zones})
	wave_label.accessibility_name = "Wave status"
	wave_label.accessibility_description = description
	wave_panel.accessibility_description = description
	# The card tooltip keeps the full incoming names as a second pointer
	# surface beside the visible warning row and the accessible description.
	var wave_tooltip := tr("Wave prep, live aliens and the next wave countdown")
	wave_panel.tooltip_text = wave_tooltip
	if warning:
		wave_panel.tooltip_text = tr("Incoming: %s\n%s") % [zones, wave_tooltip]
	if _minimap != null and _minimap.has_method("set_wave_snapshot"):
		_minimap.set_wave_snapshot(wave)
	_result_wave_text = tr("%sWave %d") % [
		_inline_icon("status", "WaveCountdown", 26),
		wave_number,
	]
	var elapsed := int(float(wave.get("elapsed_seconds", 0.0)))
	_result_time_text = tr("Time %d:%02d") % [elapsed / 60, elapsed % 60]
	_render_result_stats()

## Research Center health chip: the Research Center is the only lose condition,
## so once it is damaged its health stays on screen and a fresh hit flips the
## wording to an alert. `health_ratio` is the live view's ratio (negative when
## there is no living Research Center); `under_attack` is the controller's
## short post-hit window. Hidden at full health, outside the in-match HUD and
## on Result, which hides the wave card first.
func refresh_rc_alert(health_ratio: float, under_attack: bool) -> void:
	var show_chip := wave_panel.visible and health_ratio >= 0.0 \
			and (under_attack or health_ratio < 0.999)
	rc_alert.visible = show_chip
	if not show_chip:
		return
	var percent := int(ceilf(health_ratio * 100.0))
	rc_alert_label.text = (tr("Research Center under attack! · {percent}%") if under_attack \
			else tr("Research Center damaged · {percent}%")).format({"percent": percent})
	rc_health_bar.value = health_ratio

## A friendly building took a hit: ping its cell on the minimap.
func friendly_building_hit(cell: Vector2) -> void:
	if _minimap != null and _minimap.has_method("ping_friendly_hit"):
		_minimap.ping_friendly_hit(cell)

func clear_minimap_pings() -> void:
	if _minimap != null and _minimap.has_method("clear_pings"):
		_minimap.clear_pings()

## The shaped width of one plain wave line in the readout's own font. Used only
## to choose the exact or compact index display, never to assert layout.
func _wave_line_width(text: String) -> float:
	var font := wave_label.get_theme_font("normal_font")
	var font_size := wave_label.get_theme_font_size("normal_font_size")
	return font.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, font_size).x

## A deterministic short display for wave indices that no longer fit the
## compact readout. K/M/G/T cover reachable ranges; the exponent form keeps
## every projected i64 index bounded. The exact index always remains in the
## readout's accessible description.
func _compact_wave_index(value: int) -> String:
	if value < 1_000:
		return str(value)
	var units := [[1_000, "K"], [1_000_000, "M"], [1_000_000_000, "G"],
			[1_000_000_000_000, "T"]]
	for i in units.size():
		var divisor := int(units[i][0])
		if value < divisor * 1_000:
			var scaled := float(value) / float(divisor)
			if roundi(scaled * 10.0) < 1_000:
				return "%.1f%s" % [scaled, str(units[i][1])]
			var whole := roundi(scaled)
			if whole < 1_000:
				return "%d%s" % [whole, str(units[i][1])]
			if i + 1 < units.size():
				return "1.0%s" % str(units[i + 1][1])
			return "1e15"
	var digits := str(value)
	return "%se%d" % [digits[0], digits.length() - 1]

## Per-frame research refresh behind the one dynamic snapshot: the bar and
## label track live points/rate/ETA, and every catalogue-bound lock state
## (build buttons, Analyze) re-derives here — never a one-time _ready read.
## The controller owns the session phase and passes its Playing verdict.
func refresh_research_controls(research: Dictionary, playing: bool, core_available: bool) -> void:
	var points := float(research.get("points", 0.0))
	var target := maxf(float(_research_target_points), 1.0)
	research_bar.value = clampf(points, 0.0, target)
	# Floor the percent so a positive sub-total never displays an early
	# 100%; the target itself still reads 100%.
	var percent := floori(clampf(points, 0.0, target) / target * 100.0)
	var eta := float(research.get("eta_seconds", -1.0))
	var rate := float(research.get("rate_per_second", 0.0))
	# Two larger lines keep every snapshot value inside the card's left column
	# beside Analyze; grouped thousands match the Start objective and the
	# approved mockups' numeric readout.
	var shown_points := _format_int(floori(points))
	var shown_target := _format_int(_research_target_points)
	if eta >= 5400.0:
		# Far from the target, a long countdown reads as a rate instead.
		research_label.text = tr("Research %s/%s\n%d%% · %.1f points/s") % [
			shown_points, shown_target, percent, rate]
	else:
		var eta_text := "—"
		if eta >= 0.0:
			var total := maxi(ceili(eta), 0)
			eta_text = "%d:%02d" % [total / 60, total % 60]
		research_label.text = tr("Research %s/%s\n%d%% · ETA %s") % [
			shown_points, shown_target, percent, eta_text]
	var marker_parts := PackedStringArray()
	for marker in _research_marker_entries:
		var reached := points >= float(marker["points"])
		# A reached milestone adds the ✓ prefix, so its state never depends on
		# colour alone. The marker emitter bypasses _inline_icon, so its
		# catalogue label is the image alternative (the visible short form
		# stays unchanged).
		marker_parts.append("[color=%s][img=16x16 alt=\"%s\"]%s[/img] %s%s %d[/color]" % [
			"#8fd18f" if reached else "#c3ced6",
			tr(marker["label"]), marker["icon"], "✓ " if reached else "",
			tr(marker["short"]), int(marker["points"])])
	_set_bbcode(research_markers, " ".join(marker_parts))
	# Analyze is enabled while Playing whenever the live Team-1 Research
	# Center view exists — selection-independent; affordability is
	# deliberately NOT checked here, because Rust reports
	# InsufficientResources through the normal feedback path.
	analyze_button.disabled = not (playing and core_available)
	# Locked buttons unlock mid-match: the live point total vs each button's
	# catalogue-derived threshold, every frame. Rust still rejects a stale
	# click through the authoritative Locked gate.
	for button in _build_grid.get_children():
		var required := float(button.get_meta("unlock_points", 0))
		button.disabled = required > 0.0 and points < required
	_result_research_text = tr("%sResearch %s/%s") % [
		_inline_icon("status", "ResearchProgress", 26),
		_format_int(floori(points)),
		_format_int(_research_target_points),
	]
	_render_result_stats()

## Renders the controller-owned selection; unit kinds come from the same
## per-frame view map the controller uses for command context. Health is the
## live view ratio times the catalogue max_health for exactly one unit or
## building — a mixed selection renders no aggregate number. The queue is a
## projection of the real training_queue snapshot, never a second queue.
func refresh_selection(selected_ids: Array[int], selected_building_id: int, building: Dictionary,
		unit_kinds: Dictionary, unit_task: Dictionary, unit_health: float,
		building_health: float) -> void:
	if selected_ids.size() == 1:
		var id := selected_ids[0]
		var kind := str(unit_kinds.get(id, ""))
		var entry: Dictionary = _unit_entries.get(kind, {})
		var shown := HudHelpers.local_name(kind) if kind != "" else tr("Unit")
		selection_name.text = "%s #%d" % [shown, id]
		portrait_icon.texture = HudHelpers.icon_for_kind("units", kind)
		_render_health(unit_health, int(entry.get("max_health", 0)))
		if entry.is_empty():
			selection_panel.tooltip_text = tr("%s (Enemy)") % shown if kind != "" else tr("Enemy unit")
		else:
			selection_panel.tooltip_text = "%s\n%s" % [shown, _unit_tooltip(entry)]
		var status := _task_text(unit_task)
		selection_label.text = status if status != "" else "Ready"
		_set_train_producer("")
		_hide_queue()
		var is_worker := kind == "Worker"
		carry_bar.visible = is_worker
		carry_label.visible = is_worker
		if is_worker:
			var amount := int(unit_task.get("carry_amount", 0))
			var carried := str(unit_task.get("carry_kind", ""))
			carry_bar.max_value = maxf(float(_carry_limit), 1.0)
			carry_bar.value = float(amount)
			var icon := _inline_icon("resources", carried, 14) if carried != "" else ""
			_set_bbcode(carry_label, "%s%d / %d" % [icon, amount, _carry_limit])
		return
	carry_bar.visible = false
	carry_label.visible = false
	if selected_ids.size() > 1:
		var common := str(unit_kinds.get(selected_ids[0], ""))
		for id in selected_ids:
			if str(unit_kinds.get(id, "")) != common:
				common = ""
				break
		health_bar.visible = false
		health_label.visible = false
		_hide_queue()
		portrait_icon.texture = null
		selection_panel.tooltip_text = ""
		selection_name.text = "%s ×%d" % [
			HudHelpers.local_name(common) if common != "" else tr("Units"), selected_ids.size()]
		selection_label.text = "Multiple units selected"
		_set_train_producer("")
		return
	if selected_building_id > 0 and not building.is_empty():
		var kind := str(building.get("kind", "?"))
		var entry: Dictionary = _building_entries.get(kind, {})
		var complete := bool(building.get("complete", false))
		var friendly := int(building.get("team_id", -1)) == 1
		var can_train := complete and friendly
		_set_train_producer(kind if can_train else "")
		var shown := HudHelpers.local_name(kind)
		selection_name.text = shown if friendly else tr("Enemy %s") % shown
		portrait_icon.texture = HudHelpers.icon_for_kind("buildings", kind)
		_render_health(building_health, int(entry.get("max_health", 0)))
		selection_panel.tooltip_text = "%s\n%s" % [shown, _building_tooltip(entry)]
		var lines := PackedStringArray()
		if complete:
			lines.append(tr("Construction complete"))
		else:
			lines.append(tr("Construction %d%%") % roundi(float(building.get("construction_progress", 0.0)) * 100.0))
		if friendly and not complete:
			# An incomplete site has no rally or queue: its second line is the
			# live builder census (the only state worth showing) so the
			# shared 384x34 label never grows a third line.
			lines.append(_builders_line(building))
		else:
			var blocked := int(building.get("blocked_reason", 0))
			if blocked != 0:
				lines.append(tr("Blocked (code %d)") % blocked)
			if int(building.get("rally_x", -1)) >= 0:
				lines.append(tr("Rally: (%d, %d)") % [int(building.get("rally_x", -1)), int(building.get("rally_y", -1))])
			else:
				lines.append(tr("Rally: none"))
		selection_label.text = "\n".join(lines)
		if can_train and _producer_kinds.has(kind):
			_render_queue(building)
		else:
			_hide_queue()
		return
	health_bar.visible = false
	health_label.visible = false
	_hide_queue()
	portrait_icon.texture = null
	selection_panel.tooltip_text = ""
	selection_name.text = ""
	selection_label.text = "Nothing selected"
	_set_train_producer("")

## Friendly incomplete site's second line: assigned count, the effective
## arrived-builder speed and its state, all straight from the Rust building
## snapshot (`builder_count`, `working_builder_count`,
## `construction_remaining_seconds`) plus the catalogue cap. This only picks
## words and formats — no progress, cap or ETA math lives here.
func _builders_line(building: Dictionary) -> String:
	var assigned := int(building.get("builder_count", 0))
	var working := int(building.get("working_builder_count", 0))
	var text := tr("Builders {assigned} / {max} · {speed}× speed · Waiting for workers") \
			if assigned <= 0 else tr("Builders {assigned} / {max} · {speed}× speed · Workers en route")
	# remaining is -1 while the phase is frozen: reuse the queue head's em
	# dash, never a negative countdown.
	var remaining := int(building.get("construction_remaining_seconds", -1))
	if working > 0:
		text = tr("Builders {assigned} / {max} · {speed}× speed · —") \
				if remaining < 0 else tr("Builders {assigned} / {max} · {speed}× speed · {seconds} s left")
	return text.format({
		"assigned": assigned, "max": _max_builders_per_site, "speed": working,
		"seconds": remaining})

## One live unit/building health readout: clampi(round(ratio * max), 0, max),
## hidden whenever there is no single live view or no catalogue maximum.
func _render_health(ratio: float, max_health: int) -> void:
	if ratio < 0.0 or max_health <= 0:
		health_bar.visible = false
		health_label.visible = false
		return
	var current := clampi(roundi(ratio * max_health), 0, max_health)
	health_bar.visible = true
	health_bar.max_value = float(max_health)
	health_bar.value = float(current)
	health_label.visible = true
	health_label.text = "%d / %d" % [current, max_health]

## Worker task line: the sim's task name plus the id it names; empty for a
## non-worker, which then reads Ready.
func _task_text(task: Dictionary) -> String:
	var name := str(task.get("task", ""))
	var text := name
	match name:
		"ToSource":
			text = tr("Moving to source · source #{source}")
		"Gathering":
			text = tr("Gathering · source #{source}")
		"ToDropoff":
			text = tr("Returning to depot · source #{source}")
		"ToConstruction":
			text = tr("Moving to build site · building #{building}")
		"Constructing":
			text = tr("Constructing · building #{building}")
		"Idle":
			text = tr("Idle")
	return text.format({
		"source": int(task.get("source", -1)), "building": int(task.get("building", -1))})

## First five FIFO jobs in sockets, heat-scaled head remaining seconds from the
## Rust building snapshot, and the +N chip for anything beyond the fifth socket.
func _render_queue(building: Dictionary) -> void:
	var queue: Array = building.get("training_queue", [])
	var progress := float(building.get("queue_progress", 0.0))
	for index in QUEUE_SOCKET_COUNT:
		var panel := _socket_panels[index]
		var icon := _socket_icons[index]
		var time := _socket_times[index]
		var progress_bar := _socket_progress[index]
		if index >= queue.size():
			if panel.get_theme_stylebox("panel") != _socket_empty_style:
				panel.add_theme_stylebox_override("panel", _socket_empty_style)
			icon.texture = null
			time.text = ""
			# The head's timer chip must not linger as an empty rectangle.
			time.visible = false
			progress_bar.visible = false
			# Neither may a finished job's accessible name linger.
			panel.accessibility_name = ""
			continue
		var kind := str(queue[index])
		var style := _socket_head_style if index == 0 else _socket_queued_style
		if panel.get_theme_stylebox("panel") != style:
			panel.add_theme_stylebox_override("panel", style)
		icon.texture = HudHelpers.icon_for_kind("units", kind)
		time.visible = index == 0
		# Icon-only row: each portrait names the live FIFO job it shows, and
		# the head says its remaining seconds from the same progress readout.
		if index == 0:
			# queue_remaining is -1 while the head cannot advance (blocked
			# population/spawn or a frozen phase): show no countdown, never
			# a "0s" that implies imminent completion.
			var remaining := float(building.get("queue_remaining", 0.0))
			if remaining < 0.0:
				time.text = "—"
				panel.accessibility_name = tr("Training %s — stalled") % HudHelpers.local_name(kind)
			else:
				var seconds := maxi(ceili(remaining), 0)
				time.text = tr("%ds") % seconds
				panel.accessibility_name = tr("Training %s — %ds remaining") % [
					HudHelpers.local_name(kind), seconds]
			icon.modulate = Color(1, 1, 1, 1)
			progress_bar.max_value = 100.0
			progress_bar.value = clampf(progress * 100.0, 0.0, 100.0)
			progress_bar.visible = true
		else:
			time.text = ""
			panel.accessibility_name = tr("Queued %s") % HudHelpers.local_name(kind)
			icon.modulate = Color(0.75, 0.82, 0.88, 0.95)
			progress_bar.visible = false
	_queue_overflow.visible = queue.size() > QUEUE_SOCKET_COUNT
	_queue_overflow.text = "+%d" % (queue.size() - QUEUE_SOCKET_COUNT)
	queue_sockets.visible = true

## The queue row only ever speaks for the currently selected producer, so
## hiding it also drops the names of the previous producer's jobs.
func _hide_queue() -> void:
	queue_sockets.visible = false
	for socket in _socket_panels:
		socket.accessibility_name = ""

## Contextual train tiles: visible exactly when the selected building's
## catalogue producer matches the unit row. No selection hides the whole row.
func _set_train_producer(producer_kind: String) -> void:
	if producer_kind == _train_producer_kind:
		return
	_train_producer_kind = producer_kind
	var any := false
	for button in _train_grid.get_children():
		var visible := producer_kind != "" and str(button.get_meta("producer", "")) == producer_kind
		button.visible = visible
		any = any or visible
	_train_grid.visible = any

## Composes the Result bar from the same live fields already printed by the
## top bar, wave and research cards. Every figure is a snapshot value; the
## bar adds no post-match derivation or invented outcome statistic.
func _render_result_stats() -> void:
	if not result_bar.visible:
		return
	var parts := PackedStringArray()
	for text in [_result_time_text, _result_wave_text, _result_research_text,
			_result_population_text, _result_crystals_text]:
		if text != "":
			parts.append(text)
	_set_bbcode(result_stats, "   ".join(parts))

## Each winner's banner cloth sits at a different place in its PNG, so the
## title follows the measured normalized cloth center instead of a shared box.
func _place_result_title(winner_team: int) -> void:
	var anchor: Vector2 = RESULT_TITLE_ANCHORS["victory" if winner_team == 1 else "defeat"]
	result_title.position = (
		result_banner.position + result_banner.size * anchor - result_title.size * 0.5)

## Session overlay visibility and wording from the controller's settled phase;
## the buttons themselves stay connected and dispatched by the controller. The
## Start key art/emblem and the Result Victory/Defeat banner are driven only
## by this session snapshot — no extra lifecycle state.
func refresh_session(phase: String, winner_team: int) -> void:
	var playing := phase == "Playing"
	var start := phase == "Start"
	var paused := phase == "Paused"
	var result := phase == "Result"
	_result_phase = result
	_apply_pause_card(paused)
	_follow_result_viewport()
	session_panel.visible = not playing
	session_backdrop.visible = not playing
	# Result is a full-screen outcome composition: hide the in-match HUD so the
	# bottom bar never obscures or exposes live controls behind the art.
	for node in [wave_panel, wave_ring, wave_label, wave_warning, incoming_glow, research_panel,
			economy_panel, selection_panel, command_panel, command_status,
			minimap_frame, _minimap, frost_overlay, underground_button]:
		node.visible = not result
	pause_button.visible = playing
	start_art.visible = start
	start_weather.visible = start
	session_dim.visible = paused or result
	# Result follows the winner's cloth (warm Defeat, cold Victory); every
	# other phase restores the neutral Pause wash on the one shared node.
	var dim_key := "victory" if winner_team == 1 else "defeat"
	session_dim.color = RESULT_DIM_TINTS[dim_key] if result else SESSION_DIM_COLOR
	session_emblem.visible = start
	session_title.visible = start
	session_subtitle.visible = start
	objectives.visible = start
	controls_label.visible = start
	language_picker.visible = start
	# The old free-form Start instruction label survives only as the Paused
	# wording; Start's objectives carry the three lines.
	session_label.visible = paused
	if start or result:
		session_panel.add_theme_stylebox_override("panel", _transparent_panel)
	else:
		session_panel.remove_theme_stylebox_override("panel")
	result_banner.visible = result
	result_title.visible = result
	# Restart/Quit belong to Result only; the bottom bar carries their primary
	# and secondary action styling plus the snapshot-derived match figures.
	result_bar.visible = result
	if result:
		var banner_path := "res://assets/ui/frostline/screens/%s_banner.png" % (
			"victory" if winner_team == 1 else "defeat")
		if not _banner_cache.has(banner_path):
			_banner_cache[banner_path] = load(banner_path) as Texture2D
		result_banner.texture = _banner_cache[banner_path] as Texture2D
		# The shipped banner art is intentionally textless: the readable
		# outcome title is drawn from the same session winner field, centered
		# on that winner's painted cloth.
		result_title.text = "Victory" if winner_team == 1 else "Defeat"
		_place_result_title(winner_team)
		_render_result_stats()
	match phase:
		"Start":
			session_label.text = tr("Survive the alien waves\nProtect the Research Center\nReach %s research") % _format_int(_research_target_points)
			start_button.visible = true
			story_button.visible = true
			resume_button.visible = false
			restart_button.visible = false
			quit_button.visible = false
		"Paused":
			session_label.text = "Paused"
			start_button.visible = false
			story_button.visible = false
			resume_button.visible = true
			restart_button.visible = false
			quit_button.visible = false
		"Result":
			start_button.visible = false
			story_button.visible = false
			resume_button.visible = false
			restart_button.visible = true
			quit_button.visible = true
		_:
			# Playing: panel hidden.
			pass

func _format_int(value: int) -> String:
	return HudHelpers.format_int(value)

## Centered Pause card: the Start card is 580 × 592 at its fixed top-left
## offsets, so Paused would otherwise read as an oversized empty plate. Only
## the panel and the two Paused children move; Resume keeps its connection,
## wording and Esc path, and any other phase restores the captured rects.
func _apply_pause_card(paused: bool) -> void:
	if paused == _pause_layout:
		return
	_pause_layout = paused
	if not paused:
		session_panel.position = _start_card_rect.position
		session_panel.size = _start_card_rect.size
		session_label.position = _start_label_rect.position
		session_label.size = _start_label_rect.size
		session_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		session_label.add_theme_font_size_override("font_size", _start_label_font)
		resume_button.position = _start_resume_rect.position
		resume_button.size = _start_resume_rect.size
		return
	session_panel.size = PAUSE_CARD_SIZE
	session_label.position = Vector2(20.0, 38.0)
	session_label.size = Vector2(PAUSE_CARD_SIZE.x - 40.0, 40.0)
	session_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	session_label.add_theme_font_size_override("font_size", 26)
	resume_button.position = Vector2(24.0, 112.0)
	resume_button.size = Vector2(PAUSE_CARD_SIZE.x - 48.0, 60.0)
	_follow_pause_viewport()

## Center the fixed-size Pause card from the live viewport, so the card follows
## a resized window (including back to 1280 × 720) without a resize lock.
func _follow_pause_viewport() -> void:
	var target := ((get_viewport().get_visible_rect().size - PAUSE_CARD_SIZE) * 0.5).floor()
	if session_panel.position != target:
		session_panel.position = target

## Restart and Quit are children of the session panel at 1280 × 720 positions,
## while the Result bar is anchored bottom-centre. A larger window moves the
## bar, so the panel carries the buttons along by the same amount; every other
## phase keeps the captured Start-card position.
func _follow_result_viewport() -> void:
	if _pause_layout:
		return
	var target := _start_card_rect.position
	if _result_phase:
		var extra := get_viewport().get_visible_rect().size - DESIGN_VIEWPORT
		target += Vector2(floorf(extra.x * 0.5), extra.y)
	if session_panel.position != target:
		session_panel.position = target

## A live window/viewport resize keeps the session phase, so the controller's
## phase-change refresh never re-runs: an open Pause card and the Result
## buttons must follow it.
func _on_viewport_resized() -> void:
	if _pause_layout:
		_follow_pause_viewport()
	else:
		_follow_result_viewport()

## Every inline icon is an accessible image, never a bare glyph: the pinned
## RichTextLabel parser uses the tag's `alt` as that ROLE_IMAGE's name, and
## the catalogue kind humanised is already the word the icon stands for
## ("Population", "Surface Cold"). Art, size and visible text are unchanged.
func _inline_icon(group: String, kind: String, size := 18) -> String:
	return HudHelpers.inline_icon(group, kind, size)

func _set_bbcode(label: RichTextLabel, markup: String) -> void:
	if label.text != markup:
		label.text = markup
