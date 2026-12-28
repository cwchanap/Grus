extends RefCounted

## The mockups' colours, gradients, StyleBoxes and draw helpers, in one place.
## Draw helpers take a canvas item RID so widgets and StyleBoxes share them.

const HudHelpers := preload("res://scripts/hud_helpers.gd")
## Box, an inner class, reaches the static helpers through this.
const Style := preload("res://scripts/hud/hud_style.gd")
const BuildingView := preload("res://scripts/building_view.gd")

const FONT := preload("res://assets/fonts/BarlowCondensed-Bold.ttf")
const FRAME_ROUND := preload("res://assets/ui/frostline/ui/round_button.png")
const FRAME_SOCKET := preload("res://assets/ui/frostline/ui/socket.png")
const FROST := preload("res://assets/ui/frostline/ui/frost_overlay.png")

const TEXT := Color("eef6fb")
## A short resource's number on a card.
const TEXT_SHORT := Color("ff8f7a")
const TEXT_REFUSED := Color("ff9a86")
## Key cap lettering.
const INK := Color("0d1721")
const CYAN := Color("38d3e6")
const CYAN_BRIGHT := Color("4fe6f7")
const CYAN_GLOW := Color("38e6f7d0")
const EMBER_GLOW := Color("ff9a3cc0")
const AMBER := Color("ffa12e")
const GOLD := Color("ffc04a")
const GREEN := Color("5fe08a")
## The emphasized "next" number on the reinforcement hover rows (the mockup's).
const GREEN_NEXT := Color("8df0ac")
const RED := Color("ff5a40")
const BORDER := Color("5b7084")
const PLATE := Color("0c131b")
const TRACK := Color("0b1219")
const FOCUS := Color("f2fcff")

## Each name is a radial gradient: a lit centre and a dark rim.
enum Family {
	STEEL, SLATE, OFF, EMPTY, BROWN, IDLE, EMBER, HOT, ALERT, RUST, DANGER,
	WAVE, RC, TEAL, PLAY, GOOD,
	CITY, DEFENSE, UNIT, GREENHOUSE, COAL, TAP, DEEP,
}

const FAMILY_COLORS := {
	Family.STEEL: [Color("2b3d50"), Color("0d151e")],
	Family.SLATE: [Color("33485b"), Color("0f1820")],
	Family.OFF: [Color("2b3947"), Color("0d141c")],
	Family.EMPTY: [Color("0c131a"), Color("070b10")],
	Family.BROWN: [Color("7a4a1c"), Color("1e130a")],
	Family.IDLE: [Color("8a6420"), Color("22180a")],
	Family.EMBER: [Color("8a3414"), Color("260d07")],
	Family.HOT: [Color("8a2d14"), Color("240b07")],
	Family.ALERT: [Color("7a2216"), Color("200a08")],
	Family.RUST: [Color("6b2a1c"), Color("1c0d0a")],
	Family.DANGER: [Color("5a1f16"), Color("1b0c0a")],
	Family.WAVE: [Color("3b4c5c"), Color("0e161e")],
	Family.RC: [Color("24586a"), Color("0b1b24")],
	Family.TEAL: [Color("1f8296"), Color("0c2b36")],
	Family.PLAY: [Color("25a9bf"), Color("0c3b48")],
	Family.GOOD: [Color("2c6b3f"), Color("0c1f14")],
	Family.CITY: [Color("a8682a"), Color("2a1a0f")],
	Family.DEFENSE: [Color("4a7391"), Color("131e29")],
	Family.UNIT: [Color("3f6a86"), Color("101d28")],
	Family.GREENHOUSE: [Color("4c7a2a"), Color("15260f")],
	Family.COAL: [Color("5c4a3c"), Color("1a1512")],
	Family.TAP: [Color("a33a16"), Color("34100a")],
	Family.DEEP: [Color("444444"), Color("111111")],
}

