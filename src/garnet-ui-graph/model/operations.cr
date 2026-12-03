require "json"

module Garnet::UIGraph
  # One typed, invertible edit of a `Graph`, written to JSON as an object
  # with an `"op"` field. Apply operations with `Graph#apply`, which returns
  # their inverse; `Operation.from_json` parses one.
  #
  # Every operation checks its preconditions before changing anything.
  abstract class Operation
    # The JSON `"op"` name.
    abstract def op : String

    # Applies this operation to *graph* and returns the operations that undo
    # it. Called by `Graph#apply`, which makes a batch atomic.
    abstract def apply(graph : Graph) : Array(Operation)

    abstract def write_fields(json : JSON::Builder) : Nil

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "op", op
        write_fields(json)
      end
    end

    # Every operation's `"op"` name.
    NAMES = {"add_node", "remove_node", "move_nodes", "connect", "disconnect", "set_property", "set_title",
             "group", "ungroup", "update_group", "add_comment", "remove_comment", "update_comment"}

    def self.from_json(value : JSON::Any, path : String = "$") : Operation
      fields = Fields.new(value, path)
      name = fields.string("op")
      parse_simple(name, fields) || parse_structured(name, fields) ||
        raise Error.new("unknown_operation", "Unknown operation #{name.inspect}; expected one of #{NAMES.join(", ")}", "#{path}.op")
    end

    private def self.parse_simple(name : String, fields : Fields) : Operation?
      case name
      when "remove_node"    then RemoveNode.new(fields.string("id"))
      when "connect"        then Connect.new(fields.port("from"), fields.port("to"))
      when "set_property"   then SetProperty.new(fields.string("node"), fields.string("name"), fields.raw?("value"))
      when "set_title"      then SetTitle.new(fields.string("node"), fields.string?("title"))
      when "ungroup"        then Ungroup.new(fields.string("id"))
      when "remove_comment" then RemoveComment.new(fields.string("id"))
      end
    end

    private def self.parse_structured(name : String, fields : Fields) : Operation?
      case name
      when "add_node"       then AddNode.parse(fields)
      when "move_nodes"     then MoveNodes.parse(fields)
      when "disconnect"     then Disconnect.parse(fields)
      when "group"          then AddGroup.parse(fields)
      when "update_group"   then UpdateGroup.parse(fields)
      when "add_comment"    then AddComment.parse(fields)
      when "update_comment" then UpdateComment.parse(fields)
      end
    end

    # Typed access to an operation's JSON fields with path-carrying errors.
    struct Fields
      getter path : String
      @object : Hash(String, JSON::Any)

      def initialize(value : JSON::Any, @path : String)
        @object = value.as_h? || raise Error.new("invalid_value", "Expected an operation object", path)
      end

      def raw?(key : String) : JSON::Any?
        value = @object[key]?
        value unless value.nil? || value.raw.nil?
      end

      def has?(key : String) : Bool
        @object.has_key?(key)
      end

      def string(key : String) : String
        string?(key) || raise Error.new("missing_field", "Expected a string \"#{key}\"", "#{path}.#{key}")
      end

      def string?(key : String) : String?
        return unless value = raw?(key)
        value.as_s? || raise Error.new("invalid_value", "Expected \"#{key}\" to be a string", "#{path}.#{key}")
      end

      def strings(key : String) : Array(String)
        return [] of String unless value = raw?(key)
        list = value.as_a?.try(&.map(&.as_s?))
        raise Error.new("invalid_value", "Expected \"#{key}\" to be an array of strings", "#{path}.#{key}") unless list && list.all?
        list.compact
      end

      def port(key : String) : PortRef
        PortRef.parse(raw?(key) || raise(Error.new("missing_field", "Expected a port \"#{key}\"", "#{path}.#{key}")), "#{path}.#{key}")
      end

      def port?(key : String) : PortRef?
        raw?(key).try { |value| PortRef.parse(value, "#{path}.#{key}") }
      end

      def point(key : String) : Tuple(Float64, Float64)
        Graph.parse_point(raw?(key), "#{path}.#{key}")
      end

      def rect?(key : String) : Rect?
        raw?(key).try { |value| Rect.parse(value, "#{path}.#{key}") }
      end

      def object(key : String) : Hash(String, JSON::Any)
        return {} of String => JSON::Any unless value = raw?(key)
        value.as_h? || raise Error.new("invalid_value", "Expected \"#{key}\" to be an object", "#{path}.#{key}")
      end

      def edges(key : String) : Array(Edge)
        return [] of Edge unless value = raw?(key)
        list = value.as_a? || raise Error.new("invalid_value", "Expected \"#{key}\" to be an array", "#{path}.#{key}")
        list.map_with_index { |item, index| Edge.parse(item, "#{path}.#{key}[#{index}]") }
      end
    end
  end

  # Adds a node. Also restores *edges* touching it and its *groups*
  # memberships, which is how `RemoveNode` is undone.
  class AddNode < Operation
    getter id : String, type : String, x : Float64, y : Float64, title : String?
    getter properties : Hash(String, JSON::Any), edges : Array(Edge), groups : Array(String)

    def initialize(@id, @type, @x = 0.0, @y = 0.0, *, @title = nil,
                   properties : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   edges : Enumerable(Edge) = [] of Edge, groups : Enumerable(String) = [] of String)
      @properties = properties.dup
      @edges = edges.to_a
      @groups = groups.to_a
    end

    def op : String
      "add_node"
    end

    def self.parse(fields : Fields) : AddNode
      x, y = fields.point("position")
      new(fields.string("id"), fields.string("type"), x, y, title: fields.string?("title"),
        properties: fields.object("properties"), edges: fields.edges("edges"), groups: fields.strings("groups"))
    end

    def apply(graph : Graph) : Array(Operation)
      graph.registry[type]
      graph.insert_node(Node.new(id, type, x, y, title, properties))
      begin
        edges.each do |edge|
          raise Error.new("invalid_value", "Edge #{edge.from} -> #{edge.to} does not touch node #{id}") unless edge.touches?(id)
          check = graph.check_connection(edge.from, edge.to)
          check.raise_unless_ok
          raise Error.new("occupied", "Restoring #{edge.from} -> #{edge.to} would replace an edge") unless check.replaces.empty?
          graph.insert_edge(edge)
        end
        groups.each { |group| graph.group(group) }
      rescue error
        graph.delete_node(id)
        raise error
      end
      groups.each { |group| graph.group(group).nodes = graph.group(group).nodes + [id] }
      [RemoveNode.new(id)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
      json.field "type", type
      json.field "position", {x, y}
      json.field "title", title if title
      json.field "properties", properties unless properties.empty?
      json.field "edges", edges unless edges.empty?
      json.field "groups", groups unless groups.empty?
    end
  end

  # Removes a node with its edges and group memberships.
  class RemoveNode < Operation
    getter id : String

    def initialize(@id)
    end

    def op : String
      "remove_node"
    end

    def apply(graph : Graph) : Array(Operation)
      edges = graph.edges_of(id)
      groups = graph.groups_of(id).map(&.id).sort!
      node = graph.delete_node(id)
      [AddNode.new(node.id, node.type, node.x, node.y, title: node.title, properties: node.properties,
        edges: edges, groups: groups)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
    end
  end

  # Moves nodes, groups (their frames only) and comments by one delta.
  class MoveNodes < Operation
    getter nodes : Array(String), groups : Array(String), comments : Array(String)
    getter dx : Float64, dy : Float64

    def initialize(nodes : Enumerable(String), @dx, @dy, *, groups : Enumerable(String) = [] of String,
                   comments : Enumerable(String) = [] of String)
      @nodes = nodes.to_a.uniq
      @groups = groups.to_a.uniq
      @comments = comments.to_a.uniq
    end

    def op : String
      "move_nodes"
    end

    def self.parse(fields : Fields) : MoveNodes
      dx, dy = fields.point("delta")
      new(fields.strings("nodes"), dx, dy, groups: fields.strings("groups"), comments: fields.strings("comments"))
    end

    def apply(graph : Graph) : Array(Operation)
      targets = nodes.map { |id| graph.node(id) }
      frames = groups.map { |id| graph.group(id) }
      notes = comments.map { |id| graph.comment(id) }
      targets.each do |node|
        node.x += dx
        node.y += dy
      end
      frames.each { |group| group.rect = group.rect.offset(dx, dy) }
      notes.each { |comment| comment.rect = comment.rect.offset(dx, dy) }
      [MoveNodes.new(nodes, -dx, -dy, groups: groups, comments: comments)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "nodes", nodes
      json.field "delta", {dx, dy}
      json.field "groups", groups unless groups.empty?
      json.field "comments", comments unless comments.empty?
    end
  end

  # Connects an output to an input, replacing what a single port held.
  class Connect < Operation
    getter from : PortRef, to : PortRef

    def initialize(@from, @to)
    end

    def op : String
      "connect"
    end

    def apply(graph : Graph) : Array(Operation)
      check = graph.check_connection(from, to)
      check.raise_unless_ok
      check.replaces.each { |edge| graph.delete_edge(edge) }
      graph.insert_edge(Edge.new(from, to))
      inverse = [Disconnect.new(to, from)] of Operation
      check.replaces.each { |edge| inverse << Connect.new(edge.from, edge.to) }
      inverse
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "from", from
      json.field "to", to
    end
  end

  # Removes the edge from *from* to *to*; every edge into *to* when *from*
  # is absent; every edge out of *from* when *to* is absent.
  class Disconnect < Operation
    getter to : PortRef?, from : PortRef?

    def initialize(@to : PortRef? = nil, @from : PortRef? = nil)
      raise ArgumentError.new("Disconnect needs a port") unless @to || @from
    end

    def op : String
      "disconnect"
    end

    def self.parse(fields : Fields) : Disconnect
      to, from = fields.port?("to"), fields.port?("from")
      raise Error.new("missing_field", "Disconnect needs \"to\" or \"from\"", fields.path) unless to || from
      new(to, from)
    end

    def apply(graph : Graph) : Array(Operation)
      matched = graph.edges.select { |edge| (!to || edge.to == to) && (!from || edge.from == from) }
      raise Error.new("unknown_edge", "No edge matches #{from || "*"} -> #{to || "*"}") if matched.empty?
      matched.each { |edge| graph.delete_edge(edge) }
      matched.map { |edge| Connect.new(edge.from, edge.to).as(Operation) }
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "from", from if from
      json.field "to", to if to
    end
  end

  # Sets a node property (an inline port value, say); `nil` (JSON `null`)
  # removes the override so the type's default applies.
  class SetProperty < Operation
    getter node : String, name : String, value : JSON::Any?

    def initialize(@node, @name, @value = nil)
    end

    def op : String
      "set_property"
    end

    def apply(graph : Graph) : Array(Operation)
      raise Error.new("invalid_value", "Property names must not be empty") if name.empty?
      properties = graph.node(node).properties
      previous = properties[name]?
      if replacement = value
        properties[name] = replacement
      else
        properties.delete(name)
      end
      [SetProperty.new(node, name, previous)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "node", node
      json.field "name", name
      json.field "value" { value ? value.to_json(json) : json.null }
    end
  end

  # Renames a node; `nil` restores its type's title.
  class SetTitle < Operation
    getter node : String, title : String?

    def initialize(@node, @title = nil)
    end

    def op : String
      "set_title"
    end

    def apply(graph : Graph) : Array(Operation)
      target = graph.node(node)
      previous = target.title
      target.title = title
      [SetTitle.new(node, previous)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "node", node
      json.field "title", title
    end
  end

  # Adds a group frame (JSON op `group`). Without a rectangle it encloses
  # its members, assuming `GROUP_NODE_HEIGHT`-tall nodes.
  class AddGroup < Operation
    GROUP_PADDING     = 24.0
    GROUP_HEADER      = 32.0
    GROUP_NODE_HEIGHT = 80.0

    getter id : String, title : String, nodes : Array(String), rect : Rect?, color : String?

    def initialize(@id, @title, nodes : Enumerable(String) = [] of String, *, @rect = nil, @color = nil)
      @nodes = nodes.to_a.uniq
    end

    def op : String
      "group"
    end

    def self.parse(fields : Fields) : AddGroup
      new(fields.string("id"), fields.string?("title") || "", fields.strings("nodes"),
        rect: fields.rect?("rect"), color: fields.string?("color"))
    end

    def apply(graph : Graph) : Array(Operation)
      members = nodes.map { |id| graph.node(id) }
      frame = rect || begin
        raise Error.new("missing_field", "A group without nodes needs a \"rect\"") if members.empty?
        left = members.min_of(&.x) - GROUP_PADDING
        top = members.min_of(&.y) - GROUP_HEADER
        right = members.max_of { |node| node.x + (graph.node_type?(node).try(&.width) || 160.0) } + GROUP_PADDING
        bottom = members.max_of(&.y) + GROUP_NODE_HEIGHT + GROUP_PADDING
        Rect.new(left, top, right - left, bottom - top)
      end
      graph.insert_group(Group.new(id, title, frame, nodes, color))
      [Ungroup.new(id)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
      json.field "title", title
      json.field "nodes", nodes
      json.field "rect", rect if rect
      json.field "color", color if color
    end
  end

  # Removes a group frame; its nodes stay.
  class Ungroup < Operation
    getter id : String

    def initialize(@id)
    end

    def op : String
      "ungroup"
    end

    def apply(graph : Graph) : Array(Operation)
      group = graph.delete_group(id)
      [AddGroup.new(group.id, group.title, group.nodes, rect: group.rect, color: group.color)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
    end
  end

  # Changes a group's title, frame, color or members; absent fields stay.
  class UpdateGroup < Operation
    getter id : String, title : String?, rect : Rect?, color : String?, nodes : Array(String)?

    def initialize(@id, *, @title = nil, @rect = nil, @color = nil, nodes : Enumerable(String)? = nil)
      @nodes = nodes.try(&.to_a.uniq)
    end

    def op : String
      "update_group"
    end

    def self.parse(fields : Fields) : UpdateGroup
      new(fields.string("id"), title: fields.string?("title"), rect: fields.rect?("rect"),
        color: fields.string?("color"), nodes: fields.has?("nodes") ? fields.strings("nodes") : nil)
    end

    def apply(graph : Graph) : Array(Operation)
      group = graph.group(id)
      nodes.try &.each { |member| graph.node(member) }
      inverse = UpdateGroup.new(id, title: title && group.title, rect: rect && group.rect,
        color: color && (group.color || ""), nodes: nodes && group.nodes)
      title.try { |value| group.title = value }
      rect.try { |value| group.rect = value }
      color.try { |value| group.color = value.empty? ? nil : value }
      nodes.try { |value| group.nodes = value }
      [inverse] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
      json.field "title", title if title
      json.field "rect", rect if rect
      json.field "color", color if color
      json.field "nodes", nodes if nodes
    end
  end

  # Adds a text note.
  class AddComment < Operation
    getter id : String, text : String, rect : Rect, color : String?

    def initialize(@id, @text, @rect, @color = nil)
    end

    def op : String
      "add_comment"
    end

    def self.parse(fields : Fields) : AddComment
      rect = fields.rect?("rect") || raise Error.new("missing_field", "Comments need a \"rect\"", "#{fields.path}.rect")
      new(fields.string("id"), fields.string?("text") || "", rect, fields.string?("color"))
    end

    def apply(graph : Graph) : Array(Operation)
      graph.insert_comment(Comment.new(id, text, rect, color))
      [RemoveComment.new(id)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
      json.field "text", text
      json.field "rect", rect
      json.field "color", color if color
    end
  end

  class RemoveComment < Operation
    getter id : String

    def initialize(@id)
    end

    def op : String
      "remove_comment"
    end

    def apply(graph : Graph) : Array(Operation)
      comment = graph.delete_comment(id)
      [AddComment.new(comment.id, comment.text, comment.rect, comment.color)] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
    end
  end

  # Changes a comment's text, frame or color; absent fields stay. An empty
  # color clears it.
  class UpdateComment < Operation
    getter id : String, text : String?, rect : Rect?, color : String?

    def initialize(@id, *, @text = nil, @rect = nil, @color = nil)
    end

    def op : String
      "update_comment"
    end

    def self.parse(fields : Fields) : UpdateComment
      new(fields.string("id"), text: fields.string?("text"), rect: fields.rect?("rect"), color: fields.string?("color"))
    end

    def apply(graph : Graph) : Array(Operation)
      comment = graph.comment(id)
      inverse = UpdateComment.new(id, text: text && comment.text, rect: rect && comment.rect, color: color && (comment.color || ""))
      text.try { |value| comment.text = value }
      rect.try { |value| comment.rect = value }
      color.try { |value| comment.color = value.empty? ? nil : value }
      [inverse] of Operation
    end

    def write_fields(json : JSON::Builder) : Nil
      json.field "id", id
      json.field "text", text if text
      json.field "rect", rect if rect
      json.field "color", color if color
    end
  end
end
