extends Control

## Victory or Defeat: the key art graded to the outcome, the banner, the match
## in pictures and numbers, and play again or quit.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")

const KEY_ART := preload("res://assets/ui/frostline/screens/start_key_art.png")
const GRADE := preload("res://scripts/hud/session_grade.gdshader")
const VICTORY_BANNER := preload("res://assets/ui/frostline/screens/victory_banner.png")
const DEFEAT_BANNER := preload("res://assets/ui/frostline/screens/defeat_banner.png")
## Stat pictures from left to right.
const STATS := ["Time", "Wave", "Research", "Population", "Crystals"]

var restart_button: RoundButton
var quit_button: RoundButton

var _grade := ShaderMaterial.new()
var _glow := Glow.new()
var _banner := Banner.new()
var _title: Label
var _medallions: Array[RoundButton] = []
var _values: Array[Chip] = []
var _wave := 0
var _population := 0
var _population_cap := 0
var _crystals := 0

func _ready() -> void:
	var art := Kit.picture(KEY_ART, TextureRect.STRETCH_KEEP_ASPECT_COVERED)
	_grade.shader = GRADE
	art.material = _grade
	Kit.fill_layer(self, "Art", art)
	Kit.fill_layer(self, "Glow", _glow)
	_banner.mouse_filter = MOUSE_FILTER_IGNORE
	Kit.place(self, _banner, "Banner", Rect2(300, 14, 680, 452))
	_title = Kit.label("", 84)
	_title.add_theme_constant_override("shadow_offset_x", 0)
	_title.add_theme_constant_override("shadow_offset_y", 4)
	Kit.place(self, _title, "Title", Rect2(260, 214, 760, 120))

	var families := [HudStyle.Family.BROWN, HudStyle.Family.HOT, HudStyle.Family.TEAL,
		HudStyle.Family.BROWN, HudStyle.Family.TEAL]
	var pictures := [HudStyle.icon("status", "time"), HudStyle.kind_art("Brute"),
		HudStyle.icon("status", "research_progress"), HudStyle.icon("status", "population"),
		HudStyle.icon("resources", "Crystals")]
	for i in STATS.size():
		var x := 320.0 + i * 132.0
		var medallion := Kit.medallion(112, families[i], pictures[i], 0.7)
		medallion.passive = true
		Kit.place(self, medallion, STATS[i], Rect2(x, 474, 112, 112))
		_medallions.append(medallion)
		var chip := Chip.new()
		chip.chip_height = 32
		chip.min_width = 96
		chip.font_size = 24
		Kit.place(self, chip, STATS[i] + "Value", Rect2(x + 8, 572, 96, 32))
		_values.append(chip)

	restart_button = Kit.medallion(92, HudStyle.Family.TEAL, Kit.action_icon("Restart"),
		Kit.ICON_SCALE)
	Kit.place(self, restart_button, "RestartButton", Rect2(540, 620, 92, 92))
	quit_button = Kit.medallion(92, HudStyle.Family.DANGER, Kit.action_icon("Quit"),
		Kit.ICON_SCALE)
	Kit.place(self, quit_button, "QuitButton", Rect2(652, 620, 92, 92))
	_apply_names()

