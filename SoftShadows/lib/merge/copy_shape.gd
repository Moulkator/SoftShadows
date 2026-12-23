extends Reference
# The shape of one Path shadow in Realistic mode without blur.
#
# Soft Shadows then gives a copy of the Path in one colour: a Line2D, or a mesh if the
# shadow is on one side only. Round Path Ends may add its rounded ends to it, as children.
# Each node is drawn with its alpha times the strength of the shadow, so where the copy
# overlaps itself, the shadow is darker.
#
# Here each tile (strip_tiles.gd) is drawn again, in the bench, by copies of these nodes
# whose shaders are changed in memory (ShadowMerge.gd, copy_recipe()): each pixel keeps
# one minus the union of their alphas. strip_tiles.gd then turns that into the alpha of the
# shadow in the tile: the union, times the strength.
# All positions are in the coordinates of the copy of Soft Shadows.

const PIECE := 160.0               # size of a piece, along the line
const MARGIN := 2.0                # around what is drawn, for its edges
const COPY := "SoftShadowsMergeCopy"

var copy := true                   # strip_tiles.gd draws its tiles with draw()
var layers := []
var ends := []
var pieces := []                   # [box]: small boxes along the line, for the map cells
var cuts := []                     # its ends do not fade: nothing to hide there
var limited := false
var uneven := false
var fading := false
var bent := false                  # the copy overlaps itself
var peak := 0.0                    # the strength of the shadow
var color := Color(0, 0, 0)
var softness := 0.0
var parts := []                    # the copy, then its rounded ends

var _core = null
var _recipes := []
var _materials := [null, null, null]   # for each colour channel of the bench: one per part
var _widths = null                 # widths of the points of the copy, as Soft Shadows sets them
var _boxes := []                   # around each segment, for the tiles
var _lines := []                   # [points, half width, closed] of the copy, to see if it overlaps itself
var _content := []                 # to compare it with another one


# Returns false if the nodes are not what this script knows.
func read(nodes: Array, core) -> bool:
	_core = core
	if nodes.size() != 1 or not (nodes[0] is Line2D or nodes[0] is MeshInstance2D):
		return false
	var main = nodes[0]
	parts = [main]
	for child in main.get_children():
		if child is Line2D and "RoundEndShadow" in child.name and not child.is_queued_for_deletion():
			parts.append(child)
	for node in parts:
		var recipe = core.copy_recipe(node.material.shader) if node.material is ShaderMaterial and node.material.shader != null else null
		if recipe == null:
			return false
		# A rounded end must be a shadow as strong as the copy (as Soft Shadows makes them).
		if node != main:
			var tint = node.material.get_shader_param("silhouette_color")
			var strength = main.material.get_shader_param("shadow_strength")
			if node.material.get_shader_param("silhouette") != true or not (tint is Color) or strength == null or abs(tint.a - float(strength)) > 0.002:
				return false
		_recipes.append(recipe)
		var to_main: Transform2D = Transform2D.IDENTITY if node == main else node.transform
		_content += [node.get_instance_id(), to_main, node.material]
		for p in recipe.all:
			_content.append(node.material.get_shader_param(p))
		if node is MeshInstance2D:
			_content += [node.mesh, node.texture]
			_read_mesh(node.mesh, to_main)
		else:
			_content += [hash(node.points), node.width, node.width_curve, node.texture, node.texture_mode, node.gradient, node.default_color, node.antialiased,
				node.joint_mode, node.begin_cap_mode, node.end_cap_mode, node.sharp_limit, node.round_precision, node.get("Super"), node.get("Loop")]
			_read_line(node, to_main, node == main)
	# Grow / Shrink: Soft Shadows gives the copy the widths of the points of the Path.
	var parent = main.get_parent()
	var widths = parent.get("widths") if main is Line2D and parent != null else null
	if widths != null and widths.size() > 0 and main.has_method("set_point_width"):
		var n: int = main.get_point_count()
		if widths.size() == n - 1:
			widths = Array(widths) + [widths[0]]
		elif widths.size() == n - 2:
			widths = [widths[0]] + Array(widths) + [widths[widths.size() - 1]]
		if widths.size() == n:
			_widths = widths
			_content.append(hash(widths))
	var strength = main.material.get_shader_param("shadow_strength")
	var tint = main.material.get_shader_param("shadow_color")
	peak = clamp(float(strength), 0.0, 1.0) if strength != null else 0.0
	color = Color(tint.r, tint.g, tint.b) if tint is Color else Color(0, 0, 0)
	for line in _lines:
		bent = bent or _overlaps_itself(line[0], line[1], line[2])
	return peak > 0.0 and pieces.size() > 0


