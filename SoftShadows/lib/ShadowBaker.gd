extends Reference
#########################################################################################################
##
## SHADOW BAKER
##
#########################################################################################################
# Bakes a shader-driven shadow Sprite into a plain Sprite with an ImageTexture,
# so the expensive blur shader stops running every frame for large objects.
#
# This file exposes three things:
#
#   1. ShadowBaker.bake_shadow(...)         — the viewport render + sprite swap
#   2. ShadowBaker.bake_shadow_wave(...)    — batch variant: N viewports rendered
#                                             during the SAME two idle frames,
#                                             then all read back in one go
#   3. ShadowBaker.DebounceManager          — per-prop Timer nodes that fire bake
#                                             requests after a quiet period
#
# Typical integration flow in DropShadowObjects.gd:
#
#   On create_shadow() completion:         debounce.schedule_bake(obj)
#   On _fast_update_shadow() param change: debounce.schedule_bake(obj)  # unbakes first
#   On prop position change (drag end):    debounce.schedule_bake(obj)  # unbakes first
#   On remove_shadow(obj):                 debounce.cancel(obj)
#
# The DebounceManager handles the "revert to shader, wait, then bake" lifecycle —
# callers just say "something changed on this prop" and the manager does the rest.



const BUILD := "BAKER-WAVE-2"

const DEBOUNCE_MS := 1500
# Verbose bake logging. false = silent (default). Flip to true to trace the bake
# lifecycle (timer fire, viewport build, extract, complete) in the console.
const BAKE_DIAG := false
# Premultiplied-alpha diagnostic. When true, every bake samples the captured
# image and logs, for semi-transparent pixels, the average raw RGB versus the
# average RGB/alpha, next to the shader's shadow_color. If avg(RGB/A) matches
# shadow_color while raw RGB is much darker, the capture is premultiplied and
# the baked sprite is being double-multiplied by alpha at render time.
# Confirmed premultiplied on 2026-08 (raw_rgb == avg_a for a white shadow);
# fixed by the PREMULT_ALPHA blend material in _extract_sprite. Keep false.
const PREMULT_DIAG := false

# Viewports this large still work fine on any modern GPU. Cap exists to prevent
# runaway memory for props with extreme vertex_scale. 8192 = 256MB at RGBA8.
const MAX_BAKE_DIMENSION := 8192

# Params read from the source ShaderMaterial to reconstruct the render pipeline.
const SHADER_PARAMS = [
	"shadow_color",
	"blur_radius",
	"spread",
	"shadow_strength",
	"blur_quality",
	"blur_steps",
	"vertex_scale_xy",
	"extrude_steps",
	"cut_offset",
	# Projected (cast) shadow params — MUST be copied or the bake renders the
	# silhouette with proj_enabled=0 (a centred blob) instead of the cast shadow.
	"proj_enabled",
	"proj_dir",
	"proj_length",
	"proj_anchor",
	"proj_taper",
	"proj_tex_size",
	"proj_fade",
	"proj_extrude",
	# Free Transform (Unofficial Patch) warp params — MUST be copied or the
	# bake renders with ft_warp_enabled=0 (the UN-warped silhouette) while the
	# live shader shows the warped one. All corner/size values are expressed in
	# the SOURCE sprite's local space, so they are position-independent and can
	# be copied verbatim into the centred render sprite.
	"ft_warp_enabled",
	"ft_corner_tl",
	"ft_corner_tr",
	"ft_corner_br",
	"ft_corner_bl",
	"ft_tex_size",
	"ft_center_px",
]

# Wall/path clip params ("Stopped by walls/paths"). Copied only when the live
# shadow is actually clipped (poly_count > 0), so the clip is burned into the
# baked image. They are all WORLD-space values fed through uniforms (the shader
# never reads the node's real transform), so they stay valid inside the bake
# viewport. DropShadowObjects re-bakes when the clip changes (wall/path edited,
# object moved) — see _clip_tick there.
const CLIP_PARAMS = [
	"sprite_world_pos",
	"sprite_world_rot",
	"sprite_world_scale",
	"obj_world_pos",
	"shadow_clip_radius",
	"poly_data_tex",
	"poly_data_size",
	"poly_count",
	"poly_def0",
	"poly_def1",
	"poly_def2",
	"poly_def3",
	"poly_def4",
	"poly_def5",
	"poly_def6",
	"poly_def7",
]

