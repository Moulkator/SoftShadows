extends Node
# Makes the overlapping shadows of Soft Shadows look like one shadow, on any layer:
# the shadows of objects, walls and Paths, all together.
#
# How it works
# - The shadows that overlap others are drawn again in small pictures, side by
#   side in big off-screen images (picture_pages.gd):
#     objects: with the Soft Shadows shader itself. Objects that look the same share
#       their pictures. One for the blurred shadow, one for the hole under the object
#       and, if the shadow stops at walls, one for what the walls let through.
#     walls and Paths in Realistic mode: in the same way, the blurred shadow only.
#     walls and Paths in Simple mode: Soft Shadows gives meshes, which add up where the
#       line turns or crosses itself. So the shadow is made again as one hard shape,
#       then blurred by as much (strip_shape.gd), in tiles along the line
#       (strip_tiles.gd).
#     Paths in Realistic mode without blur: Soft Shadows gives a copy of the Path in one
#       colour, darker where it overlaps itself. It is drawn again in tiles too, where
#       the union of what overlaps is kept (copy_shape.gd).
# - A merged shadow is drawn by a canvas item of its own, below the node of Soft Shadows,
#   whose own drawing is emptied. So nothing that Soft Shadows or another mod does with
#   that node (setting its material again, for example) brings the darker shadow back.
# - At each pixel, a shadow reads the pictures of the shadows drawn ABOVE it and
#   only draws what is missing (shaders/merge/merged.shader):
#       alpha = 1 - (1 - union of all) / (1 - union of those above)
#   Those above do the rest, so together they give exactly the union.
# - To find them, the map is divided in cells. Each cell has the list of the shadows
#   that touch it, top one first.
# - What lies between or above the shadows does not matter: an object between
#   two shadows receives the upper one, and the grid is never involved.
# - Everything is computed in map coordinates: the camera, the zoom, the lights
#   and the export change nothing.
# - Shadows alone in their cells keep the normal Soft Shadows rendering, except the
#   Simple ones of lines that turn.
# - The map reads the pages, which must be drawn first. Godot draws the views in the
#   order in which they came, but only up to 16 of them (see _check_views). With more,
#   a shadow whose pictures were just drawn keeps the normal rendering for 2 frames:
#   then they are surely there, whatever the order was.
#
# The union looks like the shadow of one single object, and is never darker than
# the darkest shadow in it. Two blurred edges join differently when they face
# each other (objects side by side: they add up, no pale line), when they cross,
# or when they run along each other (the stronger one counts, no dark rim). That
# is why the shader also looks at the direction in which each shadow gets darker.
# Where a line ends, its shadow is cut straight: next to that place, the direction is only
# read across the line, and the closer to the end, the more the darkest shadow counts, so
# that the end does not show in the shadow of another line (Entry.cuts, ov_end in the shader).
# If that other shadow goes on past the end, the two also blend over a short distance: before
# the end if the line that stops is drawn below, past it if it is drawn above. Which one goes on
# past each end is found once per end, in the image of the peaks (_draw_ends, ends.shader).

const LOG := "<ShadowMerge>: "
const SS_OBJECT_NODES := "drop_shadow_obj_nodes"
const SS_LINE_NODES := "drop_shadow_nodes"       # walls and Paths
const SS_WALL_ID := "_ba_wall_id"
const SS_BAKED := "_drop_shadow_baked"
const SS_MATERIAL := "_drop_shadow_shader_mat"
const SS_CUTS := "ss_cuts"                       # on the image that cuts the ends of a line
const PROBE := "SoftShadowsMergeProbe"

const PEAKS := Vector2(64, 256)    # one pixel per shadow: its darkest alpha
const ROW := 9                     # pixels per shadow in the "rows" image
const LISTS_WIDTH := 256           # width of the "lists" image
const CELL := 128.0                # size of a map cell, as in merged.shader
const CELLS := 512                 # cells per side in the "cells" image
const ADOPT_PER_FRAME := 100
const ADOPT_LINES_USEC := 12000    # time per frame to read new walls and Paths
const CHECK_SELECTED := 30
const CHECK_OTHERS := 15
const PATIENCE := 60               # frames an old shadow may stay until the new one shows
const NEAR_END := 65536            # added to the id of a shadow in the cells near its cut ends
const END_REACH := 1.6             # how far they count, in blur radii, as in merged.shader
const END_SPOT := [Vector2(0, 0), Vector2(2, 0), Vector2(2, 1), Vector2(0, 1)]   # its two pixels
# Godot keeps the order of its views up to 16 of them. One less, in case a view is added
# after this mod looked at them.
const ORDERED_VIEWS := 15
const SETTLE_FRAMES := 2           # past that, frames after which a drawing is surely there
const SHARED_END := "// ======== END OF THE PART SHARED WITH peak.shader AND ends.shader ========"
# The last line of the shaders of the copy of a Path (Soft Shadows) and of its rounded ends
# (Round Path Ends), and what it becomes in a copy recipe.
const COPY_LINES := {
	"COLOR = vec4(shadow_color.rgb, a * shadow_strength);": "COLOR = vec4(1.0 - ov_channel.rgb * a, 1.0);",
	"COLOR = vec4(silhouette_color.rgb, s_a * silhouette_color.a);": "COLOR = vec4(1.0 - ov_channel.rgb * s_a, 1.0);"}


class Shadow:
	var id := 0
	var host = null                # the object, wall or Path that casts it
	var node = null                # its Soft Shadows node, the first one if there are several
	var probe = null
	var layer = null               # container of its host in the level
	var slot = null                # child of that container that holds the shadow
	var level := 0                 # number of its level
	var z := 0
	var key := 0                   # its place in the draw order when last looked at
	var shown := false
	var map := Transform2D()       # node -> map
	var opacity := 1.0             # modulate of the node and of what holds it
	var rect := Rect2()            # the shadow's box, in node coordinates
	var blur := 0.0                # blur radius, in node coordinates
	var step := 1.0                # step used to measure the direction
	var cells := {}                # map cells it touches: 1, or 2 near an end that is cut straight
	var cuts := []                 # these ends: [middle, way out of the line, half width]
	var cuts_at := 0               # their place in the "lists" image
	var cuts_room := 0
	var cuts_written := 0          # how many of them are there
	var shared := 0                # how many of them other shadows touch too
	var ready := false             # its pictures are up to date
	var settles := 0               # frame from which they can be shown
	var item: RID                  # canvas item that draws it the merged way
	var material = null            # material of that item, once needed
	var merged := false            # is that item in use (and its nodes empty)
	var nodes := []                # its Soft Shadows nodes
	var node_ids := []
	var drawing := []              # nodes whose "draw" signal is followed
	var patience := PATIENCE
	# Drawn with a sprite
	var recipe = null
	var source = null              # Soft Shadows material the pictures are made with
	var asset = null               # sprite whose texture casts the shadow
	var shape_key := []            # what its pictures show
	var cut_key := []
	var walls_key := []
	var other := []                # the rest of what changes its look
	var shape = null               # its pictures, once needed
	var cut = null
	var walls = null
	# Drawn with meshes, or with a copy of the Path
	var looks := []                # what changes its look
	var redrawn := false           # one of its nodes drew itself again
	var strip = null               # its tiles (strip_tiles.gd)


# How the pictures of a kind of shadow are drawn: the Soft Shadows shader, changed in
# memory, and which of its settings change which picture.
class Recipe:
	var shader: Shader = null
	var shape := []
	var cut := []
	var walls := []
	var other := []
	var blur := ""
	var grow := ""
	var center := ""
	var has_cut := false
	var all := []                  # all the settings, for the copies of Paths


class Cell:
	var members := {}              # ids of the shadows that touch it
	var sorted := []               # the same, top one first, if there are several
	var start := 0                 # place of that list in the "lists" image
	var room := 0


var Global = null
var object_shader: Shader = null   # the one of the object shadows (Core.gd sets it)

var _merge := true
var _failed := false
var _drawn := false                # a frame was drawn since the last _process()
var _main: Viewport = null
var _probe_script = null
var _shape_script = null
var _copy_script = null
var _tiles_script = null

var _pages = null                  # picture_pages.gd
var _object_recipe = null
var _line_recipes := {}            # Soft Shadows shader -> Recipe, or null
var _copy_recipes := {}            # the same, for the copies of Paths
var _merged_shader: Shader = null
var _peak_shader: Shader = null
var _peak_material: ShaderMaterial = null
var _ends_shader: Shader = null
var _ends_material: ShaderMaterial = null
var strip_add := []                # materials of strip.shader: for each use, one per channel
var strip_sub := []
var soften_add: Shader = null      # from the bench to the pages
var soften_sub: Shader = null
var fill_add := []                 # materials of fill.shader, one per channel

