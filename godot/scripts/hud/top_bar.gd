extends Control

## The bar that never leaves: resources, population, the furnace gauge, the
## research track, the next wave and pause.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const ResourcePill := preload("res://scripts/hud/resource_pill.gd")
const IconView := preload("res://scripts/hud/icon_view.gd")
const Gauge := preload("res://scripts/hud/gauge.gd")
const ResearchTrack := preload("res://scripts/hud/research_track.gd")
const WaveMedal := preload("res://scripts/hud/wave_medal.gd")

## Resource: the mockup's plate width. The pills follow each other from the left.
const PILLS := {"food": 72.0, "scrap": 76.0, "coal": 72.0, "crystals": 58.0}
const HEAT_BAR := Rect2(30, 15, 118, 22)

var research := ResearchTrack.new()
var wave := WaveMedal.new()
var pause_button := RoundButton.new()
var pills := {}
var population := ResourcePill.new()
var furnace := Gauge.new()
var heat_bar := ProgressBar.new()
var cold_chip := Chip.new()

var _furnace_icon := IconView.new()
var _demand_mark := ColorRect.new()
var _heat_supply := 0
var _heat_demand := 0
var _surface := 1.0
var _crystals := 0
var _cold := false
var _warm_fill := HudStyle.heat_fill_box(false)
var _cold_fill := HudStyle.heat_fill_box(true)

func setup(catalogue: Dictionary) -> void:
	for resource: String in PILLS:
		var pill := ResourcePill.new()
		pill.name = resource.capitalize()
		pill.setup(HudHelpers.icon_for_kind("resources", resource), PILLS[resource])
		_pin(pill, HudLayout.TOP_LEFT, Rect2(0, 10, 20.0 + PILLS[resource], 46))
		pills[resource] = pill
	_place_pills()
	population.name = "Population"
	population.setup(HudHelpers.icon_for_kind("status", "Population"), 100.0, 48.0)
	_pin(population, HudLayout.TOP_LEFT, Rect2(12, 62, 120, 48))
	_build_furnace()

	research.name = "Research"
	research.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pin(research, HudLayout.TOP, Rect2(ResearchTrack.ORIGIN, Vector2(576, 112)))
	research.setup(catalogue)
	wave.name = "Wave"
	wave.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_pin(wave, HudLayout.TOP_RIGHT, Rect2(WaveMedal.ORIGIN, Vector2(214, 204)))

	pause_button.name = "PauseButton"
	pause_button.diameter = 48.0
	pause_button.art = HudHelpers.icon_for_kind("actions", "Pause")
	pause_button.art_scale = 0.5
	_pin(pause_button, HudLayout.TOP_RIGHT, Rect2(1222, 14, 48, 48))
	_retranslate()

func refresh_economy(economy: Dictionary) -> void:
	for resource: String in pills:
		var pill := pills[resource] as ResourcePill
		var stock := int(economy.get(resource, 0))
		pill.set_amount(HudHelpers.compact(stock))
		# A compact figure keeps its exact number on hover.
		var named := HudHelpers.local_name(resource)
		pill.set_hover_name(named if stock < 10000
				else "%s %s" % [named, HudHelpers.format_int(stock)])
	_place_pills()
	_crystals = int(economy.get("crystals", 0))
	var used := int(economy.get("population_used", 0))
	var cap := int(economy.get("population_cap", 0))
	population.set_amount("%d/%d" % [used, cap], float(used) / maxf(cap, 1.0))
	_heat_supply = int(economy.get("heat_supply", 0))
	_heat_demand = int(economy.get("heat_demand", 0))
	_surface = float(economy.get("surface_efficiency", 1.0))
	# The larger of the two sits short of the gauge's end.
	heat_bar.max_value = maxf(maxi(_heat_supply, _heat_demand), 1) * 1.2
	heat_bar.value = _heat_supply
	_demand_mark.visible = _heat_demand > 0
	_demand_mark.position.x = HEAT_BAR.position.x \
			+ HEAT_BAR.size.x * _heat_demand / heat_bar.max_value - 1.5
	var cold := _surface < 1.0
	cold_chip.visible = cold
	if cold:
		cold_chip.text = "%d%%" % _surface_percent()
	if cold != _cold:
		_cold = cold
		heat_bar.add_theme_stylebox_override("fill", _cold_fill if cold else _warm_fill)
		_furnace_icon.art = HudHelpers.icon_for_kind("status", "SurfaceCold") if cold \
				else HudHelpers.icon_for_kind("resources", "heat")

func refresh_research(snapshot: Dictionary, playing: bool, core_available: bool) -> void:
	research.refresh(snapshot, _crystals, playing, core_available)

