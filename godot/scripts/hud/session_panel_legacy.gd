extends Panel

## Today's Start, Pause and Result screens. `session_screens` replaces them:
## delete this with SessionPanel, SessionBackdrop and ResultBar.

const HudHelpers := preload("res://scripts/hud_helpers.gd")

## Normalized centers of the two shipped banners' painted cloth, measured
## from the PNGs themselves: the readable title must sit on each cloth, not
## on the shared TextureRect box (the cloths sit at different heights).
const RESULT_TITLE_ANCHORS := {
	"victory": Vector2(0.5, 0.575),
	"defeat": Vector2(0.5, 0.525),
}
const STORY_FONT_SIZE := 20
## One shared backdrop alpha: Pause keeps the neutral wash, while Result tints
## it with the outcome cloth's own warm/cold vocabulary.
const SESSION_DIM_COLOR := Color(0.02, 0.03, 0.05, 0.5)
const RESULT_DIM_TINTS := {
	"victory": Color(0.03, 0.11, 0.14, 0.5),
	"defeat": Color(0.16, 0.035, 0.03, 0.5),
}
## The authored layout size; project.godot stretches larger windows from it.
const DESIGN_VIEWPORT := Vector2(1280, 720)
const PAUSE_CARD_SIZE := Vector2(360, 208)

@onready var session_label: Label = $SessionLabel
@onready var language_picker: Control = $LanguagePicker
@onready var session_emblem: TextureRect = $SessionEmblem
@onready var session_title: Label = $SessionTitle
@onready var session_subtitle: Label = $SessionSubtitle
@onready var controls_label: RichTextLabel = $ControlsLabel
@onready var objectives: VBoxContainer = $Objectives
@onready var survive_detail: Label = $Objectives/Survive/Text/Detail
@onready var research_detail: Label = $Objectives/Research/Text/Detail
@onready var session_backdrop: Control = $"../SessionBackdrop"
@onready var start_art: TextureRect = $"../SessionBackdrop/StartArt"
@onready var start_weather: Control = $"../SessionBackdrop/StartWeather"
@onready var session_dim: ColorRect = $"../SessionBackdrop/Dim"
@onready var result_banner: TextureRect = $"../SessionBackdrop/ResultBanner"
@onready var result_title: Label = $"../SessionBackdrop/ResultTitle"
@onready var result_bar: Panel = $"../ResultBar"
@onready var result_stats: RichTextLabel = $"../ResultBar/ResultStats"
@onready var start_button: Button = $StartButton
@onready var story_button: Button = $StoryButton
@onready var resume_button: Button = $ResumeButton
@onready var restart_button: Button = $RestartButton
@onready var quit_button: Button = $QuitButton

var _research_target := 0
var _banner_cache: Dictionary = {}
## One transparent panel style for the Start/Result art screens; Paused keeps
## the themed plate.
var _transparent_panel := StyleBoxEmpty.new()
var _stats: Dictionary = {}
## The scene's controls strip, kept as the translation key with its
## `{attack}`, `{stop}` and `{camera}` key blanks.
var _controls_template := ""
var _result_phase := false
## Pause owns a compact, centered card; Start and Result keep the scene's full
## composition. The untouched rects are captured once so every non-Paused
## phase restores them exactly.
var _start_card_rect := Rect2()
var _start_label_rect := Rect2()
var _start_resume_rect := Rect2()
var _start_label_font := 0
var _pause_layout := false

func setup(research_target: int) -> void:
	_research_target = research_target
	_controls_template = controls_label.text
	_start_card_rect = Rect2(position, size)
	_start_label_rect = Rect2(session_label.position, session_label.size)
	_start_resume_rect = Rect2(resume_button.position, resume_button.size)
	_start_label_font = session_label.get_theme_font_size("font_size")
	# The controller refreshes the session HUD only when the phase or winner
	# changes, so a live resize reaches the Pause card through the viewport.
	get_viewport().size_changed.connect(_on_viewport_resized)
	_style_buttons()
	_render_static_texts()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready() and _research_target > 0:
		_render_static_texts()

