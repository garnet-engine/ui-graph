# Garnet UI Graph

`garnet-ui-graph` is the node-graph foundation for Garnet's editor modes
(Texture Lab, Materials, Generators, Logic, AI, Audio, Narrative, VFX). It
has two layers:

- **The model** (`require "garnet-ui-graph/model"`, standard library only):
  a node-type registry with typed ports, connection rules, a graph document
  edited only through typed, invertible JSON operations, a clipboard, an
  undo history and JSON Schemas. Importers and runtimes can use it without
  the UI.
- **The widget** (`require "garnet-ui-graph"`): `GraphEditor`, a node-graph
  canvas on `garnet-ui`, and `GraphTestDriver` (`require
  "garnet-ui-graph/testing"`) for specs.

Nothing in the shard is global. Each graph kind builds its own `Registry`
and passes it to every `Graph`, so several editors and headless worlds can
run in one process.

## Registry and types

```crystal
types = UIGraph::TypeSystem.new
  .allow_conversion("float", "vec3")          # implicit conversion, recorded on the edge check
registry = UIGraph::Registry.new("matgraph", types: types, cycles: :forbid)
registry.register(UIGraph::NodeType.new("multiply", "Multiply", [
  UIGraph::PortSpec.input("a", "float"),
  UIGraph::PortSpec.input("b", "float", required: true),
  UIGraph::PortSpec.output("out", "float"),
], category: "Math", keywords: ["times"], properties: {"clamp" => JSON::Any.new(false)}))
```

- Ports have a direction, a data type (`any` matches everything), and a
  multiplicity. Inputs take one edge by default and outputs any number; a
  `Single` port replaces its edge on connect, which makes exec pins work.
- `CyclePolicy` is set per graph kind: `Forbid` (materials, textures),
  `Allow`, or `ThroughBreakers`, where every cycle must pass through a node
  type marked `cycle_breaker: true` (a Logic `delay`).
- A built-in `reroute` node type (passthrough `any` ports that take the type
  of whatever they connect to) is registered unless `reroute: false`.
- `Registry#search(query, from)` does fuzzy search over titles, ids,
  categories and keywords. With `from: {data_type, direction}` it returns
  only types with a port that accepts the dragged wire, exact matches first,
  and names that port.

## Graph documents

```crystal
graph = UIGraph::Graph.parse(registry, File.read("bark.matgraph.json"))
inverse = graph.apply_json(JSON.parse(<<-JSON).as_a)
  [
    {"op": "add_node", "id": "n7", "type": "multiply", "position": [420, 180]},
    {"op": "connect", "from": ["n3", "out"], "to": "n7.a"},
    {"op": "set_property", "node": "n7", "name": "b", "value": 2.0}
  ]
  JSON
graph.revision        # advances once per applied batch
graph.apply_json(inverse)  # back to the original tree
```

The tree is `{"nodes": {id: {type, position, title?, properties?}},
"edges": [{"from": [node, port], "to": [node, port]}], "groups": {id:
{title, rect, color?, nodes}}, "comments": {id: {text, rect, color?}}}`.
`#tree` sorts everything by id, so a batch followed by its inverse gives an
identical tree. Ports are written `["node", "port"]` and also accepted as
`"node.port"`.

Operations (`Operation.from_json`, `Schema.operations`): `add_node`,
`remove_node`, `move_nodes`, `connect`, `disconnect`, `set_property`,
`set_title`, `group`, `ungroup`, `update_group`, `add_comment`,
`remove_comment`, `update_comment`.

- `Graph#apply` is atomic. If any operation fails, the operations before it
  are rolled back and an `Error` is raised with a stable `code`
  (`unknown_node`, `type_mismatch`, `cycle`, `duplicate_id`,
  `revision_conflict`, …) and the `path` of the failing operation. Pass
  `expected_revision:` to guard against concurrent edits.
- `remove_node` takes the node's edges and group memberships with it, and
  its inverse (`add_node` with `edges` and `groups`) restores them.
- `connect` into an occupied single port replaces the old edge; its inverse
  disconnects the new edge and reconnects the old one.

Queries: `check_connection(from, to)` (`ConnectionCheck` with `ok?`, a
`code`, the `conversion` an implicit conversion needs, and the edges it
`replaces`), `effective_type`, `validate` (unknown node types, ports and
nodes, type mismatches, too many edges on a single port, required inputs
with neither an edge nor an inline property, forbidden cycles),
`topological_order` (deterministic; edges leaving cycle breakers are
ignored), `upstream` and `downstream` (what to re-evaluate when a node
changes), and `unique_id`.

`Clipboard.copy` and `Clipboard.paste` turn a selection into text and back
into `add_node`/`connect`/`add_comment` operations with fresh ids. `History`
keeps undo and redo stacks of inverse batches for hosts that don't use a
`SceneData::AssetDocument`.

### Backing an `AssetDocument`

The model doesn't depend on `garnet-scene-data`. A mode wraps a graph in
its own document class:

