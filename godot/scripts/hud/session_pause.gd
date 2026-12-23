extends Control

## Pause over the dimmed match: resume, restart, quit and the controls.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const ControlsSheet := preload("res://scripts/hud/controls_sheet.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")

const DIM := Color("040a12b8")

var resume_button: RoundButton
var restart_button: RoundButton
var quit_button: RoundButton

func _ready() -> void:
	Kit.fill_layer(self, "Dim", Kit.shade(DIM))
	Kit.fill_layer(self, "Sheet", ControlsSheet.new())
	resume_button = Kit.medallion(160, HudStyle.Family.PLAY, Kit.action_icon("Play"),
		Kit.ICON_SCALE)
	# The mockup's glow is tighter than a medallion of this size would draw.
	var glow := PlayGlow.new()
	glow.mouse_filter = MOUSE_FILTER_IGNORE
	Kit.place(self, glow, "ResumeGlow", Rect2(560, 96, 160, 160))
	Kit.place(self, resume_button, "ResumeButton", Rect2(560, 96, 160, 160))
	restart_button = Kit.medallion(96, HudStyle.Family.TEAL, Kit.action_icon("Restart"),
		Kit.ICON_SCALE)
	Kit.place(self, restart_button, "RestartButton", Rect2(400, 132, 96, 96))
	quit_button = Kit.medallion(96, HudStyle.Family.DANGER, Kit.action_icon("Quit"),
		Kit.ICON_SCALE)
	Kit.place(self, quit_button, "QuitButton", Rect2(784, 132, 96, 96))
	_apply_names()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_names()

func _apply_names() -> void:
	resume_button.set_hover_name(tr("Resume"))
	restart_button.set_hover_name(tr("Restart"))
	quit_button.set_hover_name(tr("Quit"))

class PlayGlow extends Control:
	func _draw() -> void:
		var disc := Rect2(Vector2.ZERO, size).grow(-size.x * 0.07)
		HudStyle.halo(get_canvas_item(), disc, disc.size.x * 0.5, 22.0, HudStyle.CYAN_GLOW)
