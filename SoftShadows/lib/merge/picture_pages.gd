extends Reference
# Big off-screen images (the "pages") in which the shadows are drawn again, as
# small pictures side by side. Each page holds three sets of pictures, one per
# colour channel. The "bench" is one more image, for what is needed only while
# drawing in the pages.
#
# Drawing is done with canvas items that live for two frames (the "jobs"). Godot
# draws the bench, then the pages, then the map, while there are at most 16 views
# (ShadowMerge.gd keeps that order). Past that, it may mix that order: the second
# time, everything is there, and the map waits for it.
#
# Soft Shadows frees some of its views while a wall or a Path is edited. An image of
# such a view has nothing left to show then: drawn, it would fill its whole rectangle.
# So a job that uses one is not drawn again (image_alive).

const PAGE := 4096                 # size of a page in pixels
const MAX_PAGES := 4
const GAP := 2                     # empty pixels around each picture
const HALF := 1024                 # height of half the bench: each frame uses the other one
const CHANNELS := [Color(1, 0, 0), Color(0, 1, 0), Color(0, 0, 1)]


class Picture:
	var key := []
	var users := 0
	var drawn := false
	var settles := 0               # frame from which the map can show it
	var page := 0
	var channel := 0
	var pos := Vector2()
	var size := Vector2()
	var shelf := []
	var x := 0                     # what it takes on its shelf
	var w := 0


class Page:
	var viewport: Viewport
	var used := false
	var shelves := [[], [], []]    # per channel: [y, height, free intervals]
	var bottom := [0, 0, 0]


var pages := []
var bench: Viewport = null
var holder: Node2D = null          # in the bench, for the copies of Paths (copy_shape.gd)

var _main: Viewport = null
var _jobs := []                    # [canvas item, view, already drawn once, [material, texture or node to free], images of views]
var _job_count := 0
var _views := {}                   # image id -> weakref of the view that makes it
var _clear_mats := []              # one per channel, then all channels
var _bench_half := 0
var _bench_used := false           # in this frame
var _bench_idle := 0
var _bench_at := Vector2()         # next free place
var _bench_row := 0.0              # height of the row being filled
var _bench_channel := 0


func setup(main: Viewport, clear_shader: Shader) -> void:
	_main = main
	for c in CHANNELS + [Color(1, 1, 1)]:
		var m := ShaderMaterial.new()
		m.shader = clear_shader
		m.set_shader_param("ov_channel", c)
		_clear_mats.append(m)
	# The bench stays tiny until needed.
	bench = make_viewport("SoftShadowsMergeBench", Vector2(2, 2))
	holder = Node2D.new()
	holder.name = "SoftShadowsMergeCopies"
	bench.add_child(holder)
	# A page gets its view when it is first used: Godot keeps the order of 16 views at most.
	for i in range(MAX_PAGES):
		pages.append(Page.new())


func free_all() -> void:
	for job in _jobs:
		_free_job(job)
	_jobs = []
	_views = {}
	for page in pages:
		if page.viewport != null and is_instance_valid(page.viewport):
			page.viewport.free()
	pages = []
	if bench != null and is_instance_valid(bench):
		bench.free()
	bench = null
	holder = null
	_main = null


# The bench, then the pages in use: the order in which they must be drawn.
func views() -> Array:
	var all := [bench]
	for page in pages:
		if page.viewport != null:
			all.append(page.viewport)
	return all


# Opaque views keep 10 bits per channel, transparent ones only 8.
func make_viewport(title: String, size: Vector2) -> Viewport:
	var v := Viewport.new()
	v.name = title
	v.size = Vector2(2, 2)          # each setting below may make Godot build the image again
	v.usage = Viewport.USAGE_2D_NO_SAMPLING
	v.hdr = false
	v.disable_3d = true
	v.transparent_bg = false
	v.gui_disable_input = true
	v.render_target_v_flip = true
	v.render_target_clear_mode = Viewport.CLEAR_MODE_ONLY_NEXT_FRAME
	v.render_target_update_mode = Viewport.UPDATE_ONCE
	v.world_2d = World2D.new()
	_main.add_child(v)
	v.size = size
	return v


#########################################################################
## Drawing
#########################################################################

func begin_frame() -> void:
	for key in _views.keys():
		if _views[key].get_ref() == null:
			_views.erase(key)
	var kept := []
	for job in _jobs:
		if job[2] or not is_instance_valid(job[1]) or not _all_alive(job[4]):
			_free_job(job)
		else:
			job[2] = true
			job[1].render_target_update_mode = Viewport.UPDATE_ONCE
			kept.append(job)
	_jobs = kept
	_bench_idle = 0 if _bench_used else _bench_idle + 1
	_bench_used = false
	if _bench_idle == 600:
		bench.size = Vector2(2, 2)


# Is another frame needed?
func busy() -> bool:
	return _jobs.size() > 0


# Holds the material and the texture until it is done: Soft Shadows may drop them before.
# A node given as texture is freed with the job. images: the images of views it reads.
func new_job(viewport: Viewport, mat, texture = null, images = null) -> RID:
	var item := VisualServer.canvas_item_create()
	VisualServer.canvas_item_set_parent(item, viewport.world_2d.canvas)
	_job_count += 1
	VisualServer.canvas_item_set_draw_index(item, _job_count)
	if mat != null:
		VisualServer.canvas_item_set_material(item, mat.get_rid())
	_jobs.append([item, viewport, false, [mat, texture], images if images != null else []])
	viewport.render_target_update_mode = Viewport.UPDATE_ONCE
	return item


