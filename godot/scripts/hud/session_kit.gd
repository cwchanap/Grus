extends RefCounted

## What the session screens share: placement in the mockups' 1280x720
## coordinates, the medallion and label factories and the mockups' flat vector
## glyphs.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")

const CANVAS := Vector2(1280, 720)
## Anchor points: a placed control keeps its distance from this point of the
## window as the window grows.
const CENTER := Vector2(0.5, 0.5)
const LEFT := Vector2(0.0, 0.5)
## Glyphs are rendered this much larger than their view box, then mipmapped.
const GLYPH_SCALE := 6.0

const GLYPHS := {
	# The all-but-invisible dot widens the trimmed bounds, so the triangle
	# sits optically centred on its button.
	"play": '<svg xmlns="http://www.w3.org/2000/svg" width="42" height="44" viewBox="-4 0 42 44"><path d="M-4 22h1v1h-1z" fill="#000" fill-opacity="0.008"/><path d="M3 2l33 20L3 42z" fill="#e6feff"/></svg>',
	"replay": '<svg xmlns="http://www.w3.org/2000/svg" width="34" height="34" viewBox="0 0 34 34"><path d="M28 17a11 11 0 1 1-4-8.5" fill="none" stroke="#d6fbff" stroke-width="4.5"/><path d="M27 2v9h-9z" fill="#d6fbff"/></svg>',
	"power": '<svg xmlns="http://www.w3.org/2000/svg" width="30" height="30" viewBox="0 0 30 30"><path d="M9 5.5a12 12 0 1 0 12 0M15 1v13" fill="none" stroke="#ff9a86" stroke-width="4" stroke-linecap="round"/></svg>',
	"story": '<svg xmlns="http://www.w3.org/2000/svg" width="46" height="40" viewBox="0 0 46 40"><rect x="1.5" y="1.5" width="43" height="37" rx="5" fill="#0a1118" stroke="#a6f6ff" stroke-width="3"/><path d="M17 11l15 9-15 9z" fill="#4fe6f7"/></svg>',
	"check": '<svg xmlns="http://www.w3.org/2000/svg" width="30" height="30" viewBox="0 0 30 30"><path d="M4 16l8 8L27 6" fill="none" stroke="#5fe08a" stroke-width="6" stroke-linecap="round" stroke-linejoin="round"/></svg>',
	"cross": '<svg xmlns="http://www.w3.org/2000/svg" width="26" height="26" viewBox="0 0 26 26"><path d="M4 4l18 18M22 4L4 22" stroke="#ff6a50" stroke-width="6" stroke-linecap="round"/></svg>',
	"arrow": '<svg xmlns="http://www.w3.org/2000/svg" width="22" height="20" viewBox="0 0 22 20"><path d="M2 7h9V2l9 8-9 8v-5H2z" fill="#eef6fb" stroke="#0a1016" stroke-width="1.5"/></svg>',
	"go": '<svg xmlns="http://www.w3.org/2000/svg" width="30" height="32" viewBox="0 0 30 32"><path d="M3 2l25 14L3 30z" fill="#062a33"/></svg>',
	"camera": '<svg xmlns="http://www.w3.org/2000/svg" width="54" height="52" viewBox="0 0 54 52"><rect x="9" y="10" width="36" height="32" rx="4" fill="#8fa6b8" stroke="#fff" stroke-width="3"/><path d="M27 0l7 7H20zM27 52l7-7H20zM0 26l6-7v14zM54 26l-6-7v14z" fill="#4fe6f7"/></svg>',
	"minimap": '<svg xmlns="http://www.w3.org/2000/svg" width="76" height="56" viewBox="0 0 76 56"><rect x="1.5" y="1.5" width="73" height="53" rx="6" fill="#1b2733" stroke="#6b8296" stroke-width="3"/><rect x="24" y="14" width="28" height="28" fill="#8fa6b8" stroke="#58a9ff" stroke-width="2"/><rect x="32" y="20" width="24" height="14" fill="none" stroke="#fff" stroke-width="2"/></svg>',
}

static var _glyphs := {}

static func glyph(key: String) -> Texture2D:
	if not _glyphs.has(key):
		var image := Image.new()
		image.load_svg_from_string(GLYPHS[key], GLYPH_SCALE)
		image.generate_mipmaps()
		_glyphs[key] = ImageTexture.create_from_image(image)
	return _glyphs[key]

## Adds `node` at the mockup's `rect`.
static func place(parent: Control, node: Control, node_name: String, rect: Rect2,
		anchor := CENTER) -> void:
	node.name = node_name
	node.anchor_left = anchor.x
	node.anchor_right = anchor.x
	node.anchor_top = anchor.y
	node.anchor_bottom = anchor.y
	var at := rect.position - anchor * CANVAS
	node.offset_left = at.x
	node.offset_top = at.y
	node.offset_right = at.x + rect.size.x
	node.offset_bottom = at.y + rect.size.y
	parent.add_child(node)

## A full-window layer that lets clicks through to whatever is behind it.
static func fill_layer(parent: Control, node_name: String, node: Control = null) -> Control:
	var layer := node if node != null else Control.new()
	layer.name = node_name
	layer.mouse_filter = Control.MOUSE_FILTER_IGNORE
	layer.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	parent.add_child(layer)
	return layer

static func medallion(diameter: float, family: HudStyle.Family, art: Texture2D,
		art_scale: float) -> RoundButton:
	var button := RoundButton.new()
	button.diameter = diameter
	button.family = family
	button.art = art
	button.art_scale = art_scale
	return button

## A line of display text centred in its rect, whatever script it is in.
static func label(text: String, size: int, color := HudStyle.TEXT) -> Label:
	var node := Label.new()
	node.text = text
	node.horizontal_alignment = HORIZONTAL_ALIGNMENT_CENTER
	node.vertical_alignment = VERTICAL_ALIGNMENT_CENTER
	node.mouse_filter = Control.MOUSE_FILTER_IGNORE
	node.add_theme_font_override("font", HudStyle.FONT)
	node.add_theme_font_size_override("font_size", size)
	node.add_theme_color_override("font_color", color)
	return node

## A picture that is neither clicked nor named (art, arrows).
static func picture(texture: Texture2D, stretch := TextureRect.STRETCH_KEEP_ASPECT_CENTERED) -> TextureRect:
	var node := TextureRect.new()
	node.texture = texture
	node.expand_mode = TextureRect.EXPAND_IGNORE_SIZE
	node.stretch_mode = stretch
	node.mouse_filter = Control.MOUSE_FILTER_IGNORE
	node.texture_filter = CanvasItem.TEXTURE_FILTER_LINEAR_WITH_MIPMAPS
	return node

static func shade(color: Color) -> ColorRect:
	var node := ColorRect.new()
	node.color = color
	node.mouse_filter = Control.MOUSE_FILTER_IGNORE
	return node

## `m:ss`, as every clock in the HUD reads.
static func clock(seconds: float) -> String:
	var whole := int(seconds)
	return "%d:%02d" % [whole / 60, whole % 60]
