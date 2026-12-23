extends Reference
# The tiles of one wall or Path shadow: small pictures in the pages, only where the
# shadow is, and their corners on the map.
#
# A tile is made in three steps: its hard shape on the bench (strip.shader), the blurred
# one in a page (soften.shader), then the ends of the line over it (strip.shader).
# For the copy of a Path (copy_shape.gd), the copy is drawn on the bench, then put as it is
# in the page.

enum {READY, LATER, FULL}
# What is drawn with strip.shader (its ov_use)
enum {HARD, COVER, NEAR, SOFT, FADE}

const TILE := 256.0                # size of a tile, in the coordinates of the line
const MAX_PIXELS := 900            # of a tile, along one side

var shape = null                   # strip_shape.gd
var rect := Rect2()                # the tiles it covers, empty ones included
var tile := TILE
var columns := 0
var rows := 0
var step := 1.0                    # step used to measure the direction of its fade
var table := 0                     # place of its tiles in the "lists" image
var corners := []                  # four per tile, in the coordinates of the line

var _core = null
var _pages = null
var _tiles := {}                   # position -> [runs of each layer, is it cut straight there]
var _kinds := []                   # [pixels, margin around them], blurred tiles then sharp ones
var _blocks := []                  # [picture, pixels of a place in it, number of places]
var _places := []                  # [position, picture, corner, kind]
var _done := 0                     # how many of them are drawn
var _table_room := 0


func _init(core, pages) -> void:
	_core = core
	_pages = pages


func set_shape(new_shape) -> void:
	shape = new_shape
	# The blurred side takes 16 pixels, a straight cut needs more.
	var pixel := max(1.0, shape.softness / 16.0)
	step = clamp(shape.softness / 13.0, pixel, 2.0 * pixel)
	tile = TILE
	while tile < 64.0 * pixel:
		tile *= 2.0
	while true:
		_tiles = shape.tiles(tile, step + 5.0 * pixel)
		var first: Vector2 = _tiles.keys()[0]
		var last := first
		for at in _tiles:
			first = Vector2(min(first.x, at.x), min(first.y, at.y))
			last = Vector2(max(last.x, at.x), max(last.y, at.y))
		columns = int(last.x - first.x) + 1
		rows = int(last.y - first.y) + 1
		rect = Rect2(first * tile, Vector2(columns, rows) * tile)
		if columns * rows <= 4096:
			break
		tile *= 2.0
	_kinds = []
	for size in [pixel, clamp(pixel / 4.0, 1.0, 4.0)]:
		var n := int(min(ceil(tile / size), MAX_PIXELS))
		_kinds.append([n, int(ceil(step * n / tile)) + 1])
	_places = []


# READY, LATER if it needs another frame, FULL if there is no room left in the pages.
func make() -> int:
	if _places.size() == 0 and not _find_places():
		return FULL
	if _done == 0:
		for block in _blocks:
			_pages.clear(block[0], Rect2(block[0].pos, block[0].size))
	var quads := {}
	var first := _done
	while _done < _places.size() and _draw_shape(_places[_done], quads):
		_done += 1
	if first > 0:
		# Each drawing is done in two frames in a row (picture_pages.gd): so is the clearing
		# of these tiles, or their shadow would be added twice. The one of the blocks came
		# with the first tiles.
		for i in range(first, _done):
			var size: int = _places[i][3][0] + 2 * _places[i][3][1]
			_pages.clear(_places[i][1], Rect2(_places[i][2], Vector2(size, size)))
	for key in quads:
		_soften(quads[key])
	for i in range(first, _done):
		_draw_ends(_places[i])
	return READY if _done == _places.size() else LATER


func release() -> void:
	for block in _blocks:
		_pages.give_back(block[0])
	_blocks = []
	_places = []
	_core.give_room(table, _table_room)
	_table_room = 0


func has_room() -> bool:
	return _blocks.size() > 0


