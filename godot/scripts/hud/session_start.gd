extends Control

## Start's title, goal pictures, buttons and language choice. The drifting key
## art behind them is StartBackdrop in the scene, which stays up while the
## controls sheet replaces this layer.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const I18n := preload("res://scripts/i18n.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")

const EMBLEM := preload("res://assets/ui/frostline/screens/emblem.png")
## Each language's short mark in its own script.
const MARKS := {"en": "EN", "ja": "日", "zh_TW": "繁"}
const PLAY_INK := Color("05222a")
const PLAY_FONT_SIZE := 40
## The triangle and its gap to the word.
const PLAY_ICON_ROOM := 46.0

var start_button := Button.new()
var story_button: RoundButton
var controls_button: RoundButton
var language_button: RoundButton
var quit_button: RoundButton

var _facts := {}
var _play_icon: TextureRect
var _language_list: Control
var _choices := {}
var _wave_goal: RoundButton
var _center_goal: RoundButton
var _research_goal: RoundButton
var _wave_chip: Chip
var _research_chip: Chip

func _ready() -> void:
	_build_title()
	_build_goals()
	_build_buttons()
	_build_language_list()
	_apply_facts()

## Called every frame on Start, so unchanged facts cost nothing.
func setup(facts: Dictionary) -> void:
	if facts == _facts:
		return
	_facts = facts.duplicate()
	if is_node_ready():
		_apply_facts()

func is_language_list_open() -> bool:
	return _language_list.visible

func close_language_list() -> void:
	_language_list.visible = false

func _toggle_language_list() -> void:
	_language_list.visible = not _language_list.visible
	if _language_list.visible:
		var current: Button = _choices.get(TranslationServer.get_locale(), _choices["en"])
		current.grab_focus(true)

func _choose(locale: String) -> void:
	I18n.choose(locale)
	close_language_list()
	start_button.grab_focus(true)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_facts()

## Hover names, the chosen language and the numbers from the catalogue.
func _apply_facts() -> void:
	var target := ""
	if _facts.has("research_target"):
		target = HudHelpers.format_int(int(_facts.research_target))
		_research_chip.text = target
	if _facts.has("prep_seconds"):
		_wave_chip.text = HudHelpers.clock(float(_facts.prep_seconds))
	_wave_goal.set_hover_name(tr("First wave"))
	_wave_chip.set_hover_name(tr("First wave"))
	_center_goal.set_hover_name(tr("Protect the Research Center"))
	_research_goal.set_hover_name(tr("%s to win") % target)
	_research_chip.set_hover_name(tr("%s to win") % target)
	start_button.tooltip_text = tr("Start")
	start_button.accessibility_name = tr("Start")
	story_button.set_hover_name(tr("Replay the story intro"))
	controls_button.set_hover_name(tr("Controls"))
	language_button.set_hover_name(tr("Language"))
	quit_button.set_hover_name(tr("Quit"))
	var locale := TranslationServer.get_locale()
	language_button.center_text = MARKS.get(locale, MARKS["en"])
	for choice: String in _choices:
		var button: RoundButton = _choices[choice]
		var chosen := choice == locale
		button.family = HudStyle.Family.TEAL if chosen else HudStyle.Family.WAVE
		button.glow = RoundButton.Glow.CYAN if chosen else RoundButton.Glow.NONE
	_place_play_icon()

