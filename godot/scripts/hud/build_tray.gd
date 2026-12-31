extends Control

## The tray at the bottom right: City and Defense build cards on their tabs, or
## a selected producer's training cards with City and Defense beside them.

signal build_pressed(kind: String)
signal train_pressed(kind: String)
signal tab_pressed
## The card under the pointer, "" once it leaves.
signal hovered(kind: String)
## One city-wide Wall/Gate reinforcement intent; the controller commands the
## bridge.
signal reinforce_pressed

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const PictureCard := preload("res://scripts/hud/picture_card.gd")
const Chip := preload("res://scripts/hud/chip.gd")

const TABS := {
	"city": {"kinds": ["Bunkhouse", "Depot", "Barracks", "CoalFurnace"],
		"dock": Rect2(840, 596, 438, 116), "first_card": 850.0, "step": 104.0},
	"defense": {"kinds": ["Wall", "Gate", "GunTurret", "FlameTower", "CrystalLance"],
		"dock": Rect2(770, 596, 506, 116), "first_card": 776.0, "step": 100.0},
}
const TRAINING_RIGHT := 1092.0
const CARD_Y := 590.0

var tab := "city"
## The selected, finished producer's kind, or "".
var producer := ""

var city_tab := Button.new()
var defense_tab := Button.new()
var city_button := RoundButton.new()
var defense_button := RoundButton.new()
var reinforce_button := RoundButton.new()
var reinforce_price := Chip.new()
var build_cards := {}
var train_cards := {}

var _producer_id := -1
## A tab opened while a producer is selected.
var _browsing := false
var _dock := Panel.new()
var _buildings: Dictionary = {}
var _units: Dictionary = {}
var _research_target := 1.0
var _tab_styles := {}
## The reinforcement read's step, last step and next price row (empty after
## the last step, and until the first snapshot arrives).
var _reinforce_level := 0
var _reinforce_max := 3
var _reinforce_cost := {}
var _reinforce_arrow: ReinforceArrow

func setup(catalogue: Dictionary) -> void:
	_buildings = catalogue.get("buildings", {})
	_units = catalogue.get("units", {})
	var research: Dictionary = catalogue.get("research", {})
	_research_target = maxf(float(research.get("target_points", 0)), 1.0)
	_dock.name = "Dock"
	_dock.add_theme_stylebox_override("panel", HudStyle.dock_box())
	add_child(_dock)
	_tab_styles = {true: HudStyle.tab_box(true), false: HudStyle.tab_box(false)}
	_build_tab(city_tab, "CityTab", "city", "Bunkhouse")
	_build_tab(defense_tab, "DefenseTab", "defense", "GunTurret")
	_build_round(city_button, "CityButton", "city", "Bunkhouse", HudStyle.Family.BROWN, 1112.0)
	_build_round(defense_button, "DefenseButton", "defense", "GunTurret",
		HudStyle.Family.RUST, 1194.0)
	_build_reinforce()
	for tab_name: String in TABS:
		var row: Dictionary = TABS[tab_name]
		var kinds: Array = row["kinds"]
		for i in kinds.size():
			var kind: String = kinds[i]
			var card := _build_card(kind)
			card.family = HudStyle.family_for_kind(kind)
			card.pressed.connect(build_pressed.emit.bind(kind))
			var required := int(_buildings[kind].get("unlock_points", 0))
			if required > 0:
				card.badge_text = "%d%%" % roundi(required * 100.0 / _research_target)
				card.badge_icon = HudHelpers.icon_for_kind("status", "ResearchProgress")
			HudLayout.pin(card, HudLayout.BOTTOM_RIGHT,
				Rect2(row["first_card"] + i * row["step"], CARD_Y, 96, 118))
			build_cards[kind] = card
	for kind: String in _units:
		var card := _build_card(kind)
		card.family = HudStyle.Family.UNIT
		var target := str(_units[kind].get("counter_target", ""))
		if target != "":
			card.counter_art = HudHelpers.icon_for_kind("units", target)
		card.pressed.connect(train_pressed.emit.bind(kind))
		train_cards[kind] = card
	_retranslate()
	_layout()

## The selection's finished producer, or "" with id -1. A new selection shows
## its training cards again, unless a building is in hand: a selected site can
## finish while its player places the next one, and the armed card must stay.
func set_producer(kind: String, id: int, placing := false) -> void:
	if kind == producer and id == _producer_id:
		return
	producer = kind
	_producer_id = id
	_browsing = placing and kind != ""
	_layout()

