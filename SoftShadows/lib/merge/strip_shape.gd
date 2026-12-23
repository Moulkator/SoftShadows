extends Reference
# The shape of one wall or Path shadow (Simple mode of Soft Shadows).
#
# Soft Shadows builds it as sections across the line, joined two by two, that fade from
# the middle to the sides. Where the line turns or crosses itself, these add up.
# So the shadow is made again like a real one: a hard shape, all in one piece, then
# blurred as much as Soft Shadows fades its sides. Straight parts come out the same,
# and corners and crossings are round and even.
#
# The edge of the hard shape is where the fade is half way. This script reads the
# meshes and gives:
# - layers: the shape, cut in runs of sections. One layer, or two if the sides of the
#   shadow do not have the same width.
# - ends: what the blur would spoil: the rounded ends, the last part of the line before
#   an end, and where it is thin. They are drawn over the rest with the fade of Soft
#   Shadows.
# - pieces: small boxes along the line, to know which tiles and which map cells the
#   shadow touches, without its empty inside.
# All positions are in the coordinates of the first node.

const BOTH := 21                   # points in a section, for the two sides
const SIDE := 11                   # for one side, or a rounded end
const PIECE := 160.0               # size of a piece, along the line
const RUN := 60                    # sections in a run, at most
const THIN := 0.4                  # parts of the line that are too thin for the blur
const LINE := "ss_line"            # on a mesh: the points of the line, one per section
const CELL := 128.0                # to find what is near, see _find_stops


# One mesh of Soft Shadows
class Part:
	var points := PoolVector2Array()
	var colors := PoolColorArray()
	var size := 0                  # points in a section
	var mid := 0                   # the one on the line
	var last := 0                  # the outer one
	var sections := 0
	var joins := 0                 # as many as sections if the line is closed
	var side := ""                 # "Outer", "Inner" or both
	var rounded := false           # a rounded end
	var reach := 0.0               # from the line to the outer points
	var edge := 1.0                # where the fade is half way, 1 = at the outer points
	var softness := 0.0            # width of the fade
	var scale := []                # how wide each section is, 1 = the widest
	var strength := []             # how dark, 1 = the darkest
	var thin := []
	var line := PoolVector2Array() # the line itself: the shadow can be moved sideways
	# Of a shadow on one side, from each section (their number) to the one before:
	var stops := {}                # what to cut off, see _find_stops
	var backs := {}                # the same, if the shadow starts before the line
	var folds := {}                # where they cross and which ends count, or [] if none
	var spills := {}               # what to draw without the blur, see _find_spills
	var longest := 0.0             # between two sections


# From a section to the next one, on the line of a shadow on one side
class Link:
	var part = null
	var n := 0                     # number of the second one
	var from := Vector2.ZERO
	var to := Vector2.ZERO
	var start_from := Vector2.ZERO # the same where its shadow starts
	var start_to := Vector2.ZERO
	var shade := Vector2.ZERO      # on which side of the line the shadow is
	var first := Vector2.ZERO      # where the shadow goes, in both sections
	var last := Vector2.ZERO
	var end_from := Vector2.ZERO   # its outer points
	var end_to := Vector2.ZERO
	var gap := 0.0                 # from the line to the start of the shadow
	var box := Rect2()             # around both


# Triangles to draw. Red / blue = position across the line, from -1 to 1. Blue = width of
# the shadow there: without it, the fade would be wrong where the width changes.
# Slope = how much red changes per unit.
class Mesh2:
	var points := PoolVector2Array()
	var colors := PoolColorArray()
	var slopes := PoolVector2Array()
	var indices := PoolIntArray()
	var only := PoolVector2Array() # if set, nothing is drawn out of this polygon

	# From the middle of a rounded end to two points of its rim.
	func slice(center: Vector2, a: Vector2, b: Vector2, color: Color, stops: Array) -> void:
		var slope := (b - a).tangent()
		var height := slope.dot(a - center)
		if abs(height) < 0.001:
			return
		for p in [center, a, b]:
			points.append(p)
			colors.append(Color(0.0 if p == center else 1.0, color.g, 1.0, color.a))
			slopes.append(slope / height)
		var n := points.size()
		_join(n - 3, n - 2, n - 1, stops)

	func section(left: Vector2, right: Vector2, t_left: float, t_right: float, color: Color, stops := [], fold = null) -> void:
		var across := right - left
		var slope := across * (t_right - t_left) * color.b / max(across.length_squared(), 0.0001)
		points.append(left)
		points.append(right)
		colors.append(Color(t_left * color.b, color.g, color.b, color.a))
		colors.append(Color(t_right * color.b, color.g, color.b, color.a))
		slopes.append(slope)
		slopes.append(slope)
		var n := points.size()
		if n < 4:
			return
		if fold == null:
			_join(n - 4, n - 3, n - 2, stops)
			_join(n - 3, n - 1, n - 2, stops)
		elif fold.size() > 0:
			# They cross: only one side of that point counts.
			points.append(fold[0])
			colors.append((colors[n - 4] + colors[n - 3] + colors[n - 2] + colors[n - 1]) * 0.25)
			slopes.append((slopes[n - 3] + slopes[n - 1]) * 0.5)
			_join(n - fold[1], n - fold[1] + 2, n, stops)
		if points.size() > n:
			# The next section goes with the last two points.
			for i in [n - 2, n - 1]:
				points.append(points[i])
				colors.append(colors[i])
				slopes.append(slopes[i])

	# A triangle, without what lies in some polygons.
	func _join(i: int, j: int, k: int, stops: Array) -> void:
		if stops.size() == 0 and only.size() == 0:
			indices.append_array(PoolIntArray([i, j, k]))
			return
		var a := points[i]
		var b := points[j] - a
		var c := points[k] - a
		var area := b.cross(c)
		if abs(area) < 0.001:
			return
		var left := [PoolVector2Array([a, points[j], points[k]])]
		if only.size() > 0:
			left = Geometry.intersect_polygons_2d(left[0], only)
		for stop in stops:
			var rest := []
			for polygon in left:
				rest += Geometry.clip_polygons_2d(polygon, stop)
			left = rest
		for polygon in left:
			if Geometry.is_polygon_clockwise(polygon):
				continue               # a hole
			var first := points.size()
			for corner in Geometry.triangulate_polygon(polygon) if polygon.size() > 3 else [0, 1, 2]:
				indices.append(first + corner)
			for p in polygon:
				var u: float = (p - a).cross(c) / area
				var v: float = b.cross(p - a) / area
				points.append(p)
				colors.append(colors[i] * (1.0 - u - v) + colors[j] * u + colors[k] * v)
				slopes.append(slopes[i] * (1.0 - u - v) + slopes[j] * u + slopes[k] * v)