## `stats`: elapsed_seconds, wave, research_ratio, population, population_cap,
## crystals.
func render(victory: bool, stats: Dictionary) -> void:
	_grade.set_shader_parameter("grayscale", 0.0 if victory else 0.65)
	_grade.set_shader_parameter("saturation", 1.1 if victory else 1.0)
	_grade.set_shader_parameter("brightness", 1.1 if victory else 0.45)
	_grade.set_shader_parameter("sepia", 0.0 if victory else 0.3)
	_glow.colors = PackedColorArray([Color("ffd59a55"), Color("04202acc")] if victory
		else [Color("ff3a1a22"), Color("1c0605d0")])
	_glow.queue_redraw()
	if victory:
		_banner.show_art(VICTORY_BANNER, Rect2(300, 14, 680, 452))
	else:
		_banner.show_art(DEFEAT_BANNER, Rect2(260, 112, 760, 258))
	_title.text = "Victory" if victory else "Defeat"
	# Each sits on its banner's painted cloth.
	_title.offset_top = (214.0 if victory else 178.0) - 360.0
	_title.offset_bottom = _title.offset_top + 120.0
	_title.add_theme_color_override("font_color", Color("143a48") if victory else HudStyle.TEXT)
	_title.add_theme_color_override("font_shadow_color",
		Color.TRANSPARENT if victory else Color("2a0806"))

	_wave = int(stats.get("wave", 0))
	_population = int(stats.get("population", 0))
	_population_cap = int(stats.get("population_cap", 0))
	_medallions[1].art = HudStyle.kind_art("Brute" if victory else "Behemoth")
	var research := clampf(float(stats.get("research_ratio", 0.0)), 0.0, 1.0)
	# Time played counts only whole seconds.
	_values[0].text = HudHelpers.clock(floorf(float(stats.get("elapsed_seconds", 0.0))))
	_values[1].text = str(_wave)
	_values[2].text = "%d%%" % floori(research * 100.0 + 0.0001)
	_values[3].text = HudHelpers.format_int(_population)
	_crystals = int(stats.get("crystals", 0))
	_values[4].text = HudHelpers.format_int(_crystals) if _crystals < 10000 \
			else HudHelpers.compact(_crystals)
	_apply_names()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_names()

func _apply_names() -> void:
	var names: Array[String] = [
		tr("Time"),
		tr("Wave %d") % _wave,
		tr("Research Progress"),
		"%s %d / %d" % [tr("Population"), _population, _population_cap],
		# A compact figure keeps its exact number on hover.
		tr("Crystals") if _crystals < 10000 \
				else "%s %s" % [tr("Crystals"), HudHelpers.format_int(_crystals)],
	]
	for i in STATS.size():
		_medallions[i].set_hover_name(names[i])
		_values[i].set_hover_name(names[i])
	restart_button.set_hover_name(tr("Play again"))
	quit_button.set_hover_name(tr("Quit"))

## The mockup's radial wash: the outcome's light behind the banner, dark rim.
class Glow extends Control:
	const STEPS := 8
	var colors := PackedColorArray([Color.TRANSPARENT, Color.TRANSPARENT])

	func _draw() -> void:
		# CSS blends premultiplied colours; Godot does not, so add the steps.
		var shades := PackedColorArray()
		var offsets := PackedFloat32Array()
		for step in STEPS + 1:
			var t := float(step) / STEPS
			var inner := colors[0]
			var outer := colors[1]
			var alpha := lerpf(inner.a, outer.a, t)
			var shade := Color(inner * inner.a).lerp(outer * outer.a, t) / maxf(alpha, 0.001)
			shade.a = alpha
			shades.append(shade)
			offsets.append(0.78 * t)
		var rect := Rect2(Vector2.ZERO, size)
		HudStyle.fill_texture(get_canvas_item(), HudStyle.rounded(rect, 0.0),
			HudStyle.ellipse_area(rect, Vector2(0.5, 0.36)),
			HudStyle.gradient(shades, offsets, true))

## A banner cut to its painted pixels, fitted into the mockup's box at full
## resolution, with a soft drop shadow.
class Banner extends Control:
	var _art: Texture2D
	var _used := Rect2()

	func show_art(art: Texture2D, box: Rect2) -> void:
		if art != _art:
			_art = art
			var image := art.get_image()
			if image.is_compressed():
				image.decompress()
			_used = Rect2(image.get_used_rect())
		offset_left = box.position.x - 640.0
		offset_top = box.position.y - 360.0
		offset_right = offset_left + box.size.x
		offset_bottom = offset_top + box.size.y
		queue_redraw()

	func _draw() -> void:
		if _art == null:
			return
		var fit := _used.size * minf(size.x / _used.size.x, size.y / _used.size.y)
		var dest := Rect2((size - fit) * 0.5, fit)
		for spread: float in [4.0, 9.0]:
			for step in 8:
				var offset := Vector2.from_angle(step * TAU / 8.0) * spread + Vector2(0, 12)
				draw_texture_rect_region(_art, Rect2(dest.position + offset, dest.size), _used,
					Color(0, 0, 0, 0.055))
		draw_texture_rect_region(_art, dest, _used)
