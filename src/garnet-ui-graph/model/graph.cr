require "json"

module Garnet::UIGraph
  # A placed node: an instance of a `NodeType`.
  class Node
    getter id : String, type : String
    property x : Float64, y : Float64
    property title : String?
    # Property values this node overrides; the rest come from its type.
    getter properties : Hash(String, JSON::Any)

    def initialize(@id, @type, @x = 0.0, @y = 0.0, @title = nil, properties : Hash(String, JSON::Any) = {} of String => JSON::Any)
      @properties = properties.dup
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "type", type
        json.field "position", {x, y}
        json.field "title", title if title
        json.field "properties", properties unless properties.empty?
      end
    end

    def dup : Node
      Node.new(id, type, x, y, title, properties)
    end
  end

  # A directed edge from an output port to an input port.
  record Edge, from : PortRef, to : PortRef do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "from", from
        json.field "to", to
      end
    end

    def touches?(node : String) : Bool
      from.node == node || to.node == node
    end

    def self.parse(value : JSON::Any, path : String) : Edge
      object = value.as_h? || raise Error.new("invalid_value", "Expected an edge object", path)
      new(PortRef.parse(object["from"]? || raise(Error.new("missing_field", "Edges need \"from\"", path)), "#{path}.from"),
        PortRef.parse(object["to"]? || raise(Error.new("missing_field", "Edges need \"to\"", path)), "#{path}.to"))
    end
  end

  # An axis-aligned rectangle in graph units.
  record Rect, x : Float64, y : Float64, width : Float64, height : Float64 do
    def to_json(json : JSON::Builder) : Nil
      {x, y, width, height}.to_json(json)
    end

    def contains?(px : Float64, py : Float64) : Bool
      x <= px <= x + width && y <= py <= y + height
    end

    def intersects?(other : Rect) : Bool
      x < other.x + other.width && other.x < x + width && y < other.y + other.height && other.y < y + height
    end

    def offset(dx : Float64, dy : Float64) : Rect
      Rect.new(x + dx, y + dy, width, height)
    end

    def self.parse(value : JSON::Any, path : String) : Rect
      numbers = Graph.numbers(value, 4) || raise Error.new("invalid_value", "Expected [x, y, width, height]", path)
      rect = new(numbers[0], numbers[1], numbers[2], numbers[3])
      raise Error.new("out_of_range", "Rectangle sizes must be positive", path) unless rect.width > 0 && rect.height > 0
      rect
    end
  end

  # A titled frame around a set of nodes. Moving the frame in the editor
  # moves its members.
  class Group
    getter id : String
    property title : String, rect : Rect, color : String?
    getter nodes : Array(String)

    def initialize(@id, @title, @rect, nodes : Enumerable(String) = [] of String, @color = nil)
      @nodes = nodes.to_a.uniq
    end

    def nodes=(members : Enumerable(String)) : Nil
      @nodes = members.to_a.uniq
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "title", title
        json.field "rect", rect
        json.field "color", color if color
        json.field "nodes", nodes.sort
      end
    end
  end

  # A free-standing text note.
  class Comment
    getter id : String
    property text : String, rect : Rect, color : String?

    def initialize(@id, @text, @rect, @color = nil)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "text", text
        json.field "rect", rect
        json.field "color", color if color
      end
    end
  end

  # A problem found by `Graph#validate`.
  record Diagnostic, code : String, message : String, path : String, node : String? = nil, port : String? = nil do
    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "message", message
        json.field "path", path
        json.field "node", node if node
        json.field "port", port if port
      end
    end
  end

  # Whether an edge may be added, and what it would replace or convert.
  struct ConnectionCheck
    getter code : String?, message : String?
    getter conversion : String?
    getter replaces : Array(Edge)

    def initialize(@code = nil, @message = nil, @conversion = nil, @replaces = [] of Edge)
    end

    def self.reject(code : String, message : String) : ConnectionCheck
      new(code, message)
    end

    def ok? : Bool
      code.nil?
    end

    def converted? : Bool
      ok? && !conversion.nil?
    end

    # Raises the rejection as an `Error`.
    def raise_unless_ok : Nil
      if failure = code
        raise Error.new(failure, message || failure)
      end
    end
  end

  # A node-graph document: nodes, edges, groups and comments, edited only
  # through `Operation`s (`#apply`, `#apply_json`), each batch advancing
  # `#revision` and returning its inverse.
  #
  # The serialized tree (`#tree`) sorts everything by id, so applying a batch
  # and then its inverse gives back an identical tree.
  class Graph
    getter registry : Registry
    getter revision : UInt64 = 0_u64
    @nodes = {} of String => Node
    @edges = [] of Edge
    @groups = {} of String => Group
    @comments = {} of String => Comment

    def initialize(@registry : Registry)
    end

    def self.valid_id?(id : String) : Bool
      !id.empty? && id.size <= 128 && id.each_char.all? { |char| char.ascii_alphanumeric? || char.in?('_', '-', ':') }
    end

    # Parses a document tree (`{"nodes": {...}, "edges": [...], "groups":
    # {...}, "comments": {...}}`). Unknown node types load so they can be
    # fixed; `#validate` reports them.
    def self.parse(registry : Registry, source : String | JSON::Any) : Graph
      tree = source.is_a?(String) ? JSON.parse(source) : source
      object = tree.as_h? || raise Error.new("invalid_value", "Expected a graph object", "$")
      graph = new(registry)
      graph.load(object)
      graph
    end

    protected def load(object : Hash(String, JSON::Any)) : Nil
      Graph.each_entry(object, "nodes") do |id, value, path|
        fields = value.as_h? || raise Error.new("invalid_value", "Expected a node object", path)
        type = fields["type"]?.try(&.as_s?) || raise Error.new("missing_field", "Nodes need a \"type\"", "#{path}.type")
        x, y = Graph.parse_point(fields["position"]?, "#{path}.position")
        properties = fields["properties"]?.try(&.as_h?) || {} of String => JSON::Any
        @nodes[id] = Node.new(id, type, x, y, fields["title"]?.try(&.as_s?), properties)
      end
      load_edges(object)
      Graph.each_entry(object, "groups") do |id, value, path|
        fields = value.as_h? || raise Error.new("invalid_value", "Expected a group object", path)
        rect = Rect.parse(fields["rect"]? || JSON::Any.new(nil), "#{path}.rect")
        members = fields["nodes"]?.try(&.as_a?.try(&.compact_map(&.as_s?))) || [] of String
        @groups[id] = Group.new(id, fields["title"]?.try(&.as_s?) || "", rect, members, fields["color"]?.try(&.as_s?))
      end
      Graph.each_entry(object, "comments") do |id, value, path|
        fields = value.as_h? || raise Error.new("invalid_value", "Expected a comment object", path)
        rect = Rect.parse(fields["rect"]? || JSON::Any.new(nil), "#{path}.rect")
        @comments[id] = Comment.new(id, fields["text"]?.try(&.as_s?) || "", rect, fields["color"]?.try(&.as_s?))
      end
    end

    private def load_edges(object : Hash(String, JSON::Any)) : Nil
      object["edges"]?.try(&.as_a?).try &.each_with_index do |value, index|
        edge = Edge.parse(value, "$.edges[#{index}]")
        {edge.from, edge.to}.each do |ref|
          raise Error.new("unknown_node", "Edge references unknown node #{ref.node.inspect}", "$.edges[#{index}]") unless @nodes.has_key?(ref.node)
        end
        @edges << edge unless @edges.includes?(edge)
      end
    end

    protected def self.each_entry(object : Hash(String, JSON::Any), key : String, &) : Nil
      return unless value = object[key]?
      entries = value.as_h? || raise Error.new("invalid_value", "Expected \"#{key}\" to be an object keyed by id", "$.#{key}")
      entries.each do |id, entry|
        raise Error.new("invalid_id", "Invalid id #{id.inspect}", "$.#{key}") unless valid_id?(id)
        yield id, entry, "$.#{key}.#{id}"
      end
    end

    protected def self.parse_point(value : JSON::Any?, path : String) : Tuple(Float64, Float64)
      return {0.0, 0.0} unless value
      numbers = numbers(value, 2) || raise Error.new("invalid_value", "Expected [x, y]", path)
      {numbers[0], numbers[1]}
    end

    # *count* finite numbers from a JSON array, or `nil`.
    protected def self.numbers(value : JSON::Any, count : Int32) : Array(Float64)?
      items = value.as_a? || return
      return unless items.size == count
      numbers = [] of Float64
      items.each do |item|
        number = item.as_f? || item.as_i64?.try(&.to_f) || return
        return unless number.finite?
        numbers << number
      end
      numbers
    end

    # The document as JSON, sorted by id.
    def tree : JSON::Any
      JSON.parse(to_json)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "nodes" do
          json.object { @nodes.keys.sort!.each { |id| json.field id, @nodes[id] } }
        end
        json.field "edges", @edges.sort_by { |edge| {edge.to.node, edge.to.port, edge.from.node, edge.from.port} }
        json.field "groups" do
          json.object { @groups.keys.sort!.each { |id| json.field id, @groups[id] } }
        end
        json.field "comments" do
          json.object { @comments.keys.sort!.each { |id| json.field id, @comments[id] } }
        end
      end
    end

    # --- Queries -----------------------------------------------------------

    def nodes : Array(Node)
      @nodes.values
    end

    def node?(id : String) : Node?
      @nodes[id]?
    end

    def node(id : String) : Node
      @nodes[id]? || raise Error.new("unknown_node", "Unknown node #{id.inspect}")
    end

    def edges : Array(Edge)
      @edges.dup
    end

    def groups : Array(Group)
      @groups.values
    end

    def group?(id : String) : Group?
      @groups[id]?
    end

    def comments : Array(Comment)
      @comments.values
    end

    def comment?(id : String) : Comment?
      @comments[id]?
    end

    def node_type?(node : Node) : NodeType?
      registry[node.type]?
    end

    def edges_into(ref : PortRef) : Array(Edge)
      @edges.select { |edge| edge.to == ref }
    end

    def edges_from(ref : PortRef) : Array(Edge)
      @edges.select { |edge| edge.from == ref }
    end

    def edges_of(node : String) : Array(Edge)
      @edges.select(&.touches?(node))
    end

    def groups_of(node : String) : Array(Group)
      @groups.values.select(&.nodes.includes?(node))
    end

    def port_spec?(ref : PortRef) : PortSpec?
      @nodes[ref.node]?.try { |node| node_type?(node).try(&.port?(ref.port)) }
    end

    # The data type of *ref*. On a passthrough node an `any` port takes the
    # first concrete type found through its connections.
    def effective_type(ref : PortRef) : String?
      effective_type(ref, Set(String).new)
    end

    protected def effective_type(ref : PortRef, visited : Set(String)) : String?
      spec = port_spec?(ref) || return
      passthrough = @nodes[ref.node]?.try { |node| node_type?(node).try(&.passthrough?) }
      return spec.data_type unless spec.data_type == TypeSystem::ANY && passthrough
      return TypeSystem::ANY unless visited.add?(ref.node)
      @edges.each do |edge|
        other = edge.to.node == ref.node ? edge.from : (edge.from.node == ref.node ? edge.to : nil)
        next unless other && other.node != ref.node
        found = effective_type(other, visited)
        return found if found && found != TypeSystem::ANY
      end
      TypeSystem::ANY
    end

    # Checks whether an edge from output *from* to input *to* may be added.
    def check_connection(from : PortRef, to : PortRef) : ConnectionCheck
      source = port_spec?(from) || return missing_port(from)
      target = port_spec?(to) || return missing_port(to)
      unless source.output? && target.input?
        return ConnectionCheck.reject("direction", "Edges run from an output to an input")
      end
      edge = Edge.new(from, to)
      return ConnectionCheck.reject("duplicate", "#{from} is already connected to #{to}") if @edges.includes?(edge)
      from_type, to_type = effective_type(from) || TypeSystem::ANY, effective_type(to) || TypeSystem::ANY
      fit = registry.types.check(from_type, to_type)
      if fit.incompatible?
        return ConnectionCheck.reject("type_mismatch", "Cannot connect #{from_type} to #{to_type}")
      end
      replaces = [] of Edge
      replaces.concat(edges_into(to)) if target.multiplicity.single?
      replaces.concat(edges_from(from)) if source.multiplicity.single?
      replaces.uniq!
      if creates_cycle?(from.node, to.node, replaces)
        return ConnectionCheck.reject("cycle", "Connecting #{from} to #{to} would create a cycle")
      end
      ConnectionCheck.new(conversion: registry.types.conversion(from_type, to_type), replaces: replaces)
    end

    private def missing_port(ref : PortRef) : ConnectionCheck
      node = @nodes[ref.node]? || return ConnectionCheck.reject("unknown_node", "Unknown node #{ref.node.inspect}")
      return ConnectionCheck.reject("unknown_node_type", "Node #{ref.node} has unknown type #{node.type.inspect}") unless node_type?(node)
      ConnectionCheck.reject("unknown_port", "Node #{ref.node} has no port #{ref.port.inspect}")
    end

    private def creates_cycle?(from_node : String, to_node : String, ignored : Array(Edge)) : Bool
      case registry.cycles
      in .allow? then false
      in .forbid?
        reaches?(to_node, from_node, ignored) { false }
      in .through_breakers?
        return false if breaker?(from_node) || breaker?(to_node)
        reaches?(to_node, from_node, ignored) { |node| breaker?(node) }
      end
    end

    private def breaker?(node : String) : Bool
      @nodes[node]?.try { |entry| node_type?(entry).try(&.cycle_breaker?) } || false
    end

    # Whether *goal* is reachable from *start* along edges, not entering
    # nodes for which the block is true.
    private def reaches?(start : String, goal : String, ignored : Array(Edge), &skip : String -> Bool) : Bool
      return true if start == goal
      pending = [start]
      seen = Set{start}
      until pending.empty?
        current = pending.pop
        @edges.each do |edge|
          next unless edge.from.node == current
          next if ignored.includes?(edge)
          following = edge.to.node
          return true if following == goal
          next if skip.call(following) || !seen.add?(following)
          pending << following
        end
      end
      false
    end

    # Every node feeding *id*, directly or not.
    def upstream(id : String) : Set(String)
      walk(id) { |current| @edges.select { |edge| edge.to.node == current }.map(&.from.node) }
    end

    # Every node fed by *id*, directly or not; what to re-evaluate when it changes.
    def downstream(id : String) : Set(String)
      walk(id) { |current| @edges.select { |edge| edge.from.node == current }.map(&.to.node) }
    end

    private def walk(id : String, &neighbors : String -> Array(String)) : Set(String)
      found = Set(String).new
      pending = [id]
      until pending.empty?
        neighbors.call(pending.pop).each { |node| pending << node if node != id && found.add?(node) }
      end
      found
    end

    # Node ids in dependency order (sources first, ties by id). Edges leaving
    # a cycle breaker are ignored under `CyclePolicy::ThroughBreakers`.
    # Raises `Error` (`cycle`) if the graph has a cycle.
    def topological_order : Array(String)
      counted = @edges.reject { |edge| registry.cycles.through_breakers? && breaker?(edge.from.node) }
      incoming = @nodes.keys.to_h { |id| {id, 0} }
      counted.each { |edge| incoming[edge.to.node] += 1 }
      ready = incoming.select { |_, count| count == 0 }.keys.sort!
      order = [] of String
      until ready.empty?
        current = ready.shift
        order << current
        counted.each do |edge|
          next unless edge.from.node == current
          incoming[edge.to.node] -= 1
          if incoming[edge.to.node] == 0
            index = ready.bsearch_index { |id| id >= edge.to.node } || ready.size
            ready.insert(index, edge.to.node)
          end
        end
      end
      unless order.size == @nodes.size
        stuck = (@nodes.keys - order).sort!
        raise Error.new("cycle", "The graph has a cycle through #{stuck.join(", ")}")
      end
      order
    end

    # A fresh id starting with *prefix* (`noise`, `noise_2`, …).
    def unique_id(prefix : String) : String
      base = prefix.gsub(/[^A-Za-z0-9_\-:]/, "_")
      base = "node" if base.empty?
      return base unless taken?(base)
      index = 2
      while taken?("#{base}_#{index}")
        index += 1
      end
      "#{base}_#{index}"
    end

    private def taken?(id : String) : Bool
      @nodes.has_key?(id) || @groups.has_key?(id) || @comments.has_key?(id)
    end

    # Reports every problem in the graph: unknown types, ports and nodes,
    # type mismatches, too many edges on a single port, required inputs with
    # neither an edge nor an inline value, and cycles the graph kind forbids.
    def validate : Array(Diagnostic)
      problems = [] of Diagnostic
      @nodes.keys.sort!.each { |id| validate_node(@nodes[id], problems) }
      @edges.each_with_index { |edge, index| validate_edge(edge, "$.edges[#{index}]", problems) }
      @groups.keys.sort!.each do |id|
        @groups[id].nodes.each do |member|
          problems << Diagnostic.new("unknown_node", "Group #{id} contains unknown node #{member.inspect}", "$.groups.#{id}.nodes") unless @nodes.has_key?(member)
        end
      end
      unless registry.cycles.allow?
        begin
          topological_order
        rescue error : Error
          problems << Diagnostic.new("cycle", error.message || "The graph has a cycle", "$.edges")
        end
      end
      problems
    end

    private def validate_node(node : Node, problems : Array(Diagnostic)) : Nil
      id = node.id
      unless type = node_type?(node)
        problems << Diagnostic.new("unknown_node_type", "Node #{id} has unknown type #{node.type.inspect}", "$.nodes.#{id}.type", id)
        return
      end
      type.ports.each do |port|
        ref = PortRef.new(id, port.name)
        count = port.input? ? edges_into(ref).size : edges_from(ref).size
        if port.multiplicity.single? && count > 1
          problems << Diagnostic.new("too_many_edges", "#{ref} accepts one edge but has #{count}", "$.nodes.#{id}", id, port.name)
        end
        if port.input? && port.required? && count == 0 && !node.properties.has_key?(port.name)
          problems << Diagnostic.new("unconnected_input", "#{ref} needs an edge or a value", "$.nodes.#{id}", id, port.name)
        end
      end
    end

    private def validate_edge(edge : Edge, path : String, problems : Array(Diagnostic)) : Nil
      source, target = port_spec?(edge.from), port_spec?(edge.to)
      if !source || !target
        return if {edge.from, edge.to}.any? { |ref| (node = @nodes[ref.node]?) && !node_type?(node) }
        missing = source ? edge.to : edge.from
        problems << Diagnostic.new("unknown_port", "Edge references unknown port #{missing}", path, missing.node, missing.port)
      elsif !source.output? || !target.input?
        problems << Diagnostic.new("direction", "Edge #{edge.from} -> #{edge.to} must run from an output to an input", path, edge.to.node, edge.to.port)
      else
        from_type, to_type = effective_type(edge.from) || TypeSystem::ANY, effective_type(edge.to) || TypeSystem::ANY
        if registry.types.check(from_type, to_type).incompatible?
          problems << Diagnostic.new("type_mismatch", "Edge #{edge.from} -> #{edge.to} connects #{from_type} to #{to_type}", path, edge.to.node, edge.to.port)
        end
      end
    end

    # Raises the first problem `#validate` finds as an `Error`.
    def validate! : Nil
      if problem = validate.first?
        raise Error.new(problem.code, problem.message, problem.path)
      end
    end

    # --- Editing -----------------------------------------------------------

    # Applies *operations* atomically and returns the operations that undo
    # them. On failure nothing changes and the `Error` is raised. With
    # *expected_revision*, raises `revision_conflict` unless it matches.
    def apply(operations : Enumerable(Operation), expected_revision : UInt64? = nil) : Array(Operation)
      if expected_revision && expected_revision != revision
        raise Error.new("revision_conflict", "Expected revision #{expected_revision} but the graph is at #{revision}")
      end
      inverse = [] of Operation
      count = 0
      operations.each_with_index do |operation, index|
        inverse = operation.apply(self) + inverse
        count += 1
      rescue error : Error
        inverse.each(&.apply(self))
        raise Error.new(error.code, error.message || error.code, error.path || "$[#{index}]")
      end
      @revision += 1 if count > 0
      inverse
    end

    # `#apply` over JSON operations; returns the inverse as JSON.
    def apply_json(operations : Array(JSON::Any), expected_revision : UInt64? = nil) : Array(JSON::Any)
      parsed = operations.map_with_index { |value, index| Operation.from_json(value, "$[#{index}]") }
      apply(parsed, expected_revision).map { |operation| JSON.parse(operation.to_json) }
    end

    protected def insert_node(node : Node) : Nil
      raise Error.new("invalid_id", "Invalid node id #{node.id.inspect}") unless Graph.valid_id?(node.id)
      raise Error.new("duplicate_id", "Id #{node.id.inspect} is already used") if taken?(node.id)
      raise Error.new("invalid_value", "Node positions must be finite") unless node.x.finite? && node.y.finite?
      @nodes[node.id] = node
    end

    protected def delete_node(id : String) : Node
      @edges.reject!(&.touches?(id))
      @groups.each_value { |group| group.nodes = group.nodes - [id] }
      @nodes.delete(id) || raise Error.new("unknown_node", "Unknown node #{id.inspect}")
    end

    protected def insert_edge(edge : Edge) : Nil
      @edges << edge
    end

    protected def delete_edge(edge : Edge) : Nil
      @edges.delete(edge)
    end

    protected def insert_group(group : Group) : Nil
      raise Error.new("invalid_id", "Invalid group id #{group.id.inspect}") unless Graph.valid_id?(group.id)
      raise Error.new("duplicate_id", "Id #{group.id.inspect} is already used") if taken?(group.id)
      group.nodes.each { |member| node(member) }
      @groups[group.id] = group
    end

    protected def delete_group(id : String) : Group
      @groups.delete(id) || raise Error.new("unknown_group", "Unknown group #{id.inspect}")
    end

    protected def group(id : String) : Group
      @groups[id]? || raise Error.new("unknown_group", "Unknown group #{id.inspect}")
    end

    protected def insert_comment(comment : Comment) : Nil
      raise Error.new("invalid_id", "Invalid comment id #{comment.id.inspect}") unless Graph.valid_id?(comment.id)
      raise Error.new("duplicate_id", "Id #{comment.id.inspect} is already used") if taken?(comment.id)
      @comments[comment.id] = comment
    end

    protected def delete_comment(id : String) : Comment
      @comments.delete(id) || raise Error.new("unknown_comment", "Unknown comment #{id.inspect}")
    end

    protected def comment(id : String) : Comment
      @comments[id]? || raise Error.new("unknown_comment", "Unknown comment #{id.inspect}")
    end
  end
end
