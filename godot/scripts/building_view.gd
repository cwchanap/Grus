extends Node3D

## The bridge pushes building state on first sight and transitions: `complete`
## flips the shared painted construction-site sprite for the kind's finished
## presentation — a painted Sprite3D for every catalogue kind, with Wall and
## Gate choosing their directional sheet — exactly once, while quantized
## construction progress grows the clipped sprite bottom-up over the site.
## `cold` toggles a reversible icy tint. Neither flag is polled — Rust is
## authoritative — and pushes arriving before the stamped building_kind
## metadata just cache until _process first sees it.
const SITE_TEXTURE := preload("res://assets/structures/painted/construction_site.png")
const PAINTED := {
	"ResearchCenter": preload("res://assets/structures/painted/research_center.png"),
	"Bunkhouse": preload("res://assets/structures/painted/bunkhouse.png"),
	"Depot": preload("res://assets/structures/painted/depot.png"),
	"Barracks": preload("res://assets/structures/painted/barracks.png"),
	"GunTurret": preload("res://assets/structures/painted/gun_turret.png"),
	"CoalFurnace": preload("res://assets/structures/painted/coal_furnace.png"),
	"FlameTower": preload("res://assets/structures/painted/flame_tower.png"),
	"CrystalLance": preload("res://assets/structures/painted/crystal_lance.png"),
}
## Wall and Gate directional sheets (HPA-1105/HPA-1108); the same paths
## `painted_texture_path` builds for smoke assertions and the placement ghost.
const SHAPED_PAINTED := {
	"Wall": {
		"horizontal": preload("res://assets/structures/painted/wall_horizontal.png"),
		"vertical": preload("res://assets/structures/painted/wall_vertical.png"),
		"corner": preload("res://assets/structures/painted/wall_corner.png"),
	},
	"Gate": {
		"horizontal": preload("res://assets/structures/painted/gate_horizontal.png"),
		"vertical": preload("res://assets/structures/painted/gate_vertical.png"),
	},
}
## Sprite presentation: the quad pitches to match the active Camera3D's view
## tilt (default 54° when no camera is active) and its bottom image edge sits on
## the camera-side (+z) footprint edge a hair above the ground (the painted PNG
## already carries its baked contact shadow, so the sun must not cast a second
## one).
const DEFAULT_SPRITE_PITCH_DEGREES := 54.0
const GROUND_LIFT := 0.01
## The rising finished-art clip sits a hair in front of the site sprite, and
## the site clone fades out behind the finished sprite on live completion.
const RISE_DEPTH_NUDGE := 0.005
const SITE_FADE_SECONDS := 0.35
## World-space camera-up gaps in the unfinished bar stack: progress bar above
## the highest visible art, health bar above the progress bar.
const BAR_ART_GAP := 0.08
const BAR_STACK_GAP := 0.08
## Shared alpha threshold for the opaque-pixel cache (health bar seat and
## silhouette picking read the same mask).
const ALPHA_THRESHOLD := 0.1
## Cold reads as a subtle reversible icy tint on painted sprite kinds;
## warm returns to WHITE.
const COLD_TINT := Color(0.72, 0.83, 1.0, 1.0)

@onready var health_bar: MeshInstance3D = $HealthBar
@onready var build_progress_bar: Node3D = $BuildProgressBar
@onready var build_progress_back: MeshInstance3D = $BuildProgressBar/Back
@onready var build_progress_fill: MeshInstance3D = $BuildProgressBar/Fill
@onready var build_dust: CPUParticles3D = $BuildDust

## One shared per-texture opaque-pixel cache (HPA-697): health-bar seating
## here and camera-ray hit-testing in battlefield_controller both read the
## same thresholded BitMap instead of scanning raw pixels per query.
static var _alpha_masks := {}
static var _opaque_tops := {}
static var _opaque_spans := {}
var _styled_kind := ""
var _complete := false
var _cold := false
var _progress := 0.0
var _actively_building := false
var _health_ratio := 1.0
var _sprite_root_scale := Vector2.ZERO
## Wall/Gate directional sheet: "horizontal", "vertical" or "corner"
## (Gate never uses corner). Recomputed by the controller from live
## neighbours; persists across completion and late attaches.
var wall_shape := "horizontal"