# Meta key set on a shadow Sprite after it's been baked. Used so _fast_update_shadow
# and other live-param mutators can detect a baked sprite and fall back to rebuild.
const META_BAKED := "_drop_shadow_baked"

# Meta key on the Prop that holds the original shader ShaderMaterial, so we can
# restore it when unbaking without reconstructing every param.
const META_SHADER_MAT := "_drop_shadow_shader_mat"


#########################################################################################################
##
## BAKE
##
#########################################################################################################

# Async bake. Returns a new Sprite or null. Call with yield(...).
#
#   shadow_sprite: the shader-driven Sprite built by create_shadow()
#   source_sprite: the original Prop.Sprite (for texture + region)
#   global: mod global (needed for .Editor parenting)
#   mod: (optional) the mod instance, for outputlog diagnostics
static func bake_shadow(shadow_sprite: Sprite, source_sprite: Sprite, global, mod = null) -> Sprite:
	# IMPORTANT: This function must yield at least once on every code path before
	# returning, otherwise `yield(bake_shadow(...), "completed")` in callers gets
	# a plain null instead of a GDScriptFunctionState and crashes hard in Godot 3.4.
	# The first statement is an unconditional yield for exactly this reason.
	yield(global.Editor.get_tree(), "idle_frame")

	if shadow_sprite == null or not is_instance_valid(shadow_sprite):
		_dbg(mod, "bake: shadow_sprite invalid, abort")
		return null
	if source_sprite == null or source_sprite.texture == null:
		_dbg(mod, "bake: source_sprite or texture null, abort")
		return null

	var mat := shadow_sprite.material as ShaderMaterial
	if mat == null:
		_dbg(mod, "bake: shadow_sprite has no ShaderMaterial, abort")
		return null

	var viewport_size := compute_viewport_size(shadow_sprite, source_sprite)
	if viewport_size == Vector2.ZERO:
		_dbg(mod, "bake: degenerate or oversized viewport, abort")
		return null

	_dbg(mod, "bake: begin vp=%s" % viewport_size)
	var tree := global.Editor.get_tree()

	var viewport := _build_viewport(viewport_size)
	var render_sprite := _build_render_sprite(source_sprite, viewport_size, mat)
	viewport.add_child(render_sprite)
	_dbg(mod, "bake: viewport built, adding to Editor")
	global.Editor.add_child(viewport)

	# Two more idle frames to let the viewport render.
	_dbg(mod, "bake: yielding frame 1")
	yield(tree, "idle_frame")
	_dbg(mod, "bake: yielding frame 2")
	yield(tree, "idle_frame")

	_dbg(mod, "bake: extracting sprite")
	var baked := _extract_sprite(viewport, shadow_sprite, mod)

	_dbg(mod, "bake: freeing viewport")
	viewport.queue_free()
	_dbg(mod, "bake: complete, baked=%s" % ("valid" if baked != null else "null"))
	return baked