var _pictures := {}                # key -> Picture
var _peaks: Viewport = null
var _ends_item: RID                # draws the pixels of the ends, to the right of the peaks
var _ends_moved := false           # their places changed: that item must be made again
var _ends_left := 0                # frames in which they must still be drawn
var _rows_image: Image = null
var _rows_texture: ImageTexture = null
var _lists_image: Image = null
var _lists_texture: ImageTexture = null
var _lists_end := 0
var _lists_free := {}              # size -> starts of the free places
var _cells_image: Image = null
var _cells_texture: ImageTexture = null
var _rows_changed := false
var _lists_changed := [0, -1]      # first and last changed line
var _cells_changed := [0, -1]

var _items := {}                   # id -> Shadow
var _ids := {}                     # instance id of the sprite, wall or Path -> id
var _free_ids := []
var _next_id := 0
var _cells := {}                   # number -> Cell
var _levels := {}                  # instance id of the level -> its number

var _new := []                     # WeakRefs of object shadows to look at
var _new_lines := {}               # instance id -> WeakRef of walls and Paths to look at
var _redrawn := {}                 # ids of shadows whose nodes drew themselves again
var _moved := {}                   # id -> true if its place must be looked at again anyway
var _changed := {}                 # ids whose pictures or neighbourhood changed
var _dirty_cells := {}             # cells whose list must be written again
var _live := {}                    # ids of shadows whose texture is being redrawn
var _peaks_left := {}              # ids whose peak must be drawn
var _look_at_all := false
var _cursor := 0
var _selected_cursor := 0
var _full_warned := false
var _views_added := false          # a view was added: put them in order again
var _in_order := true              # Godot draws the views in the order given
var _mixed_warned := false
var _frame := 0


func _ready() -> void:
	if OS.get_current_video_driver() != OS.VIDEO_DRIVER_GLES3:
		print(LOG + "needs GLES3, disabled")
		_failed = true


func _exit_tree() -> void:
	_teardown()


func set_merge(on: bool) -> void:
	_merge = on
	if not on:
		_teardown()
	_wake()


# After a change of many shadows at once: they are normally looked at in turn, and would
# change one after the other.
func look_at_all() -> void:
	_look_at_all = true
	_wake()


# Dungeondraft only redraws when something changes: ask for one redraw.
func _wake() -> void:
	if Global.World != null and is_instance_valid(Global.World):
		Global.World.update()


func _process(_delta) -> void:
	if _failed or not _merge:
		return
	if _object_recipe == null:
		_try_setup()
		return
	# Nothing is redrawn while the map is still: look for changes from here, and
	# ask for a frame when there is something to update.
	if not _drawn:
		_check_others()
	_drawn = false
	if _pages.busy() or _ends_left + _new.size() + _new_lines.size() + _moved.size() + _changed.size() + _dirty_cells.size() + _live.size() > 0:
		_wake()


#########################################################################
## Setup / cleanup
#########################################################################

func _try_setup() -> void:
	if object_shader != null and Global.World != null and is_instance_valid(Global.World):
		_setup(object_shader.code)


func _setup(code: String) -> void:
	# The Soft Shadows shader itself, in memory, but it writes one of the three
	# pictures into one colour channel of a page.
	# It always reads the full size of an image: Dungeondraft 1.3 shows smaller copies of its
	# images (mipmaps) while the view is zoomed out, and a picture must not depend on that.
	_object_recipe = _new_recipe(code, {
		"shader_type canvas_item;": "shader_type canvas_item;\nrender_mode unshaded, blend_premul_alpha;\nuniform vec4 ov_channel : hint_color;\nuniform int ov_part = 0;",
		"float cut_mul = 1.0;": "float cut_mul = 1.0;\nfloat ov_cut = 0.0;",
		"if (er_a >= 0.999) discard;": "",
		"cut_mul = 1.0 - clamp(er_a, 0.0, 1.0);": "ov_cut = clamp(er_a, 0.0, 1.0);",
		"return texture(tex, p).a;": "return textureLod(tex, p, 0.0).a;",
		"return texture(tex, w).a;": "return textureLod(tex, w, 0.0).a;",
		"COLOR = vec4(shadow_color.rgb, alpha);": "COLOR = vec4(ov_channel.rgb * (ov_part == 0 ? alpha : (ov_part == 1 ? ov_cut : 1.0)), 0.0);"})
	var merged := _read("shaders/merge/merged.shader")
	var peak := _read("shaders/merge/peak.shader")
	var ends := _read("shaders/merge/ends.shader")
	var strip := _read("shaders/merge/strip.shader")
	var soften := _read("shaders/merge/soften.shader")
	var fill := _read("shaders/merge/fill.shader")
	if _object_recipe == null or merged.find(SHARED_END) < 0 or peak == "" or ends == "" or strip == "" or soften == "" or fill == "":
		print(LOG + "disabled, a shader is missing")
		_object_recipe = null
		_failed = true
		return
	_object_recipe.blur = "blur_radius"
	_object_recipe.grow = "vertex_scale_xy"
	_object_recipe.center = "quad_center_px"
	_object_recipe.has_cut = true
	_merged_shader = _new_shader(merged)
	var shared := merged.left(merged.find(SHARED_END))
	_peak_shader = _new_shader(shared + peak)
	_peak_material = ShaderMaterial.new()
	_peak_material.shader = _peak_shader
	_ends_shader = _new_shader(shared + ends)
	_ends_material = ShaderMaterial.new()
	_ends_material.shader = _ends_shader
	_probe_script = ResourceLoader.load(Global.Root + "lib/merge/probe.gd", "GDScript", true)
	_shape_script = ResourceLoader.load(Global.Root + "lib/merge/strip_shape.gd", "GDScript", true)
	_copy_script = ResourceLoader.load(Global.Root + "lib/merge/copy_shape.gd", "GDScript", true)
	_tiles_script = ResourceLoader.load(Global.Root + "lib/merge/strip_tiles.gd", "GDScript", true)

	# Children of the editor view, in this order: Godot draws the bench, the pages, the
	# peaks, then the map, in the same frame (see _check_views).
	_main = Global.World.get_viewport()
	_pages = ResourceLoader.load(Global.Root + "lib/merge/picture_pages.gd", "GDScript", true).new()
	_pages.setup(_main, _new_shader(_read("shaders/merge/clear.shader")))
	var add := _new_shader(strip.replace("BLEND;", "blend_add;"))
	var sub := _new_shader(strip.replace("BLEND;", "blend_sub;"))
	for pair in [[add, strip_add], [sub, strip_sub]]:
		for use in range(5):
			pair[1].append([])
			for c in _pages.CHANNELS:
				var m := ShaderMaterial.new()
				m.shader = pair[0]
				m.set_shader_param("ov_channel", c)
				m.set_shader_param("ov_use", use)
				pair[1][use].append(m)
	soften_add = _new_shader(soften.replace("BLEND;", "blend_add;"))
	soften_sub = _new_shader(soften.replace("BLEND;", "blend_sub;"))
	var filling := _new_shader(fill)
	for c in _pages.CHANNELS:
		var m := ShaderMaterial.new()
		m.shader = filling
		m.set_shader_param("ov_channel", c)
		fill_add.append(m)
	for shader in [soften_add, soften_sub]:
		shader.set_default_texture_param("ov_bench", _pages.bench.get_texture())
	_peaks = _pages.make_viewport("SoftShadowsMergePeaks", PEAKS + Vector2(2 * LISTS_WIDTH, 0))
	_merged_shader.set_default_texture_param("ov_peaks", _peaks.get_texture())
	_ends_item = VisualServer.canvas_item_create()
	VisualServer.canvas_item_set_parent(_ends_item, _peaks.world_2d.canvas)
	VisualServer.canvas_item_set_material(_ends_item, _ends_material.get_rid())
	_make_rows(512)
	_make_lists(16)
	_cells_image = Image.new()
	_cells_image.create(CELLS, CELLS, false, Image.FORMAT_RGF)
	_cells_texture = ImageTexture.new()
	_cells_texture.create_from_image(_cells_image, 0)
	for shader in [_merged_shader, _ends_shader]:
		shader.set_default_texture_param("ov_cells", _cells_texture)

	for level in Global.World.AllLevels:
		for obj in level.Objects.get_children():
			if obj.has_meta(SS_OBJECT_NODES):
				for s in obj.get_meta(SS_OBJECT_NODES):
					if is_instance_valid(s) and s is Sprite:
						_new.append(weakref(s))
		for layer in [level.get("Pathways"), level.get("Walls")]:
			if layer != null:
				for line in layer.get_children():
					if line.has_meta(SS_LINE_NODES):
						_new_lines[line.get_instance_id()] = weakref(line)
	get_tree().connect("node_added", self, "_on_node_added")
	# After Soft Shadows, which updates its own shadows on the same signal.
	VisualServer.connect("frame_pre_draw", self, "_on_pre_draw")
	# Views of other mods may already be there: the first frame puts them in order.
	_views_added = true
	print(LOG + "ready, shadows found: %d for objects, %d for walls and Paths, views: %d" % [_new.size(),
		_new_lines.size(), get_tree().get_nodes_in_group("_viewports").size()])


