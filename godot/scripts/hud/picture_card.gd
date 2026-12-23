extends Button

## A build, training or room card: art that breaks out of the frame's top, the
## price on a plate at the bottom, and the normal / selected / unaffordable /
## locked looks. The control's rect starts 20 px above the frame.
## Leave Button's own `text` and `icon` empty.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")

enum State { NORMAL, SELECTED, UNAFFORDABLE, LOCKED }

## Glow centre, glow rim, border. NORMAL takes its glow from `family`.
const LOOKS := {
	State.SELECTED: [Color("2fb4ca"), Color("0d3a46"), Color("7ff3ff")],
	State.UNAFFORDABLE: [Color("33201f"), Color("120b0c"), Color("b04a3a")],
	State.LOCKED: [Color("3a5266"), Color("121c26"), Color("7fa9c4")],
}
const NORMAL_BORDER := Color("8ba2b5")
const LOCK_BORDER := Color("7fd8ff")
const FRAME_TOP := 20.0
const COST_TOP := 93.0
const COST_HEIGHT := 25.0

## Any texture; it is trimmed to its opaque pixels.
@export var art: Texture2D:
	set(value):
		if value != art:
			art = value
			queue_redraw()
@export var family := HudStyle.Family.CITY:
	set(value):
		if value != family:
			family = value
			queue_redraw()
## NORMAL turns itself unaffordable while `set_costs` says a resource is short.
@export var state := State.NORMAL:
	set(value):
		if value != state:
			state = value
			queue_redraw()
## 96 for build and training cards, 70 for room cards.
@export var card_width := 96.0:
	set(value):
		if value != card_width:
			card_width = value
			_resize()
## 84 for build and training cards, 98 for room cards.
@export var art_height := 84.0:
	set(value):
		if value != art_height:
			art_height = value
			_resize()
## The kind this unit or tower is strong against, in a green disc top-right.
@export var counter_art: Texture2D:
	set(value):
		if value != counter_art:
			counter_art = value
			_counter = HudStyle.art(value)
			queue_redraw()
## Whether SELECTED raises the card 8 px: the build tray does, room cards don't.
@export var lift_selected := true:
	set(value):
		if value != lift_selected:
			lift_selected = value
			queue_redraw()
## Shown while LOCKED: "25%" with `badge_icon`, or a bare level number.
@export var badge_text := "":
	set(value):
		if value != badge_text:
			badge_text = value
			queue_redraw()
@export var badge_icon: Texture2D:
	set(value):
		if value != badge_icon:
			badge_icon = value
			_badge_art = HudStyle.art(value)
			queue_redraw()

var _counter: Texture2D
var _badge_art: Texture2D
var _amounts := PackedInt32Array([0, 0, 0, 0])
var _short := PackedByteArray([0, 0, 0, 0])
var _popup := true

func _init() -> void:
	theme = HudStyle.tooltip_theme()
	texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	for style in ["normal", "hover", "pressed", "hover_pressed", "disabled", "focus"]:
		add_theme_stylebox_override(style, StyleBoxEmpty.new())
	_resize()

## `cost` is a catalogue row (food/scrap/coal/crystals keys). With `economy`,
## each resource it cannot cover shows red. Cheap to call every frame.
func set_costs(cost: Dictionary, economy: Dictionary = {}) -> void:
	var changed := false
	for i in HudHelpers.CURRENCIES.size():
		var resource: String = HudHelpers.CURRENCIES[i]
		var amount := int(cost.get(resource, 0))
		var short := 1 if not economy.is_empty() and amount > int(economy.get(resource, 0)) else 0
		if amount != _amounts[i] or short != _short[i]:
			_amounts[i] = amount
			_short[i] = short
			changed = true
	if changed:
		queue_redraw()

func is_short() -> bool:
	return _short.has(1)

## `state`, with NORMAL resolved against the price.
func shown_state() -> State:
	return State.UNAFFORDABLE if state == State.NORMAL and is_short() else state

## A translated name for tooltip and screen readers. Pass `popup` false where
## the rich hover card answers the hover, to keep Godot's tooltip away.
func set_hover_name(hover_name: String, popup := true) -> void:
	_popup = popup
	if tooltip_text != hover_name:
		tooltip_text = hover_name
		accessibility_name = hover_name

