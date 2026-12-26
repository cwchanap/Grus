extends Node3D

const BuildingView := preload("res://scripts/building_view.gd")
const TEXTURES := {
	"Food": preload("res://assets/resources/painted/food.png"),
	"Scrap": preload("res://assets/resources/painted/scrap.png"),
	"Coal": preload("res://assets/resources/painted/coal.png"),
}

var _styled_kind := ""

func _ready() -> void:
	add_to_group("resource_views")

func _process(_delta: float) -> void:
	if not has_meta("resource_kind"):
		return
	var kind := str(get_meta("resource_kind"))
	if kind == _styled_kind:
		return
	_styled_kind = kind
	# The bridge stamps the kind once at spawn and it never changes: style
	# once, then stop polling every frame.
	set_process(false)
	var previous := get_node_or_null("Model")
	if previous != null:
		remove_child(previous)
		previous.queue_free()
	var texture: Texture2D = TEXTURES.get(kind)
	if texture == null:
		push_error("resource_view: no painted sprite for resource_kind '%s'" % kind)
		return
	var model := Node3D.new()
	model.name = "Model"
	var sprite := Sprite3D.new()
	sprite.name = "Sprite"
	sprite.texture = texture
	sprite.billboard = BaseMaterial3D.BILLBOARD_DISABLED
	sprite.shaded = false
	sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS
	sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	BuildingView.layout_painted_sprite(sprite, 1.5, 1.0,
		BuildingView.sprite_pitch_degrees(get_viewport()))
	model.add_child(sprite)
	add_child(model)