func _teardown() -> void:
	if VisualServer.is_connected("frame_pre_draw", self, "_on_pre_draw"):
		VisualServer.disconnect("frame_pre_draw", self, "_on_pre_draw")
	if get_tree().is_connected("node_added", self, "_on_node_added"):
		get_tree().disconnect("node_added", self, "_on_node_added")
	for id in _items.keys():
		_forget(id)
	if _pages != null:
		_pages.free_all()
	if _ends_item.get_id() != 0:
		VisualServer.free_rid(_ends_item)
	if _peaks != null and is_instance_valid(_peaks):
		_peaks.free()
	_pages = null
	_pictures = {}
	_peaks = null
	_ends_item = RID()
	_ends_moved = false
	_ends_left = 0
	_items = {}
	_ids = {}
	_cells = {}
	_levels = {}
	_new = []
	_new_lines = {}
	_redrawn = {}
	_moved = {}
	_changed = {}
	_dirty_cells = {}
	_live = {}
	_peaks_left = {}
	_free_ids = []
	_next_id = 0
	_object_recipe = null
	_line_recipes = {}
	_copy_recipes = {}
	_merged_shader = null
	_peak_shader = null
	_peak_material = null
	_ends_shader = null
	_ends_material = null
	strip_add = []
	strip_sub = []
	soften_add = null
	soften_sub = null
	fill_add = []
	_rows_image = null
	_rows_texture = null
	_lists_image = null
	_lists_texture = null
	_lists_end = 0
	_lists_free = {}
	_cells_image = null
	_cells_texture = null
	_rows_changed = false
	_lists_changed = [0, -1]
	_cells_changed = [0, -1]
	_main = null
	_look_at_all = false
	_full_warned = false
	_views_added = false
	_in_order = true
	_mixed_warned = false


func _read(path: String) -> String:
	var file := File.new()
	if file.open(Global.Root + path, File.READ) != OK:
		return ""
	var text := file.get_as_text()
	file.close()
	return text


static func _new_shader(code: String) -> Shader:
	var shader := Shader.new()
	shader.code = code
	return shader


# Null if the code is not the expected one.
func _new_recipe(code: String, changes: Dictionary, quiet := false):
	for part in changes:
		if code.count(part) != 1:
			if not quiet:
				print(LOG + "this version of Soft Shadows is not supported (missing: %s)" % part)
			return null
		code = code.replace(part, changes[part])
	var recipe := Recipe.new()
	recipe.shader = _new_shader(code)
	for p in VisualServer.shader_get_param_list(recipe.shader.get_rid()):
		var title: String = p["name"]
		if title.begins_with("ov_"):
			continue
		if title.begins_with("poly_") or title.begins_with("sprite_world_") or title == "obj_world_pos":
			recipe.walls.append(title)
		elif title in ["shadow_color", "cut_offset", "shadow_clip_radius"]:
			recipe.other.append(title)
		else:
			recipe.shape.append(title)
			if title.begins_with("ft_"):
				recipe.cut.append(title)
	return recipe


# The recipe for the blurred shadow of a wall or a Path.
func _line_recipe(shader: Shader):
	if not _line_recipes.has(shader):
		var recipe = _new_recipe(shader.code, {
			"shader_type canvas_item;": "shader_type canvas_item;\nrender_mode unshaded, blend_premul_alpha;\nuniform vec4 ov_channel : hint_color;",
			"COLOR = vec4(shadow_color.rgb, a * shadow_strength);": "COLOR = vec4(ov_channel.rgb * a * shadow_strength, 0.0);"}, true)
		if recipe != null:
			recipe.blur = "blur_px"
			recipe.grow = "vertex_scale"
		_line_recipes[shader] = recipe
	return _line_recipes[shader]


# The recipe for the copy of a Path, or for one of its rounded ends: the same shader, but
# each pixel multiplies one colour channel by one minus its alpha. Null for another shader.
func copy_recipe(shader: Shader):
	if not _copy_recipes.has(shader):
		var recipe = null
		var code := shader.code.replace("render_mode blend_mix;", "")
		for last in COPY_LINES:
			if code.count(last) == 1 and code.find("render_mode") < 0:
				recipe = _new_recipe(code, {"shader_type canvas_item;": "shader_type canvas_item;\nrender_mode unshaded, blend_mul;\nuniform vec4 ov_channel : hint_color;",
					last: COPY_LINES[last]}, true)
		if recipe != null:
			recipe.all = recipe.shape + recipe.walls + recipe.other
		_copy_recipes[shader] = recipe
	return _copy_recipes[shader]


# The small images the shaders read: one row per shadow, and the lists.
func _make_rows(height: int) -> void:
	_rows_image = _enlarge(_rows_image, ROW, height)
	_rows_texture = ImageTexture.new()
	_rows_texture.create_from_image(_rows_image, 0)
	for shader in [_merged_shader, _peak_shader, _ends_shader]:
		shader.set_default_texture_param("ov_rows", _rows_texture)


func _make_lists(height: int) -> void:
	_lists_image = _enlarge(_lists_image, LISTS_WIDTH, height)
	_lists_texture = ImageTexture.new()
	_lists_texture.create_from_image(_lists_image, 0)
	for shader in [_merged_shader, _peak_shader, _ends_shader]:
		shader.set_default_texture_param("ov_lists", _lists_texture)
	if height > _peaks.size.y:
		# The ends have the same places as in that image. A new size empties the view.
		_peaks.size.y = height
		_peaks.render_target_clear_mode = Viewport.CLEAR_MODE_ONLY_NEXT_FRAME
		for id in _items:
			_peaks_left[id] = true


static func _enlarge(old, width: int, height: int) -> Image:
	var image := Image.new()
	image.create(width, height, false, Image.FORMAT_RGBAF)
	if old != null:
		image.blit_rect(old, Rect2(Vector2.ZERO, old.get_size()), Vector2.ZERO)
	return image


#########################################################################
## Every frame, just before drawing
#########################################################################

func _on_pre_draw() -> void:
	if _object_recipe == null or not is_instance_valid(_main):
		return
	_drawn = true
	_frame += 1
	_check_views()
	_pages.begin_frame()
	_adopt_new()
	_adopt_lines()
	for id in _redrawn:
		if _items.has(id):
			_check(_items[id])
	_redrawn = {}
	if _look_at_all:
		_look_at_all = false
		for id in _items:
			_check(_items[id])
	else:
		_check_active()
		_check_others()
	if _moved.size() > 0:
		var moved := _moved
		_moved = {}
		for id in moved:
			if _items.has(id):
				_place(_items[id], moved[id])
	if _changed.size() > 0:
		_apply_changes()
	if _live.size() > 0:
		_redraw_live()
	if _dirty_cells.size() > 0:
		_write_cells()
	if _peaks_left.size() > 0:
		_draw_peaks()
	if _rows_changed or _lists_changed[1] >= 0 or _cells_changed[1] >= 0 or _pages.busy():
		_ends_left = _settle_frame() - _frame + 1
	if _ends_left > 0:
		_ends_left -= 1
		_draw_ends()
	if _rows_changed:
		_rows_texture.set_data(_rows_image)
		_rows_changed = false
	_lists_changed = _upload(_lists_texture, _lists_image, _lists_changed)
	_cells_changed = _upload(_cells_texture, _cells_image, _cells_changed)
	if _pages.busy() or _ends_left > 0:
		_wake()


# Ours read the views of Soft Shadows, and the map reads ours: Godot must draw them in
# between. Before drawing, it sorts its views: up to 16 of them, it keeps the order in
# which they came (a view that comes back goes after the others, but before the one that
# holds it). Past that, it mixes them in every frame, and then _settle_frame() waits.
func _check_views() -> void:
	var views: Array = get_tree().get_nodes_in_group("_viewports")
	var in_order: bool = views.size() <= ORDERED_VIEWS
	if in_order != _in_order:
		_in_order = in_order
		if in_order:
			_views_added = true
		elif not _mixed_warned:
			_mixed_warned = true
			print(LOG + "%d views: Godot may draw them in any order, so a changed shadow keeps the normal rendering for %d frames" % [views.size(), SETTLE_FRAMES])
	if not _views_added or not in_order:
		return
	_views_added = false
	# Ours come back last, then the map and the other views that show it (the thumbnails
	# of Dungeondraft 1.3, for example). The views inside the map stay before it.
	_put_last(_pages.views() + [_peaks])
	var world: World2D = _main.find_world_2d()
	var after := [_main]
	for view in views:
		if view != _main and not _main.is_a_parent_of(view) and view.find_world_2d() == world:
			after.append(view)
	_put_last(after)