# Finds a place in the pages for each tile and writes them in the "lists" image.
func _find_places() -> bool:
	var counts := {}               # pixels of a place -> number of tiles
	for at in _tiles:
		var size: int = _size_of(at)
		counts[size] = counts.get(size, 0) + 1
	# Keep the places it had if there are enough of them, and not too many.
	var room := {}
	for block in _blocks:
		room[block[1]] = room.get(block[1], 0) + block[2]
	var keep := room.size() == counts.size()
	for size in counts:
		keep = keep and room.get(size, 0) >= counts[size] and room.get(size, 0) <= counts[size] * 2 + 8
	if not keep:
		release()
		for size in counts:
			var left: int = counts[size]
			while left > 0:
				var n := int(min(min(left, 8), (_pages.PAGE - 2 * _pages.GAP) / size))
				var picture = _core.allocate(Vector2(n * size, size))
				if picture == null:
					release()
					return false
				_blocks.append([picture, size, n])
				left -= n
	var free := {}                 # pixels of a place -> [picture, corner] still free
	for block in _blocks:
		if not free.has(block[1]):
			free[block[1]] = []
		for k in range(block[2]):
			free[block[1]].append([block[0], block[0].pos + Vector2(k * block[1], 0)])

	_done = 0
	var first: Vector2 = (rect.position / tile).round()
	var cells := []
	cells.resize(columns * rows)
	var points := []
	for at in _tiles:
		var kind: Array = _kinds[int(_tiles[at][1])]
		var place: Array = free[_size_of(at)].pop_back()
		_places.append([at, place[0], place[1], kind])
		var inside: Vector2 = (place[1] + Vector2(kind[1], kind[1])) / _pages.PAGE
		cells[int((at.y - first.y) * columns + at.x - first.x)] = Color(inside.x, inside.y, kind[0] / float(_pages.PAGE), place[0].page * 3 + place[0].channel)
		points += [at * tile, (at + Vector2(1, 0)) * tile, (at + Vector2(1, 1)) * tile, (at + Vector2(0, 1)) * tile]
	_core.give_room(table, _table_room)
	_table_room = _core.room_for(cells.size())
	table = _core.take_room(_table_room)
	_core.write_tiles(table, cells)
	corners = points
	return true


func _size_of(at: Vector2) -> int:
	var kind: Array = _kinds[int(_tiles[at][1])]
	return kind[0] + 2 * kind[1]


# Draws what a tile needs on the bench: the hard shape, and where the shadow stops.
# False if there is no room left there.
func _draw_shape(place: Array, quads: Dictionary) -> bool:
	var at: Vector2 = place[0]
	var kind: Array = place[3]
	var pixel: float = tile / _kinds[0][0]
	var scale: float = tile / kind[0] / pixel
	var size: int = kind[0] + 2 * kind[1]
	if shape.copy:
		var room = _pages.bench_room(Vector2(size, size))
		if room == null:
			return false
		shape.draw(_pages, _view(at, room[0], size, kind[1], pixel), room, size)
		_add_quad(quads, 0, place[1], place[2], room[0], size, 1.0, Color(0, 0, room[1], -1), Vector2.ZERO)
		return true
	var limited: bool = shape.limited or _tiles[at][1]
	# All its room first: a tile is drawn whole, or not at all in this frame.
	var rooms := []
	for l in range(shape.layers.size()):
		if _tiles[at][0][l].size() == 0:
			continue
		# The blur reads around the tile.
		var margin := int(ceil(kind[1] * scale) + ceil(shape.layers[l].softness * 0.5 / pixel)) + 2
		var all: int = _kinds[0][0] + 2 * margin
		var room = _pages.bench_room(Vector2(all, all))
		var limits = _pages.bench_room(Vector2(size * 2 if shape.uneven else size, size)) if limited else null
		if room == null or (limited and limits == null):
			return false
		rooms.append([l, margin, all, room, limits])
	for found in rooms:
		var l: int = found[0]
		var margin: int = found[1]
		var all: int = found[2]
		var room: Array = found[3]
		var limits = found[4]
		var runs := []
		for i in _tiles[at][0][l]:
			runs.append(shape.layers[l].runs[i])
		var view := _view(at, room[0], all, margin, pixel)
		if shape.layers[l].one_sided:
			# The other side, except where the shadow itself goes.
			_draw_runs(runs, 2, HARD, view, room[1])
			_draw_runs(runs, 1, COVER, view, room[1], true)
		_draw_runs(runs, 0, HARD, view, room[1])
		if limited:
			view = _view(at, limits[0], size, kind[1], tile / kind[0])
			_draw_runs(runs, 1, NEAR if shape.uneven else COVER, view, limits[1])
			if shape.uneven:
				view = _view(at, limits[0] + Vector2(size, 0), size, kind[1], tile / kind[0])
				_draw_runs(runs, 1, SOFT, view, limits[1])
		var code: int = room[1] + (4 * size if shape.uneven else 0)
		_add_quad(quads, l, place[1], place[2], room[0] + Vector2(1, 1) * (margin - kind[1] * scale), size, scale,
			Color(limits[0].x, limits[0].y, code, limits[1]) if limited else Color(0, 0, code, -1), Vector2(1, 1) if limited else Vector2.ZERO)
	return true


