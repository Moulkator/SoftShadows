#########################################################################################################
##
## OVERLAY (FORM) SHADOW FOR OBJECTS
##
#########################################################################################################
# Version 1.0.0
# A self-shadow that sits ON TOP of an asset, clipped to its silhouette. Reuses
# the same per-object child-sprite pattern as DropShadowObjects. Two modes:
#   - "gradient": darkens only the side facing away from the sun (trivial shader)
#   - "bevel":    a shadow band along the silhouette's edges, like the pattern
#                 overlay (dial at the center = sun from above = every edge)

var global
var core = null
var logging_level = 0
var _monitor_timer = null  # kept null for Core's _pause/_resume_monitor compatibility

const DATA_KEY = "OverlayShadow"
const META_KEY = "overlay_shadow_obj_nodes"

const DEFAULTS = {
	"enabled": false,
	"opacity": 0.5,
	"sun_angle": 90.0,   # degrees, WORLD space (LOCAL/texture space when lock_sun)
	"coverage": 0.25,   # bevel: band width (x COVERAGE_MAX_PX) / gradient: reach across the asset (its own default: GRADIENT_COVERAGE)
	"diffusion": 0.5,
	"curve": 0.0,
	"shadow_color": Color(0, 0, 0, 1),
	"link_sun": true,   # follow the soft (drop) shadow's sun angle (on by default)
	"lock_sun": false,  # sun angle is LOCAL to the asset texture (follows its rotation)
	"ignore_transparency": false,  # replace-color mode for semi-transparent pixels
	"mode": "bevel",        # "gradient" (terminator across the asset) / "bevel" (band along the silhouette)
	"sun_strength": 0.0,    # bevel only — "Distance" on the dial: 0 = sun from above (every edge), 1 = fully directional
	"relief": "raised"      # bevel only — "raised": edges away from the sun are shaded / "lowered": edges facing it
}
const MODES = ["gradient", "bevel"]
# Retro-compat: overlays saved before the Bevel mode existed carry no "mode"
# key and ARE gradient overlays. Only brand new overlays default to bevel.
const LEGACY_MODE = "gradient"
const GRADIENT_COVERAGE = 0.5   # default Coverage in gradient mode
const RELIEFS = ["raised", "lowered"]
const SLIDER_KEYS = ["coverage", "diffusion", "curve", "opacity"]
const COVERAGE_MAX_PX = 256.0   # bevel: coverage 1.0 = band of 256 world px
const SOFT_OFFSET_MAX = 100.0   # DropShadowObjects.OFFSET_MAX (dial radius at Range 1)
const DIAL_SIZE = 90
const SNAP_KEYS = ["snap_45", "snap_135", "snap_225", "snap_315"]

var _shader: Shader = null
# World sun angle (deg, 0 = right / 90 = down) imposed by Global Illumination on
# EVERY overlay (linked, unlinked and locked alike), or null when it is off.
# Render-time only: the overlays' own settings are never rewritten.
var _global_sun = null
var ui = {}
var _syncing = false
var _monitored = null
var _active = {}  # node_id (String) -> overlay Sprite

# Clone / copy-paste tracking (mirrors DropShadowObjects)
var _all_known_ids = {}      # node_id -> node, so existing objects aren't seen as clones

# ── Undo/redo (transactions de réglages) ───────────────────────────────
var shadow_history = null   # set by Core
var _history_flush_timer = null
var _history_txn_active = false
var _history_txn_before = {}
var _history_txn_label = ""
var _history_suspend = false

var _copy_source_ids = []    # ids saved on Ctrl+C
var _paste_pending = false   # set on Ctrl+V
var _clone_batch = []        # new nodes detected this tick
var _pending_signal_nodes = []
var _ctrl_c_was = false
var _ctrl_v_was = false
var _clipboard = {}
var _heal_counter = 0

const ENABLE_LOGGING = true
func outputlog(msg, level=0):
	if ENABLE_LOGGING and level <= logging_level:
		printraw("(%d) <OverlayShadowObjects>: " % OS.get_ticks_msec())
		print(msg)

#########################################################################################################
## INIT
#########################################################################################################

func initialise() -> void:
	_shader = ResourceLoader.load(global.Root + "shaders/OverlayShadowObject.shader", "Shader", true)
	if _shader == null:
		outputlog("ERROR: Could not load OverlayShadowObject.shader", 0)
		return
	build_ui()
	# Per-frame: keep each overlay's sun direction locked to world while the
	# asset rotates. One uniform write per active overlay — negligible cost.
	VisualServer.connect("frame_pre_draw", self, "_on_frame_pre_draw")

	# Monitor timer: detects Ctrl+C / Ctrl+V and object clones so the overlay
	# follows copied/duplicated objects. Paused by Core during map load.
	_monitor_timer = Timer.new()
	_monitor_timer.wait_time = 0.01
	_monitor_timer.autostart = true
	_monitor_timer.connect("timeout", self, "_on_monitor_tick")
	global.Editor.add_child(_monitor_timer)
	if global.World.has_signal("OnAssignNode"):
		global.World.connect("OnAssignNode", self, "_on_new_node_added")

	# Timer de debounce pour l'historique undo/redo.
	_history_flush_timer = Timer.new()
	_history_flush_timer.wait_time = 0.4
	_history_flush_timer.one_shot = true
	_history_flush_timer.connect("timeout", self, "_history_flush")
	global.Editor.add_child(_history_flush_timer)
	if shadow_history != null and shadow_history.has_method("register_flusher"):
		shadow_history.register_flusher(self, "_history_flush")

	outputlog("Overlay Shadow Objects initialised. [BUILD: OVERLAY-BEVEL-2]", 0)

#########################################################################################################
## NODE HELPERS
#########################################################################################################

func is_obj(node) -> bool:
	if node == null or not is_instance_valid(node):
		return false
	if not node.has_meta("node_id"):
		return false
	var p = node.get_parent()
	if p == null:
		return false
	return p.name == "Objects" or p.name == "Roofs"

func get_sprite(obj) -> Sprite:
	if obj.get("Sprite") != null and obj.Sprite is Sprite:
		return obj.Sprite
	if obj is Sprite:
		return obj
	for i in range(obj.get_child_count()):
		var c = obj.get_child(i)
		if c is Sprite and c.texture != null:
			if c.name.begins_with("DropShadow") or c.name.begins_with("OverlayShadow"):
				continue
			return c
	return null

#########################################################################################################
## CREATE / UPDATE / REMOVE
#########################################################################################################

# ── Free Transform (Unofficial Patch) warp compat ─────────────────────────
# FT's distort/perspective/skew warps the asset via a bilinear corner warp and
# publishes the corners (sprite-local px) in ModMapData["_ft_distort"], keyed
# "node-id-<id>". The overlay shader carries the matching warp (ft_* uniforms)
# so the overlay stays glued to the warped asset. No-op when FT is absent.

func _ft_warp_signature(obj):
	# Returns the FT distort corner array [8 floats] for obj, or null.
	var store = global.ModMapData.get("_ft_distort", null)
	if store == null or not (store is Dictionary) or store.empty():
		return null
	if obj == null or not is_instance_valid(obj) or not obj.has_meta("node_id"):
		return null
	var raw = store.get("node-id-" + str(obj.get_meta("node_id")), null)
	if raw is Array and raw.size() == 8:
		return raw
	return null


func _apply_ft_warp_params(ov, obj) -> void:
	# Push (or clear) the FT warp corners on an overlay's material.
	if ov == null or not is_instance_valid(ov) or ov.material == null:
		return
	var raw = _ft_warp_signature(obj)
	ov.set_meta("_ov_ft_sig", raw)
	if raw == null:
		ov.material.set_shader_param("ft_warp_enabled", 0.0)
		return
	ov.material.set_shader_param("ft_warp_enabled", 1.0)
	ov.material.set_shader_param("ft_corner_tl", Vector2(raw[0], raw[1]))
	ov.material.set_shader_param("ft_corner_tr", Vector2(raw[2], raw[3]))
	ov.material.set_shader_param("ft_corner_br", Vector2(raw[4], raw[5]))
	ov.material.set_shader_param("ft_corner_bl", Vector2(raw[6], raw[7]))


func create_shadow(obj, cfg: Dictionary) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	if _shader == null:
		return
	var sprite = get_sprite(obj)
	if sprite == null:
		return

	remove_shadow(obj)

	var ov = sprite.duplicate(0)
	# duplicate() ALWAYS copies children, whatever the flags — so any node other
	# mods attached to the sprite (e.g. Unofficial Patch's hover overlay) gets a
	# frozen clone inside our overlay, drawn after (= on top of) the real one.
	# The overlay must be the bare sprite only: strip everything.
	for dc in ov.get_children():
		ov.remove_child(dc)
		dc.free()
	ov.name = "OverlayShadowObj"

	var mat = ShaderMaterial.new()
	mat.shader = _shader
	ov.material = mat

	ov.position = sprite.position
	ov.show_behind_parent = false
	ov.z_as_relative = true
	# z_index 0 keeps the overlay in the SAME z bucket as its parent prop, so it
	# never jumps above neighbouring props. It still renders above its own asset
	# because it's the last child of obj (drawn after the prop's own sprite).
	ov.z_index = 0

	obj.add_child(ov)
	# Drawn last among siblings -> renders on top of this prop's own sprite only.
	obj.move_child(ov, obj.get_child_count() - 1)

	# Remember the source sprite so the overlay can mirror its texture/region
	# every frame. Free Transform's crop / soft crop / edge crop bake a new
	# texture onto the source sprite (region disabled); mirroring keeps the
	# overlay clipped to the same (cropped) silhouette. See _sync_overlay_texture.
	ov.set_meta("_src_sprite", sprite)

	_apply_params(ov, cfg, obj.global_rotation)

	# Respect the floatbar global Show/Hide state so a freshly created overlay
	# doesn't pop back into view while shadows are globally hidden.
	if global.ModMapData.get("DropShadowToggleHidden", false):
		ov.visible = false

	# Replace mode (Ignore Transparency Colors): the overlay re-renders the whole
	# asset (shadow mixed in, original alpha kept), so the source sprite must not
	# draw itself. We zero self_modulate.a instead of flipping .visible: the
	# sprite stays "alive" for everything else (children added by other mods,
	# visibility checks, DD copy...), it just stops painting its own pixels.
	# The original alpha is saved in a meta so it can be restored exactly.
	var replace_mode = cfg.get("ignore_transparency", false)
	ov.set_meta("_replace_mode", replace_mode)
	if replace_mode:
		if not sprite.has_meta("_ovr_saved_sma"):
			sprite.set_meta("_ovr_saved_sma", sprite.self_modulate.a)
		# The overlay must keep the asset's REAL alpha (duplicate may have copied
		# an already-zeroed value on a heal rebuild).
		ov.self_modulate.a = sprite.get_meta("_ovr_saved_sma")
		# Snapshot the source sprite's material: replace mode only renders while
		# the sprite still wears THIS material. Any other material means another
		# mod swapped it in (e.g. Unofficial Patch's hover tint) — the tint
		# paints on the source sprite, so replace must step aside or the tint
		# lands on an invisible sprite. See the per-frame sync.
		ov.set_meta("_src_material", sprite.material)
		var hidden_global = global.ModMapData.get("DropShadowToggleHidden", false)
		sprite.self_modulate.a = sprite.get_meta("_ovr_saved_sma") if hidden_global else 0.0

	obj.set_meta(META_KEY, [ov])
	obj.set_meta("_overlay_config", cfg)
	if obj.has_meta("node_id"):
		_active[str(obj.get_meta("node_id"))] = ov