func _ready() -> void:
	add_to_group("building_views")
	set_notify_transform(true)

## The valid art geometry under a model for bounds/picking scanners: a
## mesh with geometry or a textured Sprite3D — both expose get_aabb().
## Sprite3D specifically, never the wider SpriteBase3D: AnimatedSprite3D
## carries sprite_frames, not texture, so a base-class read script-errors
## instead of filtering the node out.
static func art_geometry(node: Node) -> GeometryInstance3D:
	if node is MeshInstance3D:
		var mesh_instance := node as MeshInstance3D
		return null if mesh_instance.mesh == null else mesh_instance
	if node is Sprite3D:
		var sprite := node as Sprite3D
		return null if sprite.texture == null else sprite
	return null

## Whether geometry under `model` is actually rendered: the geometry node
## and every ancestor through `model` itself must be visible — a hidden
## mesh still carries triangles and bounds but supplies no pixels. The view
## root's own visibility stays the caller's call: fog hides live views and
## standalone probes inspect views whose root was never shown.
static func art_rendered(art: GeometryInstance3D, model: Node) -> bool:
	var ancestor: Node = art
	var stop := model.get_parent()
	while ancestor != null and ancestor != stop:
		if ancestor is Node3D and not (ancestor as Node3D).visible:
			return false
		ancestor = ancestor.get_parent()
	return true

## Thresholded opaque mask for a texture, cached per file-backed texture
## resource (anonymous runtime ImageTextures stay uncached so transient test
## textures are not pinned until process exit).
static func alpha_mask(texture: Texture2D) -> BitMap:
	if texture == null:
		return null
	var cacheable := not texture.resource_path.is_empty()
	if cacheable and _alpha_masks.has(texture):
		return _alpha_masks[texture]
	var image := texture.get_image()
	if image == null:
		return null
	if image.is_compressed():
		image.decompress()
	var mask := BitMap.new()
	mask.create_from_image_alpha(image, ALPHA_THRESHOLD)
	if cacheable:
		_alpha_masks[texture] = mask
	return mask

## Topmost opaque row's horizontal center, in texture pixel coordinates
## (x = column, y = row from the top) — the visually opaque artwork top,
## not the full quad top with its near-transparent halo pixels. Returns
## Vector2.INF when the texture has no opaque pixel at all.
static func opaque_top_pixels(texture: Texture2D) -> Vector2:
	if texture == null:
		return Vector2.INF
	var cacheable := not texture.resource_path.is_empty()
	if cacheable and _opaque_tops.has(texture):
		return _opaque_tops[texture]
	var measured := _measure_opaque(texture)
	if cacheable:
		_opaque_tops[texture] = measured[0]
		_opaque_spans[texture] = measured[1]
	return measured[0]

## Vertical opaque extent of a texture in pixel rows: (top_row, bottom_row),
## both inclusive, sharing the file-backed BitMap cache with
## opaque_top_pixels (anonymous runtime ImageTextures stay uncached).
## Returns Vector2i(-1, -1) when the texture has no opaque pixel.
static func opaque_vertical_span(texture: Texture2D) -> Vector2i:
	if texture == null:
		return Vector2i(-1, -1)
	var cacheable := not texture.resource_path.is_empty()
	if cacheable and _opaque_spans.has(texture):
		return _opaque_spans[texture]
	var measured := _measure_opaque(texture)
	if cacheable:
		_opaque_tops[texture] = measured[0]
		_opaque_spans[texture] = measured[1]
	return measured[1]

