extends Control

## A conic progress ring, clockwise from the top. It fills the control's
## inscribed circle, or draws inside another widget through `draw_on`.

const HudStyle := preload("res://scripts/hud/hud_style.gd")

## The mockups' medallion ring width.
const WIDTH := 7.5
## Smallest visible change: a countdown moving less than this is not redrawn.
const STEP := 0.002
const SEGMENTS := 72

## 0..1.
var ratio := 0.0:
	set(value):
		value = snappedf(clampf(value, 0.0, 1.0), STEP)
		if value != ratio:
			ratio = value
			queue_redraw()
var color := HudStyle.CYAN:
	set(value):
		if value != color:
			color = value
			queue_redraw()
var track_color := HudStyle.TRACK:
	set(value):
		if value != track_color:
			track_color = value
			queue_redraw()
var width := WIDTH:
	set(value):
		if value != width:
			width = value
			queue_redraw()

func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE

func _draw() -> void:
	draw_on(get_canvas_item(), size * 0.5, minf(size.x, size.y) * 0.5, width, ratio, color,
		track_color)

static func draw_on(item: RID, center: Vector2, outer_radius: float, ring_width: float,
		filled: float, ring_color: Color, track: Color) -> void:
	var radius := outer_radius - ring_width * 0.5
	_arc(item, center, radius, ring_width, 1.0, track)
	if filled > 0.0:
		_arc(item, center, radius, ring_width, filled, ring_color)

static func _arc(item: RID, center: Vector2, radius: float, ring_width: float,
		share: float, arc_color: Color) -> void:
	var segments := maxi(2, ceili(SEGMENTS * share))
	var points := PackedVector2Array()
	points.resize(segments + 1)
	for i in segments + 1:
		var angle := -PI * 0.5 + TAU * share * i / segments
		points[i] = center + Vector2(cos(angle), sin(angle)) * radius
	RenderingServer.canvas_item_add_polyline(item, points, PackedColorArray([arc_color]),
		ring_width, true)