func _apply_params(ov, cfg: Dictionary, rot: float) -> void:
	var mat = ov.material
	if mat == null:
		return
	var col = cfg.get("shadow_color", Color(0, 0, 0, 1))
	if col is String:
		col = Color(col)
	var size = Vector2(1, 1)
	if ov.texture != null:
		size = ov.texture.get_size()
		if ov.region_enabled:
			size = ov.region_rect.size
	mat.set_shader_param("shadow_color", col)
	mat.set_shader_param("opacity", cfg.get("opacity", DEFAULTS["opacity"]))
	mat.set_shader_param("coverage", cfg.get("coverage", DEFAULTS["coverage"]))
	mat.set_shader_param("diffusion", cfg.get("diffusion", DEFAULTS["diffusion"]))
	mat.set_shader_param("curve", cfg.get("curve", DEFAULTS["curve"]))
	mat.set_shader_param("ignore_transparency", 1.0 if cfg.get("ignore_transparency", false) else 0.0)
	# Express the world sun direction in the sprite's local space so rotation and
	# mirror (negative scale) are both handled. Stored as meta for the per-frame sync.
	var sun_deg = cfg.get("sun_angle", DEFAULTS["sun_angle"])
	var strength = clamp(float(cfg.get("sun_strength", DEFAULTS["sun_strength"])), 0.0, 1.0)
	if cfg.get("link_sun", false):
		var lobj = ov.get_parent()
		if lobj != null and lobj.has_meta("node_id"):
			var ls = _linked_sun(str(lobj.get_meta("node_id")))
			if ls != null:
				if ls[0] != null:
					sun_deg = ls[0]
				strength = ls[1]
	var sun_rad = deg2rad(sun_deg)
	var sun_vec = Vector2(cos(sun_rad), sin(sun_rad))
	var local_sun
	if cfg.get("lock_sun", false):
		# Locked: the angle is already in the sprite's local (texture) space, so
		# the shadow follows the asset's rotation / mirror. Stored as-is.
		ov.set_meta("_local_sun", sun_vec)
		local_sun = sun_vec
	else:
		ov.set_meta("_world_sun", sun_vec)
		local_sun = ov.global_transform.affine_inverse().basis_xform(sun_vec)
	if _global_sun != null:
		# Global Illumination: one WORLD sun for every overlay, link and lock
		# included. The metas above keep the overlay's own sun for when it is off.
		var gr = deg2rad(_global_sun)
		local_sun = ov.global_transform.affine_inverse().basis_xform(Vector2(cos(gr), sin(gr)))
	mat.set_shader_param("local_sun", local_sun)
	mat.set_shader_param("tex_size", size)
	# Mirror our params under the ovr_ prefix too: MERGED materials (source
	# shader + our injected shadow block, see _ovr_apply_merged) expose them
	# prefixed to avoid uniform name collisions. Harmless on the plain shader.
	mat.set_shader_param("ovr_shadow_color", cfg.get("shadow_color", DEFAULTS["shadow_color"]))
	mat.set_shader_param("ovr_opacity", cfg.get("opacity", DEFAULTS["opacity"]))
	mat.set_shader_param("ovr_coverage", cfg.get("coverage", DEFAULTS["coverage"]))
	mat.set_shader_param("ovr_diffusion", cfg.get("diffusion", DEFAULTS["diffusion"]))
	mat.set_shader_param("ovr_curve", cfg.get("curve", DEFAULTS["curve"]))
	mat.set_shader_param("ovr_local_sun", local_sun)
	mat.set_shader_param("ovr_tex_size", size)
	# Bevel mode params (plain + ovr_ mirror, same reason as above).
	var bevel = {
		"overlay_mode": 1.0 if cfg.get("mode", LEGACY_MODE) == "bevel" else 0.0,
		"band_px": float(cfg.get("coverage", DEFAULTS["coverage"])) * COVERAGE_MAX_PX,
		"sun_strength": strength,
		"raised": 1.0 if cfg.get("relief", DEFAULTS["relief"]) == "raised" else 0.0,
		"px_scale": _px_scale(ov)
	}
	for bk in bevel.keys():
		mat.set_shader_param(bk, bevel[bk])
		mat.set_shader_param("ovr_" + bk, bevel[bk])
	# Free Transform warp (no-op when the parent asset isn't distorted).
	_apply_ft_warp_params(ov, ov.get_parent())

func _px_scale(ov) -> Vector2:
	# World px per texel of the overlay sprite (bevel band width is in world px).
	var xf = ov.global_transform
	return Vector2(max(xf.x.length(), 0.0001), max(xf.y.length(), 0.0001))

func remove_shadow(obj) -> void:
	if obj == null or not is_instance_valid(obj):
		return
	if obj.has_meta(META_KEY):
		for ov in obj.get_meta(META_KEY):
			if is_instance_valid(ov):
				_restore_source_sprite(ov)
				ov.queue_free()
		obj.remove_meta(META_KEY)
	# Sweep any stray duplicates.
	for c in obj.get_children():
		if is_instance_valid(c) and c.name.begins_with("OverlayShadowObj"):
			_restore_source_sprite(c)
			c.queue_free()
	if obj.has_meta("node_id"):
		var nid = str(obj.get_meta("node_id"))
		if _active.has(nid):
			_active.erase(nid)

#########################################################################################################
## MERGED MATERIALS (replace mode x Colour and Modify Things)
#########################################################################################################
# CMT recolors assets by swapping a ShaderMaterial onto the sprite. In replace
# mode OUR overlay repaints the asset, so it must reproduce that recoloring or
# the tint would visually vanish. Rather than porting CMT's shader (version
# coupling), we INJECT our shadow block into a COPY of whatever shader code the
# source material carries, and copy its param values over. Strictly read-only
# for CMT: the merged shader + material live on our overlay only.

var _ovr_shader_cache = {}  # source code hash -> merged Shader (compiled once)

# Injected before fragment(). ovr_ prefix avoids uniform name collisions.
const OVR_UNIFORM_BLOCK = """
// ---- Overlay Shadow injection (SoftShadows): uniforms ----
uniform vec4 ovr_shadow_color = vec4(0.0, 0.0, 0.0, 1.0);
uniform float ovr_opacity = 0.5;
uniform float ovr_coverage = 0.5;
uniform float ovr_diffusion = 0.5;
uniform float ovr_curve = 0.0;
uniform vec2 ovr_local_sun = vec2(0.0, 1.0);
uniform vec2 ovr_tex_size = vec2(1.0, 1.0);
uniform float ovr_overlay_mode = 0.0;
uniform float ovr_band_px = 64.0;
uniform vec2 ovr_px_scale = vec2(1.0, 1.0);
uniform float ovr_sun_strength = 0.0;
uniform float ovr_raised = 1.0;

// Bevel band: same search as OverlayShadowObject.shader (bevel_shade).
float ovr_bevel_alpha(sampler2D tex, vec2 uv) {
	if (uv.x < 0.0 || uv.x > 1.0 || uv.y < 0.0 || uv.y > 1.0) return 0.0;
	return texture(tex, uv).a;
}
float ovr_bevel_shade(sampler2D tex, vec2 uv, vec2 texel) {
	if (ovr_band_px < 0.01) return 0.0;
	vec2 sun = ovr_local_sun * ovr_px_scale;
	float sl = length(sun);
	sun = sl > 0.00001 ? sun / sl : vec2(0.0, 1.0);
	if (ovr_raised > 0.5) sun = -sun;
	vec2 to_uv = texel / ovr_px_scale;
	float band_in = clamp(1.0 - ovr_diffusion, 0.0, 0.999);
	float k = pow(2.0, ovr_curve);
	float step_len = ovr_band_px / 10.0;
	float best = 0.0;
	for (int i = 0; i < 16; i++) {
		float ang = float(i) * 0.39269908;
		vec2 d = vec2(cos(ang), sin(ang));
		float w = mix(1.0, max(dot(d, sun), 0.0), ovr_sun_strength);
		if (w > 0.0) {
			float lo = 0.0;
			float hi = -1.0;
			for (int s = 1; s <= 10; s++) {
				float r = step_len * float(s);
				float a = ovr_bevel_alpha(tex, uv + d * r * to_uv);
				if (hi < 0.0) {
					if (a < 0.2) { hi = r; } else { lo = r; }
				}
			}
			if (hi > 0.0) {
				for (int b = 0; b < 4; b++) {
					float mid = 0.5 * (lo + hi);
					if (ovr_bevel_alpha(tex, uv + d * mid * to_uv) < 0.2) { hi = mid; } else { lo = mid; }
				}
				float u = 0.5 * (lo + hi) / ovr_band_px;
				float f = 1.0 - smoothstep(band_in, 1.0, u);
				f = pow(max(f, 0.0), k);
				best = max(best, w * f);
			}
		}
	}
	return best;
}
"""

# Injected right before fragment()'s closing brace: same terminator math as
# OverlayShadowObject.shader (replace branch), applied to whatever COLOR the
# source shader produced. Braces scope the locals away from the host code.
const OVR_FRAGMENT_TAIL = """
	{ // ---- Overlay Shadow injection (SoftShadows): darken toward the sun ----
__OVR_POS__
	vec2 ovr_sun = normalize(ovr_local_sun);
	vec2 ovr_perp = vec2(-ovr_sun.y, ovr_sun.x);
	float ovr_proj = dot(ovr_pp, -ovr_sun);
	float ovr_q = dot(ovr_pp, ovr_perp);
	float ovr_H = 0.5;
	float ovr_qc = clamp(ovr_q, -ovr_H, ovr_H);
	float ovr_arc = sqrt(ovr_H * ovr_H - ovr_qc * ovr_qc);
	ovr_proj += ovr_curve * ovr_arc;
	float ovr_bend = ovr_curve * ovr_H;
	float ovr_hi = 0.75 + max(0.0, ovr_bend);
	float ovr_lo = -0.75 + min(0.0, ovr_bend);
	float ovr_thr = mix(ovr_hi, ovr_lo, ovr_coverage);
	float ovr_w = max(ovr_diffusion * 0.5, 0.002);
	float ovr_t = smoothstep(ovr_thr - ovr_w, ovr_thr + ovr_w, ovr_proj);
	if (ovr_overlay_mode > 0.5) {
		// Bevel mode. Runs in plain UV space: with a fused FT warp + tint
		// material the band follows the UN-warped silhouette.
		ovr_t = ovr_bevel_shade(TEXTURE, UV, TEXTURE_PIXEL_SIZE);
	}
	COLOR.rgb = mix(COLOR.rgb, ovr_shadow_color.rgb, ovr_opacity * ovr_t);
	}
"""

func _is_cmt_material(mat) -> bool:
	# CMT materials carry no meta marker; identify them by their signature
	# uniforms instead (set on every material CMT builds). FT-marked materials
	# are handled by the FT adoption path, not here.
	if not (mat is ShaderMaterial) or mat.shader == null:
		return false
	if mat.has_meta("_ft_warp") or mat.has_meta("_ft_merged"):
		return false
	return mat.get_shader_param("apply_grayscale") != null or mat.get_shader_param("apply_hsl") != null

