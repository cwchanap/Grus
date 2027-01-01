extends Node

## Walks every screen in English, Japanese and Traditional Chinese at 1280x720
## and fails on English left on screen in the latter two, on text cut off or
## off the window, and on a button or picture without a hover name. Also drives
## the Start screen's language list. With a real renderer and
## GRUS_I18N_SHOTS=<dir> it saves a 1920x1080 screenshot of every screen.
## Whether a tooltip fits is only checked by eye, in those.

const I18n := preload("res://scripts/i18n.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const HudStyle := preload("res://scripts/hud/hud_style.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const WaveMedal := preload("res://scripts/hud/wave_medal.gd")
const SelectionView := preload("res://scripts/hud/selection_view.gd")
const ControlsSheet := preload("res://scripts/hud/controls_sheet.gd")
const HoverCard := preload("res://scripts/hud/hover_card.gd")
const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const TEST_VIEWPORT_SIZE := Vector2i(1280, 720)
const SHOT_SIZE := Vector2i(1920, 1080)
## Latin text that stays in Japanese and Chinese: the title, key names, HP,
## the English language mark and English's own name.
const ALLOWED_ENGLISH := ["GRUS", "Esc", "Tab", "Shift", "Ctrl", "WASD", "Space", "HP", "EN",
	"English"]
const MARKS := {"en": "EN", "ja": "日", "zh_TW": "繁"}

var _main: Node3D
var _hud: CanvasLayer
var _session: Control
var _language := "en"
var _failures: Array[String] = []
var _english := RegEx.new()
var _alt := RegEx.new()
var _shot_dir := ""
## Languages whose walk reached its last line: a script error inside it ends
## only the walk, so without this the test would still pass.
var _walked: Array[String] = []

func _ready() -> void:
	call_deferred("_run")

func _run() -> void:
	_english.compile("[A-Za-z]{2,}")
	_alt.compile("alt=\"([^\"]*)\"")
	_shot_dir = OS.get_environment("GRUS_I18N_SHOTS")
	if DisplayServer.get_name() == "headless":
		_shot_dir = ""
	if not _shot_dir.is_empty():
		DirAccess.make_dir_recursive_absolute(_shot_dir)
	var window := get_window()
	window.content_scale_size = TEST_VIEWPORT_SIZE
	window.size = TEST_VIEWPORT_SIZE if _shot_dir.is_empty() else SHOT_SIZE
	_main = get_node("Main") as Node3D
	_hud = _main.get_node("HUD") as CanvasLayer
	_session = _hud.get_node("Session") as Control
	await _settle()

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
	print("GRUS_I18N_SMOKE_OK en, ja and zh_TW screens translated, unclipped and named")
	get_tree().quit(0)

func _check_language_choice() -> void:
	for pair in [["ja_JP", "ja"], ["zh_HK", "zh_TW"], ["zh_CN", "zh_TW"], ["fr_FR", "en"]]:
		_expect(I18n.locale_for_system(pair[0]) == pair[1],
			"system locale %s does not pick %s" % [pair[0], pair[1]])
	await _wait_for_phase("Start")
	var opener := _session.get("language_button") as Button
	var start := _session.get("start_button") as Button
	for language: String in ["ja", "zh_TW", "en", "ja"]:
		await _click(opener)
		var choice := _session.get_node("Start/LanguageList/" + language) as Button
		_expect(choice.is_visible_in_tree(), "the language list did not open")
		await _click(choice)
		_expect(TranslationServer.get_locale() == language, "clicking %s did not switch" % language)
		_expect(I18n.saved_language() == language, "%s was not remembered" % language)
		_expect(not choice.is_visible_in_tree(), "the list stayed open after %s" % language)
		_expect(choice.get("family") == HudStyle.Family.TEAL, "%s is not shown chosen" % language)
		_expect(opener.get("center_text") == MARKS[language],
			"the language button does not show %s" % language)
		_expect(start.tooltip_text == I18n.t("Start") and opener.tooltip_text == I18n.t("Language"),
			"a hover name kept the old language after %s" % language)
	_expect(start.atr(start.text) != start.text, "START did not change with the language")
	# A restart reads the saved choice; a smoke or e2e launch stays English.
	I18n.choose("ja")
	TranslationServer.set_locale("en")
	I18n.apply_startup_locale(true)
	_expect(TranslationServer.get_locale() == "ja", "the choice did not survive a restart")
	I18n.apply_startup_locale(false)
	_expect(TranslationServer.get_locale() == "en", "a test launch must run in English")

func _walk() -> void:
	await _screen("start", _session.get_node("Start"))
	await _click(_session.get("language_button"))
	await _screen("languages", _session.get_node("Start/LanguageList"))
	await _key(KEY_ESCAPE)
	await _click(_session.get("controls_button"))
	await _screen("controls", _session.get_node("Controls"))
	await _key(KEY_ESCAPE)

	await _click(_session.get("story_button"))
	var intro := _hud.get_node("StoryIntro") as Control
	for panel in 5:
		await _wait(0.2)
		_expect(intro.call("panel_index") == panel,
			"%s: the intro is not on panel %d" % [_language, panel + 1])
		await _screen("intro_%d" % (panel + 1), intro)
		if panel < 4:
			await _key(KEY_SPACE)
	await _key(KEY_ESCAPE)

	await _click(_session.get("start_button"))
	await _wait_for_phase("Playing")
	_expect(await SmokeHelpers.fixture_views_settled(get_tree()), "fixture views never settled")
	await _wait(0.3)
	await _walk_city()
	await _walk_selections()
	await _walk_underground()
	await _walk_late_game()
	await _walk_session()
	_walked.append(_language)

## The City and Defense tabs, their hover cards, a refusal and a placement.
func _walk_city() -> void:
	var tray := _hud.get_node("CityHud/BuildTray")
	var hover_card := _hud.get_node("CityHud/HoverCard") as Control
	var toast := _hud.get_node("RefusalToast") as Control
	await _screen("city", tray)
	await _click(_hud.get_node("TopBar/Research/AnalyzeButton"))
	await _wait(0.3)
	await _screen("refused_resources", toast)
	await _hover_screen("city_card", tray.get_node("BunkhouseButton"), hover_card)
	await _hover_screen("coal_furnace_card", tray.get_node("CoalFurnaceButton"), hover_card)
	await _hover_screen("depot_card", tray.get_node("DepotButton"), hover_card)
	var furnace := _hud.get_node("TopBar/Furnace") as Control
	await _move(furnace.get_global_rect().get_center())
	await _wait(0.9)
	var heat_tip := (furnace.get("make_tip") as Callable).call() as Control
	_hud.add_child(heat_tip)
	await _wait(0.1)
	_check(heat_tip, "heat_tip")
	await _shot("heat_tip")
	heat_tip.queue_free()
	await _move(Vector2(640, 300))

	await _click(tray.get_node("BunkhouseButton"))
	var center := SmokeHelpers.research_center()
	var camera := _main.get_node("Camera3D") as Camera3D
	var taken := camera.unproject_position(Vector3(center.x, 0.0, center.y))
	await _move(taken)
	await _wait(0.2)
	await _screen("placing", _hud.get_node("CityHud/PlacementHint/GhostReason"))
	await _key(KEY_ESCAPE)
	# Both refusal sentences, sent through the HUD's refuse() in the bridge's
	# own template + values form — not refuse_text() — so the reason inside
	# the sentence is translated too. "Some units can't do that" carries
	# "too many workers on that job", the longest reason a unit order can
	# give.
	_hud.call("refuse", [{"template": "That deposit is full", "args": {}}], -1)
	await _screen("refused_deposit", toast)
	_hud.call("refuse", [{"template": "Some units can't do that: {reason}",
			"args": {"reason": {"template": "too many workers on that job", "args": {}}}}], -1)
	await _screen("refused_sentence", toast)

	await _click(tray.get_node("DefenseTab"))
	await _screen("defense", tray)
	await _hover_screen("defense_card", tray.get_node("CrystalLanceButton"), hover_card)
	await _walk_reinforcement()
	await _click(tray.get_node("CityTab"))

## Staged reinforcement rows, like the late-game screen's staged figures: the
## smoke owns these rows so every language renders all four steps; the sim's
## catalogue stays the rule source in the game itself.
func _reinforcement_rows(step: int) -> Dictionary:
	var prices := [1500, 3000, 5000]
	var wall := [2400, 3600, 4800, 7200]
	var gate := [600, 900, 1200, 1800]
	var rows: Dictionary = {"level": step, "max_level": 3, "cost": {},
		"health": {"Wall": {"now": wall[step]}, "Gate": {"now": gate[step]}}}
	if step < 3:
		rows["cost"] = {"food": 0, "scrap": prices[step], "coal": 0, "crystals": 0}
		rows["health"]["Wall"]["next"] = wall[step + 1]
		rows["health"]["Gate"]["next"] = gate[step + 1]
	return rows

## The tray arrow's colour must follow affordability, never trail it: with
## Defense open at step 0, stage Scrap short → affordable → short and after
## each change read the arrow's `short` fact — and, through a `draw`
## listener, demand a real redraw on every flip. Without the setter's
## queue_redraw the colour is stale and the redraw check fails.
func _walk_arrow_affordability() -> void:
	var arrow := _hud.get_node("CityHud/BuildTray/ReinforceArrow") as Control
	var economy: Dictionary = GrusBridge.economy_snapshot()
	economy["scrap"] = 999
	var draws := [0]
	arrow.draw.connect(func() -> void: draws[0] += 1)
	var previous := bool(arrow.get("short"))
	for transition: Array in [[999, true], [9999, false], [999, true]]:
		var before: int = draws[0]
		economy["scrap"] = int(transition[0])
		_hud.call("refresh_economy", economy)
		_hud.call("refresh_placement", "")
		await _settle()
		var short := bool(arrow.get("short"))
		_expect(short == bool(transition[1]),
			"%s: the upgrade arrow reads short %s at Scrap %d" % [
				_language, short, transition[0]])
		if short != previous:
			_expect(draws[0] > before,
				"%s: the upgrade arrow did not redraw at Scrap %d" % [
					_language, transition[0]])
		previous = short
	# Hand the real economy back so the walk's later screens show live values.
	_hud.call("refresh_economy", GrusBridge.economy_snapshot())
	_hud.call("refresh_placement", "")
	await _settle()

## The Defense tray's reinforce button at every step and its hover card, in
## this language: a price chip on the first three steps, none on the last,
## where the button is passive and the card shows only today's health.
func _walk_reinforcement() -> void:
	var tray := _hud.get_node("CityHud/BuildTray")
	var card := _hud.get_node("CityHud/HoverCard") as Control
	var button := tray.get_node("ReinforceButton") as Control
	var chip := tray.get_node("ReinforcePrice") as Chip
	var prices := [1500, 3000, 5000]
	_main.set_process(false)
	for step in 4:
		var rows := _reinforcement_rows(step)
		var last := step == 3
		_hud.call("refresh_reinforcement", rows)
		# Affordability the way the controller computes it — economy first,
		# then the tray refresh — so the chip, disc and arrow read this step's
		# own price, never the previous step's: 2,000 Scrap is short against
		# every staged price but step 0's 1,500.
		var staged: Dictionary = GrusBridge.economy_snapshot()
		staged["scrap"] = 2000
		_hud.call("refresh_economy", staged)
		_hud.call("refresh_placement", "")
		if not last:
			var short: bool = chip.get("tone") == Chip.Tone.SHORT
			_expect(short == (2000 < int(prices[step])),
				"%s: step %d chip short=%s at 2,000 Scrap against price %d" % [
					_language, step, short, prices[step]])
		if step == 0:
			await _walk_arrow_affordability()
		_expect(chip.is_visible_in_tree() == not last,
			"%s: step %d price chip visibility is wrong" % [_language, step])
		_expect(bool(button.get("passive")) == last,
			"%s: step %d passive state is wrong" % [_language, step])
		if not last:
			_expect(str(chip.get("text")) == str(prices[step]),
				"%s: step %d price shows %s" % [_language, step, chip.get("text")])
		await _move(button.get_global_rect().get_center())
		await _wait(0.2)
		_expect(str(card.get("kind")) == HudHelpers.REINFORCE_KIND,
			"%s: the reinforce page did not open: %s" % [_language, card.get("kind")])
		# The card rebuilds each staged row as {"now", "next"} (no "next" after
		# the last step): the read must match the staged table value for value.
		var stats: Dictionary = card.get("stats")
		var health: Dictionary = rows["health"]
		_expect(stats.get("Wall", {}) == health["Wall"],
			"%s: step %d card shows Wall %s, wanted %s" % [
				_language, step, stats.get("Wall"), health["Wall"]])
		_expect(stats.get("Gate", {}) == health["Gate"],
			"%s: step %d card shows Gate %s, wanted %s" % [
				_language, step, stats.get("Gate"), health["Gate"]])
		# The page's rows are custom-drawn, so the walk's own fit check never
		# sees them: measure the title against its label and every composed row
		# extent (now + gaps + drawn arrow + next, or now alone after the last
		# step) against the card's inner width, inside the drawn border.
		var page := card as HoverCard
		var page_title: Label = page.title
		_expect(_width(page_title, page_title.text) <= page_title.size.x,
			"%s: step %d page title overflows its label: \"%s\"" % [
				_language, step, page_title.text])
		for row_kind: String in ["Wall", "Gate"]:
			var span: Dictionary = stats.get(row_kind, {})
			var next := str(int(span["next"])) if span.has("next") else ""
			_expect(HoverCard.STAT_AT.x + HoverCard.row_extent(str(int(span.get("now", 0))), next)
					<= page.size.x - 2.0,
				"%s: step %d reinforcement row overflows the card: %s" % [
					_language, step, span])
		await _screen("reinforce_%d" % step, card)
		await _move(Vector2(640, 300))
	_main.set_process(true)
	await _wait(0.2)

## A real Research Center and Workers; the other selections are drawn straight
## into the HUD, since building them would take minutes.
func _walk_selections() -> void:
	var tray := _hud.get_node("CityHud/BuildTray")
	var bottom := _hud.get_node("BottomBar/Selection")
	var workers: Array[int] = []
	for view in get_tree().get_nodes_in_group("unit_views"):
		if str(view.get_meta("unit_kind", "")) == "Worker":
			workers.append(int(view.get_meta("unit_id")))
	_main.set("selected_building_id", 1)
	await _wait(0.2)
	await _click(tray.get_node("WorkerButton"))
	await _wait(0.3)
	await _screen("research_center", bottom.get_node("Queue"))
	await _hover_screen("training_card", tray.get_node("WorkerButton"),
		_hud.get_node("CityHud/HoverCard"))

	_main.set("selected_building_id", 0)
	_main.set("selected_ids", workers.slice(0, 1))
	await _wait(0.2)
	await _screen("worker", bottom.get_node("TaskFrom"))
	await _click(bottom.get_node("GatherButton"))
	await _screen("worker_gather_armed", bottom.get_node("GatherButton"))
	await _key(KEY_ESCAPE)
	_main.set("selected_ids", workers)
	await _wait(0.2)
	await _screen("workers", bottom.get_node("Portrait0"))
	var none: Array[int] = []
	_main.set("selected_ids", none)
	await _wait(0.2)

	_main.set_process(false)
	await _drawn_selection("squad", {"units": [{"kind": "Worker", "health": 1.0},
		{"kind": "Guard", "health": 0.4}, {"kind": "Rifleman", "health": 0.8}],
		"building": {}}, "", "Portrait2")
	await _drawn_selection("barracks_blocked", {"units": [], "building_health": 1.0,
		"building": {"kind": "Barracks", "team_id": 1, "complete": true,
			"training_queue": ["Guard", "Rifleman", "Guard"], "blocked_reason": 12,
			"queue_remaining": -1.0, "queue_progress": 1.0}}, "Barracks", "Queue/BlockedRow")
	await _drawn_selection("site_waiting", {"units": [], "building_health": 0.6,
		"building": {"kind": "Barracks", "team_id": 1, "complete": false,
			"construction_progress": 0.3, "construction_remaining_seconds": -1,
			"builder_count": 0, "working_builder_count": 0}}, "", "Site/SiteWaiting")
	await _drawn_selection("site_building", {"units": [], "building_health": 0.6,
		"building": {"kind": "CoalFurnace", "team_id": 1, "complete": false,
			"construction_progress": 0.5, "construction_remaining_seconds": 12,
			"builder_count": 3, "working_builder_count": 2}}, "", "Site/SiteTime")
	await _drawn_selection("enemy", {"units": [], "building": {},
		"enemy": {"kind": "Swarmer", "health": 40, "max_health": 60, "damage": 8}},
		"", "Counter0")
	_main.set_process(true)

func _drawn_selection(screen: String, selection: Dictionary, producer: String,
		expected: String) -> void:
	_hud.call("refresh_selection", selection, producer, 99 if producer != "" else -1)
	_hud.call("refresh_orders", "", true)
	await _screen(screen, _hud.get_node("BottomBar/Selection/" + expected))

## Dig one level, hover and build a room.
func _walk_underground() -> void:
	var under := _hud.get_node("Underground") as Control
	await _key(KEY_TAB)
	await _wait(0.2)
	await _screen("underground_start", under)
	await _click(under.get("dig_button"))
	await _wait(0.5)
	await _screen("underground_digging", under)
	GrusBridge.set_sim_speed(20.0)
	for attempt in 100:
		if int(GrusBridge.underground_snapshot().get("depth", 0)) >= 1:
			break
		await _wait(0.1)
	GrusBridge.set_sim_speed(1.0)
	await _wait(0.2)
	var card := under.call("room_card", "Greenhouse") as Control
	await _click(card)
	_expect(under.call("armed_kind") == "Greenhouse", "%s: no room was armed" % _language)
	await _screen("underground_armed", under)
	await _hover_screen("underground_room_hover", card, under.get_node("HoverCard"))
	await _click(under.call("slot_button", 1, 0))
	await _wait(0.5)
	var slot: Dictionary = GrusBridge.underground_snapshot().levels[0].slots[0]
	_expect(str(slot.get("kind", "")) == "Greenhouse", "%s: no room is building" % _language)
	await _screen("underground_building", under)
	GrusBridge.set_sim_speed(20.0)
	for attempt in 100:
		if bool(GrusBridge.underground_snapshot().levels[0].slots[0].get("complete", false)):
			break
		await _wait(0.1)
	GrusBridge.set_sim_speed(1.0)
	await _wait(0.2)
	await _screen("underground_room", under)
	await _hover_screen("underground_slot_hover", under.call("slot_button", 1, 0), null)
	await _key(KEY_ESCAPE)
	_expect(not under.visible, "%s: Esc did not close the underground" % _language)

## Long wave, alert, economy and research readouts, drawn straight into the HUD,
## and the two gauges' hover popups.
func _walk_late_game() -> void:
	_main.set_process(false)
	_hud.call("refresh_economy", {"food": 9999, "scrap": 9999, "coal": 9999, "crystals": 9999, "population_used": 999, "population_cap": 999, "idle_workers": 99,
		"heat_supply": 900, "heat_demand": 999, "surface_efficiency": 0.5})
	_hud.call("refresh_wave", {"wave": 999, "next_wave": 1000, "live_aliens": 999,
		"seconds_remaining": 75.0, "timer_total_seconds": 300.0, "elapsed_seconds": 3599.0,
		"incoming_zones": [{"name": "North"}, {"name": "East"}, {"name": "South"},
			{"name": "West"}],
		"next_roster": [{"kind": "Swarmer", "count": 999}, {"kind": "Spitter", "count": 999},
			{"kind": "Brute", "count": 999}, {"kind": "Behemoth", "count": 99}]})
	_hud.call("refresh_core", 0.42, true)
	_hud.call("refresh_research",
		{"points": 23999.0, "rate_per_second": 1.35, "eta_seconds": 90000.0}, true, true)
	await _screen("late_game", _hud.get_node("TopBar/Wave"))
	for gauge_path: String in ["TopBar/Furnace", "TopBar/Research/ResearchGauge"]:
		var gauge := _hud.get_node(gauge_path) as Control
		var popup := gauge_path.get_file().to_snake_case() + "_popup"
		# The popup opens in its own window, so its words are checked on a copy.
		var copy := gauge.call("_make_custom_tooltip", "") as Control
		_hud.add_child(copy)
		await _settle()
		# Nothing in a popup can be hovered, so nothing there needs a name.
		_check(copy, popup, false)
		copy.free()
		var area := gauge.get_global_rect()
		# Between the research markers, which lie over the middle of the track.
		await _move(area.position + area.size * Vector2(0.35, 0.5))
		_expect(get_viewport().gui_get_hovered_control() == gauge,
			"%s: the pointer is not on %s" % [_language, gauge_path])
		await _wait(0.9)
		await _shot(popup)
		await _move(Vector2(640, 300))
	_main.set_process(true)
	await _wait(0.2)

func _walk_session() -> void:
	await _key(KEY_ESCAPE)
	await _wait_for_phase("Paused")
	await _screen("paused", _session.get_node("Pause"))
	await _click(_session.get("restart_button"))
	await _screen("confirm_restart", _session.get_node("Confirm"))
	await _key(KEY_ESCAPE)
	await _click(_session.get("pause_quit_button"))
	await _screen("confirm_quit", _session.get_node("Confirm"))
	await _key(KEY_ESCAPE)
	await _click(_session.get("resume_button"))
	await _wait_for_phase("Playing")
	_main.set_process(false)
	for winner in [1, 2]:
		_hud.call("show_phase", "Result", winner)
		_hud.call("refresh_research",
			{"points": 12000.0, "rate_per_second": 1.35, "eta_seconds": 90.0}, false, true)
		await _screen("victory" if winner == 1 else "defeat", _session.get_node("Result"))
	_hud.call("show_phase", "Playing", 0)
	_main.set_process(true)

func _screen(screen: String, expected: Node) -> void:
	await _settle()
	_expect(expected == null or (expected as CanvasItem).is_visible_in_tree(),
		"%s/%s: the screen is not open" % [_language, screen])
	_check(_hud, screen)
	await _shot(screen)

## Rests the pointer on `target`, so that its tooltip or `card` opens.
func _hover_screen(screen: String, target: Control, card: Node) -> void:
	await _move(target.get_global_rect().get_center())
	await _wait(0.9)
	await _screen(screen, card)
	await _move(Vector2(640, 300))

func _check(node: Node, screen: String, named := true) -> void:
	if node is CanvasItem and not (node as CanvasItem).visible:
		return
	if node is Control:
		var control := node as Control
		var where := "%s/%s %s" % [_language, screen, _hud.get_path_to(control)]
		if named and _needs_name(control):
			_expect(not control.tooltip_text.is_empty() and not control.accessibility_name.is_empty(),
				"%s: no hover name" % where)
		var shown := _shown_text(control)
		if _language != "en":
			var texts: Array = [control.atr(control.tooltip_text),
				control.atr(control.accessibility_name),
				control.atr(control.accessibility_description)]
			texts.append_array(shown)
			# A screen reader reads an inline icon's alt text.
			if control is RichTextLabel:
				for found in _alt.search_all(control.atr((control as RichTextLabel).text)):
					texts.append(found.get_string(1))
			for text: String in texts:
				_check_english(text, where)
		_check_fit(control, shown, where)
	for child in node.get_children():
		_check(child, screen, named)

## Buttons without words on them, and pictures the pointer can rest on.
func _needs_name(control: Control) -> bool:
	if control is Button:
		return (control as Button).text.is_empty()
	if control.mouse_filter == Control.MOUSE_FILTER_IGNORE:
		return false
	# A refusal's sentence chip has no picture: the words are the message.
	if control is Chip:
		return (control as Chip).icon != null
	return control.has_method("set_hover_name") or control is WaveMedal.Arrow \
			or control is WaveMedal.RosterBox or control is SelectionView.CounterBox \
			or control is ControlsSheet.Tile

## The words and numbers a control draws.
func _shown_text(control: Control) -> Array:
	if control is RichTextLabel:
		return [(control as RichTextLabel).get_parsed_text().strip_edges()]
	if control is Label:
		return [control.atr((control as Label).text)]
	var shown: Array = []
	if control is Button:
		shown.append(control.atr((control as Button).text))
	for property: String in ["text", "center_text", "badge_text", "count_text", "title"]:
		var value: Variant = control.get(property)
		if value is String and not (control is Button and property == "text"):
			shown.append(value)
	if control is HoverCard:
		for value in (control as HoverCard).stats.values():
			# A reinforcement row carries {"now", "next"} numbers; every other
			# page's values are strings.
			if value is Dictionary:
				var span: Dictionary = value
				var row := str(int(span.get("now", 0)))
				if span.has("next"):
					row += " %s" % int(span["next"])
				shown.append(row)
			else:
				shown.append(value)
	return shown.filter(func(text: String) -> bool: return not text.is_empty())

func _check_english(text: String, where: String) -> void:
	# The camera keys are named by the active layout, such as ZQSD on AZERTY.
	var camera_keys := str(HudHelpers.physical_key_hints()["wasd"])
	for found in _english.search_all(text.replace(camera_keys, "")):
		if not ALLOWED_ENGLISH.has(found.get_string()):
			_expect(false, "%s: English left on screen: %s" % [where, text.c_escape()])
			return

func _check_fit(control: Control, shown: Array, where: String) -> void:
	var over := Vector2.ZERO
	var parent := control.get_parent()
	# A control with authored offsets that text forced to grow. A chip and a
	# resource pill size themselves to their text.
	if not parent is Container and not control is Chip and not control.has_method("set_amount"):
		var area: Vector2 = (parent as Control).size if parent is Control \
				else Vector2(TEST_VIEWPORT_SIZE)
		var authored := Vector2(
			(control.anchor_right - control.anchor_left) * area.x
				+ control.offset_right - control.offset_left,
			(control.anchor_bottom - control.anchor_top) * area.y
				+ control.offset_bottom - control.offset_top)
		if authored.x > 0.0 and authored.y > 0.0:
			over = over.max(control.size - authored)
	# Anything with words must be inside the window, and inside its card.
	if not shown.is_empty():
		var inner := control.get_global_rect()
		var outer := Rect2(Vector2.ZERO, Vector2(TEST_VIEWPORT_SIZE))
		over = over.max(inner.end - outer.end).max(outer.position - inner.position)
		if (control is Label or control is Chip) \
				and (parent is Panel or parent is HoverCard):
			outer = (parent as Control).get_global_rect()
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
			over.x = maxf(over.x, _width(label, label.atr(label.text)) + plate.x - label.size.x)
	elif control is RoundButton:
		var words := str(control.get("center_text"))
		var font_px := int(control.get("center_font_size"))
		over.x = maxf(over.x, HudStyle.text_width(words,
			font_px if font_px > 0 else int(control.size.x * 0.34)) - control.size.x * 0.74)
	elif control is Button and not (control as Button).text.is_empty():
		var button := control as Button
		var words := button.atr(button.text)
		var needed := _width(button, words) \
				+ button.get_theme_stylebox("normal").get_minimum_size().x
		over.x = maxf(over.x, needed - button.size.x)
		# The intro's SKIP shares its plate with an Esc keycap.
		var badge := button.get_node_or_null("Key") as Control
		if badge != null:
			var left := button.get_theme_stylebox("normal").get_margin(SIDE_LEFT)
			over.x = maxf(over.x, left + _width(button, words) - badge.position.x)
	if over.x > 1.0 or over.y > 1.0:
		_expect(false, "%s: cut off by %dx%d px: %s" % [
			where, maxi(ceili(over.x), 0), maxi(ceili(over.y), 0), str(shown).c_escape()])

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

## Positions are in the 1280x720 canvas, whatever size the window has.
func _move(at: Vector2) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = at
	motion.global_position = at
	get_window().push_input(motion, true)
	await _settle()

func _click(target: Node) -> void:
	var at := (target as Control).get_global_rect().get_center()
	await _move(at)
	var event := InputEventMouseButton.new()
	event.button_index = MOUSE_BUTTON_LEFT
	event.position = at
	event.global_position = at
	event.pressed = true
	get_window().push_input(event, true)
	await get_tree().process_frame
	event = event.duplicate()
	event.pressed = false
	get_window().push_input(event, true)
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
