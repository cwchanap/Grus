extends Control

## Start, Pause, Victory and Defeat, one at a time, over the whole window. It
## shows what it is given and reports clicks as signals; the owner calls the
## bridge. Only Pause asks before restart or quit.

signal start_requested
signal story_requested
signal resume_requested
signal restart_requested
signal quit_requested

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")
const ControlsSheet := preload("res://scripts/hud/controls_sheet.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")
const Start := preload("res://scripts/hud/session_start.gd")
const Pause := preload("res://scripts/hud/session_pause.gd")
const Result := preload("res://scripts/hud/session_result.gd")
const Confirm := preload("res://scripts/hud/session_confirm.gd")

var start_button: Button
var story_button: Button
var controls_button: Button
var language_button: Button
var start_quit_button: Button
var resume_button: Button
## Pause's restart.
var restart_button: Button
var pause_quit_button: Button
var result_restart_button: Button
var result_quit_button: Button
var confirm_yes: Button
var confirm_no: Button

## Start's controls sheet and its close button.
var _controls: Control
var _close_button: RoundButton

@onready var _start_backdrop: Control = $StartBackdrop
@onready var _start: Start = $Start
@onready var _pause: Pause = $Pause
@onready var _result: Result = $Result
@onready var _confirm: Confirm = $Confirm

func _ready() -> void:
	_build_controls()
	start_button = _start.start_button
	story_button = _start.story_button
	controls_button = _start.controls_button
	language_button = _start.language_button
	start_quit_button = _start.quit_button
	resume_button = _pause.resume_button
	restart_button = _pause.restart_button
	pause_quit_button = _pause.quit_button
	result_restart_button = _result.restart_button
	result_quit_button = _result.quit_button
	confirm_yes = _confirm.yes_button
	confirm_no = _confirm.no_button

	start_button.pressed.connect(start_requested.emit)
	story_button.pressed.connect(story_requested.emit)
	controls_button.pressed.connect(_open_controls)
	start_quit_button.pressed.connect(quit_requested.emit)
	resume_button.pressed.connect(resume_requested.emit)
	restart_button.pressed.connect(_ask.bind(Confirm.RESTART))
	pause_quit_button.pressed.connect(_ask.bind(Confirm.QUIT))
	result_restart_button.pressed.connect(restart_requested.emit)
	result_quit_button.pressed.connect(quit_requested.emit)
	confirm_yes.pressed.connect(_on_confirmed)
	confirm_no.pressed.connect(_close_confirm)
	_apply_names()
	hide_all()

## `facts`: prep_seconds and research_target, the Start screen's two numbers.
func setup(facts: Dictionary) -> void:
	($Start as Start).setup(facts)

func show_start() -> void:
	_show(_start)
	start_button.grab_focus(true)

func show_pause() -> void:
	_show(_pause)
	resume_button.grab_focus(true)

## `stats`: elapsed_seconds, wave, research_ratio, population, population_cap,
## crystals.
func show_result(victory: bool, stats: Dictionary) -> void:
	_result.render(victory, stats)
	_show(_result)
	result_restart_button.grab_focus(true)

func hide_all() -> void:
	visible = false
	_close_popups()

## Closes an open confirmation, language list or controls sheet; false when
## there was nothing to close.
func handle_escape() -> bool:
	if not visible:
		return false
	if _confirm.visible:
		_close_confirm()
	elif _controls.visible:
		_close_controls()
	elif _start.visible and _start.is_language_list_open():
		_start.close_language_list()
		start_button.grab_focus(true)
	else:
		return false
	return true

## A click on nothing closes what is open over Start.
func _gui_input(event: InputEvent) -> void:
	var click := event as InputEventMouseButton
	if click == null or not click.pressed or click.button_index > MOUSE_BUTTON_RIGHT:
		return
	if _controls.visible or (_start.visible and _start.is_language_list_open()):
		handle_escape()
		accept_event()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_names()

func _apply_names() -> void:
	_close_button.set_hover_name(tr("Close"))

func _show(screen: Control) -> void:
	_close_popups()
	for each: Control in [_start, _pause, _result]:
		each.visible = each == screen
	_start_backdrop.visible = screen == _start
	visible = true

func _close_popups() -> void:
	_start.close_language_list()
	_controls.visible = false
	_confirm.visible = false

func _build_controls() -> void:
	_controls = Kit.fill_layer(self, "Controls")
	# The confirmation stays the topmost layer.
	move_child(_controls, $Confirm.get_index())
	Kit.fill_layer(_controls, "Dim", Kit.shade(Color("040a12d0")))
	var sheet := ControlsSheet.new()
	sheet.top = 256.0
	Kit.fill_layer(_controls, "Sheet", sheet)
	_close_button = Kit.medallion(76, HudStyle.Family.DANGER, Kit.action_icon("Cancel"),
		Kit.ICON_SCALE)
	Kit.place(_controls, _close_button, "CloseButton", Rect2(602, 500, 76, 76))
	_close_button.pressed.connect(_close_controls)

## The sheet takes Start's place over the same key art.
func _open_controls() -> void:
	_start.close_language_list()
	_start.visible = false
	_controls.visible = true
	_close_button.grab_focus(true)

func _close_controls() -> void:
	_controls.visible = false
	_start.visible = true
	start_button.grab_focus(true)

## The confirmation takes Pause's place, so nothing behind it can be reached.
func _ask(action: StringName) -> void:
	_pause.visible = false
	_confirm.ask(action)

func _close_confirm() -> void:
	_confirm.visible = false
	_pause.visible = true
	resume_button.grab_focus(true)

func _on_confirmed() -> void:
	var action := _confirm.action
	_close_confirm()
	if action == Confirm.QUIT:
		quit_requested.emit()
	else:
		restart_requested.emit()