## Scan the shared opaque BitMap from both ends: [top_center_row, span]. The
## top row's horizontal centre ignores the near-transparent halo around the
## art, and each scan stops at the first opaque row so only the transparent
## margin is read.
static func _measure_opaque(texture: Texture2D) -> Array:
	var top := Vector2.INF
	var span := Vector2i(-1, -1)
	var mask := alpha_mask(texture)
	if mask != null:
		var size := mask.get_size()
		for row in int(size.y):
			var first := -1
			var last := -1
			for col in int(size.x):
				if mask.get_bitv(Vector2i(col, row)):
					if first < 0:
						first = col
					last = col
			if first >= 0:
				top = Vector2((first + last) * 0.5, row)
				span.x = row
				break
		if span.x >= 0:
			for row in range(int(size.y) - 1, span.x - 1, -1):
				for col in int(size.x):
					if mask.get_bitv(Vector2i(col, row)):
						span.y = row
						break
				if span.y >= 0:
					break
	return [top, span]

## Sprite-local 3D point of a texture pixel (coordinates as returned by
## opaque_top_pixels; image rows run top-down, sprite-local +y is up). A
## horizontally flipped sprite (painted units facing left) mirrors columns;
## a region-clipped sprite maps full-texture pixels into its region window.
static func sprite_local_from_pixel(sprite: SpriteBase3D, pixel: Vector2) -> Vector3:
	var rect := sprite.get_item_rect()
	if sprite is Sprite3D and (sprite as Sprite3D).region_enabled:
		pixel -= (sprite as Sprite3D).region_rect.position
	var col := rect.size.x - pixel.x if sprite.flip_h else pixel.x
	return Vector3(
		sprite.pixel_size * (rect.position.x + col),
		sprite.pixel_size * (rect.position.y + rect.size.y - pixel.y),
		0.0)

## Texture pixel under a sprite-local point (the picking ray's triangle
## hit), image rows top-down. Returns Vector2.INF outside the drawn rect.
static func sprite_pixel_from_local(sprite: SpriteBase3D, local: Vector3) -> Vector2:
	if sprite.pixel_size <= 0.0:
		return Vector2.INF
	var rect := sprite.get_item_rect()
	var col := local.x / sprite.pixel_size - rect.position.x
	if sprite.flip_h:
		col = rect.size.x - col
	var row := rect.size.y - (local.y / sprite.pixel_size - rect.position.y)
	if col < 0.0 or row < 0.0 or col >= rect.size.x or row >= rect.size.y:
		return Vector2.INF
	var pixel := Vector2(col, row)
	if sprite is Sprite3D and (sprite as Sprite3D).region_enabled:
		pixel += (sprite as Sprite3D).region_rect.position
	return pixel

## Whether the texel at a texture pixel coordinate is opaque under the
## shared threshold — the same mask that seats the health bar.
static func pixel_opaque(texture: Texture2D, pixel: Vector2) -> bool:
	if texture == null or pixel == Vector2.INF:
		return false
	var mask := alpha_mask(texture)
	if mask == null:
		return false
	var col := int(pixel.x)
	var row := int(pixel.y)
	var size := mask.get_size()
	if col < 0 or row < 0 or col >= size.x or row >= size.y:
		return false
	return mask.get_bitv(Vector2i(col, row))

func _process(_delta: float) -> void:
	if not has_meta("building_kind"):
		return
	_styled_kind = str(get_meta("building_kind"))
	# The kind meta is stamped once at spawn and never changes, and every
	# later state change arrives through set_state — style once, then stop
	# polling every frame.
	if _attach_model():
		set_process(false)

## Rust value-gates authoritative state pushes. These flags also preserve
## early state and make repeated completion or cold pushes idempotent.
## `progress` is the quantized 5% construction ratio (1.0 when complete);
## `actively_building` is true while an arrived worker constructs the site.
func set_state(complete: bool, cold: bool, progress: float, actively_building: bool) -> void:
	var finishing := complete and not _complete
	_complete = complete
	_progress = clampf(progress, 0.0, 1.0)
	_actively_building = actively_building
	if cold != _cold:
		_cold = cold
		_apply_cold()
	if _styled_kind == "":
		# Pushed before building_kind metadata was stamped (or before
		# _process first saw it): the cached flags drive the first
		# _attach_model, so a seeded-complete building renders its final
		# model without ever flashing the site.
		return
	_apply_build_feedback()
	if finishing:
		_spawn_fading_site()
		set_process(not _attach_model())
	elif not complete:
		_apply_construction_progress()

