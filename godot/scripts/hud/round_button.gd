extends Button

## A medallion: frame art, a lit disc in a colour family, an icon, and as
## needed a progress ring, halo, count badge, key cap or centred text. With
## `passive` it is a picture that only has a hover name.
## Leave Button's own `text` and `icon` empty: use `center_text` and `art`.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const Ring := preload("res://scripts/hud/ring.gd")
const KeyCap := preload("res://scripts/hud/key_cap.gd")

enum Frame { ROUND, SOCKET }
enum Glow { NONE, CYAN, EMBER }

## Sets the control's size; 0 leaves the size to the scene.
@export var diameter := 0.0:
	set(value):
		if value != diameter:
			diameter = value
			custom_minimum_size = Vector2(value, value)
			if is_inside_tree():
				size = custom_minimum_size
## Any texture; it is trimmed to its opaque pixels.
@export var art: Texture2D:
	set(value):
		if value != art:
			art = value
			_art = HudStyle.art(value)
			queue_redraw()
## Icon box as a share of the diameter.
@export var art_scale := 0.64:
	set(value):
		if value != art_scale:
			art_scale = value
			queue_redraw()
## Moves the icon down by this share of the diameter.
@export var art_offset_y := 0.0:
	set(value):
		if value != art_offset_y:
			art_offset_y = value
			queue_redraw()
@export var family := HudStyle.Family.STEEL:
	set(value):
		if value != family:
			family = value
			queue_redraw()
@export var frame := Frame.ROUND:
	set(value):
		if value != frame:
			frame = value
			queue_redraw()
## 0..1; below 0 there is no ring.
@export var ring_ratio := -1.0:
	set(value):
		value = -1.0 if value < 0.0 else snappedf(minf(value, 1.0), Ring.STEP)
		if value != ring_ratio:
			ring_ratio = value
			queue_redraw()
@export var ring_color := HudStyle.CYAN:
	set(value):
		if value != ring_color:
			ring_color = value
			queue_redraw()
@export var ring_track := HudStyle.TRACK:
	set(value):
		if value != ring_track:
			ring_track = value
			queue_redraw()
@export var badge_text := "":
	set(value):
		if value != badge_text:
			badge_text = value
			queue_redraw()
## The badge's border colour.
@export var badge_color := HudStyle.CYAN:
	set(value):
		if value != badge_color:
			badge_color = value
			queue_redraw()
## Badge on the top-left corner instead of the top-right.
@export var badge_left := false:
	set(value):
		if value != badge_left:
			badge_left = value
			queue_redraw()
## Shows a key cap on the top-right corner.
@export var key_text := "":
	set(value):
		if value == key_text:
			return
		key_text = value
		if _key == null:
			_key = KeyCap.new()
			add_child(_key)
		_key.text = value
		_key.visible = not value.is_empty()
		_place_key()
@export var glow := Glow.NONE:
	set(value):
		if value != glow:
			glow = value
			queue_redraw()
## Grey icon without disabling the button (a locked marker, a stalled job).
@export var greyed := false:
	set(value):
		if value != greyed:
			greyed = value
			queue_redraw()
## A number or a short word over the disc; not translated.
@export var center_text := "":
	set(value):
		if value != center_text:
			center_text = value
			queue_redraw()
## 0 is a third of the diameter.
@export var center_font_size := 0:
	set(value):
		if value != center_font_size:
			center_font_size = value
			queue_redraw()
## Not clickable or focusable, and no hover or pressed looks.
@export var passive := false:
	set(value):
		if value != passive:
			passive = value
			focus_mode = Control.FOCUS_NONE if value else Control.FOCUS_ALL
			button_mask = 0 if value else MOUSE_BUTTON_MASK_LEFT
			queue_redraw()

## Returns a richer hover popup than the plain name, when set.
var make_tip := Callable()

var _art: Texture2D
var _key: Control

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	for style in ["normal", "hover", "pressed", "hover_pressed", "disabled", "focus"]:
		add_theme_stylebox_override(style, StyleBoxEmpty.new())

func _ready() -> void:
	if diameter > 0.0:
		size = Vector2(diameter, diameter)

## A translated hover name, also read by screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