func _ovr_is_mergeable(mat) -> bool:
	# Materials whose rendering our overlay must reproduce: CMT recoloring, and
	# the FT+CMT fused material (_ft_merged) which carries both the warp and
	# the recoloring in one shader. FT ALONE (_ft_warp) stays on the plain
	# path: pure geometry, already replicated by our ft_ params.
	if _is_cmt_material(mat):
		return true
	return mat is ShaderMaterial and mat.shader != null and mat.has_meta("_ft_merged")

func _ovr_find_fn_block(code, fname):
	# Locates "void <fname>" and its matching braces by depth counting.
	# Returns [fn_start, open_idx, close_idx] on the ORIGINAL code, or null.
	var fi = code.find("void " + fname)
	if fi < 0:
		return null
	var open = code.find("{", fi)
	if open < 0:
		return null
	var depth = 0
	for i in range(open, code.length()):
		var ch = code[i]
		if ch == "{":
			depth += 1
		elif ch == "}":
			depth -= 1
			if depth == 0:
				return [fi, open, i]
	return null

func _ovr_sort_ins(a, b) -> bool:
	return a[0] < b[0]

func _ovr_build_merged_shader(code):
	# Inject into a COPY of the source shader code:
	# - our declarations right after shader_type (global scope, BEFORE both
	#   functions — vertex() may precede fragment() and uses our varying)
	# - "ovr_v_local = VERTEX;" at the end of vertex() when one exists (after
	#   FT's warp moved VERTEX), so the gradient can run in the warped local
	#   space and stay world-anchored — same fix as the plain shader
	# - our shadow block right before fragment()'s closing brace
	# Returns null when the code shape isn't recognized.
	var frag = _ovr_find_fn_block(code, "fragment")
	if frag == null:
		return null
	var vert = _ovr_find_fn_block(code, "vertex")
	var st = code.find("shader_type")
	if st < 0:
		return null
	var decl_at = code.find(";", st)
	if decl_at < 0:
		return null
	decl_at += 1
	var decl = OVR_UNIFORM_BLOCK
	var pos_line = "	vec2 ovr_pp = (UV - vec2(0.5)) * ovr_tex_size / max(ovr_tex_size.x, ovr_tex_size.y);"
	if vert != null:
		decl += "varying vec2 ovr_v_local;\n"
		pos_line = "	vec2 ovr_pp = ovr_v_local / max(ovr_tex_size.x, ovr_tex_size.y);"
	var inserts = [[decl_at, decl], [frag[2], OVR_FRAGMENT_TAIL.replace("__OVR_POS__", pos_line)]]
	if vert != null:
		inserts.append([vert[2], "	ovr_v_local = VERTEX;\n"])
	inserts.sort_custom(self, "_ovr_sort_ins")
	# Assemble by slicing the ORIGINAL code at ascending insertion points, so
	# the indices computed above never shift.
	var out = ""
	var prev = 0
	for ins in inserts:
		out += code.substr(prev, ins[0] - prev) + ins[1]
		prev = ins[0]
	out += code.substr(prev, code.length() - prev)
	var sh = Shader.new()
	sh.code = out
	return sh

func _ovr_apply_merged(ov, src_mat) -> bool:
	# Build (or reuse from cache) the merged material and put it on our overlay.
	var code = src_mat.shader.code
	var key = code.hash()
	var sh = _ovr_shader_cache.get(key, null)
	if sh == null:
		sh = _ovr_build_merged_shader(code)
		if sh == null:
			outputlog("Overlay replace: unrecognized source shader shape, replace suspended", 0)
			return false
		_ovr_shader_cache[key] = sh
	if not ov.has_meta("_ovr_plain_mat"):
		ov.set_meta("_ovr_plain_mat", ov.material)
	var plain = ov.get_meta("_ovr_plain_mat")
	var merged = ShaderMaterial.new()
	merged.shader = sh
	# Copy the source material's param VALUES (uniform names parsed from its
	# own code) so the recoloring matches exactly. Rebuilt on every source
	# material swap (CMT creates a fresh material per tweak), shader cache
	# makes that cheap.
	var rx = RegEx.new()
	rx.compile("uniform\\s+(?:\\w+\\s+)+?(\\w+)\\s*[:=;]")
	for m in rx.search_all(code):
		var pname = m.get_string(1)
		var v = src_mat.get_shader_param(pname)
		if v != null:
			merged.set_shader_param(pname, v)
	# Copy OUR shadow params from the plain overlay material, prefixed.
	for p in ["shadow_color", "opacity", "coverage", "diffusion", "curve", "local_sun", "tex_size",
			"overlay_mode", "band_px", "px_scale", "sun_strength", "raised"]:
		var pv = plain.get_shader_param(p)
		if pv != null:
			merged.set_shader_param("ovr_" + p, pv)
	ov.material = merged
	ov.set_meta("_ovr_merged_from", src_mat)
	return true

func _ovr_restore_plain(ov) -> void:
	# Back to our plain shadow material (source material no longer needs merging).
	if not ov.has_meta("_ovr_merged_from"):
		return
	ov.remove_meta("_ovr_merged_from")
	if ov.has_meta("_ovr_plain_mat"):
		ov.material = ov.get_meta("_ovr_plain_mat")
		# The plain material received NO live updates while the merged one was
		# active (per-frame writes target ov.material) -> refresh what can have
		# gone stale in the meantime: FT warp corners (asset transformed while
		# tinted -> the shadow snapped back to the fusion-time deformation) and
		# tex_size (texture baked/cropped while tinted). local_sun refreshes
		# itself on the next frame tick.
		_apply_ft_warp_params(ov, ov.get_parent())
		var rs = Vector2(1, 1)
		if ov.texture != null:
			rs = ov.texture.get_size()
			if ov.region_enabled:
				rs = ov.region_rect.size
		ov.material.set_shader_param("tex_size", rs)
		ov.material.set_shader_param("ovr_tex_size", rs)

func _restore_source_sprite(ov) -> void:
	# Undo the replace-mode hide before the overlay goes away, or the asset
	# would stay invisible (remove, toggle off, undo, heal rebuild...).
	if not (ov.has_meta("_replace_mode") and ov.get_meta("_replace_mode")):
		return
	if not ov.has_meta("_src_sprite"):
		return
	var src = ov.get_meta("_src_sprite")
	if src != null and is_instance_valid(src) and src.has_meta("_ovr_saved_sma"):
		src.self_modulate.a = src.get_meta("_ovr_saved_sma")
		src.remove_meta("_ovr_saved_sma")

func _on_frame_pre_draw() -> void:
	# Another map was opened: this one is gone, but the signal is still there.
	if not is_instance_valid(global.Editor):
		VisualServer.disconnect("frame_pre_draw", self, "_on_frame_pre_draw")
		return
	if _active.empty():
		return
	var dead = []
	for nid in _active.keys():
		var ov = _active[nid]
		if ov == null or not is_instance_valid(ov):
			dead.append(nid)
			continue
		if ov.material != null:
			# Keep the overlay clipped to the asset's current silhouette: Free
			# Transform crop / soft crop / edge crop replace the source sprite's
			# texture, so mirror it here before computing the sun direction.
			_sync_overlay_texture(ov)
			# Replace mode: the source sprite's own drawing is slaved to the
			# overlay's state — self_modulate.a zeroed while the overlay shows
			# (it re-renders the asset), restored when the overlay is hidden
			# (global Show/Hide toggle flips ov.visible without knowing about
			# replace mode). .visible is never touched so other mods / DD copy
			# keep seeing a normal sprite.
			# SUSPENSION: if the source sprite wears a material other than the
			# one snapshotted at creation, another mod swapped it in (hover
			# tint...). Its effect paints on the SOURCE sprite, so replace steps
			# aside: source shown normally, our overlay muted. It resumes the
			# moment the original material is restored.
			if ov.has_meta("_replace_mode") and ov.get_meta("_replace_mode") and ov.has_meta("_src_sprite"):
				var rsrc = ov.get_meta("_src_sprite")
				if rsrc != null and is_instance_valid(rsrc) and rsrc.has_meta("_ovr_saved_sma"):
					var suspended = false
					var cur_mat = rsrc.material
					if _ovr_is_mergeable(cur_mat):
						# CMT recoloring (tinted, or tinted + FT-warped via the
						# fused _ft_merged shader): render through a MERGED
						# material (its shader + our shadow block). Rebuilt
						# whenever a fresh material is swapped in.
						var merged_from = ov.get_meta("_ovr_merged_from") if ov.has_meta("_ovr_merged_from") else null
						if merged_from != cur_mat:
							if not _ovr_apply_merged(ov, cur_mat):
								suspended = true
					elif cur_mat == null or cur_mat == ov.get_meta("_src_material") or (cur_mat is ShaderMaterial and cur_mat.has_meta("_ft_warp")):
						# Known-good baselines -> plain shadow material:
						# - null: bare sprite (a mod removed its material, e.g.
						#   CMT tint deleted or CMT disabled)
						# - the material snapshotted at creation (never
						#   overwritten, so returning to it always works)
						# - FT ALONE (_ft_warp): pure warp, already replicated
						#   by our plain shader via the ft_ params
						_ovr_restore_plain(ov)
					else:
						# Unknown material = temporary tint (hover...) ->
						# suspend until a known state returns.
						suspended = true
					var want_a = rsrc.get_meta("_ovr_saved_sma") if (suspended or not ov.visible) else 0.0
					if rsrc.self_modulate.a != want_a:
						rsrc.self_modulate.a = want_a
					# Mute the overlay itself while suspended (its own channel,
					# so the global toggle's ov.visible is left alone). Restored
					# to the asset's original alpha, kept in the sprite's meta.
					var want_ov_a = 0.0 if suspended else rsrc.get_meta("_ovr_saved_sma")
					if ov.self_modulate.a != want_ov_a:
						ov.self_modulate.a = want_ov_a
			var ws = ov.get_meta("_world_sun") if ov.has_meta("_world_sun") else Vector2(0, 1)
			# If linked, follow the soft shadow's sun angle live.
			var obj = ov.get_parent()
			# Free Transform warp: keep the overlay's corners in sync with the
			# asset's live distort (drag, undo, removal). Arrays compare by
			# value; near-free when FT publishes no distort data at all.
			var ft_sig = _ft_warp_signature(obj)
			var ft_prev = ov.get_meta("_ov_ft_sig") if ov.has_meta("_ov_ft_sig") else null
			if not (ft_sig == null and ft_prev == null) and ft_sig != ft_prev:
				_apply_ft_warp_params(ov, obj)
			var locked = false
			if _global_sun != null:
				# Global Illumination overrides link AND lock (world sun).
				var gr = deg2rad(_global_sun)
				ws = Vector2(cos(gr), sin(gr))
				if _monitored != null and is_instance_valid(_monitored) and _monitored == obj and ui.has("dial"):
					_set_dial(round(_global_sun), ui["strength_spin"].value / 100.0)
			elif obj != null and obj.has_meta("_overlay_config"):
				var ocfg = obj.get_meta("_overlay_config")
				if ocfg is Dictionary and ocfg.get("lock_sun", false):
					locked = true
				elif ocfg is Dictionary and ocfg.get("link_sun", false):
					var ls = _linked_sun(nid)
					if ls != null:
						# Angle: null while the soft shadow has no direction
						# (zero offset) -> the overlay keeps its own angle.
						var lsun = ls[0] if ls[0] != null else float(ocfg.get("sun_angle", DEFAULTS["sun_angle"]))
						var lr = deg2rad(lsun)
						ws = Vector2(cos(lr), sin(lr))
						ov.set_meta("_world_sun", ws)
						# Distance (bevel directionality) follows the soft shadow too.
						ov.material.set_shader_param("sun_strength", ls[1])
						ov.material.set_shader_param("ovr_sun_strength", ls[1])
						# Reflect the live linked sun in the UI of the selected object.
						if _monitored != null and is_instance_valid(_monitored) and _monitored == obj and ui.has("dial") and ui["link_sun"].pressed:
							_set_dial(round(lsun), ls[1])
			var live_ls
			if locked:
				# Locked to the texture: no world -> local conversion needed.
				live_ls = ov.get_meta("_local_sun") if ov.has_meta("_local_sun") else Vector2(0, 1)
			else:
				live_ls = ov.global_transform.affine_inverse().basis_xform(ws)
			ov.material.set_shader_param("local_sun", live_ls)
			ov.material.set_shader_param("ovr_local_sun", live_ls)
			# Bevel band is in world px: follow the asset's live scale.
			var pxs = _px_scale(ov)
			ov.material.set_shader_param("px_scale", pxs)
			ov.material.set_shader_param("ovr_px_scale", pxs)
	for nid in dead:
		_active.erase(nid)

