extends Node2D
# Child of one Soft Shadows sprite. Tells the core when that sprite moves, is
# shown or hidden, or leaves the map, so nothing has to be polled for it.

var core = null
var id := -1


func _ready() -> void:
	set_notify_transform(true)


func _notification(what: int) -> void:
	if core == null:
		return
	if what == NOTIFICATION_TRANSFORM_CHANGED:
		# Godot tells the next change only once this one has been read.
		get_global_transform()
		core.on_moved(id)
	elif what == NOTIFICATION_VISIBILITY_CHANGED:
		core.on_moved(id)
	elif what == NOTIFICATION_EXIT_TREE:
		core.on_removed(id)