class Layer:
	var softness := 0.0
	var one_sided := false
	# [shape, limits, other side]. The limits are all that Soft Shadows covers: the
	# shadow stops there after the blur. The other side is only for one-sided shadows:
	# without it, the blur would also soften them along the line.
	# Green = strength in a shape, softness compared to the softest part in limits.
	var runs := []


var copy := false                  # see copy_shape.gd
var layers := []
# Green = where the fade starts. Alpha = how dark it is inside.
var ends := []
var pieces := []                   # [box, layer, run]. The ends come after the last layer.
var sharp := []                    # boxes where the shadow is cut straight
var cuts := []                     # ends cut straight: [middle, way out of the line, half width]
var limited := false               # its shape is not enough, its limits are needed too
var uneven := false                # its softness changes along the line
var fading := false                # its strength changes along the line
var bent := false                  # more than one straight part
var peak := 0.0                    # the darkest alpha
var color := Color(0, 0, 0)
var softness := 0.0                # width of the widest fade

var _content := []                 # to compare it with another one
var _shape := Mesh2.new()          # the run being made
var _limits := Mesh2.new()
var _other := Mesh2.new()
var _joints := {}                  # side of a shadow -> its line, see _find_stops


# Returns false if the nodes are not what this script knows. Before: the last shape of these
# nodes. If nothing changed, this one is not worked out: see same().
func read(nodes: Array, before = null) -> bool:
	var lines := []
	var caps := []
	var sides := {}
	for node in nodes:
		var part = _part_of(node, nodes[0])
		if part == null:
			return false
		if part.rounded:
			caps.append(part)
		else:
			lines.append(part)
			sides[part.side] = true
	if before != null and same(before):
		return true
	for part in lines:
		_measure(part)
	for side in sides:
		var layer := Layer.new()
		layers.append(layer)
		var parts := []
		for part in lines:
			if part.side == side:
				parts.append(part)
				layer.softness = max(layer.softness, part.softness)
				layer.one_sided = part.size == SIDE
		if layer.one_sided:
			_joints[side] = _find_stops(parts)
		_find_spills(parts, layer.softness, caps)
		for part in parts:
			_read_line(part, layer)
		softness = max(softness, layer.softness)
	for part in lines:
		if part.joins < part.sections:
			_read_end(part, 0, 1, caps)
			_read_end(part, part.sections - 1, -1, caps)
		for n in part.spills:
			_add_spill(part, n)
	for part in caps:
		_read_cap(part)
	if layers.size() == 0:
		return false
	bent = bent or lines.size() > 1
	limited = uneven or caps.size() > 0 or layers[0].one_sided
	return peak > 0.0


# A shadow on one side of the line never goes past the line: where the line comes back, it
# hides what lies behind it. Finds the polygons to cut off, and the sections that cross each
# other: past that point, they are on the wrong side.
func _find_stops(lines: Array) -> Array:
	var joints := []
	var reach := 32.0
	for part in lines:
		reach = max(reach, 2.0 * (part.reach + part.line[0].distance_to(part.points[part.mid])))
	var near := {}                 # cells along the line -> numbers in joints
	for part in lines:
		# The shadow is on the same side all along the line.
		var side := 0.0
		for n in range(1, part.joins + 1):
			side += (part.line[n % part.sections] - part.line[n - 1]).tangent().dot(_across(part, n - 1) + _across(part, n % part.sections))
		for n in range(1, part.joins + 1):
			var joint = _link(part, n, sign(side))
			if joint == null:
				continue
			for cell in _cells_of([joint.from, joint.start_from], [joint.to, joint.start_to]):
				if not near.has(cell):
					near[cell] = []
				near[cell].append(joints.size())
			joints.append(joint)
	var used := {}
	for joint in joints:
		if not joint.part.folds.has(joint.n) or joint.part.folds[joint.n].size() > 0:
			_find_stops_of(joint, joints, near, reach, used)
	for i in used:
		_add_boxes(sharp, joints[i].from, joints[i].start_from, joints[i].to, joints[i].start_to, null)
	return joints


