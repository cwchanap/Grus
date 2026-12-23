extends Control

## Says why an order was refused: what is missing as pictures, anything else as
## the sim's sentence. It leaves on its own.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const I18n := preload("res://scripts/i18n.gd")
const Chip := preload("res://scripts/hud/chip.gd")

const SECONDS := 3.5
## RejectReason declaration order.
const INSUFFICIENT_RESOURCES := 8
const POPULATION_FULL := 12

var row := HBoxContainer.new()

var _hide_at_msec := 0

func _init() -> void:
	visible = false
	row.name = "Chips"
	row.alignment = BoxContainer.ALIGNMENT_CENTER
	row.mouse_filter = Control.MOUSE_FILTER_IGNORE
	row.add_theme_constant_override("separation", 10)
	add_child(row)
	HudLayout.pin(row, HudLayout.BOTTOM, Rect2(140, 410, 1000, 58))

## What to show for a refusal: chips as {icon, text, name}. `cost` is the
## price of what was pressed.
static func describe(message: Array, code: int, cost: Dictionary,
		economy: Dictionary) -> Array[Dictionary]:
	var parts: Array[Dictionary] = []
	if code == POPULATION_FULL:
		parts.append({"icon": HudHelpers.icon_for_kind("status", "Population"),
			"text": "%d/%d" % [int(economy.get("population_used", 0)),
				int(economy.get("population_cap", 0))],
			"name": I18n.t("Population")})
	elif code == INSUFFICIENT_RESOURCES:
		for resource: String in HudHelpers.CURRENCIES:
			var short := int(cost.get(resource, 0)) - int(economy.get(resource, 0))
			if short > 0:
				parts.append({"icon": HudHelpers.icon_for_kind("resources", resource),
					"text": "−%d" % short, "name": HudHelpers.local_name(resource)})
	if parts.is_empty():
		parts.append({"text": I18n.render(message)})
	return parts

## Fills `container` with one red chip per part.
static func fill(container: Container, parts: Array[Dictionary], height: float) -> void:
	for old in container.get_children():
		container.remove_child(old)
		old.queue_free()
	for part in parts:
		var chip := Chip.new()
		chip.name = "Refusal%d" % container.get_child_count()
		var pictured: bool = part.has("icon")
		chip.tone = Chip.Tone.REFUSED
		chip.chip_height = height if pictured else minf(height, 38.0)
		chip.glow = pictured
		if pictured:
			chip.icon = part["icon"]
		chip.text = part["text"]
		chip.set_hover_name(part.get("name", ""))
		# It pops up over the battlefield: clicks go through to the world.
		chip.mouse_filter = Control.MOUSE_FILTER_PASS
		chip.size_flags_vertical = Control.SIZE_SHRINK_CENTER
		container.add_child(chip)

func refuse(parts: Array[Dictionary]) -> void:
	fill(row, parts, 58.0)
	visible = true
	_hide_at_msec = Time.get_ticks_msec() + int(SECONDS * 1000.0)

## The sentence or numbers now showing, "" while hidden.
func message() -> String:
	if not visible:
		return ""
	return " ".join(row.get_children().map(func(chip: Node) -> String: return chip.text))

func clear() -> void:
	visible = false

func _process(_delta: float) -> void:
	if visible and Time.get_ticks_msec() >= _hide_at_msec:
		visible = false

func _notification(what: int) -> void:
	# The sentence was rendered in the previous language.
	if what == NOTIFICATION_TRANSLATION_CHANGED:
		clear()
