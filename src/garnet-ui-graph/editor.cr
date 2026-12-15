require "garnet-ui"
require "./model"
require "./editor_style"

module Garnet::UIGraph
  # What the editor has selected. `#revision` advances on every change, so
  # hosts (an inspector, say) poll it instead of subscribing.
  class Selection
    getter nodes = Set(String).new
    getter groups = Set(String).new
    getter comments = Set(String).new
    getter edges = Set(Edge).new
    getter revision = 0_u64

    def empty? : Bool
      nodes.empty? && groups.empty? && comments.empty? && edges.empty?
    end

    def size : Int32
      nodes.size + groups.size + comments.size + edges.size
    end

    def clear : Nil
      return if empty?
      {nodes, groups, comments}.each &.clear
      edges.clear
      touch
    end

    def replace(nodes : Enumerable(String) = [] of String, groups : Enumerable(String) = [] of String,
                comments : Enumerable(String) = [] of String, edges : Enumerable(Edge) = [] of Edge) : Nil
      next_nodes, next_groups, next_comments, next_edges = nodes.to_set, groups.to_set, comments.to_set, edges.to_set
      return if next_nodes == @nodes && next_groups == @groups && next_comments == @comments && next_edges == @edges
      @nodes, @groups, @comments, @edges = next_nodes, next_groups, next_comments, next_edges
      touch
    end

    # Drops ids the graph no longer has.
    def prune(graph : Graph) : Nil
      before = size
      nodes.select! { |id| graph.node?(id) }
      groups.select! { |id| graph.group?(id) }
      comments.select! { |id| graph.comment?(id) }
      present = graph.edges.to_set
      edges.select! { |edge| present.includes?(edge) }
      touch if size != before
    end

    protected def touch : Nil
      @revision += 1
    end
  end

  # A node-graph editor widget on Garnet UI: a pannable, zoomable canvas
  # with node boxes and port pins, bezier edges, drag-to-connect with live
  # validity feedback, box selection, multi-move, copy/paste/duplicate,
  # delete, a search-to-add popup filtered by the dragged port's type, group
  # frames, comments, reroutes and a minimap.
  #
  # The editor never changes the graph itself when `#on_edit` is set: every
  # gesture becomes one batch of `Operation`s handed to `#on_edit`, and the
  # host applies it (through its undo history or `SceneData::AssetDocument`).
  # Without `#on_edit` the editor applies batches to the graph directly.
  #
  # Rendering and hit testing read the graph every frame. The accessibility
  # overlay (one semantic node per graph item, with `graph-node:<id>`,
  # `graph-port:<node>:<port>`, … test ids) follows changes made outside the
  # editor by itself: a `UI::BeforeLayout` hook calls `#sync` before each
  # layout, which is cheap when nothing changed.
  #
  # Modifiers come from the pointer events: Shift or the command modifier
  # (⌘/Ctrl) adds to or toggles the selection, Alt-drag pans,
  # and the command modifier makes the wheel zoom.
  #
  # Keyboard (while the canvas has focus, as a `UI::KeyInputHandler`): arrows
  # nudge the selection (Shift: five grid steps), Enter activates the
  # selected node or opens the search popup, Space opens it, Tab and
  # Shift-Tab walk nodes, Delete and Backspace remove, ⌘/Ctrl-A selects all,
  # -D duplicates, -Z and -Shift-Z (or -Y) call `#on_undo`/`#on_redo`, and
  # Escape cancels a drag, closes the popup or clears the selection. Other
  # keys reach the application's shortcuts. While the popup is open typed
  # text filters it.
  class GraphEditor
    include UI::KeyInputHandler

    alias U = Garnet::UI
    alias L = Garnet::Layout

    # Where a pointer is over the graph.
    record Hit, kind : Symbol, id : String = "", port : PortRef? = nil, edge : Edge? = nil

    # A node's box and pins in graph units.
    record NodeBox, node : Node, type : NodeType?, rect : Rect, inputs : Array(PortSpec), outputs : Array(PortSpec)

    private enum DragKind
      None
      Pan
      BoxSelect
      Move
      Wire
      ResizeGroup
      ResizeComment
      Minimap
    end

    MIN_ZOOM        = 0.2
    MAX_ZOOM        = 3.0
    MINIMAP_SIZE    = {168.0, 112.0}
    MINIMAP_MARGIN  =  10.0
    POPUP_WIDTH     = 240.0
    POPUP_ROW       =  22.0
    POPUP_ROWS      =     8
    RESIZE_HANDLE   =  12.0
    DRAG_THRESHOLD  =   3.0
    GROUP_HEADER    =  28.0
    COMMENT_DEFAULT = {220.0, 80.0}

    getter entity : Entity
    getter graph : Graph
    getter style : EditorStyle
    getter selection = Selection.new
    getter family : Text::FontFamily

    # Receives each batch of operations the editor produces.
    property on_edit : Proc(Array(Operation), Nil)?
    # Called with a node id when a node is double-clicked or Enter is pressed on it.
    property on_activate : Proc(String, Nil)?
    # Called for the undo and redo shortcuts while the canvas has focus.
    property on_undo : Proc(Nil)?
    property on_redo : Proc(Nil)?
    # Optional drawing under a node's pins (a texture thumbnail, say), and its height in graph units.
    property node_preview : Proc(Node, Graphics::Drawing?)?
    property preview_height = 0.0
    # Optional highlight per node, read every frame (live debugging: the nodes that fired).
    property node_highlight : Proc(Node, Garnet::Color?)?
    # Directed graphs may opt into arrowheads, captions and a separate return route.
    property edge_caption : Proc(Edge, String?)?

    private def edge_points(a : Tuple(Float64, Float64), b : Tuple(Float64, Float64))
      @edge_caption ? EditorGeometry.directed_points(a, b) : EditorGeometry.bezier_points(a, b)
    end

    # Grid that moved and new nodes snap to, in graph units; 0 disables it.
    property snap = 0.0
    property? minimap = true
    property double_click_time : Time::Span = 380.milliseconds

    # Top-left of the view in graph units, and screen pixels per graph unit.
    getter origin_x = 0.0, origin_y = 0.0, zoom = 1.0
    getter view_revision = 0_u64
    getter viewport_width = 800.0, viewport_height = 600.0

    @drag = DragKind::None
    @press = {0.0, 0.0}
    @pointer = {0.0, 0.0}
    @pointer_known = false
    @dragged = false
    @move_nodes = [] of String
    @move_groups = [] of String
    @move_comments = [] of String
    @move_delta = {0.0, 0.0}
    @wire_anchor : PortRef?
    @wire_detached : Edge?
    @wire_target : PortRef?
    @wire_check : ConnectionCheck?
    @wire_checks = {} of PortRef => ConnectionCheck
    @resize_id : String?
    @resize_rect : Rect?
    @box_base = {Set(String).new, Set(String).new}
    @pan_start = {0.0, 0.0}
    @toggle_on_release : String?
    @last_click : Tuple(Time::Instant, Float64, Float64)?

    @search_open = false
    @search_query = ""
    @search_index = 0
    @search_at = {0.0, 0.0}
    @search_from : PortRef?
    @search_results = [] of SearchResult
    @search_key : Tuple(String, PortRef?, UInt64)?
    @search_revision = 0_u64

    @boxes = {} of String => NodeBox
    @boxes_key : Tuple(UInt64, Float64, Float64, Int32, Float64)?
    @labels = {} of String => U::Label
    @overlay : Entity
    @overlay_key : Tuple(UInt64, UInt64, UInt64, UInt64, Float64, Float64)?
    @screen_offset = {0.0, 0.0}
    # Modifiers of the pointer press being handled.
    @modifiers = Input::Modifiers::None

    def initialize(@graph : Graph, @family : Text::FontFamily, @style : EditorStyle = EditorStyle.new,
                   layout : L::Style = L::Style.new(grow: 1, min_width: 0, min_height: 0, basis: 0))
      @entity = U::Widgets.panel(U::Style.new(layout: layout, background: @style.background, clip: true, rounded_clip: false))
      @overlay = GraphEditor.overlay_root
      @entity << U::Interactive.new
      @entity << U::KeyInputHost.new(self)
      @entity << U::BeforeLayout.new { sync }
      @entity << U::Semantics.new(:image, "Node graph", test_id: "graph-canvas")
      @entity << U::WheelHandler.event { |wheel| wheel(wheel) }
      @entity << U::ContentPaint.new { |canvas, width, height| paint(canvas, width, height) }
      @entity << @overlay
      wire_pointer
      sync
    end

    # Replaces the edited graph (opening another document).
    def graph=(graph : Graph) : Nil
      @graph = graph
      cancel_drag
      close_search
      selection.clear
      @boxes_key = nil
      sync
    end

    # --- View -----------------------------------------------------------------

    def to_graph(x : Float64, y : Float64) : Tuple(Float64, Float64)
      {x / zoom + origin_x, y / zoom + origin_y}
    end

    def to_screen(x : Float64, y : Float64) : Tuple(Float64, Float64)
      {(x - origin_x) * zoom, (y - origin_y) * zoom}
    end

    def pan(dx : Float64, dy : Float64) : Nil
      set_view(origin_x - dx / zoom, origin_y - dy / zoom, zoom)
    end

    # Zooms by *factor* keeping the graph point under screen (*x*, *y*) still.
    def zoom_at(x : Float64, y : Float64, factor : Float64) : Nil
      gx, gy = to_graph(x, y)
      next_zoom = (zoom * factor).clamp(MIN_ZOOM, MAX_ZOOM)
      set_view(gx - x / next_zoom, gy - y / next_zoom, next_zoom)
    end

    def set_view(x : Float64, y : Float64, zoom : Float64) : Nil
      raise ArgumentError.new("View must be finite") unless x.finite? && y.finite? && zoom.finite?
      zoom = zoom.clamp(MIN_ZOOM, MAX_ZOOM)
      return if {x, y, zoom} == {@origin_x, @origin_y, @zoom}
      @origin_x, @origin_y, @zoom = x, y, zoom
      @view_revision += 1
    end

    # Fits the view to every item, or to the selection.
    def frame_all(margin : Float64 = 40.0) : Nil
      fit(content_bounds, margin)
    end

    def frame_selection(margin : Float64 = 40.0) : Nil
      rects = selection.nodes.compact_map { |id| boxes[id]?.try(&.rect) }
      rects.concat(selection.groups.compact_map { |id| graph.group?(id).try(&.rect) })
      rects.concat(selection.comments.compact_map { |id| graph.comment?(id).try(&.rect) })
      fit(EditorGeometry.union(rects), margin)
    end

    private def fit(bounds : Rect?, margin : Float64) : Nil
      return unless bounds
      scale = {(viewport_width - 2 * margin) / bounds.width, (viewport_height - 2 * margin) / bounds.height, 1.0}.min
      scale = scale.clamp(MIN_ZOOM, MAX_ZOOM)
      set_view(bounds.x + bounds.width / 2 - viewport_width / scale / 2,
        bounds.y + bounds.height / 2 - viewport_height / scale / 2, scale)
      sync
    end

    # --- Geometry ------------------------------------------------------------

    # Node boxes in graph units, including an in-progress move.
    def boxes : Hash(String, NodeBox)
      key = {graph.revision, @move_delta[0], @move_delta[1], @move_nodes.size, preview_height}
      return @boxes if @boxes_key == key
      moving = @move_nodes.to_set
      @boxes = graph.nodes.to_h do |node|
        dx, dy = moving.includes?(node.id) ? @move_delta : {0.0, 0.0}
        {node.id, node_box(node, dx, dy)}
      end
      @boxes_key = key
      @boxes
    end

    private def node_box(node : Node, dx : Float64, dy : Float64) : NodeBox
      type = graph.node_type?(node)
      inputs = type.try(&.inputs) || [] of PortSpec
      outputs = type.try(&.outputs) || [] of PortSpec
      if type.try(&.reroute?)
        return NodeBox.new(node, type, Rect.new(node.x + dx, node.y + dy, 16.0, 16.0), inputs, outputs)
      end
      rows = {inputs.size, outputs.size, 1}.max
      preview = node_preview && preview_height > 0 ? preview_height : 0.0
      height = style.header_height + rows * style.row_height + preview + style.footer
      NodeBox.new(node, type, Rect.new(node.x + dx, node.y + dy, type.try(&.width) || 160.0, height), inputs, outputs)
    end

    # The graph position of a port's pin; a node's center when the port is unknown.
    def pin_position(ref : PortRef) : Tuple(Float64, Float64)?
      box = boxes[ref.node]? || return
      rect = box.rect
      if box.type.try(&.reroute?)
        return {rect.x + rect.width / 2, rect.y + rect.height / 2}
      end
      if index = box.inputs.index { |port| port.name == ref.port }
        return {rect.x, rect.y + style.header_height + (index + 0.5) * style.row_height}
      end
      if index = box.outputs.index { |port| port.name == ref.port }
        return {rect.x + rect.width, rect.y + style.header_height + (index + 0.5) * style.row_height}
      end
      {rect.x + rect.width / 2, rect.y + rect.height / 2}
    end

    def node_title(node : Node) : String
      node.title || graph.node_type?(node).try(&.title) || "#{node.type}?"
    end

    # Bounds of every node, group and comment in graph units.
    def content_bounds : Rect?
      rects = boxes.values.map(&.rect)
      rects.concat(graph.groups.map(&.rect))
      rects.concat(graph.comments.map(&.rect))
      if @edge_caption
        graph.edges.each do |edge|
          next unless (a = pin_position(edge.from)) && (b = pin_position(edge.to))
          edge_points(a, b).each { |x, y| rects << Rect.new(x - 6, y - 22, 12.0, 28.0) }
        end
      end
      EditorGeometry.union(rects)
    end

    # What is under screen point (*x*, *y*) on the canvas.
    def hit(x : Float64, y : Float64) : Hit
      if @search_open && (row = popup_row_at(x, y))
        return Hit.new(:search, row.to_s)
      end
      return Hit.new(:minimap) if minimap? && minimap_rect.contains?(x, y)
      gx, gy = to_graph(x, y)
      if found = port_at(gx, gy) || node_at(gx, gy)
        return found
      end
      if edge = edge_at(gx, gy, 6.0 / zoom)
        return Hit.new(:edge, edge: edge)
      end
      frame_at(gx, gy) || Hit.new(:empty)
    end

    private def port_at(gx : Float64, gy : Float64) : Hit?
      tolerance = (style.pin_radius + 4) / zoom
      boxes.values.reverse_each do |box|
        (box.inputs + box.outputs).each do |port|
          ref = PortRef.new(box.node.id, port.name)
          next unless pin = pin_position(ref)
          return Hit.new(:port, box.node.id, ref) if (pin[0] - gx).abs <= tolerance && (pin[1] - gy).abs <= tolerance
        end
      end
    end

    private def node_at(gx : Float64, gy : Float64) : Hit?
      boxes.values.reverse_each do |box|
        return Hit.new(:node, box.node.id) if box.rect.contains?(gx, gy)
      end
    end

    # Comments, their resize grips, and group headers and grips.
    private def frame_at(gx : Float64, gy : Float64) : Hit?
      handle = RESIZE_HANDLE / zoom
      graph.comments.sort_by(&.id).reverse_each do |comment|
        rect = comment.rect
        next unless rect.contains?(gx, gy)
        return Hit.new(EditorGeometry.corner?(rect, gx, gy, handle) ? :comment_resize : :comment, comment.id)
      end
      graph.groups.sort_by(&.id).reverse_each do |group|
        rect = group.rect
        next unless rect.contains?(gx, gy)
        return Hit.new(:group_resize, group.id) if EditorGeometry.corner?(rect, gx, gy, handle)
        return Hit.new(:group, group.id) if gy <= rect.y + GROUP_HEADER
      end
    end

    private def edge_at(gx : Float64, gy : Float64, tolerance : Float64) : Edge?
      graph.edges.find do |edge|
        next false unless (a = pin_position(edge.from)) && (b = pin_position(edge.to))
        edge_points(a, b).each_cons_pair.any? do |start, finish|
          EditorGeometry.segment_distance(gx, gy, start, finish) <= tolerance
        end
      end
    end

    # --- Selection and commands ----------------------------------------------

    def select_items(nodes : Enumerable(String) = [] of String, groups : Enumerable(String) = [] of String,
                     comments : Enumerable(String) = [] of String, edges : Enumerable(Edge) = [] of Edge) : Nil
      selection.replace(nodes, groups, comments, edges)
      sync
    end

    def select_all : Nil
      select_items(graph.nodes.map(&.id), comments: graph.comments.map(&.id))
    end

    def clear_selection : Nil
      selection.clear
      sync
    end

    # Removes the selected items as one batch.
    def delete_selection : Nil
      return if selection.empty?
      operations = [] of Operation
      selection.edges.each do |edge|
        next if selection.nodes.includes?(edge.from.node) || selection.nodes.includes?(edge.to.node)
        operations << Disconnect.new(edge.to, edge.from)
      end
      selection.nodes.to_a.sort!.each { |id| operations << RemoveNode.new(id) }
      selection.groups.to_a.sort!.each { |id| operations << Ungroup.new(id) }
      selection.comments.to_a.sort!.each { |id| operations << RemoveComment.new(id) }
      selection.clear
      emit(operations)
    end

    # The selected nodes and comments as clipboard text, or `nil`.
    def copy : String?
      return if selection.nodes.empty? && selection.comments.empty?
      Clipboard.copy(graph, selection.nodes, selection.comments)
    end

    # Pastes clipboard *text* at the pointer (or the view center) and selects
    # the result. Returns whether *text* was a fragment for this graph.
    def paste(text : String) : Bool
      fragment = Clipboard.paste(graph, text) || return false
      first = fragment.operations.compact_map(&.as?(AddNode)).min_by? { |add| {add.x, add.y} }
      dx, dy = 0.0, 0.0
      if first
        target = snapped(*placement_point)
        dx, dy = target[0] - first.x, target[1] - first.y
      end
      placed = Clipboard.paste(graph, text, dx, dy) || return false
      emit(placed.operations)
      select_items(placed.nodes, comments: placed.comments)
      true
    end

    # Copies and pastes the selection offset by one grid step.
    def duplicate_selection : Bool
      text = copy || return false
      offset = {style.grid_size * 1.5, snap}.max
      placed = Clipboard.paste(graph, text, offset, offset) || return false
      emit(placed.operations)
      select_items(placed.nodes, comments: placed.comments)
      true
    end

    # Frames the selected nodes in a new group and returns its id.
    def group_selection(title : String = "Group") : String?
      rects = selection.nodes.compact_map { |id| boxes[id]?.try(&.rect) }
      bounds = EditorGeometry.union(rects) || return
      padding = AddGroup::GROUP_PADDING
      rect = Rect.new(bounds.x - padding, bounds.y - GROUP_HEADER - padding / 2,
        bounds.width + 2 * padding, bounds.height + GROUP_HEADER + padding * 1.5)
      id = graph.unique_id("group")
      emit([AddGroup.new(id, title, selection.nodes.to_a.sort!, rect: rect)] of Operation)
      select_items(groups: [id])
      id
    end

    # Adds a comment at the pointer (or the view center) and returns its id.
    def add_comment(text : String = "Comment") : String
      x, y = snapped(*placement_point)
      id = graph.unique_id("comment")
      emit([AddComment.new(id, text, Rect.new(x, y, *COMMENT_DEFAULT))] of Operation)
      select_items(comments: [id])
      id
    end

    # Splits *edge* with a reroute node at graph point (*x*, *y*).
    def insert_reroute(edge : Edge, x : Float64, y : Float64) : String?
      return unless graph.registry[NodeType::REROUTE_ID]?
      id = graph.unique_id("reroute")
      emit([AddNode.new(id, NodeType::REROUTE_ID, x - 8, y - 8), Disconnect.new(edge.to, edge.from),
            Connect.new(edge.from, PortRef.new(id, "in")), Connect.new(PortRef.new(id, "out"), edge.to)] of Operation)
      select_items([id])
      id
    end

    # Moves the selection by (*dx*, *dy*) graph units as one batch.
    def nudge(dx : Float64, dy : Float64) : Bool
      nodes, groups, comments = moving_set
      return false if nodes.empty? && groups.empty? && comments.empty?
      emit([MoveNodes.new(nodes, dx, dy, groups: groups, comments: comments)] of Operation)
      true
    end

    # Hands *operations* to `#on_edit`, or applies them when it is unset.
    def emit(operations : Array(Operation)) : Nil
      return if operations.empty?
      if handler = on_edit
        handler.call(operations)
      else
        graph.apply(operations)
      end
      sync
    end

    # --- Search popup ----------------------------------------------------------

    getter? search_open = false
    getter search_query = ""
    getter search_index = 0

    # Opens the add-node popup at screen point (*x*, *y*) (default: the
    # pointer). With *from*, results are filtered to node types that can
    # connect to that port, and accepting one connects it.
    def open_search(x : Float64? = nil, y : Float64? = nil, *, from : PortRef? = nil, query : String = "") : Nil
      sx, sy = x && y ? {x, y} : (@pointer_known ? @pointer : {viewport_width / 2, viewport_height / 2})
      @search_open = true
      @search_query = query
      @search_index = 0
      @search_at = to_graph(sx, sy)
      @search_from = from
      @search_revision += 1
      sync
    end

    def close_search : Nil
      return unless @search_open
      @search_open = false
      @search_from = nil
      @search_revision += 1
      sync
    end

    def search_query=(query : String) : Nil
      @search_query = query
      @search_index = 0
      @search_revision += 1
      sync
    end

    def search_results : Array(SearchResult)
      key = {@search_query, @search_from, graph.revision}
      return @search_results if @search_key == key
      filter = @search_from.try do |ref|
        spec = graph.port_spec?(ref)
        type = graph.effective_type(ref)
        {type, spec.direction} if spec && type
      end
      @search_results = graph.registry.search(@search_query, filter).reject(&.type.reroute?)
      @search_key = key
      @search_results
    end

    # Adds the chosen result (default: the highlighted one) at the popup's
    # position, connecting it to the dragged port. Returns the new node id.
    def accept_search(index : Int32 = @search_index) : String?
      return if index < 0
      result = search_results[index]? || return
      type = result.type
      x, y = snapped(*@search_at)
      id = graph.unique_id(type.id.split('.').last)
      operations = [AddNode.new(id, type.id, x, y)] of Operation
      if (from = @search_from) && (port = result.port) && (spec = graph.port_spec?(from))
        created = PortRef.new(id, port)
        operations << (spec.output? ? Connect.new(from, created) : Connect.new(created, from))
      end
      close_search
      emit(operations)
      select_items([id])
      id
    end

    # --- Drag state for hosts and specs ----------------------------------------

    # The connection check for the wire being dragged onto a port, if any.
    def wire_feedback : ConnectionCheck?
      @drag.wire? ? @wire_check : nil
    end

    def dragging? : Bool
      !@drag.none?
    end

    # Forgets the last click so the next one is never a double click.
    def reset_double_click : Nil
      @last_click = nil
    end

    # --- Keyboard (UI::KeyInputHandler) ------------------------------------------

    # Typed text goes to the search popup while it is open.
    def accepts_text? : Bool
      @search_open
    end

    def insert_text(value : String) : Bool
      return false unless @search_open
      self.search_query = @search_query + value.gsub(/[\r\n\t]/, "")
      true
    end

    # Pastes clipboard text: graph items copied by `#copy_selection`, or a
    # search query while the popup is open.
    def paste_text(value : String) : Bool
      return insert_text(value) if @search_open
      paste(value)
    end

    def handle_key(stroke : U::KeyStroke) : Bool
      return false if stroke.release?
      return search_key(stroke) if @search_open
      stroke.primary? ? command_key(stroke) : plain_key(stroke)
    end

    # ⌘/Ctrl shortcuts; undo and redo only claim the key with a hook set.
    private def command_key(stroke : U::KeyStroke) : Bool
      case stroke.key
      when .a? then select_all_key
      when .d? then duplicate_selection
      when .z? then call_hook(stroke.shift? ? on_redo : on_undo)
      when .y? then call_hook(on_redo)
      else          false
      end
    end

    private def plain_key(stroke : U::KeyStroke) : Bool
      case stroke.key
      when .left?, .right?, .up?, .down? then nudge_key(stroke)
      when .enter?, .kp_enter?           then activate_selection
      when .escape?                      then handle_escape
      when .tab?                         then handle_tab(stroke.shift?)
      when .delete?, .backspace?         then delete_key
      when .space?                       then search_key_open
      else                                    false
      end
    end

    private def nudge_key(stroke : U::KeyStroke) : Bool
      step = stroke.shift? ? style.grid_size * 5 : {style.grid_size / 2, snap}.max
      case stroke.key
      when .left?  then nudge(-step, 0.0)
      when .right? then nudge(step, 0.0)
      when .up?    then nudge(0.0, -step)
      else              nudge(0.0, step)
      end
    end

    # Space opens the search popup.
    private def search_key_open : Bool
      open_search unless dragging?
      true
    end

    private def delete_key : Bool
      delete_selection
      true
    end

    private def select_all_key : Bool
      select_all
      true
    end

    # Enter: activates the one selected node, or opens the search popup.
    private def activate_selection : Bool
      if (id = selection.nodes.first?) && selection.nodes.size == 1 && (handler = on_activate)
        handler.call(id)
      else
        open_search
      end
      true
    end

    # Keys while the search popup is open; it keeps every other key too
    # (typed characters arrive as text), except command shortcuts.
    private def search_key(stroke : U::KeyStroke) : Bool
      count = search_results.size
      case stroke.key
      when .up?
        @search_index = count > 0 ? (@search_index - 1) % count : 0
        @search_revision += 1
      when .down?
        @search_index = count > 0 ? (@search_index + 1) % count : 0
        @search_revision += 1
      when .enter?, .kp_enter?, .tab?
        accept_search
      when .backspace?
        self.search_query = @search_query.rchop unless @search_query.empty?
      when .escape?
        close_search
      else
        return !stroke.primary?
      end
      sync
      true
    end

    private def call_hook(hook : Proc(Nil)?) : Bool
      return false unless hook
      hook.call
      sync
      true
    end

    def handle_escape : Bool
      if dragging?
        cancel_drag
      elsif @search_open
        close_search
      elsif !selection.empty?
        clear_selection
      else
        return false
      end
      sync
      true
    end

    # Tab walks the selection through nodes in reading order; past the last
    # node it clears the selection and lets focus leave the canvas.
    def handle_tab(reverse : Bool) : Bool
      ordered = graph.nodes.sort_by { |node| {node.y, node.x, node.id} }.map(&.id)
      return false if ordered.empty?
      current = selection.nodes.size == 1 ? ordered.index(selection.nodes.first) : nil
      target = if current
                 reverse ? current - 1 : current + 1
               else
                 reverse ? ordered.size - 1 : 0
               end
      unless 0 <= target < ordered.size
        clear_selection
        return false
      end
      select_items([ordered[target]])
      true
    end

    def copy_selection(&write : String ->) : Bool
      text = copy || return false
      write.call(text)
      true
    end

    def cut_selection(&write : String ->) : Bool
      text = copy || return false
      write.call(text)
      delete_selection
      true
    end

    def value_text : String?
      "#{graph.nodes.size} nodes, #{selection.size} selected"
    end

    # --- Pointer -----------------------------------------------------------------

    private def wire_pointer : Nil
      state = @entity[U::Interactive].state
      state.on(:pointer_down) do |event|
        next unless point = local(event)
        modifiers = event.modifiers
        event.defer { pointer_down(*point, modifiers) }
      end
      state.on(:pointer_move) do |event|
        next unless point = local(event)
        event.defer { pointer_move(*point) }
      end
      state.on(:pointer_up) do |event|
        next unless point = local(event)
        event.defer { pointer_up(*point) }
      end
      state.on(:pointer_cancel) { |event| event.defer { cancel_drag } }
      state.on(:context_menu) { |event| event.defer { open_search } }
    end

    private def local(event : U::Event) : Tuple(Float64, Float64)?
      point = event.local_position || return
      @screen_offset = {(event.x - point[0]).to_f64, (event.y - point[1]).to_f64}
      {point[0].to_f64, point[1].to_f64}
    end

    private def wheel(wheel : U::Wheel) : Tuple(Float32, Float32)
      dx, dy = wheel.delta_x, wheel.delta_y
      sx, sy = wheel.x - @screen_offset[0], wheel.y - @screen_offset[1]
      if wheel.primary?
        zoom_at(sx, sy, 1.1 ** (-dy / 40.0))
      else
        pan(-dx.to_f64, -dy.to_f64)
      end
      sync
      {dx, dy}
    end

    # Handles a press at canvas point (*x*, *y*) with *modifiers* held.
    # Public so hosts can route pointer input that bypasses `UI::Router`.
    def pointer_down(x : Float64, y : Float64, modifiers : Input::Modifiers = Input::Modifiers::None) : Nil
      @modifiers = modifiers
      @pointer = {x, y}
      @pointer_known = true
      @press = {x, y}
      @dragged = false
      @toggle_on_release = nil
      double = double_click?(x, y)
      target = hit(x, y)
      if @search_open && target.kind != :search
        close_search
        target = hit(x, y)
      end
      if pan_gesture?
        start_pan
        return
      end
      press_target(target, x, y, double)
      sync
    end

    private def press_target(target : Hit, x : Float64, y : Float64, double : Bool) : Nil
      case target.kind
      when :search
        row = target.id.to_i
        accept_search(row) if row >= 0
      when :minimap
        @drag = DragKind::Minimap
        center_from_minimap(x, y)
      when :port
        target.port.try { |port| start_wire(port) }
      when :node
        double ? on_activate.try(&.call(target.id)) : press_item(target.id, :node)
      when :edge
        target.edge.try { |edge| double ? insert_reroute(edge, *to_graph(x, y)) : press_edge(edge) }
      when :comment, :group
        press_item(target.id, target.kind)
      when :comment_resize, :group_resize
        start_resize(target)
      else
        double ? open_search(x, y) : start_box_select
      end
    end

    private def press_edge(edge : Edge) : Nil
      if extend_selection?
        edges = selection.edges.dup
        edges.includes?(edge) ? edges.delete(edge) : edges.add(edge)
        select_items(selection.nodes, selection.groups, selection.comments, edges)
      else
        select_items(edges: [edge])
      end
    end

    private def start_resize(target : Hit) : Nil
      id = target.id
      @resize_id = id
      if target.kind == :group_resize
        @drag = DragKind::ResizeGroup
        @resize_rect = graph.group?(id).try(&.rect)
        select_items(groups: [id])
      else
        @drag = DragKind::ResizeComment
        @resize_rect = graph.comment?(id).try(&.rect)
        select_items(comments: [id])
      end
    end

    private def start_box_select : Nil
      @drag = DragKind::BoxSelect
      @box_base = extend_selection? ? {selection.nodes.dup, selection.comments.dup} : {Set(String).new, Set(String).new}
      select_items unless extend_selection?
    end

    def pointer_move(x : Float64, y : Float64) : Nil
      @pointer = {x, y}
      @pointer_known = true
      if !@dragged && ((x - @press[0]).abs + (y - @press[1]).abs) >= DRAG_THRESHOLD
        @dragged = true
      end
      case @drag
      when .pan?
        set_view(@pan_start[0] - (x - @press[0]) / zoom, @pan_start[1] - (y - @press[1]) / zoom, zoom)
      when .minimap?
        center_from_minimap(x, y)
      when .move?
        return unless @dragged
        @move_delta = {snap_delta((x - @press[0]) / zoom), snap_delta((y - @press[1]) / zoom)}
      when .wire?
        update_wire_target(x, y)
      when .box_select?
        update_box_selection(x, y)
      when .resize_group?, .resize_comment?
        resize_to(x, y)
      end
    end

    def pointer_up(x : Float64, y : Float64) : Nil
      @pointer = {x, y}
      drag, @drag = @drag, DragKind::None
      case drag
      when .move?
        finish_move
      when .wire?
        finish_wire(x, y)
      when .resize_group?, .resize_comment?
        finish_resize(drag)
      end
      if (id = @toggle_on_release) && !@dragged
        nodes = selection.nodes.dup
        nodes.delete(id)
        select_items(nodes, selection.groups, selection.comments, selection.edges)
      end
      reset_drag
      sync
    end

    private def finish_resize(drag : DragKind) : Nil
      id = @resize_id || return
      rect = @resize_rect || return
      if drag.resize_group?
        emit([UpdateGroup.new(id, rect: rect)] of Operation) if rect != graph.group?(id).try(&.rect)
      elsif rect != graph.comment?(id).try(&.rect)
        emit([UpdateComment.new(id, rect: rect)] of Operation)
      end
    end

    private def cancel_drag : Nil
      @drag = DragKind::None
      reset_drag
    end

    private def reset_drag : Nil
      @move_nodes.clear
      @move_groups.clear
      @move_comments.clear
      @move_delta = {0.0, 0.0}
      @wire_anchor = @wire_detached = @wire_target = nil
      @wire_check = nil
      @wire_checks.clear
      @resize_id = nil
      @resize_rect = nil
      @toggle_on_release = nil
      @boxes_key = nil
    end

    private def double_click?(x : Float64, y : Float64) : Bool
      now = Time.instant
      last = @last_click
      @last_click = {now, x, y}
      return false unless last
      double = now - last[0] <= double_click_time && (x - last[1]).abs < 6 && (y - last[2]).abs < 6
      @last_click = nil if double
      double
    end

    # Shift or the command modifier adds to or toggles the selection.
    private def extend_selection? : Bool
      @modifiers.shift? || @modifiers.includes?(U.primary_modifier)
    end

    # Alt-drag pans.
    private def pan_gesture? : Bool
      @modifiers.alt?
    end

    private def start_pan : Nil
      @drag = DragKind::Pan
      @pan_start = {origin_x, origin_y}
    end

    private def press_item(id : String, kind : Symbol) : Nil
      set = case kind
            when :node  then selection.nodes
            when :group then selection.groups
            else             selection.comments
            end
      if extend_selection?
        if set.includes?(id)
          @toggle_on_release = id if kind == :node
        else
          nodes, groups, comments = selection.nodes.dup, selection.groups.dup, selection.comments.dup
          case kind
          when :node  then nodes << id
          when :group then groups << id
          else             comments << id
          end
          select_items(nodes, groups, comments, selection.edges)
        end
      elsif !set.includes?(id)
        case kind
        when :node  then select_items([id])
        when :group then select_items(groups: [id])
        else             select_items(comments: [id])
        end
      end
      @move_nodes, @move_groups, @move_comments = moving_set
      @drag = DragKind::Move
    end

    # The selected nodes plus the members of selected groups, the selected
    # groups and the selected comments.
    private def moving_set : Tuple(Array(String), Array(String), Array(String))
      nodes = selection.nodes.dup
      selection.groups.each { |id| graph.group?(id).try { |group| nodes.concat(group.nodes) } }
      {nodes.to_a.sort!, selection.groups.to_a.sort!, selection.comments.to_a.sort!}
    end

    private def finish_move : Nil
      dx, dy = @move_delta
      return unless @dragged && (dx != 0 || dy != 0)
      emit([MoveNodes.new(@move_nodes, dx, dy, groups: @move_groups, comments: @move_comments)] of Operation)
    end

    private def start_wire(port : PortRef) : Nil
      spec = graph.port_spec?(port)
      if spec && spec.input? && (existing = graph.edges_into(port).first?) && spec.multiplicity.single?
        @wire_detached = existing
        @wire_anchor = existing.from
      else
        @wire_anchor = port
      end
      @wire_target = nil
      @wire_check = nil
      @wire_checks.clear
      @drag = DragKind::Wire
    end

    # The connection check between the dragged anchor and *candidate*.
    def wire_check(candidate : PortRef) : ConnectionCheck?
      anchor = @wire_anchor || return
      @wire_checks[candidate] ||= begin
        anchor_spec = graph.port_spec?(anchor)
        if anchor_spec.nil? || candidate.node == anchor.node && candidate.port == anchor.port
          ConnectionCheck.reject("same_port", "A port can't connect to itself")
        elsif detached = @wire_detached
          if candidate == detached.to
            ConnectionCheck.new
          else
            graph.check_connection(anchor, candidate)
          end
        elsif anchor_spec.output?
          graph.check_connection(anchor, candidate)
        else
          graph.check_connection(candidate, anchor)
        end
      end
    end

    private def update_wire_target(x : Float64, y : Float64) : Nil
      target = hit(x, y)
      candidate = case target.kind
                  when :port then target.port
                  when :node then best_port(target.id)
                  end
      @wire_target = candidate
      @wire_check = candidate.try { |ref| wire_check(ref) }
    end

    # The first port of *node* the dragged wire can connect to, exact
    # matches first.
    private def best_port(node : String) : PortRef?
      box = boxes[node]? || return
      anchor = @wire_anchor || return
      wants_input = graph.port_spec?(anchor).try(&.output?) || false
      candidates = (wants_input ? box.inputs : box.outputs).map { |port| PortRef.new(node, port.name) }
      checks = candidates.compact_map { |ref| (check = wire_check(ref)) && check.ok? ? {ref, check} : nil }
      (checks.find { |(_, check)| !check.converted? } || checks.first?).try(&.[0])
    end

    private def finish_wire(x : Float64, y : Float64) : Nil
      anchor = @wire_anchor || return
      detached = @wire_detached
      if (target = @wire_target) && (check = @wire_check)
        connect_wire(anchor, target, detached) if check.ok?
      elsif detached
        emit([Disconnect.new(detached.to, detached.from)] of Operation) if @dragged
      elsif @dragged && hit(x, y).kind == :empty
        open_search(x, y, from: anchor)
      end
    end

    private def connect_wire(anchor : PortRef, target : PortRef, detached : Edge?) : Nil
      return if detached && target == detached.to
      spec = graph.port_spec?(anchor) || return
      operations = [] of Operation
      operations << Disconnect.new(detached.to, detached.from) if detached
      operations << (spec.output? ? Connect.new(anchor, target) : Connect.new(target, anchor))
      emit(operations)
    end

    private def update_box_selection(x : Float64, y : Float64) : Nil
      ax, ay = to_graph(*@press)
      bx, by = to_graph(x, y)
      area = Rect.new({ax, bx}.min, {ay, by}.min, (ax - bx).abs + 1e-9, (ay - by).abs + 1e-9)
      nodes = @box_base[0].dup
      boxes.each_value { |box| nodes << box.node.id if box.rect.intersects?(area) }
      comments = @box_base[1].dup
      graph.comments.each { |comment| comments << comment.id if comment.rect.intersects?(area) }
      selection.replace(nodes, comments: comments)
    end

    # The box-selection rectangle in screen units while one is dragged.
    def box_selection_rect : Rect?
      return unless @drag.box_select? && @dragged
      x, y = @pointer
      Rect.new({x, @press[0]}.min, {y, @press[1]}.min, (x - @press[0]).abs + 1e-9, (y - @press[1]).abs + 1e-9)
    end

    private def resize_to(x : Float64, y : Float64) : Nil
      id = @resize_id || return
      original = (@drag.resize_group? ? graph.group?(id).try(&.rect) : graph.comment?(id).try(&.rect)) || return
      width = {original.width + (x - @press[0]) / zoom, 60.0}.max
      height = {original.height + (y - @press[1]) / zoom, 40.0}.max
      @resize_rect = Rect.new(original.x, original.y, {snap_delta(width), 60.0}.max, {snap_delta(height), 40.0}.max)
    end

    # --- Minimap ------------------------------------------------------------------

    # The minimap's rectangle in screen units.
    def minimap_rect : Rect
      width, height = MINIMAP_SIZE
      Rect.new(viewport_width - width - MINIMAP_MARGIN, viewport_height - height - MINIMAP_MARGIN, width, height)
    end

    # The graph area the minimap shows and its scale (screen units per graph unit).
    def minimap_space : Tuple(Rect, Float64)
      view = Rect.new(origin_x, origin_y, viewport_width / zoom, viewport_height / zoom)
      area = EditorGeometry.union([view] + [content_bounds].compact) || view
      frame = minimap_rect
      scale = {frame.width / area.width, frame.height / area.height}.min
      {area, scale}
    end

    private def center_from_minimap(x : Float64, y : Float64) : Nil
      area, scale = minimap_space
      frame = minimap_rect
      gx = area.x + (x - frame.x) / scale
      gy = area.y + (y - frame.y) / scale
      set_view(gx - viewport_width / zoom / 2, gy - viewport_height / zoom / 2, zoom)
    end

    # --- Search popup geometry ------------------------------------------------------

    # The popup's rectangle in screen units.
    def popup_rect : Rect
      x, y = to_screen(*@search_at)
      rows = {search_results.size, POPUP_ROWS}.min
      height = POPUP_ROW * (rows + 1) + 8
      x = x.clamp(0.0, {viewport_width - POPUP_WIDTH, 0.0}.max)
      y = y.clamp(0.0, {viewport_height - height, 0.0}.max)
      Rect.new(x, y, POPUP_WIDTH, height)
    end

    # The first result row shown, keeping the highlighted one visible.
    def popup_first_row : Int32
      {@search_index - POPUP_ROWS + 1, 0}.max
    end

    private def popup_row_at(x : Float64, y : Float64) : Int32?
      rect = popup_rect
      return unless rect.contains?(x, y)
      row = ((y - rect.y - 4 - POPUP_ROW) / POPUP_ROW).floor.to_i
      return -1 if row < 0
      index = popup_first_row + row
      index < search_results.size ? index : -1
    end

    # --- Helpers ------------------------------------------------------------------

    private def placement_point : Tuple(Float64, Float64)
      @pointer_known ? to_graph(*@pointer) : to_graph(viewport_width / 2, viewport_height / 2)
    end

    private def snapped(x : Float64, y : Float64) : Tuple(Float64, Float64)
      return {x, y} unless snap > 0
      {(x / snap).round * snap, (y / snap).round * snap}
    end

    private def snap_delta(value : Float64) : Float64
      snap > 0 ? (value / snap).round * snap : value
    end

    protected def label(text : String, size : Float32) : U::Label
      key = "#{size}|#{text}"
      @labels.clear if @labels.size > 1024 && !@labels.has_key?(key)
      @labels[key] ||= U::Label.new(text, family, size, style.text)
    end
  end

  # Geometry helpers shared by painting and hit testing.
  module EditorGeometry
    # Whether (*x*, *y*) is within *size* of *rect*'s bottom-right corner.
    def self.corner?(rect : Rect, x : Float64, y : Float64, size : Float64) : Bool
      x >= rect.x + rect.width - size && y >= rect.y + rect.height - size
    end

    def self.union(rects : Enumerable(Rect)) : Rect?
      return if rects.empty?
      left = rects.min_of(&.x)
      top = rects.min_of(&.y)
      right = rects.max_of { |rect| rect.x + rect.width }
      bottom = rects.max_of { |rect| rect.y + rect.height }
      Rect.new(left, top, right - left, bottom - top)
    end

    # Control points of the wire from *a* (an output) to *b* (an input).
    def self.bezier(a : Tuple(Float64, Float64), b : Tuple(Float64, Float64)) : Tuple(Tuple(Float64, Float64), Tuple(Float64, Float64))
      bend = {(b[0] - a[0]).abs * 0.5, 50.0}.max
      { {a[0] + bend, a[1]}, {b[0] - bend, b[1]} }
    end

    def self.directed_points(a : Tuple(Float64, Float64), b : Tuple(Float64, Float64)) : Array(Tuple(Float64, Float64))
      return bezier_points(a, b) if b[0] > a[0] + 16.0
      bottom = {a[1], b[1]}.max + 72.0
      right = a[0] + 26.0
      left = b[0] - 26.0
      [a, {right - 8, a[1]}, {right, a[1] + 8}, {right, bottom - 8}, {right - 8, bottom},
       {(left + right) / 2, bottom}, {left + 8, bottom}, {left, bottom - 8}, {left, b[1] + 8}, {left + 8, b[1]}, b]
    end

    def self.bezier_points(a : Tuple(Float64, Float64), b : Tuple(Float64, Float64), steps : Int32 = 16) : Array(Tuple(Float64, Float64))
      c1, c2 = bezier(a, b)
      (0..steps).map do |step|
        t = step / steps
        u = 1 - t
        {u**3 * a[0] + 3 * u**2 * t * c1[0] + 3 * u * t**2 * c2[0] + t**3 * b[0],
         u**3 * a[1] + 3 * u**2 * t * c1[1] + 3 * u * t**2 * c2[1] + t**3 * b[1]}
      end
    end

    def self.segment_distance(x : Float64, y : Float64, p : Tuple(Float64, Float64), q : Tuple(Float64, Float64)) : Float64
      dx, dy = q[0] - p[0], q[1] - p[1]
      length = dx * dx + dy * dy
      t = length > 0 ? (((x - p[0]) * dx + (y - p[1]) * dy) / length).clamp(0.0, 1.0) : 0.0
      ::Math.hypot(x - (p[0] + t * dx), y - (p[1] + t * dy))
    end
  end
end

require "./editor_paint"
require "./editor_overlay"