func _sync_overlay_texture(ov) -> void:
	# Mirror the source sprite's texture + region onto the overlay so that any
	# texture-baking transform (FT crop / soft crop / edge crop, which swap the
	# sprite's texture and disable region) is reflected in the overlay shadow.
	# Cheap: identity comparisons, writes only on change.
	if not ov.has_meta("_src_sprite"):
		return
	var src = ov.get_meta("_src_sprite")
	if src == null or not is_instance_valid(src):
		return
	var region_changed = src.region_enabled and ov.region_rect != src.region_rect
	if ov.texture == src.texture and ov.region_enabled == src.region_enabled and not region_changed:
		return
	ov.texture = src.texture
	ov.region_enabled = src.region_enabled
	if src.region_enabled:
		ov.region_rect = src.region_rect
	# Refresh the silhouette size used by the shadow shader.
	if ov.material != null:
		var size = Vector2(1, 1)
		if ov.texture != null:
			size = ov.texture.get_size()
			if ov.region_enabled:
				size = ov.region_rect.size
		ov.material.set_shader_param("tex_size", size)
		ov.material.set_shader_param("ovr_tex_size", size)

#########################################################################################################
## CLONE / COPY-PASTE DETECTION
#########################################################################################################

func _on_new_node_added(node) -> void:
	if node == null or not is_instance_valid(node):
		return
	_pending_signal_nodes.append(node)

func _on_monitor_tick() -> void:
	# Self-heal: roughly once a second, rebuild any saved+enabled overlay whose
	# live sprite is missing (native delete + undo restores the object node but
	# not our injected overlay child). No-op in steady state.
	_heal_counter += 1
	if _heal_counter >= 100:
		_heal_counter = 0
		_heal_missing_shadows()

	var ctrl = Input.is_key_pressed(KEY_CONTROL)
	var c_pressed = Input.is_key_pressed(KEY_C)
	var v_pressed = Input.is_key_pressed(KEY_V)

	if ctrl and c_pressed and not v_pressed and not _ctrl_c_was:
		var ids = []
		for sel in global.Editor.Tools["SelectTool"].Selected:
			if is_instance_valid(sel) and sel.has_meta("node_id"):
				ids.append(str(sel.get_meta("node_id")))
		if ids.size() > 0:
			_copy_source_ids = ids
	_ctrl_c_was = ctrl and c_pressed

	if ctrl and v_pressed and not _ctrl_v_was:
		if _copy_source_ids.size() > 0:
			_paste_pending = true
	_ctrl_v_was = ctrl and v_pressed

	for node in global.Editor.Tools["SelectTool"].Selected:
		if is_obj(node):
			_check_clone(node)

	_process_signal_nodes()
	_process_clone_batch()

func _heal_missing_shadows() -> void:
	if not global.ModMapData.has(DATA_KEY):
		return
	for nid in global.ModMapData[DATA_KEY].keys():
		var cfg = global.ModMapData[DATA_KEY][nid]
		if not (cfg is Dictionary) or not cfg.get("enabled", false):
			continue
		if int(nid) < 0:
			continue
		if not global.World.HasNodeID(int(nid)):
			continue
		var node = global.World.GetNodeByID(int(nid))
		if node == null or not is_instance_valid(node) or not is_obj(node):
			continue
		# Skip if a live overlay already exists on this node.
		if node.has_meta(META_KEY):
			var alive = false
			for ov in node.get_meta(META_KEY):
				if is_instance_valid(ov):
					alive = true
					break
			if alive:
				continue
		var sprite = get_sprite(node)
		if sprite == null or sprite.texture == null:
			continue  # not ready yet — try again next scan
		var rcfg = cfg.duplicate()
		if rcfg.has("shadow_color") and rcfg["shadow_color"] is String:
			rcfg["shadow_color"] = Color(rcfg["shadow_color"])
		create_shadow(node, rcfg)
		_all_known_ids[str(nid)] = node

func _process_signal_nodes() -> void:
	# Register freshly placed objects so they aren't later mistaken for clones.
	# (Overlay has no ObjectTool placement toggle, so we only register.)
	if _pending_signal_nodes.size() == 0:
		return
	var nodes = _pending_signal_nodes.duplicate()
	_pending_signal_nodes.clear()
	for node in nodes:
		if not is_instance_valid(node) or not is_obj(node) or not node.has_meta("node_id"):
			continue
		_all_known_ids[str(node.get_meta("node_id"))] = node

func _check_clone(node) -> void:
	if node == null or not is_instance_valid(node) or not node.has_meta("node_id"):
		return
	var nid = str(node.get_meta("node_id"))
	if _all_known_ids.has(nid):
		return
	if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(nid):
		_all_known_ids[nid] = node
		return
	_clone_batch.append(node)

func _process_clone_batch() -> void:
	if _clone_batch.size() == 0:
		return
	var batch = _clone_batch.duplicate()
	_clone_batch.clear()
	var is_paste = _paste_pending
	_paste_pending = false

	for i in range(batch.size()):
		var node = batch[i]
		if not is_instance_valid(node) or not node.has_meta("node_id"):
			continue
		var nid = str(node.get_meta("node_id"))

		# Ctrl+V: match by index against the copy source (preserves order).
		# A tracked paste source is authoritative — even when it has NO config
		# recorded (i.e. the copied original never had a shadow), that absence
		# must be respected instead of falling through to the texture fallback
		# below, which would wrongly borrow some OTHER object's shadow.
		if is_paste and i < _copy_source_ids.size():
			var src_id = _copy_source_ids[i]
			if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(src_id):
				var src = global.ModMapData[DATA_KEY][src_id]
				if src is Dictionary:
					_apply_clone_config(node, src)
					_all_known_ids[nid] = node
					continue
			# Tracked source exists but has no data at all -> definitively "no shadow".
			_all_known_ids[nid] = node
			continue

		# Fallback by texture match DISABLED: it borrowed shadow config from any
		# OTHER object sharing the same texture, regardless of whether the actual
		# copied source had a shadow. Covers DD's own Copy/Paste toolbar buttons
		# (no reliable way to track their true source) — pasting via those buttons
		# now never inherits a shadow; re-apply manually if needed. Ctrl+C/V above
		# remains fully accurate since it tracks the real source.

		_all_known_ids[nid] = node

func _apply_clone_config(node, src_cfg: Dictionary) -> void:
	# Strip stale meta from the clone (points at the source's overlay sprite).
	if node.has_meta(META_KEY):
		node.remove_meta(META_KEY)
	var cfg = src_cfg.duplicate()
	if cfg.has("shadow_color") and cfg["shadow_color"] is String:
		cfg["shadow_color"] = Color(cfg["shadow_color"])
	save_data(node, cfg)
	if cfg.get("enabled", false):
		create_shadow(node, cfg)

func _find_config_by_texture(node, exclude_id: String):
	if not global.ModMapData.has(DATA_KEY):
		return null
	var spr = get_sprite(node)
	if spr == null or spr.texture == null:
		return null
	var tpath = spr.texture.resource_path
	if tpath == "":
		return null
	for src_id in global.ModMapData[DATA_KEY].keys():
		if src_id == exclude_id:
			continue
		var cfg = global.ModMapData[DATA_KEY][src_id]
		if not (cfg is Dictionary) or not cfg.get("enabled", false):
			continue
		if not global.World.HasNodeID(int(src_id)):
			continue
		var src_node = global.World.GetNodeByID(int(src_id))
		if src_node == null or not is_instance_valid(src_node):
			continue
		var src_spr = get_sprite(src_node)
		if src_spr != null and src_spr.texture != null and src_spr.texture.resource_path == tpath:
			return cfg
	return null

func _seed_known_ids() -> void:
	var lvl = global.World.GetCurrentLevel()
	if lvl == null:
		return
	var root = lvl.get_parent()
	if root == null:
		return
	for i in range(root.get_child_count()):
		var level = root.get_child(i)
		if not is_instance_valid(level):
			continue
		for cn in ["Objects", "Roofs"]:
			var cont = level.get_node_or_null(cn)
			if cont == null:
				continue
			for child in cont.get_children():
				if is_instance_valid(child) and child.has_meta("node_id"):
					_all_known_ids[str(child.get_meta("node_id"))] = child

#########################################################################################################
## UI
#########################################################################################################

