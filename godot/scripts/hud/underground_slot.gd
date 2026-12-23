extends Button

## One room slot of the cut-away: the room's picture or the dug-out hole, its
## output, the build progress and time left, or the plus when the armed room can
## go here.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")

const ART := {
	"": preload("res://assets/ui/underground/room_empty.png"),
	"Shelter": preload("res://assets/ui/underground/room_shelter.png"),
	"Greenhouse": preload("res://assets/ui/underground/room_greenhouse.png"),
	"CoalVein": preload("res://assets/ui/underground/room_coal_vein.png"),
	"GeothermalTap": preload("res://assets/ui/underground/room_geothermal_tap.png"),
	"Lab": preload("res://assets/ui/underground/room_lab.png"),
	"DeepMine": preload("res://assets/ui/underground/room_deep_mine.png"),
}
const SIZE := Vector2(196, 104)
## Top-left, top-right, bottom-right, bottom-left.
const CORNERS := Vector4(28, 27, 8, 8)
const FRAME_BUILT := Color("b7a184")
const FRAME_EMPTY := Color("2d3945")
const FRAME_ELIGIBLE := Color("4fe6f7")
const GAP := Color("12181f")

## The room here, "" for an empty slot.
var kind := ""
var complete := false
## The armed room can be built here now.
var eligible := false

var _chip := Chip.new()
var _bar := ProgressBar.new()
var _time := Chip.new()

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	for style in ["normal", "hover", "pressed", "hover_pressed", "disabled", "focus"]:
		add_theme_stylebox_override(style, StyleBoxEmpty.new())
	custom_minimum_size = SIZE
	size = SIZE
	disabled = true
	for chip: Chip in [_chip, _time]:
		chip.mouse_filter = Control.MOUSE_FILTER_IGNORE
		chip.visible = false
		add_child(chip)
	_chip.chip_height = 28.0
	_chip.icon_size = 23.0
	_chip.resized.connect(_place_chips)
	_time.icon = HudStyle.icon("status", "time")
	_time.resized.connect(_place_chips)
	HudStyle.style_bar(_bar, HudStyle.AMBER, false)
	_bar.max_value = 1.0
	_bar.step = 0.0
	_bar.position = Vector2(12, SIZE.y - 20.0)
	_bar.size = Vector2(SIZE.x - 24.0, 12)
	_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_bar.visible = false
	add_child(_bar)

## A translated name for tooltip and screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

## `slot` is one underground_snapshot() slot.
func show_slot(slot: Dictionary, can_build: bool) -> void:
	var new_kind := str(slot.get("kind", ""))
	var new_complete := bool(slot.get("complete", false))
	if new_kind != kind or new_complete != complete or can_build != eligible:
		kind = new_kind
		complete = new_complete
		eligible = can_build
		queue_redraw()
	var output: Dictionary = slot.get("output", {})
	_chip.visible = complete and not output.is_empty()
	if _chip.visible:
		_chip.icon = Facts.output_icon(str(output.kind))
		_chip.text = Facts.amount_text(output)
	var building := kind != "" and not complete
	_bar.visible = building
	_time.visible = building
	if building:
		_bar.value = float(slot.get("progress", 0.0))
		_time.text = HudHelpers.clock(float(slot.get("remaining", 0.0)))

func _place_chips() -> void:
	_chip.position = Vector2(SIZE.x - 8.0 - _chip.size.x, SIZE.y - 6.0 - _chip.size.y)
	_time.position = Vector2(SIZE.x - 8.0 - _time.size.x, _bar.position.y - 4.0 - _time.size.y)

func _draw() -> void:
	var item := get_canvas_item()
	var rect := Rect2(Vector2.ZERO, size)
	var hot := not disabled and is_hovered()
	if eligible:
		HudStyle.halo(item, rect.grow(5.0), 30.0, 16.0, HudStyle.CYAN_GLOW)
	var frame := FRAME_ELIGIBLE if eligible else FRAME_BUILT if kind != "" else FRAME_EMPTY
	_ring(rect, 7.0, GAP)
	_ring(rect, 3.0, HudStyle.FOCUS if hot else frame)
	var art: Texture2D
	if kind == "":
		art = HudStyle.art(ART[""], 0.8, 0.7 if hot else 0.42)
	elif complete:
		art = HudStyle.art(ART[kind])
	else:
		art = HudStyle.art(ART[kind], 0.3, 0.55)
	# The picture covers the slot, keeping its shape.
	var fit := art.get_size() * maxf(rect.size.x / art.get_width(), rect.size.y / art.get_height())
	HudStyle.fill_texture(item, HudStyle.rounded_corners(rect, CORNERS),
		Rect2(rect.get_center() - fit * 0.5, fit), art)
	if eligible:
		var at := rect.get_center()
		draw_circle(at, 20.0, Color("0d3b47"), true, -1.0, true)
		draw_arc(at, 20.0, 0.0, TAU, 48, FRAME_ELIGIBLE, 3.0, true)
		draw_rect(Rect2(at - Vector2(11, 2.5), Vector2(22, 5)), Color("d6fbff"))
		draw_rect(Rect2(at - Vector2(2.5, 11), Vector2(5, 22)), Color("d6fbff"))
	if has_focus(true):
		var reach := rect.grow(9.0)
		var points := HudStyle.rounded_corners(reach, CORNERS + Vector4(9, 9, 9, 9))
		points.append(points[0])
		draw_polyline(points, HudStyle.FOCUS, 2.0, true)

## A rounded plate `grow` px larger than the slot, with a smoothed edge.
func _ring(rect: Rect2, grow: float, color: Color) -> void:
	var points := HudStyle.rounded_corners(rect.grow(grow),
		CORNERS + Vector4(grow, grow, grow, grow))
	HudStyle.fill(get_canvas_item(), points, color)
	points.append(points[0])
	draw_polyline(points, color, 1.0, true)
