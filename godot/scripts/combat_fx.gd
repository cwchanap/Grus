extends Node3D

## Transient tracer/hit/death flashes and the 18 preloaded OGG sound cues:
## combat one-shots, wave/cold alerts, result stingers and the winter wind.

const CUE_THROTTLE_MS := 150
## Best-effort shutdown drain tuning. Two internal mixer blocks (the pinned
## engine mixes in 512-frame blocks) of observed driver-callback time is the
## target, and the deadline bounds a stalled or never-started driver.
const DRAIN_TARGET_FRAMES := 1024
const DRAIN_MIN_CALLBACKS := 2
const DRAIN_TIMEOUT_MS := 500
## Headless Dummy audio: its mixer thread has no observable clock, so after a
## stop it just gets a real-time pause to reclaim the playbacks.
const DUMMY_SETTLE_SECONDS := 0.1
const CUES := {
	"gun_turret_fire": {"stream": preload("res://assets/audio/combat/gun_turret_fire.ogg"), "volume_db": -12.0, "max_polyphony": 2},
	"flame_tower_fire": {"stream": preload("res://assets/audio/combat/flame_tower_fire.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"crystal_lance_fire": {"stream": preload("res://assets/audio/combat/crystal_lance_fire.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"guard_attack": {"stream": preload("res://assets/audio/combat/guard_attack.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"rifleman_shot": {"stream": preload("res://assets/audio/combat/rifleman_shot.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"swarmer_attack": {"stream": preload("res://assets/audio/combat/swarmer_attack.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"spitter_attack": {"stream": preload("res://assets/audio/combat/spitter_attack.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"brute_attack": {"stream": preload("res://assets/audio/combat/brute_attack.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"behemoth_attack": {"stream": preload("res://assets/audio/combat/behemoth_attack.ogg"), "volume_db": -12.0, "max_polyphony": 2},
	"swarmer_death": {"stream": preload("res://assets/audio/combat/swarmer_death.ogg"), "volume_db": -12.0, "max_polyphony": 2},
	"spitter_death": {"stream": preload("res://assets/audio/combat/spitter_death.ogg"), "volume_db": -12.0, "max_polyphony": 2},
	"brute_death": {"stream": preload("res://assets/audio/combat/brute_death.ogg"), "volume_db": -14.0, "max_polyphony": 2},
	"behemoth_death": {"stream": preload("res://assets/audio/combat/behemoth_death.ogg"), "volume_db": -12.0, "max_polyphony": 2},
	"wave_horn": {"stream": preload("res://assets/audio/alerts/wave_horn.ogg"), "volume_db": -10.0, "max_polyphony": 1, "throttle": false},
	"freeze_warning": {"stream": preload("res://assets/audio/alerts/freeze_warning.ogg"), "volume_db": -10.0, "max_polyphony": 1, "throttle": false},
	"victory": {"stream": preload("res://assets/audio/alerts/victory.ogg"), "volume_db": -10.0, "max_polyphony": 1, "throttle": false},
	"defeat": {"stream": preload("res://assets/audio/alerts/defeat.ogg"), "volume_db": -10.0, "max_polyphony": 1, "throttle": false},
	"winter_wind": {"stream": preload("res://assets/audio/ambience/winter_wind_loop.ogg"), "volume_db": -25.0, "max_polyphony": 1, "loop": true},
}

## Attacker kind → attack cue. Kinds without a row (Worker, other
## noncombatants) stay silent; every value must name a CUES entry (asserted
## in _ready).
const ATTACK_CUES := {
	"GunTurret": "gun_turret_fire",
	"FlameTower": "flame_tower_fire",
	"CrystalLance": "crystal_lance_fire",
	"Guard": "guard_attack",
	"Rifleman": "rifleman_shot",
	"Swarmer": "swarmer_attack",
	"Spitter": "spitter_attack",
	"Brute": "brute_attack",
	"Behemoth": "behemoth_attack",
}

## Victim kind → death cue. Friendly kinds have no row and stay silent.
const DEATH_CUES := {
	"Swarmer": "swarmer_death",
	"Spitter": "spitter_death",
	"Brute": "brute_death",
	"Behemoth": "behemoth_death",
}

## Unit corpses: topple over the feet, then fade out.
const CORPSE_TOPPLE_SECONDS := 0.35
const CORPSE_FADE_SECONDS := 0.6
const DEATH_TINT := Color(0.85, 0.7, 0.7, 1.0)
## Freed-unit snapshots older than this many frames never met a kill event.
const FREED_UNIT_FRAMES := 10

var cue_counts: Dictionary = {}
## Unit corpses spawned since the last clear_all (smoke telemetry).
var corpses_spawned := 0
var _freed_units: Dictionary = {}
var _live: Array[Node] = []
var _players: Dictionary = {}
var _last_cue_ms: Dictionary = {}
var _has_played_audio := false

func _ready() -> void:
	add_to_group("combat_fx")
	for cue_id in CUES:
		var spec: Dictionary = CUES.get(cue_id, {})
		var player := AudioStreamPlayer.new()
		player.stream = spec.get("stream", null) as AudioStream
		# The table owns looping: it overrides the import sidecar for the wind
		# loop and keeps every one-shot non-looping.
		(player.stream as AudioStreamOggVorbis).loop = bool(spec.get("loop", false))
		player.volume_db = float(spec.get("volume_db", 0.0))
		player.max_polyphony = maxi(int(spec.get("max_polyphony", 1)), 1)
		_players[cue_id] = player
		add_child(player)
	for cue_id in ATTACK_CUES.values() + DEATH_CUES.values():
		assert(CUES.has(cue_id), "cue map names a missing CUES entry: %s" % str(cue_id))

func _exit_tree() -> void:
	for cue_id in _players:
		var player := _players[cue_id] as AudioStreamPlayer
		player.stop()
		player.stream = null

func play_cue(cue_id: String) -> void:
	var player := _players.get(cue_id) as AudioStreamPlayer
	if player == null:
		return
	# Combat one-shots share the 150 ms wall-clock throttle; the alert and
	# result rows (throttle: false) always fire.
	if bool(CUES.get(cue_id, {}).get("throttle", true)):
		var now := Time.get_ticks_msec()
		if _last_cue_ms.has(cue_id) and now - int(_last_cue_ms[cue_id]) < CUE_THROTTLE_MS:
			return
		_last_cue_ms[cue_id] = now
	player.play()
	_has_played_audio = true
	cue_counts[cue_id] = int(cue_counts.get(cue_id, 0)) + 1

## Winner-to-cue mapping only; the controller owns the Result edge.
func play_result_cue(winner_team: int) -> void:
	match winner_team:
		1:
			play_cue("victory")
		2:
			play_cue("defeat")

func set_wind_phase(phase: String) -> void:
	var player := _players["winter_wind"] as AudioStreamPlayer
	match phase:
		"Playing", "Intro":
			player.stream_paused = false
			if not player.playing:
				player.play()
				_has_played_audio = true
				cue_counts["winter_wind"] = int(cue_counts.get("winter_wind", 0)) + 1
		"Paused":
			player.stream_paused = true
		_:
			player.stop()
			player.stream_paused = false

func spawn_tracer(from: Vector3, to: Vector3) -> void:
	var span := to - from
	if span.length() < 0.5:
		return
	var mesh := BoxMesh.new()
	mesh.size = Vector3(0.08, 0.08, span.length())
	var view := _spawn_transient(mesh, Color(1.0, 0.9, 0.4), 0.1)
	view.look_at_from_position((from + to) * 0.5, to, Vector3.UP)

func spawn_hit(position: Vector3) -> void:
	_flash(position, Color(1.0, 0.8, 0.2), 0.25, 0.12)

## A kill despawns the unit in the fixed tick, and Godot frees its view at
## the end of that physics step — before the frame's event drain. Each
## visible painted unit view therefore hands its last presentation here as it
## is freed (unit_view.gd), keyed by unit id, and the kill event's death
## effect topples it. Views freed without a kill (restart, fog) just expire.
func remember_freed_unit(unit_id: int, sprite: Sprite3D, base: Texture2D, view_axis: Vector3) -> void:
	_freed_units[unit_id] = {
		"view_axis": view_axis,
		"texture": base,
		"pixel_size": sprite.pixel_size,
		"offset": sprite.offset,
		"flip_h": sprite.flip_h,
		"transform": sprite.global_transform,
		"frame": Engine.get_process_frames(),
	}

## The death burst, plus — when `unit_id` names a painted unit view freed
## this frame — its corpse: the base pose toppling over its feet, then fading.
func spawn_death(position: Vector3, unit_id := -1) -> void:
	_flash(position, Color(0.9, 0.2, 0.15), 0.9, 0.3)
	if _freed_units.has(unit_id):
		_spawn_corpse(_freed_units[unit_id])
		_freed_units.erase(unit_id)

func _process(_delta: float) -> void:
	if _freed_units.is_empty():
		return
	var now := Engine.get_process_frames()
	for unit_id in _freed_units.keys():
		if now - int(_freed_units[unit_id]["frame"]) > FREED_UNIT_FRAMES:
			_freed_units.erase(unit_id)

func _spawn_corpse(snapshot: Dictionary) -> void:
	var corpse := Sprite3D.new()
	corpse.texture = snapshot["texture"]
	corpse.pixel_size = snapshot["pixel_size"]
	corpse.centered = false
	corpse.offset = snapshot["offset"]
	corpse.flip_h = snapshot["flip_h"]
	corpse.billboard = BaseMaterial3D.BILLBOARD_DISABLED
	corpse.shaded = false
	corpse.alpha_cut = SpriteBase3D.ALPHA_CUT_DISABLED
	corpse.cast_shadow = GeometryInstance3D.SHADOW_CASTING_SETTING_OFF
	corpse.modulate = DEATH_TINT
	add_child(corpse)
	corpse.global_transform = snapshot["transform"]
	_live.append(corpse)
	corpses_spawned += 1
	# Topple away from the facing direction, then fade. Real time like the
	# other transients, so 20x smoke runs still free it promptly.
	var fall := deg_to_rad(80.0) * (-1.0 if corpse.flip_h else 1.0)
	var tween := corpse.create_tween().set_ignore_time_scale(true)
	# Roll about the camera view axis through the feet: the upright sprite
	# then turns rigidly on screen instead of stretching as it falls.
	var standing: Transform3D = snapshot["transform"]
	var axis: Vector3 = snapshot["view_axis"]
	var roll := func(angle: float) -> void:
		corpse.global_transform = Transform3D(Basis(axis, angle) * standing.basis, standing.origin)
	tween.tween_method(roll, 0.0, fall, CORPSE_TOPPLE_SECONDS) \
			.set_trans(Tween.TRANS_QUAD).set_ease(Tween.EASE_IN)
	tween.tween_property(corpse, "modulate:a", 0.0, CORPSE_FADE_SECONDS)
	var ref: WeakRef = weakref(corpse)
	tween.finished.connect(func() -> void:
		var node: Variant = ref.get_ref()
		if node != null:
			_live.erase(node)
			node.queue_free()
	)

func effect_count() -> int:
	return _live.size()

## Frees every live transient (restart hygiene); the sound player stays.
func clear_all() -> void:
	for node in _live:
		node.queue_free()
	_live.clear()
	for cue_id in _players:
		var player := _players[cue_id] as AudioStreamPlayer
		player.stop()
		# Normalize the wind's pause so the next session starts unpaused.
		player.stream_paused = false
	cue_counts.clear()
	_last_cue_ms.clear()
	corpses_spawned = 0
	_freed_units.clear()

## Best-effort audio quiesce before quitting. Godot exposes no acknowledgement
## that a stopped playback was reclaimed: the mixer thread only queues it for
## deletion on a mixer-block boundary, and the only observable signal is the
## audio driver's per-callback clock. Each observed clock reset is one driver
## callback; the audio time sampled between callbacks is credited until two
## 512-frame mixer blocks have passed. This is a bounded mitigation, not proof:
## callbacks can be missed, a stalled driver cannot be drained, and devices
## whose callbacks are far smaller than a mixer block can still hit the
## deadline. The caller quits either way and reports the fallback.
## `clock`/`timeout_ms`/`mix_rate` are injectable for the focused shutdown
## test. The deadline is frame-polled (not a hard upper bound: a stalled frame
## or the driver-locked clock read can overrun it) and is rechecked after the
## await and clock read, so a resumed iteration past it returns the fallback
## instead of reporting success.
func stop_and_drain(clock: Callable = Callable(), timeout_ms := DRAIN_TIMEOUT_MS, mix_rate := 0.0) -> bool:
	var any_playing := false
	for cue_id in _players:
		var player := _players[cue_id] as AudioStreamPlayer
		if player.playing or player.has_stream_playback():
			any_playing = true
		player.stop()
	# Dummy/headless drivers have no mixer thread resetting get_time_since_last_mix(),
	# so they get a short fixed pause instead (a single frame can end before the
	# Dummy mixer thread reclaims the stopped playbacks, which then show up as
	# leaks at exit); an untouched audio setup has no stopped playback to
	# reclaim. Injected-clock tests bypass this shortcut so all drain branches
	# remain testable.
	if not clock.is_valid() and (AudioServer.get_driver_name() == "Dummy" \
			or (not any_playing and not _has_played_audio)):
		var settle := any_playing or _has_played_audio
		_has_played_audio = false
		var tree := get_tree()
		if tree != null:
			await tree.process_frame
			if settle:
				await tree.create_timer(DUMMY_SETTLE_SECONDS, true, false, true).timeout
		return true
	var read_clock: Callable = clock if clock.is_valid() else AudioServer.get_time_since_last_mix
	var rate := mix_rate if mix_rate > 0.0 else float(AudioServer.get_mix_rate())
	var last: float = read_clock.call()
	var callbacks := 0
	var credited := 0
	var deadline := Time.get_ticks_msec() + timeout_ms
	while true:
		await get_tree().process_frame
		var mix: float = read_clock.call()
		if Time.get_ticks_msec() >= deadline:
			return false
		if mix < last:
			callbacks += 1
			# The first reset only syncs the window: its interval may start
			# before the stop, so it is never credited.
			if callbacks >= DRAIN_MIN_CALLBACKS:
				credited += int(last * rate)
				if credited >= DRAIN_TARGET_FRAMES:
					return true
		last = mix
	return false

func _flash(position: Vector3, color: Color, size: float, lifetime: float) -> void:
	var mesh := SphereMesh.new()
	mesh.radius = size
	mesh.height = size * 2.0
	var view := _spawn_transient(mesh, color, lifetime)
	view.position = position

func _spawn_transient(mesh: Mesh, color: Color, lifetime: float) -> MeshInstance3D:
	var view := MeshInstance3D.new()
	view.mesh = mesh
	var material := StandardMaterial3D.new()
	material.shading_mode = BaseMaterial3D.SHADING_MODE_UNSHADED
	material.albedo_color = color
	view.material_override = material
	add_child(view)
	_live.append(view)
	# Real-time lifetime: SceneTreeTimer otherwise scales with the sim-speed
	# multiplier, which would make 20x runs flash for a few milliseconds.
	# Weakref capture: clear_all() on restart may free the view first, and a
	# strong freed capture makes Godot log a capture error on every expiry.
	var ref: WeakRef = weakref(view)
	get_tree().create_timer(lifetime, true, false, true).timeout.connect(func() -> void:
		var node: Variant = ref.get_ref()
		if node != null:
			_live.erase(node)
			node.queue_free()
	)
	return view