# Size of the bake viewport for this shadow: source texture (or region) scaled
# by the shader's per-axis quad expansion. Returns Vector2.ZERO when the bake
# would be invalid (missing sprite/texture/material, degenerate size, or a
# dimension above MAX_BAKE_DIMENSION). Callers use this both to validate an
# object before baking and to budget wave sizes without duplicating the maths.
static func compute_viewport_size(shadow_sprite: Sprite, source_sprite: Sprite) -> Vector2:
	if shadow_sprite == null or not is_instance_valid(shadow_sprite):
		return Vector2.ZERO
	if source_sprite == null or not is_instance_valid(source_sprite) or source_sprite.texture == null:
		return Vector2.ZERO
	var mat := shadow_sprite.material as ShaderMaterial
	if mat == null:
		return Vector2.ZERO

	# Per-axis quad scale. Falls back to a legacy scalar "vertex_scale" param if a
	# shadow built by an older module version is somehow still around.
	var vsxy: Vector2 = Vector2.ONE
	var vsxy_param = mat.get_shader_param("vertex_scale_xy")
	if vsxy_param is Vector2:
		vsxy = vsxy_param
	else:
		var legacy = mat.get_shader_param("vertex_scale")
		var lf = float(legacy) if legacy != null else 1.0
		vsxy = Vector2(lf, lf)
	if vsxy.x <= 0.0:
		vsxy.x = 1.0
	if vsxy.y <= 0.0:
		vsxy.y = 1.0

	var tex_size: Vector2 = source_sprite.texture.get_size()
	if source_sprite.region_enabled:
		tex_size = source_sprite.region_rect.size
	if tex_size.x < 1.0 or tex_size.y < 1.0:
		return Vector2.ZERO

	var viewport_size := Vector2(
		ceil(tex_size.x * vsxy.x),
		ceil(tex_size.y * vsxy.y)
	)
	if viewport_size.x > MAX_BAKE_DIMENSION or viewport_size.y > MAX_BAKE_DIMENSION:
		return Vector2.ZERO
	return viewport_size


# Batch bake. Renders every entry's viewport during the SAME two idle frames,
# then performs all GPU readbacks back-to-back. This is what makes map-load
# batch bakes fast: N objects cost the same two render frames as one, and the
# pipeline stalls from get_data() are grouped instead of spread over N frames.
#
#   entries: Array of Dictionaries {obj, shadow_sprite, source_sprite}
#            (obj is only carried through for the caller; not used here)
#
# Returns an Array of baked Sprites aligned with `entries` (null where a bake
# failed or the entry became invalid mid-flight). Call with yield(...).
# The caller owns wave sizing — keep the summed viewport pixel area bounded
# (see DropShadowObjects.BAKE_WAVE_MAX_PIXELS) or VRAM spikes.
static func bake_shadow_wave(entries: Array, global, mod = null) -> Array:
	# Unconditional first yield — see bake_shadow for why (GDScriptFunctionState).
	yield(global.Editor.get_tree(), "idle_frame")

	var results := []
	var viewports := []
	results.resize(entries.size())
	viewports.resize(entries.size())

	var tree := global.Editor.get_tree()
	var built := 0
	for i in range(entries.size()):
		var e = entries[i]
		if not (e is Dictionary):
			continue
		var shadow_sprite = e.get("shadow_sprite")
		var source_sprite = e.get("source_sprite")
		if shadow_sprite == null or not is_instance_valid(shadow_sprite):
			continue
		if source_sprite == null or not is_instance_valid(source_sprite):
			continue
		var mat = shadow_sprite.material as ShaderMaterial
		if mat == null:
			continue
		var viewport_size := compute_viewport_size(shadow_sprite, source_sprite)
		if viewport_size == Vector2.ZERO:
			continue
		var viewport := _build_viewport(viewport_size)
		viewport.add_child(_build_render_sprite(source_sprite, viewport_size, mat))
		global.Editor.add_child(viewport)
		viewports[i] = viewport
		built += 1

	_dbg(mod, "wave: %d/%d viewport(s) built, rendering" % [built, entries.size()])
	if built > 0:
		# Two idle frames render ALL the UPDATE_ONCE viewports of this wave.
		yield(tree, "idle_frame")
		yield(tree, "idle_frame")

	for i in range(entries.size()):
		var viewport = viewports[i]
		if viewport == null or not is_instance_valid(viewport):
			continue
		var shadow_sprite = entries[i].get("shadow_sprite")
		if shadow_sprite != null and is_instance_valid(shadow_sprite):
			results[i] = _extract_sprite(viewport, shadow_sprite, mod)
		viewport.queue_free()

	_dbg(mod, "wave: complete")
	return results


static func _dbg(mod, msg: String) -> void:
	if not BAKE_DIAG:
		return
	if mod != null and mod.has_method("outputlog"):
		mod.outputlog("ShadowBaker: " + msg, 0)