## In-world construction feedback: the progress track is visible strictly
## while unfinished with a left-anchored fill, and dust emits only while an
## arrived builder works the site.
func _apply_build_feedback() -> void:
	if build_progress_bar == null:
		return
	build_progress_bar.visible = not _complete
	var ratio := clampf(_progress, 0.0, 1.0)
	# Only X animates: the scene's +Y/+Z offsets keep Fill's camera-visible
	# top and front faces above/in front of Back while the left edge stays
	# anchored at -0.5.
	if ratio > 0.0:
		build_progress_fill.visible = true
		build_progress_fill.scale.x = ratio
		build_progress_fill.position.x = -0.5 + 0.5 * ratio
	else:
		build_progress_fill.visible = false
		build_progress_fill.scale.x = 1.0
		build_progress_fill.position.x = -0.5
	build_dust.emitting = (not _complete) and _actively_building

## Grow the clipped finished sprite in place while the site is unfinished;
## no Model rebuild between 5% pushes.
func _apply_construction_progress() -> void:
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	var rise := model.get_node_or_null("RiseSprite") as Sprite3D
	if rise != null:
		_apply_rise_clip(rise)
	_seat_health_bar()

## Live false -> true handoff: leave a fading copy of the site sprite behind
## the finished Model for a short real-time beat. Seeded/early-complete views
## never reach this path.
func _spawn_fading_site() -> void:
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	var site := model.get_node_or_null("SiteSprite") as Sprite3D
	if site == null:
		return
	var holder := Node3D.new()
	holder.name = "FadingSite"
	holder.transform = model.transform
	add_child(holder)
	var clone := site.duplicate() as Sprite3D
	clone.position = site.position - site.basis.z * RISE_DEPTH_NUDGE
	clone.render_priority = -1
	holder.add_child(clone)
	var tween := create_tween().set_ignore_time_scale(true)
	tween.tween_property(clone, "modulate:a", 0.0, SITE_FADE_SECONDS)
	tween.tween_callback(holder.queue_free)

func _attach_model() -> bool:
	var instance: Node = null
	if not _complete:
		instance = _site_model()
	else:
		var texture := _painted_texture(_styled_kind, wall_shape)
		if texture != null:
			instance = _painted_sprite_node(texture)
		else:
			_sprite_root_scale = Vector2.ZERO
			# A kind whose art has not landed yet must still render and be
			# debuggable — an invisible building would silently stand.
			push_warning("building_view: no model for building_kind '%s', using placeholder" % _styled_kind)
			instance = _placeholder()
	if instance == null:
		# The bridge root transform (footprint scale) has not landed yet;
		# keep polling and retry the attach once it has.
		return false
	var model := instance as Node3D
	if model == null:
		instance.free()
		push_error("building_view: failed to instantiate model for '%s'" % _styled_kind)
		return false
	var previous := get_node_or_null("Model")
	if previous != null:
		remove_child(previous)
		previous.queue_free()
	model.name = "Model"
	add_child(model)
	_apply_cold()
	_apply_build_feedback()
	_seat_health_bar()
	return true

static func sprite_pitch_degrees(viewport: Viewport) -> float:
	var cam := viewport.get_camera_3d() if viewport != null else null
	if cam != null:
		return clampf(rad_to_deg(atan2(cam.global_basis.z.y, cam.global_basis.z.z)), 0.0, 90.0)
	return DEFAULT_SPRITE_PITCH_DEGREES

## Bottom-anchored painted quad shared by building views, the placement
## ghost, lost-Gate marks and ruins: the image bottom edge sits on the
## camera-side footprint edge a hair above the ground. Callers whose root is
## footprint-scaled cancel that scale around it first.
static func layout_painted_sprite(sprite: Sprite3D, width: float, depth: float, pitch_deg: float) -> void:
	var tex_w := float(sprite.texture.get_width())
	sprite.centered = false
	sprite.offset = Vector2(-0.5 * tex_w, 0.0)
	sprite.pixel_size = width / tex_w
	sprite.rotation_degrees = Vector3(-pitch_deg, 0.0, 0.0)
	sprite.position = Vector3(0.0, GROUND_LIFT, 0.5 * depth)

