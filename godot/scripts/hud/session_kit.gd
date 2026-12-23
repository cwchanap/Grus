extends RefCounted

## What the session screens share: placement in the mockups' 1280x720
## coordinates, the medallion and label factories and the mockups' flat vector
## glyphs for what has no painted icon.

const HudStyle := preload("res://scripts/hud/hud_style.gd")
const HudHelpers := preload("res://scripts/hud_helpers.gd")
const RoundButton := preload("res://scripts/hud/round_button.gd")

const CANVAS := Vector2(1280, 720)
## Anchor points: a placed control keeps its distance from this point of the
## window as the window grows.
const CENTER := Vector2(0.5, 0.5)
const LEFT := Vector2(0.0, 0.5)
## Glyphs are rendered this much larger than their view box, then mipmapped.
const GLYPH_SCALE := 6.0
## A painted icon's share of its medallion.
const ICON_SCALE := 0.62

const GLYPHS := {
	"arrow": '<svg xmlns="http://www.w3.org/2000/svg" width="22" height="20" viewBox="0 0 22 20"><path d="M2 7h9V2l9 8-9 8v-5H2z" fill="#eef6fb" stroke="#0a1016" stroke-width="1.5"/></svg>',
	"camera": '<svg xmlns="http://www.w3.org/2000/svg" width="54" height="52" viewBox="0 0 54 52"><rect x="9" y="10" width="36" height="32" rx="4" fill="#8fa6b8" stroke="#fff" stroke-width="3"/><path d="M27 0l7 7H20zM27 52l7-7H20zM0 26l6-7v14zM54 26l-6-7v14z" fill="#4fe6f7"/></svg>',
	"minimap": '<svg xmlns="http://www.w3.org/2000/svg" width="76" height="56" viewBox="0 0 76 56"><rect x="1.5" y="1.5" width="73" height="53" rx="6" fill="#1b2733" stroke="#6b8296" stroke-width="3"/><rect x="24" y="14" width="28" height="28" fill="#8fa6b8" stroke="#58a9ff" stroke-width="2"/><rect x="32" y="20" width="24" height="14" fill="none" stroke="#fff" stroke-width="2"/></svg>',
}

static var _glyphs := {}

## A painted icon from assets/ui/icons/actions.
static func action_icon(kind: String) -> Texture2D:
	return HudHelpers.icon_for_kind("actions", kind)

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