static func _put_last(views: Array) -> void:
	for view in views:
		VisualServer.viewport_set_active(view.get_viewport_rid(), false)
		VisualServer.viewport_set_active(view.get_viewport_rid(), true)


# The frame from which what is drawn now can be shown on the map. A view added
# since _check_views (a new page) may be drawn after the map in this frame.
func _settle_frame() -> int:
	return _frame if _in_order and not _views_added else _frame + SETTLE_FRAMES


# Sends the changed lines of an image to its texture.
static func _upload(texture: ImageTexture, image: Image, changed: Array) -> Array:
	var lines: int = changed[1] - changed[0] + 1
	if lines <= 0:
		return changed
	if lines * 2 > image.get_height():
		texture.set_data(image)
	else:
		VisualServer.texture_set_data_partial(texture.get_rid(), image, 0, changed[0], image.get_width(), lines, 0, changed[0], 0, 0)
	return [image.get_height(), -1]


func _on_node_added(node: Node) -> void:
	if node is Viewport:
		_views_added = true
		return
	if node is Sprite:
		if "DropShadowObj" in node.name:
			_new.append(weakref(node))
			return
	elif not (node is MeshInstance2D or node is Line2D):
		return
	if "DropShadow" in node.name or "RoundEndShadow" in node.name:
		# Soft Shadows tells the wall or the Path about it a bit later.
		call_deferred("_on_line_node_added", weakref(node))


func _on_line_node_added(ref: WeakRef) -> void:
	var node = ref.get_ref()
	if node == null or _object_recipe == null:
		return
	var host = _host_of(node)
	if host != null:
		_new_lines[host.get_instance_id()] = weakref(host)


# The wall or Path a shadow node belongs to.
func _host_of(node):
	var p = node.get_parent()
	for _i in range(3):
		if p == null:
			break
		if p.has_meta(SS_LINE_NODES):
			return p
		p = p.get_parent()
	if node.has_meta(SS_WALL_ID):
		var id := int(node.get_meta(SS_WALL_ID))
		if Global.World.HasNodeID(id):
			return Global.World.GetNodeByID(id)
	return null


# A node of a shadow drew itself again: something changed. If the shadow is merged, that
# node stays empty.
func _on_drawn(node, id: int) -> void:
	var e = _items.get(id)
	if e == null:
		return
	if e.merged:
		VisualServer.canvas_item_clear(node.get_canvas_item())
	e.redrawn = true
	_redrawn[id] = true
	on_moved(id)


# Called by the probes.
func on_moved(id: int) -> void:
	if not _moved.has(id):
		_moved[id] = false


func on_removed(id: int) -> void:
	if not _items.has(id):
		return
	var e = _items[id]
	if e.recipe == _object_recipe:
		_forget(id)
	else:
		# Soft Shadows often replaces the nodes of a line: wait for the new ones.
		_drop_probe(e)
		_new_lines[e.host.get_instance_id() if is_instance_valid(e.host) else -id] = weakref(e.host) if is_instance_valid(e.host) else null


# Null if there are too many shadows.
func _new_shadow():
	var e := Shadow.new()
	if _free_ids.size() > 0:
		e.id = _free_ids.pop_back()
	elif _next_id < int(PEAKS.x * PEAKS.y):
		e.id = _next_id
		_next_id += 1
		if _next_id > _rows_image.get_height():
			_make_rows(_rows_image.get_height() * 2)
	else:
		return null
	e.item = VisualServer.canvas_item_create()
	VisualServer.canvas_item_set_visible(e.item, false)
	_items[e.id] = e
	return e


# Starts following a shadow.
func _follow(e, host, node, layer, slot) -> void:
	e.host = host
	e.node = node
	e.layer = layer
	e.slot = slot
	var level = layer.get_parent()
	var number: int = level.get_instance_id() if level != null else 0
	if not _levels.has(number):
		_levels[number] = _levels.size()
	e.level = _levels[number]
	# A copied object comes with a copy of the probe.
	for child in node.get_children():
		if PROBE in child.name:
			child.core = null
			child.free()
	e.probe = _probe_script.new()
	e.probe.name = PROBE
	e.probe.id = e.id
	e.probe.core = self
	node.add_child(e.probe)
	e.patience = PATIENCE
	_listen(e, e.nodes)


# Follows when these nodes draw themselves again.
func _listen(e, nodes: Array) -> void:
	for node in e.drawing:
		if is_instance_valid(node) and node.is_connected("draw", self, "_on_drawn"):
			node.disconnect("draw", self, "_on_drawn")
	e.drawing = nodes.duplicate()
	for node in nodes:
		if node.is_connected("draw", self, "_on_drawn"):
			node.disconnect("draw", self, "_on_drawn")
		node.connect("draw", self, "_on_drawn", [node, e.id])


func _adopt_new() -> void:
	var budget := ADOPT_PER_FRAME
	while budget > 0 and _new.size() > 0:
		var node = _new.pop_back().get_ref()
		if node == null or not node.is_inside_tree() or node.is_queued_for_deletion():
			continue
		if _ids.has(node.get_instance_id()):
			continue
		var obj = node.get_parent()
		if not obj.has_meta(SS_OBJECT_NODES) or not (node in obj.get_meta(SS_OBJECT_NODES)):
			continue
		var e = _new_shadow()
		if e == null:
			_new = []
			return
		budget -= 1
		e.recipe = _object_recipe
		e.nodes = [node]
		_ids[node.get_instance_id()] = e.id
		_follow(e, obj, node, obj.get_parent(), obj)
		_check(e)
		_moved[e.id] = true


func _adopt_lines() -> void:
	# The deleted ones do not wait.
	for key in _new_lines.keys():
		if _new_lines[key] == null or _new_lines[key].get_ref() == null:
			_new_lines.erase(key)
			_look_at_line(key, null)
	var until := OS.get_ticks_usec() + ADOPT_LINES_USEC
	for key in _new_lines.keys():
		var ref = _new_lines[key]
		_new_lines.erase(key)
		_look_at_line(key, ref.get_ref() if ref != null else null)
		if OS.get_ticks_usec() > until and not _look_at_all:
			return


# A wall or a Path whose shadow nodes may have changed.
func _look_at_line(key: int, host) -> void:
	var known: int = _ids.get(key, -1) if key > 0 else -key
	var e = _items.get(known)
	var nodes := []
	if host != null and host.is_inside_tree() and not host.is_queued_for_deletion() and host.has_meta(SS_LINE_NODES):
		var level = host.get_parent().get_parent()
		if level != null and (host.get_parent() == level.get("Pathways") or host.get_parent() == level.get("Walls")):
			var list = host.get_meta(SS_LINE_NODES)
			if list is Array:
				for node in list:
					if is_instance_valid(node) and node.is_inside_tree() and not node.is_queued_for_deletion():
						nodes.append(node)
	# Soft Shadows may keep the old shadow on the map until the new one shows: it stays
	# merged meanwhile.
	if e != null and e.patience > 0 and host != null and is_instance_valid(e.node) and not e.node in nodes \
			and e.node.is_visible_in_tree() and not e.node.is_queued_for_deletion() and (nodes.size() == 0 or not nodes[0].is_visible_in_tree()):
		e.patience -= 1
		_new_lines[key] = weakref(host)
		return
	if nodes.size() == 0:
		if e != null:
			_forget(known)
		return
	var ids := []
	for node in nodes:
		ids.append(node.get_instance_id())
	if e == null:
		e = _new_shadow()
		if e == null:
			return
		_ids[key] = e.id
	elif e.node_ids == ids and is_instance_valid(e.probe):
		_check(e)
		return
	else:
		# Other nodes. Soft Shadows frees the old ones soon: if the shadow was merged,
		# they stay empty.
		_drop_probe(e)
	e.nodes = nodes
	e.node_ids = ids
	e.source = null
	e.other = []
	var slot = nodes[0]
	while slot.get_parent() != host.get_parent() and slot.get_parent().get_parent() != host.get_parent().get_parent():
		slot = slot.get_parent()
	_follow(e, host, nodes[0], slot.get_parent(), slot)
	_check(e)
	_moved[e.id] = true
	_changed[e.id] = true


static func _drop_probe(e) -> void:
	if is_instance_valid(e.probe):
		e.probe.core = null
		e.probe.queue_free()
	e.probe = null


