extends Control

## What is selected, in pictures: portraits, a worker's task, a site or a
## queue, the orders that fit, and an enemy's facts.

signal order_pressed(order: String)

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const PortraitCard := preload("res://scripts/hud/portrait_card.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const IconView := preload("res://scripts/hud/icon_view.gd")
const SiteView := preload("res://scripts/hud/site_view.gd")
const QueueView := preload("res://scripts/hud/queue_view.gd")

const UNIT_ORDER := ["Worker", "Guard", "Rifleman"]
const PORTRAIT_AT := Vector2(292, 560)
const COUNTER_AT := Vector2(572, 614)
const RALLY_AT := Vector2(768, 612)
const PIPS := 10

var portraits: Array[PortraitCard] = []
var attack_button := RoundButton.new()
var gather_button := RoundButton.new()
var stop_button := RoundButton.new()
var rally_button := RoundButton.new()
var site := SiteView.new()
var queue := QueueView.new()
var task_from := IconView.new()
var task_arrow := Control.new()
var task_to := IconView.new()
var carry := Control.new()
var enemy_health := Chip.new()
var enemy_damage := Chip.new()
var counters: Array[CounterBox] = []

var _units: Dictionary = {}
var _buildings: Dictionary = {}
var _producers: Array[String] = []
var _carry_limit := 0
var _carried := 0
## The tray's left edge: orders that would reach it move above the portraits.
var _right_limit := 774.0

func setup(catalogue: Dictionary) -> void:
	_units = catalogue.get("units", {})
	_buildings = catalogue.get("buildings", {})
	_producers = HudHelpers.producer_kinds(_units)
	_carry_limit = int(catalogue.get("carry_limit", 0))
	for i in 3:
		var card := PortraitCard.new()
		card.name = "Portrait%d" % i
		card.visible = false
		add_child(card)
		portraits.append(card)
	_build_task()
	_build_enemy()
	site.name = "Site"
	HudLayout.fill_screen(site)
	add_child(site)
	site.setup(int(catalogue.get("max_builders_per_site", 0)))
	queue.name = "Queue"
	HudLayout.fill_screen(queue)
	add_child(queue)
	queue.setup(catalogue)
	_build_orders()
	_retranslate()
	clear()

func set_right_limit(x: float) -> void:
	_right_limit = x

## `selection` is the controller's read of this frame:
## units [{kind, health}], task, task_resource, task_building,
## building (snapshot), building_health, enemy (unit stats).
func show_selection(selection: Dictionary, economy: Dictionary) -> void:
	var units: Array = selection.get("units", [])
	var building: Dictionary = selection.get("building", {})
	var enemy: Dictionary = selection.get("enemy", {})
	var shown := 0
	var orders: Array[RoundButton] = []
	var task := false
	var site_shown := false
	var queue_shown := false
	if not units.is_empty():
		shown = _show_units(units)
		var workers := units.any(func(unit: Dictionary) -> bool: return unit["kind"] == "Worker")
		var soldiers := units.any(func(unit: Dictionary) -> bool: return unit["kind"] != "Worker")
		if soldiers:
			orders.append(attack_button)
		if workers:
			orders.append(gather_button)
		orders.append(stop_button)
		if units.size() == 1 and workers:
			task = true
			_show_task(selection.get("task", {}), str(selection.get("task_resource", "")),
				str(selection.get("task_building", "")))
	elif not building.is_empty():
		shown = 1
		var kind := str(building.get("kind", ""))
		var friendly := int(building.get("team_id", -1)) == 1
		var complete := bool(building.get("complete", false))
		_show_portrait(0, "ConstructionSite" if not complete else kind, kind,
			float(selection.get("building_health", -1.0)), "", 150.0, not friendly)
		if friendly and not complete:
			site_shown = true
			site.show_site(building)
		elif friendly and _producers.has(kind):
			queue_shown = true
			queue.show_queue(building, economy)
	elif not enemy.is_empty():
		shown = 1
		var kind := str(enemy.get("kind", ""))
		var health := int(enemy.get("health", 0))
		var max_health := maxi(int(enemy.get("max_health", 0)), 1)
		_show_portrait(0, kind, kind, float(health) / max_health, "", 132.0, true)
		enemy_health.text = "%d/%d" % [health, max_health]
		enemy_damage.text = str(int(enemy.get("damage", 0)))
		_show_counters(kind)
	for i in range(shown, portraits.size()):
		portraits[i].visible = false
	for control: Control in [task_from, task_arrow, task_to, carry]:
		control.visible = control.visible and task
	site.visible = site_shown
	queue.visible = queue_shown
	var facing_enemy := units.is_empty() and building.is_empty() and not enemy.is_empty()
	enemy_health.visible = facing_enemy
	enemy_damage.visible = facing_enemy
	if not facing_enemy:
		for box in counters:
			box.visible = false
	_place_orders(orders, shown)
	rally_button.visible = queue_shown
	_place_queue()

func clear() -> void:
	show_selection({}, {})

## Armed orders glow; outside Playing they are disabled.
func set_armed(armed_order: String, playing: bool) -> void:
	for button: RoundButton in [attack_button, gather_button, stop_button, rally_button]:
		var armed: bool = button.get_meta("order") == armed_order
		var resting := HudStyle.Family.EMBER if button == rally_button else HudStyle.Family.SLATE
		button.family = HudStyle.Family.EMBER if armed else resting
		button.glow = RoundButton.Glow.EMBER if armed else RoundButton.Glow.NONE
		button.disabled = not playing

## One portrait per kind, with its count and mean health.
func _show_units(units: Array) -> int:
	var groups := {}
	for unit: Dictionary in units:
		var kind := str(unit["kind"])
		if not groups.has(kind):
			groups[kind] = []
		groups[kind].append(float(unit["health"]))
	var kinds := groups.keys()
	kinds.sort_custom(func(a: String, b: String) -> bool:
		return UNIT_ORDER.find(a) < UNIT_ORDER.find(b))
	var shown := mini(kinds.size(), portraits.size())
	for i in shown:
		var healths: Array = groups[kinds[i]]
		var total := 0.0
		for health: float in healths:
			total += health
		_show_portrait(i, kinds[i], kinds[i], total / healths.size(),
			str(healths.size()) if units.size() > 1 else "",
			132.0 if kinds.size() == 1 else 120.0, false)
	return shown

func _show_portrait(index: int, picture: String, kind: String, health: float,
		count: String, width: float, enemy: bool) -> void:
	var card := portraits[index]
	card.visible = true
	# Painted art, working pose for units as the mockup draws them.
	card.art = HudStyle.kind_art(picture, HudStyle.UNIT_KINDS.has(picture) and not enemy)
	card.health = health
	card.count_text = count
	card.enemy = enemy
	card.set_hover_name(tr("Enemy %s") % HudHelpers.local_name(kind) if enemy \
			else HudHelpers.local_name(kind))
	HudLayout.pin(card, HudLayout.BOTTOM_LEFT,
		Rect2(PORTRAIT_AT + Vector2(index * 128.0, 0), Vector2(width, 150)))

func _show_task(task: Dictionary, resource: String, building: String) -> void:
	var doing := str(task.get("task", ""))
	var from: Array = []
	var to: Array = []
	match doing:
		"ToSource", "Gathering":
			from = [HudHelpers.icon_for_kind("actions", "Gather"), tr("Gather")]
			if resource != "":
				to = [HudHelpers.icon_for_kind("resources", resource), HudHelpers.local_name(resource)]
		"ToDropoff":
			var carried := str(task.get("carry_kind", ""))
			from = [HudHelpers.icon_for_kind("resources", carried), HudHelpers.local_name(carried)]
			to = [HudStyle.kind_art("Depot"), tr("Depot")]
		"ToConstruction", "Constructing":
			if building != "":
				from = [HudStyle.kind_art(building), HudHelpers.local_name(building)]
		"Idle":
			from = [HudHelpers.icon_for_kind("status", "IdleWorkers"), tr("Idle")]
			if int(task.get("move_goal_x", -1)) >= 0:
				from = [HudHelpers.icon_for_kind("actions", "Move"), tr("Move")]
	_set_picture(task_from, from)
	_set_picture(task_to, to)
	task_arrow.visible = not from.is_empty() and not to.is_empty()
	carry.visible = doing in ["ToSource", "Gathering", "ToDropoff"]
	if not carry.visible:
		return
	var amount := int(task.get("carry_amount", 0))
	var carried := str(task.get("carry_kind", ""))
	if carried == "":
		carried = resource
	carry.tooltip_text = "%s %d/%d" % [
		HudHelpers.local_name(carried), amount, _carry_limit]
	carry.accessibility_name = carry.tooltip_text
	var filled := roundi(float(amount) / maxi(_carry_limit, 1) * PIPS)
	if filled != _carried:
		_carried = filled
		carry.queue_redraw()

func _set_picture(view: IconView, picture: Array) -> void:
	view.visible = not picture.is_empty()
	if view.visible:
		view.art = picture[0]
		view.set_hover_name(picture[1])

func _place_orders(orders: Array[RoundButton], portrait_count: int) -> void:
	for button: RoundButton in [attack_button, gather_button, stop_button]:
		button.visible = orders.has(button)
	if orders.is_empty():
		return
	var row := Vector2(440, 640) if portrait_count <= 1 \
			else Vector2(PORTRAIT_AT.x + portrait_count * 128.0 + 12.0, 642)
	var extra := get_viewport_rect().size.x - HudLayout.DESIGN.x
	if row.x + orders.size() * 68.0 - 6.0 > _right_limit + extra:
		row = Vector2(PORTRAIT_AT.x, 476)
	for i in orders.size():
		HudLayout.pin(orders[i], HudLayout.BOTTOM_LEFT, Rect2(row + Vector2(i * 68.0, 0), Vector2(62, 62)))

## A build tab opened from a producer reaches under its queue: lift it clear.
func _place_queue() -> void:
	var extra := get_viewport_rect().size.x - HudLayout.DESIGN.x
	var lift := 160.0 if RALLY_AT.x + 58.0 > _right_limit + extra else 0.0
	queue.offset_top = -lift
	queue.offset_bottom = -lift
	HudLayout.pin(rally_button, HudLayout.BOTTOM_LEFT,
		Rect2(RALLY_AT - Vector2(0, lift), Vector2(58, 58)))

func _show_counters(enemy_kind: String) -> void:
	var strong: Array[String] = []
	for entries: Dictionary in [_units, _buildings]:
		for kind: String in entries:
			if str(entries[kind].get("counter_target", "")) == enemy_kind:
				strong.append(kind)
	# Side by side, stacked when that would run into the tray.
	var extra := get_viewport_rect().size.x - HudLayout.DESIGN.x
	var stacked := COUNTER_AT.x + strong.size() * 84.0 - 6.0 > _right_limit + extra
	for i in counters.size():
		counters[i].visible = i < strong.size()
		if i < strong.size():
			counters[i].show_kind(strong[i])
			var step := Vector2(0, -98) if stacked else Vector2(84, 0)
			HudLayout.pin(counters[i], HudLayout.BOTTOM_LEFT,
				Rect2(COUNTER_AT + i * step, Vector2(78, 92)))

func _pin(control: Control, rect: Rect2) -> void:
	add_child(control)
	HudLayout.pin(control, HudLayout.BOTTOM_LEFT, rect)

func _build_orders() -> void:
	var keys := HudHelpers.physical_key_hints()
	var rows := [
		[attack_button, "AttackMoveButton", "attack_move", "AttackMove", str(keys["q"])],
		[gather_button, "GatherButton", "gather", "Gather", ""],
		[stop_button, "StopButton", "stop", "Stop", str(keys["e"])],
		[rally_button, "RallyButton", "rally", "Rally", ""],
	]
	for row: Array in rows:
		var button: RoundButton = row[0]
		button.name = row[1]
		button.set_meta("order", row[2])
		button.diameter = 62.0
		button.art = HudHelpers.icon_for_kind("actions", row[3])
		button.visible = false
		_pin(button, Rect2(440, 640, 62, 62))
		button.key_text = row[4]
		button.pressed.connect(order_pressed.emit.bind(row[2]))
	rally_button.diameter = 58.0
	rally_button.art_scale = 0.66
	rally_button.family = HudStyle.Family.EMBER
	HudLayout.pin(rally_button, HudLayout.BOTTOM_LEFT, Rect2(RALLY_AT, Vector2(58, 58)))

func _build_task() -> void:
	task_from.name = "TaskFrom"
	_pin(task_from, Rect2(440, 572, 46, 46))
	task_arrow.name = "TaskArrow"
	task_arrow.mouse_filter = Control.MOUSE_FILTER_IGNORE
	task_arrow.draw.connect(func() -> void:
		var shape := PackedVector2Array([Vector2(2, 6), Vector2(11, 6), Vector2(11, 1),
			Vector2(20, 10), Vector2(11, 19), Vector2(11, 14), Vector2(2, 14)])
		task_arrow.draw_colored_polygon(shape, HudStyle.TEXT)
		shape.append(shape[0])
		task_arrow.draw_polyline(shape, Color("0a1016"), 1.5, true))
	_pin(task_arrow, Rect2(490, 586, 22, 20))
	task_to.name = "TaskTo"
	_pin(task_to, Rect2(516, 570, 50, 50))
	carry.name = "CarryPips"
	carry.theme = HudStyle.tooltip_theme()
	carry.draw.connect(_draw_pips)
	_pin(carry, Rect2(572, 587, PIPS * 13 - 3, 18))

func _draw_pips() -> void:
	var item := carry.get_canvas_item()
	for i in PIPS:
		var pip := Rect2(i * 13, 0, 10, 18)
		if i < _carried:
			HudStyle.fill_texture(item, HudStyle.rounded(pip, 3.0), pip,
				HudStyle.gradient(PackedColorArray([Color("ffd69a"), HudStyle.AMBER])))
			HudStyle.plate(item, pip, 3.0, Color.TRANSPARENT, Color("6b8296"))
		else:
			HudStyle.plate(item, pip, 3.0, Color("0a1118"), Color("6b8296"))

func _build_enemy() -> void:
	enemy_health.name = "EnemyHealth"
	enemy_health.icon = HudHelpers.icon_for_kind("status", "Health")
	enemy_damage.name = "EnemyDamage"
	enemy_damage.icon = HudHelpers.icon_for_kind("actions", "AttackMove")
	for chip: Chip in [enemy_health, enemy_damage]:
		chip.chip_height = 40.0
		chip.font_size = 23
	_pin(enemy_health, Rect2(444, 572, 0, 40))
	_pin(enemy_damage, Rect2(444, 622, 0, 40))
	for i in 2:
		var box := CounterBox.new()
		box.name = "Counter%d" % i
		box.visible = false
		_pin(box, Rect2(COUNTER_AT, Vector2(78, 92)))
		counters.append(box)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not portraits.is_empty():
		_retranslate()

func _retranslate() -> void:
	attack_button.set_hover_name(tr("Attack-move"))
	gather_button.set_hover_name(tr("Gather"))
	stop_button.set_hover_name(tr("Stop"))
	rally_button.set_hover_name(tr("Rally"))
	enemy_health.set_hover_name(tr("Health"))
	enemy_damage.set_hover_name(tr("Damage"))
	for box in counters:
		box.retranslate()

## The green frame around a player kind that hits this enemy harder.
class CounterBox extends Control:
	var kind := ""
	var _box := HudStyle.counter_box()
	var _art: Texture2D

	func _init() -> void:
		theme = HudStyle.tooltip_theme()
		texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS

	func show_kind(shown: String) -> void:
		if shown != kind:
			kind = shown
			_art = HudStyle.kind_art(shown)
			retranslate()
			queue_redraw()

	func retranslate() -> void:
		if kind != "":
			tooltip_text = HudHelpers.local_name(kind)
			accessibility_name = tooltip_text

	func _draw() -> void:
		var item := get_canvas_item()
		_box.draw(item, Rect2(Vector2.ZERO, size))
		HudStyle.draw_art(item, _art, Rect2(Vector2.ZERO, size).grow(-6.0), false, 0.66, 3.0)