## Only the round frame takes the pointer; its corners belong to what is behind.
func _has_point(point: Vector2) -> bool:
	return point.distance_to(size * 0.5) <= minf(size.x, size.y) * 0.5

## Whether the button is on screen under this window position.
func covers(at: Vector2) -> bool:
	return is_visible_in_tree() and _has_point(get_global_transform().affine_inverse() * at)

func _make_custom_tooltip(_for_text: String) -> Object:
	return make_tip.call() if make_tip.is_valid() else null

func _notification(what: int) -> void:
	if what == NOTIFICATION_RESIZED:
		_place_key()

func _place_key() -> void:
	if _key != null:
		var side := minf(size.x, size.y)
		_key.position = Vector2(roundf(side * 0.68), -roundf(side * 0.07))

func _draw() -> void:
	var item := get_canvas_item()
	var side := minf(size.x, size.y)
	var center := size * 0.5
	var rect := Rect2(center - Vector2(side, side) * 0.5, Vector2(side, side))
	var mode := DRAW_NORMAL if passive else get_draw_mode()
	var down := mode == DRAW_PRESSED or mode == DRAW_HOVER_PRESSED
	var lit := not passive and is_hovered() and mode != DRAW_DISABLED
	var off := mode == DRAW_DISABLED

	if glow != Glow.NONE and not off:
		# Starts under the frame, whose edge is ragged between the bolts.
		HudStyle.halo(item, rect.grow(-side * 0.08), side * 0.42, side * 0.25,
			HudStyle.CYAN_GLOW if glow == Glow.CYAN else HudStyle.EMBER_GLOW)
	var dim := 0.6 if off else 1.0
	var frame_art := HudStyle.art(
		HudStyle.FRAME_ROUND if frame == Frame.ROUND else HudStyle.FRAME_SOCKET)
	RenderingServer.canvas_item_add_texture_rect(item, rect, frame_art.get_rid(), false,
		Color(dim, dim, dim))

	var disc := rect.grow(-side * 0.13)
	var light := 0.6 if down else 1.35 if lit else dim
	var outline := HudStyle.rounded(disc, disc.size.x * 0.5)
	HudStyle.fill_texture(item, outline, HudStyle.circle_area(disc, Vector2(0.5, 0.35)),
		HudStyle.family_gradient(family), Color(light, light, light))
	var rim: Color = HudStyle.FAMILY_COLORS[family][1]
	draw_arc(center, disc.size.x * 0.5, 0.0, TAU, 64, rim, 1.0, true)
	if down:
		draw_arc(center, disc.size.x * 0.5 - 2.0, 0.0, TAU, 64, Color(0, 0, 0, 0.65), 4.0, true)

	if ring_ratio >= 0.0:
		Ring.draw_on(item, center, side * 0.5 + 5.0, Ring.WIDTH, ring_ratio, ring_color,
			ring_track)

	if _art != null:
		var grey := greyed or off
		var shown := HudStyle.art(art, 0.1, 0.62) if grey else _art
		var box := Rect2(
			rect.position + Vector2(1.0 - art_scale, 1.0 - art_scale) * side * 0.5
				+ Vector2(0, art_offset_y * side),
			Vector2(art_scale, art_scale) * side)
		if down:
			box = box.grow(-side * 0.035)
			box.position.y += 2.0
		elif lit:
			box = box.grow(side * 0.025)
		HudStyle.draw_art(item, shown, box, false, 0.0 if grey else 0.66)

	if not center_text.is_empty():
		var font_px := center_font_size if center_font_size > 0 else int(side * 0.34)
		HudStyle.draw_text(item, center, center_text, font_px,
			Color(HudStyle.TEXT, dim))

	if lit:
		draw_arc(center, disc.size.x * 0.5 + 1.0, 0.0, TAU, 64, Color(HudStyle.FOCUS, 0.8),
			2.0, true)
	if not passive and has_focus(true):
		var reach := side * 0.5 + (9.0 if ring_ratio >= 0.0 else 3.0)
		draw_arc(center, reach, 0.0, TAU, 64, HudStyle.FOCUS, 2.0, true)

	if not badge_text.is_empty():
		var at := rect.position + Vector2(-8.0 if badge_left else side - 18.0, -2.0)
		HudStyle.draw_badge(item, at, badge_text, badge_color)