## Resource path of the painted texture for a catalogue kind. PAINTED kinds
## use `painted/<snake>.png`; Wall and Gate select their directional sheet by
## `shape` ("horizontal", "vertical" or "corner"); unknown kinds return "".
static func painted_texture_path(kind: String, shape: String = "horizontal") -> String:
	if SHAPED_PAINTED.has(kind):
		var sheets: Dictionary = SHAPED_PAINTED[kind]
		var resolved := shape if sheets.has(shape) else "horizontal"
		return "res://assets/structures/painted/%s_%s.png" % [kind.to_snake_case(), resolved]
	if PAINTED.has(kind):
		return "res://assets/structures/painted/%s.png" % kind.to_snake_case()
	return ""

## Resolved texture behind `painted_texture_path`, with the horizontal sheet
## as the fallback for an unknown Wall/Gate shape.
static func _painted_texture(kind: String, shape: String = "horizontal") -> Texture2D:
	if SHAPED_PAINTED.has(kind):
		var sheets: Dictionary = SHAPED_PAINTED[kind]
		return sheets.get(shape, sheets["horizontal"])
	return PAINTED.get(kind)

## Swap a Wall/Gate's directional sheet on the existing sprites in place:
## the finished Sprite or the unfinished site's RiseSprite, re-clipped and
## re-seated. Never replaces Model; the shape persists for a late attach.
func set_wall_shape(shape: String) -> void:
	wall_shape = shape
	if _styled_kind != "Wall" and _styled_kind != "Gate":
		return
	var texture := _painted_texture(_styled_kind, wall_shape)
	if texture == null:
		return
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	if _complete:
		var sprite := model.get_node_or_null("Sprite") as Sprite3D
		if sprite != null:
			sprite.texture = texture
	else:
		var rise := model.get_node_or_null("RiseSprite") as Sprite3D
		if rise != null:
			rise.texture = texture
			_apply_rise_clip(rise)
	_seat_health_bar()

func _sprite_pitch_degrees() -> float:
	return sprite_pitch_degrees(get_viewport())

## Bottom-anchored painted quad under a wrapper that cancels the footprint
## scale, so the clipped rise and the finished sprite line up exactly.
func _apply_painted_sprite_layout(holder: Node3D, sprite: Sprite3D, width: float, depth: float, pitch_deg: float) -> void:
	holder.scale = Vector3(1.0 / width, 1.0, 1.0 / depth)
	layout_painted_sprite(sprite, width, depth, pitch_deg)

func _notification(what: int) -> void:
	if what != NOTIFICATION_TRANSFORM_CHANGED or _sprite_root_scale == Vector2.ZERO:
		return
	var width := scale.x
	var depth := scale.z
	if width <= 0.001 or depth <= 0.001 or not is_finite(width) or not is_finite(depth):
		return
	if is_equal_approx(width, _sprite_root_scale.x) and is_equal_approx(depth, _sprite_root_scale.y):
		return
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	if not _relayout_painted_sprites(model, width, depth):
		return
	_sprite_root_scale = Vector2(width, depth)
	if model.has_meta("_cached_art_bounds"):
		model.remove_meta("_cached_art_bounds")
	_seat_health_bar()

func _relayout_painted_sprites(model: Node3D, width: float, depth: float) -> bool:
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if sprites.is_empty():
		return false
	var pitch := _sprite_pitch_degrees()
	var laid_out := false
	for node in sprites:
		var sprite := node as Sprite3D
		if sprite == null or sprite.texture == null:
			continue
		_apply_painted_sprite_layout(model, sprite, width, depth, pitch)
		if sprite.name == "RiseSprite":
			sprite.position += sprite.basis.z * RISE_DEPTH_NUDGE
			_apply_rise_clip(sprite)
		laid_out = true
	return laid_out