# Samples the captured bake image and reports whether semi-transparent pixels
# look premultiplied (raw RGB darker than RGB/alpha). Logs unconditionally when
# PREMULT_DIAG is true — the presence of these lines also confirms this build.
static func _premult_diag(img: Image, shadow_sprite: Sprite, mod) -> void:
	if mod == null or not mod.has_method("outputlog"):
		return
	var color_str := "n/a"
	var mat = shadow_sprite.material
	if mat is ShaderMaterial:
		var sc = mat.get_shader_param("shadow_color")
		if sc != null:
			color_str = str(sc)
	var w := img.get_width()
	var h := img.get_height()
	# Cap total samples so huge viewports stay cheap (~1 grid read per cell).
	var step := int(max(1, floor(sqrt(float(w * h) / 20000.0))))
	img.lock()
	var n_semi := 0
	var sum_a := 0.0
	var sum_rgb := Vector3.ZERO       # raw captured RGB
	var sum_rgb_over_a := Vector3.ZERO  # RGB un-premultiplied by alpha
	var y := 0
	while y < h:
		var x := 0
		while x < w:
			var c: Color = img.get_pixel(x, y)
			if c.a > 0.05 and c.a < 0.95:
				n_semi += 1
				sum_a += c.a
				sum_rgb += Vector3(c.r, c.g, c.b)
				sum_rgb_over_a += Vector3(c.r / c.a, c.g / c.a, c.b / c.a)
			x += step
		y += step
	img.unlock()
	if n_semi == 0:
		mod.outputlog("[%s] premult diag: no semi-transparent samples (vp %dx%d, step %d), shadow_color=%s" % [BUILD, w, h, step, color_str], 0)
		return
	var inv := 1.0 / float(n_semi)
	mod.outputlog("[%s] premult diag: vp %dx%d step %d semi=%d avg_a=%.3f raw_rgb=%s rgb_over_a=%s shadow_color=%s" % [
		BUILD, w, h, step, n_semi, sum_a * inv,
		str(sum_rgb * inv), str(sum_rgb_over_a * inv), color_str], 0)


# Swap shadow_sprite for baked_sprite in the scene tree, preserving index + parent.
# Called by DebounceManager after a successful bake. Safe to call standalone.
static func install_baked(obj, shadow_sprite: Sprite, baked: Sprite, shadow_meta_key: String) -> void:
	if obj == null or not is_instance_valid(obj):
		baked.queue_free()
		return
	if shadow_sprite == null or not is_instance_valid(shadow_sprite):
		baked.queue_free()
		return

	# Preserve the shader material on the prop so unbake can restore it without
	# reconstructing params from the config.
	var shader_mat = shadow_sprite.material
	if shader_mat != null:
		obj.set_meta(META_SHADER_MAT, shader_mat)

	var parent = shadow_sprite.get_parent()
	var idx = shadow_sprite.get_index()
	parent.remove_child(shadow_sprite)
	shadow_sprite.queue_free()

	baked.set_meta(META_BAKED, true)
	parent.add_child(baked)
	parent.move_child(baked, idx)
	obj.set_meta(shadow_meta_key, [baked])


# Revert a baked sprite back to its shader form. Use when params change, the prop
# moves (if clipped), etc. Keeps the same Sprite node — just swaps texture+material
# back. Returns true if an unbake actually happened.
static func unbake(obj, shadow_meta_key: String, source_sprite: Sprite) -> bool:
	if obj == null or not is_instance_valid(obj):
		return false
	if not obj.has_meta(shadow_meta_key):
		return false

	var nodes = obj.get_meta(shadow_meta_key)
	if nodes == null or nodes.size() == 0:
		return false

	var baked: Sprite = nodes[0]
	if baked == null or not is_instance_valid(baked):
		return false
	if not baked.has_meta(META_BAKED):
		return false  # already shader, nothing to do

	var shader_mat = null
	if obj.has_meta(META_SHADER_MAT):
		shader_mat = obj.get_meta(META_SHADER_MAT)

	# Restore the source texture and shader. The Sprite node itself is reused so
	# its position/z_index/show_behind_parent all stay intact.
	baked.texture = source_sprite.texture
	baked.region_enabled = source_sprite.region_enabled
	if source_sprite.region_enabled:
		baked.region_rect = source_sprite.region_rect
	baked.material = shader_mat
	baked.remove_meta(META_BAKED)
	return true