## Pressing the open tab again returns to the training cards.
func open_tab(tab_name: String) -> void:
	if producer != "" and _browsing and tab_name == tab:
		_browsing = false
	else:
		tab = tab_name
		_browsing = producer != ""
	_layout()
	tab_pressed.emit()

## Esc: back from a tab to the training cards. False when there was no tab to
## leave.
func close_tab() -> bool:
	if producer == "" or not _browsing:
		return false
	_browsing = false
	_layout()
	return true

func reset() -> void:
	tab = "city"
	producer = ""
	_producer_id = -1
	_browsing = false
	_layout()

## "city", "defense" or "training".
func showing() -> String:
	return "training" if producer != "" and not _browsing else tab

## The tray's left edge on the 1280 wide canvas.
func left_edge() -> float:
	if showing() == "training":
		return _dock_rect().position.x
	return (TABS[tab]["dock"] as Rect2).position.x - 66.0

func refresh(economy: Dictionary, research_points: float, placement_kind: String) -> void:
	for kind: String in build_cards:
		var card: PictureCard = build_cards[kind]
		var entry: Dictionary = _buildings[kind]
		card.set_costs(entry, economy)
		var locked := research_points < float(entry.get("unlock_points", 0))
		card.disabled = locked
		card.state = PictureCard.State.LOCKED if locked \
				else PictureCard.State.SELECTED if kind == placement_kind \
				else PictureCard.State.NORMAL
	for kind: String in train_cards:
		(train_cards[kind] as PictureCard).set_costs(_units[kind], economy)
	# Short of the next step's Scrap: grey disc, red price, still clickable so
	# the refusal names what is missing — the Analyze button's shape. After the
	# last step the whole button reads green: the mockup's GOOD disc, green
	# badge border and ring, no price, no press.
	var finished := _reinforce_cost.is_empty()
	var affordable := int(economy.get("scrap", 0)) >= int(_reinforce_cost.get("scrap", 0))
	reinforce_button.greyed = not affordable
	reinforce_button.family = HudStyle.Family.GOOD if finished \
			else HudStyle.family_for_kind("Wall") if affordable else HudStyle.Family.OFF
	reinforce_price.tone = Chip.Tone.NORMAL if affordable else Chip.Tone.SHORT
	# The arrow's colour rides the same affordability read as the chip's SHORT
	# tone; its setter queues the redraw, so the tint cannot lag the price.
	_reinforce_arrow.short = not affordable

## The controller's per-tick reinforcement read. The snapshot carries every
## number: the ring fills by a third per step, the badge shows the step, and
## after the last step the ring is full and green with the green disc and
## badge border, no price — passive, because `disabled` would grey out the
## finished button.
func refresh_reinforcement(snapshot: Dictionary) -> void:
	_reinforce_level = int(snapshot.get("level", 0))
	_reinforce_max = maxi(int(snapshot.get("max_level", 3)), 1)
	_reinforce_cost = snapshot.get("cost", {})
	var last := _reinforce_cost.is_empty()
	reinforce_button.ring_ratio = _reinforce_level / float(_reinforce_max)
	reinforce_button.ring_color = HudStyle.GREEN if last else HudStyle.CYAN
	reinforce_button.badge_color = HudStyle.GREEN if last else HudStyle.CYAN
	reinforce_button.badge_text = str(_reinforce_level)
	reinforce_button.passive = last
	reinforce_price.text = str(int(_reinforce_cost.get("scrap", 0)))
	_update_reinforce_visibility()

## The button rides the Defense tab; its price chip and arrow ride the steps
## that remain.
func _update_reinforce_visibility() -> void:
	reinforce_button.visible = showing() == "defense"
	var open := reinforce_button.visible and not _reinforce_cost.is_empty()
	reinforce_price.visible = open
	_reinforce_arrow.visible = open

## A double-click's second press must not land on a row that just replaced the
## one under the pointer. Training cards are left out: more clicks queue more.
func is_menu_click_target(at: Vector2) -> bool:
	var targets: Array = [city_tab, defense_tab, city_button, defense_button,
		reinforce_button]
	targets.append_array(build_cards.values())
	return targets.any(func(control: Control) -> bool:
		return control.is_visible_in_tree() and control.get_global_rect().has_point(at))