# The line from section n - 1 to section n. Also finds where these two cross each other.
static func _link(part: Part, n: int, side: float):
	var link := Link.new()
	link.part = part
	link.n = n
	link.from = part.line[n - 1]
	link.to = part.line[n % part.sections]
	var way := link.to - link.from
	if way.length() < 0.01:
		return null
	link.shade = way.tangent().normalized() * side
	link.first = _across(part, n - 1).normalized()
	link.last = _across(part, n % part.sections).normalized()
	if link.first == Vector2.ZERO:
		link.first = link.last
	elif link.last == Vector2.ZERO:
		link.last = link.first
	var a: int = (n - 1) * part.size
	var b: int = n % part.sections * part.size
	link.start_from = part.points[a + part.mid]
	link.start_to = part.points[b + part.mid]
	link.end_from = part.points[a + part.last]
	link.end_to = part.points[b + part.last]
	link.gap = min((link.start_from - link.from).dot(link.shade), (link.start_to - link.to).dot(link.shade))
	link.box = Rect2(link.from, Vector2.ZERO).expand(link.to).expand(link.start_from).expand(link.start_to).grow(0.5)
	var start := way.dot(link.start_to - link.start_from) >= 0.0
	var end := way.dot(link.end_to - link.end_from) >= 0.0
	if not start and not end:
		part.folds[n] = []
	elif start != end:
		var cross = Geometry.segment_intersects_segment_2d(link.start_from, link.end_from, link.start_to, link.end_to)
		if cross != null:
			# A little past that point: many of them side by side would leave a small hole.
			var more := (link.first + link.last).normalized() * _overlap(part.softness)
			part.folds[n] = [cross + (more if start else -more), 4 if start else 3]
	return link


# From the start of the shadow to its outer point, in a section.
static func _across(part: Part, i: int) -> Vector2:
	return part.points[i * part.size + part.last] - part.points[i * part.size + part.mid]


# The cells that it touches, from the points of a section to those of the next one.
static func _cells_of(from: Array, to: Array) -> Array:
	var n := 1
	for k in range(from.size()):
		n = int(max(n, ceil(from[k].distance_to(to[k]) / CELL)))
	var cells := {}
	for i in range(n):
		var box := Rect2(from[0].linear_interpolate(to[0], i / float(n)), Vector2.ZERO)
		for k in range(from.size()):
			box = box.expand(from[k].linear_interpolate(to[k], i / float(n))).expand(from[k].linear_interpolate(to[k], (i + 1) / float(n)))
		for cell in _tiles_of(box, CELL):
			cells[cell] = true
	return cells.keys()


# What the other parts of the line hide of the shadow of this one.
func _find_stops_of(joint: Link, joints: Array, near: Dictionary, reach: float, used: Dictionary) -> void:
	var way := (joint.first + joint.last).normalized()
	var aside := way.tangent()
	var low := INF
	var high := -INF
	for p in [joint.start_from, joint.start_to, joint.end_from, joint.end_to]:
		low = min(low, p.dot(aside))
		high = max(high, p.dot(aside))
	var box := joint.box.expand(joint.end_from).expand(joint.end_to)
	var stops := []
	var facing := []               # numbers of the parts that face it
	var same := []                 # the parts in front of it that go the same way
	var seen := {}
	for cell in _cells_of([joint.from, joint.start_from, joint.end_from], [joint.to, joint.start_to, joint.end_to]):
		for i in near.get(cell, []):
			if seen.has(i):
				continue
			seen[i] = true
			var other: Link = joints[i]
			if other == joint or not box.intersects(other.box):
				continue
			var places := [other.from.dot(aside), other.to.dot(aside), other.start_from.dot(aside), other.start_to.dot(aside)]
			if places.max() < low + 0.01 or places.min() > high - 0.01:
				continue
			if other.shade.dot(way) < -0.01:
				facing.append(i)
			elif _ends_between(joint, other):
				# Nothing goes there.
				stops.append(PoolVector2Array([other.from, other.to, other.start_to, other.start_from]))
			elif min((other.from - joint.from).dot(joint.shade), (other.to - joint.from).dot(joint.shade)) > 0.5:
				same.append(other)
	if facing.size() > 0:
		facing.sort()
		var hidden := _hidden_by(facing, joints, joint, reach, used)
		if hidden.size() > 0:
			for other in same:
				# Past a part that goes the same way, it is on the right side of that one.
				if _is_first(other, facing, joints, joint, aside):
					var free := _behind([other.from, other.to], joint, reach)
					var rest := []
					for stop in hidden:
						rest += Geometry.clip_polygons_2d(stop, free) if free.size() > 0 else [stop]
					hidden = rest
			stops += hidden
		if joint.gap < -4.0:
			# Its shadow starts well before the line: it also stops at what is behind.
			var backs := _hidden_by(facing, joints, joint, -reach, used)
			if backs.size() > 0:
				joint.part.backs[joint.n] = backs
	if stops.size() > 0:
		joint.part.stops[joint.n] = stops


# Does the shadow of this joint stop between a part of the line and the start of the shadow
# of that part?
static func _ends_between(joint: Link, other: Link) -> bool:
	if other.gap < 1.0:
		return false
	var least := INF
	for p in [joint.start_from, joint.start_to, joint.end_from, joint.end_to]:
		least = min(least, (p - other.from).dot(other.shade))
	return least > -0.5 and least < other.gap - 0.5