func build_ui() -> void:
	var panel = global.Editor.Toolset.GetToolPanel("SelectTool")
	var parent = panel.objectOptions
	ui["_obj_parent"] = parent

	var c = VBoxContainer.new()
	c.name = "OverlayShadowObjectsContainer"
	ui["container"] = c

	c.add_child(HSeparator.new())

	# Title row: [stairs icon] label + enable toggle
	var trow = HBoxContainer.new()
	var icon = _create_stairs_icon()
	if icon != null:
		trow.add_child(icon)
	var title = Label.new()
	title.text = "Overlay Shadow"
	title.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	trow.add_child(title)
	var enable = CheckButton.new()
	enable.pressed = false
	enable.connect("toggled", self, "_on_enable_toggled")
	trow.add_child(enable)
	ui["enable"] = enable
	c.add_child(trow)

	# Settings panel
	var sp = VBoxContainer.new()
	sp.name = "OverlaySettings"
	sp.visible = false
	ui["panel"] = sp

	# Style dropdown: Gradient = terminator across the asset, Bevel = band
	# along the silhouette.
	var mrow = HBoxContainer.new()
	var ml = Label.new()
	ml.text = "Style"
	ml.rect_min_size.x = 70
	mrow.add_child(ml)
	var mode_opt = OptionButton.new()
	mode_opt.add_item("Gradient", 0)
	mode_opt.add_item("Bevel", 1)
	mode_opt.hint_tooltip = "Gradient: a shadow gradient sweeps across the asset, away from the sun\nBevel: a shadow band follows the asset's edges (dial at the center = sun from above: every edge)"
	mode_opt.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	mode_opt.connect("item_selected", self, "_on_mode_selected")
	mrow.add_child(mode_opt)
	ui["mode_opt"] = mode_opt
	sp.add_child(mrow)

	# Relief buttons (bevel only), same as the pattern overlay.
	var rrow = HBoxContainer.new()
	var relief_names = ["Raised", "Lowered"]
	var relief_tips = ["The asset is a bump / dome: the edges away from the sun are in shadow",
		"The asset is a hollow: its rim shades the edges facing the sun"]
	for i in range(2):
		var rbtn = Button.new()
		rbtn.text = " " + relief_names[i]
		rbtn.hint_tooltip = relief_tips[i]
		rbtn.toggle_mode = true
		rbtn.size_flags_horizontal = Control.SIZE_EXPAND_FILL
		rbtn.align = Button.ALIGN_CENTER
		rbtn.focus_mode = Control.FOCUS_NONE
		rbtn.connect("pressed", self, "_on_relief_pressed", [i])
		rrow.add_child(rbtn)
		ui["relief_btn_" + str(i)] = rbtn
	sp.add_child(rrow)
	ui["relief_row"] = rrow

	# Sun dial header: Distance [spin %]  Angle [spin °]  [reset]
	# Dial: handle = sun direction. Bevel: distance from the center =
	# directionality (center = sun from above, rim = fully directional), same
	# non-linear radius as the soft shadow dial. Gradient: angle only (the
	# handle stays on the rim, Distance is hidden).
	var sun_row = HBoxContainer.new()
	var sl = Label.new()
	sl.text = "Distance"
	sun_row.add_child(sl)
	ui["strength_label"] = sl
	var strength_spin = SpinBox.new()
	strength_spin.min_value = 0
	strength_spin.max_value = 100
	strength_spin.step = 1
	strength_spin.suffix = "%"
	strength_spin.value = DEFAULTS["sun_strength"] * 100.0
	strength_spin.rect_min_size.x = 80
	strength_spin.connect("value_changed", self, "_on_sun_spin_changed")
	sun_row.add_child(strength_spin)
	ui["strength_spin"] = strength_spin
	var angle_l = Label.new()
	angle_l.text = "Angle"
	sun_row.add_child(angle_l)
	var angle_spin = SpinBox.new()
	angle_spin.min_value = 0
	angle_spin.max_value = 359
	angle_spin.step = 1
	angle_spin.suffix = "°"
	angle_spin.value = _spin_from_world(DEFAULTS["sun_angle"])
	angle_spin.rect_min_size.x = 72
	angle_spin.connect("value_changed", self, "_on_sun_spin_changed")
	sun_row.add_child(angle_spin)
	ui["angle_spin"] = angle_spin
	var spacer = Control.new()
	spacer.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	sun_row.add_child(spacer)
	var sun_rb = _make_icon_button("icons/reset.png", "Reset sun", 0.5)
	sun_rb.connect("pressed", self, "_on_single_reset", ["sun"])
	sun_row.add_child(sun_rb)
	sp.add_child(sun_row)

	# Link / Lock sit beside the dial.
	var side = VBoxContainer.new()
	side.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	var link_btn = _make_icon_button("icons/link.png", "Link to the soft shadow's sun", 0.5)
	link_btn.toggle_mode = true
	link_btn.pressed = DEFAULTS["link_sun"]
	link_btn.connect("toggled", self, "_on_link_toggled")
	side.add_child(link_btn)
	ui["link_sun"] = link_btn
	var lock_btn = _make_icon_button("icons/lock.png", "Lock the sun angle to the asset texture (follows its rotation)", 0.5)
	lock_btn.toggle_mode = true
	lock_btn.pressed = DEFAULTS["lock_sun"]
	lock_btn.connect("toggled", self, "_on_lock_toggled")
	side.add_child(lock_btn)
	ui["lock_sun"] = lock_btn

	var cc = CenterContainer.new()
	cc.rect_clip_content = false
	var dial_row = HBoxContainer.new()
	dial_row.add_constant_override("separation", 12)
	var mc = MarginContainer.new()
	mc.rect_clip_content = false
	for m in ["margin_left", "margin_right", "margin_top", "margin_bottom"]:
		mc.add_constant_override(m, 8)
	mc.add_child(_create_dial())
	dial_row.add_child(mc)
	dial_row.add_child(side)
	cc.add_child(dial_row)
	sp.add_child(cc)
	_set_mode_ui(MODES.find(DEFAULTS["mode"]))
	_set_relief_buttons(0)
	_set_dial(DEFAULTS["sun_angle"], DEFAULTS["sun_strength"])
	_update_link_enabled(DEFAULTS["link_sun"])

	_add_slider(sp, "Coverage", "coverage", 0.0, 1.0, 0.01)
	_add_slider(sp, "Blur", "diffusion", 0.0, 1.0, 0.01)
	_add_slider(sp, "Curve", "curve", -2.0, 2.0, 0.01)
	_add_slider(sp, "Opacity", "opacity", 0.05, 1.0, 0.01)

	# Ignore Transparency: replace-color mode — semi-transparent pixels take the
	# shadow tint while keeping their original alpha, instead of stacking a
	# translucent shadow that lets the pixels below show through.
	var it_row = HBoxContainer.new()
	var it_l = Label.new()
	it_l.text = "Ignore Transparency Colors"
	it_l.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	it_row.add_child(it_l)
	var it_btn = CheckButton.new()
	it_btn.pressed = DEFAULTS["ignore_transparency"]
	it_btn.hint_tooltip = "Tint semi-transparent pixels with the shadow color, keeping their alpha"
	it_btn.connect("toggled", self, "_on_ignore_transparency_toggled")
	it_row.add_child(it_btn)
	ui["ignore_transparency"] = it_btn
	sp.add_child(it_row)

	var crow = HBoxContainer.new()
	var cl = Label.new()
	cl.text = "Color"
	cl.rect_min_size.x = 70
	crow.add_child(cl)
	var cp = ColorPickerButton.new()
	cp.color = DEFAULTS["shadow_color"]
	cp.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	cp.connect("color_changed", self, "_on_color")
	# Hide the screen-picker eyedropper (it crashes DD).
	cp.connect("pressed", self, "_disable_color_pipette", [cp])
	crow.add_child(cp)
	ui["color"] = cp
	var color_reset = _make_icon_button("icons/reset.png", "Reset color", 0.5)
	color_reset.connect("pressed", self, "_on_single_reset", ["shadow_color"])
	crow.add_child(color_reset)
	sp.add_child(crow)

	# Actions row: [label] [Reset] [Copy] [Paste]
	var actions = HBoxContainer.new()
	var alabel = Label.new()
	alabel.text = "Shadow"
	alabel.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	actions.add_child(alabel)
	var reset_btn = Button.new()
	reset_btn.text = "Reset"
	reset_btn.icon = _load_icon("icons/reset.png", 0.5)
	reset_btn.hint_tooltip = "Reset overlay to defaults"
	reset_btn.connect("pressed", self, "_on_reset")
	actions.add_child(reset_btn)
	var copy_btn = Button.new()
	copy_btn.text = "Copy"
	copy_btn.icon = _load_icon("icons/copy.png", 0.5)
	copy_btn.hint_tooltip = "Copy overlay settings"
	copy_btn.connect("pressed", self, "_on_copy")
	actions.add_child(copy_btn)
	var paste_btn = Button.new()
	paste_btn.text = "Paste"
	paste_btn.icon = _load_icon("icons/paste.png", 0.5)
	paste_btn.hint_tooltip = "Paste overlay settings to selected"
	paste_btn.connect("pressed", self, "_on_paste")
	actions.add_child(paste_btn)
	sp.add_child(actions)

	c.add_child(sp)

func _add_slider(parent, label: String, key: String, mn, mx, step) -> void:
	var row = HBoxContainer.new()
	var l = Label.new()
	l.text = label
	l.rect_min_size.x = 70
	row.add_child(l)
	var s = HSlider.new()
	s.min_value = mn
	s.max_value = mx
	s.step = step
	s.value = DEFAULTS[key]
	s.size_flags_horizontal = Control.SIZE_EXPAND_FILL
	s.size_flags_vertical = Control.SIZE_SHRINK_CENTER
	s.connect("value_changed", self, "_on_slider", [key])
	row.add_child(s)
	var sb = SpinBox.new()
	sb.min_value = mn
	sb.max_value = mx
	sb.step = step
	sb.value = DEFAULTS[key]
	sb.connect("value_changed", self, "_on_spin", [key])
	row.add_child(sb)
	var rb = _make_icon_button("icons/reset.png", "Reset " + label, 0.5)
	rb.connect("pressed", self, "_on_single_reset", [key])
	row.add_child(rb)
	ui[key + "_slider"] = s
	ui[key + "_spin"] = sb
	parent.add_child(row)

#########################################################################################################
## UI — MODE / RELIEF BUTTONS
#########################################################################################################

func _is_bevel_ui() -> bool:
	return ui.has("mode_opt") and ui["mode_opt"].selected == 1

func _set_mode_ui(idx: int) -> void:
	ui["mode_opt"].select(idx)   # select() does not emit item_selected
	# Relief + Distance only make sense in bevel mode.
	var bevel = idx == 1
	if ui.has("relief_row"):
		ui["relief_row"].visible = bevel
	if ui.has("strength_spin"):
		ui["strength_label"].visible = bevel
		ui["strength_spin"].visible = bevel
	# The handle sits on the rim in gradient mode: re-place it.
	if ui.has("dial"):
		_set_dial(_world_from_spin(ui["angle_spin"].value), ui["strength_spin"].value / 100.0)

func _set_relief_buttons(idx: int) -> void:
	for i in range(2):
		var b = ui["relief_btn_" + str(i)]
		b.pressed = (i == idx)
		b.icon = b.get_icon("radio_checked" if i == idx else "radio_unchecked", "CheckBox")

func _on_mode_selected(idx: int) -> void:
	_set_mode_ui(idx)
	if _syncing:
		return
	apply_to_selected(false, ["mode"])

# Default of a slider key for the mode currently shown (Coverage means two
# different things in the two modes).
func _default_for(key: String):
	if key == "coverage" and not _is_bevel_ui():
		return GRADIENT_COVERAGE
	return DEFAULTS[key]

func _on_relief_pressed(idx: int) -> void:
	_set_relief_buttons(idx)
	if _syncing:
		return
	apply_to_selected(false, ["relief"])

#########################################################################################################
## UI — SUN DIAL (handle = sun direction; bevel: radius = directionality)
#########################################################################################################

# The Angle spin shows the same convention as the Soft Shadow dial (0° = sun at
# noon / top, 90° = right, clockwise). Internally sun_angle stays in world
# degrees (0 = right, 90 = down): displayed = world + 90.
func _spin_from_world(world_deg: float) -> float:
	return fposmod(world_deg + 90.0, 360.0)

func _world_from_spin(spin_deg: float) -> float:
	return fposmod(spin_deg - 90.0, 360.0)

func _make_circle_texture(size: int, color: Color) -> ImageTexture:
	var img = Image.new()
	img.create(size, size, false, Image.FORMAT_RGBA8)
	img.lock()
	var center = Vector2(size / 2.0, size / 2.0)
	var radius = size / 2.0
	for y in range(size):
		for x in range(size):
			img.set_pixel(x, y, color if Vector2(x, y).distance_to(center) <= radius else Color(0, 0, 0, 0))
	img.unlock()
	var tex = ImageTexture.new()
	tex.create_from_image(img, 0)
	return tex