func _forget(id: int) -> void:
	if not _items.has(id):
		return
	var e = _items[id]
	for c in e.cells:
		_leave(c, e)
	e.cells = {}
	_release(e)
	give_room(e.cuts_at, e.cuts_room)
	_ends_moved = _ends_moved or e.cuts_room > 0
	_show(e, false)
	_listen(e, [])
	VisualServer.free_rid(e.item)
	_drop_probe(e)
	for key in [e.host.get_instance_id() if is_instance_valid(e.host) else 0, e.node.get_instance_id() if is_instance_valid(e.node) else 0]:
		if _ids.get(key, -1) == id:
			_ids.erase(key)
	_items.erase(id)
	_live.erase(id)
	_free_ids.append(id)


#########################################################################
## What changed
#########################################################################

# Soft Shadows gives no signal when a setting, a layer or the order changes. The
# placement previews and the selection are looked at in every frame, the other
# shadows in turn.
func _check_active() -> void:
	for tool_name in ["ObjectTool", "ScatterTool"]:
		_check_host(Global.Editor.Tools[tool_name].Preview)
	var selected = Global.Editor.Tools["SelectTool"].Selected
	for _i in range(min(CHECK_SELECTED, selected.size())):
		_selected_cursor = (_selected_cursor + 1) % selected.size()
		_check_host(selected[_selected_cursor])
	for id in _live.keys():
		if _items.has(id):
			_check(_items[id])


func _check_host(host) -> void:
	if host == null or not is_instance_valid(host):
		return
	if host.has_meta(SS_OBJECT_NODES):
		for s in host.get_meta(SS_OBJECT_NODES):
			if is_instance_valid(s) and _ids.has(s.get_instance_id()):
				_check_now(_items[_ids[s.get_instance_id()]])
	elif _ids.has(host.get_instance_id()):
		_check_now(_items[_ids[host.get_instance_id()]])


func _check_now(e) -> void:
	_check(e)
	# Soft Shadows may just have moved it, too late for its probe.
	if is_instance_valid(e.node) and e.map != e.node.get_global_transform():
		_moved[e.id] = true


func _check_others() -> void:
	for _i in range(min(CHECK_OTHERS, _next_id)):
		_cursor = (_cursor + 1) % _next_id
		if _items.has(_cursor):
			_check(_items[_cursor])


# Compares a shadow with what was seen last time.
func _check(e) -> void:
	if not is_instance_valid(e.node):
		return
	if e.recipe == _object_recipe:
		var baked: bool = e.node.has_meta(SS_BAKED)
		# A baked sprite shows an image, the object then keeps the shader material.
		if baked:
			_check_sprite(e, e.host.get_meta(SS_MATERIAL) if e.host.has_meta(SS_MATERIAL) else null, _asset_of(e.host))
		else:
			_check_sprite(e, e.node.material, e.node)
	else:
		_check_line(e)
	var opacity: float = e.node.self_modulate.a
	var z: int = e.node.z_index
	var relative: bool = e.node.z_as_relative
	var p = e.node
	while p != e.layer:
		opacity *= p.modulate.a
		p = p.get_parent()
		if p == null:
			return
		if relative:
			z += p.z_index
			relative = p.z_as_relative
	e.z = z
	if opacity != e.opacity:
		e.opacity = opacity
		_changed[e.id] = true
	if _key_of(e) != e.key:
		_check_order(e)


func _check_line(e) -> void:
	var list = e.host.get_meta(SS_LINE_NODES) if is_instance_valid(e.host) and e.host.has_meta(SS_LINE_NODES) else null
	if not (list is Array) or list.size() != e.nodes.size() or list[0] != e.node:
		_new_lines[e.host.get_instance_id() if is_instance_valid(e.host) else -e.id] = weakref(e.host) if is_instance_valid(e.host) else null
		# Meanwhile the sprite it follows may stay on the map, and Soft Shadows may give
		# it another image: its pictures follow that image, or it would not fit them.
		if not (e.node is Sprite):
			return
	if e.node is Sprite:
		var recipe = _line_recipe(e.node.material.shader) if e.node.material is ShaderMaterial and e.node.material.shader != null else null
		if recipe != e.recipe or e.strip != null:
			_drop_strip(e)
			_release(e)
			e.looks = []
			e.recipe = recipe
		_check_sprite(e, e.node.material if recipe != null else null, e.node)
		if e.node.texture is ViewportTexture and _pages.image_alive(e.node.texture):
			_live[e.id] = true
		else:
			_live.erase(e.id)
		return
	_live.erase(e.id)
	var looks := _looks_of(e)
	# What else changes the copy of a Path makes it draw itself again.
	if looks != e.looks or (e.redrawn and e.node.material != null):
		e.looks = looks
		_read_strip(e)
	e.redrawn = false


# What changes the look of a shadow drawn with meshes, or with a copy of the Path.
func _looks_of(e) -> Array:
	var looks := []
	for node in e.nodes:
		looks.append(node.mesh if node is MeshInstance2D else null)
		if node.material is ShaderMaterial:
			# The copy of a Path, and the rounded ends that Round Path Ends adds to it.
			for part in [node] + node.get_children():
				if part == node or (part is Line2D and "RoundEndShadow" in part.name):
					var m = part.material
					looks += [part.get_instance_id(), m]
					var recipe = copy_recipe(m.shader) if m is ShaderMaterial and m.shader != null else null
					if recipe != null:
						for p in recipe.all:
							looks.append(m.get_shader_param(p))
	return looks


func _check_sprite(e, source, asset) -> void:
	if not (source is ShaderMaterial) or asset == null or asset.texture == null:
		if e.source != null:
			e.source = null
			e.other = []
			_moved[e.id] = true
			_changed[e.id] = true
		return
	# The image of a view that Soft Shadows has freed shows nothing: the shadow keeps
	# its pictures until Soft Shadows gives it another image.
	if not _pages.image_alive(asset.texture):
		return
	var recipe = e.recipe
	if recipe != _object_recipe:
		var mask = source.get_shader_param("crop_mask") if source.get_shader_param("crop_enabled") == 1.0 else null
		var cuts: Array = mask.get_meta(SS_CUTS) if mask != null and mask.has_meta(SS_CUTS) else []
		if cuts != e.cuts:
			e.cuts = cuts
			_moved[e.id] = true
	var shape_key := [asset.texture, asset.region_enabled, asset.region_rect, asset.flip_h, asset.flip_v, asset.offset, asset.centered]
	var cut_key := shape_key.duplicate()
	for p in recipe.shape:
		shape_key.append(source.get_shader_param(p))
	for p in recipe.cut:
		cut_key.append(source.get_shader_param(p))
	var walls_key := []
	var walls = source.get_shader_param("poly_count") if recipe.walls.size() > 0 else null
	if walls != null and walls > 0:
		walls_key = [e.id]
		for p in recipe.walls:
			walls_key.append(source.get_shader_param(p))
	var node = e.node
	var other := [node.material, node.texture]
	for p in recipe.other:
		other.append(source.get_shader_param(p))
	if other != e.other or shape_key != e.shape_key or cut_key != e.cut_key or walls_key != e.walls_key:
		e.shape_key = shape_key
		e.cut_key = cut_key
		e.walls_key = walls_key
		e.other = other
		e.source = source
		e.asset = asset
		e.ready = false
		var blur = source.get_shader_param(recipe.blur)
		e.blur = float(blur) if blur != null else 0.0
		e.step = clamp(e.blur / 6.0, _coarse(e), 2.0 * _coarse(e))
		e.rect = _box_of(asset, source, recipe)
		_moved[e.id] = true
		_changed[e.id] = true


static func _asset_of(obj):
	if obj.get("Sprite") is Sprite:
		return obj.Sprite
	for child in obj.get_children():
		if child is Sprite and child.texture != null and not ("DropShadow" in child.name):
			return child
	return null


# The area the shadow covers, in sprite coordinates: the Soft Shadows shader
# enlarges the asset's quad.
static func _box_of(asset: Sprite, source: ShaderMaterial, recipe) -> Rect2:
	var rect := asset.get_rect()
	var grow = source.get_shader_param(recipe.grow)
	var center = source.get_shader_param(recipe.center) if recipe.center != "" else null
	if not (grow is Vector2):
		return rect
	if not (center is Vector2):
		center = rect.position + rect.size * 0.5
	return Rect2(center + (rect.position - center) * grow, rect.size * grow)