# Seen from this joint, is that part in front of all those that face the joint?
static func _is_first(part: Link, facing: Array, joints: Array, joint: Link, aside: Vector2) -> bool:
	var middle := (part.from + part.to) * 0.5
	var place := middle.dot(aside)
	var far := (middle - joint.from).dot(joint.shade)
	for i in facing:
		var other: Link = joints[i]
		var a := other.from.dot(aside)
		var b := other.to.dot(aside)
		if min(a, b) < place and max(a, b) > place:
			var front := (other.from.linear_interpolate(other.to, (place - a) / (b - a)) - joint.from).dot(joint.shade)
			if front > 0.0 and front < far:
				return false
	return true


# The polygons that these parts of the line hide from the shadow of this joint. Reach is
# negative to look behind the joint.
func _hidden_by(facing: Array, joints: Array, joint: Link, reach: float, used: Dictionary) -> Array:
	var hidden := []
	var chain := []
	var moved := []                # the same, where the shadow of these parts starts
	for i in facing + [-1]:
		var ends := []
		if i >= 0:
			var other: Link = joints[i]
			var a: float = (other.from - joint.from).dot(joint.shade) * sign(reach)
			var b: float = (other.to - joint.from).dot(joint.shade) * sign(reach)
			if max(a, b) < 0.001 or min(a, b) > abs(reach):
				continue
			if reach > 0.0:
				used[i] = true
			for k in [a / (a - b) if a < 0.0 else 0.0, a / (a - b) if b < 0.0 else 1.0]:
				ends.append([other.from.linear_interpolate(other.to, k), other.start_from.linear_interpolate(other.start_to, k)])
		if chain.size() > 0 and (i < 0 or chain.back().distance_to(ends[0][0]) > 0.01):
			# The end of a row of parts.
			var rows := [chain]
			var way := joint.first + joint.last
			if reach > 0.0 and min((moved[0] - chain[0]).dot(way), (moved.back() - chain.back()).dot(way)) < -0.1:
				# Their shadow starts before the line: nothing goes between them either.
				rows += [[chain[0], moved[0]], moved, [moved.back(), chain.back()]]
			for points in rows:
				var polygon := _behind(points, joint, reach)
				if polygon.size() == 0:
					continue
				hidden.append(polygon)
				if reach > 0.0:
					# It is cut straight along its sides.
					var n := polygon.size()
					for side in [[polygon[0], polygon[n - 1]], [polygon[n - 3], polygon[n - 2]]]:
						var far: Vector2 = side[0].linear_interpolate(side[1], 0.25)
						_add_boxes(sharp, side[0], far, side[0], far, null)
			chain = []
			moved = []
		if i >= 0:
			if chain.size() == 0:
				chain.append(ends[0][0])
				moved.append(ends[0][1])
			chain.append(ends[1][0])
			moved.append(ends[1][1])
	return hidden


# What is behind these points, seen from this joint. Empty if they do not hide anything.
static func _behind(points: Array, joint: Link, reach: float) -> PoolVector2Array:
	var along: Vector2 = points.back() - points[0]
	var aside := (joint.first + joint.last).tangent()
	aside *= sign(along.dot(aside))
	var kept := [points[0]]
	for i in range(1, points.size()):
		# Where the line turns, the start of the shadow can go back a little.
		if (points[i] - kept.back()).dot(aside) > 0.0:
			kept.append(points[i])
	if kept.size() < 2:
		return PoolVector2Array()
	# Wide enough for the shadow at both ends of this joint.
	var swap := (joint.last - joint.first).dot(along) * reach < 0.0
	return PoolVector2Array(kept + [kept.back() + (joint.first if swap else joint.last) * reach * 4.0, kept[0] + (joint.last if swap else joint.first) * reach * 4.0])


# The same for a rounded end, seen from the end of the line.
static func _stops_around(eye: Vector2, reach: float, joints: Array) -> Array:
	var stops := []
	for joint in joints:
		var front: float = (eye - joint.from).dot(joint.shade)
		if front < 0.05 or eye.distance_to(Geometry.get_closest_point_to_segment_2d(eye, joint.from, joint.to)) > reach:
			continue
		var times := reach * 2.0 / front
		stops.append(PoolVector2Array([joint.from, joint.to, joint.to + (joint.to - eye) * times, joint.from + (joint.from - eye) * times]))
	return stops


# Do both look the same? Soft Shadows often makes the same meshes again.
func same(other) -> bool:
	return _content == other._content