func _make_custom_tooltip(_for_text: String) -> Object:
	if _popup:
		return null
	# A hidden control is how a Control declines its tooltip.
	var none := Control.new()
	none.visible = false
	return none

## Godot only refreshes a minimum size inside the tree, so a card set up before
## being added takes its size here.
func _ready() -> void:
	size = custom_minimum_size

func _resize() -> void:
	custom_minimum_size = Vector2(card_width,
		maxf(COST_TOP + COST_HEIGHT, FRAME_TOP + art_height + 4.0))
	if is_inside_tree():
		size = custom_minimum_size
	queue_redraw()

func _draw() -> void:
	var item := get_canvas_item()
	var shown := shown_state()
	var mode := get_draw_mode()
	var down := mode == DRAW_PRESSED or mode == DRAW_HOVER_PRESSED
	# A locked card is disabled but keeps its own frosted look.
	var off := mode == DRAW_DISABLED and shown != State.LOCKED
	var lit := is_hovered() and mode != DRAW_DISABLED
	var raised := 8.0 if lift_selected else 0.0
	var lift := raised if shown == State.SELECTED else 4.0 if lit else 0.0
	if down:
		lift -= 3.0
	draw_set_transform(Vector2(0, -lift))

	var width := size.x
	var card := Rect2(0, FRAME_TOP, width, art_height + 4.0)
	var look: Array = LOOKS.get(shown, [])
	var border: Color = NORMAL_BORDER if look.is_empty() else look[2]
	if shown == State.SELECTED:
		HudStyle.halo(item, card, 10.0, 14.0, HudStyle.CYAN_GLOW)
	elif lit:
		HudStyle.halo(item, card, 10.0, 9.0, Color(HudStyle.FOCUS, 0.45))
		border = HudStyle.FOCUS
	HudStyle.shadow(item, card, 10.0, 3.0, 9.0, Color(0, 0, 0, 0.66))
	var glow: GradientTexture2D = HudStyle.family_gradient(family) if look.is_empty() \
		else HudStyle.gradient(PackedColorArray([look[0], look[1]]), PackedFloat32Array(), true)
	var light := 0.6 if down else 1.2 if lit else 1.0
	HudStyle.fill_texture(item, HudStyle.rounded(card, 10.0),
		HudStyle.ellipse_area(card, Vector2(0.5, 0.3)), glow, Color(light, light, light))
	_draw_bottom_shade(item, card)
	if down:
		HudStyle.inner_shade(item, card, Vector4(10, 10, 10, 10), 14.0, Color(0, 0, 0, 0.75))
	HudStyle.plate(item, card, 10.0, Color.TRANSPARENT, border, 2)
	draw_line(card.position + Vector2(8, 2.5), Vector2(card.end.x - 8, card.position.y + 2.5),
		Color(1, 1, 1, 0.33), 1.0)

	if shown == State.LOCKED:
		var frost := Rect2(2, FRAME_TOP + 2.0, width - 4.0, art_height)
		HudStyle.fill_texture(item, HudStyle.rounded(frost, 8.0), frost, HudStyle.art(HudStyle.FROST))

	if art != null:
		var picture: Texture2D
		if off:
			picture = HudStyle.art(art, 0.1, 0.6)
		elif shown == State.LOCKED:
			picture = HudStyle.art(art, 0.2, 0.75)
		elif shown == State.UNAFFORDABLE:
			picture = HudStyle.art(art, 0.45, 0.8)
		else:
			picture = HudStyle.art(art)
		HudStyle.draw_art(item, picture, Rect2(4, 4, width - 8.0, art_height), true, 0.62, 4.0)

	if _counter != null:
		_draw_counter(item, Rect2(width - 32.0, -2.0, 38.0, 38.0))
	if shown == State.LOCKED and not badge_text.is_empty():
		_draw_lock_badge(item, width)
	_draw_costs(item, width, shown == State.LOCKED)

	if has_focus(true):
		# Around the price plate too, which hangs below the frame.
		var ring := card
		ring.size.y = maxf(card.end.y, COST_TOP + COST_HEIGHT) - FRAME_TOP
		HudStyle.plate(item, ring.grow(4.0), 13.0, Color.TRANSPARENT, HudStyle.FOCUS, 2)
	if off:
		HudStyle.plate(item, card, 10.0, Color(0.04, 0.06, 0.09, 0.45))

