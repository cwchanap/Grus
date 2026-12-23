extends Control

## The controls as pictures: ten tiles of "this mouse button or key → that".
## They name themselves on hover. Shown on Pause and from Start.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const KeyCap := preload("res://scripts/hud/key_cap.gd")
const Kit := preload("res://scripts/hud/session_kit.gd")

const TILE_SIZE := Vector2(204, 92)
const COLUMN_X := 82.0
const COLUMN_STEP := 228.0
const ROW_STEP := 116.0
## Pictures and keys inside a tile are [type, value, rect].
const ART := "art"
const KEY := "key"

## Top of the first row, in mockup coordinates. Set before adding to the tree.
var top := 330.0
var _tiles: Array[Tile] = []

func _ready() -> void:
	mouse_filter = MOUSE_FILTER_IGNORE
	var keys := HudHelpers.physical_key_hints()
	var wasd: String = keys.wasd
	var mouse_left := HudStyle.icon("status", "mouse_left")
	var mouse_right := HudStyle.icon("status", "mouse_right")
	var research_center := HudStyle.kind_art("ResearchCenter")
	var tiles := [
		[_art(mouse_left, 18, 12, 70), _arrow(96), _art(HudStyle.kind_art("Guard"), 126, 14, 64)],
		[_art(mouse_right, 14, 12, 70), _arrow(96), _art(HudStyle.icon("actions", "Move"), 126, 14, 64)],
		[_key(keys.q, 12, 38), _art(mouse_right, 50, 14, 64), _arrow(108),
			_art(HudStyle.icon("actions", "AttackMove"), 134, 14, 62)],
		[_key(keys.e, 26, 44), _arrow(96), _art(HudStyle.icon("actions", "Stop"), 126, 14, 64)],
		[_key("Ctrl", 10, 50), _key("1–9", 66, 44), _arrow(114),
			_art(HudStyle.kind_art("Guard"), 134, 22, 46),
			_art(HudStyle.kind_art("Rifleman"), 156, 26, 46)],
		[_key("Tab", 18, 66), _arrow(96), _art(HudStyle.icon("underground", "Excavate"), 126, 14, 64)],
		[_key("Esc", 18, 66), _arrow(96), _art(HudStyle.icon("actions", "Pause"), 126, 14, 64)],
		[_art(HudStyle.icon("status", "mouse_wheel"), 16, 12, 70), _arrow(88),
			_art(research_center, 112, 48, 26), _art(research_center, 134, 14, 58)],
		[_wasd_key(wasd[0], 46, 6), _wasd_key(wasd[1], 10, 47), _wasd_key(wasd[2], 46, 47),
			_wasd_key(wasd[3], 82, 47), _arrow(118), [ART, Kit.glyph("camera"), Rect2(142, 20, 54, 52)]],
		[_art(mouse_left, 14, 12, 70), _arrow(88), [ART, Kit.glyph("minimap"), Rect2(116, 18, 76, 56)]],
	]
	for i in tiles.size():
		var tile := Tile.new()
		tile.items = tiles[i]
		Kit.place(self, tile, "Tile" + str(i), Rect2(
			Vector2(COLUMN_X + (i % 5) * COLUMN_STEP, top + (i / 5) * ROW_STEP), TILE_SIZE))
		_tiles.append(tile)
	_apply_names()

func _notification(what: int) -> void:
	if what == NOTIFICATION_TRANSLATION_CHANGED and is_node_ready():
		_apply_names()

func _apply_names() -> void:
	var keys := HudHelpers.physical_key_hints()
	var names: Array[String] = [
		tr("Select (click or drag)"),
		tr("Move, gather or attack"),
		tr("Attack-move (%s)") % keys.q,
		tr("Stop (%s)") % keys.e,
		tr("Control groups"),
		tr("Underground"),
		tr("Pause"),
		tr("Zoom"),
		tr("Move the camera (or right-drag)"),
		tr("Minimap: click to recenter"),
	]
	for i in _tiles.size():
		_tiles[i].tooltip_text = names[i]
		_tiles[i].accessibility_name = names[i]

static func _art(texture: Texture2D, x: float, y: float, side: float) -> Array:
	return [ART, texture, Rect2(x, y, side, side)]

static func _arrow(x: float) -> Array:
	return [ART, Kit.glyph("arrow"), Rect2(x, 37, 22, 20)]

static func _key(text: String, x: float, width: float) -> Array:
	return [KEY, text, Rect2(x, 24, width, 42)]

static func _wasd_key(text: String, x: float, y: float) -> Array:
	return [KEY, text, Rect2(x, y, 32, 34)]

class Tile extends Control:
	var items: Array = []
	var _plate := HudStyle.dock_box()

	func _ready() -> void:
		theme = HudStyle.tooltip_theme()
		texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
		for item in items:
			if item[0] != KEY:
				continue
			var cap := KeyCap.new()
			var rect: Rect2 = item[2]
			cap.cap_height = rect.size.y
			cap.min_width = rect.size.x
			cap.text = item[1]
			cap.position = rect.position
			add_child(cap)

	func _draw() -> void:
		_plate.draw(get_canvas_item(), Rect2(Vector2.ZERO, size))
		for item in items:
			if item[0] == ART:
				HudStyle.draw_art(get_canvas_item(), item[1], item[2], false, 0.73)