func _part_of(node, first):
	if not (node is MeshInstance2D) or node.material != null or node.mesh == null or node.mesh.get_surface_count() != 1:
		return null
	var arrays: Array = node.mesh.surface_get_arrays(0)
	if not (arrays[Mesh.ARRAY_VERTEX] is PoolVector2Array) or arrays[Mesh.ARRAY_COLOR] == null or arrays[Mesh.ARRAY_INDEX] == null:
		return null
	var part := Part.new()
	part.points = arrays[Mesh.ARRAY_VERTEX]
	part.colors = arrays[Mesh.ARRAY_COLOR]
	part.rounded = "Cap" in node.name
	part.side = "Outer" if "Outer" in node.name else ("Inner" if "Inner" in node.name else "")
	part.size = BOTH if "Both" in node.name else SIDE
	part.last = part.size - 1
	part.mid = part.size / 2 if part.size == BOTH else 0
	part.sections = part.points.size() / part.size
	part.joins = arrays[Mesh.ARRAY_INDEX].size() / (part.last * 6)
	if part.sections < 2 or part.points.size() % part.size != 0 or arrays[Mesh.ARRAY_INDEX].size() != part.joins * part.last * 6:
		return null
	if part.joins != part.sections - 1 and (part.joins != part.sections or part.rounded):
		return null
	if node.mesh.has_meta(LINE):
		part.line = node.mesh.get_meta(LINE)
	if part.line.size() != part.sections:
		part.line = PoolVector2Array()
		for i in range(part.sections):
			part.line.append(part.points[i * part.size + part.mid])
	if node.transform != first.transform:
		var move: Transform2D = first.transform.affine_inverse() * node.transform
		part.points = move.xform(part.points)
		part.line = move.xform(part.line)
	_content += [part.size, part.joins, hash(part.points), hash(part.colors), hash(part.line)]
	return part


# How wide, how soft and how dark a part is.
func _measure(part: Part) -> void:
	var widest := 0.0
	var best := 0
	for i in range(part.sections):
		var at := i * part.size
		# Soft Shadows makes the sections longer where the line turns.
		var width := part.points[at + part.mid].distance_to(part.points[at + part.last]) / _stretch(part, i)
		var middle := part.colors[at + part.mid]
		part.scale.append(width)
		part.strength.append(middle.a)
		part.reach = max(part.reach, width)
		if i > 0:
			part.longest = max(part.longest, _along(part, i, -1).length())
		if middle.a > peak:
			peak = middle.a
			color = Color(middle.r, middle.g, middle.b)
		if middle.a * width > widest:
			widest = middle.a * width
			best = at
	part.edge = _middle_of_fade(part, best)
	part.softness = 2.0 * (1.0 - part.edge) * part.reach


# How much longer Soft Shadows makes a section because the line turns there.
func _stretch(part: Part, i: int) -> float:
	var closed := part.joins == part.sections
	if not closed and (i == 0 or i == part.sections - 1):
		return 1.0
	var a := part.line[i] - part.line[(i + part.sections - 1) % part.sections]
	var b := part.line[(i + 1) % part.sections] - part.line[i]
	if min(a.length(), b.length()) < 0.3 * max(a.length(), b.length()):
		return 1.0
	return 1.0 / max(cos(a.angle_to(b) * 0.5), 0.5)


# In the section that starts at that point. From 0 on the line to 1 at the outer point.
func _middle_of_fade(part: Part, at: int) -> float:
	var total := 0.0
	for k in range(at + part.mid, at + part.last):
		total += (part.colors[k].a + part.colors[k + 1].a) * 0.5
	return clamp(total / max(part.colors[at + part.mid].a, 0.001) / (part.last - part.mid), 0.05, 1.0)


func _read_line(part: Part, layer: Layer) -> void:
	if part.sections > 2:
		bent = true
	var softest := part.softness / layer.softness if layer.softness > 0.0 else 1.0
	for i in range(part.sections):
		part.scale[i] = part.scale[i] / max(part.reach, 0.001) * softest
		part.strength[i] = part.strength[i] / max(peak, 0.001)
		fading = fading or part.strength[i] < 0.99
		uneven = uneven or part.scale[i] < 0.98
		part.thin.append(part.scale[i] < THIN and layer.softness > 16.0)
	var cuts := _folds(part) if fading else {}
	var first := pieces.size()
	for n in range(part.joins + 1):
		var i := n % part.sections
		var a := part.points[i * part.size]
		var b := part.points[i * part.size + part.last]
		if n > 0:
			var old := (n - 1) * part.size
			if part.thin[n - 1] or part.thin[i]:
				_add_run(layer)
				_add_boxes(sharp, part.points[old], part.points[old + part.last], a, b, null)
			else:
				_add_boxes(pieces, part.points[old], part.points[old + part.last], a, b, [layers.size() - 1, layer.runs.size()], first)
				if layer.one_sided:
					_add_boxes(sharp, part.points[old], part.points[old], a, a, null)
		_add_section(part, i, layer, part.stops.get(n, []) + part.spills.get(n, []), part.backs.get(n, []), part.folds.get(n))
		if n > 0 and n < part.joins and (_shape.points.size() >= 2 * RUN or cuts.has(n)):
			_add_run(layer)
			_add_section(part, i, layer)
	_add_run(layer)


func _add_section(part: Part, i: int, layer: Layer, stops := [], backs := [], fold = null) -> void:
	var a := part.points[i * part.size]
	var b := part.points[i * part.size + part.last]
	var c := part.points[i * part.size + part.mid]
	# A bit more than the shape, to draw its edge smooth.
	var t := 1.0 + 1.5 * max(layer.softness / 16.0, 1.0) / max(part.reach * part.edge, 0.001)
	var out := t * part.edge
	var width := max(part.scale[i], 0.01)
	var look := Color(0, part.strength[i], width)
	if layer.one_sided:
		_shape.section(c, c + (b - c) * out, 0.0, t, look, backs)
		_other.section(c - (b - c) * out, c, -t, 0.0, look, backs)
	else:
		_shape.section(c + (a - c) * out, c + (b - c) * out, -t, t, look)
	_limits.section(a, b, 0.0 if layer.one_sided else -1.0, 1.0, Color(0, part.scale[i], width), stops + backs, fold)


