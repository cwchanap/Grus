extends RefCounted

## Places a HUD control at its mockup rect on the 1280x720 canvas, anchored so
## a wider or taller window keeps it on the same edge (or centred).

const DESIGN := Vector2(1280, 720)
const TOP_LEFT := Vector2(0, 0)
const TOP := Vector2(0.5, 0)
const TOP_RIGHT := Vector2(1, 0)
const BOTTOM_LEFT := Vector2(0, 1)
const BOTTOM := Vector2(0.5, 1)
const BOTTOM_RIGHT := Vector2(1, 1)

static func pin(control: Control, anchor: Vector2, rect: Rect2) -> void:
	control.anchor_left = anchor.x
	control.anchor_right = anchor.x
	control.anchor_top = anchor.y
	control.anchor_bottom = anchor.y
	var from := rect.position - anchor * DESIGN
	control.offset_left = from.x
	control.offset_top = from.y
	control.offset_right = from.x + rect.size.x
	control.offset_bottom = from.y + rect.size.y

## A view's own full-screen root never takes the pointer from the world.
static func fill_screen(view: Control) -> void:
	view.set_anchors_and_offsets_preset(Control.PRESET_FULL_RECT)
	view.mouse_filter = Control.MOUSE_FILTER_IGNORE
