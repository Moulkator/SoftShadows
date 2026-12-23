#########################################################################################################
##
## SHADOW OPACITY — one scale for every type of shadow, and one opacity for the whole map
##
#########################################################################################################
# The opacity of a shadow is how much it darkens what lies under it, where it is full.
# It means the same for every type: 0.6 looks the same on an object, a wall or a path,
# so shadows with the same opacity can merge into one.
#
# Up to v1.7.7, object shadows were drawn darker than their value, by a factor that grew
# with their blur (x1 to x1.8, see former_object_factor). When a map made before opens,
# that factor is put into the values of its object shadows, once: each of them keeps the
# exact same look, only the number shown changes. New shadows on that map also keep the
# former defaults, so that they match the ones already there.
#
# "Same opacity for all shadows" (Soft Shadows tool): every object, wall and path shadow
# is drawn with one opacity. Its own one is kept, and comes back when this is turned off.
#
# ModMapData:
#   DropShadowOpacityScale  {"scale": 2, "former_defaults": bool}
#   DropShadowSameOpacity   {"enabled": bool, "value": float}
# user://softshadows_presets.json: "_opacity_scale" beside the types.

var global
var core = null
var logging_level = 0

const SCALE = 2
const SCALE_KEY = "DropShadowOpacityScale"
const SAME_KEY = "DropShadowSameOpacity"
const DEFAULT_OPACITY = 0.6      # new object, wall and path shadows
const DEFAULT_SIMPLE_BLUR = 0.35 # new Simple wall and path shadows: the same as Realistic
const SAME_MIN = 0.05
const SAME_MAX = 1.0
const SAME_TOOLTIP = "Every object, wall and path shadow of this map has the same opacity: see the Soft Shadows tool (Effects)."

const PRESETS_PATH = "user://softshadows_presets.json"
const PRESETS_COPY = "user://softshadows_presets_before_1.8.0.json"
const PRESETS_SCALE_KEY = "_opacity_scale"

# Defaults up to v1.7.7. "blur_style": opacity in Simple mode when Blur Control is "Blur".
# The opacity of objects is on the former scale.
const FORMER = {
	"objects": {"opacity": 0.5},
	"walls": {"opacity": 0.6, "opacity_realistic": 0.65, "blur_style": 0.4, "simple_blur": 0.4},
	"paths": {"opacity": 0.6, "opacity_realistic": 0.65, "blur_style": 0.4, "simple_blur": 0.4}
}

var former_defaults = false      # a map made up to v1.7.7: its defaults stay the former ones
var same_enabled = false
var same_value = DEFAULT_OPACITY
var _to_convert = false          # its values are still on the former scale

const ENABLE_LOGGING = true
func outputlog(msg, level=0):
	if ENABLE_LOGGING and level <= logging_level:
		printraw("(%d) <ShadowOpacity>: " % OS.get_ticks_msec())
		print(msg)

#########################################################################################################
## MAP START
#########################################################################################################

# Before the modules start, as they read their defaults while starting. The map data is
# there, but not its nodes: convert_map() comes later.
func prepare() -> void:
	var mark = global.ModMapData.get(SCALE_KEY)
	if mark is Dictionary and int(mark.get("scale", 1)) >= SCALE:
		former_defaults = bool(mark.get("former_defaults", false))
	else:
		# Without any shadow yet, a map has no look to keep.
		var shadows = global.ModMapData.get("DropShadow")
		former_defaults = shadows is Dictionary and shadows.size() > 0
		_to_convert = true
	var same = global.ModMapData.get(SAME_KEY)
	if same is Dictionary:
		same_enabled = bool(same.get("enabled", false))
		same_value = clamp(float(same.get("value", DEFAULT_OPACITY)), SAME_MIN, SAME_MAX)
	_convert_presets_file()


# The defaults of a module, for this map. Before module.initialise().
func set_defaults(module, type_name: String) -> void:
	var values = {"opacity": DEFAULT_OPACITY, "opacity_realistic": DEFAULT_OPACITY, "blur_style": DEFAULT_OPACITY, "simple_blur": DEFAULT_SIMPLE_BLUR}
	if former_defaults:
		values = FORMER[type_name].duplicate()
		if type_name == "objects":
			values["opacity"] *= former_object_factor(module.FACTORY_DEFAULTS)
	for config in [module.FACTORY_DEFAULTS, module.DEFAULT_SHADOW_CONFIG]:
		for key in ["opacity", "opacity_realistic", "simple_blur"]:
			if config.has(key):
				config[key] = values[key]
	if type_name == "objects":
		module._place_opacity = values["opacity"]
	else:
		module.BLUR_STYLE_DEFAULT_OPACITY = values["blur_style"]

#########################################################################################################
## MAPS MADE UP TO v1.7.7
#########################################################################################################

# How much darker than its value an object shadow was drawn up to v1.7.7.
static func former_object_factor(cfg: Dictionary) -> float:
	var size = float(cfg.get("blur", 0.1)) if int(cfg.get("slider_style", 1)) == 1 else float(cfg.get("softness", 0.2))
	return clamp(pow(max(size * 0.75 * 160.0, 2.0) / 2.0, 0.2), 1.0, 1.8)