func _add_run(layer: Layer) -> void:
	if _shape.indices.size() > 0:
		layer.runs.append([_shape, _limits, _other])
	_shape = Mesh2.new()
	_limits = Mesh2.new()
	_other = Mesh2.new()


# Sections where a fading shadow folds or turns a lot: there another run starts, and
# where runs overlap the stronger one stays.
func _folds(part: Part) -> Dictionary:
	var cuts := {}
	var start := Vector2.ZERO
	for i in range(1, part.joins):
		var dir := _along(part, i, 1)
		if start == Vector2.ZERO:
			start = _along(part, i - 1, 1)
		if _is_fold(part, i, 1) or _is_fold(part, i, -1) or dir.dot(start) < 0.5 * dir.length() * start.length():
			cuts[i] = true
			start = dir
	return cuts


# From the middle of a section to the next one.
static func _along(part: Part, i: int, step: int) -> Vector2:
	return part.points[(i + step + part.sections) % part.sections * part.size + part.mid] - part.points[i * part.size + part.mid]


# Does the next section cross this one?
static func _is_fold(part: Part, i: int, step: int) -> bool:
	var here := i * part.size
	var next := (i + step + part.sections) % part.sections * part.size
	var front := (part.points[here + part.last] - part.points[here + part.mid]).tangent()
	if front.dot(_along(part, i, step)) < 0.0:
		front = -front
	return front.dot(part.points[next] - part.points[here]) < 0.0 or front.dot(part.points[next + part.last] - part.points[here + part.last]) < 0.0


# Past an end that is cut straight, the blur goes on, and it shows if another part of the line
# runs along that place. Finds what to draw there without the blur. Only for one straight
# part of the line: where it turns or comes back again, the blur is needed.
func _find_spills(parts: Array, width: float, caps: Array) -> void:
	for part in parts:
		if part.joins == part.sections:
			continue
		for i in [0, part.sections - 1]:
			var at: int = i * part.size
			var middle: Vector2 = part.points[at + part.mid]
			var cut: bool = part.scale[i] > THIN * part.reach and part.strength[i] > 0.03 * peak
			for cap in caps:
				cut = cut and cap.points[0].distance_to(middle) >= 1.0
			if not cut:
				continue
			# The last part of the line itself does not count.
			var step := 1 if i == 0 else -1
			var from: int = i
			var done := 0.0
			while done < width and from + step >= 0 and from + step < part.sections:
				done += _along(part, from, step).length()
				from += step
			var way := _along(part, i, step)
			var across: Vector2 = part.points[at + part.last] - middle
			var out := across.tangent().normalized() * width * 0.5
			if out.dot(way) > 0.0:
				out = -out
			var place := PoolVector2Array([middle - across, middle + across, middle + across + out, middle - across + out])
			var center := middle + out * 0.5
			var found := []
			var clear := true
			var first := way.normalized()
			for other in parts:
				var points: PoolVector2Array = other.points
				var far: float = other.longest + 2.0 * other.reach + across.length() + width * 0.25
				var last: int = from if other == part and i > 0 else other.sections - 1
				for n in range(from + 1 if other == part and i == 0 else 1, last + 1):
					var b: int = n * other.size
					if not clear or points[b + other.mid].distance_squared_to(center) > far * far:
						continue
					var a: int = b - other.size
					var covers := Geometry.convex_hull_2d(PoolVector2Array([points[a], points[a + other.last], points[b], points[b + other.last]]))
					if Geometry.intersect_polygons_2d(covers, place).size() == 0:
						continue
					var along := (points[b + other.mid] - points[a + other.mid]).normalized()
					if found.size() == 0:
						clear = abs(along.dot(first)) > 0.7
						first = along
					else:
						clear = along.dot(first) > 0.99 and found.back()[0] == other and found.back()[1] == n - 1
					clear = clear and not _is_fold(other, n, -1)
					found.append([other, n])
			if clear and found.size() > 0:
				for one in found:
					one[0].spills[one[1]] = one[0].spills.get(one[1], []) + [place]
				_add_boxes(sharp, place[0], place[1], place[3], place[2], null)


# From section n - 1 to section n, in the places where the blur must not show.
func _add_spill(part: Part, n: int) -> void:
	for place in part.spills[n]:
		var mesh := Mesh2.new()
		mesh.only = Geometry.offset_polygon_2d(place, _overlap(softness), Geometry.JOIN_MITER)[0]
		_add_fade(mesh, part, n - 1, n, 0.0, 1.0)
		_add_fade(mesh, part, n - 1, n, 1.0, 1.0, Vector2.ZERO, part.folds.get(n))
		_add_end(mesh)


