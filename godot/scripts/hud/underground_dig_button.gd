extends Button

## The dig row's button: the next level's rock, and either its price and time on
## a hazard-striped plate or, while it is being dug, the progress and time left.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")

const ART := preload("res://assets/ui/underground/room_dig.png")
const ART_RECT := Rect2(0, 0, 300, 92)
const PLATE_RECT := Rect2(320, 20, 270, 60)
## Top-left, top-right, bottom-right, bottom-left.
const CORNERS := Vector4(26, 46, 46, 8)
## One orange plus one dark stripe, measured along the x axis.
const STRIPE_PITCH := 39.6

## [icon, number, short] per price, then the time.
var _prices: Array = []
var _digging := false
var _affordable := false
var _bar := ProgressBar.new()
var _time := Chip.new()

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	for style in ["normal", "hover", "pressed", "hover_pressed", "disabled", "focus"]:
		add_theme_stylebox_override(style, StyleBoxEmpty.new())
	custom_minimum_size = Vector2(PLATE_RECT.end.x, ART_RECT.size.y)
	size = custom_minimum_size
	disabled = true
	# The right half of the picture is left calm for these.
	HudStyle.style_bar(_bar, HudStyle.AMBER, false)
	_bar.max_value = 1.0
	_bar.step = 0.0
	_bar.position = Vector2(150, 24)
	_bar.size = Vector2(132, 16)
	_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_bar.visible = false
	add_child(_bar)
	_time.chip_height = 28.0
	_time.icon = HudStyle.icon("status", "time")
	_time.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_time.visible = false
	_time.resized.connect(func() -> void:
		_time.position = Vector2(_bar.position.x + (_bar.size.x - _time.size.x) * 0.5, 48))
	add_child(_time)

## A translated name for tooltip and screen readers.
func set_hover_name(hover_name: String) -> void:
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

## `snap` is underground_snapshot().
func show_dig(snap: Dictionary, economy: Dictionary, playing: bool) -> void:
	var digging := bool(snap.get("excavating", false))
	var prices: Array = []
	var affordable := true
	if digging:
		_bar.value = float(snap.get("progress", 0.0))
		_time.text = HudHelpers.clock(float(snap.get("remaining", 0.0)))
	else:
		var cost: Dictionary = snap.get("next_cost", {})
		for resource: String in HudHelpers.CURRENCIES:
			var amount := int(cost.get(resource, 0))
			if amount <= 0:
				continue
			var short := Facts.is_short(cost, economy, resource)
			affordable = affordable and not short
			prices.append([HudStyle.icon("resources", resource), str(amount), short])
		prices.append([HudStyle.icon("status", "time"),
			HudHelpers.clock(float(snap.get("next_seconds", 0))), false])
	_bar.visible = digging
	_time.visible = digging
	var off := digging or not playing
	if digging != _digging or prices != _prices or affordable != _affordable or off != disabled:
		_digging = digging
		_prices = prices
		_affordable = affordable
		disabled = off
		queue_redraw()

func _draw() -> void:
	var item := get_canvas_item()
	var mode := get_draw_mode()
	var down := mode == DRAW_PRESSED or mode == DRAW_HOVER_PRESSED
	var hot := not disabled and is_hovered()
	var outline := HudStyle.rounded_corners(ART_RECT, CORNERS)
	if not disabled and _affordable:
		HudStyle.halo(item, ART_RECT.grow(3.0), 36.0, 18.0, HudStyle.EMBER_GLOW)
	var rim := HudStyle.rounded_corners(ART_RECT.grow(5.0), CORNERS + Vector4(5, 5, 5, 5))
	HudStyle.fill(item, rim, HudStyle.FOCUS if hot else Color("0d1217"))
	rim.append(rim[0])
	draw_polyline(rim, HudStyle.FOCUS if hot else Color("0d1217"), 1.0, true)
	var light := 0.7 if down else 1.25 if hot else 1.0
	HudStyle.fill_texture(item, outline, ART_RECT, HudStyle.art(ART), Color(light, light, light))
	if not _digging:
		_draw_plate(item, hot)
	if disabled and not _digging:
		var shade := Color(0.04, 0.06, 0.09, 0.45)
		HudStyle.fill(item, outline, shade)
		HudStyle.plate(item, PLATE_RECT, 12.0, shade)
	if has_focus(true):
		HudStyle.plate(item, Rect2(Vector2.ZERO, size).grow(9.0), 16.0, Color.TRANSPARENT,
			HudStyle.FOCUS, 2)

func _draw_plate(item: RID, hot: bool) -> void:
	HudStyle.shadow(item, PLATE_RECT, 12.0, 4.0, 12.0, Color(0, 0, 0, 0.73))
	var outline := HudStyle.rounded(PLATE_RECT, 12.0)
	HudStyle.fill(item, outline, Color("1a1410"))
	var height := PLATE_RECT.size.y
	var at := PLATE_RECT.position
	var stripe := 0.0
	while stripe < PLATE_RECT.size.x + height:
		var band := PackedVector2Array([at + Vector2(stripe, 0),
			at + Vector2(stripe + STRIPE_PITCH * 0.5, 0),
			at + Vector2(stripe + STRIPE_PITCH * 0.5 - height, height),
			at + Vector2(stripe - height, height)])
		for part in Geometry2D.intersect_polygons(outline, band):
			HudStyle.fill(item, part, Color("ffc46a") if hot else Color("ffa12e"))
		stripe += STRIPE_PITCH
	var inner := PLATE_RECT.grow(-5.0)
	HudStyle.fill_texture(item, HudStyle.rounded(inner, 8.0), inner,
		HudStyle.gradient(PackedColorArray([Color("33414e"), Color("111921")])))

	# Icon, number; 8 px more before each further price.
	var content := -8.0 - 5.0
	for price: Array in _prices:
		content += 8.0 + 30.0 + 5.0 + HudStyle.text_width(price[1], 23) + 5.0
	var x := inner.get_center().x - content * 0.5
	var mid := inner.get_center().y
	for price: Array in _prices:
		HudStyle.draw_art(item, price[0], Rect2(x, mid - 15.0, 30, 30), false, 0.0)
		var width := HudStyle.text_width(price[1], 23)
		HudStyle.draw_text(item, Vector2(x + 35.0 + width * 0.5, mid), price[1], 23,
			HudStyle.TEXT_SHORT if price[2] else HudStyle.TEXT)
		x += 30.0 + 5.0 + width + 5.0 + 8.0