# Once the nodes of the map are there, and before any shadow is made.
func convert_map() -> void:
	if not _to_convert:
		return
	_to_convert = false
	var data = global.ModMapData
	# Everything is worked out before anything is written: all or nothing.
	var found = []      # [dictionary, its opacity on the new scale]
	var shadows = data.get("DropShadow")
	if shadows is Dictionary:
		for id in shadows.keys():
			# Walls and paths are in there too.
			if _is_object(id):
				_look(found, shadows[id], 0.15)   # 0.15: what a missing value was drawn with
	_look_tool(found, data.get("DropShadowDefaults"))
	var backups = data.get("ShadowPresetsBackup")
	var objects = backups.get("objects") if backups is Dictionary else null
	if objects is Dictionary:
		for id in objects.keys():
			if id == "__tool" and objects[id] is Dictionary:
				_look_tool(found, objects[id])
				_look_tool(found, objects[id].get("place_preset"))
			else:
				_look(found, objects[id], 0.15)
	_look_tool(found, data.get("DropShadowPlacePreset"))
	for item in found:
		item[0]["opacity"] = item[1]
	data[SCALE_KEY] = {"scale": SCALE, "former_defaults": former_defaults}
	outputlog("map made before v1.8.0: %d object opacities put on the common scale, former defaults: %s" % [found.size(), former_defaults], 0)


func _look(found: Array, cfg, missing = null) -> void:
	if cfg is Dictionary and (cfg.has("opacity") or missing != null):
		found.append([cfg, float(cfg.get("opacity", missing)) * former_object_factor(cfg)])


# Settings of the object tools: the style of their size sliders is the one of the map.
func _look_tool(found: Array, cfg) -> void:
	if not (cfg is Dictionary) or not cfg.has("opacity"):
		return
	var size = {"slider_style": int(global.ModMapData.get("DropShadowSliderStyle", 0)),
		"blur": cfg.get("blur", 0.2), "softness": cfg.get("softness", 0.2)}
	found.append([cfg, float(cfg["opacity"]) * former_object_factor(size)])


func _is_object(id) -> bool:
	var number = int(id)
	if number < 0 or not global.World.HasNodeID(number):
		return false
	var node = global.World.GetNodeByID(number)
	return node != null and is_instance_valid(node) and node.get_parent() != null and node.get_parent().name == "Objects"


# The presets are shared by all the maps: converted once, whatever map opens first. They are
# rounded like the sliders, or a preset would always look changed.
func _convert_presets_file() -> void:
	var file = File.new()
	if not file.file_exists(PRESETS_PATH) or file.open(PRESETS_PATH, File.READ) != OK:
		return
	var parsed = JSON.parse(file.get_as_text())
	file.close()
	if parsed.error != OK or not (parsed.result is Dictionary):
		return
	var all = parsed.result
	if int(all.get(PRESETS_SCALE_KEY, 1)) >= SCALE:
		return
	if Directory.new().copy(PRESETS_PATH, PRESETS_COPY) != OK:
		outputlog("presets not converted: no copy could be made", 0)
		return
	var objects = all.get("objects")
	if objects is Dictionary:
		for name in objects.keys():
			var cfg = objects[name]
			if cfg is Dictionary and cfg.has("opacity"):
				cfg["opacity"] = stepify(float(cfg["opacity"]) * former_object_factor(cfg), 0.01)
	all[PRESETS_SCALE_KEY] = SCALE
	if file.open(PRESETS_PATH, File.WRITE) != OK:
		return
	file.store_string(JSON.print(all, "\t"))
	file.close()
	outputlog("object presets put on the common opacity scale", 0)

#########################################################################################################
## SAME OPACITY FOR ALL SHADOWS
#########################################################################################################

# The opacity to draw an object, wall or path shadow with.
func shown(own):
	return same_value if same_enabled else own


# "Everything was already so": nothing to redraw.
func set_same(enabled: bool, value: float) -> void:
	value = clamp(value, SAME_MIN, SAME_MAX)
	var redraw = enabled != same_enabled or (enabled and value != same_value)
	same_enabled = enabled
	same_value = value
	global.ModMapData[SAME_KEY] = {"enabled": enabled, "value": value}
	if redraw:
		redraw_shadows()


func redraw_shadows(method: String = "refresh_shown_opacity") -> void:
	for name in ["dropshadow_paths", "dropshadow_walls", "dropshadow_objects"]:
		var module = core.get(name)
		if module != null and module.has_method(method):
			module.call(method)
	# Some shadows were made again: they must stay hidden if the floatbar button hides them.
	if core.shadow_toggle != null:
		core.shadow_toggle.refresh_after_level_change()
	if core.shadow_merge != null:
		core.shadow_merge.look_at_all()


# Meanwhile the opacity sliders of objects, walls and paths do nothing: greyed.
func update_sliders() -> void:
	var sliders = []
	for place in [["dropshadow_objects", "ui_config"], ["dropshadow_walls", "ui_config"], ["dropshadow_walls", "wt_ui"], ["dropshadow_paths", "ui_config"], ["dropshadow_paths", "pt_ui"]]:
		var module = core.get(place[0])
		if module != null:
			sliders.append(module.get(place[1]).get("opacity_slider"))
	if core.dropshadow_objects != null:
		for pair in core.dropshadow_objects._place_ctrls["opacity"]:
			sliders.append(pair[0])
	for slider in sliders:
		if slider != null and is_instance_valid(slider):
			update_row(slider.get_parent())


# One row: a label, a slider, a number and maybe a reset button.
func update_row(row) -> void:
	grey_row(row, same_enabled, SAME_TOOLTIP if same_enabled else "")


static func grey_row(row, grey: bool, tooltip: String = "") -> void:
	row.modulate.a = 0.4 if grey else 1.0
	row.hint_tooltip = tooltip
	for control in row.get_children():
		if control is BaseButton:
			control.disabled = grey
		elif control is Range:
			control.editable = not grey
			var target = control
			if control is SpinBox:
				target = control.get_line_edit()
				# The look of a read-only text has wider margins: "0.82" was cut to "0.8".
				target.add_stylebox_override("read_only", target.get_stylebox("normal"))
			target.hint_tooltip = tooltip
