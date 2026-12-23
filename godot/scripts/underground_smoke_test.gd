extends Node

## Real paid underground journey. No injected resources, timer skips or
## direct underground commands: purchases use the same Buttons as players.
## Two paid Barracks make the Lab's cold-independent contribution observable
## before the Tap warms the base; workers fund every purchase by gathering.
const SmokeHelpers := preload("res://scripts/smoke_helpers.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const Facts := preload("res://scripts/hud/underground_facts.gd")
const PictureCard := preload("res://scripts/hud/picture_card.gd")
const VIEWPORT_SIZE := Vector2i(1280, 720)
## The fixture's seeded treasury — fixture data, not catalogue tuning.
const SEED_TREASURY := {"food": 200, "scrap": 300, "coal": 150, "crystals": 0}
## The tail checks after the margin assert need a few more simulated
## seconds even on a slow runner: a rejected purchase, the real-button
## restart and their settles.
const MARGIN_FLOOR_S := 10.0
## RejectReason declaration order.
const INSUFFICIENT_RESOURCES := 8

var _main: Node3D
var _ug: Control
var _toast: Control
var _session: Control
var _catalogue: Dictionary
var _started_ms: int
var _spent_scrap := 0
var _spent_coal := 0
var _failed := false
var _track_deposits := false
var _last_stock: Dictionary
var _deposits := {"scrap": 0, "coal": 0}
## The live `next_cost` dict each paid dig charged — recorded so expected
## totals derive from snapshot prices, never a copied price table.
var _dig_costs: Array[Dictionary] = []

## Only count observed positive bank movements, never infer gathering from
## assumed prices. A deposit sharing a purchase frame may be hidden by the
## debit, so these are conservative lower bounds on real worker deposits.
func _process(_delta: float) -> void:
	if not _track_deposits:
		return
	var current := _stock()
	for currency in _deposits:
		_deposits[currency] += maxi(int(current[currency]) - int(_last_stock[currency]), 0)
	_last_stock = current

func _ready() -> void:
	call_deferred("_run")

func _fail(message: String) -> void:
	if _failed:
		return
	_failed = true
	push_error("underground smoke: %s; underground=%s economy=%s wave=%s feedback=%s" % [
		message, GrusBridge.underground_snapshot(), GrusBridge.economy_snapshot(),
		GrusBridge.wave_snapshot(), GrusBridge.command_feedback()])
	GrusBridge.set_sim_speed(1.0)
	get_tree().quit(1)

func _check(condition: bool, message: String) -> bool:
	if not condition:
		_fail(message)
	return condition

## Wall-clock bound (not scaled SceneTree timers); all prep polling also
## enforces the unchanged 300-s first-wave guard.
func _wait(condition: Callable, timeout_s: float, message: String) -> bool:
	var deadline := Time.get_ticks_msec() + int(timeout_s * 1000.0)
	while Time.get_ticks_msec() < deadline:
		var wave_error := SmokeHelpers.no_launched_wave_error(message)
		if not wave_error.is_empty():
			_fail(wave_error)
			return false
		if condition.call():
			return true
		await get_tree().process_frame
	_fail(message)
	return false

func _settle() -> void:
	await get_tree().process_frame
	await get_tree().process_frame

func _key(keycode: int, ctrl_pressed := false) -> void:
	for pressed in [true, false]:
		var event := InputEventKey.new()
		event.keycode = keycode
		event.ctrl_pressed = ctrl_pressed
		event.pressed = pressed
		get_tree().root.push_input(event)
	await _settle()

## A held key as the camera polls it, through the Input singleton.
func _hold(keycode: int, frames: int) -> void:
	for pressed in [true, false]:
		var event := InputEventKey.new()
		event.keycode = keycode
		event.physical_keycode = keycode
		event.pressed = pressed
		Input.parse_input_event(event)
		for _frame in (frames if pressed else 2):
			await get_tree().process_frame

func _click(control: Control) -> void:
	SmokeHelpers.push_mouse_click(get_tree(), control.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await _settle()

func _click_at(position: Vector2, button: int) -> void:
	SmokeHelpers.push_mouse_click(get_tree(), position, button)
	await _settle()

func _click_view(view: Node3D, button: int) -> void:
	await _click_at(_main.camera.unproject_position(view.global_position), button)

func _motion(position: Vector2, relative := Vector2.ZERO, mask := 0) -> void:
	var motion := InputEventMouseMotion.new()
	motion.position = position
	motion.relative = relative
	motion.button_mask = mask
	get_tree().root.push_input(motion)

func _drag(start: Vector2, finish: Vector2, button: int) -> void:
	for pressed in [true, false]:
		var event := InputEventMouseButton.new()
		event.button_index = button
		event.position = start if pressed else finish
		event.pressed = pressed
		get_tree().root.push_input(event)
		if pressed:
			_motion(finish, finish - start, 1 << (button - 1))
	await _settle()

## The ground point under the middle of the screen.
func _camera_focus() -> Vector2:
	var camera: Camera3D = _main.camera
	var forward := -camera.global_transform.basis.z.normalized()
	var hit := camera.global_position + forward * (-camera.global_position.y / forward.y)
	return Vector2(hit.x, hit.z)

func _card(kind: String) -> PictureCard:
	return _ug.room_card(kind) as PictureCard

func _slot(level: int, slot: int) -> Button:
	return _ug.slot_button(level, slot) as Button

func _slot_state(level: int, slot: int) -> Dictionary:
	return GrusBridge.underground_snapshot().levels[level - 1].slots[slot]

func _stock() -> Dictionary:
	var economy: Dictionary = GrusBridge.economy_snapshot()
	return {"food": int(economy.food), "scrap": int(economy.scrap),
		"coal": int(economy.coal), "crystals": int(economy.crystals)}

## The dig row shows the price and time, or the progress and time left, of the
## snapshot. `tolerance`/`slack` absorb the one-refresh lag possible while the
## 20x sim advances; the paused call uses exact values.
func _dig_error(where: String, tolerance := 0.001, slack := 0) -> String:
	var snap: Dictionary = GrusBridge.underground_snapshot()
	var button: Button = _ug.dig_button
	var bar := button.get("_bar") as ProgressBar
	var time := button.get("_time") as Control
	var excavating := bool(snap.excavating)
	if bar.is_visible_in_tree() != excavating or time.is_visible_in_tree() != excavating:
		return "%s dig progress visibility does not match excavating=%s" % [where, excavating]
	var target := int(snap.target)
	if button.tooltip_text != "Excavate L%d" % target or button.accessibility_name.is_empty() \
			or str(_ug.get("_dig_medallion").center_text) != str(target):
		return "%s dig row does not name level %d: %s" % [where, target, button.tooltip_text]
	if excavating:
		if absf(bar.value - float(snap.progress)) > tolerance:
			return "%s dig bar %.3f does not match progress %.3f" % [where, bar.value, float(snap.progress)]
		var parts := str(time.get("text")).split(":")
		if parts.size() != 2 or absi(int(parts[0]) * 60 + int(parts[1]) \
				- ceili(float(snap.remaining))) > slack:
			return "%s dig time %s does not match %.1f s left" % [
				where, time.get("text"), float(snap.remaining)]
		return ""
	var expected: Array = []
	for currency: String in HudHelpers.CURRENCIES:
		if int(snap.next_cost.get(currency, 0)) > 0:
			expected.append(str(int(snap.next_cost[currency])))
	expected.append(HudHelpers.clock(float(snap.next_seconds)))
	var shown: Array = (button.get("_prices") as Array).map(
		func(price: Array) -> String: return price[1])
	if shown != expected:
		return "%s dig price shows %s, the snapshot asks %s" % [where, shown, expected]
	return ""

## A real click that the sim must answer. A refusal pictures what is missing;
## an accepted purchase shows nothing and charges exactly `cost`.
func _purchase(button: Button, cost: Dictionary, accepted := true) -> bool:
	var before := _stock()
	var revision: int = GrusBridge.command_feedback_revision()
	SmokeHelpers.push_mouse_click(get_tree(), button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	if not await _wait(func(): return GrusBridge.command_feedback_revision() > revision,
			2.0, "purchase never processed"):
		return false
	await _settle()
	var expected := "Command accepted" if accepted else "Can't do that: not enough resources"
	if not _check(str(GrusBridge.command_feedback()) == expected,
			"wrong purchase verdict: %s" % GrusBridge.command_feedback()):
		return false
	var shortfall: Array = []
	for currency: String in HudHelpers.CURRENCIES:
		var short := int(cost.get(currency, 0)) - int(before[currency])
		if not accepted and short > 0:
			shortfall.append("−%d" % short)
	if not _check(str(_toast.message()) == " ".join(shortfall),
			"refusal toast shows \"%s\", expected \"%s\"" % [_toast.message(), " ".join(shortfall)]):
		return false
	var after := _stock()
	for currency in before:
		var debit := int(cost.get(currency, 0)) if accepted else 0
		# Active gatherers can deposit in the command tick. Without them,
		# require the exact debit (including unchanged unrelated currencies).
		var expected_amount := int(before[currency]) - debit
		var correct := int(after[currency]) >= expected_amount if _track_deposits else int(after[currency]) == expected_amount
		if not _check(correct, "wrong purchase debit: %s" % currency):
			return false
	if accepted:
		_spent_scrap += int(cost.get("scrap", 0))
		_spent_coal += int(cost.get("coal", 0))
	return true

func _dig(level: int) -> bool:
	if not await _wait(func(): return not _ug.dig_button.disabled, 2.0, "the dig button never enabled"):
		return false
	var cost: Dictionary = GrusBridge.underground_snapshot().next_cost
	if not await _wait(func(): return int(_stock().scrap) >= int(cost.scrap) \
			and int(_stock().coal) >= int(cost.coal), 10.0, "workers failed to fund L%d" % level):
		return false
	if not await _purchase(_ug.dig_button, cost):
		return false
	_dig_costs.append(cost)
	return await _wait(func(): return int(GrusBridge.underground_snapshot().depth) == level,
		8.0, "L%d dig did not complete" % level)

func _fixture_ready() -> bool:
	if get_tree().get_nodes_in_group("unit_views").size() != 4 \
			or get_tree().get_nodes_in_group("resource_views").size() != SmokeHelpers.resource_count():
		return false
	for unit in get_tree().get_nodes_in_group("unit_views"):
		if str(unit.get_meta("unit_kind", "")) != "Worker":
			return false
	return true

## Each room card carries its room's picture, price, level and name.
func _card_catalogue_error() -> String:
	for kind: String in _catalogue.underground.room_kinds:
		var entry: Dictionary = _catalogue.underground.rooms[kind]
		var card := _card(kind)
		if card == null or card.art == null or not card.is_visible_in_tree():
			return "%s has no pictured room card" % kind
		var price := PackedInt32Array()
		for currency: String in HudHelpers.CURRENCIES:
			price.append(int(entry.get(currency, 0)))
		if card.get("_amounts") != price:
			return "%s card shows the price %s, the catalogue asks %s" % [kind, card.get("_amounts"), price]
		if card.badge_text != str(int(entry.min_level)):
			return "%s card level badge is %s" % [kind, card.badge_text]
		if card.tooltip_text != HudHelpers.local_name(kind) or card.accessibility_name.is_empty():
			return "%s card has no hover name: %s" % [kind, card.tooltip_text]
	return ""

## While the cut-away is up the city takes no camera movement and no orders,
## and each way out leads back.
func _screen_isolation_leg(workers: Array[Node3D]) -> bool:
	var camera: Camera3D = _main.camera
	await _click_view(workers[0], MOUSE_BUTTON_LEFT)
	await _key(KEY_2, true)
	await _click_view(workers[1], MOUSE_BUTTON_LEFT)
	var selected: Array = _main.selected_ids.duplicate()
	if not _check(selected == [int(workers[1].get_meta("unit_id"))], "worker UI selection failed"):
		return false

	await _click(_main.underground_button)
	if not _check(_ug.visible, "the underground button did not open the screen"):
		return false
	var home := camera.global_position
	var size := camera.size
	var revision: int = GrusBridge.command_feedback_revision()
	var tick := int(GrusBridge.sim_tick())
	var backdrop := Vector2(640, 520)
	await _hold(KEY_D, 6)
	await _hold(KEY_UP, 6)
	_motion(backdrop, Vector2(60, 40), MOUSE_BUTTON_MASK_MIDDLE)
	await _drag(backdrop, backdrop + Vector2(48, 0), MOUSE_BUTTON_RIGHT)
	await _click_at(backdrop, MOUSE_BUTTON_WHEEL_UP)
	await _click_at(backdrop, MOUSE_BUTTON_WHEEL_DOWN)
	await _click_at(backdrop, MOUSE_BUTTON_LEFT)
	await _click_at(backdrop, MOUSE_BUTTON_RIGHT)
	await _key(KEY_E)
	await _key(KEY_Q)
	await _key(KEY_2)
	await _key(KEY_2, true)
	# A leaked command only answers on the next fixed step.
	if not await _wait(func(): return int(GrusBridge.sim_tick()) >= tick + 2, 5.0, "sim stalled"):
		return false
	if not _check(camera.global_position.is_equal_approx(home) and is_equal_approx(camera.size, size),
			"the camera moved under the underground screen: %s -> %s" % [home, camera.global_position]):
		return false
	if not _check(int(GrusBridge.command_feedback_revision()) == revision \
			and _main.selected_ids == selected and str(_main.get("_armed_order")) == "",
			"an order or selection got through the underground screen: %s" % GrusBridge.command_feedback()):
		return false

	await _key(KEY_TAB)
	if not _check(not _ug.visible, "Tab did not close the underground"):
		return false
	# The same keys work again in the city, and Ctrl+2 rebound nothing below.
	await _key(KEY_2)
	if not _check(_main.selected_ids == [int(workers[0].get_meta("unit_id"))],
			"control group 2 was rebound or recall is dead: %s" % [_main.selected_ids]):
		return false
	await _hold(KEY_D, 6)
	if not _check(not camera.global_position.is_equal_approx(home), "pan key is dead in the city"):
		return false
	camera.global_position = home
	camera.reset_physics_interpolation()
	await _settle()

	# Opening drops an armed order and a placement; Esc and the city button
	# each close only the screen, and the build tab is remembered.
	await _click(_main.get_node("HUD/BottomBar/Selection/GatherButton"))
	if not _check(str(_main.get("_armed_order")) == "gather", "Gather did not arm"):
		return false
	await _key(KEY_TAB)
	if not _check(_ug.visible and str(_main.get("_armed_order")) == "",
			"opening the underground kept the armed order"):
		return false
	await _click(_ug.city_button)
	if not _check(not _ug.visible, "the city button did not close the underground"):
		return false
	# A double click there closes the screen once; the second press must not
	# fall through to the world and drop the selection.
	var kept: Array = _main.selected_ids.duplicate()
	var door: Vector2 = _ug.city_button.get_global_rect().get_center()
	await _key(KEY_TAB)
	await _click_at(door, MOUSE_BUTTON_LEFT)
	SmokeHelpers.push_mouse_click(get_tree(), door, MOUSE_BUTTON_LEFT, true)
	await _settle()
	if not _check(not kept.is_empty() and not _ug.visible and _main.selected_ids == kept,
			"a double click on the City button reached the world: %s -> %s" % [
				kept, _main.selected_ids]):
		return false
	# The hidden door is open ground again: rapid clicks there reach the world.
	await _click_at(door, MOUSE_BUTTON_LEFT)
	_main.selected_ids.assign(kept)
	SmokeHelpers.push_mouse_click(get_tree(), door, MOUSE_BUTTON_LEFT, true)
	await _settle()
	if not _check(_main.selected_ids != kept, "the hidden City button swallowed a world click"):
		return false
	_main.selected_ids.assign(kept)
	_main._apply_selection()
	var tray: Control = _main.get_node("HUD/CityHud/BuildTray")
	var turret: Button = tray.get_node("GunTurretButton")
	var menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), turret)
	if not _check(menu_error.is_empty(), menu_error):
		return false
	await _click(turret)
	if not _check(str(_main.get("_placement_kind")) == "GunTurret", "the Gun Turret card did not arm"):
		return false
	await _key(KEY_TAB)
	if not _check(_ug.visible and str(_main.get("_placement_kind")) == "",
			"opening the underground kept the placement"):
		return false
	await _key(KEY_ESCAPE)
	if not _check(not _ug.visible and str(GrusBridge.session_snapshot().phase) == "Playing" \
			and str(tray.showing()) == "defense",
			"Esc closed more than the underground"):
		return false
	await _key(KEY_TAB)

	# A minimap click goes back to the city, there.
	var minimap: Control = _main.get_node("HUD/Minimap")
	var cell := SmokeHelpers.research_center() + Vector2(30.5, -20.5)
	# A double click goes there once: the map grows under its second press.
	var compact_at: Vector2 = minimap.cell_to_global(cell)
	await _click_at(compact_at, MOUSE_BUTTON_LEFT)
	SmokeHelpers.push_mouse_click(get_tree(), compact_at, MOUSE_BUTTON_LEFT, true)
	await _settle()
	if not _check(not _ug.visible and str(GrusBridge.session_snapshot().phase) == "Playing" \
			and _camera_focus().distance_to(cell) < 2.0,
			"minimap click did not return to the city at %s: focus %s" % [cell, _camera_focus()]):
		return false
	# The round buttons beside the map leave its corners to it.
	var map_rect := minimap.get_global_rect()
	for round_button: Control in [_main.underground_button, _main.idle_button]:
		var button_rect := round_button.get_global_rect()
		var corner := button_rect.position + Vector2(2.0, 2.0)
		if not map_rect.has_point(corner):
			corner.y = button_rect.end.y - 3.0
		if not _check(round_button.is_visible_in_tree() and map_rect.has_point(corner),
				"%s does not overlap the minimap's edge" % round_button.name):
			return false
		var chosen: Array = _main.selected_ids.duplicate()
		var target: Vector2 = (corner - map_rect.position) / map_rect.size \
				* Vector2(_main._map_width, _main._map_height)
		await _click_at(corner, MOUSE_BUTTON_LEFT)
		if not _check(not _ug.visible and _main.selected_ids == chosen \
				and _camera_focus().distance_to(target) < 2.0,
				"%s took a click on the minimap at %s: selected=%s focus=%s wanted=%s" % [
					round_button.name, corner, _main.selected_ids, _camera_focus(), target]):
			return false
	camera.global_position = home
	camera.reset_physics_interpolation()
	await _settle()
	return true

## Nine levels cost more than the prep time pays for, so the view is handed a
## nine-level copy of the live snapshot. Every slot and the dig button must be
## reachable with the wheel. Presentation only: nothing is clicked.
func _nine_level_leg() -> bool:
	var real: Dictionary = GrusBridge.underground_snapshot()
	var deep: Dictionary = real.duplicate(true)
	var empty: Dictionary = real.levels[2].slots[2]
	for level in range(4, 10):
		deep.levels.append({"level": level, "slots": [empty, empty, empty, empty]})
	deep.depth = 9
	deep.target = 10
	var economy: Dictionary = GrusBridge.economy_snapshot()
	var scroll: ScrollContainer = _ug.scroll
	_main.set_process(false)
	_ug.refresh(deep, economy, true)
	await _settle()
	await _settle()
	if not _check(_slot(9, 3) != null and await _reachable(_ug.dig_button),
			"nine levels did not stay scrolled to the dig button"):
		return false
	# Left of the level column: the wheel scrolls from anywhere on the screen.
	var beside := Vector2(70, 420)
	for level in range(9, 0, -1):
		for _attempt in 30:
			if scroll.get_global_rect().encloses(_slot(level, 0).get_global_rect()):
				break
			await _click_at(beside, MOUSE_BUTTON_WHEEL_UP)
		for slot in 4:
			if not _check(await _reachable(_slot(level, slot)),
					"L%d slot %d cannot be reached by wheel" % [level, slot]):
				return false
	var capture := await SmokeHelpers.capture_frame(get_tree(), "underground-nine-levels")
	if not _check(capture.is_empty(), capture):
		return false
	for _attempt in 30:
		if scroll.get_global_rect().encloses(_ug.dig_button.get_global_rect()):
			break
		await _click_at(scroll.get_global_rect().get_center(), MOUSE_BUTTON_WHEEL_DOWN)
	if not _check(await _reachable(_ug.dig_button), "the dig button cannot be reached by wheel"):
		return false
	_main.set_process(true)
	_ug.refresh(GrusBridge.underground_snapshot(), GrusBridge.economy_snapshot(), true)
	await _settle()
	return _check(_slot(4, 0) == null and str(_slot_state(3, 0).kind) == "Lab",
		"the nine-level probe did not restore the real three levels")

## Fully inside the level viewport, with nothing over its middle.
func _reachable(control: Control) -> bool:
	if not _ug.scroll.get_global_rect().encloses(control.get_global_rect()):
		return false
	_motion(control.get_global_rect().get_center())
	await get_tree().process_frame
	return get_viewport().gui_get_hovered_control() == control

func _run() -> void:
	_started_ms = Time.get_ticks_msec()
	get_window().content_scale_size = VIEWPORT_SIZE
	get_window().size = VIEWPORT_SIZE
	_main = get_node("Main")
	_ug = _main.get_node("HUD/Underground")
	_toast = _main.get_node("HUD/RefusalToast")
	_session = _main.get_node("HUD/Session")
	_catalogue = GrusBridge.catalogue_snapshot()
	if not _check(GrusBridge.set_sim_speed(20.0), "20x speed rejected"):
		return
	if not await _wait(_fixture_ready, 5.0, "fixture views never settled"):
		return
	if not _check(_stock() == SEED_TREASURY, "wrong seed treasury"):
		return
	var base_rate := float(GrusBridge.research_snapshot().rate_per_second)
	var catalogue_base := float(_catalogue.research.base_per_second)
	if not _check(is_equal_approx(base_rate, catalogue_base),
			"wrong full-heat surface research baseline"):
		return
	await _key(KEY_TAB)
	if not _check(not _ug.visible, "Tab opened the underground before the match"):
		return
	await _click(_session.start_button)
	if not _check(str(GrusBridge.session_snapshot().phase) == "Playing", "Start UI failed"):
		return
	# HPA-1350: the match opens at camera size 27; this journey's projections
	# were authored at the former 54 default, so wheel out once, through the
	# real wheel path, before the first projected pick.
	if not await SmokeHelpers.wheel_to_camera_size(get_tree(), _main.camera, SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE):
		_check(false, "the wide framing setup never reached camera size %d" % int(SmokeHelpers.LEGACY_WIDE_CAMERA_SIZE))
		return
	await _settle()

	var workers: Array[Node3D] = []
	workers.assign(get_tree().get_nodes_in_group("unit_views"))
	workers.sort_custom(func(a, b): return int(a.get_meta("unit_id")) < int(b.get_meta("unit_id")))
	# Input probes run on the 1x clock so they cost almost no preparation time.
	if not _check(GrusBridge.set_sim_speed(1.0), "could not slow the input probes"):
		return
	if not await _screen_isolation_leg(workers):
		return

	await _key(KEY_TAB)
	if not _check(_ug.visible, "Tab did not open the underground"):
		return
	var catalogue_error := _card_catalogue_error()
	if not _check(catalogue_error.is_empty(), catalogue_error):
		return
	var idle_error := _dig_error("idle")
	if not _check(idle_error.is_empty(), idle_error):
		return
	if not _check(_slot(1, 0) == null, "an undug level already has slots"):
		return
	await _click(_card("Shelter"))
	if not _check(_card("Shelter").state == PictureCard.State.LOCKED and _card("Shelter").disabled \
			and _ug.armed_kind() == "",
			"a room deeper than the dug levels must be locked"):
		return
	# The top bar stays in reach over the cut-away: the zero-Crystal Analyze is
	# refused by the sim and pictured.
	var analyze: Button = _main.analyze_button
	if not await _purchase(analyze, _catalogue.research.analyze_cost, false):
		return
	if not _check(GrusBridge.set_sim_speed(20.0), "could not restore the underground 20x clock"):
		return

	var l1_cost: Dictionary = GrusBridge.underground_snapshot().next_cost
	if not await _purchase(_ug.dig_button, l1_cost):
		return
	_dig_costs.append(l1_cost)
	# The view is one frame behind the sim: compare on the 1x clock.
	if not _check(GrusBridge.set_sim_speed(1.0), "could not slow the dig probe"):
		return
	await _settle()
	var early_dig: Dictionary = GrusBridge.underground_snapshot()
	if not _check(bool(early_dig.excavating) and float(early_dig.progress) < 1.0,
			"L1 dig is not active with partial progress: %s" % early_dig):
		return
	var dig_error := _dig_error("L1 early dig", 0.01, 1)
	if not _check(dig_error.is_empty(), dig_error):
		return
	var dig_bar := _ug.dig_button.get("_bar") as ProgressBar
	var early_bar := dig_bar.value
	# Both: the bar can trail the snapshot, so its first rise may only catch up.
	var advanced := func() -> bool:
		return dig_bar.value > early_bar \
				and float(GrusBridge.underground_snapshot().remaining) < float(early_dig.remaining)
	if not await _wait(advanced, 3.0, "L1 dig bar and remaining time did not advance"):
		return
	await _settle()
	dig_error = _dig_error("L1 partial dig", 0.01, 1)
	if not _check(dig_error.is_empty(), dig_error):
		return
	var dig_capture := await SmokeHelpers.capture_frame(get_tree(), "underground-dig-progress")
	if not _check(dig_capture.is_empty(), dig_capture):
		return
	if not _check(get_viewport().gui_get_focus_owner() == _ug.dig_button, "real dig click did not focus button"):
		return
	await _key(KEY_TAB)
	if not _check(not _ug.visible, "Tab after a focused click did not close the underground"):
		return
	if not _check(GrusBridge.set_sim_speed(20.0), "could not restore the underground 20x clock"):
		return

	# Pause over the cut-away: nothing digs or sells, and Resume returns to it.
	await _key(KEY_TAB)
	await _click(_main.pause_button)
	if not await _wait(func(): return str(_main.get("_session_phase")) == "Paused", 3.0,
			"the pause button over the underground did not pause"):
		return
	await _settle()
	var paused: Dictionary = GrusBridge.underground_snapshot()
	if not _check(_ug.visible and (_session.get_node("Pause") as Control).visible \
			and paused.excavating and float(paused.progress) > 0.0 and int(paused.depth) == 0,
			"L1 was not paid and in progress under the pause screen"):
		return
	var paused_dig_error := _dig_error("paused L1 dig")
	if not _check(paused_dig_error.is_empty(), paused_dig_error):
		return
	var pause_capture := await SmokeHelpers.capture_frame(get_tree(), "pause")
	if not _check(pause_capture.is_empty(), pause_capture):
		return
	var paused_stock := _stock()
	var paused_revision: int = GrusBridge.command_feedback_revision()
	for _frame in 12:
		await get_tree().physics_frame
	if not _check(GrusBridge.underground_snapshot() == paused and _stock() == paused_stock \
			and _ug.dig_button.disabled,
			"pause failed to freeze the dig or the dig button"):
		return
	await _click(_ug.dig_button)
	await _click(_card("Shelter"))
	if not _check(GrusBridge.command_feedback_revision() == paused_revision and _stock() == paused_stock \
			and _ug.armed_kind() == "",
			"a paused click queued, spent or armed a room"):
		return
	await _key(KEY_TAB)
	if not _check(_ug.visible, "Tab left the underground while paused"):
		return
	await _key(KEY_ESCAPE)
	if not await _wait(func(): return str(_main.get("_session_phase")) == "Playing", 3.0,
			"Esc did not resume"):
		return
	if not _check(_ug.visible, "resuming did not come back to the underground"):
		return
	await _key(KEY_ESCAPE)
	if not _check(not _ug.visible and str(GrusBridge.session_snapshot().phase) == "Playing",
			"Esc did not close the underground"):
		return

	_track_deposits = true
	_last_stock = _stock()
	# Derive sources from live explored views, never fixture cells or ids.
	var scraps: Array[Node3D] = []
	var coals: Array[Node3D] = []
	for source in get_tree().get_nodes_in_group("resource_views"):
		if not source.is_visible_in_tree():
			continue
		if str(source.get_meta("resource_kind", "")) == "Scrap":
			scraps.append(source)
		elif str(source.get_meta("resource_kind", "")) == "Coal":
			coals.append(source)
	# The starting ring's vision band exposes more deposits than the bare
	# base did (the near-base sources plus exterior ones inside the band):
	# the journey needs the three nearest explored Scrap sources and the
	# nearest explored Coal source to the idle Workers, never a fixture
	# census copied into the test.
	var nearest_worker_distance := func(source: Node3D) -> float:
		var nearest := INF
		for worker_view in workers:
			nearest = minf(nearest, source.global_position.distance_to(worker_view.global_position))
		return nearest
	scraps.sort_custom(func(a, b): return nearest_worker_distance.call(a) < nearest_worker_distance.call(b))
	coals.sort_custom(func(a, b): return nearest_worker_distance.call(a) < nearest_worker_distance.call(b))
	if not _check(scraps.size() >= 3 and coals.size() >= 1,
			"expected at least three explored Scrap and one Coal source, found %d/%d" % [scraps.size(), coals.size()]):
		return
	scraps.resize(3)
	coals.resize(1)
	var group_top_left := Vector2(INF, INF)
	var group_bottom_right := Vector2(-INF, -INF)
	for worker in workers:
		var screen_position: Vector2 = _main.camera.unproject_position(worker.global_position)
		group_top_left.x = minf(group_top_left.x, screen_position.x)
		group_top_left.y = minf(group_top_left.y, screen_position.y)
		group_bottom_right.x = maxf(group_bottom_right.x, screen_position.x)
		group_bottom_right.y = maxf(group_bottom_right.y, screen_position.y)
	await _drag(group_top_left - Vector2(4.0, 4.0), group_bottom_right + Vector2(4.0, 4.0),
		MOUSE_BUTTON_LEFT)
	if not _check(_main.selected_ids.size() == workers.size(),
			"worker control-group box selection omitted workers: %s" % [_main.selected_ids]):
		return
	await _key(KEY_1, true)
	# HPA-698 opening access: every gather click point stays clear of the HUD
	# at the authored framing, so this leg uses the default view directly —
	# no wheel zoom, and the source/worker targets and command path unchanged.
	var gather_click_points: Array = []
	for view in workers:
		gather_click_points.append(view.global_position)
	gather_click_points.append(coals[0].global_position)
	for view in scraps:
		gather_click_points.append(view.global_position)
	for point_view in gather_click_points:
		var clearance: float = SmokeHelpers.default_view_clearance(
			_main.camera, _main.get_node("HUD"), point_view)
		if not _check(clearance > 0.0,
				"gather target %s sits under the HUD at the authored framing (%.1f px clearance)" % [
					point_view, clearance]):
			return
	for index in workers.size():
		await _click_view(workers[index], MOUSE_BUTTON_LEFT)
		if not _check(_main.selected_ids == [int(workers[index].get_meta("unit_id"))], "worker UI selection failed"):
			return
		var source: Node3D = coals[0] if index == 0 else scraps[index - 1]
		var gather_revision: int = GrusBridge.command_feedback_revision()
		await _click_view(source, MOUSE_BUTTON_RIGHT)
		if not await _wait(func(): return GrusBridge.command_feedback_revision() > gather_revision,
				2.0, "real Gather never processed"):
			return
		var task: Dictionary = GrusBridge.unit_task_snapshot(int(workers[index].get_meta("unit_id")))
		if not _check(str(GrusBridge.command_feedback()) == "Command accepted for 1 unit(s)" \
				and int(task.get("source", -1)) == int(source.get_meta("resource_id")), "worker did not acquire Gather source: %s" % task):
			return

	await _key(KEY_TAB)
	if not await _wait(func(): return int(GrusBridge.underground_snapshot().depth) == 1, 5.0, "L1 never resumed"):
		return
	await _settle()
	var l1_idle_error := _dig_error("completed L1 dig")
	if not _check(l1_idle_error.is_empty() and _main.underground_button.badge_text == "1",
			"completed L1 dig did not restore the priced L2 row and depth badge: %s" % l1_idle_error):
		return
	if not _check(not _card("Shelter").disabled \
			and _card("Shelter").state == PictureCard.State.NORMAL and _card("Lab").disabled \
			and _card("Lab").state == PictureCard.State.LOCKED,
			"at L1 Shelter must be open and Lab locked"):
		return
	if not _check(_slot(1, 0).disabled and _slot(1, 0).tooltip_text == "Empty slot",
			"unarmed empty slot must be disabled and named"):
		return
	# Esc from a focused, armed card closes the screen and nothing else.
	await _click(_card("Shelter"))
	if not _check(_ug.armed_kind() == "Shelter" and _card("Shelter").state == PictureCard.State.SELECTED \
			and get_viewport().gui_get_focus_owner() == _card("Shelter"),
			"the Shelter card did not arm"):
		return
	await _key(KEY_ESCAPE)
	if not _check(not _ug.visible and str(GrusBridge.session_snapshot().phase) == "Playing",
			"focused Esc closed more than the underground"):
		return
	await _key(KEY_TAB)
	if not _check(_ug.visible and _ug.armed_kind() == "" \
			and _card("Shelter").state != PictureCard.State.SELECTED,
			"a room stayed armed across closing the underground"):
		return
	if not await _dig(2):
		return
	# Once the final dig's Coal is banked, move that worker to Scrap:
	# surplus Coal cannot fund the two cold-proof Barracks. The deposit
	# bound is the L3 price minus what the seeded treasury still covers
	# after everything spent so far — both read live, never re-typed.
	var l3_cost: Dictionary = GrusBridge.underground_snapshot().next_cost
	var coal_deposits_needed: int = int(l3_cost.coal) - (int(SEED_TREASURY.coal) - _spent_coal)
	if not await _wait(func(): return int(_stock().coal) >= int(l3_cost.coal) \
			and int(_deposits.coal) >= coal_deposits_needed, 5.0,
			"Coal gatherer did not fund L3"):
		return
	await _key(KEY_TAB)
	await _click_view(workers[0], MOUSE_BUTTON_LEFT)
	var retask_revision: int = GrusBridge.command_feedback_revision()
	await _click_view(scraps[0], MOUSE_BUTTON_RIGHT)
	if not await _wait(func(): return GrusBridge.command_feedback_revision() > retask_revision,
			2.0, "Coal worker did not retask to Scrap"):
		return
	await _key(KEY_TAB)
	if not await _dig(3):
		return
	await _settle()
	var snapshot: Dictionary = GrusBridge.underground_snapshot()
	if not _check(snapshot.levels.size() == 3, "wrong snapshot depth rows"):
		return
	for index in 3:
		var row: Dictionary = snapshot.levels[index]
		if not _check(int(row.level) == index + 1 and row.slots.size() == 4, "bad 1-based level/four-slot snapshot"):
			return
		for slot in 4:
			if not _check(str(row.slots[slot].kind) == "" and not bool(row.slots[slot].complete), "bad 0-based empty slot"):
				return
			var button := _slot(index + 1, slot)
			if not _check(button != null and str(button.get("kind")) == "" \
					and _ug.scroll.get_global_rect().encloses(button.get_global_rect()),
					"L%d slot %d is not an empty slot in full view" % [index + 1, slot]):
				return
	var l3_idle_error := _dig_error("completed L3 dig")
	if not _check(l3_idle_error.is_empty() \
			and _ug.scroll.get_global_rect().encloses(_ug.dig_button.get_global_rect()),
			"three levels and the dig row do not fit together: %s" % l3_idle_error):
		return

	# Fund Lab+Tap and two ordinary Barracks. Retire gatherers before exact
	# debit/no-spend checks so no real deposit can disguise a broken charge.
	# The deposit bound is the whole journey's Scrap price minus the seeded
	# treasury — every term live (catalogue prices plus the recorded dig
	# debits), never a re-typed total.
	var room_costs: Dictionary = _catalogue.underground.rooms
	var barracks_cost: Dictionary = _catalogue.buildings.Barracks
	var lab_rate := float(room_costs.Lab.research_per_second)
	var tap_heat := int(room_costs.GeothermalTap.heat_supply_base)
	var remaining_scrap := int(room_costs.Lab.scrap) + int(room_costs.GeothermalTap.scrap) + 2 * int(barracks_cost.scrap)
	var scrap_deposits_needed: int = _spent_scrap + remaining_scrap - int(SEED_TREASURY.scrap)
	if not await _wait(func(): return int(_stock().scrap) >= remaining_scrap \
			and int(_deposits.scrap) >= scrap_deposits_needed, 10.0,
			"Gather did not fund rooms and cold proof"):
		return
	await _key(KEY_TAB)
	await _key(KEY_1)
	if not _check(_main.selected_ids.size() == workers.size(),
			"worker control-group recall omitted workers: %s" % [_main.selected_ids]):
		return
	await _key(KEY_E)
	if not await _wait(func() -> bool:
			for retired_worker in workers:
				if str(GrusBridge.unit_task_snapshot(int(retired_worker.get_meta("unit_id"))).get("task", "")) != "Idle":
					return false
			return true,
			2.0, "retired gatherers did not all become Idle"):
		return
	await _settle()
	_track_deposits = false
	var gathered_scrap := int(_deposits.scrap)
	var gathered_coal := int(_deposits.coal)
	if not _check(gathered_scrap >= scrap_deposits_needed and gathered_coal >= coal_deposits_needed,
			"real deposits did not cover total shortfall"):
		return

	# Parallel real surface construction creates a 15/16 cold base. No
	# underground heat demand and no fabricated heat state are involved.
	var rc: Node3D = SmokeHelpers.building_view(get_tree(), 1)
	if not _check(rc != null and str(rc.get_meta("building_kind", "")) == "ResearchCenter",
			"Research Center view id 1 is missing for the cold proof"):
		return
	for index in 2:
		var worker: Node3D = workers[index]
		await _click_view(worker, MOUSE_BUTTON_LEFT)
		var before_barracks := _stock()
		var barracks_card: Button = _main.get_node("HUD/CityHud/BuildTray/BarracksButton")
		if not _check(GrusBridge.set_sim_speed(1.0), "could not slow the Barracks menu input"):
			return
		var barracks_menu_error: String = await SmokeHelpers.open_build_menu(get_tree(), barracks_card)
		if not _check(barracks_menu_error.is_empty(), barracks_menu_error):
			return
		await _click(barracks_card)
		if not _check(GrusBridge.set_sim_speed(20.0), "could not restore the underground 20x clock"):
			return
		# Scan immediately before the click: automatic staffing may reserve a
		# slot goal inside a candidate footprint at any fixed tick, so a scan
		# taken before the intervening awaits can be stale by click time.
		var anchor := SmokeHelpers.ring_anchor("Barracks", rc)
		if not _check(anchor.x >= 0, "no live placement candidate for cold proof"):
			return
		var before_count := get_tree().get_nodes_in_group("building_views").size()
		var before_ids := SmokeHelpers.building_ids(get_tree())
		SmokeHelpers.push_mouse_click(get_tree(), _main.camera.unproject_position(
			Vector3(anchor.x + 0.25, 0.0, anchor.y + 0.25)), MOUSE_BUTTON_LEFT)
		var paid_barracks_id := await SmokeHelpers.wait_new_building_id(get_tree(),
			before_ids, "Barracks", anchor, 240, 2.0)
		if not _check(paid_barracks_id > 0 \
				and get_tree().get_nodes_in_group("building_views").size() == before_count + 1,
				"real Barracks placement failed"):
			return
		if not _check(int(_stock().scrap) == int(before_barracks.scrap) - int(barracks_cost.scrap),
				"Barracks was not paid exactly once"):
			return
		_spent_scrap += int(barracks_cost.scrap)

	await _key(KEY_TAB)
	await _click(_card("Lab"))
	if not _check(_ug.armed_kind() == "Lab" and _card("Lab").state == PictureCard.State.SELECTED,
			"Lab did not arm"):
		return
	var hover: Control = _ug.get_node("HoverCard")
	var lab: Dictionary = room_costs.Lab
	var title: String = (hover.get("title") as Label).text
	var facts: Array = (hover.get("stats") as Dictionary).values()
	if not _check(hover.visible and title == HudHelpers.local_name("Lab") \
			and facts == [str(int(lab.min_level)), str(int(lab.seconds)), Facts.rate_text(lab.output)],
			"the armed Lab card does not show what it gives: %s %s" % [title, facts]):
		return
	var disabled_before := _stock()
	var disabled_revision: int = GrusBridge.command_feedback_revision()
	var selected_before: Array = _main.selected_ids.duplicate()
	# All eight disabled clicks dispatch synchronously back to back — a
	# disabled Button ignores them, so no settle is needed between pushes.
	# Fewer render-frame waits keeps the sim-time cost of this sweep flat
	# even on a slow runner, where each awaited frame burns 20x sim time.
	for level in [1, 2]:
		for slot in 4:
			var button := _slot(level, slot)
			var requires := "%s requires L%d" % [HudHelpers.local_name("Lab"), int(lab.min_level)]
			if not _check(button.disabled and not button.get("eligible") \
					and button.tooltip_text == requires and button.accessibility_name == requires,
					"Lab armed shallow slot is not locked and explained: %s" % button.tooltip_text):
				return
			SmokeHelpers.push_mouse_click(get_tree(), button.get_global_rect().get_center(), MOUSE_BUTTON_LEFT)
	await _settle()
	if not _check(_stock() == disabled_before and GrusBridge.command_feedback_revision() == disabled_revision \
			and _main.selected_ids == selected_before, "disabled slot click queued, spent or leaked to battlefield"):
		return
	for level in [1, 2]:
		for slot in 4:
			if not _check(str(_slot_state(level, slot).kind) == "", "disabled shallow target built a room"):
				return
	if not _check(not _slot(3, 2).disabled and _slot(3, 2).get("eligible"),
			"armed L3 slot is not offered"):
		return
	await _click(_card("Lab"))
	if not _check(_ug.armed_kind() == "" and _slot(3, 2).disabled and not _slot(3, 2).get("eligible"),
			"pressing the armed card again did not discharge it"):
		return
	await _click(_card("Lab"))
	if not _check(_ug.armed_kind() == "Lab" and not _slot(3, 0).disabled, "L3 did not enable Lab target"):
		return
	var before_lab := _stock()
	if not await _purchase(_slot(3, 0), room_costs.Lab):
		return
	if not _check(_stock().scrap == before_lab.scrap - int(room_costs.Lab.scrap) \
			and _stock().coal == before_lab.coal \
			and str(_slot_state(3, 0).kind) == "Lab" and not bool(_slot_state(3, 0).complete),
			"Lab did not charge once at L3/slot0 and start construction"):
		return
	if not _check(_slot_shows_building(3, 0, "Lab"), "building Lab slot shows no progress"):
		return
	var construction_capture := await SmokeHelpers.capture_frame(get_tree(), "underground-construction")
	if not _check(construction_capture.is_empty(), construction_capture):
		return
	if not _check(not bool(_slot_state(3, 0).complete),
			"Lab completed before its construction frame"):
		return
	await _click(_card("Shelter"))
	if not _check(not _slot(1, 0).disabled and _slot(3, 0).disabled \
			and _slot(3, 0).tooltip_text == HudHelpers.local_name("Lab"),
			"Shelter failed to re-enable L1 or the occupied Lab slot lost its name"):
		return
	# Blank-space shielding: clicks must neither deselect nor issue
	# contextual orders even with a selected worker behind the screen.
	await _click_at(Vector2(70, 420), MOUSE_BUTTON_LEFT)
	await _click_at(Vector2(70, 420), MOUSE_BUTTON_RIGHT)
	if not _check(_main.selected_ids == selected_before and GrusBridge.command_feedback_revision() == disabled_revision + 1,
			"underground mouse shielding failed"):
		return

	if not await _wait(func(): return bool(_slot_state(3, 0).complete) \
			and int(GrusBridge.economy_snapshot().heat_demand) == 16, 8.0, "Lab/Barracks never completed"):
		return
	await _settle()
	if not _check(_slot_shows_output(3, 0, "Lab"), "completed Lab slot does not show its output"):
		return
	var cold: Dictionary = GrusBridge.economy_snapshot()
	var cold_rate := float(GrusBridge.research_snapshot().rate_per_second)
	if not _check(int(cold.heat_supply) == 15 and float(cold.surface_efficiency) < 1.0 \
			and absf(cold_rate - (base_rate * float(cold.surface_efficiency) + lab_rate)) < 0.0001,
			"Lab research was cold-scaled instead of additive"):
		return

	await _click(_card("GeothermalTap"))
	if not _check(_card("GeothermalTap").state == PictureCard.State.SELECTED \
			and _slot(3, 1).get("eligible"), "the Tap did not arm"):
		return
	var before_tap := _stock()
	if not await _purchase(_slot(3, 1), room_costs.GeothermalTap):
		return
	if not _check(_stock().scrap == before_tap.scrap - int(room_costs.GeothermalTap.scrap) \
			and _stock().coal == before_tap.coal \
			and str(_slot_state(3, 1).kind) == "GeothermalTap" and not bool(_slot_state(3, 1).complete),
			"Tap did not charge exactly once at L3/slot1"):
		return
	if not _check(_slot_shows_building(3, 1, "GeothermalTap"), "building Tap slot shows no progress"):
		return
	if not await _wait(func(): return bool(_slot_state(3, 1).complete), 6.0, "Tap did not complete"):
		return
	await _settle()
	if not _check(_slot_shows_output(3, 1, "GeothermalTap"),
			"completed Geothermal Tap slot does not show its output"):
		return
	var warm: Dictionary = GrusBridge.economy_snapshot()
	if not _check(int(warm.heat_supply) == int(cold.heat_supply) + tap_heat and int(warm.heat_demand) == 16 \
			and is_equal_approx(float(warm.surface_efficiency), 1.0) \
			and is_equal_approx(float(GrusBridge.research_snapshot().rate_per_second), base_rate + lab_rate),
			"L3 Tap did not add its catalogue supply or warm Lab rate lost its additive share"):
		return
	var rooms_capture := await SmokeHelpers.capture_frame(get_tree(), "underground-l3")
	if not _check(rooms_capture.is_empty(), rooms_capture):
		return

	if not _check(GrusBridge.set_sim_speed(1.0), "could not slow the nine-level probe"):
		return
	await _settle()
	if not await _nine_level_leg():
		return
	if not _check(GrusBridge.set_sim_speed(20.0),
			"could not restore the underground 20x clock"):
		return
	await _settle()
	var final_stock := _stock()
	# Expected totals rebuild from the recorded dig debits plus catalogue
	# room/barracks prices — retuning changes both sides together.
	var expected_scrap := int(room_costs.Lab.scrap) + int(room_costs.GeothermalTap.scrap) \
			+ 2 * int(barracks_cost.scrap)
	var expected_coal := 0
	for dig_cost in _dig_costs:
		expected_scrap += int(dig_cost.scrap)
		expected_coal += int(dig_cost.coal)
	if not _check(_spent_scrap == expected_scrap and _spent_coal == expected_coal \
			and int(final_stock.food) == int(SEED_TREASURY.food) \
			and int(final_stock.crystals) == int(SEED_TREASURY.crystals),
			"wrong purchases or unrelated currency mutation"):
		return
	var margin := float(GrusBridge.wave_snapshot().seconds_remaining)
	if not _check(SmokeHelpers.no_launched_wave_error("underground journey").is_empty() \
			and margin >= MARGIN_FLOOR_S,
			"underground journey left under %ds prep margin for its own tail" % int(MARGIN_FLOOR_S)):
		return

	# An unaffordable deeper dig takes the real rejection/feedback route.
	if not await _purchase(_ug.dig_button, GrusBridge.underground_snapshot().next_cost, false):
		return
	if not _check(_stock() == final_stock and not bool(GrusBridge.underground_snapshot().excavating) \
			and not (_ug.dig_button.get("_bar") as ProgressBar).visible \
			and int(GrusBridge.economy_snapshot().last_reject_code) == INSUFFICIENT_RESOURCES,
			"rejected deeper dig spent, started or lost typed InsufficientResources"):
		return
	# Restart from the pause screen over the cut-away, with a room still armed.
	if not _check(_ug.armed_kind() == "GeothermalTap", "the armed room was lost before Restart"):
		return
	var wave_error := SmokeHelpers.no_launched_wave_error("underground smoke before Restart")
	if not _check(wave_error.is_empty(), wave_error):
		return
	await _click(_main.pause_button)
	if not await _wait(func(): return str(_main.get("_session_phase")) == "Paused", 3.0,
			"pause before Restart failed"):
		return
	await _click(_session.restart_button)
	await _click(_session.confirm_yes)
	if not await _wait(func(): return str(GrusBridge.session_snapshot().phase) == "Start" \
			and int(GrusBridge.underground_snapshot().depth) == 0, 3.0, "Restart left stale underground depth"):
		return
	await _settle()
	if not _check(not bool(GrusBridge.underground_snapshot().excavating) \
			and GrusBridge.underground_snapshot().levels.is_empty() and _stock() == SEED_TREASURY,
			"Restart did not clear jobs/levels/treasury"):
		return
	if not _check(not _ug.visible and _ug.armed_kind() == "",
			"Restart left the underground open or a room armed"):
		return
	await _click(_session.start_button)
	await _key(KEY_TAB)
	if not _check(_ug.visible and _slot(1, 0) == null and _main.underground_button.badge_text == "0",
			"the fresh match still shows old rooms"):
		return
	GrusBridge.set_sim_speed(1.0)
	print("GRUS_UNDERGROUND_SMOKE_OK gathered_scrap=%d gathered_coal=%d paid_scrap=%d paid_coal=%d cold_rate=%.4f heat_delta=%d margin_s=%.2f elapsed_ms=%d" % [
		gathered_scrap, gathered_coal, _spent_scrap, _spent_coal, cold_rate, tap_heat, margin, Time.get_ticks_msec() - _started_ms])
	await _main.request_quit()

func _slot_shows_building(level: int, slot: int, kind: String) -> bool:
	var button := _slot(level, slot)
	return str(button.get("kind")) == kind and not button.get("complete") \
		and (button.get("_bar") as ProgressBar).is_visible_in_tree() \
		and (button.get("_time") as Control).is_visible_in_tree() \
		and not (button.get("_chip") as Control).visible \
		and button.tooltip_text == HudHelpers.local_name(kind)

func _slot_shows_output(level: int, slot: int, kind: String) -> bool:
	var button := _slot(level, slot)
	var chip := button.get("_chip") as Control
	return str(button.get("kind")) == kind and button.get("complete") \
		and not (button.get("_bar") as ProgressBar).visible and chip.is_visible_in_tree() \
		and str(chip.get("text")) == Facts.amount_text(_slot_state(level, slot).output) \
		and button.tooltip_text == HudHelpers.local_name(kind)