func _place_pills() -> void:
	var x := 12.0
	for resource: String in pills:
		var pill := pills[resource] as ResourcePill
		pill.offset_left = x
		pill.offset_right = x + pill.custom_minimum_size.x
		x = pill.offset_right + 6.0

## A real deficit must never read as a full 100%.
func _surface_percent() -> int:
	var percent := roundi(_surface * 100.0)
	return mini(percent, 99) if _surface < 1.0 else percent

func _pin(control: Control, anchor: Vector2, rect: Rect2) -> void:
	add_child(control)
	HudLayout.pin(control, anchor, rect)

func _build_furnace() -> void:
	furnace.name = "Furnace"
	furnace.make_tip = _make_heat_tip
	_pin(furnace, HudLayout.TOP_LEFT, Rect2(148, 60, 150, 52))
	heat_bar.name = "HeatBar"
	heat_bar.position = HEAT_BAR.position
	heat_bar.size = HEAT_BAR.size
	heat_bar.step = 0.0
	heat_bar.show_percentage = false
	heat_bar.mouse_filter = Control.MOUSE_FILTER_IGNORE
	heat_bar.add_theme_stylebox_override("background", HudStyle.heat_track_box())
	heat_bar.add_theme_stylebox_override("fill", _warm_fill)
	furnace.add_child(heat_bar)
	_demand_mark.name = "DemandMark"
	_demand_mark.color = Color.WHITE
	_demand_mark.size = Vector2(3, 30)
	_demand_mark.position.y = HEAT_BAR.position.y - 5.0
	_demand_mark.mouse_filter = Control.MOUSE_FILTER_IGNORE
	furnace.add_child(_demand_mark)
	_furnace_icon.name = "FurnaceIcon"
	_furnace_icon.size = Vector2(48, 52)
	_furnace_icon.mouse_filter = Control.MOUSE_FILTER_IGNORE
	_furnace_icon.art = HudHelpers.icon_for_kind("resources", "heat")
	furnace.add_child(_furnace_icon)
	cold_chip.name = "ColdChip"
	cold_chip.tone = Chip.Tone.COLD
	cold_chip.position = Vector2(156, 14)
	cold_chip.visible = false
	furnace.add_child(cold_chip)

## The hover popup: supply over demand, and the surface's work rate.
func _make_heat_tip() -> Control:
	var row := HBoxContainer.new()
	row.add_theme_constant_override("separation", 16)
	var flame := IconView.new(HudHelpers.icon_for_kind("resources", "heat"))
	flame.custom_minimum_size = Vector2(48, 56)
	flame.set_hover_name(tr("Heat"))
	row.add_child(flame)
	var column := VBoxContainer.new()
	column.add_theme_constant_override("separation", -2)
	column.custom_minimum_size.x = 130.0
	row.add_child(column)
	var title := Gauge.line(18, Color("a9c3d5"))
	title.text = tr("Heat")
	column.add_child(title)
	var flow := Gauge.line(30)
	flow.name = "Flow"
	flow.text = "%d / %d" % [_heat_supply, _heat_demand]
	column.add_child(flow)
	var surface_icons := HBoxContainer.new()
	surface_icons.name = "SurfaceIcons"
	surface_icons.add_theme_constant_override("separation", 6)
	surface_icons.alignment = BoxContainer.ALIGNMENT_CENTER
	surface_icons.mouse_filter = Control.MOUSE_FILTER_IGNORE
	for entry in [
		["BarracksIcon", HudStyle.kind_art("Barracks"), HudHelpers.local_name("Barracks")],
		["GunTurretIcon", HudStyle.kind_art("GunTurret"), HudHelpers.local_name("GunTurret")],
		["ResearchIcon", HudHelpers.icon_for_kind("status", "research_rate"), tr("Research Rate")],
	]:
		var icon := IconView.new(entry[1])
		icon.name = entry[0]
		icon.custom_minimum_size = Vector2(38, 44)
		icon.set_hover_name(entry[2])
		surface_icons.add_child(icon)
	row.add_child(surface_icons)
	var rate := Gauge.line(30)
	rate.name = "Surface"
	rate.text = "%d%%" % _surface_percent()
	row.add_child(rate)
	return row

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and not pills.is_empty():
		_retranslate()

func _retranslate() -> void:
	for resource: String in pills:
		(pills[resource] as ResourcePill).set_hover_name(HudHelpers.local_name(resource))
	population.set_hover_name(tr("Population"))
	furnace.set_hover_name(tr("Heat"))
	cold_chip.set_hover_name(tr("Surface Cold"))
	pause_button.set_hover_name(tr("Pause"))