const DEFENSE_KINDS := ["Wall", "Gate", "GunTurret", "FlameTower", "CrystalLance"]
const ROOM_FAMILIES := {
	"Shelter": Family.CITY, "Greenhouse": Family.GREENHOUSE, "CoalVein": Family.COAL,
	"GeothermalTap": Family.TAP, "Lab": Family.TEAL, "DeepMine": Family.DEEP,
}
const UNIT_KINDS := ["Worker", "Guard", "Rifleman", "Swarmer", "Spitter", "Brute", "Behemoth"]
## Painted art is 512 px; nothing in the HUD draws it above this.
const ART_LIMIT := 384
const CORNER_STEPS := 10

static var _art := {}
static var _kind_art := {}
static var _gradients := {}
static var _flats := {}
static var _shadows := {}
static var _tooltip_theme: Theme

# --- Pictures ---

## The texture cut to its opaque pixels and given mipmaps, so it lays out like
## the mockup and stays clean when drawn small. Cached per texture and filter.
## Give a TextureRect showing it TEXTURE_FILTER_LINEAR_WITH_MIPMAPS.
static func art(texture: Texture2D, saturation := 1.0, brightness := 1.0) -> Texture2D:
	if texture == null:
		return null
	var key := [texture, saturation, brightness]
	if not _art.has(key):
		_art[key] = _prepare_art(texture, saturation, brightness)
	return _art[key] as Texture2D

static func _prepare_art(texture: Texture2D, saturation: float, brightness: float) -> Texture2D:
	var source := texture.get_image()
	if source == null or source.is_empty():
		return texture
	# The headless renderer hands out the texture's own image, so edit a copy.
	var image := source.duplicate() as Image
	if image.is_compressed():
		image.decompress()
	image.clear_mipmaps()
	image.convert(Image.FORMAT_RGBA8)
	var used := image.get_used_rect()
	if used.has_area():
		image = image.get_region(used)
	var longest := maxi(image.get_width(), image.get_height())
	if longest > ART_LIMIT:
		var shrink := float(ART_LIMIT) / longest
		image.resize(maxi(1, roundi(image.get_width() * shrink)),
			maxi(1, roundi(image.get_height() * shrink)), Image.INTERPOLATE_LANCZOS)
	if saturation != 1.0 or brightness != 1.0:
		image.adjust_bcs(brightness, 1.0, saturation)
	image.generate_mipmaps()
	return ImageTexture.create_from_image(image)

## `group` is a folder under assets/ui/icons; `kind` any catalogue spelling.
static func icon(group: String, kind: String) -> Texture2D:
	return art(HudHelpers.icon_for_kind(group, kind))

## The picture of a unit, building or room kind, as the mockups use it: painted
## art, except Wall and Gate (icons), then whichever icon exists. `action` asks
## for a unit's working pose.
static func kind_art(kind: String, action := false) -> Texture2D:
	var key := [kind, action]
	if not _kind_art.has(key):
		_kind_art[key] = _find_kind_art(kind, action)
	return _kind_art[key] as Texture2D

static func _find_kind_art(kind: String, action: bool) -> Texture2D:
	var snake := kind.to_snake_case()
	var path := ""
	if UNIT_KINDS.has(kind):
		path = "res://assets/units/painted/%s%s.png" % [snake, "_action" if action else ""]
	elif kind == "ConstructionSite":
		path = "res://assets/structures/painted/construction_site.png"
	elif kind != "Wall" and kind != "Gate":
		path = BuildingView.painted_texture_path(kind)
	if not path.is_empty() and ResourceLoader.exists(path):
		return art(load(path) as Texture2D)
	for group in ["buildings", "underground", "units"]:
		var found := HudHelpers.icon_for_kind(group, kind)
		if found != null:
			return art(found)
	return null

static func family_for_kind(kind: String) -> Family:
	if ROOM_FAMILIES.has(kind):
		return ROOM_FAMILIES[kind]
	if UNIT_KINDS.has(kind):
		return Family.UNIT
	return Family.DEFENSE if DEFENSE_KINDS.has(kind) else Family.CITY