static func is_baked(obj, shadow_meta_key: String) -> bool:
	if obj == null or not is_instance_valid(obj):
		return false
	if not obj.has_meta(shadow_meta_key):
		return false
	var nodes = obj.get_meta(shadow_meta_key)
	if nodes == null or nodes.size() == 0:
		return false
	var s = nodes[0]
	return s != null and is_instance_valid(s) and s.has_meta(META_BAKED)


#########################################################################################################
##
## INTERNALS
##
#########################################################################################################

static func _build_viewport(size: Vector2) -> Viewport:
	var vp := Viewport.new()
	vp.size = size
	vp.transparent_bg = true
	# NOTE: we do NOT set render_target_v_flip here. The flip happens on the CPU
	# in _extract_sprite via img.flip_y(), which is consistent across drivers.
	# Setting both flags causes a double-flip on some systems (GLES2 especially).
	vp.render_target_v_flip = false
	vp.render_target_update_mode = Viewport.UPDATE_ONCE
	vp.usage = Viewport.USAGE_2D
	vp.disable_3d = true
	vp.hdr = false
	vp.own_world = true
	vp.render_target_clear_mode = Viewport.CLEAR_MODE_ONLY_NEXT_FRAME
	return vp


static func _build_render_sprite(source_sprite: Sprite, viewport_size: Vector2,
		source_mat: ShaderMaterial) -> Sprite:
	var s := Sprite.new()
	s.texture = source_sprite.texture
	s.centered = true
	s.position = viewport_size * 0.5
	s.rotation = 0.0
	s.scale = Vector2.ONE

	s.region_enabled = source_sprite.region_enabled
	if source_sprite.region_enabled:
		s.region_rect = source_sprite.region_rect

	var mat := ShaderMaterial.new()
	mat.shader = source_mat.shader
	for p in SHADER_PARAMS:
		var v = source_mat.get_shader_param(p)
		if v != null:
			mat.set_shader_param(p, v)
	# Wall/path clip: burn it into the bake when the live shadow is clipped.
	var poly_count = source_mat.get_shader_param("poly_count")
	if poly_count != null and int(poly_count) > 0:
		for p in CLIP_PARAMS:
			var cv = source_mat.get_shader_param(p)
			if cv != null:
				mat.set_shader_param(p, cv)
		# The shader maps the expanded local vertex to world space. The live
		# sprite expands its quad around quad_center_px; this render sprite
		# expands around 0 (quad_center_px is not copied). Shift the world
		# origin by the difference so every baked pixel resolves to the same
		# world position as in the live shadow.
		var vsxy = source_mat.get_shader_param("vertex_scale_xy")
		if not (vsxy is Vector2):
			vsxy = Vector2.ONE
		var live_qc = source_mat.get_shader_param("quad_center_px")
		if not (live_qc is Vector2):
			live_qc = Vector2.ZERO
		var bake_rect := s.get_rect()
		var bake_qc: Vector2 = bake_rect.position + bake_rect.size * 0.5
		var delta: Vector2 = live_qc - bake_qc * vsxy
		var wpos = source_mat.get_shader_param("sprite_world_pos")
		var wrot = source_mat.get_shader_param("sprite_world_rot")
		var wscale = source_mat.get_shader_param("sprite_world_scale")
		if wpos is Vector2 and wscale is Vector2 and wrot != null:
			mat.set_shader_param("sprite_world_pos", wpos + (delta * wscale).rotated(float(wrot)))
	else:
		mat.set_shader_param("poly_count", 0)
	s.material = mat
	return s