# Reads the meshes of a wall or Path shadow, or the copy of the Path.
func _read_strip(e) -> void:
	var copy: bool = e.node.material != null
	var shape = _copy_script.new() if copy else _shape_script.new()
	e.recipe = null
	_changed[e.id] = true
	if not (shape.read(e.nodes, self) if copy else shape.read(e.nodes, e.strip.shape if e.strip != null else null)):
		_drop_strip(e)
		_moved[e.id] = true
		return
	if copy:
		_listen(e, shape.parts)
	if e.strip == null:
		_release(e)
		e.strip = _tiles_script.new(self, _pages)
	elif e.strip.shape.same(shape):
		return
	e.strip.set_shape(shape)
	e.cuts = shape.cuts
	e.ready = false
	e.blur = shape.softness * 0.45
	e.step = e.strip.step
	e.rect = e.strip.rect
	_moved[e.id] = true


func _drop_strip(e) -> void:
	if e.strip != null:
		_show(e, false)
		e.strip.release()
		e.strip = null
		e.cuts = []
		e.ready = false
		_hide_row(e)


#########################################################################
## Where the shadows are
#########################################################################

# Place in the draw order: layer, then order in the map. The id makes it unique.
static func _key_of(e) -> int:
	# Its nodes are gone and the new ones not read yet.
	if not is_instance_valid(e.slot) or not is_instance_valid(e.layer):
		return e.key
	return (((e.z + 32768) * 1024 + e.layer.get_index()) * 1048576 + e.slot.get_index()) * 65536 + e.id


# Its place in the draw order changed, or others were added or removed before it.
func _check_order(e) -> void:
	e.key = _key_of(e)
	for c in e.cells:
		if _dirty_cells.has(c):
			continue
		var cell = _cells[c]
		var n: int = cell.sorted.size()
		if n < 2:
			continue
		var at: int = cell.sorted.find(e.id)
		if at < 0 or (at > 0 and _key_of(_items[cell.sorted[at - 1]]) < e.key) or (at + 1 < n and _key_of(_items[cell.sorted[at + 1]]) > e.key):
			_dirty_cells[c] = true


func _place(e, anyway: bool) -> void:
	if not is_instance_valid(e.node):
		return
	var node = e.node
	var map: Transform2D = node.get_global_transform()
	var shown: bool = (e.source != null or e.strip != null) and abs(map.x.cross(map.y)) > 0.000001
	var p = node
	while shown and p != e.layer and p != null:
		shown = p.visible
		p = p.get_parent()
	if not anyway and map == e.map and shown == e.shown:
		return
	e.map = map
	if shown != e.shown:
		e.shown = shown
		_changed[e.id] = true
	var cells := {}
	if shown:
		if e.strip != null:
			for piece in e.strip.shape.pieces:
				_add_cells(cells, map.xform(piece[0]), e.level)
		else:
			_add_cells(cells, map.xform(e.rect), e.level)
		for cut in e.cuts:
			var reach: float = max(e.blur, 1.5) * END_REACH
			var side: Vector2 = cut[1].tangent() * cut[2] * 1.1
			var from: Vector2 = cut[0] + cut[1] * (max(e.blur, 1.5) + 2.5)
			var to: Vector2 = cut[0] - cut[1] * reach
			# Also the cells just past the end, where its shadow can go on a little in another one.
			var near := {}
			_add_cells(near, map.xform(Rect2(from - side, Vector2.ZERO).expand(from + side).expand(to - side).expand(to + side)), e.level)
			for c in near:
				cells[c] = 2
	if cells.hash() != e.cells.hash() or cells.size() != e.cells.size():
		for c in e.cells:
			if not cells.has(c):
				_leave(c, e)
		for c in cells:
			if not e.cells.has(c):
				_join(c, e)
			elif cells[c] != e.cells[c]:
				_dirty_cells[c] = true
		e.cells = cells
	if e.merged:
		_write_row(e)


static func _add_cells(cells: Dictionary, box: Rect2, level: int) -> void:
	var from: Vector2 = (box.position / CELL).floor()
	var to: Vector2 = (box.end / CELL).floor()
	for y in range(int(from.y) + 181 * level, int(to.y) + 181 * level + 1):
		var line := (y & (CELLS - 1)) * CELLS
		for x in range(int(from.x) + 97 * level, int(to.x) + 97 * level + 1):
			cells[line + (x & (CELLS - 1))] = 1


func _join(c: int, e) -> void:
	if not _cells.has(c):
		_cells[c] = Cell.new()
		_cells[c].members[e.id] = true
		return
	var members: Dictionary = _cells[c].members
	if members.size() == 1:
		_count(_items[members.keys()[0]], 1)
	members[e.id] = true
	_count(e, 1)
	_dirty_cells[c] = true


func _leave(c: int, e) -> void:
	var members: Dictionary = _cells[c].members
	members.erase(e.id)
	if members.size() == 0:
		_cells.erase(c)
		_dirty_cells.erase(c)
		return
	_count(e, -1)
	if members.size() == 1:
		_count(_items[members.keys()[0]], -1)
	_dirty_cells[c] = true


# Alone in its cells or not: that decides how it is drawn.
func _count(e, change: int) -> void:
	var before: int = e.shared
	e.shared += change
	if (before == 0) != (e.shared == 0):
		_changed[e.id] = true


#########################################################################
## Applying the changes
#########################################################################

func _apply_changes() -> void:
	var changed := _changed
	_changed = {}
	for id in changed:
		if not _items.has(id):
			continue
		var e = _items[id]
		# The shadow of a line that turns also overlaps itself.
		var overlaps: bool = e.shared > 0 or (e.strip != null and e.strip.shape.bent)
		if is_instance_valid(e.node) and e.shown and overlaps and _make_pictures(e):
			# Its peak is measured with its row.
			_write_row(e)
			if e.settles <= _frame:
				_show(e, true)
				continue
			# The map may be drawn before its pictures: the normal rendering meanwhile.
			_changed[id] = true
		_hide_row(e)
		_show(e, false)


# The other shadows then read "nothing here" for it. The rest of its row stays, for peak.shader.
func _hide_row(e) -> void:
	_rows_image.lock()
	_rows_image.set_pixel(0, e.id, Color(0, 0, -1, 1))
	_rows_image.unlock()
	_rows_changed = true


# Draws the shadow the merged way, or the normal one. Only on the rendering side: the
# properties of the nodes of Soft Shadows never change.
func _show(e, merged: bool) -> void:
	if not merged:
		if e.merged:
			e.merged = false
			VisualServer.canvas_item_set_visible(e.item, false)
			for node in e.drawing:
				if is_instance_valid(node):
					_draw_node(node)
		return
	if e.material == null:
		e.material = ShaderMaterial.new()
		e.material.shader = _merged_shader
		e.material.set_shader_param("ov_id", float(e.id))
		_bind_pages(e.material)
		VisualServer.canvas_item_set_material(e.item, e.material.get_rid())
	var color = e.strip.shape.color if e.strip != null else e.source.get_shader_param("shadow_color")
	e.material.set_shader_param("ov_color", color if color is Color else Color(0, 0, 0, 1))
	VisualServer.canvas_item_clear(e.item)
	var r: Rect2 = e.rect
	_tiles_script.add_quads(e.item, e.strip.corners if e.strip != null else [r.position, Vector2(r.end.x, r.position.y), r.end, Vector2(r.position.x, r.end.y)], [])
	VisualServer.canvas_item_set_parent(e.item, e.node.get_canvas_item())
	VisualServer.canvas_item_set_modulate(e.item, e.node.self_modulate)
	VisualServer.canvas_item_set_light_mask(e.item, e.node.light_mask)
	VisualServer.canvas_item_set_visible(e.item, true)
	for node in e.drawing:
		if is_instance_valid(node):
			VisualServer.canvas_item_clear(node.get_canvas_item())
	e.merged = true


# A node draws itself again, now.
static func _draw_node(node) -> void:
	if node.has_method("_update_callback"):
		node.call("_update_callback")
	else:
		node.update()