func _build_title() -> void:
	var emblem := Emblem.new()
	emblem.mouse_filter = MOUSE_FILTER_IGNORE
	Kit.place(self, emblem, "Emblem", Rect2(70, 48, 196, 196), Kit.LEFT)
	var spaced := FontVariation.new()
	spaced.base_font = HudStyle.FONT
	spaced.spacing_glyph = 4
	# Two wide faint outlines stand in for the mockup's soft cyan glow.
	for glow: Array in [[34, 0.04], [18, 0.07], [0, 0.0]]:
		var title := Kit.label("GRUS", 124)
		title.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		title.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		title.add_theme_font_override("font", spaced)
		title.add_theme_constant_override("outline_size", glow[0])
		title.add_theme_color_override("font_outline_color",
			Color(HudStyle.CYAN_BRIGHT, glow[1]))
		if glow[0] == 0:
			title.add_theme_color_override("font_shadow_color", Color("0a1a26"))
			title.add_theme_constant_override("shadow_offset_x", 0)
			title.add_theme_constant_override("shadow_offset_y", 4)
		Kit.place(self, title, "Title" if glow[0] == 0 else "TitleGlow" + str(glow[0]),
			Rect2(286, 54, 260, 160), Kit.LEFT)
	var subtitle := Kit.label("The last city", 25, Color("a9dcea"))
	subtitle.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
	Kit.place(self, subtitle, "Subtitle", Rect2(292, 188, 300, 40), Kit.LEFT)

## Hold out, protect the Center, bank the research.
func _build_goals() -> void:
	_wave_goal = _goal("WaveGoal", 78, HudStyle.Family.HOT, HudStyle.kind_art("Brute"))
	_center_goal = _goal("CenterGoal", 214, HudStyle.Family.BROWN,
		HudStyle.kind_art("ResearchCenter"))
	_research_goal = _goal("ResearchGoal", 350, HudStyle.Family.TEAL,
		HudStyle.icon("status", "research_progress"))
	_wave_chip = _goal_chip("WaveGoalValue", 84)
	_research_chip = _goal_chip("ResearchGoalValue", 356)
	for x: float in [182.0, 318.0]:
		Kit.place(self, Kit.picture(Kit.glyph("arrow")), "Arrow" + str(int(x)),
			Rect2(x, 316, 22, 20), Kit.LEFT)

func _goal(node_name: String, x: float, family: HudStyle.Family, art: Texture2D) -> RoundButton:
	var goal := Kit.medallion(92, family, art, 0.72)
	goal.passive = true
	Kit.place(self, goal, node_name, Rect2(x, 280, 92, 92), Kit.LEFT)
	return goal

func _goal_chip(node_name: String, x: float) -> Chip:
	var chip := Chip.new()
	chip.chip_height = 28
	chip.min_width = 80
	chip.font_size = 21
	Kit.place(self, chip, node_name, Rect2(x, 362, 80, 28), Kit.LEFT)
	return chip

func _build_buttons() -> void:
	start_button.text = "Start"
	start_button.theme = HudStyle.tooltip_theme()
	start_button.add_theme_font_override("font", HudStyle.FONT)
	start_button.add_theme_font_size_override("font_size", PLAY_FONT_SIZE)
	for color in ["font_color", "font_hover_color", "font_pressed_color",
			"font_hover_pressed_color", "font_focus_color"]:
		start_button.add_theme_color_override(color, PLAY_INK)
	for state: Array in [["normal", 1.0], ["hover", 1.08], ["pressed", 0.85],
			["hover_pressed", 0.85]]:
		var plate := PlayPlate.new()
		plate.light = state[1]
		plate.content_margin_left = PLAY_ICON_ROOM
		start_button.add_theme_stylebox_override(state[0], plate)
	var ring := StyleBoxFlat.new()
	ring.draw_center = false
	ring.border_color = HudStyle.FOCUS
	ring.set_border_width_all(2)
	ring.set_corner_radius_all(17)
	ring.set_expand_margin_all(3)
	start_button.add_theme_stylebox_override("focus", ring)
	Kit.place(self, start_button, "StartButton", Rect2(74, 438, 370, 92), Kit.LEFT)
	_play_icon = Kit.picture(HudStyle.icon("actions", "Play"))
	_play_icon.size = Vector2(36, 36)
	start_button.add_child(_play_icon)

	story_button = _round("StoryButton", 74, Kit.action_icon("Story"), Kit.ICON_SCALE)
	# Space on Start must never replay the story by accident.
	story_button.focus_mode = FOCUS_NONE
	controls_button = _round("ControlsButton", 162, HudStyle.icon("status", "mouse_left"), 0.56)
	language_button = _round("LanguageButton", 250, null, 0.56)
	language_button.center_font_size = 25
	language_button.pressed.connect(_toggle_language_list)
	quit_button = _round("QuitButton", 338, Kit.action_icon("Quit"), Kit.ICON_SCALE)
	quit_button.family = HudStyle.Family.DANGER