static func hp_color(ratio: float) -> Color:
	if ratio > 0.7:
		return GREEN
	return GOLD if ratio > 0.35 else RED

# --- Gradients and StyleBoxes ---

## Cached gradient texture. Radial is centred, reaching the last stop at the
## texture's edge; linear runs top to bottom, or left to right.
static func gradient(colors: PackedColorArray, offsets := PackedFloat32Array(),
		radial := false, vertical := true) -> GradientTexture2D:
	# Packed arrays are shared by reference: copy what is kept or appended to.
	var key := [colors.duplicate(), offsets.duplicate(), radial, vertical]
	if _gradients.has(key):
		return _gradients[key]
	var stops := offsets.duplicate()
	if stops.is_empty():
		for i in colors.size():
			stops.append(float(i) / maxi(1, colors.size() - 1))
	var ramp := Gradient.new()
	ramp.offsets = stops
	ramp.colors = colors
	var texture := GradientTexture2D.new()
	texture.gradient = ramp
	if radial:
		texture.width = 128
		texture.height = 128
		texture.fill = GradientTexture2D.FILL_RADIAL
		texture.fill_from = Vector2(0.5, 0.5)
		texture.fill_to = Vector2(1.0, 0.5)
	else:
		texture.width = 8 if vertical else 128
		texture.height = 128 if vertical else 8
		texture.fill_from = Vector2.ZERO
		texture.fill_to = Vector2(0, 1) if vertical else Vector2(1, 0)
	_gradients[key] = texture
	return texture

static func family_gradient(family: Family) -> GradientTexture2D:
	return gradient(PackedColorArray(FAMILY_COLORS[family]), PackedFloat32Array(), true)

## The dark tray behind cards, and the pause screen's control tiles.
static func dock_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("1d2833ee"), Color("0b1118f5")])
	box.border_color = Color("52677a")
	box.bevel = Color("b5cfdf66")
	box.inset_depth = 24.0
	box.inset_color = Color(0, 0, 0, 0.36)
	box.set_shadow(4, 12, Color(0, 0, 0, 0.6))
	return box

## The top bar's number plate. For the population fill set `ratio` and
## `ratio_color`, then queue_redraw() the control showing it.
static func pill_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("24303d"), Color("0f161f")])
	box.radius = Vector4(6, 16, 16, 6)
	box.border_color = BORDER
	box.bevel = Color("a9c3d655")
	box.set_shadow(3, 8, Color(0, 0, 0, 0.55))
	box.ratio_color = Color("3f6d8a")
	return box

## The rich hover card's plate.
static func hover_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("22303ef7"), Color("0c131bfa")])
	box.radius = Vector4(12, 12, 12, 12)
	box.border_color = CYAN_BRIGHT
	box.border_width = 2
	box.bevel = Color("d9f8ff88")
	box.set_shadow(8, 20, Color(0, 0, 0, 0.75))
	return box

## The City / Defense tab that sits against the tray's left edge.
static func tab_box(selected: bool) -> Box:
	var box := Box.new()
	if selected:
		box.colors = PackedColorArray([Color("1f8296"), Color("0c2b36")])
		box.radial_center = Vector2(0.5, 0.3)
		box.border_color = CYAN_BRIGHT
	else:
		box.colors = PackedColorArray([Color("26323e"), Color("10171f")])
		box.border_color = Color("52677a")
	box.radius = Vector4(10, 0, 0, 10)
	box.border_width = 2
	box.open_right = true
	return box

## A recessed trough for HP and progress bars.
static func trough_box(corner := 4.0) -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("05090d")])
	box.radius = Vector4(corner, corner, corner, corner)
	box.border_color = Color("7d95a8")
	box.set_shadow(2, 5, Color(0, 0, 0, 0.55))
	return box

## A bar's fill, 1 px inside its trough. `gloss` is the HP bar's top shine.
static func fill_box(color: Color, gloss := true) -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([color])
	var corner := 3.0 if gloss else 5.0
	box.radius = Vector4(corner, corner, corner, corner)
	box.border_width = 0
	box.inset = 1.0
	box.gloss = gloss
	return box

