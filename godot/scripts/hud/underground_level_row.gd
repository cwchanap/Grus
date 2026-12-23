extends Control

## One excavated level of the cut-away: its number on the shaft, the girder and
## four room slots. Coordinates are the scroll content's.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Slot := preload("res://scripts/hud/underground_slot.gd")

## One level every this many pixels.
const PITCH := 121.0
## Where a row's rooms start: the first column and the gap under the surface.
const ROOMS_AT := Vector2(92, 22)
const COLUMN := 212.0
const GIRDER := Rect2(66, 118, 862, 8)

var slots: Array[Slot] = []

func _init(level := 1, count := 4) -> void:
	name = "Level" + str(level)
	mouse_filter = Control.MOUSE_FILTER_IGNORE
	position = Vector2(0, (level - 1) * PITCH)
	add_child(medallion(level, HudStyle.Family.BROWN))
	for index in count:
		var slot := Slot.new()
		slot.name = "Slot%d" % index
		slot.position = ROOMS_AT + Vector2(index * COLUMN, 0)
		add_child(slot)
		slots.append(slot)

## The level number on the shaft, also used by the dig row.
static func medallion(level: int, family: HudStyle.Family) -> RoundButton:
	var button := RoundButton.new()
	button.name = "Medallion"
	button.passive = true
	button.diameter = 56.0
	button.position = Vector2(13, ROOMS_AT.y + 22.0)
	button.family = family
	button.center_font_size = 26
	number(button, level)
	return button

static func number(button: RoundButton, level: int) -> void:
	button.center_text = str(level)
	button.set_hover_name("L%d" % level)

func _draw() -> void:
	draw_texture_rect(HudStyle.gradient(PackedColorArray([Color("7d8f9d"), Color("3a4753")])),
		GIRDER, false)