## The bright cyan primary actions, the steel STORY button and the painted
## band behind the key instructions.
func _style_buttons() -> void:
	var start_style := StyleBoxFlat.new()
	start_style.bg_color = Color(0.09, 0.62, 0.72, 1.0)
	start_style.border_color = Color(0.68, 0.98, 1.0, 1.0)
	start_style.set_border_width_all(2)
	start_style.set_corner_radius_all(4)
	start_style.shadow_color = Color(0.01, 0.03, 0.05, 0.9)
	start_style.shadow_size = 3
	start_style.shadow_offset = Vector2(0.0, 3.0)
	for button in [start_button, resume_button, restart_button]:
		for state in ["normal", "hover", "pressed"]:
			button.add_theme_stylebox_override(state, start_style)
	# One painted band behind the documented key instructions; the label stays
	# the single text source and only its Start-phase visibility applies.
	var controls_strip := StyleBoxFlat.new()
	controls_strip.bg_color = Color(0.04, 0.06, 0.08, 0.86)
	controls_strip.border_color = Color(0.3, 0.4, 0.47, 0.85)
	controls_strip.set_border_width_all(1)
	controls_strip.set_corner_radius_all(3)
	controls_strip.content_margin_left = 12.0
	controls_strip.content_margin_right = 12.0
	controls_strip.content_margin_top = 6.0
	controls_strip.content_margin_bottom = 6.0
	controls_label.add_theme_stylebox_override("normal", controls_strip)
	start_button.add_theme_font_size_override("font_size", 22)
	start_button.text = "START"
	resume_button.add_theme_font_size_override("font_size", 22)
	# The bright primary plate needs dark ink on every primary action: the
	# light theme ink only reaches 2.78:1 on this cyan. Focus gets a thick
	# white ring expanded outside the plate's cyan edge, so keyboard focus is
	# spatially distinct rather than a recolouring of that edge.
	var primary_focus := StyleBoxFlat.new()
	primary_focus.draw_center = false
	primary_focus.border_color = Color(0.98, 0.99, 1.0)
	primary_focus.set_border_width_all(3)
	primary_focus.set_corner_radius_all(7)
	primary_focus.set_expand_margin_all(4.0)
	for button in [start_button, resume_button, restart_button]:
		for state in ["font_color", "font_hover_color", "font_pressed_color",
				"font_hover_pressed_color", "font_focus_color"]:
			button.add_theme_color_override(state, Color(0.02, 0.05, 0.07))
		button.add_theme_stylebox_override("focus", primary_focus)
	restart_button.add_theme_font_size_override("font_size", 22)
	restart_button.text = "RESTART"
	quit_button.add_theme_font_size_override("font_size", 18)
	quit_button.text = "QUIT"
	_style_story_button()

## STORY replays the intro (HPA-1208): a dark steel secondary action with a
## cyan edge and play mark under the bright START, as in the intro mockup.
func _style_story_button() -> void:
	for state in ["normal", "hover", "pressed"]:
		var plate := StyleBoxFlat.new()
		plate.bg_color = Color(0.13, 0.16, 0.19) if state == "normal" else Color(0.18, 0.22, 0.26)
		plate.border_color = Color(0.22, 0.83, 0.9)
		plate.set_border_width_all(2)
		plate.set_corner_radius_all(4)
		plate.shadow_color = Color(0.22, 0.83, 0.9, 0.25)
		plate.shadow_size = 7
		story_button.add_theme_stylebox_override(state, plate)
	story_button.add_theme_font_size_override("font_size", STORY_FONT_SIZE)
	story_button.add_theme_constant_override("h_separation", 10)
	var mark := Image.new()
	mark.load_svg_from_string('<svg xmlns="http://www.w3.org/2000/svg" width="16" height="16">'
		+ '<path d="M3 2l11 6-11 6z" fill="#38d3e6"/></svg>')
	story_button.icon = ImageTexture.create_from_image(mark)
	story_button.text = "STORY"