## Anywhere on the tray: its dock, tabs, buttons or cards.
func covers(at: Vector2) -> bool:
	return _dock.get_global_rect().has_point(at) or is_menu_click_target(at) \
			or (reinforce_price.visible and reinforce_price.get_global_rect().has_point(at))

## The reinforcement button's and price chip's global rects while the Defense
## tab shows them: the hint (pill, cross, reason) is drawn after the tray, so
## a pointer beside them can still park it on top. The button's rect grows to
## its focus ring, which also covers the progress ring and step badge.
func reinforce_rects() -> Array[Rect2]:
	var rects: Array[Rect2] = []
	if reinforce_button.is_visible_in_tree():
		rects.append(reinforce_button.get_global_rect().grow(9.0))
	if reinforce_price.is_visible_in_tree():
		rects.append(reinforce_price.get_global_rect())
	return rects

func _trainable() -> Array:
	return train_cards.keys().filter(func(kind: String) -> bool:
		return str(_units[kind].get("producer", "")) == producer)

func _dock_rect() -> Rect2:
	if showing() != "training":
		return TABS[tab]["dock"]
	var width := 16.0 + _trainable().size() * 114.0 - 18.0 + 24.0
	return Rect2(TRAINING_RIGHT - width, 596, width, 116)

func _layout() -> void:
	var shown := showing()
	var dock := _dock_rect()
	HudLayout.pin(_dock, HudLayout.BOTTOM_RIGHT, dock)
	var tabbed := shown != "training"
	# A button about to hide hands keyboard focus to its counterpart.
	var heir: Button = null
	var ring_hidden := false
	for pair: Array in [[city_tab, city_button], [defense_tab, defense_button]]:
		var leaving: Button = pair[1] if tabbed else pair[0]
		if leaving.has_focus():
			heir = pair[0] if tabbed else pair[1]
			ring_hidden = not leaving.has_focus(true)
	for button: Button in [city_tab, defense_tab]:
		button.visible = tabbed
	city_button.visible = not tabbed
	defense_button.visible = not tabbed
	if heir != null:
		heir.grab_focus(ring_hidden)
	if tabbed:
		_place_tab(city_tab, tab == "city", dock.position.x, 596.0)
		_place_tab(defense_tab, tab == "defense", dock.position.x, 652.0)
	for kind: String in build_cards:
		(build_cards[kind] as Control).visible = (TABS.get(shown, {}) as Dictionary) \
				.get("kinds", []).has(kind)
	var trainable := _trainable() if shown == "training" else []
	for kind: String in train_cards:
		var card: Control = train_cards[kind]
		card.visible = trainable.has(kind)
		if card.visible:
			HudLayout.pin(card, HudLayout.BOTTOM_RIGHT,
				Rect2(dock.position.x + 16.0 + trainable.find(kind) * 114.0, CARD_Y, 96, 118))
	_update_reinforce_visibility()
	# A card that vanished under the pointer never reports leaving.
	hovered.emit("")

func _place_tab(button: Button, open: bool, dock_x: float, y: float) -> void:
	var width := 66.0 if open else 58.0
	for state in ["normal", "hover", "pressed"]:
		button.add_theme_stylebox_override(state, _tab_styles[open])
	HudLayout.pin(button, HudLayout.BOTTOM_RIGHT, Rect2(dock_x - width, y, width, 52))

func _build_tab(button: Button, node_name: String, tab_name: String, picture: String) -> void:
	button.name = node_name
	button.theme = HudStyle.tooltip_theme()
	button.add_theme_stylebox_override("focus", StyleBoxEmpty.new())
	button.pressed.connect(open_tab.bind(tab_name))
	button.focus_entered.connect(button.queue_redraw)
	var icon := TextureRect.new()
	icon.name = "Picture"
	icon.texture = HudStyle.kind_art(picture)
	icon.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	icon.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	icon.stretch_mode = TextureRect.STRETCH_KEEP_ASPECT_CENTERED
	icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	icon.position = Vector2(7, 3)
	icon.size = Vector2(48, 46)
	button.add_child(icon)
	button.draw.connect(func() -> void:
		if button.has_focus(true):
			button.draw_rect(Rect2(Vector2(3, 3), button.size - Vector2(3, 6)),
				HudStyle.FOCUS, false, 2.0))
	add_child(button)