# Do both look the same? Soft Shadows often makes the same copy again.
func same(other) -> bool:
	return _content == other._content


func _read_line(node, to_main: Transform2D, main: bool) -> void:
	var points: PoolVector2Array = to_main.xform(node.points)
	if points.size() < 2:
		return
	var half: float = node.width * 0.5
	if node.width_curve != null:
		var most := 1.0
		for k in range(11):
			most = max(most, node.width_curve.interpolate(k / 10.0))
		half *= most
	var reach := half
	if node.joint_mode == Line2D.LINE_JOINT_SHARP:
		reach *= max(1.0, node.sharp_limit)
	# The shader may push the copy aside (Bulge).
	if node.material.get_shader_param("bulge_active") == true:
		var push = node.material.get_shader_param("bulge_offset")
		if push is Vector2:
			reach += push.length()
	var closed: bool = node.get("Loop") == true
	for i in range(points.size() - (0 if closed else 1)):
		_add_box(Rect2(points[i], Vector2.ZERO).expand(points[(i + 1) % points.size()]).grow(reach + MARGIN))
	if main:
		_lines.append([points, half, closed])


func _read_mesh(mesh, to_main: Transform2D) -> void:
	if mesh == null:
		return
	for s in range(mesh.get_surface_count()):
		var arrays: Array = mesh.surface_get_arrays(s)
		if not (arrays[Mesh.ARRAY_VERTEX] is PoolVector2Array):
			continue
		var points: PoolVector2Array = to_main.xform(arrays[Mesh.ARRAY_VERTEX])
		var order = arrays[Mesh.ARRAY_INDEX]
		var n: int = order.size() if order != null else points.size()
		for t in range(0, n - 2, 3):
			var a: Vector2 = points[order[t] if order != null else t]
			var b: Vector2 = points[order[t + 1] if order != null else t + 1]
			var c: Vector2 = points[order[t + 2] if order != null else t + 2]
			_add_box(Rect2(a, Vector2.ZERO).expand(b).expand(c).grow(MARGIN))
		# The mesh of Soft Shadows has two points per section, one on each side.
		var middle := PoolVector2Array()
		var half := 0.0
		for i in range(0, points.size() - 1, 2):
			middle.append((points[i] + points[i + 1]) * 0.5)
			half = max(half, points[i].distance_to(points[i + 1]) * 0.5)
		_lines.append([middle, half, false])


# Joined to the last piece if it stays small.
func _add_box(box: Rect2) -> void:
	_boxes.append(box)
	if pieces.size() > 0:
		var both: Rect2 = pieces.back()[0].merge(box)
		if both.size.x <= box.size.x + PIECE and both.size.y <= box.size.y + PIECE:
			pieces.back()[0] = both
			return
	pieces.append([box])