static func _extract_sprite(viewport: Viewport, shadow_sprite: Sprite, mod = null) -> Sprite:
	_dbg(mod, "extract: get_texture")

	if shadow_sprite == null:
		_dbg(mod, "extract: shadow_sprite is null, abort")
		return null
	# Its opacity changed while this image was being drawn: the shadow stays live, and is baked again later.
	var drawn = viewport.get_child(0).material
	if shadow_sprite.material is ShaderMaterial and drawn.get_shader_param("shadow_strength") != shadow_sprite.material.get_shader_param("shadow_strength"):
		return null

	var vp_tex := viewport.get_texture()
	if vp_tex == null:
		_dbg(mod, "extract: viewport texture null, abort")
		return null
	_dbg(mod, "extract: get_data")
	var img: Image = vp_tex.get_data()
	if img == null or img.is_empty():
		_dbg(mod, "extract: image null/empty, abort")
		return null
	_dbg(mod, "extract: flip_y")
	img.flip_y()

	if PREMULT_DIAG:
		_premult_diag(img, shadow_sprite, mod)

	_dbg(mod, "extract: create_from_image size=%s fmt=%d" % [img.get_size(), img.get_format()])
	var baked_tex := ImageTexture.new()
	# FLAG_MIPMAPS on viewport-captured images is a known Godot 3.4 segfault vector.
	# Just FLAG_FILTER is enough for shadow visual quality.
	baked_tex.create_from_image(img, Texture.FLAG_FILTER)
	_dbg(mod, "extract: texture created: " + str(baked_tex))

	var out := Sprite.new()
	out.name = shadow_sprite.name
	out.texture = baked_tex
	# The viewport capture is premultiplied: the shader output was blended onto
	# a transparent-black background, so every semi-transparent pixel stores
	# RGB * A. Rendering that with the default (straight alpha) blend multiplies
	# by A a second time — visible as a dark layer under any non-black shadow.
	# PREMULT_ALPHA blend (src=ONE) renders the captured data correctly.
	var blend_mat := CanvasItemMaterial.new()
	blend_mat.blend_mode = CanvasItemMaterial.BLEND_MODE_PREMULT_ALPHA
	out.material = blend_mat
	out.centered = shadow_sprite.centered
	# Without the offset, the baked image (shadow + wall/path clip) is drawn
	# displaced for any source sprite that has a non-zero Sprite.offset.
	out.offset = shadow_sprite.offset
	out.position = shadow_sprite.position
	out.rotation = shadow_sprite.rotation
	out.scale = shadow_sprite.scale
	out.z_index = shadow_sprite.z_index
	out.z_as_relative = shadow_sprite.z_as_relative
	out.show_behind_parent = shadow_sprite.show_behind_parent
	out.modulate = shadow_sprite.modulate
	out.self_modulate = shadow_sprite.self_modulate
	# Preserve visibility — otherwise a Hide done via ShadowToggle (or any
	# external code setting visible=false on the shader sprite) gets undone
	# when the debounced bake swaps it for a fresh baked sprite.
	out.visible = shadow_sprite.visible

	for m in shadow_sprite.get_meta_list():
		out.set_meta(m, shadow_sprite.get_meta(m))

	_dbg(mod, "extract: completed")
	return out


#########################################################################################################
##
## DEBOUNCE MANAGER
##
#########################################################################################################
#
# Per-prop Timer that fires a bake after DEBOUNCE_MS of quiet. Any schedule_bake()
# call while a timer is running resets it AND unbakes the prop immediately (so the
# user sees live shader feedback during the quiet period).
#
# Usage:
#   var baker_script = load(global.Root + "scripts/ShadowBaker.gd")
#   var debounce = baker_script.DebounceManager.new(mod, SHADOW_META_KEY, baker_script)
#   debounce.schedule_bake(prop)   # after any change that invalidates the baked form
#   debounce.cancel(prop)          # on remove_shadow

