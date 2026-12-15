module Garnet::UIGraph
  class GraphEditor
    alias P = Garnet::Vector::Path

    private def paint(canvas : Graphics::Recorder, width : Float32, height : Float32) : Nil
      @viewport_width, @viewport_height = width.to_f64, height.to_f64
      return unless width > 0 && height > 0
      canvas.save do
        canvas.scale(zoom.to_f32)
        canvas.translate(-origin_x.to_f32, -origin_y.to_f32)
        paint_grid(canvas)
        graph.groups.sort_by(&.id).each { |group| paint_group(canvas, group) }
        graph.comments.sort_by(&.id).each { |comment| paint_comment(canvas, comment) }
        graph.edges.each { |edge| paint_edge(canvas, edge) }
        boxes.each_value { |box| paint_node(canvas, box) }
        paint_wire(canvas)
      end
      if rect = box_selection_rect
        path = P.rect(rect.x, rect.y, rect.width, rect.height)
        canvas.fill(path, style.box_select)
        canvas.stroke(path, style.focus, Vector::Stroke.new(width: 1.0))
      end
      paint_minimap(canvas) if minimap?
      paint_search(canvas) if @search_open
    end

    private def paint_grid(canvas) : Nil
      step = style.grid_size
      return if step * zoom < 6
      left, top = origin_x, origin_y
      right, bottom = to_graph(viewport_width, viewport_height)
      minor = P.build do |path|
        x = (left / step).floor * step
        while x <= right
          path.move_to(x, top)
          path.line_to(x, bottom)
          x += step
        end
        y = (top / step).floor * step
        while y <= bottom
          path.move_to(left, y)
          path.line_to(right, y)
          y += step
        end
      end
      canvas.stroke(minor, style.grid, Vector::Stroke.new(width: 1.0 / zoom))
      major_step = step * 5
      major = P.build do |path|
        x = (left / major_step).floor * major_step
        while x <= right
          path.move_to(x, top)
          path.line_to(x, bottom)
          x += major_step
        end
        y = (top / major_step).floor * major_step
        while y <= bottom
          path.move_to(left, y)
          path.line_to(right, y)
          y += major_step
        end
      end
      canvas.stroke(major, style.grid_major, Vector::Stroke.new(width: 1.0 / zoom))
    end

    private def paint_group(canvas, group : Group) : Nil
      rect = group_rect(group)
      color = EditorStyle.parse_color(group.color) || style.group_fill
      fill = color.alpha >= 1 ? color.with_alpha(0.16_f32) : color
      body = P.round_rect(rect.x, rect.y, rect.width, rect.height, 6)
      canvas.fill(body, fill)
      canvas.fill(P.round_rect(rect.x, rect.y, rect.width, GROUP_HEADER, 6), fill.with_alpha({fill.alpha * 2, 1_f32}.min))
      selected = selection.groups.includes?(group.id)
      canvas.stroke(body, selected ? style.selection : fill.with_alpha(0.6_f32), Vector::Stroke.new(width: selected ? 2.0 : 1.0))
      paint_text(canvas, group.title, rect.x + 10, rect.y + 7, rect.width - 20, style.font_size + 2)
      paint_resize_handle(canvas, rect)
    end

    private def paint_comment(canvas, comment : Comment) : Nil
      rect = comment_rect(comment)
      color = EditorStyle.parse_color(comment.color) || style.comment_fill
      body = P.round_rect(rect.x, rect.y, rect.width, rect.height, 4)
      canvas.fill(body, color)
      selected = selection.comments.includes?(comment.id)
      canvas.stroke(body, selected ? style.selection : color.with_alpha(0.7_f32), Vector::Stroke.new(width: selected ? 2.0 : 1.0))
      canvas.save do
        paint_text(canvas, comment.text, rect.x + 8, rect.y + 6, rect.width - 16, style.font_size)
      end
      paint_resize_handle(canvas, rect)
    end

    private def paint_resize_handle(canvas, rect : Rect) : Nil
      size = RESIZE_HANDLE / zoom
      grip = P.build do |path|
        path.move_to(rect.x + rect.width - size, rect.y + rect.height)
        path.line_to(rect.x + rect.width, rect.y + rect.height - size)
        path.line_to(rect.x + rect.width, rect.y + rect.height)
        path.close
      end
      canvas.fill(grip, style.muted.with_alpha(0.35_f32))
    end

    private def group_rect(group : Group) : Rect
      if @drag.resize_group? && @resize_id == group.id && (rect = @resize_rect)
        return rect
      end
      if @move_groups.includes?(group.id)
        return group.rect.offset(*@move_delta)
      end
      group.rect
    end

    private def comment_rect(comment : Comment) : Rect
      if @drag.resize_comment? && @resize_id == comment.id && (rect = @resize_rect)
        return rect
      end
      if @move_comments.includes?(comment.id)
        return comment.rect.offset(*@move_delta)
      end
      comment.rect
    end

    private def paint_edge(canvas, edge : Edge) : Nil
      return if (detached = @wire_detached) && detached == edge && @drag.wire?
      a, b = pin_position(edge.from), pin_position(edge.to)
      return unless a && b
      type = graph.effective_type(edge.from) || TypeSystem::ANY
      selected = selection.edges.includes?(edge)
      color = selected ? style.selection : style.type_color(type)
      width = selected ? 3.0 : 2.0
      if caption = @edge_caption
        paint_directed(canvas, edge_points(a, b), caption.call(edge), color, width)
      else
        paint_bezier(canvas, a, b, color, width)
      end
    end

    private def paint_directed(canvas, points, caption : String?, color : Garnet::Color, width : Float64) : Nil
      wire = P.build do |pen|
        pen.move_to(*points.first)
        points.each_with_index { |point, idx| pen.line_to(*point) unless idx.zero? }
      end
      canvas.stroke(wire, color, Vector::Stroke.new(width: width, cap: :round))
      index = points.size // 2
      x, y = points[index]
      prev, following = points[index - 1], points[index + 1]
      angle = ::Math.atan2(following[1] - prev[1], following[0] - prev[0])
      dx, dy = ::Math.cos(angle), ::Math.sin(angle)
      head = P.build do |pen|
        pen.move_to(x + dx * 8, y + dy * 8)
        pen.line_to(x - dx * 6 - dy * 6, y - dy * 6 + dx * 6)
        pen.line_to(x - dx * 6 + dy * 6, y - dy * 6 - dx * 6)
        pen.close
      end
      canvas.fill(head, color)
      return if caption.nil? || caption.empty?
      space = {(points.first[0] - points.last[0]).abs - 6, 190.0}.min
      return if space < 54
      size = (style.font_size / zoom.clamp(0.72, 1.0)).to_f32
      paint_text(canvas, caption, x - space / 2, y - size - 10, space, size)
    end

    private def paint_bezier(canvas, a : Tuple(Float64, Float64), b : Tuple(Float64, Float64), color : Garnet::Color, width : Float64) : Nil
      c1, c2 = EditorGeometry.bezier(a, b)
      path = P.build do |pen|
        pen.move_to(a[0], a[1])
        pen.curve_to(c1[0], c1[1], c2[0], c2[1], b[0], b[1])
      end
      canvas.stroke(path, color, Vector::Stroke.new(width: width, cap: :round))
    end

    private def paint_node(canvas, box : NodeBox) : Nil
      rect = box.rect
      node = box.node
      selected = selection.nodes.includes?(node.id)
      highlight = node_highlight.try &.call(node)
      if box.type.try(&.reroute?)
        cx, cy = rect.x + rect.width / 2, rect.y + rect.height / 2
        color = style.type_color(graph.effective_type(PortRef.new(node.id, "out")) || TypeSystem::ANY)
        canvas.fill(P.circle(cx, cy, 6), color)
        canvas.stroke(P.circle(cx, cy, 8), style.selection, Vector::Stroke.new(width: 2.0)) if selected
        return
      end
      body = P.round_rect(rect.x, rect.y, rect.width, rect.height, 6)
      if highlight
        canvas.stroke(P.round_rect(rect.x - 3, rect.y - 3, rect.width + 6, rect.height + 6, 8), highlight, Vector::Stroke.new(width: 3.0))
      end
      canvas.fill(body, style.node_fill)
      header_color = box.type.try { |type| style.category_color(type.category) } || style.invalid.with_alpha(0.6_f32)
      header = P.build do |pen|
        radius = 6.0
        h = style.header_height
        pen.move_to(rect.x, rect.y + h)
        pen.line_to(rect.x, rect.y + radius)
        pen.quadratic_to(rect.x, rect.y, rect.x + radius, rect.y)
        pen.line_to(rect.x + rect.width - radius, rect.y)
        pen.quadratic_to(rect.x + rect.width, rect.y, rect.x + rect.width, rect.y + radius)
        pen.line_to(rect.x + rect.width, rect.y + h)
        pen.close
      end
      canvas.fill(header, header_color)
      border = selected ? style.selection : (box.type ? style.node_border : style.invalid)
      canvas.stroke(body, border, Vector::Stroke.new(width: selected ? 2.0 : 1.0))
      paint_text(canvas, node_title(node), rect.x + 8, rect.y + 5, rect.width - 16, style.font_size)
      box.inputs.each_with_index do |port, index|
        y = rect.y + style.header_height + (index + 0.5) * style.row_height
        paint_pin(canvas, PortRef.new(node.id, port.name), rect.x, y)
        paint_text(canvas, port.label, rect.x + 10, y - style.font_size * 0.65, rect.width / 2 - 12, style.font_size - 1, style.muted)
      end
      box.outputs.each_with_index do |port, index|
        y = rect.y + style.header_height + (index + 0.5) * style.row_height
        paint_pin(canvas, PortRef.new(node.id, port.name), rect.x + rect.width, y)
        text = label(port.label, style.font_size - 1)
        width = {text.paragraph(rect.width.to_f32).width, (rect.width / 2 - 12).to_f32}.min
        paint_text(canvas, port.label, rect.x + rect.width - 10 - width, y - style.font_size * 0.65, rect.width / 2 - 12, style.font_size - 1, style.muted)
      end
      if (preview = node_preview) && preview_height > 0 && (drawing = preview.call(node))
        rows = {box.inputs.size, box.outputs.size, 1}.max
        canvas.save do
          canvas.translate(rect.x.to_f32 + 6, (rect.y + style.header_height + rows * style.row_height).to_f32)
          canvas.draw(drawing)
        end
      end
    end

    private def paint_pin(canvas, ref : PortRef, x : Float64, y : Float64) : Nil
      type = graph.effective_type(ref) || TypeSystem::ANY
      color = style.type_color(type)
      connected = graph.edges.any? { |edge| edge.from == ref || edge.to == ref }
      circle = P.circle(x, y, style.pin_radius)
      if connected
        canvas.fill(circle, color)
      else
        canvas.fill(circle, style.node_fill)
        canvas.stroke(circle, color, Vector::Stroke.new(width: 1.5))
      end
      if @drag.wire? && (check = wire_check(ref)) && ref != @wire_anchor
        ring = check.ok? ? (check.converted? ? style.converted : style.valid) : nil
        ring = style.invalid if @wire_target == ref && !check.ok?
        canvas.stroke(P.circle(x, y, style.pin_radius + 3), ring, Vector::Stroke.new(width: 1.5)) if ring
      end
    end

    private def paint_wire(canvas) : Nil
      return unless @drag.wire? && @dragged
      anchor = @wire_anchor || return
      start = pin_position(anchor) || return
      finish = @wire_target.try { |ref| pin_position(ref) } || to_graph(*@pointer)
      color = if check = @wire_check
                check.ok? ? (check.converted? ? style.converted : style.valid) : style.invalid
              else
                style.type_color(graph.effective_type(anchor) || TypeSystem::ANY)
              end
      output = graph.port_spec?(anchor).try(&.output?) != false
      output ? paint_bezier(canvas, start, finish, color, 2.5) : paint_bezier(canvas, finish, start, color, 2.5)
    end

    private def paint_minimap(canvas) : Nil
      frame = minimap_rect
      area, scale = minimap_space
      canvas.fill(P.round_rect(frame.x, frame.y, frame.width, frame.height, 4), style.minimap_fill)
      place = ->(rect : Rect) do
        Rect.new(frame.x + (rect.x - area.x) * scale, frame.y + (rect.y - area.y) * scale, {rect.width * scale, 1.0}.max, {rect.height * scale, 1.0}.max)
      end
      graph.groups.each do |group|
        r = place.call(group.rect)
        canvas.fill(P.rect(r.x, r.y, r.width, r.height), style.group_fill)
      end
      boxes.each_value do |box|
        r = place.call(box.rect)
        color = selection.nodes.includes?(box.node.id) ? style.selection : style.node_border
        canvas.fill(P.rect(r.x, r.y, r.width, r.height), color)
      end
      view = place.call(Rect.new(origin_x, origin_y, viewport_width / zoom, viewport_height / zoom))
      canvas.stroke(P.rect(view.x, view.y, view.width, view.height), style.focus, Vector::Stroke.new(width: 1.0))
    end

    private def paint_search(canvas) : Nil
      rect = popup_rect
      canvas.fill(P.round_rect(rect.x, rect.y, rect.width, rect.height, 6), style.popup_fill)
      canvas.stroke(P.round_rect(rect.x, rect.y, rect.width, rect.height, 6), style.node_border, Vector::Stroke.new(width: 1.0))
      query = @search_query.empty? ? "Search nodes…" : @search_query
      paint_text(canvas, query, rect.x + 8, rect.y + 7, rect.width - 16, style.font_size, @search_query.empty? ? style.muted : style.text)
      results = search_results
      first = popup_first_row
      results[first, POPUP_ROWS].each_with_index do |result, offset|
        index = first + offset
        y = rect.y + 4 + POPUP_ROW * (offset + 1)
        if index == @search_index
          canvas.fill(P.round_rect(rect.x + 4, y, rect.width - 8, POPUP_ROW, 4), style.focus.with_alpha(0.35_f32))
        end
        paint_text(canvas, result.type.title, rect.x + 10, y + 4, rect.width * 0.6, style.font_size)
        category = result.type.category
        paint_text(canvas, category, rect.x + rect.width * 0.62, y + 4, rect.width * 0.36, style.font_size - 1, style.muted) unless category.empty?
      end
    end

    private def paint_text(canvas, text : String, x : Float64, y : Float64, width : Float64, size : Float32,
                           color : Garnet::Color = style.text) : Nil
      return if text.empty? || width <= 1
      drawing = label(text, size).drawing(width.to_f32, color)
      canvas.save do
        canvas.translate(x.to_f32, y.to_f32)
        canvas.draw(drawing)
      end
    end
  end
end