func _make_ring_texture(size: int, color: Color) -> ImageTexture:
	var img = Image.new()
	img.create(size, size, false, Image.FORMAT_RGBA8)
	img.lock()
	var center = Vector2(size / 2.0, size / 2.0)
	var radius = size / 2.0
	for y in range(size):
		for x in range(size):
			img.set_pixel(x, y, color if abs(Vector2(x, y).distance_to(center) - radius) < 1.0 else Color(0, 0, 0, 0))
	img.unlock()
	var tex = ImageTexture.new()
	tex.create_from_image(img, 0)
	return tex

func _create_dial() -> Control:
	var size = DIAL_SIZE
	var dial = Control.new()
	dial.name = "SunDial"
	dial.rect_min_size = Vector2(size, size)
	dial.rect_size = Vector2(size, size)
	dial.rect_clip_content = false
	var bg = TextureRect.new()
	bg.texture = _make_circle_texture(size, Color(0.12, 0.12, 0.12, 1.0))
	bg.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dial.add_child(bg)
	for ring_frac in [0.25, 0.5, 0.75]:
		var rs = int(size * ring_frac)
		var ring = TextureRect.new()
		ring.texture = _make_ring_texture(rs, Color(0.22, 0.22, 0.22, 1.0))
		ring.rect_position = Vector2((size - rs) / 2.0, (size - rs) / 2.0)
		ring.mouse_filter = Control.MOUSE_FILTER_IGNORE
		dial.add_child(ring)
	for diag in [45.0, 135.0, 225.0, 315.0]:
		var dr = deg2rad(diag)
		for d in range(4, int(size / 2.0 - 2.0), 3):
			var dot_line = ColorRect.new()
			dot_line.color = Color(0.20, 0.20, 0.20, 0.5)
			dot_line.rect_min_size = Vector2(1, 1)
			dot_line.rect_position = Vector2(size / 2.0 + cos(dr) * d, size / 2.0 + sin(dr) * d)
			dot_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
			dial.add_child(dot_line)
	var h_line = ColorRect.new()
	h_line.color = Color(0.25, 0.25, 0.25, 0.6)
	h_line.rect_position = Vector2(0, size / 2.0 - 0.5)
	h_line.rect_min_size = Vector2(size, 1)
	h_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dial.add_child(h_line)
	var v_line = ColorRect.new()
	v_line.color = Color(0.25, 0.25, 0.25, 0.6)
	v_line.rect_position = Vector2(size / 2.0 - 0.5, 0)
	v_line.rect_min_size = Vector2(1, size)
	v_line.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dial.add_child(v_line)
	var center_dot = ColorRect.new()
	center_dot.color = Color(0.4, 0.4, 0.4, 1.0)
	center_dot.rect_min_size = Vector2(3, 3)
	center_dot.rect_position = Vector2(size / 2.0 - 1.5, size / 2.0 - 1.5)
	center_dot.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dial.add_child(center_dot)
	var snap_pos = {
		"snap_315": Vector2(size - 8, -4),
		"snap_45": Vector2(size - 8, size - 8),
		"snap_135": Vector2(-4, size - 8),
		"snap_225": Vector2(-4, -4)}
	var snap_deg = {"snap_315": 315.0, "snap_45": 45.0, "snap_135": 135.0, "snap_225": 225.0}
	var snap_tip = {"snap_315": "Sun NE", "snap_45": "Sun SE", "snap_135": "Sun SW", "snap_225": "Sun NW"}
	for key in SNAP_KEYS:
		var b = TextureButton.new()
		b.name = key
		b.texture_normal = _make_circle_texture(12, Color(0.3, 0.3, 0.3, 0.8))
		b.texture_pressed = _make_circle_texture(12, Color(0.353, 0.698, 1.0, 1.0))
		b.toggle_mode = true
		b.rect_position = snap_pos[key]
		b.rect_min_size = Vector2(12, 12)
		b.hint_tooltip = snap_tip[key]
		b.connect("toggled", self, "_on_snap_toggled", [key, snap_deg[key]])
		dial.add_child(b)
		ui[key] = b
	var handle = ColorRect.new()
	handle.name = "Handle"
	handle.color = Color(0.95, 0.6, 0.1, 1.0)
	handle.rect_min_size = Vector2(10, 10)
	handle.rect_position = Vector2(size / 2.0 - 5, size / 2.0 - 5)
	handle.mouse_filter = Control.MOUSE_FILTER_IGNORE
	dial.add_child(handle)
	dial.set_meta("dragging", false)
	dial.set_meta("snap_angle", -1.0)
	dial.connect("gui_input", self, "_on_dial_input", [dial])
	ui["dial"] = dial
	ui["dial_dot"] = handle
	return dial

func _soft_module():
	return core.get("dropshadow_objects") if core != null else null

# A sun edit made on the overlay's dial / spins. Linked and the object has a
# soft shadow: the link is two-way, so the soft shadow's dial is driven (same
# handle position; angle only in gradient mode) and the overlay follows it.
# Otherwise (no soft shadow to drive) a hand edit breaks the link.
func _commit_sun(angle: float, strength: float) -> void:
	var driven = false
	if ui["link_sun"].pressed and _monitored != null and is_instance_valid(_monitored):
		var soft = _soft_module()
		if soft != null and soft.has_method("overlay_drive_sun"):
			driven = soft.overlay_drive_sun(_monitored, angle, strength, not _is_bevel_ui())
	if not driven:
		_unlink()
	_set_dial(angle, strength)
	# Driven: the soft shadow module records the undo step; our own copy of
	# the sun is saved silently (used when the soft shadow has no direction,
	# and once unlinked).
	var was = _history_suspend
	if driven:
		_history_suspend = true
	apply_to_selected(false, ["sun_angle", "sun_strength", "link_sun"])
	_history_suspend = was

func get_link_state(node):
	# null = no overlay shadow on this object; else whether its sun is linked.
	if not is_obj(node) or not node.has_meta("node_id"):
		return null
	var nid = str(node.get_meta("node_id"))
	if not global.ModMapData.has(DATA_KEY) or not global.ModMapData[DATA_KEY].has(nid):
		return null
	var cfg = global.ModMapData[DATA_KEY][nid]
	if not (cfg is Dictionary) or not cfg.get("enabled", false):
		return null
	return bool(cfg.get("link_sun", false))

func set_link_from_soft(pressed: bool) -> void:
	# The Link button beside the SOFT shadow dial was toggled: same as ours.
	if ui.has("link_sun") and ui["link_sun"].pressed != pressed:
		ui["link_sun"].pressed = pressed

func _notify_soft_link_ui() -> void:
	var soft = _soft_module()
	if soft != null and soft.has_method("refresh_overlay_link_ui"):
		soft.refresh_overlay_link_ui()

# Breaks the link to the soft shadow's sun (hand edit with nothing to drive).
func _unlink() -> void:
	if ui.has("link_sun") and ui["link_sun"].pressed:
		var prev = _syncing
		_syncing = true
		ui["link_sun"].pressed = false
		_syncing = prev
		_update_link_enabled(false)

func _on_dial_input(event: InputEvent, dial: Control) -> void:
	if event is InputEventMouseButton and event.button_index == BUTTON_LEFT:
		dial.set_meta("dragging", event.pressed)
		if event.pressed:
			_update_dial_from_mouse(event.position, dial)
	elif event is InputEventMouseMotion and dial.get_meta("dragging"):
		_update_dial_from_mouse(event.position, dial)

func _update_dial_from_mouse(pos: Vector2, dial: Control) -> void:
	var radius = DIAL_SIZE / 2.0
	var delta = pos - Vector2(radius, radius)
	var dist = delta.length()
	if dist > radius:
		delta = delta.normalized() * radius
		dist = radius
	var frac = dist / radius
	var angle = _world_from_spin(ui["angle_spin"].value)
	if dist > 0.5:
		angle = fposmod(rad2deg(atan2(delta.y, delta.x)), 360.0)
	var snap_angle = dial.get_meta("snap_angle") as float
	if snap_angle >= 0.0:
		var sd = Vector2(cos(deg2rad(snap_angle)), sin(deg2rad(snap_angle)))
		var proj = delta.dot(sd)
		frac = 0.0 if proj <= 0.0 else min(proj, radius) / radius
		angle = snap_angle
	# Bevel: quadratic radius, like the soft shadow dial. Gradient: angle only,
	# the stored Distance is left untouched.
	var strength = frac * frac if _is_bevel_ui() else ui["strength_spin"].value / 100.0
	_commit_sun(round(angle), strength)

func _on_snap_toggled(pressed: bool, key: String, angle: float) -> void:
	var dial = ui.get("dial")
	if dial == null:
		return
	if pressed:
		for k in SNAP_KEYS:
			if k != key:
				ui[k].pressed = false
		dial.set_meta("snap_angle", angle)
		var strength = ui["strength_spin"].value / 100.0
		if strength <= 0.0 and _is_bevel_ui():
			strength = 1.0
		_commit_sun(angle, strength)
	else:
		dial.set_meta("snap_angle", -1.0)

func _deactivate_snaps() -> void:
	for k in SNAP_KEYS:
		if ui.has(k):
			ui[k].pressed = false
	if ui.has("dial"):
		ui["dial"].set_meta("snap_angle", -1.0)

func _on_sun_spin_changed(_v) -> void:
	if _syncing:
		return
	var angle = _world_from_spin(ui["angle_spin"].value)
	var dial = ui.get("dial")
	if dial != null and (dial.get_meta("snap_angle") as float) >= 0.0:
		if abs(angle - (dial.get_meta("snap_angle") as float)) > 0.5:
			_deactivate_snaps()
	_commit_sun(angle, ui["strength_spin"].value / 100.0)

# Sets spins + handle from (world sun angle deg, strength 0..1).
func _set_dial(angle: float, strength: float) -> void:
	if not ui.has("dial"):
		return
	var was = _syncing
	_syncing = true
	strength = clamp(strength, 0.0, 1.0)
	ui["angle_spin"].value = round(_spin_from_world(angle))
	ui["strength_spin"].value = round(strength * 100.0)
	var radius = DIAL_SIZE / 2.0
	var direction = Vector2(cos(deg2rad(angle)), sin(deg2rad(angle)))
	# Handle position linear in the value (mouse -> value is quadratic): the
	# handle slows down toward the center, like the other tools' dials.
	# Gradient mode has no distance: the handle stays on the rim.
	var shown = strength if _is_bevel_ui() else 1.0
	var p = Vector2(radius, radius) + direction * shown * radius
	ui["dial_dot"].rect_position = Vector2(p.x - 5, p.y - 5)
	_syncing = was

#########################################################################################################
## UI HELPERS
#########################################################################################################

func _load_icon(icon_path: String, scale: float = 1.0) -> ImageTexture:
	var image = Image.new()
	if image.load(global.Root + icon_path) != OK:
		return null
	if scale != 1.0:
		image.resize(int(image.get_width() * scale), int(image.get_height() * scale), Image.INTERPOLATE_LANCZOS)
	var texture = ImageTexture.new()
	texture.create_from_image(image)
	return texture

func _make_icon_button(icon_path: String, tooltip: String, icon_scale: float = 1.0) -> Button:
	var btn = Button.new()
	btn.hint_tooltip = tooltip
	btn.icon = _load_icon(icon_path, icon_scale)
	return btn