class DebounceManager extends Reference:

	# Mirror of the outer ShadowBaker.BAKE_DIAG (nested classes can't read the outer
	# const). Keep both in sync; false = silent (default).
	const BAKE_DIAG := false

	var _mod                 # the DropShadowObjects instance; needs .global and .get_sprite()
	var _shadow_meta_key: String
	var _baker               # the outer ShadowBaker script (so we can call its statics)

	# Keyed by obj.get_instance_id() so we don't hold direct refs to freed props.
	# Timers are parented under global.Editor (NOT under the Prop — DD serialises
	# Prop children into map saves and a stray Timer crashes that path).
	var _timers := {}        # int instance_id -> Timer
	var _obj_refs := {}      # int instance_id -> WeakRef to obj (for firing)

	# baker_script: pass the result of load("res://.../ShadowBaker.gd") — needed
	# because Godot 3.4 inner classes can't reference the outer script by name.
	func _init(mod, shadow_meta_key: String, baker_script):
		_mod = mod
		_shadow_meta_key = shadow_meta_key
		_baker = baker_script

	# Call whenever something changed on the prop that invalidates the baked form.
	# Unbakes immediately, then waits DEBOUNCE_MS before re-baking.
	func schedule_bake(obj) -> void:
		if obj == null or not is_instance_valid(obj):
			return

		# Revert to shader immediately so live edits stay responsive.
		var source_sprite = _mod.get_sprite(obj)
		if source_sprite != null:
			_baker.unbake(obj, _shadow_meta_key, source_sprite)

		var iid := obj.get_instance_id()
		var timer: Timer = null
		if _timers.has(iid):
			var existing = _timers[iid]
			if is_instance_valid(existing):
				timer = existing
			else:
				_timers.erase(iid)

		if timer == null:
			timer = Timer.new()
			timer.one_shot = true
			timer.wait_time = DEBOUNCE_MS / 1000.0
			timer.connect("timeout", self, "_on_timer_fired", [iid])
			_mod.global.Editor.add_child(timer)
			_timers[iid] = timer

		_obj_refs[iid] = weakref(obj)
		timer.stop()
		timer.start()

	func cancel(obj) -> void:
		if obj == null or not is_instance_valid(obj):
			return
		var iid := obj.get_instance_id()
		_cancel_by_id(iid)

	func _cancel_by_id(iid: int) -> void:
		if _timers.has(iid):
			var timer = _timers[iid]
			if is_instance_valid(timer):
				timer.stop()
				timer.queue_free()
			_timers.erase(iid)
		_obj_refs.erase(iid)

	func _on_timer_fired(iid: int) -> void:
		if BAKE_DIAG and _mod != null and _mod.has_method("outputlog"):
			_mod.outputlog("ShadowBaker: timer fired for iid=%d" % iid, 0)

		# Pull the obj out via weakref BEFORE cleanup — _cancel_by_id erases _obj_refs.
		var obj = null
		if _obj_refs.has(iid):
			obj = _obj_refs[iid].get_ref()
		_cancel_by_id(iid)

		if obj == null or not is_instance_valid(obj):
			if BAKE_DIAG and _mod != null and _mod.has_method("outputlog"):
				_mod.outputlog("ShadowBaker: obj freed before timer fire, skip", 0)
			return
		if not obj.has_meta(_shadow_meta_key):
			return

		var nodes = obj.get_meta(_shadow_meta_key)
		if nodes == null or nodes.size() == 0:
			return
		var shadow_sprite: Sprite = nodes[0]
		if shadow_sprite == null or not is_instance_valid(shadow_sprite):
			return
		if shadow_sprite.has_meta(META_BAKED):
			return

		# Projected shadows stay live (large textures = VRAM cost + fragile viewport
		# capture). DropShadowObjects never queues them, this is defense-in-depth in
		# case a mode switch left a stale timer pending.
		if obj.has_meta("_shadow_config"):
			var cfg = obj.get_meta("_shadow_config")
			if cfg is Dictionary and cfg.get("shadow_mode", "offset") == "projected":
				return

		var source_sprite = _mod.get_sprite(obj)
		if source_sprite == null:
			return

		var baked = yield(_baker.bake_shadow(shadow_sprite, source_sprite, _mod.global, _mod), "completed")
		if baked == null:
			return
		if not is_instance_valid(obj) or not is_instance_valid(shadow_sprite):
			baked.queue_free()
			return
		# If schedule_bake was called again during the bake, a fresh timer will be
		# pending — skip install and let the next fire do it.
		if _timers.has(obj.get_instance_id()):
			baked.queue_free()
			return
		_baker.install_baked(obj, shadow_sprite, baked, _shadow_meta_key)