## The furnace gauge: trough and fill, for a ProgressBar's two style boxes.
static func heat_track_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("0a1118")])
	box.radius = Vector4(5, 11, 11, 5)
	box.border_color = BORDER
	box.inset_depth = 5.0
	box.inset_color = Color(0, 0, 0, 0.7)
	box.set_shadow(3, 8, Color(0, 0, 0, 0.55))
	return box

static func heat_fill_box(cold: bool) -> Box:
	var box := Box.new()
	if cold:
		box.colors = PackedColorArray([Color("2f6fb8"), Color("a8e6ff")])
	else:
		box.colors = PackedColorArray([Color("b8330f"), Color("ff8a2a"), Color("ffd27a")])
		box.offsets = PackedFloat32Array([0.0, 0.6, 1.0])
	box.vertical = false
	box.radius = Vector4(4, 9, 9, 4)
	box.border_width = 0
	box.inset = 2.0
	return box

## The research track: trough and glowing fill.
static func research_track_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("05090e"), Color("1a2633")])
	box.radius = Vector4(8, 8, 8, 8)
	box.border_color = Color("60778b")
	box.border_width = 2
	box.inset_depth = 6.0
	box.inset_color = Color(0, 0, 0, 0.6)
	box.set_shadow(4, 10, Color(0, 0, 0, 0.66))
	return box

static func research_fill_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray([Color("c8fbff"), Color("2fd0e4"), Color("0e7f96")])
	box.offsets = PackedFloat32Array([0.0, 0.45, 1.0])
	box.radius = Vector4(4, 4, 4, 4)
	box.border_width = 0
	box.inset = 5.0
	box.set_shadow(0, 10, Color("38e6f7b0"))
	return box

## The green "strong against" frame (enemy facts, hover card).
static func counter_box() -> Box:
	var box := Box.new()
	box.colors = PackedColorArray(FAMILY_COLORS[Family.GOOD])
	box.radial_center = Vector2(0.5, 0.4)
	box.radius = Vector4(9, 9, 9, 9)
	box.border_color = GREEN
	box.border_width = 2
	return box

## The hover name's plate, also for a gauge's own numbers popup.
static func tip_box() -> StyleBoxFlat:
	var box := StyleBoxFlat.new()
	box.bg_color = Color("0c131bfa")
	box.border_color = CYAN_BRIGHT
	box.set_border_width_all(2)
	box.set_corner_radius_all(9)
	box.content_margin_left = 16
	box.content_margin_right = 16
	box.content_margin_top = 6
	box.content_margin_bottom = 8
	return box

## Dresses a ProgressBar as the mockup's HP bar (gloss) or work bar (flat).
static func style_bar(bar: ProgressBar, color: Color, gloss := true) -> void:
	bar.show_percentage = false
	bar.add_theme_stylebox_override("background", trough_box(4.0 if gloss else 6.0))
	bar.add_theme_stylebox_override("fill", fill_box(color, gloss))

## Hover names look like the mockup's: set as `theme` on anything with one.
static func tooltip_theme() -> Theme:
	if _tooltip_theme != null:
		return _tooltip_theme
	_tooltip_theme = Theme.new()
	_tooltip_theme.set_stylebox("panel", "TooltipPanel", tip_box())
	_tooltip_theme.set_font("font", "TooltipLabel", FONT)
	_tooltip_theme.set_font_size("font_size", "TooltipLabel", 22)
	_tooltip_theme.set_color("font_color", "TooltipLabel", TEXT)
	return _tooltip_theme

# --- Drawing ---

## Outline of a rounded rect; `corners` is top-left, top-right, bottom-right,
## bottom-left.
static func rounded_corners(rect: Rect2, corners: Vector4) -> PackedVector2Array:
	var limit := minf(rect.size.x, rect.size.y) * 0.5
	var points := PackedVector2Array()
	for i in 4:
		var radius := clampf(corners[i], 0.0, limit)
		var corner := Vector2(
			rect.position.x + radius if i == 0 or i == 3 else rect.end.x - radius,
			rect.position.y + radius if i < 2 else rect.end.y - radius)
		var from := PI + i * PI * 0.5
		for step in CORNER_STEPS + 1:
			var angle := from + step * PI * 0.5 / CORNER_STEPS
			points.append(corner + Vector2(cos(angle), sin(angle)) * radius)
	return points

