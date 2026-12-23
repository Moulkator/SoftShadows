#########################################################################################################
##
## SIMPLE FADE — how far a Simple wall or path shadow goes, and where its fade starts ("Softer Simple shadows")
##
#########################################################################################################
# Only with Blur Control on "Blur" (slider_style 1): Spread + Softness give the sizes themselves.
#
# Up to v1.7.7, the shadow was full up to the narrowest part of the wall, then faded over the length
# of the blur. The widest parts (merlons, posts) of a wide wall hid all of it: the wider the wall,
# the smaller its shadow.
#
# Now the blur is counted from the widest part, and the fade starts deep under the wall: close to a
# Realistic shadow.
#
# Off on maps made up to v1.7.7, which keep their look.
# ModMapData: DropShadowSimpleFade {"enabled": bool}

var global
var core = null

const KEY = "DropShadowSimpleFade"
const SMALL_BLUR_PX = 10.0       # below: less and less past the narrowest part, down to no shadow at all

var enabled = true


# Before the modules start, after shadow_opacity.prepare().
func prepare() -> void:
	var saved = global.ModMapData.get(KEY)
	if saved is Dictionary:
		enabled = bool(saved.get("enabled", true))
	else:
		enabled = not core.shadow_opacity.former_defaults
		_save()


func set_enabled(is_enabled: bool) -> void:
	if is_enabled == enabled:
		return
	enabled = is_enabled
	_save()
	core.shadow_opacity.redraw_shadows("refresh_simple_shadows")


func _save() -> void:
	global.ModMapData[KEY] = {"enabled": enabled}


# band: where the texture is not empty, as parts of its height: the widest part (from, to) then the
# narrowest one (from, to). width and blur in pixels.
# Returns how far the shadow is full from its middle, the length of its fade, how far its middle is
# from the one of the line (in pixels), and what to multiply its opacity by.
func sizes(band: Array, width: float, blur: float) -> Array:
	if not enabled:
		return [max((band[3] - band[2]) * 0.5 * width, 0.0), blur, ((band[2] + band[3]) * 0.5 - 0.5) * width, 1.0]
	var middle = (band[0] + band[1]) * 0.5
	var widest = (band[1] - band[0]) * 0.5 * width
	var narrowest = max(min(band[3] - middle, middle - band[2]), 0.0) * width
	var end = narrowest + (widest - narrowest) * min(blur / SMALL_BLUR_PX, 1.0) + blur
	var full = narrowest - max(blur - (widest - narrowest), 0.0)
	var strength = 1.0
	if full < 0.0:
		# A thin line: its fade would start past its middle. The whole shadow is lighter instead.
		strength = 1.0 - smoothstep(full, end, 0.0)
		full = 0.0
	return [full, end - full, (middle - 0.5) * width, strength]