## A Button puts a left icon at the content edge, so equal side margins centre
## the mark and the translated word together.
func _center_story_button() -> void:
	var label_width := story_button.get_theme_font("font").get_string_size(
		tr("STORY"), HORIZONTAL_ALIGNMENT_LEFT, -1, STORY_FONT_SIZE).x
	# The authored width: a wider word from the last language may still be
	# stretching the button.
	var width := story_button.offset_right - story_button.offset_left
	var side := floorf(maxf(width - (16.0 + 10.0 + label_width), 0.0) * 0.5)
	for state in ["normal", "hover", "pressed"]:
		var plate := story_button.get_theme_stylebox(state) as StyleBoxFlat
		plate.content_margin_left = side
		plate.content_margin_right = side

## Every text built from a template, once at load and again when the language
## changes. Literal texts are translated by Godot itself.
func _render_static_texts() -> void:
	# The controller binds WASD panning and Q/E orders by physical key
	# position: show the keycaps of the active layout.
	var key_hints := HudHelpers.physical_key_hints()
	controls_label.text = tr(_controls_template).format({"attack": str(key_hints["q"]),
		"stop": str(key_hints["e"]), "camera": str(key_hints["wasd"])})
	research_detail.text = tr("%s to win") % HudHelpers.format_int(_research_target)
	# Deferred: the button reshapes its new word after this node hears of the
	# language change, and would stretch around the old one.
	_center_story_button.call_deferred()

## No confirmation to cancel here.
func handle_escape() -> bool:
	return false

## Start's SURVIVE objective repeats the frozen opening preparation.
func refresh_wave(wave: Dictionary) -> void:
	var prep_seconds := int(roundf(float(wave.get("timer_total_seconds", 0.0))))
	if prep_seconds > 0 and int(wave.get("wave", 0)) == 0:
		survive_detail.text = tr("First wave in %d:%02d") % [prep_seconds / 60, prep_seconds % 60]

## The Result bar's figures, straight from this frame's snapshots.
func set_stats(stats: Dictionary) -> void:
	_stats = stats
	_render_result_stats()

func _render_result_stats() -> void:
	if not result_bar.visible or _stats.is_empty():
		return
	var elapsed := int(float(_stats.get("elapsed_seconds", 0.0)))
	var parts := PackedStringArray([
		tr("Time %d:%02d") % [elapsed / 60, elapsed % 60],
		tr("%sWave %d") % [_inline_icon("status", "WaveCountdown"), int(_stats.get("wave", 0))],
		tr("%sResearch %s/%s") % [_inline_icon("status", "ResearchProgress"),
			HudHelpers.format_int(floori(float(_stats.get("research_points", 0.0)))),
			HudHelpers.format_int(_research_target)],
		tr("%sPop %d") % [_inline_icon("status", "Population"), int(_stats.get("population", 0))],
		tr("%sCrystals %d") % [_inline_icon("resources", "Crystals"),
			int(_stats.get("crystals", 0))],
	])
	var markup := "   ".join(parts)
	if result_stats.text != markup:
		result_stats.text = markup

func _inline_icon(group: String, kind: String) -> String:
	return HudHelpers.inline_icon(group, kind, 26)

## Each winner's banner cloth sits at a different place in its PNG, so the
## title follows the measured normalized cloth center instead of a shared box.
func _place_result_title(winner_team: int) -> void:
	var anchor: Vector2 = RESULT_TITLE_ANCHORS["victory" if winner_team == 1 else "defeat"]
	result_title.position = (
		result_banner.position + result_banner.size * anchor - result_title.size * 0.5)