## CSS `inset 0 -14px 18px`: the frame darkens toward its lower edge.
func _draw_bottom_shade(item: RID, card: Rect2) -> void:
	var clear := Color(0, 0, 0, 0)
	var dark := Color(0, 0, 0, 0.5)
	var top := card.end.y - 28.0
	var low := card.end.y - 8.0
	RenderingServer.canvas_item_add_polygon(item,
		PackedVector2Array([Vector2(2, top), Vector2(card.end.x - 2, top),
			Vector2(card.end.x - 2, low), Vector2(card.end.x - 8, card.end.y - 2),
			Vector2(8, card.end.y - 2), Vector2(2, low)]),
		PackedColorArray([clear, clear, Color(dark, 0.36), dark, dark, Color(dark, 0.36)]))

func _draw_counter(item: RID, disc: Rect2) -> void:
	HudStyle.shadow(item, disc, 19.0, 2.0, 5.0, Color(0, 0, 0, 0.55))
	HudStyle.fill_texture(item, HudStyle.rounded(disc, 19.0),
		HudStyle.ellipse_area(disc, Vector2(0.5, 0.5)),
		HudStyle.family_gradient(HudStyle.Family.GOOD))
	HudStyle.plate(item, disc, 19.0, Color.TRANSPARENT, HudStyle.GREEN, 2)
	HudStyle.draw_art(item, _counter, disc.grow(-5.0), false, 0.0)

func _draw_lock_badge(item: RID, width: float) -> void:
	if _badge_art == null:
		var disc := Rect2((width - 32.0) * 0.5, 50.0, 32.0, 32.0)
		HudStyle.plate(item, disc, 16.0, HudStyle.PLATE, LOCK_BORDER, 2)
		HudStyle.draw_text(item, disc.get_center(), badge_text, 20)
		return
	var text_px := HudStyle.text_width(badge_text, 18)
	var content := 17.0 + 3.0 + text_px
	var pill := Rect2(0, 48.0, maxf(68.0, content + 12.0), 27.0)
	pill.position.x = (width - pill.size.x) * 0.5
	HudStyle.shadow(item, pill, 13.5, 2.0, 5.0, Color(0, 0, 0, 0.6))
	HudStyle.plate(item, pill, 13.5, Color(HudStyle.PLATE, 0.95), LOCK_BORDER, 1)
	var x := pill.position.x + (pill.size.x - content) * 0.5
	HudStyle.draw_art(item, _badge_art, Rect2(x, pill.position.y + 3.0, 17.0, 21.0), false, 0.0)
	HudStyle.draw_text(item, Vector2(x + 20.0 + text_px * 0.5, pill.get_center().y), badge_text, 18)

func _draw_costs(item: RID, width: float, locked: bool) -> void:
	var content := 0.0
	for i in _amounts.size():
		if _amounts[i] > 0:
			# Icon, 2 px, number; 2 px more between prices.
			content += (2.0 if content > 0.0 else 0.0) + 22.0 \
				+ ceilf(HudStyle.text_width(str(_amounts[i]), 18))
	if content == 0.0:
		return
	var tag := Rect2(0, COST_TOP, content + 12.0, COST_HEIGHT)
	tag.position.x = roundf((width - tag.size.x) * 0.5)
	HudStyle.shadow(item, tag, 7.0, 2.0, 5.0, Color(0, 0, 0, 0.72))
	HudStyle.plate(item, tag, 7.0, Color("0a1118"), Color("6f879b"), 1)
	var x := tag.position.x + 4.0
	var mid := tag.get_center().y
	for i in _amounts.size():
		if _amounts[i] <= 0:
			continue
		var resource: String = HudHelpers.CURRENCIES[i]
		HudStyle.draw_art(item, HudStyle.icon("resources", resource),
			Rect2(x, mid - 11.0, 20.0, 22.0), false, 0.0)
		var number := str(_amounts[i])
		var number_px := ceilf(HudStyle.text_width(number, 18))
		HudStyle.draw_text(item, Vector2(x + 22.0 + number_px * 0.5, mid), number, 18,
			HudStyle.TEXT_SHORT if _short[i] == 1 and not locked else HudStyle.TEXT)
		x += 24.0 + number_px
