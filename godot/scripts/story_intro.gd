extends Control

## HPA-1208 story intro: five panels over the Start screen, four video clips
## and one painted still. Presentation
## only: it reads no snapshot and issues no command, so the sim stays frozen in
## Start underneath. The controller decides when it plays (first launch, or
## STORY on Start) and owns the wind loop; this node owns the slideshow, its
## voice lines, its input and the seen flag.
##
## Panels 1-4 move on by themselves after their voice line; click or Space moves
## on sooner and cuts the line. The last panel waits, and its click lands on
## Start, as do SKIP and Esc. While open the intro swallows every key and click,
## so nothing reaches the HUD or the world.

signal closed

const SEEN_FLAG_PATH := "user://intro_seen"
## Video, art and voice paths, not preloads: they load only while the intro
## plays. Panels 1-4 are 9-second video clips (generated from the painted
## panels and the Start key art); panel 5 is a painted still. Each panel holds
## long enough for its Japanese voice line (captions stay English until the
## game is localised); the last panel waits for the player.
const PANELS := [
	{"video": "res://assets/ui/frostline/intro/video/panel_1.ogv",
		"voice": "res://assets/audio/voice/intro_ja/line_1.ogg", "seconds": 7.0,
		"caption": "The sky went grey, and the winter never ended."},
	{"video": "res://assets/ui/frostline/intro/video/panel_2.ogv",
		"voice": "res://assets/audio/voice/intro_ja/line_2.ogg", "seconds": 6.0,
		"caption": "Then they came down with the snow."},
	{"video": "res://assets/ui/frostline/intro/video/panel_3.ogv",
		"voice": "res://assets/audio/voice/intro_ja/line_3.ogg", "seconds": 7.5,
		"caption": "One by one, the cities went silent."},
	{"video": "res://assets/ui/frostline/intro/video/panel_4.ogv",
		"voice": "res://assets/audio/voice/intro_ja/line_4.ogg", "seconds": 6.5,
		"caption": "Grus is the last city still burning."},
	{"art": "res://assets/ui/frostline/intro/panel_5.png",
		"voice": "res://assets/audio/voice/intro_ja/line_5.ogg", "seconds": INF,
		"caption": "Its Research Center is building the one weapon that can end them. Hold the walls. Keep the fires lit. Buy it time."},
]
## Each panel crossfades over the one before it; the first fades in from black.
## A still drifts in a slow zoom and pan (backdrop_drift.gd); a clip holds
## still, since it has its own camera move. Its voice line starts once
## the crossfade is half done, and stops when the panel moves on.
const CROSSFADE_SECONDS := 1.0
const CAPTION_FADE_SECONDS := 1.2
const VOICE_DELAY_SECONDS := 0.5
const CYAN := Color(0.22, 0.83, 0.9)
const DOT_INK := Color(0.78, 0.88, 0.94)

@onready var _art_clip: Control = $ArtClip
## Two art layers that take turns: the next panel fades in on top while the
## previous one keeps moving underneath. Each layer has a hidden video player
## whose frames it shows on a video panel.
@onready var _arts: Array[TextureRect] = [$ArtClip/ArtA, $ArtClip/ArtB]
@onready var _caption: Label = $Caption
@onready var _dots: Control = $Dots
@onready var _hint: RichTextLabel = $Hint
@onready var _skip: Button = $SkipButton
@onready var _voice: AudioStreamPlayer = $Voice

var _index := -1
var _panel_seconds := 0.0
## The shown panel's voice line has not started yet.
var _voice_due := false

func _ready() -> void:
	visible = false
	set_process(false)
	_skip.pressed.connect(close)
	_dots.draw.connect(_draw_dots)

func seen() -> bool:
	return FileAccess.file_exists(SEEN_FLAG_PATH)

func mark_seen() -> void:
	if FileAccess.open(SEEN_FLAG_PATH, FileAccess.WRITE) == null:
		push_warning("story intro: cannot write %s" % SEEN_FLAG_PATH)

func play() -> void:
	visible = true
	set_process(true)
	_show_panel(0)

func close() -> void:
	if not visible:
		return
	visible = false
	set_process(false)
	_index = -1
	for art in _arts:
		art.texture = null
		var video := art.get_node("Video") as VideoStreamPlayer
		video.stop()
		video.stream = null
	_voice.stop()
	_voice.stream = null
	_voice_due = false
	closed.emit()

func advance() -> void:
	if _index >= PANELS.size() - 1:
		close()
	else:
		_show_panel(_index + 1)