func _painted_sprite(holder: Node3D, node_name: String, texture: Texture2D,
		width: float, depth: float, pitch_deg: float) -> Sprite3D:
	var sprite := Sprite3D.new()
	sprite.name = node_name
	sprite.texture = texture
	sprite.billboard = BaseMaterial3D.BILLBOARD_DISABLED
	sprite.shaded = false
	sprite.alpha_cut = SpriteBase3D.ALPHA_CUT_OPAQUE_PREPASS
	sprite.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	sprite.modulate = COLD_TINT if _cold else Color.WHITE
	_apply_painted_sprite_layout(holder, sprite, width, depth, pitch_deg)
	holder.add_child(sprite)
	return sprite

## Unfinished painted kinds show the shared construction site with the
## finished sprite clipped bottom-up on top — Wall and Gate included, using
## their current directional sheet.
func _site_model() -> Node3D:
	var width := scale.x
	var depth := scale.z
	if width <= 0.001 or depth <= 0.001 or not is_finite(width) or not is_finite(depth):
		return null
	var holder := Node3D.new()
	var pitch := _sprite_pitch_degrees()
	var site := _painted_sprite(holder, "SiteSprite", SITE_TEXTURE, width, depth, pitch)
	site.render_priority = 0
	var texture := _painted_texture(_styled_kind, wall_shape)
	if texture != null:
		var rise := _painted_sprite(holder, "RiseSprite", texture, width, depth, pitch)
		rise.region_enabled = true
		rise.render_priority = 1
		rise.position += rise.basis.z * RISE_DEPTH_NUDGE
		# Sprite3D.render_priority is ignored for alpha-cut modes in Godot
		# 4.7; transparent sorting otherwise compares AABB support depths,
		# where the full site's taller AABB sorts in front of the clipped
		# rise. Sort both by their shared origin so the 0.005 nudge draws the
		# rise cleanly over the site under gl_compatibility.
		site.sorting_use_aabb_center = false
		rise.sorting_use_aabb_center = false
		_apply_rise_clip(rise)
	_sprite_root_scale = Vector2(width, depth)
	return holder

func _apply_rise_clip(sprite: Sprite3D) -> void:
	if sprite == null or sprite.texture == null:
		return
	var span := opaque_vertical_span(sprite.texture)
	if span.x < 0:
		sprite.visible = false
		return
	var tex_w := float(sprite.texture.get_width())
	var tex_h := float(sprite.texture.get_height())
	var progress := clampf(_progress, 0.0, 1.0)
	var cut_y := clampi(int(roundf(lerpf(float(span.y + 1), float(span.x), progress))), span.x, span.y + 1)
	sprite.region_rect = Rect2(0.0, float(cut_y), tex_w, tex_h - float(cut_y))
	sprite.visible = progress > 0.0

## Build the painted-sprite presentation under a wrapper that cancels the
## Rust root's nonuniform X/Z footprint scale, so the sprite plane renders
## width world units wide (pixel_size = width / texture width) and stays
## square. It pitches to face the active camera with billboard off, and
## the wrapper-local center coordinates equal world-relative ones because
## the wrapper and root scales cancel exactly. Returns null while the root
## scale is not yet usable (the attach retries next _process).
func _painted_sprite_node(texture: Texture2D) -> Node3D:
	var width := scale.x
	var depth := scale.z
	if width <= 0.001 or depth <= 0.001 or not is_finite(width) or not is_finite(depth):
		return null
	var holder := Node3D.new()
	_painted_sprite(holder, "Sprite", texture, width, depth, _sprite_pitch_degrees())
	_sprite_root_scale = Vector2(width, depth)
	return holder

func _placeholder() -> Node3D:
	var holder := Node3D.new()
	var mesh_instance := MeshInstance3D.new()
	var box := BoxMesh.new()
	box.size = Vector3(0.8, 1.0, 0.8)
	mesh_instance.mesh = box
	mesh_instance.position.y = 0.5
	var material := StandardMaterial3D.new()
	material.albedo_color = Color(0.62, 0.67, 0.72, 1.0)
	material.roughness = 0.85
	mesh_instance.material_override = material
	holder.add_child(mesh_instance)
	return holder

