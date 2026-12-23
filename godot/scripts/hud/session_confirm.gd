extends Control

## "Restart?" and "Quit?" as pictures: the action, then a check and a cross.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")
const Pause := preload("res://scripts/hud/session_pause.gd")

const RESTART := &"restart"
const QUIT := &"quit"

var yes_button: RoundButton
var no_button: RoundButton
## RESTART or QUIT, the one being asked about.
var action := RESTART
var _picture: RoundButton

func _ready() -> void:
	Kit.fill_layer(self, "Dim", Kit.shade(Pause.DIM))
	var panel := Panel.new()
	panel.mouse_filter = MOUSE_FILTER_IGNORE
	panel.add_theme_stylebox_override("panel", HudStyle.dock_box())
	Kit.place(self, panel, "Plate", Rect2(451, 280, 378, 160))
	_picture = Kit.medallion(104, HudStyle.Family.TEAL, null, Kit.ICON_SCALE)
	_picture.passive = true
	Kit.place(self, _picture, "Action", Rect2(479, 308, 104, 104))
	Kit.place(self, Kit.picture(Kit.glyph("arrow")), "Arrow", Rect2(601, 350, 22, 20))
	yes_button = Kit.medallion(76, HudStyle.Family.GOOD, Kit.action_icon("Confirm"),
		Kit.ICON_SCALE)
	Kit.place(self, yes_button, "YesButton", Rect2(641, 322, 76, 76))
	no_button = Kit.medallion(76, HudStyle.Family.DANGER, Kit.action_icon("Cancel"),
		Kit.ICON_SCALE)
	Kit.place(self, no_button, "NoButton", Rect2(725, 322, 76, 76))
	_apply_names()

func ask(which: StringName) -> void:
	action = which
	var quitting := which == QUIT
	_picture.family = HudStyle.Family.DANGER if quitting else HudStyle.Family.TEAL
	_picture.art = Kit.action_icon("Quit" if quitting else "Restart")
	_apply_names()
	visible = true
	no_button.grab_focus(true)

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_names()

func _apply_names() -> void:
	_picture.set_hover_name(tr("Quit") if action == QUIT else tr("Restart"))
	yes_button.set_hover_name(tr("Confirm"))
	no_button.set_hover_name(tr("Cancel"))
