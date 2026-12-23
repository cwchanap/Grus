extends Control

## Everything behind the rooms: rock, sky, the surface with a few buildings and
## the ladder shaft. Rock and shaft slide with the scroll area above them.
## Coordinates are the 1280×720 mockup's, centred on wider windows.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const ROCK := preload("res://assets/ui/underground/rock_wall.png")
const SHAFT := preload("res://assets/ui/underground/shaft.png")
const SURFACE := preload("res://assets/ui/underground/surface_strip.png")

const ROCK_SCALE := 0.5
const SKY_HEIGHT := 222.0
const SURFACE_TOP := 159.0
const SHAFT_RECT := Rect2(180, 204, 62, 0)
## Kind and mockup rect of the buildings standing on the snow.
const SKYLINE := [
	["Bunkhouse", Rect2(226, 142, 58, 58)],
	["Depot", Rect2(300, 148, 56, 54)],
	["Barracks", Rect2(800, 142, 70, 60)],
	["GunTurret", Rect2(906, 148, 54, 52)],
	["CoalFurnace", Rect2(976, 142, 58, 60)],
]

## The scroll area's offset.
var scrolled := 0.0:
	set(value):
		if value != scrolled:
			scrolled = value
			queue_redraw()

func _init() -> void:
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	texture_repeat = CanvasItem.TEXTURE_REPEAT_ENABLED
	resized.connect(queue_redraw)

func _draw() -> void:
	var item := get_canvas_item()
	var shift := roundf((size.x - 1280.0) * 0.5)
	draw_texture_rect_region(ROCK, Rect2(Vector2.ZERO, size),
		Rect2(Vector2(0, scrolled) / ROCK_SCALE, size / ROCK_SCALE))
	draw_texture_rect(HudStyle.gradient(PackedColorArray([Color("0d1b2b"), Color("27435c")]),
		PackedFloat32Array([0.0, 0.88])), Rect2(0, 0, size.x, SKY_HEIGHT), false)
	for entry: Array in SKYLINE:
		var rect: Rect2 = entry[1]
		rect.position.x += shift
		HudStyle.draw_art(item, HudStyle.kind_art(entry[0]), rect, true, 0.0, 0.0,
			Color(0.8, 0.8, 0.8))
	# The strip is drawn at half size, repeating across.
	draw_texture_rect_region(SURFACE, Rect2(0, SURFACE_TOP, size.x, SURFACE.get_height() * 0.5),
		Rect2(0, 0, size.x * 2.0, SURFACE.get_height()))
	var scale_by := SHAFT_RECT.size.x / SHAFT.get_width()
	var shaft := Rect2(SHAFT_RECT.position.x + shift, SHAFT_RECT.position.y, SHAFT_RECT.size.x,
		size.y - SHAFT_RECT.position.y)
	draw_texture_rect_region(SHAFT, shaft, Rect2(0,
		(scrolled + SHAFT_RECT.position.y - SKY_HEIGHT) / scale_by,
		SHAFT.get_width(), shaft.size.y / scale_by))