static func rounded(rect: Rect2, radius: float) -> PackedVector2Array:
	return rounded_corners(rect, Vector4(radius, radius, radius, radius))

## Fills a convex outline with one colour.
static func fill(item: RID, points: PackedVector2Array, color: Color) -> void:
	_fan(item, points, PackedColorArray([color]), PackedVector2Array(), RID())

## Fills a convex outline with a texture stretched over `area`.
static func fill_texture(item: RID, points: PackedVector2Array, area: Rect2,
		texture: Texture2D, tint := Color.WHITE) -> void:
	var uvs := PackedVector2Array()
	uvs.resize(points.size())
	for i in points.size():
		uvs[i] = (points[i] - area.position) / area.size
	_fan(item, points, PackedColorArray([tint]), uvs, texture.get_rid())

## The `area` that gives a radial gradient CSS's "farthest-corner" size for a
## circle centred at `at` (a fraction of `rect`).
static func circle_area(rect: Rect2, at: Vector2) -> Rect2:
	var center := rect.position + rect.size * at
	var far := Vector2(maxf(at.x, 1.0 - at.x), maxf(at.y, 1.0 - at.y)) * rect.size
	var radius := far.length()
	return Rect2(center - Vector2(radius, radius), Vector2(radius, radius) * 2.0)

## The same for CSS's ellipse, which keeps the rect's proportions.
static func ellipse_area(rect: Rect2, at: Vector2) -> Rect2:
	var center := rect.position + rect.size * at
	var radii := Vector2(maxf(at.x, 1.0 - at.x), maxf(at.y, 1.0 - at.y)) * rect.size * sqrt(2.0)
	return Rect2(center - radii, radii * 2.0)

## An outer glow fading out from a rounded rect (a circle when radius is half).
static func halo(item: RID, rect: Rect2, radius: float, spread: float, color: Color) -> void:
	var near := rounded(rect, radius)
	var middle := rounded(rect.grow(spread * 0.45), radius + spread * 0.45)
	var soft := Color(color, color.a * 0.4)
	_band(item, near, color, middle, soft)
	_band(item, middle, soft, rounded(rect.grow(spread), radius + spread), Color(color, 0.0))

## A shade fading inward from a rounded rect's edge.
static func inner_shade(item: RID, rect: Rect2, corners: Vector4, depth: float,
		color: Color) -> void:
	var inner := corners - Vector4(depth, depth, depth, depth)
	_band(item, rounded_corners(rect, corners), color,
		rounded_corners(rect.grow(-depth), inner.clamp(Vector4.ONE, corners)), Color(color, 0.0))

## A soft drop shadow, like CSS `0 y blur color`.
static func shadow(item: RID, rect: Rect2, radius: float, y: float, blur: float,
		color: Color) -> void:
	var key := [radius, y, blur, color]
	if not _shadows.has(key):
		var box := StyleBoxFlat.new()
		box.draw_center = false
		box.set_corner_radius_all(int(radius))
		box.shadow_color = color
		box.shadow_size = maxi(1, int(blur))
		box.shadow_offset = Vector2(0, y)
		_shadows[key] = box
	(_shadows[key] as StyleBoxFlat).draw(item, rect.grow(-blur * 0.4))

## A flat anti-aliased plate; a transparent `bg` draws the border alone.
static func plate(item: RID, rect: Rect2, radius: float, bg: Color,
		border := Color.TRANSPARENT, width := 1) -> void:
	var key := [radius, bg, border, width]
	if not _flats.has(key):
		var box := StyleBoxFlat.new()
		box.bg_color = bg
		box.draw_center = bg.a > 0.0
		box.border_color = border
		box.set_border_width_all(width if border.a > 0.0 else 0)
		box.set_corner_radius_all(ceili(radius))
		_flats[key] = box
	(_flats[key] as StyleBoxFlat).draw(item, rect)