func _build_round(button: RoundButton, node_name: String, tab_name: String, picture: String,
		family: HudStyle.Family, x: float) -> void:
	button.name = node_name
	button.diameter = 72.0
	button.art = HudStyle.kind_art(picture)
	button.art_scale = 0.7
	button.family = family
	button.pressed.connect(open_tab.bind(tab_name))
	add_child(button)
	HudLayout.pin(button, HudLayout.BOTTOM_RIGHT, Rect2(x, 602, 72, 72))

func _build_card(kind: String) -> PictureCard:
	var card := PictureCard.new()
	card.name = "%sButton" % kind
	card.art = HudStyle.kind_art(kind)
	card.mouse_entered.connect(hovered.emit.bind(kind))
	card.mouse_exited.connect(hovered.emit.bind(""))
	card.visible = false
	add_child(card)
	return card

## The city-wide reinforcement: a round Wall button above the Defense tab's
## cards at its pinned mockup rect, with a Scrap price chip and a green arrow
## while a step remains. The step table stays in Rust; the snapshot drives
## every number.
func _build_reinforce() -> void:
	reinforce_button.name = "ReinforceButton"
	reinforce_button.diameter = 60.0
	reinforce_button.art = HudStyle.kind_art("Wall")
	reinforce_button.art_scale = 0.66
	reinforce_button.ring_ratio = 0.0
	reinforce_button.badge_text = "0"
	reinforce_button.make_tip = _no_tip
	reinforce_button.pressed.connect(reinforce_pressed.emit)
	reinforce_button.mouse_entered.connect(hovered.emit.bind(HudHelpers.REINFORCE_KIND))
	reinforce_button.mouse_exited.connect(hovered.emit.bind(""))
	add_child(reinforce_button)
	HudLayout.pin(reinforce_button, HudLayout.BOTTOM_RIGHT, Rect2(784, 496, 60, 60))
	reinforce_price.name = "ReinforcePrice"
	reinforce_price.icon = HudHelpers.icon_for_kind("resources", "scrap")
	reinforce_price.visible = false
	add_child(reinforce_price)
	HudLayout.pin(reinforce_price, HudLayout.BOTTOM_RIGHT, Rect2(780, 566, 70, 24))
	_reinforce_arrow = ReinforceArrow.new()
	_reinforce_arrow.name = "ReinforceArrow"
	_reinforce_arrow.visible = false
	add_child(_reinforce_arrow)
	HudLayout.pin(_reinforce_arrow, HudLayout.BOTTOM_RIGHT, Rect2(818, 530, 16, 14))

## The next step's arrow over the reinforce button: a black-outlined upward
## arrow with a stem, green while affordable, greyscale when Scrap is short —
## drawn as a vector shape like the research track's growth warning so
## RoundButton stays untouched. `short` is the one affordability fact the
## drawing reads; setting it queues the redraw, so the tint is never stale.
class ReinforceArrow extends Control:
	var short := false:
		set(value):
			if value != short:
				short = value
				queue_redraw()

	func _init() -> void:
		mouse_filter = Control.MOUSE_FILTER_IGNORE

	func _draw() -> void:
		var tint := HudStyle.GREEN
		if short:
			tint.s = 0.0
		var points := PackedVector2Array([Vector2(8, 0), Vector2(16, 7), Vector2(11.5, 7),
			Vector2(11.5, 14), Vector2(4.5, 14), Vector2(4.5, 7), Vector2(0, 7)])
		draw_colored_polygon(points, tint)
		points.append(points[0])
		draw_polyline(points, Color("06140b"), 1.5, true)

## The reinforcement page lives on the hover card, which opens at once on the
## pointer's arrival; a hidden control replaces the button's plain tooltip,
## which would pop up beside it.
func _no_tip() -> Control:
	var tip := Control.new()
	tip.visible = false
	return tip

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not build_cards.is_empty():
		_retranslate()

func _retranslate() -> void:
	for cards: Dictionary in [build_cards, train_cards]:
		for kind: String in cards:
			(cards[kind] as PictureCard).set_hover_name(HudHelpers.local_name(kind), false)
	for button: Button in [city_tab, city_button]:
		button.tooltip_text = tr("City")
		button.accessibility_name = button.tooltip_text
	for button: Button in [defense_tab, defense_button]:
		button.tooltip_text = tr("Defense")
		button.accessibility_name = button.tooltip_text
	reinforce_button.set_hover_name(tr("Reinforce Walls and Gates"))
	reinforce_price.set_hover_name(tr("Scrap"))
