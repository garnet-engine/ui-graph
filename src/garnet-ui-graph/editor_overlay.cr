module Garnet::UIGraph
  class GraphEditor
    # Brings the accessibility overlay and selection in line with the graph
    # and view. The editor's `UI::BeforeLayout` hook calls it before each
    # layout; it does nothing when neither changed.
    def sync : Nil
      if box = @entity[U::Box]?
        @viewport_width, @viewport_height = box.rect.width.to_f64, box.rect.height.to_f64
      end
      selection.prune(graph)
      key = {graph.revision, view_revision, selection.revision, @search_revision, viewport_width, viewport_height}
      return if @overlay_key == key
      @overlay_key = key
      replacement = GraphEditor.overlay_root
      populate(replacement)
      old = @overlay
      @overlay = replacement
      old.kill!
      @entity.delete(old)
      @entity << replacement
    end

    protected def self.overlay_root : Entity
      U::Widgets.panel(U::Style.new(layout: L::Style.new(absolute: true, x: 0, y: 0,
        width: L::Length.percent(100), height: L::Length.percent(100))))
    end

    # One non-interactive semantic node per visible item, so the canvas
    # shows up in the accessibility tree (and `get_ui`) and specs can find
    # items by test id. Pointer input still reaches the canvas.
    private def populate(overlay : Entity) : Nil
      graph.groups.sort_by(&.id).each do |group|
        add_semantic(overlay, group.rect, :button, group.title.empty? ? "Group" : group.title, "graph-group:#{group.id}", graph_space: true,
          height: GROUP_HEADER)
      end
      graph.comments.sort_by(&.id).each do |comment|
        add_semantic(overlay, comment.rect, :text, comment.text, "graph-comment:#{comment.id}", graph_space: true)
      end
      graph.edges.each do |edge|
        next unless (a = pin_position(edge.from)) && (b = pin_position(edge.to))
        points = edge_points(a, b)
        mid = points[points.size // 2]
        add_semantic(overlay, Rect.new(mid[0] - 3 / zoom, mid[1] - 3 / zoom, 6 / zoom, 6 / zoom), :button,
          (@edge_caption.try(&.call(edge)) || "#{edge.from} to #{edge.to}"), "graph-edge:#{edge.from}->#{edge.to}", graph_space: true)
      end
      boxes.each_value do |box|
        title = node_title(box.node)
        add_semantic(overlay, box.rect, :button, title, "graph-node:#{box.node.id}", graph_space: true)
        (box.inputs + box.outputs).each do |port|
          ref = PortRef.new(box.node.id, port.name)
          next unless pin = pin_position(ref)
          radius = style.pin_radius
          add_semantic(overlay, Rect.new(pin[0] - radius, pin[1] - radius, radius * 2, radius * 2), :button,
            "#{title} #{port.label}", "graph-port:#{box.node.id}:#{port.name}", graph_space: true)
        end
      end
      add_semantic(overlay, minimap_rect, :image, "Minimap", "graph-minimap") if minimap?
      if search_open?
        rect = popup_rect
        add_semantic(overlay, Rect.new(rect.x, rect.y, rect.width, POPUP_ROW + 4), :combo_box,
          "Search nodes: #{search_query}", "graph-search")
        first = popup_first_row
        search_results[first, POPUP_ROWS].each_with_index do |result, offset|
          y = rect.y + 4 + POPUP_ROW * (offset + 1)
          add_semantic(overlay, Rect.new(rect.x + 4, y, rect.width - 8, POPUP_ROW), :menu_item, result.type.title,
            "graph-search-result:#{result.type.id}")
        end
      end
    end

    private def add_semantic(overlay : Entity, rect : Rect, role : U::Role, label : String, test_id : String,
                             *, graph_space : Bool = false, height : Float64? = nil) : Nil
      x, y = graph_space ? to_screen(rect.x, rect.y) : {rect.x, rect.y}
      scale = graph_space ? zoom : 1.0
      width = rect.width * scale
      tall = (height || rect.height) * scale
      return if x + width < 0 || y + tall < 0 || x > viewport_width || y > viewport_height
      node = U::Widgets.panel(U::Style.new(layout: L::Style.new(absolute: true, x: x, y: y,
        width: L::Length.points({width, 1.0}.max), height: L::Length.points({tall, 1.0}.max))))
      node << U::Semantics.new(role, label, test_id: test_id)
      overlay << node
    end
  end
end
