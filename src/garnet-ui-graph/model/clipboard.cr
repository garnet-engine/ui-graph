require "json"

module Garnet::UIGraph
  # Copies part of a graph to text and pastes it back as operations with
  # fresh ids, so copy, paste and duplicate are ordinary undoable edits.
  module Clipboard
    FORMAT = "garnet-ui-graph-clipboard-v1"

    # The operations a paste produces, and the ids it created.
    record Paste, operations : Array(Operation), nodes : Array(String), comments : Array(String)

    # Serializes *nodes* (with the edges between them) and *comments*.
    def self.copy(graph : Graph, nodes : Enumerable(String), comments : Enumerable(String) = [] of String) : String
      ids = nodes.to_set
      JSON.build do |json|
        json.object do
          json.field "format", FORMAT
          json.field "kind", graph.registry.kind
          json.field "nodes" do
            json.object do
              ids.to_a.sort!.each { |id| graph.node?(id).try { |node| json.field id, node } }
            end
          end
          json.field "edges", graph.edges.select { |edge| ids.includes?(edge.from.node) && ids.includes?(edge.to.node) }
          json.field "comments" do
            json.object do
              comments.to_a.sort.each { |id| graph.comment?(id).try { |comment| json.field id, comment } }
            end
          end
        end
      end
    end

    # Operations that add the clipboard *text* to *graph*, offset by
    # (*dx*, *dy*). Returns `nil` when *text* isn't a clipboard fragment for
    # this graph kind. Nodes of types the registry lacks are skipped.
    def self.paste(graph : Graph, text : String, dx : Float64 = 0.0, dy : Float64 = 0.0) : Paste?
      tree = JSON.parse(text) rescue return
      object = tree.as_h? || return
      return unless object["format"]?.try(&.as_s?) == FORMAT && object["kind"]?.try(&.as_s?) == graph.registry.kind
      fragment = Graph.parse(graph.registry, tree) rescue return
      reserved = Set(String).new
      fresh = ->(prefix : String) do
        id = graph.unique_id(prefix)
        index = 2
        while reserved.includes?(id)
          id = graph.unique_id("#{prefix}_#{index}")
          index += 1
        end
        reserved << id
        id
      end
      renamed = {} of String => String
      operations = [] of Operation
      fragment.nodes.sort_by(&.id).each do |node|
        next unless graph.registry[node.type]?
        id = renamed[node.id] = fresh.call(node.id)
        operations << AddNode.new(id, node.type, node.x + dx, node.y + dy, title: node.title, properties: node.properties)
      end
      fragment.edges.each do |edge|
        from, to = renamed[edge.from.node]?, renamed[edge.to.node]?
        operations << Connect.new(PortRef.new(from, edge.from.port), PortRef.new(to, edge.to.port)) if from && to
      end
      comments = fragment.comments.sort_by(&.id).map do |comment|
        id = fresh.call(comment.id)
        operations << AddComment.new(id, comment.text, comment.rect.offset(dx, dy), comment.color)
        id
      end
      Paste.new(operations, renamed.values, comments)
    end
  end

  # Undo and redo stacks of inverse batches, for hosts that keep history
  # outside a `SceneData::AssetDocument`.
  class History
    getter graph : Graph
    @undo = [] of Array(Operation)
    @redo = [] of Array(Operation)

    def initialize(@graph : Graph, @limit : Int32 = 200)
      raise ArgumentError.new("History limit must be positive") unless @limit > 0
    end

    # Applies *operations* as one undoable step and returns their inverse.
    def apply(operations : Enumerable(Operation), expected_revision : UInt64? = nil) : Array(Operation)
      inverse = graph.apply(operations, expected_revision)
      unless inverse.empty?
        @undo << inverse
        @undo.shift if @undo.size > @limit
        @redo.clear
      end
      inverse
    end

    def undo : Bool
      batch = @undo.pop? || return false
      @redo << graph.apply(batch)
      true
    end

    def redo : Bool
      batch = @redo.pop? || return false
      @undo << graph.apply(batch)
      true
    end

    def can_undo? : Bool
      !@undo.empty?
    end

    def can_redo? : Bool
      !@redo.empty?
    end
  end
end