func _create_stairs_icon() -> TextureRect:
	var tex = _load_icon("icons/stairs.png", 0.85)
	if tex == null:
		return null
	var rect = TextureRect.new()
	rect.texture = tex
	rect.stretch_mode = TextureRect.STRETCH_KEEP_CENTERED
	rect.rect_min_size = Vector2(18, 18)
	return rect

func _disable_color_pipette(picker_btn: ColorPickerButton) -> void:
	var picker = picker_btn.get_picker()
	if picker == null:
		return
	_hide_screen_picker(picker)

func _hide_screen_picker(node) -> void:
	for child in node.get_children():
		if child is ToolButton:
			child.visible = false
			return
		if child.get_child_count() > 0:
			_hide_screen_picker(child)

func _on_single_reset(key) -> void:
	_syncing = true
	if key == "shadow_color":
		ui["color"].color = DEFAULTS["shadow_color"]
	elif key == "sun":
		_syncing = false
		_deactivate_snaps()
		_commit_sun(DEFAULTS["sun_angle"], DEFAULTS["sun_strength"])
		return
	elif ui.has(key + "_slider"):
		ui[key + "_slider"].value = _default_for(key)
		ui[key + "_spin"].value = _default_for(key)
	_syncing = false
	apply_to_selected(false, [key])

func _on_reset() -> void:
	_syncing = true
	# The Style (Gradient / Bevel) is kept: Reset restores that style's defaults.
	for key in SLIDER_KEYS:
		ui[key + "_slider"].value = _default_for(key)
		ui[key + "_spin"].value = _default_for(key)
	_set_relief_buttons(RELIEFS.find(DEFAULTS["relief"]))
	_deactivate_snaps()
	_set_dial(DEFAULTS["sun_angle"], DEFAULTS["sun_strength"])
	ui["color"].color = DEFAULTS["shadow_color"]
	ui["link_sun"].pressed = DEFAULTS["link_sun"]
	ui["lock_sun"].pressed = DEFAULTS["lock_sun"]
	_update_link_enabled(DEFAULTS["link_sun"])
	ui["ignore_transparency"].pressed = DEFAULTS["ignore_transparency"]
	_syncing = false
	apply_to_selected()

func _on_copy() -> void:
	_clipboard = get_config_from_ui()

func _on_paste() -> void:
	if _clipboard.empty():
		return
	_syncing = true
	for key in SLIDER_KEYS:
		if _clipboard.has(key):
			ui[key + "_slider"].value = _clipboard[key]
			ui[key + "_spin"].value = _clipboard[key]
	_set_mode_ui(max(MODES.find(_clipboard.get("mode", LEGACY_MODE)), 0))
	_set_relief_buttons(max(RELIEFS.find(_clipboard.get("relief", DEFAULTS["relief"])), 0))
	_set_dial(float(_clipboard.get("sun_angle", DEFAULTS["sun_angle"])), float(_clipboard.get("sun_strength", DEFAULTS["sun_strength"])))
	if _clipboard.has("shadow_color"):
		var sc = _clipboard["shadow_color"]
		if sc is String:
			sc = Color(sc)
		ui["color"].color = sc
	if _clipboard.get("enabled", false):
		ui["enable"].pressed = true
		ui["panel"].visible = true
	ui["link_sun"].pressed = _clipboard.get("link_sun", false)
	ui["lock_sun"].pressed = _clipboard.get("lock_sun", false)
	_update_link_enabled(ui["link_sun"].pressed)
	ui["ignore_transparency"].pressed = _clipboard.get("ignore_transparency", false)
	_syncing = false
	apply_to_selected()

func _on_enable_toggled(pressed) -> void:
	if _syncing:
		return
	ui["panel"].visible = pressed
	apply_to_selected(true)

func _on_slider(value, key) -> void:
	if _syncing:
		return
	_syncing = true
	ui[key + "_spin"].value = value
	_syncing = false
	apply_to_selected(false, [key])

func _on_spin(value, key) -> void:
	if _syncing:
		return
	_syncing = true
	ui[key + "_slider"].value = value
	_syncing = false
	apply_to_selected(false, [key])

func _on_color(_c) -> void:
	if _syncing:
		return
	apply_to_selected(false, ["shadow_color"])

func _on_ignore_transparency_toggled(_pressed) -> void:
	if not _syncing:
		apply_to_selected(false, ["ignore_transparency"])

func _on_link_toggled(pressed) -> void:
	# Link and Lock are mutually exclusive: linking releases the lock.
	if pressed and not _syncing and ui.has("lock_sun") and ui["lock_sun"].pressed:
		_syncing = true
		ui["lock_sun"].pressed = false
		_syncing = false
	# Linking: show the soft shadow's sun on the dial right away.
	if pressed and not _syncing and _monitored != null and is_instance_valid(_monitored) and _monitored.has_meta("node_id"):
		var ls = _linked_sun(str(_monitored.get_meta("node_id")))
		if ls != null:
			_set_dial(ls[0] if ls[0] != null else _world_from_spin(ui["angle_spin"].value), ls[1])
	_update_link_enabled(pressed)
	if not _syncing:
		apply_to_selected(false, ["link_sun", "lock_sun"])

func _on_lock_toggled(pressed) -> void:
	if _syncing:
		_update_link_enabled(ui["link_sun"].pressed)
		return
	_syncing = true
	# Lock and Link are mutually exclusive: locking releases the link.
	if pressed and ui["link_sun"].pressed:
		ui["link_sun"].pressed = false
	# Convert the current angle so the rendering doesn't jump on toggle:
	# lock   -> world angle becomes the equivalent LOCAL (texture) angle
	# unlock -> local angle becomes the equivalent WORLD angle
	var xf = _monitored_sun_xform()
	if xf != null:
		var deg = _world_from_spin(ui["angle_spin"].value)
		var v = Vector2(cos(deg2rad(deg)), sin(deg2rad(deg)))
		if pressed:
			# If we were linked, start from the live linked world angle.
			if _monitored != null and is_instance_valid(_monitored) and _monitored.has_meta("_overlay_config"):
				var ocfg = _monitored.get_meta("_overlay_config")
				if ocfg is Dictionary and ocfg.get("link_sun", false):
					var ls = _linked_sun(str(_monitored.get_meta("node_id")))
					if ls != null and ls[0] != null:
						v = Vector2(cos(deg2rad(ls[0])), sin(deg2rad(ls[0])))
			v = xf.affine_inverse().basis_xform(v)
		else:
			v = xf.basis_xform(v)
		if v.length_squared() > 0.0:
			var nd = fmod(rad2deg(atan2(v.y, v.x)) + 360.0, 360.0)
			_deactivate_snaps()
			_set_dial(round(nd), ui["strength_spin"].value / 100.0)
	_syncing = false
	_update_link_enabled(ui["link_sun"].pressed)
	apply_to_selected(false, ["lock_sun", "link_sun", "sun_angle", "sun_strength"])

func _monitored_sun_xform():
	# Global transform of the monitored object's sprite (same space as its
	# overlay), or null when nothing usable is selected.
	if _monitored == null or not is_instance_valid(_monitored):
		return null
	var sprite = get_sprite(_monitored)
	if sprite == null:
		return null
	return sprite.global_transform

func _update_link_enabled(linked) -> void:
	# The Link button is greyed out while the sun is locked to the texture.
	# While Global Illumination drives the overlays, the whole sun row is greyed.
	var gi = _global_sun != null
	if ui.has("link_sun") and ui.has("lock_sun"):
		ui["link_sun"].disabled = ui["lock_sun"].pressed or gi
		ui["lock_sun"].disabled = gi
	# Linked: the dial and spins stay live — editing them drives the soft
	# shadow's dial too (see _commit_sun). Global Illumination only drives the
	# angle: Distance stays the overlay's own (spin).
	var tip = "Driven by Global Illumination" if gi else ""
	if ui.has("angle_spin"):
		ui["angle_spin"].editable = not gi
		ui["angle_spin"].modulate = Color(1, 1, 1, 0.4) if gi else Color(1, 1, 1, 1.0)
		ui["angle_spin"].hint_tooltip = tip
	if ui.has("dial"):
		var dial_off = gi
		ui["dial"].mouse_filter = Control.MOUSE_FILTER_IGNORE if dial_off else Control.MOUSE_FILTER_STOP
		ui["dial"].modulate = Color(1, 1, 1, 0.4) if dial_off else Color(1, 1, 1, 1.0)
		ui["dial"].hint_tooltip = tip
	for k in SNAP_KEYS:
		if ui.has(k):
			ui[k].disabled = gi

# Global Illumination: impose `deg` (world sun angle) on every overlay, or
# null to give them back their own sun. The per-frame sync picks it up; the
# Sun row of the panel is greyed while it is on.
func set_global_sun(deg) -> void:
	var v = null if deg == null else float(deg)
	if v == _global_sun:
		return
	_global_sun = v
	if ui.has("link_sun"):
		_update_link_enabled(ui["link_sun"].pressed)
	# Re-push the sun once now (otherwise the per-frame sync would do it) and
	# restore the selected object's own angle in the UI when it comes back.
	if v == null and _monitored != null and is_instance_valid(_monitored) and _monitored.has_meta("_overlay_config"):
		var ocfg = _monitored.get_meta("_overlay_config")
		if ocfg is Dictionary and ui.has("dial"):
			_set_dial(round(float(ocfg.get("sun_angle", DEFAULTS["sun_angle"]))), float(ocfg.get("sun_strength", DEFAULTS["sun_strength"])))

func _linked_sun(node_id):
	# [world sun angle (deg) or null, strength 0..1] of the object's soft (drop)
	# shadow, or null if it has none. Angle is null when the shadow has no
	# direction (zero offset). Strength = dial distance (offset length over the
	# dial radius; projected shadows are fully directional).
	# Preferred: the soft shadow module's own answer — strength = its dial's
	# HANDLE POSITION, whatever the style (Offset / Projected) and Max Distance.
	var soft = _soft_module()
	if soft != null and soft.has_method("overlay_link_sun"):
		return soft.overlay_link_sun(node_id)
	if not global.ModMapData.has("DropShadow"):
		return null
	var dd = global.ModMapData["DropShadow"]
	if not dd.has(node_id) or not (dd[node_id] is Dictionary):
		return null
	var dsc = dd[node_id]
	var strength = 1.0
	if dsc.get("shadow_mode", "offset") != "projected":
		var lox = float(dsc.get("offset_x", 0.0))
		var loy = float(dsc.get("offset_y", 0.0))
		strength = clamp(sqrt(lox * lox + loy * loy) / SOFT_OFFSET_MAX, 0.0, 1.0)
	return [_linked_sun_angle(node_id), strength]

func _linked_sun_angle(node_id):
	# World sun angle (deg) of the object's soft (drop) shadow, or null if none.
	# Projected: sun is opposite the stored shadow direction. Offset: sun is
	# opposite the offset vector.
	if not global.ModMapData.has("DropShadow"):
		return null
	var d = global.ModMapData["DropShadow"]
	if not d.has(node_id):
		return null
	var sc = d[node_id]
	if not (sc is Dictionary):
		return null
	var sun
	if sc.get("shadow_mode", "offset") == "projected":
		sun = fmod(rad2deg(sc.get("proj_angle", 0.0)) + 180.0, 360.0)
	else:
		var ox = sc.get("offset_x", 0.0)
		var oy = sc.get("offset_y", 0.0)
		if abs(ox) < 0.0001 and abs(oy) < 0.0001:
			return null
		sun = rad2deg(atan2(-oy, -ox))
	if sun < 0.0:
		sun += 360.0
	return sun