# The last part of a line before one of its ends: the blur makes it too pale there. Also
# the thin part, if the shadow gets wider along the line.
func _read_end(part: Part, i: int, step: int, caps: Array) -> void:
	var here := i * part.size
	var more := 0.0
	for cap in caps:
		if cap.points[0].distance_to(part.points[here + part.mid]) < 1.0:
			# No gap before the rounded end.
			more = 1.5 * max(part.softness / 16.0, 1.0) if _is_round(cap) else 1.5
	if more == 0.0 and part.scale[i] > 0.05 and part.strength[i] > 0.03:
		var a := part.points[here]
		var b := part.points[here + part.last]
		_add_boxes(sharp, a, b, a, b, null)
		var out := (b - a).tangent().normalized()
		cuts.append([(a + b) * 0.5, -out if out.dot(_along(part, i, step)) > 0.0 else out, a.distance_to(b) * 0.5])
	# From "near" to "far", the blur slowly takes over.
	var near := INF
	var far := INF
	if not part.thin[i]:
		if part.softness * part.scale[i] < 1.5 or part.strength[i] < 0.03:
			return
		near = part.softness * part.scale[i] * 0.52 + 1.0
		far = near * 1.35 + 2.0
	var mesh := Mesh2.new()
	if more > 0.0 and part.scale[i] > 0.05:
		var out := (part.points[here + part.last] - part.points[here + part.mid]).tangent().normalized() * more
		_add_fade(mesh, part, i, i + step, 0.0, 1.0, -out if out.dot(_along(part, i, step)) > 0.0 else out)
	_add_fade(mesh, part, i, i + step, 0.0, 1.0)
	var done := 0.0
	while i + step >= 0 and i + step < part.sections and done < far:
		var next := i + step
		var long := _along(part, i, step).length()
		if near == INF and not part.thin[next]:
			near = done + long + part.softness * part.scale[next] * 0.52 + 1.0
			far = near + (near - done - long) * 0.35 + 2.0
		if part.folds.has(int(max(i, next))) or _is_fold(part, i, step) or _is_fold(part, next, -step):
			_add_end(mesh)
			mesh = Mesh2.new()
			if part.thin[i] or part.thin[next]:
				_add_fade(mesh, part, i, next, 0.0, 1.0)
				_add_fade(mesh, part, i, next, 1.0, 1.0)
				_add_end(mesh)
				mesh = Mesh2.new()
			else:
				_add_turn(part, i, next, 1.0 - 0.15 * clamp((done - near) / (far - near), 0.0, 1.0) if near < INF else 1.0)
			_add_fade(mesh, part, i, next, 1.0, 1.0)
		else:
			var at := done
			while at < done + long - 0.001 and at < far:
				var stop := min(at + PIECE, done + long)
				for limit in [near, far]:
					if limit > at + 0.001:
						stop = min(stop, limit)
				at = stop
				var weight := 1.0 - 0.15 * clamp((at - near) / (far - near), 0.0, 1.0) if near < INF else 1.0
				_add_fade(mesh, part, i, next, (at - done) / long, weight)
				if mesh.points[0].distance_to(mesh.points[mesh.points.size() - 1]) > PIECE:
					_add_end(mesh)
					mesh = Mesh2.new()
					_add_fade(mesh, part, i, next, (at - done) / long, weight)
		done += long
		i = next
	_add_end(mesh)


# The line turns near one of its ends: what does not cross itself, on each side of it.
func _add_turn(part: Part, i: int, next: int, weight: float) -> void:
	var n := int(max(i, next))
	var mesh := Mesh2.new()
	if part.size == SIDE:
		if part.folds.has(n):
			_add_fade(mesh, part, i, next, 0.0, weight)
			_add_fade(mesh, part, i, next, 1.0, weight, Vector2.ZERO, part.folds[n])
			_add_end(mesh)
		return
	var a := i * part.size
	var b := next * part.size
	var way := _along(part, i, 1 if next > i else -1)
	var start := -_overlap(softness) / max(part.reach, 0.001)
	for out in [0, part.last]:
		var here := (part.points[a + out] - part.points[a + part.mid]).tangent()
		var there := (part.points[b + out] - part.points[b + part.mid]).tangent()
		var move := part.points[b + out] - part.points[a + out]
		if here.dot(way) * here.dot(move) <= 0.0 or there.dot(way) * there.dot(move) <= 0.0:
			continue
		mesh = Mesh2.new()
		for k in [i, next]:
			var from := part.points[k * part.size + part.mid]
			var to := part.points[k * part.size + out]
			mesh.section(from + (to - from) * start, to, start, 1.0,
				Color(0, clamp(2.0 * part.edge - 1.0, 0.0, 1.0), max(part.scale[k], 0.01), part.strength[k] * peak * weight))
		_add_end(mesh)


# A section between two others (k = 0 to 1), with the fade of Soft Shadows. Shift: moved by.
func _add_fade(mesh: Mesh2, part: Part, i: int, next: int, k: float, weight: float, shift := Vector2.ZERO, fold = null) -> void:
	var a := i * part.size
	var b := next * part.size
	var inside := clamp(k, 0.0, 1.0)
	var look := Color(0, clamp(2.0 * part.edge - 1.0, 0.0, 1.0), max(lerp(part.scale[i], part.scale[next], inside), 0.01),
		lerp(part.strength[i], part.strength[next], inside) * peak * weight)
	var from := part.points[a] + (part.points[b] - part.points[a]) * k
	var to := part.points[a + part.last] + (part.points[b + part.last] - part.points[a + part.last]) * k
	var start := -1.0 if part.size == BOTH else 0.0
	if layers.size() > 1:
		# Two halves: no gap between them.
		start = -_overlap(softness) / max(part.reach, 0.001)
		from += (to - from) * start
	mesh.section(from + shift, to + shift, start, 1.0, look, part.stops.get(int(max(i, next)), []) + part.backs.get(int(max(i, next)), []), fold)