```crystal
class MaterialGraphDocument < SceneData::AssetDocument
  def initialize(@graph : UIGraph::Graph)
    @history = UIGraph::History.new(@graph)
  end

  def kind : String
    "material_graph"
  end

  def revision : UInt64
    @graph.revision
  end

  def tree : JSON::Any
    @graph.tree   # merge the mode's own fields (parameters, domain) here
  end

  def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
    parsed = operations.map { |op| UIGraph::Operation.from_json(op) }
    @history.apply(parsed, expected_revision).map { |op| JSON.parse(op.to_json) }
  rescue error : UIGraph::Error
    # SceneData::Error accepts only its own codes; keep the graph code in the message.
    code = SceneData::Error::CODES.has_key?(error.code) ? error.code : "invalid"
    raise SceneData::Error.new("#{error.code}: #{error.message}", code: code, path: error.path)
  end

  def validate : Nil
    @graph.validate!
  end

  delegate undo, redo, can_undo?, can_redo?, to: @history
end
```

Its `DocumentType` returns `UIGraph::Schema.document(registry)` and
`UIGraph::Schema.operations`. A mode with extra operations
(`expose_parameter`, `set_domain`) handles those itself and passes the
graph operations through.

## The editor widget

```crystal
editor = UIGraph::GraphEditor.new(graph, font_family)
editor.on_edit = ->(ops : Array(UIGraph::Operation)) { document_apply(ops); nil }
editor.on_activate = ->(id : String) { inspector.show(id); nil }
editor.on_undo = -> { document.undo; nil }
editor.on_redo = -> { document.redo; nil }
editor.node_preview = ->(node : UIGraph::Node) { thumbnails[node.id]? }
editor.preview_height = 64.0
dock_panel_content << editor.entity

# every frame, before layout:
editor.selection_modifier = shift_held
editor.zoom_modifier = command_held
editor.sync
```

- **Edits are operations.** Each gesture produces one batch for `on_edit`,
  and the host applies it, through its own undo history or document.
  Without `on_edit`, the editor applies batches to the graph itself. The
  editor never keeps undo state.
- **Pull-based.** Painting and hit testing read the graph every frame. The
  editor checks `Graph#revision`, its view revision and
  `Selection#revision`. Hosts poll `editor.selection` and its `revision` for
  an inspector, and `node_highlight` is called each frame for live
  debugging.
- **Canvas.** Wheel to pan, the wheel with `zoom_modifier` to zoom about the
  pointer, and drag with `pan_modifier` to pan. `frame_all`,
  `frame_selection` and a clickable minimap are also available.
- **Nodes and wires.** Nodes have colored port pins and bezier edges colored
  by type. Drag from a pin to connect, with live feedback: compatible pins
  get a green ring, pins needing a conversion an amber one, and a refused
  target turns the wire red (`wire_feedback`). Dropping on a node body
  connects to its first compatible port. Dragging from a connected input
  picks up its wire to move or remove it. Dropping a wire on empty canvas
  opens search filtered by the port's type, and accepting a result connects
  it.
- **Selection.** Click to select, add with `selection_modifier`, box-select
  by dragging on empty canvas, and drag to move the whole selection as one
  `move_nodes` (snapped when `snap > 0`). Click an edge to select it, and
  double-click an edge to insert a reroute.
- **Groups and comments.** `group_selection` adds a frame around the
  selected nodes. Dragging a frame's header moves its members, and its
  corner resizes it. `add_comment` adds a sticky note.
- **Keyboard.** The canvas takes focus and implements
  `UI::TextInputHandler`. Delete and Backspace delete. Select-all,
  copy/cut/paste (clipboard text from `Clipboard`), duplicate (the
  `DuplicateLine` command) and undo/redo (forwarded to the host) work as
  usual. Arrows nudge the selection, by a larger step with Shift. Enter
  activates the selected node. Tab walks the nodes and leaves the canvas
  after the last one. Escape cancels a drag, then closes search, then clears
  the selection. Typing, or the context menu, opens search; typing then
  filters the results, Up and Down choose, and Enter adds the node.
- **Accessibility and test ids.** Each visible item has a non-interactive
  semantic node, so the canvas appears in the accessibility tree and in the
  editor's `get_ui`. The test ids are `graph-canvas`, `graph-node:<id>`,
  `graph-port:<node>:<port>`, `graph-edge:<from>-><to>`, `graph-group:<id>`,
  `graph-comment:<id>`, `graph-minimap`, `graph-search` and
  `graph-search-result:<type>`. `sync` keeps them current after outside
  changes.

`EditorStyle` holds the colors and metrics. Port types and node categories
without an explicit color get a stable hue derived from their name.

## Testing

```crystal
driver = UIGraph::GraphTestDriver.new(editor, 800, 500)
driver.drag("graph-port:noise:out", "graph-port:levels:in")
driver.double_click("graph-node:levels")
driver.type("perl")            # opens search with that query
driver.command(:newline)       # adds the highlighted result
```

Run the shard's specs with `crystal spec`. The widget specs need HarfBuzz,
FriBidi and libunibreak installed (see `.github/workflows/ci.yml`).