## Cold reaches the painted sprites as the shared reversible icy tint
## (warm == WHITE).
func _apply_cold() -> void:
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	for node in model.find_children("*", "SpriteBase3D", true, false):
		(node as SpriteBase3D).modulate = COLD_TINT if _cold else Color.WHITE

## The bar stack seats along camera-up above the active model's real visual
## top each time the model swaps or progress changes: painted kinds use the
## shared opaque-pixel cache — the topmost opaque texture row's horizontal
## center, never the transparent halo the raw quad top or
## Image.get_used_rect() would give — converted from sprite-local into this
## view's local space (the root scales X/Z by the footprint, so world-space
## coordinates must not be written directly). While unfinished both bars
## project along camera-up by hy*cos(pitch) + hz_world*sin(pitch) so their
## screen-space rectangles never overlap across footprints; completed views
## keep the existing +0.15 health seat and hide the progress bar. The
## sprite-less placeholder keeps the mesh AABB path.
func _seat_health_bar() -> void:
	var model := get_node_or_null("Model") as Node3D
	if model == null:
		return
	var best := Vector3.INF
	var sprites := model.find_children("*", "Sprite3D", true, false)
	if not sprites.is_empty():
		for node in sprites:
			var sprite := node as Sprite3D
			if sprite == null or sprite.texture == null or not art_rendered(sprite, model):
				continue
			var top := opaque_top_pixels(sprite.texture)
			if top == Vector2.INF:
				continue
			if sprite.region_enabled:
				top = Vector2(top.x, maxf(sprite.region_rect.position.y, top.y))
			var view_local: Vector3 = global_transform.affine_inverse() \
					* (sprite.global_transform * sprite_local_from_pixel(sprite, top))
			if best == Vector3.INF or view_local.y > best.y:
				best = view_local
	else:
		var bounds := AABB()
		var first := true
		for node in model.find_children("*", "MeshInstance3D", true, false):
			var mesh := node as MeshInstance3D
			var local: AABB = global_transform.affine_inverse() * mesh.global_transform * mesh.get_aabb()
			bounds = local if first else bounds.merge(local)
			first = false
		if not first:
			best = Vector3(bounds.get_center().x, bounds.end.y, bounds.get_center().z)
	if best == Vector3.INF:
		return
	if _complete or build_progress_bar == null:
		if build_progress_bar != null:
			build_progress_bar.visible = false
		health_bar.position = Vector3(best.x, best.y + 0.15, best.z)
		return
	var pitch := deg_to_rad(_sprite_pitch_degrees())
	var up_world := Vector3(0.0, cos(pitch), -sin(pitch))
	var local_up: Vector3 = global_transform.affine_inverse().basis * up_world
	var progress_half_up := _bar_half_up(build_progress_back, pitch)
	var health_half_up := _bar_half_up(health_bar, pitch)
	var progress_seat := best + local_up * (progress_half_up + BAR_ART_GAP)
	build_progress_bar.position = progress_seat
	health_bar.position = progress_seat \
			+ local_up * (progress_half_up + health_half_up + BAR_STACK_GAP)

## Projected half-height of a bar box along camera-up: the live world-space
## half-extents account for the root's nonuniform footprint Z scale.
func _bar_half_up(bar: MeshInstance3D, pitch: float) -> float:
	if bar == null or bar.mesh == null:
		return 0.0
	var half := bar.get_aabb().size * 0.5
	var bar_scale := bar.global_transform.basis.get_scale()
	var hy := half.y * absf(bar_scale.y)
	var hz := half.z * absf(bar_scale.z)
	return hy * cos(pitch) + hz * sin(pitch)

## Called from the Rust side on Changed<Health>; the bar appears and shrinks
## once a building takes damage. Full health stays hidden.
func set_health_ratio(ratio: float) -> void:
	_health_ratio = clampf(ratio, 0.0, 1.0)
	health_bar.scale.x = maxf(_health_ratio, 0.02)
	health_bar.visible = _health_ratio < 0.999

func health_ratio() -> float:
	return _health_ratio
