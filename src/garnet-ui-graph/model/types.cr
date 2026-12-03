require "json"

module Garnet::UIGraph
  # A problem with a graph, an operation or its JSON, with a stable `#code`
  # (`unknown_node`, `type_mismatch`, `cycle`, `revision_conflict`, …) and the
  # JSON `#path` of the offending value when there is one.
  class Error < Exception
    getter code : String
    getter path : String?

    def initialize(@code : String, message : String, @path : String? = nil)
      super(message)
    end

    def to_json(json : JSON::Builder) : Nil
      json.object do
        json.field "code", code
        json.field "message", message
        json.field "path", path if path
      end
    end
  end

  enum PortDirection
    In
    Out
  end

  # How many edges a port accepts. A `Single` input replaces its edge on
  # connect; a `Single` output (an exec pin, say) does the same.
  enum Multiplicity
    Single
    Multiple
  end

  # One endpoint of an edge: a node id and one of its port names. Written to
  # JSON as `["node", "port"]`; parsed from that or from `"node.port"`.
  record PortRef, node : String, port : String do
    def self.parse(value : JSON::Any, path : String) : PortRef
      if text = value.as_s?
        node, dot, port = text.rpartition('.')
        raise Error.new("invalid_value", "Expected \"node.port\" but got #{text.inspect}", path) if dot.empty? || node.empty? || port.empty?
        return new(node, port)
      end
      if (pair = value.as_a?) && pair.size == 2 && (node = pair[0].as_s?) && (port = pair[1].as_s?)
        return new(node, port)
      end
      raise Error.new("invalid_value", "Expected a port as [\"node\", \"port\"] or \"node.port\"", path)
    end

    def to_json(json : JSON::Builder) : Nil
      json.array do
        json.string node
        json.string port
      end
    end

    def to_s(io : IO) : Nil
      io << node << '.' << port
    end
  end

  # A typed pin on a node type.
  struct PortSpec
    getter name : String, direction : PortDirection, data_type : String
    getter multiplicity : Multiplicity, label : String
    # Whether validation reports the input when it has neither an edge nor
    # a property of the same name (an inline value).
    getter? required : Bool

    def initialize(@name, @direction, @data_type, @multiplicity, label : String? = nil, @required = false)
      raise ArgumentError.new("Invalid port name #{name.inspect}") unless Graph.valid_id?(name)
      @label = label || name
    end

    # An input port; inputs default to one edge each.
    def self.input(name : String, data_type : String, *, label : String? = nil,
                   multiplicity : Multiplicity = :single, required : Bool = false) : PortSpec
      new(name, :in, data_type, multiplicity, label, required)
    end

    # An output port; outputs default to any number of edges.
    def self.output(name : String, data_type : String, *, label : String? = nil,
                    multiplicity : Multiplicity = :multiple) : PortSpec
      new(name, :out, data_type, multiplicity, label)
    end

    def input? : Bool
      direction.in?
    end

    def output? : Bool
      direction.out?
    end
  end

  # Describes one kind of node: its ports, default properties and how the
  # search popup finds it.
  class NodeType
    getter id : String, title : String, category : String
    getter ports : Array(PortSpec)
    # Default property values; a node stores only the values it overrides.
    getter properties : Hash(String, JSON::Any)
    getter keywords : Array(String), description : String
    # Width of the node box in graph units.
    getter width : Float64
    # `any`-typed ports on a passthrough node take the type of whatever is
    # connected to the node (a reroute).
    getter? passthrough : Bool
    # Under `CyclePolicy::ThroughBreakers` a cycle is allowed when it passes
    # through a node of a breaker type (a `delay`, say).
    getter? cycle_breaker : Bool

    def initialize(@id : String, @title : String, ports : Enumerable(PortSpec) = [] of PortSpec, *,
                   @category : String = "", properties : Hash(String, JSON::Any) = {} of String => JSON::Any,
                   keywords : Enumerable(String) = [] of String, @description : String = "",
                   @width : Float64 = 160.0, @passthrough : Bool = false, @cycle_breaker : Bool = false)
      raise ArgumentError.new("Node type ids must not be empty") if id.empty?
      raise ArgumentError.new("Node width must be positive") unless width.finite? && width > 0
      @ports = ports.to_a
      @properties = properties.dup
      @keywords = keywords.to_a
      names = @ports.map(&.name)
      raise ArgumentError.new("Node type #{id} repeats a port name") unless names.uniq.size == names.size
    end

    def inputs : Array(PortSpec)
      ports.select(&.input?)
    end

    def outputs : Array(PortSpec)
      ports.select(&.output?)
    end

    def port?(name : String) : PortSpec?
      ports.find { |port| port.name == name }
    end

    REROUTE_ID = "reroute"

    # The built-in reroute node: one passthrough `any` input and output.
    def self.reroute : NodeType
      new(REROUTE_ID, "Reroute", [PortSpec.input("in", TypeSystem::ANY), PortSpec.output("out", TypeSystem::ANY)],
        category: "Utility", keywords: ["dot", "knot", "wire"], width: 16.0, passthrough: true)
    end

    def reroute? : Bool
      id == REROUTE_ID
    end
  end

  enum Compatibility
    Exact
    Converted
    Incompatible
  end

  # Port data types and the implicit conversions allowed between them.
  # `any` matches every type in both directions.
  class TypeSystem
    ANY = "any"

    @conversions = {} of Tuple(String, String) => String

    # Allows an edge from *from* to *to*, recorded as conversion *name* (the
    # importer inserts it).
    def allow_conversion(from : String, to : String, name : String = "#{from}_to_#{to}") : self
      raise ArgumentError.new("A type always converts to itself") if from == to
      @conversions[{from, to}] = name
      self
    end

    def check(from : String, to : String) : Compatibility
      return Compatibility::Exact if from == to || from == ANY || to == ANY
      @conversions.has_key?({from, to}) ? Compatibility::Converted : Compatibility::Incompatible
    end

    # The conversion an edge from *from* to *to* needs, or `nil`.
    def conversion(from : String, to : String) : String?
      @conversions[{from, to}]? unless check(from, to).exact?
    end
  end

  # Whether a graph kind may contain cycles.
  enum CyclePolicy
    Forbid
    Allow
    # Every cycle must pass through a `NodeType#cycle_breaker?` node.
    ThroughBreakers
  end

  # A node type found by `Registry#search`, with the port that would take
  # the dragged wire when the search was filtered by a port.
  record SearchResult, type : NodeType, port : String?, conversion : String?, score : Int32

  # The node types, port type rules and cycle rule of one graph kind.
  class Registry
    getter kind : String
    getter types : TypeSystem
    getter cycles : CyclePolicy
    @node_types = {} of String => NodeType

    def initialize(@kind : String = "graph", *, @cycles : CyclePolicy = :forbid,
                   @types : TypeSystem = TypeSystem.new, reroute : Bool = true)
      register(NodeType.reroute) if reroute
    end

    def register(type : NodeType) : NodeType
      raise ArgumentError.new("Node type #{type.id} is already registered") if @node_types.has_key?(type.id)
      @node_types[type.id] = type
    end

    def []?(id : String) : NodeType?
      @node_types[id]?
    end

    def [](id : String) : NodeType
      self[id]? || raise Error.new("unknown_node_type", "Unknown node type #{id.inspect}")
    end

    def node_types : Array(NodeType)
      @node_types.values
    end

    # Node types matching *query* (fuzzy over title, id, category and
    # keywords), best first. With *from*, only types with a port that can
    # connect to a dragged port of that data type and direction: an output
    # (`:out`) needs an input on the new node, and the reverse.
    def search(query : String = "", from : Tuple(String, PortDirection)? = nil, limit : Int32 = 50) : Array(SearchResult)
      needle = query.strip.downcase
      results = [] of SearchResult
      node_types.each do |type|
        score = needle.empty? ? 0 : match_score(type, needle)
        next unless score
        port = nil.as(String?)
        conversion = nil.as(String?)
        if dragged = from
          data_type, direction = dragged
          candidates = direction.out? ? type.inputs : type.outputs
          best = nil.as(PortSpec?)
          best_fit = Compatibility::Incompatible
          candidates.each do |candidate|
            fit = direction.out? ? types.check(data_type, candidate.data_type) : types.check(candidate.data_type, data_type)
            if fit < best_fit
              best, best_fit = candidate, fit
            end
          end
          next unless best
          port = best.name
          conversion = direction.out? ? types.conversion(data_type, best.data_type) : types.conversion(best.data_type, data_type)
          score += 1 if conversion
        end
        results << SearchResult.new(type, port, conversion, score)
      end
      results.sort_by! { |result| {result.score, result.type.category, result.type.title, result.type.id} }
      results.first(limit)
    end

    # Lower is better; `nil` when *needle* doesn't match.
    private def match_score(type : NodeType, needle : String) : Int32?
      title = type.title.downcase
      return 0 if title == needle
      return 2 if title.starts_with?(needle)
      return 4 if title.includes?(needle) || type.id.downcase.includes?(needle)
      return 6 if type.keywords.any?(&.downcase.includes?(needle)) || type.category.downcase.includes?(needle)
      return 8 if subsequence?(title, needle)
      nil
    end

    private def subsequence?(text : String, needle : String) : Bool
      index = 0
      needle.each_char do |char|
        found = text.index(char, index)
        return false unless found
        index = found + 1
      end
      true
    end
  end
end