# See shaders/merged.shader for what each pixel means.
func _write_row(e) -> void:
	var map: Transform2D = e.map
	var size: Vector2 = e.rect.size
	var half := size * 0.5
	var center: Vector2 = map.xform(e.rect.position + half)
	var reach := max(map.basis_xform(half).length_squared(), map.basis_xform(Vector2(half.x, -half.y)).length_squared())
	var back: Transform2D = map.affine_inverse()
	var places := 65536
	_rows_image.lock()
	_rows_image.set_pixel(0, e.id, Color(center.x, center.y, reach, e.opacity))
	_rows_image.set_pixel(1, e.id, Color(back.x.x / size.x, back.x.y / size.y, back.y.x / size.x, back.y.y / size.y))
	if e.strip != null:
		_rows_image.set_pixel(2, e.id, Color(e.strip.columns, e.strip.rows, e.strip.table, 0))
	else:
		places = _place_of(e.shape) + 16 * (_place_of(e.cut) if e.cut != null else 15) + (256 * (_place_of(e.walls) + 1) if e.walls != null else 0)
		_rows_image.set_pixel(2, e.id, _spot_of(e.shape))
		if e.cut != null:
			# The shadow sprite may be moved away from its object.
			var asset: Rect2 = e.asset.get_rect()
			var cut_size: Vector2 = asset.size * _cut_grow(e)
			var moved = e.source.get_shader_param("cut_offset")
			var shift: Vector2 = e.rect.position + half - asset.position - asset.size * 0.5
			if moved is Vector2:
				shift += moved * asset.size
			_rows_image.set_pixel(3, e.id, _spot_of(e.cut))
			_rows_image.set_pixel(4, e.id, Color(size.x / cut_size.x, size.y / cut_size.y, shift.x / cut_size.x, shift.y / cut_size.y))
		if e.walls != null:
			_rows_image.set_pixel(8, e.id, _spot_of(e.walls))
	_rows_image.set_pixel(5, e.id, Color(e.step / size.x, e.step / size.y, places, e.level))
	_rows_image.set_pixel(6, e.id, Color(map.x.x, map.x.y, map.y.x, map.y.y))
	_rows_image.set_pixel(7, e.id, Color(map.origin.x, map.origin.y, 1.0 / (max(e.blur, 1.5) * sqrt(abs(map.x.cross(map.y)))), 0))
	_write_cuts(e)
	if e.cuts_room > 0:
		_rows_image.set_pixel(3, e.id, Color(e.cuts_at, e.cuts.size(), 0, 0))
	_rows_image.unlock()
	_rows_changed = true


# The ends of a line that are cut straight, on the map.
func _write_cuts(e) -> void:
	var room := room_for(e.cuts.size())
	if e.cuts.size() != e.cuts_written:
		e.cuts_written = e.cuts.size()
		_ends_moved = true
	if room != e.cuts_room:
		give_room(e.cuts_at, e.cuts_room)
		e.cuts_room = room
		e.cuts_at = take_room(room)
	if room == 0:
		return
	_lists_image.lock()
	for i in range(e.cuts.size()):
		var at: Vector2 = e.map.xform(e.cuts[i][0])
		var side: Vector2 = e.map.basis_xform(e.cuts[i][1].tangent() * e.cuts[i][2])
		var out := side.tangent().normalized()
		if out.dot(e.map.basis_xform(e.cuts[i][1])) < 0.0:
			out = -out
		# As ov_pack() in merged.shader.
		out = (out * 2047.0 + Vector2(2048.5, 2048.5)).floor()
		_lists_image.set_pixel((e.cuts_at + i) % LISTS_WIDTH, (e.cuts_at + i) / LISTS_WIDTH, Color(at.x, at.y, out.x * 4096.0 + out.y, side.length()))
	_lists_image.unlock()
	_mark_lists(e.cuts_at, e.cuts.size())


static func _place_of(picture) -> int:
	return picture.page * 3 + picture.channel


func _spot_of(picture) -> Color:
	var center: Vector2 = (picture.pos + picture.size * 0.5) / _pages.PAGE
	return Color(center.x, center.y, picture.size.x / _pages.PAGE, picture.size.y / _pages.PAGE)


# The shadows of each changed cell, top one first.
func _write_cells() -> void:
	_lists_image.lock()
	_cells_image.lock()
	var first: int = _cells_changed[0] if _cells_changed[1] >= 0 else CELLS
	var last: int = _cells_changed[1]
	for c in _dirty_cells:
		var cell = _cells.get(c)
		var n := 0
		var start := 0
		if cell != null:
			var keys := []
			if cell.members.size() > 1:
				for id in cell.members:
					keys.append(_key_of(_items[id]))
				keys.sort()
				keys.invert()
			n = keys.size()
			var pixels := (n + 3) / 4
			if room_for(pixels) != cell.room:
				give_room(cell.start, cell.room)
				cell.room = room_for(pixels)
				_lists_image.unlock()
				cell.start = take_room(cell.room)
				_lists_image.lock()
			start = cell.start
			cell.sorted = []
			var ids := []
			for key in keys:
				var id: int = key & 65535
				cell.sorted.append(id)
				ids.append(id + NEAR_END if _items[id].cells.get(c) == 2 else id)
			ids += [0, 0, 0]
			for i in range(pixels):
				var at: int = start + i
				_lists_image.set_pixel(at % LISTS_WIDTH, at / LISTS_WIDTH, Color(ids[i * 4], ids[i * 4 + 1], ids[i * 4 + 2], ids[i * 4 + 3]))
			if pixels > 0:
				_mark_lists(start, pixels)
		var line: int = c / CELLS
		_cells_image.set_pixel(c % CELLS, line, Color(start, n, 0))
		first = int(min(first, line))
		last = int(max(last, line))
	_dirty_cells = {}
	_lists_image.unlock()
	_cells_image.unlock()
	_cells_changed = [first, last]


# The tiles of a wall or Path shadow, null where there is none.
func write_tiles(start: int, tiles: Array) -> void:
	var none := Color(0, 0, 0, -1)
	_lists_image.lock()
	for i in range(tiles.size()):
		_lists_image.set_pixel((start + i) % LISTS_WIDTH, (start + i) / LISTS_WIDTH, tiles[i] if tiles[i] != null else none)
	_lists_image.unlock()
	_mark_lists(start, tiles.size())


func _mark_lists(start: int, pixels: int) -> void:
	var first := start / LISTS_WIDTH
	var last := (start + pixels - 1) / LISTS_WIDTH
	_lists_changed = [int(min(first, _lists_changed[0])) if _lists_changed[1] >= 0 else first, int(max(last, _lists_changed[1]))]


# Rooms in the "lists" image are 1, 2, 4, 8... pixels long, so that they can be used
# again.
static func room_for(pixels: int) -> int:
	if pixels == 0:
		return 0
	var size := 1
	while size < pixels:
		size *= 2
	return size


func take_room(size: int) -> int:
	if size == 0:
		return 0
	if _lists_free.has(size) and _lists_free[size].size() > 0:
		return _lists_free[size].pop_back()
	var start := _lists_end
	_lists_end += size
	var height := _lists_image.get_height()
	while height * LISTS_WIDTH < _lists_end:
		height *= 2
	if height != _lists_image.get_height():
		_make_lists(height)
	return start


func give_room(start: int, size: int) -> void:
	if size > 0:
		if not _lists_free.has(size):
			_lists_free[size] = []
		_lists_free[size].append(start)


#########################################################################
## Pictures of the shadows in the pages
#########################################################################

# Shadow pixels per picture pixel. A blurred shape needs few of them.
static func _coarse(e) -> float:
	var coarse := clamp(e.blur / 12.0, 1.0, 8.0)
	# The ends of a Path can be cut straight.
	var cropped = e.source.get_shader_param("crop_enabled")
	return min(coarse, 2.0) if cropped != null and cropped > 0.5 else coarse


# How much wider than the asset's quad its picture is: Free Transform can pull the
# corners of an object out of it.
static func _cut_grow(e) -> Vector2:
	var warp = e.source.get_shader_param("ft_warp_enabled")
	if warp == null or warp < 0.5:
		return Vector2.ONE
	var center: Vector2 = e.source.get_shader_param("ft_center_px")
	var far := Vector2.ZERO
	for p in ["ft_corner_tl", "ft_corner_tr", "ft_corner_br", "ft_corner_bl"]:
		var d: Vector2 = (e.source.get_shader_param(p) - center).abs()
		far = Vector2(max(far.x, d.x), max(far.y, d.y))
	var size: Vector2 = e.asset.get_rect().size
	return Vector2(max(1.0, far.x * 2.0 / size.x), max(1.0, far.y * 2.0 / size.y))


