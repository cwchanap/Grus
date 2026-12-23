extends Control

## The bottom bar beside the minimap: the underground and idle-worker buttons,
## the live alien count and the selection.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudLayout := preload("res://scripts/hud/hud_layout.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const KeyCap := preload("res://scripts/hud/key_cap.gd")
const Chip := preload("res://scripts/hud/chip.gd")
const SelectionView := preload("res://scripts/hud/selection_view.gd")

var underground_button := RoundButton.new()
var idle_button := RoundButton.new()
var alien_chip := Chip.new()
var selection := SelectionView.new()

var _underground_key := KeyCap.new()
var _aliens := 0

func setup(catalogue: Dictionary) -> void:
	selection.name = "Selection"
	HudLayout.fill_screen(selection)
	add_child(selection)
	selection.setup(catalogue)

	underground_button.name = "UndergroundButton"
	underground_button.diameter = 68.0
	underground_button.art = HudHelpers.icon_for_kind("underground", "Excavate")
	underground_button.art_scale = 0.66
	underground_button.family = HudStyle.Family.BROWN
	underground_button.badge_color = HudStyle.AMBER
	_pin(underground_button, Rect2(196, 524, 68, 68))
	_underground_key.name = "UndergroundKey"
	_underground_key.text = "Tab"
	_pin(_underground_key, Rect2(216, 584, 0, 21))

	idle_button.name = "IdleButton"
	idle_button.diameter = 60.0
	idle_button.art = HudHelpers.icon_for_kind("status", "IdleWorkers")
	idle_button.art_scale = 0.66
	idle_button.family = HudStyle.Family.IDLE
	idle_button.glow = RoundButton.Glow.EMBER
	idle_button.badge_color = HudStyle.GOLD
	idle_button.visible = false
	_pin(idle_button, Rect2(200, 612, 60, 60))

	alien_chip.name = "AlienChip"
	alien_chip.tone = Chip.Tone.HOSTILE
	alien_chip.chip_height = 30.0
	alien_chip.font_size = 21
	alien_chip.icon_size = 25.0
	alien_chip.icon = HudHelpers.icon_for_kind("status", "IncomingZone")
	alien_chip.mouse_filter = Control.MOUSE_FILTER_STOP
	alien_chip.visible = false
	_pin(alien_chip, Rect2(14, 510, 0, 30))
	_retranslate()

func refresh_economy(economy: Dictionary) -> void:
	var idle := int(economy.get("idle_workers", 0))
	idle_button.visible = idle > 0
	idle_button.badge_text = str(idle)

func refresh_underground(depth: int) -> void:
	underground_button.badge_text = str(depth)

func refresh_wave(wave: Dictionary) -> void:
	var aliens := int(wave.get("live_aliens", 0))
	alien_chip.visible = aliens > 0
	if aliens != _aliens:
		_aliens = aliens
		alien_chip.text = str(aliens)
		alien_chip.set_hover_name(tr("Aliens %d") % aliens)

func _pin(control: Control, rect: Rect2) -> void:
	add_child(control)
	HudLayout.pin(control, HudLayout.BOTTOM_LEFT, rect)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and underground_button.is_inside_tree():
		_retranslate()

func _retranslate() -> void:
	underground_button.set_hover_name(tr("Underground"))
	idle_button.set_hover_name(tr("Idle Workers"))
	alien_chip.set_hover_name(tr("Aliens %d") % _aliens)
