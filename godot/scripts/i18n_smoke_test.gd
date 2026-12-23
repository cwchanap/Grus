extends Node

## Walks the main screens in English, Japanese and Traditional Chinese and
## fails on English left on screen in the latter two, or on text cut off in
## width or height. Also drives the Start-screen language picker.
## With a real renderer and GRUS_I18N_SHOTS=<dir> it saves a screenshot of
## every screen. Whether a tooltip fits is only checked by eye, in those.

const I18n := preload("res://scripts/i18n.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const TEST_VIEWPORT_SIZE := Vector2i(1280, 720)
## Latin text that stays in Japanese and Chinese: the title, key names, unit
## abbreviations and the other language's own name.
const ALLOWED_ENGLISH := ["GRUS", "Esc", "Tab", "Shift", "WASD", "Space", "HP", "pt", "English"]

var _main: Node3D
var _hud: CanvasLayer
var _language := "en"
var _failures: Array[String] = []
var _english := RegEx.new()
var _alt := RegEx.new()
var _shot_dir := ""
var _english_overflow := {}
## Languages whose walk reached its last line: a script error inside it ends
## only the walk, so without this the test would still pass.
var _walked: Array[String] = []

func _ready() -> void:
	call_deferred("_run")

func _run() -> void:
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE
	_english.compile("[A-Za-z]{2,}")
	_alt.compile("alt=\"([^\"]*)\"")
	_shot_dir = OS.get_environment("GRUS_I18N_SHOTS")
	if DisplayServer.get_name() == "headless":
		_shot_dir = ""
	if not _shot_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(_shot_dir)
	_main = get_node("Main") as Node3D
	_hud = _main.get_node("HUD") as CanvasLayer
	await get_tree().process_frame
	await get_tree().process_frame

	var saved := FileAccess.get_file_as_bytes(I18n.SETTINGS_PATH)
	var had_settings := FileAccess.file_exists(I18n.SETTINGS_PATH)
	await _check_language_choice()
	if had_settings:
		var file := FileAccess.open(I18n.SETTINGS_PATH, FileAccess.WRITE)
		file.store_buffer(saved)
		file.close()
	else:
		DirAccess.remove_absolute(ProjectSettings.globalize_path(I18n.SETTINGS_PATH))

	for language in I18n.LANGUAGES:
		_language = language
		TranslationServer.set_locale(language)
		await _settle()
		await _walk()
		GrusBridge.restart_match()
		await _wait_for_phase("Start")
	_expect(_walked == Array(I18n.LANGUAGES), "a walk stopped early; finished: %s" % [_walked])

	if not _failures.is_empty():
		for failure in _failures:
			push_error(failure)
		get_tree().quit(1)
		return
	print("GRUS_I18N_SMOKE_OK en, ja and zh_TW screens translated and unclipped")
	get_tree().quit(0)

func _check_language_choice() -> void:
	for pair in [["ja_JP", "ja"], ["zh_HK", "zh_TW"], ["zh_CN", "zh_TW"], ["fr_FR", "en"]]:
		_expect(I18n.locale_for_system(pair[0]) == pair[1],
			"system locale %s does not pick %s" % [pair[0], pair[1]])
	var picker := _hud.get_node("SessionPanel/LanguagePicker")
	for language in ["ja", "zh_TW", "en", "ja"]:
		await _click(picker.get_node(language))
		_expect(TranslationServer.get_locale() == language, "clicking %s did not switch" % language)
		_expect(I18n.saved_language() == language, "%s was not remembered" % language)
		_expect((picker.get_node(language) as Button).button_pressed, "%s is not shown chosen" % language)
	var start := _hud.get_node("SessionPanel/StartButton") as Button
	_expect(start.atr(start.text) != start.text, "START did not change with the language")
	await _check_status_follows_picker(picker)
	await _check_range_label_follows_picker(picker)
	# A restart reads the saved choice; a smoke or e2e launch stays English.
	I18n.choose("ja")
	TranslationServer.set_locale("en")
	I18n.apply_startup_locale(true)
	_expect(TranslationServer.get_locale() == "ja", "the choice did not survive a restart")
	I18n.apply_startup_locale(false)
	_expect(TranslationServer.get_locale() == "en", "a test launch must run in English")

## The status plate holds a rendered sentence, so it has to be redrawn when the
## language changes on the Start screen.
func _check_status_follows_picker(picker: Node) -> void:
	TranslationServer.set_locale("ja")
	GrusBridge.restart_match()
	await _wait_for_phase("Start")
	var status := _main.get("command_status") as Label
	await _wait(0.2)
	_expect(status.text == I18n.t("Ready"), "the status plate is not in Japanese: %s" % status.text)
	await _click(picker.get_node("zh_TW"))
	_expect(status.text == I18n.t("Ready"), "the status plate kept the old language: %s" % status.text)

## The placement ghost builds its range label once per building kind, so a
## language change has to rebuild it.
func _check_range_label_follows_picker(picker: Node) -> void:
	await _click(picker.get_node("en"))
	_main.call("_configure_ghost", "GunTurret")
	var label := _main.get_node("PlacementPreview/Body/RangeLabel") as Label3D
	var distance := label.text.trim_prefix("Range ")
	await _click(picker.get_node("ja"))
	_main.call("_configure_ghost", "GunTurret")
	_expect(label.text == I18n.t("Range %s") % distance,
		"the range label kept the old language: %s" % label.text)

func _walk() -> void:
	await _screen("start")

	await _click(_hud.get_node("SessionPanel/StoryButton"))
	var intro := _hud.get_node("StoryIntro") as Control
	for panel in 5:
		await _wait(0.2)
		_expect(intro.call("panel_index") == panel,
			"%s: the intro is not on panel %d" % [_language, panel + 1])
		await _screen("intro_%d" % (panel + 1), intro)
		if panel < 4:
			await _key(KEY_SPACE)
	await _key(KEY_ESCAPE)

	await _click(_hud.get_node("SessionPanel/StartButton"))
	await _wait_for_phase("Playing")
	_expect(await SmokeHelpers.fixture_views_settled(get_tree()), "fixture views never settled")
	await _wait(0.3)
	await _screen("hud")

	await _click(_hud.get_node("CommandPanel/RootRow/CityButton"))
	await _screen("city")
	var grid := _hud.get_node("CommandPanel/BuildGrid")
	await _hover_screen("city_tooltip", _first_visible(grid))
	await _click(_first_visible(grid))
	await _screen("placing")
	await _key(KEY_ESCAPE)
	await _click(_hud.get_node("CommandPanel/BackButton"))
	await _click(_hud.get_node("CommandPanel/RootRow/DefenseButton"))
	await _screen("defense")
	await _hover_screen("defense_tooltip", grid.get_child(grid.get_child_count() - 1))
	await _click(_hud.get_node("CommandPanel/BackButton"))

	# The Research Center trains workers: its card, queue and status line.
	_main.set("selected_building_id", 1)
	await _wait(0.2)
	await _click(_first_visible(_hud.get_node("CommandPanel/RootRow/TrainGrid")))
	await _wait(0.3)
	await _screen("research_center")

	var workers: Array[int] = []
	for view in get_tree().get_nodes_in_group("unit_views"):
		if str(view.get_meta("unit_kind", "")) == "Worker":
			workers.append(int(view.get_meta("unit_id")))
	_main.set("selected_building_id", 0)
	_main.set("selected_ids", workers.slice(0, 1))
	await _wait(0.2)
	await _key(KEY_Q)
	await _screen("worker")
	await _key(KEY_ESCAPE)
	_main.set("selected_ids", workers)
	await _wait(0.2)
	await _screen("workers")

	await _key(KEY_TAB)
	await _wait(0.2)
	await _screen("underground_start")
	await _click(_hud.get_node("UndergroundPanel/ExcavateButton"))
	await _wait(0.5)
	await _screen("underground_digging")
	GrusBridge.set_sim_speed(20.0)
	for attempt in 100:
		if int(GrusBridge.underground_snapshot().get("depth", 0)) >= 1:
			break
		await _wait(0.1)
	GrusBridge.set_sim_speed(1.0)
	await _wait(0.2)
	var kinds := _hud.get_node("UndergroundPanel/KindsBox")
	await _click(kinds.get_child(1))  # Greenhouse, a room that produces a resource
	await _screen("underground_armed")
	await _click(_hud.get_node("UndergroundPanel/ScrollContainer/LevelsBox").get_child(0).get_child(1))
	await _wait(0.5)
	var slot: Dictionary = GrusBridge.underground_snapshot().levels[0].slots[0]
	_expect(str(slot.get("kind", "")) != "", "%s: no room is building" % _language)
	await _screen("underground_building")
	await _hover_screen("underground_tooltip", kinds.get_child(3))
	GrusBridge.set_sim_speed(20.0)
	await _wait(3.0)
	GrusBridge.set_sim_speed(1.0)
	await _wait(0.2)
	await _screen("underground_room")
	var room := _hud.get_node("UndergroundPanel/ScrollContainer/LevelsBox").get_child(0).get_child(1) as Button
	_expect(room.tooltip_text.contains(I18n.t("Food")),
		"%s: the room tooltip does not name its resource: %s" % [_language, room.tooltip_text])
	await _key(KEY_ESCAPE)

	# The longest wave, alert and research readouts, drawn straight into the HUD.
	_main.set_process(false)
	_hud.call("refresh_wave", {
		"wave": 999, "next_wave": 1000, "live_aliens": 999, "seconds_remaining": 75.0,
		"timer_total_seconds": 300.0, "elapsed_seconds": 3599.0,
		"incoming_zones": [{"name": "North"}, {"name": "East"}, {"name": "South"}, {"name": "West"}]})
	_hud.call("refresh_rc_alert", 0.42, true)
	_hud.call("refresh_research_controls",
		{"points": 23999.0, "rate_per_second": 1.35, "eta_seconds": 90000.0}, true, true)
	await _screen("late_game")
	_main.set_process(true)

	await _key(KEY_ESCAPE)
	await _wait_for_phase("Paused")
	await _screen("paused")
	_main.set_process(false)
	for winner in [1, 2]:
		_hud.call("refresh_session", "Result", winner)
		await _screen("victory" if winner == 1 else "defeat")
	_hud.call("refresh_session", "Paused", 0)
	_main.set_process(true)
	_walked.append(_language)

func _screen(screen: String, root: Node = null) -> void:
	await _settle()
	var top: Node = _hud if root == null else root
	_expect(root == null or (root as CanvasItem).is_visible_in_tree(),
		"%s/%s: the screen is not open" % [_language, screen])
	_check(top, screen)
	await _shot(screen)

func _hover_screen(screen: String, target: Control) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = target.get_global_rect().get_center()
	motion.global_position = motion.position
	get_window().push_input(motion)
	await _wait(0.9)
	await _shot(screen)
	motion = InputEventMouseMotion.new()
	motion.position = Vector2(640, 300)
	motion.global_position = motion.position
	get_window().push_input(motion)
	await _settle()

func _check(node: Node, screen: String) -> void:
	if node.name == "LanguagePicker":
		return
	if node is Control:
		var control := node as Control
		if not control.is_visible_in_tree():
			return
		var where := "%s/%s %s" % [_language, screen, _main.get_path_to(control)]
		var shown := _shown_text(control)
		if _language != "en":
			for text in [shown, control.atr(control.tooltip_text),
					control.atr(control.accessibility_name),
					control.atr(control.accessibility_description)]:
				_check_english(text, where)
			# A screen reader reads an inline icon's alt text.
			if control is RichTextLabel:
				for found in _alt.search_all(control.atr((control as RichTextLabel).text)):
					_check_english(found.get_string(1), where)
		# A long word widens its container and can push the row off the card
		# with no single control cut off, so containers are measured too.
		if not shown.is_empty() or control is Container:
			_check_fit(control, shown, where, "%s %s" % [screen, _stable_path(control)])
	for child in node.get_children():
		_check(child, screen)

## Rows the HUD builds at runtime get a new "@Button@n" name after a restart,
## so they are named by position to match the English pass.
func _stable_path(node: Node) -> String:
	var parts := PackedStringArray()
	while node != _main:
		var part := str(node.name)
		parts.append(str(node.get_index()) if part.begins_with("@") else part)
		node = node.get_parent()
	return "/".join(parts)

func _shown_text(control: Control) -> String:
	if control is RichTextLabel:
		return (control as RichTextLabel).get_parsed_text().strip_edges()
	if control is Label:
		return control.atr((control as Label).text)
	if control is Button:
		return control.atr((control as Button).text)
	return ""

func _check_english(text: String, where: String) -> void:
	# The camera keys are named by the active layout, such as ZQSD on AZERTY.
	var camera_keys := str(HudHelpers.physical_key_hints()["wasd"])
	for found in _english.search_all(text.replace(camera_keys, "")):
		if not ALLOWED_ENGLISH.has(found.get_string()):
			_expect(false, "%s: English left on screen: %s" % [where, text.c_escape()])
			return

## English is the accepted layout, so it is measured first and the other
## languages may not spill further than it does.
func _check_fit(control: Control, shown: String, where: String, key: String) -> void:
	var over := Vector2.ZERO
	var parent := control.get_parent()
	# A control with authored offsets that text forced to grow.
	if not parent is Container:
		var area: Vector2 = (parent as Control).size if parent is Control \
				else Vector2(TEST_VIEWPORT_SIZE)
		var authored := Vector2(
			(control.anchor_right - control.anchor_left) * area.x
				+ control.offset_right - control.offset_left,
			(control.anchor_bottom - control.anchor_top) * area.y
				+ control.offset_bottom - control.offset_top)
		if authored.x > 0.0 and authored.y > 0.0:
			over = over.max(control.size - authored)
	if parent is Panel:
		var outer := (parent as Control).get_global_rect()
		var inner := control.get_global_rect()
		over = over.max(inner.end - outer.end).max(outer.position - inner.position)
	if control is RichTextLabel:
		var rich := control as RichTextLabel
		var plate := rich.get_theme_stylebox("normal").get_minimum_size()
		over = over.max(Vector2(rich.get_content_width(), rich.get_content_height())
			+ plate - rich.size)
	elif control is Label:
		var label := control as Label
		var plate := label.get_theme_stylebox("normal").get_minimum_size()
		if label.autowrap_mode != TextServer.AUTOWRAP_OFF:
			var height := 0.0
			for line in label.get_line_count():
				height += label.get_line_height(line)
			over.y = maxf(over.y, height + plate.y - label.size.y)
		elif label.clip_text or label.text_overrun_behavior != TextServer.OVERRUN_NO_TRIMMING:
			over.x = maxf(over.x, _width(label, shown) + plate.x - label.size.x)
	elif control is Button:
		var button := control as Button
		var needed := _width(button, shown) \
				+ button.get_theme_stylebox("normal").get_minimum_size().x
		if button.icon != null and button.vertical_icon_alignment == VERTICAL_ALIGNMENT_CENTER \
				and button.icon_alignment == HORIZONTAL_ALIGNMENT_LEFT:
			var icon_width := float(button.icon.get_width())
			var cap := float(button.get_theme_constant("icon_max_width"))
			needed += (minf(icon_width, cap) if cap > 0.0 else icon_width) \
					+ button.get_theme_constant("h_separation")
		over.x = maxf(over.x, needed - button.size.x)
		# The intro's SKIP shares its plate with an Esc keycap.
		var badge := button.get_node_or_null("Key") as Control
		if badge != null:
			var left := button.get_theme_stylebox("normal").get_margin(SIDE_LEFT)
			over.x = maxf(over.x, left + _width(button, shown) - badge.position.x)
	over = over.max(Vector2.ZERO)
	if _language == "en":
		_english_overflow[key] = over
		return
	var extra := over - (_english_overflow.get(key, Vector2.ZERO) as Vector2)
	if extra.x > 1.0 or extra.y > 1.0:
		_expect(false, "%s: cut off by %dx%d px (English %s): %s" % [
			where, ceili(over.x), ceili(over.y),
			_english_overflow.get(key, Vector2.ZERO), shown.c_escape()])

func _width(control: Control, text: String) -> float:
	var font := control.get_theme_font("font")
	return font.get_multiline_string_size(text, HORIZONTAL_ALIGNMENT_LEFT, -1,
		control.get_theme_font_size("font_size")).x

func _shot(screen: String) -> void:
	if _shot_dir.is_empty():
		return
	await RenderingServer.frame_post_draw
	var path := "%s/%s_%s.png" % [_shot_dir, screen, _language]
	var error := get_viewport().get_texture().get_image().save_png(path)
	_expect(error == OK, "cannot save %s: %s" % [path, error_string(error)])

func _first_visible(grid: Node) -> Control:
	for child in grid.get_children():
		if child is Control and (child as Control).is_visible_in_tree():
			return child as Control
	_expect(false, "no visible tile under %s" % grid.name)
	return grid as Control

func _click(target: Node) -> void:
	var control := target as Control
	var event := InputEventMouseButton.new()
	event.button_index = MOUSE_BUTTON_LEFT
	event.position = control.get_global_rect().get_center()
	event.global_position = event.position
	event.pressed = true
	get_window().push_input(event)
	await get_tree().process_frame
	event = event.duplicate()
	event.pressed = false
	get_window().push_input(event)
	await _settle()

func _key(code: Key) -> void:
	var event := InputEventKey.new()
	event.keycode = code
	event.physical_keycode = code
	event.pressed = true
	get_window().push_input(event)
	await get_tree().process_frame
	event = event.duplicate()
	event.pressed = false
	get_window().push_input(event)
	await _settle()

func _settle() -> void:
	await get_tree().process_frame
	await get_tree().process_frame
	await get_tree().process_frame

func _wait(seconds: float) -> void:
	await get_tree().create_timer(seconds, true, false, true).timeout

func _wait_for_phase(phase: String) -> void:
	for attempt in 100:
		if str(GrusBridge.session_snapshot().get("phase", "")) == phase:
			await _settle()
			return
		await _wait(0.05)
	_expect(false, "the session never reached %s" % phase)

func _expect(passed: bool, message: String) -> void:
	if not passed and not _failures.has(message):
		_failures.append(message)