# Makes sure the pictures of a shadow are in the pages. False if there is no room
# for them.
func _make_pictures(e) -> bool:
	if e.ready:
		return true
	if e.strip != null:
		var done: int = e.strip.make()
		if done == _tiles_script.FULL:
			return _no_room(e)
		if done == _tiles_script.LATER:
			_changed[e.id] = true
			return false
		e.ready = true
		e.settles = _settle_frame()
		_peaks_left[e.id] = true
		return true
	e.shape = _find_picture(e.shape, e.shape_key, e.rect.size, _coarse(e))
	var asset: Rect2 = e.asset.get_rect()
	var grow := Vector2.ONE
	if e.recipe.has_cut:
		grow = _cut_grow(e)
		e.cut = _find_picture(e.cut, e.cut_key, asset.size * grow, 1.0)
	if e.walls_key.size() > 0:
		e.walls = _find_picture(e.walls, e.walls_key, e.rect.size, clamp(max(e.rect.size.x, e.rect.size.y) / 512.0, 1.0, 2.0))
	elif e.walls != null:
		_drop_picture(e.walls)
		e.walls = null
	if e.shape == null or (e.cut == null and e.recipe.has_cut) or (e.walls == null and e.walls_key.size() > 0):
		return _no_room(e)
	var drawn := true
	if not e.shape.drawn:
		drawn = _draw_picture(e, e.shape, e.rect, {"ov_part": 0, "poly_count": 0})
	if e.cut != null and not e.cut.drawn:
		var center := asset.position + asset.size * 0.5
		drawn = _draw_picture(e, e.cut, Rect2(center - asset.size * grow * 0.5, asset.size * grow), {"ov_part": 1, "poly_count": 0, "blur_steps": 0,
			"cut_offset": Vector2.ZERO, "vertex_scale_xy": grow, "quad_center_px": center}) and drawn
	if e.walls != null and not e.walls.drawn:
		drawn = _draw_picture(e, e.walls, e.rect, {"ov_part": 2, "blur_steps": 0}) and drawn
	if not drawn:
		# An image of Soft Shadows has nothing to show yet: the normal rendering meanwhile.
		_changed[e.id] = true
		return false
	e.ready = true
	# Its peak is drawn now. A similar object may have drawn the pictures a frame ago.
	e.settles = _settle_frame()
	for picture in [e.shape, e.cut, e.walls]:
		if picture != null:
			e.settles = int(max(e.settles, picture.settles))
	_peaks_left[e.id] = true
	return true


func _no_room(e) -> bool:
	_release(e)
	if not _full_warned:
		_full_warned = true
		print(LOG + "no room left, some shadows keep the normal rendering")
	return false


# The picture with that key: the one it had, the one of a similar object, or a new
# one. Null if there is no room.
func _find_picture(old, key: Array, size: Vector2, coarse: float):
	if old != null:
		if old.key == key:
			return old
		_drop_picture(old)
	var picture = _pictures.get(key)
	if picture == null:
		coarse = max(coarse, max(size.x, size.y) / (_pages.PAGE - 2 * _pages.GAP))
		picture = allocate((size / coarse - Vector2(0.01, 0.01)).ceil())
		if picture == null:
			return null
		picture.key = key
		_pictures[key] = picture
	picture.users += 1
	return picture


func _drop_picture(picture) -> void:
	picture.users -= 1
	if picture.users > 0:
		return
	_pictures.erase(picture.key)
	_pages.give_back(picture)


# Its row stops pointing at the room it gives back, which other pictures may take now.
func _release(e) -> void:
	for picture in [e.shape, e.cut, e.walls]:
		if picture != null:
			_drop_picture(picture)
	e.shape = null
	e.cut = null
	e.walls = null
	if e.strip != null:
		e.strip.release()
	e.ready = false
	_hide_row(e)


func allocate(size: Vector2):
	var picture = _pages.allocate(size)
	if picture == null:
		# Give back the room of shadows that are alone now.
		var freed := false
		for id in _items:
			var e = _items[id]
			if not e.merged and e.shared == 0 and (e.shape != null or (e.strip != null and not e.strip.shape.bent and e.strip.has_room())):
				_release(e)
				freed = true
		if freed:
			picture = _pages.allocate(size)
	if picture == null and _pages.add_page():
		_bind_pages()
		picture = _pages.allocate(size)
	return picture


# Gives the pages that have a view to the materials that read them: one material, or
# all of them. Not to their shaders: Godot would build these again (a long frame).
func _bind_pages(material: ShaderMaterial = null) -> void:
	var materials := [material]
	if material == null:
		materials = [_peak_material, _ends_material]
		for id in _items:
			if _items[id].material != null:
				materials.append(_items[id].material)
	for i in range(_pages.pages.size()):
		var view = _pages.pages[i].viewport
		if view != null:
			for m in materials:
				m.set_shader_param("ov_page%d" % i, view.get_texture())


# Draws one picture with the settings of a shadow, some of them replaced. rect is
# what the picture shows, in sprite coordinates. False if an image it needs has
# nothing to show (see picture_pages.gd): then nothing is drawn.
func _draw_picture(e, picture, rect: Rect2, params: Dictionary) -> bool:
	var values := {}
	var images := []
	if e.asset.texture is ViewportTexture:
		images.append(e.asset.texture)
	for p in e.recipe.shape + e.recipe.walls + e.recipe.other:
		var v = params[p] if params.has(p) else e.source.get_shader_param(p)
		if v != null:
			values[p] = v
			if v is ViewportTexture:
				images.append(v)
	for image in images:
		if not _pages.image_alive(image):
			return false
	_pages.clear(picture, Rect2(picture.pos, picture.size).grow(_pages.GAP), images)
	var mat := ShaderMaterial.new()
	mat.shader = e.recipe.shader
	for p in values:
		mat.set_shader_param(p, values[p])
	if e.recipe.has_cut:
		mat.set_shader_param("ov_part", params["ov_part"])
	mat.set_shader_param("ov_channel", _pages.CHANNELS[picture.channel])
	var item: RID = _pages.draw_in(picture, mat, e.asset.texture, images)
	var s: Vector2 = picture.size / rect.size
	VisualServer.canvas_item_set_transform(item, Transform2D(Vector2(s.x, 0), Vector2(0, s.y), picture.pos - rect.position * s))
	VisualServer.canvas_item_set_custom_rect(item, true, rect)
	# Never outside its picture: the pictures around it are not drawn again.
	VisualServer.canvas_item_set_clip(item, true)
	# A primitive, not a textured rectangle: Godot draws similar rectangles in groups,
	# and then sometimes loses the texture coordinates with a brand new shader.
	var asset: Sprite = e.asset
	var quad := asset.get_rect()
	var texture_size := asset.texture.get_size()
	var source := asset.region_rect if asset.region_enabled else Rect2(Vector2.ZERO, texture_size)
	var from := source.position / texture_size
	var to := source.end / texture_size
	if asset.flip_h:
		from.x = source.end.x / texture_size.x
		to.x = source.position.x / texture_size.x
	if asset.flip_v:
		from.y = source.end.y / texture_size.y
		to.y = source.position.y / texture_size.y
	VisualServer.canvas_item_add_primitive(item,
		PoolVector2Array([quad.position, Vector2(quad.end.x, quad.position.y), quad.end, Vector2(quad.position.x, quad.end.y)]),
		PoolColorArray([Color.white, Color.white, Color.white, Color.white]),
		PoolVector2Array([from, Vector2(to.x, from.y), to, Vector2(from.x, to.y)]), asset.texture.get_rid(), 1.0, RID())
	picture.drawn = true
	picture.settles = _settle_frame()
	return true


# While a wall or a Path is being edited, Soft Shadows draws its shape again in every
# frame, in a texture that stays the same.
func _redraw_live() -> void:
	for id in _live:
		var e = _items[id]
		if not (e.merged and e.ready and e.shape != null) or not is_instance_valid(e.asset):
			continue
		# Soft Shadows may have given it another image since it was last looked at: it
		# waits for the next look, its pictures are made for the size of the old one.
		var texture = e.asset.texture
		if e.shape_key.empty() or texture != e.shape_key[0] or not _pages.image_alive(texture) or _box_of(e.asset, e.source, e.recipe) != e.rect:
			_redrawn[id] = true
			continue
		if _draw_picture(e, e.shape, e.rect, {}):
			_peaks_left[id] = true


# The darkest alpha of each new shadow.
func _draw_peaks() -> void:
	var item: RID = _pages.new_job(_peaks, _peak_material)
	var known: RID = _pages.new_job(_peaks, null)
	for id in _peaks_left:
		if _items.has(id) and _items[id].ready:
			var spot := Rect2(id % int(PEAKS.x), id / int(PEAKS.x), 1, 1)
			if _items[id].strip != null:
				var peak: float = _items[id].strip.shape.peak
				VisualServer.canvas_item_add_rect(known, spot, Color(peak, peak, peak))
			else:
				VisualServer.canvas_item_add_rect(item, spot, Color.white)
	_peaks_left = {}


# Which shadow goes on past each end that is cut straight. They depend on every shadow around: all
# of them are drawn again after any change. That is only a few pixels.
func _draw_ends() -> void:
	if _ends_moved:
		_ends_moved = false
		var points := []
		var owners := []
		for id in _items:
			var e = _items[id]
			for k in range(e.cuts_at, e.cuts_at + e.cuts_written):
				for corner in END_SPOT:
					points.append(Vector2(PEAKS.x + k % LISTS_WIDTH * 2, k / LISTS_WIDTH) + corner)
					owners.append(Vector2(id, 0))
		VisualServer.canvas_item_clear(_ends_item)
		_tiles_script.add_quads(_ends_item, points, owners)
	_peaks.render_target_update_mode = Viewport.UPDATE_ONCE