# Does the copy overlap itself: where it turns on a circle smaller than its width, or
# where it comes back near itself?
static func _overlaps_itself(points: PoolVector2Array, half: float, closed: bool) -> bool:
	var n := points.size()
	if n < 3 or half <= 0.0:
		return false
	for i in range(0 if closed else 1, n if closed else n - 1):
		var a: Vector2 = points[i] - points[(i + n - 1) % n]
		var b: Vector2 = points[(i + 1) % n] - points[i]
		var turn: float = abs(a.angle_to(b))
		if turn > 0.02 and (a.length() + b.length()) * 0.5 / turn < half:
			return true
	var along := [0.0]
	for i in range(1, n):
		along.append(along[i - 1] + points[i].distance_to(points[i - 1]))
	var total: float = along[n - 1] + (points[0].distance_to(points[n - 1]) if closed else INF)
	var size := 2.0 * half
	var grid := {}
	for i in range(n - 1):
		var box := Rect2(points[i], Vector2.ZERO).expand(points[i + 1]).grow(half)
		for x in range(int(floor(box.position.x / size)), int(floor(box.end.x / size)) + 1):
			for y in range(int(floor(box.position.y / size)), int(floor(box.end.y / size)) + 1):
				var key := Vector2(x, y)
				if not grid.has(key):
					grid[key] = []
				for j in grid[key]:
					# Parts that are not neighbours along the line.
					if min(along[i] - along[j + 1], total - along[i + 1] + along[j]) > 3.2 * half:
						var c := Geometry.get_closest_points_between_segments_2d(points[i], points[i + 1], points[j], points[j + 1])
						if c[0].distance_to(c[1]) < size:
							return true
				grid[key].append(i)
	return false


# The tiles it touches: position of the tile -> [no runs, not cut straight].
func tiles(tile: float, _margin: float) -> Dictionary:
	var found := {}
	for box in _boxes:
		for x in range(int(floor(box.position.x / tile)), int(floor(box.end.x / tile)) + 1):
			for y in range(int(floor(box.position.y / tile)), int(floor(box.end.y / tile)) + 1):
				found[Vector2(x, y)] = [[[]], false]
	return found


# Draws one tile in the bench. view: [transform, clip] (strip_tiles.gd), room: [corner,
# colour channel], size: its pixels on each side.
func draw(pages, view: Array, room: Array, size: int) -> void:
	var channel: int = room[1]
	# One minus the union starts at 1, and each part multiplies it by one minus its alpha.
	VisualServer.canvas_item_add_rect(pages.new_job(pages.bench, _core.fill_add[channel]), Rect2(room[0], Vector2(size, size)), Color.white)
	if not is_instance_valid(parts[0]):
		return
	if _materials[channel] == null:
		_materials[channel] = []
		for i in range(parts.size()):
			var m := ShaderMaterial.new()
			m.shader = _recipes[i].shader
			for p in _recipes[i].all:
				m.set_shader_param(p, parts[i].material.get_shader_param(p))
			m.set_shader_param("ov_channel", pages.CHANNELS[channel])
			_materials[channel].append(m)
	# Copies of the nodes, inside the bench: Godot draws them like the ones on the map.
	var root = null
	for i in range(parts.size()):
		if not is_instance_valid(parts[i]):
			continue
		var node = parts[i].duplicate(0)
		for child in node.get_children():
			node.remove_child(child)
			child.free()
		for title in ["Super", "Loop"]:
			if parts[i].get(title) != null:
				node.set(title, parts[i].get(title))
		node.name = COPY
		node.z_index = 0
		node.z_as_relative = true
		node.show_behind_parent = false
		node.visible = true
		node.modulate = Color.white
		node.self_modulate = Color.white
		node.material = _materials[channel][i]
		if root == null:
			root = node
			root.transform = Transform2D.IDENTITY
		else:
			root.add_child(node)
	var job: RID = pages.new_job(pages.bench, null, root)
	VisualServer.canvas_item_set_transform(job, view[0])
	VisualServer.canvas_item_set_custom_rect(job, true, view[1])
	VisualServer.canvas_item_set_clip(job, true)
	pages.holder.add_child(root)
	if _widths != null:
		for k in range(_widths.size()):
			root.call("set_point_width", k, _widths[k])
	VisualServer.canvas_item_set_parent(root.get_canvas_item(), job)
	for node in [root] + root.get_children():
		node.call("_update_callback")