## The shown panel, 0-based; -1 while closed.
func panel_index() -> int:
	return _index

## The art layer of the shown panel.
func shown_art() -> TextureRect:
	return _arts[maxi(_index, 0) % 2]

## The video player of the shown panel's art layer.
func shown_video() -> VideoStreamPlayer:
	return shown_art().get_node("Video") as VideoStreamPlayer

## The voice-line player: it holds the shown panel's line.
func voice() -> AudioStreamPlayer:
	return _voice

func _show_panel(index: int) -> void:
	_index = index
	_panel_seconds = 0.0
	var panel: Dictionary = PANELS[index]
	var art := shown_art()
	# Moving on in the middle of a crossfade leaves the outgoing layer partly
	# faded, and the layer reused below is about to go transparent: finish the
	# outgoing layer first, so the dark backdrop never shows through.
	if index > 0:
		_arts[(index + 1) % 2].modulate.a = 1.0
	var video := shown_video()
	if panel.has("video"):
		video.stream = load(str(panel["video"])) as VideoStream
		video.play()
		art.texture = video.get_video_texture()
		art.restart(0.0)
	else:
		video.stop()
		video.stream = null
		art.texture = load(str(panel["art"])) as Texture2D
		# Alternate the drift so consecutive panels do not slide the same way.
		art.restart(-1.0 if index % 2 == 0 else 1.0)
	_art_clip.move_child(art, -1)
	_voice.stop()
	_voice.stream = load(str(panel["voice"])) as AudioStream
	_voice_due = true
	_caption.text = str(panel["caption"])
	var last := index == PANELS.size() - 1
	_hint.text = "[right]Click or Space to %s  [color=#38d3e6]›[/color][/right]" % (
		"begin" if last else "continue")
	_dots.queue_redraw()
	_animate(0.0)

## Unscaled process time: the smokes raise Engine.time_scale.
func _process(delta: float) -> void:
	_panel_seconds += delta / Engine.time_scale
	var elapsed := _panel_seconds
	if elapsed >= float(PANELS[_index]["seconds"]) and _index < PANELS.size() - 1:
		_show_panel(_index + 1)
		return
	if _voice_due and elapsed >= VOICE_DELAY_SECONDS:
		_voice_due = false
		_voice.play()
	_animate(elapsed)

func _animate(elapsed: float) -> void:
	shown_art().modulate.a = clampf(elapsed / CROSSFADE_SECONDS, 0.0, 1.0)
	_caption.modulate.a = clampf(elapsed / CAPTION_FADE_SECONDS, 0.0, 1.0)

func _gui_input(event: InputEvent) -> void:
	var click := event as InputEventMouseButton
	if click != null and click.pressed and click.button_index == MOUSE_BUTTON_LEFT:
		advance()
	accept_event()

## Runs before the controller's own _input (deeper nodes first), so Tab, Esc
## and the order keys never reach the HUD underneath.
func _input(event: InputEvent) -> void:
	if not visible or not event is InputEventKey:
		return
	get_viewport().set_input_as_handled()
	var key := event as InputEventKey
	if not key.pressed or key.echo:
		return
	match key.keycode:
		KEY_ESCAPE:
			close()
		KEY_SPACE, KEY_ENTER, KEY_KP_ENTER:
			advance()

func _draw_dots() -> void:
	var gap := 22.0
	var radius := 6.5
	var start := Vector2(_dots.size.x * 0.5 - gap * (PANELS.size() - 1) * 0.5, _dots.size.y * 0.5)
	for slot in PANELS.size():
		var center := start + Vector2(gap * slot, 0.0)
		var diamond := _diamond(center, radius)
		if slot == _index:
			_dots.draw_colored_polygon(_diamond(center, radius + 4.0), Color(CYAN, 0.25))
			_dots.draw_colored_polygon(diamond, CYAN)
		elif slot < _index:
			_dots.draw_colored_polygon(diamond, Color(DOT_INK, 0.45))
		var outline := diamond.duplicate()
		outline.append(diamond[0])
		_dots.draw_polyline(outline, CYAN if slot == _index else Color(DOT_INK, 0.55), 1.5, true)

static func _diamond(center: Vector2, radius: float) -> PackedVector2Array:
	return PackedVector2Array([center + Vector2(0.0, -radius), center + Vector2(radius, 0.0),
		center + Vector2(0.0, radius), center + Vector2(-radius, 0.0)])