# So that pieces next to each other leave no gap: a bit more than a pixel of a sharp tile.
static func _overlap(softness: float) -> float:
	return 1.5 * clamp(softness / 64.0, 1.0, 4.0)


func _add_end(mesh: Mesh2) -> void:
	if mesh.indices.size() == 0:
		return
	var points := mesh.only if mesh.only.size() > 0 else mesh.points
	var box := Rect2(points[0], Vector2.ZERO)
	for p in points:
		box = box.expand(p)
	pieces.append([box, layers.size(), ends.size()])
	ends.append(mesh)


# False for a rounded end that is nearly flat.
static func _is_round(cap: Part) -> bool:
	var shortest := INF
	var longest := 0.0
	for i in range(cap.last, cap.points.size(), cap.size):
		var far := cap.points[0].distance_to(cap.points[i])
		shortest = min(shortest, far)
		longest = max(longest, far)
	return shortest > 0.3 * longest


func _read_cap(part: Part) -> void:
	var center := part.points[0]
	var first := part.points[part.last]
	var last := part.points[part.points.size() - 1]
	if first.distance_to(center) < 0.5 and last.distance_to(center) < 0.5:
		return
	var look := Color(0, clamp(2.0 * _middle_of_fade(part, 0) - 1.0, 0.0, 1.0), 1, part.colors[0].a)
	var mesh := Mesh2.new()
	var stops := []
	if _joints.size() > 0:
		# The end of its line.
		var eye := center
		for side in _joints:
			for joint in _joints[side]:
				for i in [joint.n - 1, joint.n % joint.part.sections]:
					if joint.part.points[i * joint.part.size].distance_to(center) < 0.1:
						eye = joint.part.line[i]
		var side: String = part.side if _joints.has(part.side) else _joints.keys()[0]
		stops = _stops_around(eye, first.distance_to(eye), _joints[side])
	for i in range(part.last, part.points.size() - part.size, part.size):
		mesh.slice(center, part.points[i], part.points[i + part.size], look, stops)
	if layers.size() > 1:
		# Half of a rounded end: no gap before the other half.
		var turn := _overlap(softness) / max(first.distance_to(center), 1.0)
		if (first - center).cross(part.points[part.last + part.size] - center) > 0.0:
			turn = -turn
		mesh.slice(center, center + (first - center).rotated(turn), first, look, stops)
		mesh.slice(center, last, center + (last - center).rotated(-turn), look, stops)
	_add_end(mesh)
	if mesh.indices.size() > 0 and not _is_round(part):
		sharp.append(pieces.back()[0].grow(1.5))
	elif uneven or (first - center).normalized().dot((last - center).normalized()) > -0.5:
		# Half of a rounded end, for one side of the line: cut straight in the middle.
		_add_boxes(sharp, center, first, center, first, null)
		_add_boxes(sharp, center, last, center, last, null)


# Boxes around what lies between two sections: several if they are far apart. Joined to
# the last one of the list if it goes with the same run and stays small.
static func _add_boxes(list: Array, a0: Vector2, b0: Vector2, a1: Vector2, b1: Vector2, run, first := 0) -> void:
	var n := int(ceil(max(a0.distance_to(a1), b0.distance_to(b1)) / (PIECE * 1.5)))
	for k in range(max(n, 1)):
		var from := k / float(max(n, 1))
		var to := (k + 1) / float(max(n, 1))
		var box := Rect2(a0.linear_interpolate(a1, from), Vector2.ZERO).expand(b0.linear_interpolate(b1, from))
		box = box.expand(a0.linear_interpolate(a1, to)).expand(b0.linear_interpolate(b1, to))
		if run == null:
			list.append(box.grow(1.5))
			continue
		if list.size() > first and list.back()[1] == run[0] and list.back()[2] == run[1]:
			var both: Rect2 = list.back()[0].merge(box)
			if both.size.x <= box.size.x + PIECE and both.size.y <= box.size.y + PIECE:
				list.back()[0] = both
				continue
		list.append([box, run[0], run[1]])


# The tiles it touches: position of the tile -> [runs of each layer then ends, is it cut
# straight there]. Each tile has a margin, and the blur also needs the runs around it.
func tiles(tile: float, margin: float) -> Dictionary:
	var found := {}
	for piece in pieces:
		for at in _tiles_of(piece[0], tile):
			if not found.has(at):
				var runs := []
				for _i in range(layers.size() + 1):
					runs.append([])
				found[at] = [runs, false]
	for piece in pieces:
		var around: float = margin + (layers[piece[1]].softness * 0.5 if piece[1] < layers.size() else 0.0)
		for at in _tiles_of(piece[0].grow(around), tile):
			if found.has(at) and not (piece[2] in found[at][0][piece[1]]):
				found[at][0][piece[1]].append(piece[2])
	for box in sharp:
		for at in _tiles_of(box, tile):
			if found.has(at):
				found[at][1] = true
	return found


static func _tiles_of(box: Rect2, tile: float) -> Array:
	var list := []
	for x in range(int(floor(box.position.x / tile)), int(floor(box.end.x / tile)) + 1):
		for y in range(int(floor(box.position.y / tile)), int(floor(box.end.y / tile)) + 1):
			list.append(Vector2(x, y))
	return list
