@tool
class_name GDScriptLSPService
extends Node

## One shared service per scene tree. This script has no AddonLib dependencies.
const SCRIPT_PATH := "res://addons/_lib/gdscript_lsp/service.gd"
var native: Object
var _buffers: Dictionary = {}
var _edits: Dictionary = {} # edit instance id -> buffer keys sharing its signal connections
var _revision := 0
var _changed_paths: Dictionary = {}
var _rescan_pending := false
var _disk_scan_queued := false

static func available() -> bool:
	return ClassDB.class_exists(&"GDScriptLanguageService")

static func get_instance() -> Node:
	if not available():
		return null
	var tree := Engine.get_main_loop() as SceneTree
	if tree == null:
		return null
	var parent: Node = tree.root
	if Engine.is_editor_hint():
		var editor: Node
		for child in tree.root.get_children():
			if child.get_class() == "EditorNode" or child.name == &"EditorNode":
				editor = child
				break
		if editor == null:
			return null
		parent = editor.get_node_or_null("EditorSingletons")
		if parent == null:
			parent = Node.new()
			parent.name = &"EditorSingletons"
			editor.add_child(parent)
	var service := parent.get_node_or_null("GDScriptLSPService")
	if service == null:
		service = load(SCRIPT_PATH).new()
		service.name = &"GDScriptLSPService"
		parent.add_child(service)
	return service

func _ready() -> void:
	native = ClassDB.instantiate(&"GDScriptLanguageService")
	# Explicit so the native default directory never has to match where the addon is installed.
	# The running engine's version picks the bundled API for that Godot release.
	native.open_workspace(ProjectSettings.globalize_path("res://"), {
		"native_api_dir": SCRIPT_PATH.get_base_dir().path_join("data"),
		"godot_version": Engine.get_version_info(),
	})
	if Engine.is_editor_hint():
		var filesystem := EditorInterface.get_resource_filesystem()
		filesystem.resources_reload.connect(_refresh_files)
		filesystem.resources_reimported.connect(_refresh_files)
		filesystem.filesystem_changed.connect(_queue_disk_scan)

func acquire(edit: TextEdit, script_path: String) -> String:
	var key := "%s:%s" % [edit.get_instance_id(), script_path]
	if _buffers.has(key):
		_buffers[key].users += 1
		return key
	var uri := script_path
	if uri.is_empty() or uri.contains("::"):
		uri = "untitled:gdscript-lsp/%s" % key
	var edit_id := edit.get_instance_id()
	_buffers[key] = {"edit": weakref(edit), "edit_id": edit_id, "uri": uri, "users": 1,
		"version": -1, "revision": -1, "source": "", "initialized": false}
	# Godot ignores bound values when comparing callables, so one edit gets one connection
	# per signal; a rename adds a second key for the same edit while the old one is held.
	if not _edits.has(edit_id):
		_edits[edit_id] = []
		edit.text_changed.connect(_changed.bind(edit_id))
		edit.text_set.connect(_replaced.bind(edit_id))
		edit.tree_exiting.connect(_editor_exiting.bind(edit_id))
	_edits[edit_id].append(key)
	sync_buffer(key)
	return key

func _changed(edit_id: int) -> void:
	for key: String in _edits.get(edit_id, []).duplicate():
		sync_buffer(key)

func _replaced(edit_id: int) -> void:
	for key: String in _edits.get(edit_id, []).duplicate():
		sync_buffer(key, true)

# reparent() also fires tree_exiting (script_tabs moves the CodeEdit on every tab switch),
# so only discard once the edit is freed or still out of the tree.
func _editor_exiting(edit_id: int) -> void:
	_check_editor_left.call_deferred(edit_id)

func _check_editor_left(edit_id: int) -> void:
	var edit := instance_from_id(edit_id) as TextEdit
	if is_instance_valid(edit) and edit.is_inside_tree():
		return
	for key: String in _edits.get(edit_id, []).duplicate():
		_discard(key)

func sync_buffer(key: String, force := false) -> int:
	if not _buffers.has(key):
		return -1
	var record: Dictionary = _buffers[key]
	var edit: TextEdit = record.edit.get_ref()
	if not is_instance_valid(edit):
		_discard(key)
		return -1
	var version := edit.get_version()
	if not force and record.initialized and record.version == version:
		return record.revision
	var source := edit.text
	record.version = version
	if record.initialized and record.source == source:
		return record.revision
	_revision += 1
	record.revision = _revision
	record.source = source
	record.initialized = true
	native.update_document(record.uri, source, _revision)
	return _revision

func get_document(key: String) -> Object:
	if not _buffers.has(key):
		return null
	return native.document(_buffers[key].uri)

## Current disk structure, with open editor buffers taking precedence. Changed disk content
## repairs the native index; unchanged reads register no buffer and schedule no indexing.
## `text` is a fallback only when the native service has no workspace.
func get_disk_document(script_path: String, text := "") -> Object:
	if not is_instance_valid(native) or script_path.is_empty() or script_path.contains("::"):
		return null
	if not native.has_method(&"document_for_path"):
		return null
	return native.document_for_path(script_path, text)

func get_uri(key: String) -> String:
	return _buffers.get(key, {}).get("uri", "")

func release(key: String) -> void:
	if not _buffers.has(key):
		return
	_buffers[key].users -= 1
	if _buffers[key].users <= 0:
		_discard(key)

func _discard(key: String) -> void:
	if not _buffers.has(key):
		return
	var record: Dictionary = _buffers[key]
	var edit_id: int = record.edit_id
	var keys: Array = _edits.get(edit_id, [])
	keys.erase(key)
	if keys.is_empty():
		_edits.erase(edit_id)
		var edit: TextEdit = record.edit.get_ref()
		if is_instance_valid(edit):
			for pair in [[edit.text_changed, _changed.bind(edit_id)], [edit.text_set, _replaced.bind(edit_id)],
				[edit.tree_exiting, _editor_exiting.bind(edit_id)]]:
				if pair[0].is_connected(pair[1]):
					pair[0].disconnect(pair[1])
	_buffers.erase(key)
	for other: Dictionary in _buffers.values():
		if other.uri == record.uri:
			return
	native.close_document(record.uri)

func _refresh_files(paths: PackedStringArray) -> void:
	var relevant := PackedStringArray()
	for path: String in paths:
		if path.ends_with(".gd") or path.ends_with(".gd.uid") or path == "res://project.godot":
			_changed_paths[path] = true
			relevant.append(path)
	if relevant.is_empty():
		return
	if native.has_method(&"invalidate_files"):
		native.invalidate_files(relevant)
	_schedule_refresh()

func _queue_disk_scan() -> void:
	_rescan_pending = true
	_schedule_refresh()

func _schedule_refresh() -> void:
	if _disk_scan_queued:
		return
	_disk_scan_queued = true
	get_tree().create_timer(0.1).timeout.connect(_refresh_changed_sources)

func _refresh_changed_sources() -> void:
	_disk_scan_queued = false
	if not is_instance_valid(native):
		return
	var paths := PackedStringArray(_changed_paths.keys())
	var scan := _rescan_pending or paths.is_empty()
	_changed_paths.clear()
	_rescan_pending = false
	if native.has_method(&"request_disk_scan"):
		native.refresh_files(paths, scan)
	elif not paths.is_empty():
		native.refresh_files(paths)

func _exit_tree() -> void:
	for key: String in _buffers.keys():
		_discard(key)
	native = null

static func utf16_column(line: String, character_column: int) -> int:
	var result := 0
	for index in range(mini(character_column, line.length())):
		result += 2 if line.unicode_at(index) > 0xffff else 1
	return result