static func _free_job(job: Array) -> void:
	VisualServer.free_rid(job[0])
	var kept = job[3][1]
	if kept is Object and is_instance_valid(kept) and kept is Node:
		kept.free()


# Canvas item that draws in the page of a picture.
func draw_in(picture, mat, texture = null, images = null) -> RID:
	return new_job(pages[picture.page].viewport, mat, texture, images)


# Has this image something to show? Only the image of a view can lose it: when the view
# is freed. Godot then reads it as fully opaque, and its size as zero.
func image_alive(texture) -> bool:
	if not (texture is ViewportTexture):
		return true
	var key: int = texture.get_instance_id()
	var ref = _views.get(key)
	if ref != null and ref.get_ref() != null:
		return true
	_views.erase(key)
	if _main == null:
		return false
	for view in _main.get_tree().get_nodes_in_group("_viewports"):
		if view.get_texture() == texture:
			_views[key] = weakref(view)
			return true
	return false


func _all_alive(images: Array) -> bool:
	for image in images:
		if not image_alive(image):
			return false
	return true


# Empties a part of a page, in the channel of that picture only. images: those of the
# drawing that follows, which is not done again without them: neither is this.
func clear(picture, rect: Rect2, images = null) -> void:
	VisualServer.canvas_item_add_rect(draw_in(picture, _clear_mats[picture.channel], null, images), rect, Color.white)


# A place in the bench, for this frame only: [corner, colour channel]. Null if it is
# full: try again in the next frame.
func bench_room(size: Vector2):
	if not _bench_used:
		_bench_used = true
		_bench_half = 1 - _bench_half
		_bench_at = Vector2()
		_bench_row = 0.0
		_bench_channel = 0
		if bench.size.x < PAGE:
			bench.size = Vector2(PAGE, 2 * HALF)
			bench.get_texture().flags = Texture.FLAG_FILTER
			bench.render_target_clear_mode = Viewport.CLEAR_MODE_ONLY_NEXT_FRAME
		VisualServer.canvas_item_add_rect(new_job(bench, _clear_mats[3]), Rect2(0, _bench_half * HALF, PAGE, HALF), Color.white)
	if _bench_at.x + size.x > PAGE:
		_bench_at = Vector2(0, _bench_at.y + _bench_row)
		_bench_row = 0.0
	if _bench_at.y + size.y > HALF:
		_bench_at = Vector2()
		_bench_row = 0.0
		_bench_channel += 1
	if _bench_channel > 2:
		return null
	var corner := Vector2(_bench_at.x, _bench_at.y + _bench_half * HALF)
	_bench_at.x += size.x
	_bench_row = max(_bench_row, size.y)
	return [corner, _bench_channel]


#########################################################################
## Room in the pages
#########################################################################

# Starts using one more page. False if all of them are used. Its view comes after
# the map for now: ShadowMerge.gd puts it in its place on the next frame.
func add_page() -> bool:
	for i in range(pages.size()):
		var page = pages[i]
		if not page.used:
			page.used = true
			page.viewport = make_viewport("SoftShadowsMergePage%d" % i, Vector2(PAGE, PAGE))
			page.viewport.get_texture().flags = Texture.FLAG_FILTER
			VisualServer.canvas_item_add_rect(new_job(page.viewport, _clear_mats[3]), Rect2(0, 0, PAGE, PAGE), Color.white)
			return true
	return false


# A free place of that size, or null. Shelves: rows of pictures of about the same
# height, in each channel.
func allocate(size: Vector2):
	var w := int(size.x) + 2 * GAP
	var h := int(size.y) + 2 * GAP
	var shelf_height := int(min(PAGE, ceil(h / 16.0) * 16))
	for strict in [true, false]:
		for p in range(pages.size()):
			var page = pages[p]
			if not page.used:
				continue
			for c in range(3):
				for shelf in page.shelves[c]:
					if shelf[1] < h or shelf[2].size() == 0 or (strict and shelf[1] > shelf_height * 1.25 + 16):
						continue
					for free in shelf[2]:
						if free[1] >= w:
							var picture := _new_picture(p, c, shelf, free[0], w, size)
							free[0] += w
							free[1] -= w
							if free[1] == 0:
								shelf[2].erase(free)
							return picture
				if strict and page.bottom[c] + shelf_height <= PAGE:
					var shelf := [page.bottom[c], shelf_height, []]
					if w < PAGE:
						shelf[2].append([w, PAGE - w])
					page.bottom[c] += shelf_height
					page.shelves[c].append(shelf)
					return _new_picture(p, c, shelf, 0, w, size)
	return null


func give_back(picture) -> void:
	var free: Array = picture.shelf[2]
	free.append([picture.x, picture.w])
	free.sort_custom(self, "_by_x")
	var i := 0
	while i + 1 < free.size():
		if free[i][0] + free[i][1] == free[i + 1][0]:
			free[i][1] += free[i + 1][1]
			free.remove(i + 1)
		else:
			i += 1


static func _by_x(a: Array, b: Array) -> bool:
	return a[0] < b[0]


static func _new_picture(page: int, channel: int, shelf: Array, x: int, w: int, size: Vector2) -> Picture:
	var picture := Picture.new()
	picture.page = page
	picture.channel = channel
	picture.shelf = shelf
	picture.x = x
	picture.w = w
	picture.pos = Vector2(x + GAP, shelf[0] + GAP)
	picture.size = size
	return picture