## Draws `texture` contained in `rect`, centred or standing on its bottom edge,
## with a drop shadow `shadow_y` below when `shadow_alpha` is above zero.
static func draw_art(item: RID, texture: Texture2D, rect: Rect2, bottom := false,
		shadow_alpha := 0.66, shadow_y := 2.0, tint := Color.WHITE) -> void:
	if texture == null:
		return
	var fit := texture.get_size() * minf(rect.size.x / texture.get_width(),
		rect.size.y / texture.get_height())
	var slack := rect.size - fit
	var at := rect.position + Vector2(slack.x * 0.5, slack.y if bottom else slack.y * 0.5)
	var rid := texture.get_rid()
	if shadow_alpha > 0.0:
		# Four offset copies stand in for CSS's blur.
		var shade := Color(0, 0, 0, shadow_alpha * 0.3)
		for offset: Vector2 in [Vector2(0, -1), Vector2(-2, 0), Vector2(2, 0), Vector2(0, 2)]:
			RenderingServer.canvas_item_add_texture_rect(item,
				Rect2(at + offset + Vector2(0, shadow_y), fit), rid, false, shade)
	RenderingServer.canvas_item_add_texture_rect(item, Rect2(at, fit), rid, false, tint)

static func text_width(text: String, size: int) -> float:
	return FONT.get_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1, size).x

## One line centred on `center`, with the mockup's number shadow. Not
## translated: pass digits or an already translated string.
static func draw_text(item: RID, center: Vector2, text: String, size: int,
		color := TEXT, shadowed := true) -> void:
	var at := Vector2(center.x - text_width(text, size) * 0.5, center.y + size * 0.4)
	if shadowed:
		FONT.draw_string_outline(item, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, size, 5,
			Color(0, 0, 0, 0.3))
		FONT.draw_string(item, at + Vector2(0, 1), text, HORIZONTAL_ALIGNMENT_LEFT, -1, size,
			Color(0, 0, 0, 0.9))
	FONT.draw_string(item, at, text, HORIZONTAL_ALIGNMENT_LEFT, -1, size, color)

## The round number badge that sits on a medallion or portrait corner.
static func draw_badge(item: RID, at: Vector2, text: String, border: Color,
		height := 26.0, size := 17, min_width := 26.0) -> void:
	var width := maxf(min_width, ceilf(text_width(text, size)) + 18.0)
	var rect := Rect2(at, Vector2(width, height))
	shadow(item, rect, height * 0.5, 2, 6, Color(0, 0, 0, 0.67))
	plate(item, rect, height * 0.5, PLATE, border, 2)
	draw_text(item, rect.get_center(), text, size)

## A strip between two closed outlines with the same point count.
static func _band(item: RID, a: PackedVector2Array, a_color: Color,
		b: PackedVector2Array, b_color: Color) -> void:
	var count := a.size()
	var points := a.duplicate()
	points.append_array(b)
	var colors := PackedColorArray()
	colors.resize(count * 2)
	var indices := PackedInt32Array()
	indices.resize(count * 6)
	for i in count:
		colors[i] = a_color
		colors[count + i] = b_color
		var next := (i + 1) % count
		indices[i * 6] = i
		indices[i * 6 + 1] = next
		indices[i * 6 + 2] = count + i
		indices[i * 6 + 3] = next
		indices[i * 6 + 4] = count + next
		indices[i * 6 + 5] = count + i
	RenderingServer.canvas_item_add_triangle_array(item, indices, points, colors)