## Session overlay visibility and wording from the controller's settled phase;
## the buttons stay connected and dispatched by the controller.
func show_phase(phase: String, winner_team: int) -> void:
	var playing := phase == "Playing"
	var start := phase == "Start"
	var paused := phase == "Paused"
	var result := phase == "Result"
	_result_phase = result
	_apply_pause_card(paused)
	_follow_result_viewport()
	visible = not playing
	session_backdrop.visible = not playing
	start_art.visible = start
	start_weather.visible = start
	session_dim.visible = paused or result
	# Result follows the winner's cloth (warm Defeat, cold Victory); every
	# other phase restores the neutral Pause wash on the one shared node.
	var dim_key := "victory" if winner_team == 1 else "defeat"
	session_dim.color = RESULT_DIM_TINTS[dim_key] if result else SESSION_DIM_COLOR
	session_emblem.visible = start
	session_title.visible = start
	session_subtitle.visible = start
	objectives.visible = start
	controls_label.visible = start
	language_picker.visible = start
	# The old free-form Start instruction label survives only as the Paused
	# wording; Start's objectives carry the three lines.
	session_label.visible = paused
	if start or result:
		add_theme_stylebox_override("panel", _transparent_panel)
	else:
		remove_theme_stylebox_override("panel")
	result_banner.visible = result
	result_title.visible = result
	result_bar.visible = result
	if result:
		var banner_path := "res://assets/ui/frostline/screens/%s_banner.png" % (
			"victory" if winner_team == 1 else "defeat")
		if not _banner_cache.has(banner_path):
			_banner_cache[banner_path] = load(banner_path) as Texture2D
		result_banner.texture = _banner_cache[banner_path] as Texture2D
		# The shipped banner art is textless: the title comes from the same
		# session winner field, centered on that winner's painted cloth.
		result_title.text = "Victory" if winner_team == 1 else "Defeat"
		_place_result_title(winner_team)
		_render_result_stats()
	match phase:
		"Start":
			session_label.text = tr("Survive the alien waves\nProtect the Research Center\nReach %s research") \
					% HudHelpers.format_int(_research_target)
		"Paused":
			session_label.text = "Paused"
	start_button.visible = start
	story_button.visible = start
	resume_button.visible = paused
	restart_button.visible = result
	quit_button.visible = result

## Centered Pause card: the Start card is 580 × 592 at its fixed top-left
## offsets, so Paused would otherwise read as an oversized empty plate. Only
## the panel and the two Paused children move; Resume keeps its connection,
## wording and Esc path, and any other phase restores the captured rects.
func _apply_pause_card(paused: bool) -> void:
	if paused == _pause_layout:
		return
	_pause_layout = paused
	if not paused:
		position = _start_card_rect.position
		size = _start_card_rect.size
		session_label.position = _start_label_rect.position
		session_label.size = _start_label_rect.size
		session_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_LEFT
		session_label.add_theme_font_size_override("font_size", _start_label_font)
		resume_button.position = _start_resume_rect.position
		resume_button.size = _start_resume_rect.size
		return
	size = PAUSE_CARD_SIZE
	session_label.position = Vector2(20.0, 38.0)
	session_label.size = Vector2(PAUSE_CARD_SIZE.x - 40.0, 40.0)
	session_label.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	session_label.add_theme_font_size_override("font_size", 26)
	resume_button.position = Vector2(24.0, 112.0)
	resume_button.size = Vector2(PAUSE_CARD_SIZE.x - 48.0, 60.0)
	_follow_pause_viewport()

## Center the fixed-size Pause card from the live viewport, so the card follows
## a resized window (including back to 1280 × 720) without a resize lock.
func _follow_pause_viewport() -> void:
	var target := ((get_viewport().get_visible_rect().size - PAUSE_CARD_SIZE) * 0.5).floor()
	if position != target:
		position = target

## Restart and Quit are children of this panel at 1280 × 720 positions, while
## the Result bar is anchored bottom-centre. A larger window moves the bar, so
## the panel carries the buttons along by the same amount; every other phase
## keeps the captured Start-card position.
func _follow_result_viewport() -> void:
	if _pause_layout:
		return
	var target := _start_card_rect.position
	if _result_phase:
		var extra := get_viewport().get_visible_rect().size - DESIGN_VIEWPORT
		target += Vector2(floorf(extra.x * 0.5), extra.y)
	if position != target:
		position = target

## A live window/viewport resize keeps the session phase, so the controller's
## phase-change refresh never re-runs: an open Pause card and the Result
## buttons must follow it.
func _on_viewport_resized() -> void:
	if _pause_layout:
		_follow_pause_viewport()
	else:
		_follow_result_viewport()
