extends HBoxContainer

## Start-screen language choice: a globe and one segment per language, each
## named in its own script. A click applies at once and is remembered.

const I18n := preload("res://scripts/i18n.gd")
const GLOBE := '<svg xmlns="http://www.w3.org/2000/svg" width="22" height="22" viewBox="0 0 22 22">' \
	+ '<g fill="none" stroke="#38d3e6" stroke-width="1.6"><circle cx="11" cy="11" r="9"/>' \
	+ '<ellipse cx="11" cy="11" rx="4" ry="9"/><path d="M2 11h18"/></g></svg>'

var _buttons := {}

func _ready() -> void:
	var image := Image.new()
	image.load_svg_from_string(GLOBE)
	var globe := TextureRect.new()
	globe.name = "Globe"
	globe.texture = ImageTexture.create_from_image(image)
	globe.stretch_mode = TextureRect.STRETCH_KEEP_CENTERED
	globe.custom_minimum_size = Vector2(36, 0)
	globe.mouse_filter = Control.MOUSE_FILTER_IGNORE
	add_child(globe)
	for index in I18n.LANGUAGES.size():
		var locale := I18n.LANGUAGES[index]
		var button := Button.new()
		button.name = locale
		button.text = I18n.NAMES[locale]
		button.auto_translate_mode = Node.AUTO_TRANSLATE_MODE_DISABLED
		# Picks the matching fallback font, so the kanji and hanzi keep their
		# own shapes whatever language is chosen.
		button.language = locale
		button.toggle_mode = true
		button.focus_mode = Control.FOCUS_NONE
		button.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		button.add_theme_font_size_override("font_size", 16)
		var first := index == 0
		var last := index == I18n.LANGUAGES.size() - 1
		var idle := _segment(Color(0.09, 0.11, 0.14, 0.95), Color(0.3, 0.4, 0.47, 0.85), first, last)
		var hover := _segment(Color(0.18, 0.22, 0.26), Color(0.3, 0.4, 0.47, 0.85), first, last)
		var chosen := _segment(Color(0.07, 0.36, 0.42), Color(0.22, 0.83, 0.9), first, last)
		button.add_theme_stylebox_override("normal", idle)
		button.add_theme_stylebox_override("hover", hover)
		button.add_theme_stylebox_override("pressed", chosen)
		button.add_theme_stylebox_override("hover_pressed", chosen)
		button.pressed.connect(_on_pressed.bind(locale))
		add_child(button)
		_buttons[locale] = button
	_show_current()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_show_current()

func _on_pressed(locale: String) -> void:
	I18n.choose(locale)
	# A second click on the chosen segment must not clear it.
	_show_current()

func _show_current() -> void:
	var current := TranslationServer.get_locale()
	for locale in _buttons:
		(_buttons[locale] as Button).set_pressed_no_signal(locale == current)

func _segment(fill: Color, edge: Color, first: bool, last: bool) -> StyleBoxFlat:
	var plate := StyleBoxFlat.new()
	plate.bg_color = fill
	plate.border_color = edge
	plate.set_border_width_all(1)
	plate.corner_radius_top_left = 4 if first else 0
	plate.corner_radius_bottom_left = 4 if first else 0
	plate.corner_radius_top_right = 4 if last else 0
	plate.corner_radius_bottom_right = 4 if last else 0
	return plate