## A fan needs no triangulation, so repeated corner points are harmless.
static func _fan(item: RID, points: PackedVector2Array, colors: PackedColorArray,
		uvs: PackedVector2Array, texture: RID) -> void:
	var indices := PackedInt32Array()
	indices.resize((points.size() - 2) * 3)
	for i in points.size() - 2:
		indices[i * 3] = 0
		indices[i * 3 + 1] = i + 1
		indices[i * 3 + 2] = i + 2
	RenderingServer.canvas_item_add_triangle_array(item, indices, points, colors, uvs,
		PackedInt32Array(), PackedFloat32Array(), texture)

## The mockups' gradient plate: what StyleBoxFlat cannot draw.
class Box extends StyleBox:
	## Gradient colours, top to bottom (one colour is a flat fill).
	var colors := PackedColorArray([Color.BLACK])
	## Stop positions for `colors`; empty spreads them evenly.
	var offsets := PackedFloat32Array()
	## False runs a linear gradient left to right.
	var vertical := true
	## Set x >= 0 (a fraction of the rect) for a radial gradient from there.
	var radial_center := Vector2(-1, -1)
	## Top-left, top-right, bottom-right, bottom-left.
	var radius := Vector4(10, 10, 10, 10)
	var border_color := Color.TRANSPARENT
	var border_width := 1
	var open_right := false
	## A 1 px highlight inside the top border.
	var bevel := Color.TRANSPARENT
	var inset_depth := 0.0
	var inset_color := Color.TRANSPARENT
	## Shrinks the drawn rect on every side.
	var inset := 0.0
	var gloss := false
	## 0..1 paints that left share with `ratio_color`; below 0 paints none.
	var ratio := -1.0
	var ratio_color := Color.TRANSPARENT
	var _shadow: StyleBoxFlat
	var _border: StyleBoxFlat

	func set_shadow(y: float, blur: float, color: Color) -> void:
		_shadow = StyleBoxFlat.new()
		_shadow.draw_center = false
		_shadow.shadow_color = color
		_shadow.shadow_size = int(blur)
		_shadow.shadow_offset = Vector2(0, y)

	func _draw(item: RID, rect: Rect2) -> void:
		rect = rect.grow(-inset)
		if rect.size.x <= 0.0 or rect.size.y <= 0.0:
			return
		if _shadow != null:
			_apply_radius(_shadow)
			_shadow.draw(item, rect.grow(-_shadow.shadow_size * 0.4))
		var points := Style.rounded_corners(rect, radius)
		var radial := radial_center.x >= 0.0
		var area := Style.circle_area(rect, radial_center) if radial else rect
		Style.fill_texture(item, points, area, Style.gradient(colors, offsets, radial, vertical))
		if ratio > 0.0:
			var cut := rect.position.x + rect.size.x * minf(ratio, 1.0)
			var part := points.duplicate()
			for i in part.size():
				part[i].x = minf(part[i].x, cut)
			Style.fill(item, part, ratio_color)
		if gloss:
			Style.fill_texture(item, points, rect, Style.gradient(
				PackedColorArray([Color(1, 1, 1, 0.4), Color(1, 1, 1, 0), Color(1, 1, 1, 0)]),
				PackedFloat32Array([0.0, 0.55, 1.0])))
		if inset_depth > 0.0:
			Style.inner_shade(item, rect, radius, inset_depth, inset_color)
		if bevel.a > 0.0:
			var y := rect.position.y + border_width + 0.5
			RenderingServer.canvas_item_add_line(item,
				Vector2(rect.position.x + radius.x * 0.6 + 1.0, y),
				Vector2(rect.end.x - radius.y * 0.6 - 1.0, y), bevel, 1.0)
		if border_width > 0 and border_color.a > 0.0:
			if _border == null:
				_border = StyleBoxFlat.new()
				_border.draw_center = false
			_border.border_color = border_color
			_border.set_border_width_all(border_width)
			if open_right:
				_border.border_width_right = 0
			_apply_radius(_border)
			_border.draw(item, rect)

	func _apply_radius(box: StyleBoxFlat) -> void:
		box.corner_radius_top_left = int(radius.x)
		box.corner_radius_top_right = int(radius.y)
		box.corner_radius_bottom_right = int(radius.z)
		box.corner_radius_bottom_left = int(radius.w)