#########################################################################################################
## CONFIG <-> UI
#########################################################################################################

func get_config_from_ui() -> Dictionary:
	return {
		"enabled": ui["enable"].pressed,
		"sun_angle": _world_from_spin(ui["angle_spin"].value),
		"sun_strength": ui["strength_spin"].value / 100.0,
		"mode": MODES[1 if _is_bevel_ui() else 0],
		"relief": RELIEFS[1 if ui["relief_btn_1"].pressed else 0],
		"coverage": ui["coverage_spin"].value,
		"diffusion": ui["diffusion_spin"].value,
		"curve": ui["curve_spin"].value,
		"opacity": ui["opacity_spin"].value,
		"shadow_color": ui["color"].color,
		"link_sun": ui["link_sun"].pressed,
		"lock_sun": ui["lock_sun"].pressed,
		"ignore_transparency": ui["ignore_transparency"].pressed
	}

func load_ui_from_object(obj) -> void:
	if obj == null or not obj.has_meta("node_id"):
		return
	var cfg = DEFAULTS.duplicate()
	var nid = str(obj.get_meta("node_id"))
	if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(nid):
		for k in global.ModMapData[DATA_KEY][nid].keys():
			cfg[k] = global.ModMapData[DATA_KEY][nid][k]
		if not global.ModMapData[DATA_KEY][nid].has("mode"):
			cfg["mode"] = LEGACY_MODE
	else:
		# Never had an overlay: brand new one -> bevel defaults.
		cfg["mode"] = DEFAULTS["mode"]
	_syncing = true
	ui["enable"].pressed = cfg.get("enabled", false)
	for key in SLIDER_KEYS:
		ui[key + "_slider"].value = cfg[key]
		ui[key + "_spin"].value = cfg[key]
	var sc = cfg.get("shadow_color", Color(0, 0, 0, 1))
	if sc is String:
		sc = Color(sc)
	ui["color"].color = sc
	ui["link_sun"].pressed = cfg.get("link_sun", false)
	ui["lock_sun"].pressed = cfg.get("lock_sun", false)
	_set_mode_ui(max(MODES.find(cfg.get("mode", LEGACY_MODE)), 0))
	_set_relief_buttons(max(RELIEFS.find(cfg.get("relief", DEFAULTS["relief"])), 0))
	_deactivate_snaps()
	var dial_angle = float(cfg.get("sun_angle", DEFAULTS["sun_angle"]))
	var dial_strength = float(cfg.get("sun_strength", DEFAULTS["sun_strength"]))
	if cfg.get("link_sun", false):
		var ls = _linked_sun(nid)
		if ls != null:
			if ls[0] != null:
				dial_angle = ls[0]
			dial_strength = ls[1]
	_set_dial(dial_angle, dial_strength)
	_update_link_enabled(ui["link_sun"].pressed)
	ui["ignore_transparency"].pressed = cfg.get("ignore_transparency", false)
	_syncing = false
	ui["panel"].visible = cfg.get("enabled", false)

#########################################################################################################
## APPLY / SAVE / SELECTION
#########################################################################################################

#########################################################################################################
## UNDO/REDO — TRANSACTIONS DE RÉGLAGES (overlay objets)
#########################################################################################################

func _history_affected() -> Array:
	var out = []
	for node in global.Editor.Tools["SelectTool"].Selected:
		if is_obj(node) and node.has_meta("node_id") and not out.has(node):
			out.append(node)
	return out

func _history_snapshot(nodes: Array) -> Dictionary:
	var snap = {}
	for node in nodes:
		if not is_instance_valid(node) or not node.has_meta("node_id"):
			continue
		var nid = str(node.get_meta("node_id"))
		var cfg
		if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(nid):
			cfg = global.ModMapData[DATA_KEY][nid].duplicate(true)
		else:
			cfg = DEFAULTS.duplicate(true)
		if cfg.has("shadow_color") and cfg["shadow_color"] is Color:
			cfg["shadow_color"] = cfg["shadow_color"].to_html(true)
		snap[nid] = cfg
	return snap

func _history_touch(label: String = "") -> void:
	if shadow_history == null:
		return
	if _history_suspend or _syncing:
		return
	if not _history_txn_active:
		_history_txn_before = _history_snapshot(_history_affected())
		_history_txn_active = true
		_history_txn_label = label
	if _history_flush_timer != null:
		_history_flush_timer.start()

func _history_flush() -> void:
	if not _history_txn_active:
		return
	_history_txn_active = false
	if _history_flush_timer != null:
		_history_flush_timer.stop()
	var before = _history_txn_before
	_history_txn_before = {}
	if before.empty():
		return
	var after = {}
	var changed = false
	for nid in before.keys():
		var cfg
		if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(nid):
			cfg = global.ModMapData[DATA_KEY][nid].duplicate(true)
		else:
			cfg = before[nid].duplicate(true)
		if cfg.has("shadow_color") and cfg["shadow_color"] is Color:
			cfg["shadow_color"] = cfg["shadow_color"].to_html(true)
		after[nid] = cfg
		if JSON.print(before[nid]) != JSON.print(cfg):
			changed = true
	if changed and shadow_history != null:
		shadow_history.record(self, "history_apply", before, after, _history_txn_label)

# Restaure un snapshot {node_id: cfg} (undo ET redo).
func history_apply(payload) -> void:
	if not (payload is Dictionary):
		return
	_history_suspend = true
	var refresh = false
	for nid in payload.keys():
		var cfg = payload[nid].duplicate(true)
		if cfg.has("shadow_color") and cfg["shadow_color"] is String:
			cfg["shadow_color"] = Color(cfg["shadow_color"])
		var node = _all_known_ids.get(nid)
		if node != null and is_instance_valid(node):
			remove_shadow(node)
			if cfg.get("enabled", false):
				create_shadow(node, cfg)
			save_data(node, cfg)
			if node == _monitored:
				refresh = true
		else:
			if not global.ModMapData.has(DATA_KEY):
				global.ModMapData[DATA_KEY] = {}
			global.ModMapData[DATA_KEY][nid] = payload[nid].duplicate(true)
	if refresh and _monitored != null and is_instance_valid(_monitored):
		load_ui_from_object(_monitored)
	_history_suspend = false
	_notify_soft_link_ui()


func apply_to_selected(force_all: bool = false, changed_keys: Array = []) -> void:
	_history_touch("overlay_obj" if changed_keys.empty() else str(changed_keys[0]))
	var ui_cfg = get_config_from_ui()
	for node in global.Editor.Tools["SelectTool"].Selected:
		if not is_obj(node) or not node.has_meta("node_id"):
			continue
		var nid = str(node.get_meta("node_id"))
		var cfg: Dictionary
		if node == _monitored:
			# The primary selected object always gets the full UI config.
			cfg = ui_cfg
		elif force_all:
			# Enable toggle: keep the node's own settings, only override "enabled".
			cfg = _saved_or_default_cfg(nid)
			cfg["enabled"] = ui_cfg["enabled"]
		elif changed_keys.size() > 0:
			# Per-parameter edit: only touch nodes that already have an overlay,
			# and merge only the changed keys into their own config.
			cfg = _saved_or_default_cfg(nid)
			if not cfg.get("enabled", false):
				continue
			for key in changed_keys:
				if ui_cfg.has(key):
					cfg[key] = ui_cfg[key]
		else:
			# Fallback (reset all / paste): full UI config.
			cfg = ui_cfg
		if cfg["enabled"]:
			create_shadow(node, cfg)
		else:
			remove_shadow(node)
		save_data(node, cfg)
	_notify_soft_link_ui()

func _saved_or_default_cfg(nid: String) -> Dictionary:
	var cfg: Dictionary
	if global.ModMapData.has(DATA_KEY) and global.ModMapData[DATA_KEY].has(nid):
		cfg = global.ModMapData[DATA_KEY][nid].duplicate(true)
		if not cfg.has("mode"):
			cfg["mode"] = LEGACY_MODE
	else:
		cfg = DEFAULTS.duplicate(true)
	if cfg.has("shadow_color") and cfg["shadow_color"] is String:
		cfg["shadow_color"] = Color(cfg["shadow_color"])
	return cfg

func save_data(obj, cfg: Dictionary) -> void:
	if not obj.has_meta("node_id"):
		return
	var nid = str(obj.get_meta("node_id"))
	if not global.ModMapData.has(DATA_KEY):
		global.ModMapData[DATA_KEY] = {}
	var sc = cfg.duplicate()
	if sc.has("shadow_color") and sc["shadow_color"] is Color:
		sc["shadow_color"] = sc["shadow_color"].to_html(true)
	global.ModMapData[DATA_KEY][nid] = sc

func on_selection_changed() -> void:
	_monitored = null
	var sel = global.Editor.Tools["SelectTool"].Selected
	if sel.size() > 0 and is_obj(sel[0]):
		_reparent_ui_to_node(sel[0])
		_monitored = sel[0]
		load_ui_from_object(sel[0])
		_notify_soft_link_ui()
		return
	var c = ui.get("container")
	if c != null and c.get_parent() != null:
		c.get_parent().remove_child(c)

func _position_container_above_cmt(vbox, container) -> void:
	# Place the Overlay Shadow section right ABOVE the "Colour and Modify
	# Things" block in the Select Tool options. CMT has no named container: it
	# inserts loose rows at the index of DD's own COLOR/STYLE label, and the
	# TOPMOST of those rows is the HBox whose first child is the "Tint Color"
	# Label — so that row is our anchor. (The Soft Shadow section anchors
	# itself on THIS container in turn, so the final order is Soft Shadow >
	# Overlay Shadow > CMT.) When CMT isn't installed (or hasn't built its UI
	# yet), do nothing; this runs on every selection, so the position heals as
	# soon as the row exists.
	if vbox == null or container == null or container.get_parent() != vbox:
		return
	var target_idx = -1
	for child in vbox.get_children():
		if child is HBoxContainer and child.get_child_count() > 0:
			var first = child.get_child(0)
			if first is Label and first.text == "Tint Color":
				target_idx = child.get_index()
				break
	if target_idx < 0:
		return
	# move_child semantics: moving DOWN shifts the anchor up by one after the
	# removal, so the "just above the anchor" slot differs by direction.
	var cur = container.get_index()
	var want = target_idx if cur > target_idx else target_idx - 1
	if cur == want or want < 0:
		return
	vbox.move_child(container, want)

func _reparent_ui_to_node(_node) -> void:
	var c = ui.get("container")
	var target = ui.get("_obj_parent")
	if c == null or target == null:
		return
	if c.get_parent() == target:
		_position_container_above_cmt(target, c)
		return
	if c.get_parent() != null:
		c.get_parent().remove_child(c)
	target.add_child(c)
	_position_container_above_cmt(target, c)

func apply_saved_shadows_to_map() -> void:
	_seed_known_ids()
	if not global.ModMapData.has(DATA_KEY):
		return
	for nid in global.ModMapData[DATA_KEY].keys():
		if int(nid) < 0:
			continue
		var iid = int(nid)
		if global.World.HasNodeID(iid):
			var node = global.World.GetNodeByID(iid)
			if is_obj(node):
				var cfg = global.ModMapData[DATA_KEY][nid]
				if cfg.get("enabled", false):
					remove_shadow(node)
					create_shadow(node, cfg)
