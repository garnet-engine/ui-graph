require "json"

module Garnet::UIGraph
  # JSON Schemas of graph documents and operations, for a host's
  # `SceneData::DocumentType#document_schema` and `#operations_schema`.
  module Schema
    private PORT  = %({"oneOf": [{"type": "string", "pattern": "^[^.]+\\\\.[^.]+$"}, {"type": "array", "items": {"type": "string"}, "minItems": 2, "maxItems": 2}]})
    private POINT = %({"type": "array", "items": {"type": "number"}, "minItems": 2, "maxItems": 2})
    private RECT  = %({"type": "array", "items": {"type": "number"}, "minItems": 4, "maxItems": 4})
    private IDS   = %({"type": "array", "items": {"type": "string"}})
    private EDGE  = %({"type": "object", "required": ["from", "to"], "properties": {"from": #{PORT}, "to": #{PORT}}})

    # The schema of `Graph#tree`, with `type` restricted to *registry*'s node types.
    def self.document(registry : Registry) : JSON::Any
      types = registry.node_types.map(&.id).sort!.to_json
      JSON.parse(<<-JSON)
        {
          "type": "object",
          "properties": {
            "nodes": {"type": "object", "additionalProperties": {"type": "object", "required": ["type"], "properties": {
              "type": {"enum": #{types}}, "position": #{POINT}, "title": {"type": "string"}, "properties": {"type": "object"}}}},
            "edges": {"type": "array", "items": #{EDGE}},
            "groups": {"type": "object", "additionalProperties": {"type": "object", "required": ["rect"], "properties": {
              "title": {"type": "string"}, "rect": #{RECT}, "color": {"type": "string"}, "nodes": #{IDS}}}},
            "comments": {"type": "object", "additionalProperties": {"type": "object", "required": ["rect"], "properties": {
              "text": {"type": "string"}, "rect": #{RECT}, "color": {"type": "string"}}}}
          }
        }
        JSON
    end

    # The schema of an operations array accepted by `Graph#apply_json`.
    def self.operations : JSON::Any
      variants = {
        "add_node"       => {["id", "type"] of String, %("id": {"type": "string"}, "type": {"type": "string"}, "position": #{POINT}, "title": {"type": "string"}, "properties": {"type": "object"}, "edges": {"type": "array", "items": #{EDGE}}, "groups": #{IDS})},
        "remove_node"    => {["id"] of String, %("id": {"type": "string"})},
        "move_nodes"     => {["delta"] of String, %("nodes": #{IDS}, "delta": #{POINT}, "groups": #{IDS}, "comments": #{IDS})},
        "connect"        => {["from", "to"] of String, %("from": #{PORT}, "to": #{PORT})},
        "disconnect"     => {[] of String, %("from": #{PORT}, "to": #{PORT})},
        "set_property"   => {["node", "name"] of String, %("node": {"type": "string"}, "name": {"type": "string"}, "value": {})},
        "set_title"      => {["node"] of String, %("node": {"type": "string"}, "title": {"type": ["string", "null"]})},
        "group"          => {["id"] of String, %("id": {"type": "string"}, "title": {"type": "string"}, "nodes": #{IDS}, "rect": #{RECT}, "color": {"type": "string"})},
        "ungroup"        => {["id"] of String, %("id": {"type": "string"})},
        "update_group"   => {["id"] of String, %("id": {"type": "string"}, "title": {"type": "string"}, "nodes": #{IDS}, "rect": #{RECT}, "color": {"type": "string"})},
        "add_comment"    => {["id", "rect"] of String, %("id": {"type": "string"}, "text": {"type": "string"}, "rect": #{RECT}, "color": {"type": "string"})},
        "remove_comment" => {["id"] of String, %("id": {"type": "string"})},
        "update_comment" => {["id"] of String, %("id": {"type": "string"}, "text": {"type": "string"}, "rect": #{RECT}, "color": {"type": "string"})},
      }
      items = variants.map do |name, (required, properties)|
        %({"type": "object", "required": #{(["op"] + required).to_json}, "properties": {"op": {"const": #{name.to_json}}, #{properties}}})
      end
      JSON.parse(%({"type": "array", "items": {"oneOf": [#{items.join(", ")}]}}))
    end
  end
end