# One quad to blur from the bench to a tile: corner in the page, corner in the bench, size,
# what the colour tells soften.shader (its red and green move with the corners by step).
static func _add_quad(quads: Dictionary, layer: int, picture, corner: Vector2, from: Vector2, size: int, scale: float, look: Color, step: Vector2) -> void:
	var key: int = layer * 100 + picture.page * 3 + picture.channel
	if not quads.has(key):
		quads[key] = [layer, picture, [], [], []]
	for k in [Vector2(0, 0), Vector2(1, 0), Vector2(1, 1), Vector2(0, 1)]:
		quads[key][2].append(corner + k * size)
		quads[key][3].append(from + k * size * scale)
		quads[key][4].append(Color(look.r + k.x * size * step.x, look.g + k.y * size * step.y, look.b, look.a))


# How to draw a tile in a picture that starts at that corner: [transform, clip].
func _view(at: Vector2, corner: Vector2, size: int, margin: int, pixel: float) -> Array:
	var from := at * tile - Vector2(margin, margin) * pixel
	return [Transform2D(Vector2(1.0 / pixel, 0), Vector2(0, 1.0 / pixel), corner - from / pixel), Rect2(from, Vector2(size, size) * pixel)]


# which: 0 for the shape, 1 for its limits, 2 for its other side.
func _draw_runs(runs: Array, which: int, use: int, view: Array, channel: int, less := false) -> void:
	# Where a shadow that fades along the line overlaps itself, the stronger part stays.
	var stronger: bool = shape.fading and use == HARD
	var job = null
	for i in range(runs.size()):
		for mats in [_core.strip_sub, _core.strip_add] if stronger and i > 0 else [_core.strip_sub if less else _core.strip_add]:
			if job == null or stronger:
				job = _new_job(_pages.bench, view, mats[use][channel])
			_add_mesh(job, runs[i][which])


func _new_job(viewport: Viewport, view: Array, mat) -> RID:
	var job: RID = _pages.new_job(viewport, mat)
	VisualServer.canvas_item_set_transform(job, view[0])
	VisualServer.canvas_item_set_custom_rect(job, true, view[1])
	VisualServer.canvas_item_set_clip(job, true)
	return job


static func _add_mesh(job: RID, mesh) -> void:
	VisualServer.canvas_item_add_triangle_array(job, mesh.indices, mesh.points, mesh.colors, mesh.slopes)


# Blurs the shapes from the bench to their tiles, all those of one channel of a page.
func _soften(quads: Array) -> void:
	for shader in [_core.soften_add] if quads[0] == 0 else [_core.soften_sub, _core.soften_add]:
		var m := ShaderMaterial.new()
		m.shader = shader
		m.set_shader_param("ov_channel", _pages.CHANNELS[quads[1].channel])
		m.set_shader_param("ov_radius", 0.0 if shape.copy else shape.layers[quads[0]].softness * 0.5 * _kinds[0][0] / tile)
		m.set_shader_param("ov_peak", shape.peak)
		m.set_shader_param("ov_invert", shape.copy)
		add_quads(_pages.draw_in(quads[1], m), quads[2], quads[3], quads[4])


# What the blur spoils, with its exact fade. Where it overlaps the rest, the darker one
# stays.
func _draw_ends(place: Array) -> void:
	var picture = place[1]
	var view := _view(place[0], place[2], place[3][0] + 2 * place[3][1], place[3][1], tile / place[3][0])
	for i in _tiles[place[0]][0][shape.layers.size()]:
		for mats in [_core.strip_sub, _core.strip_add]:
			_add_mesh(_new_job(_pages.pages[picture.page].viewport, view, mats[FADE][picture.channel]), shape.ends[i])


# Four points per quad. Godot limits what it draws at once.
static func add_quads(to: RID, points: Array, uvs: Array, colors := []) -> void:
	for first in range(0, points.size(), 2000):
		var last := int(min(first + 2000, points.size())) - 1
		var indices := PoolIntArray()
		for i in range(0, last - first, 4):
			indices.append_array(PoolIntArray([i, i + 1, i + 2, i, i + 2, i + 3]))
		VisualServer.canvas_item_add_triangle_array(to, indices, PoolVector2Array(points.slice(first, last)),
			PoolColorArray(colors.slice(first, last)) if colors.size() > 0 else PoolColorArray([Color.white]),
			PoolVector2Array(uvs.slice(first, last)) if uvs.size() > 0 else PoolVector2Array())