func _round(node_name: String, x: float, art: Texture2D, art_scale: float) -> RoundButton:
	var button := Kit.medallion(76, HudStyle.Family.WAVE, art, art_scale)
	Kit.place(self, button, node_name, Rect2(x, 556, 76, 76), Kit.LEFT)
	return button

## Opens under the language button: one medallion per language.
func _build_language_list() -> void:
	_language_list = Tray.new()
	_language_list.visible = false
	Kit.place(self, _language_list, "LanguageList", Rect2(170, 638, 236, 76), Kit.LEFT)
	for i in I18n.LANGUAGES.size():
		var locale := I18n.LANGUAGES[i]
		var button := Kit.medallion(64, HudStyle.Family.WAVE, null, 0.6)
		button.name = locale
		button.position = Vector2(12 + i * 74, 6)
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		button.center_text = MARKS[locale]
		button.set_hover_name(I18n.NAMES[locale])
		button.pressed.connect(_choose.bind(locale))
		_language_list.add_child(button)
		_choices[locale] = button

func _place_play_icon() -> void:
	var word := HudStyle.text_width(start_button.atr(start_button.text), PLAY_FONT_SIZE)
	_play_icon.position = Vector2(roundf((370.0 - PLAY_ICON_ROOM - word) * 0.5), 28.0)

class Emblem extends Control:
	func _draw() -> void:
		HudStyle.draw_art(get_canvas_item(), HudStyle.art(EMBLEM), Rect2(Vector2.ZERO, size),
			false, 0.8, 6.0)

class Tray extends Control:
	var _plate := HudStyle.dock_box()

	func _draw() -> void:
		_plate.draw(get_canvas_item(), Rect2(Vector2.ZERO, size))

## The big Start button's plate: a metal rim round a lit cyan face, in a glow.
class PlayPlate extends StyleBox:
	var light := 1.0

	func _draw(item: RID, rect: Rect2) -> void:
		HudStyle.halo(item, rect, 14.0, 36.0, Color(0.22, 0.9, 0.97, 0.24))
		HudStyle.shadow(item, rect, 14.0, 8.0, 20.0, Color(0, 0, 0, 0.7))
		HudStyle.fill_texture(item, HudStyle.rounded(rect, 14.0), rect,
			HudStyle.gradient(PackedColorArray([Color("b8d0df"), Color("52687b")])))
		var face := rect.grow(-5.0)
		var points := HudStyle.rounded(face, 10.0)
		var tint := Color(light, light, light)
		HudStyle.fill_texture(item, points, face, HudStyle.gradient(
			PackedColorArray([Color("a6f6ff"), Color("2fcadf"), Color("1593a8")]),
			PackedFloat32Array([0.0, 0.48, 1.0])), tint)
		# A darker lower lip and a bright upper edge give the face its depth.
		HudStyle.fill_texture(item, points,
			Rect2(face.position.x, face.end.y - 14.0, face.size.x, 14.0),
			HudStyle.gradient(PackedColorArray([Color(0, 0.4, 0.4, 0.0), Color(0, 0.4, 0.4, 0.5)])))
		RenderingServer.canvas_item_add_line(item, Vector2(face.position.x + 7.0, face.position.y + 1.5),
			Vector2(face.end.x - 7.0, face.position.y + 1.5), Color(1, 1, 1, 0.6), 2.0, true)
