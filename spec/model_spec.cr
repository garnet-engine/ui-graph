require "spec"
require "../src/garnet-ui-graph/model"

alias G = Garnet::UIGraph

private def must(value : T?) : T forall T
  value.should_not be_nil
  value.as(T)
end

private def texture_registry(cycles : G::CyclePolicy = :forbid) : G::Registry
  types = G::TypeSystem.new.allow_conversion("gray", "color", "gray_to_color")
  registry = G::Registry.new("texgraph", cycles: cycles, types: types)
  registry.register(G::NodeType.new("perlin", "Perlin Noise", [G::PortSpec.output("out", "gray")],
    category: "Noise", keywords: ["cloud"], properties: {"scale" => JSON::Any.new(12_i64)}))
  registry.register(G::NodeType.new("blend", "Blend", [
    G::PortSpec.input("a", "color", required: true), G::PortSpec.input("b", "color"),
    G::PortSpec.output("out", "color"),
  ], category: "Filters"))
  registry.register(G::NodeType.new("levels", "Levels", [G::PortSpec.input("in", "gray"), G::PortSpec.output("out", "gray")],
    category: "Filters"))
  registry.register(G::NodeType.new("delay", "Delay", [G::PortSpec.input("in", "gray"), G::PortSpec.output("out", "gray")],
    category: "Flow", cycle_breaker: true))
  registry.register(G::NodeType.new("mix", "Mix", [G::PortSpec.input("in", "gray", multiplicity: :multiple), G::PortSpec.output("out", "gray")],
    category: "Filters"))
  registry
end

private def ops(json : String) : Array(JSON::Any)
  JSON.parse(json).as_a
end

private def ref(text : String) : G::PortRef
  node, _, port = text.partition('.')
  G::PortRef.new(node, port)
end

private def sample_graph(cycles : G::CyclePolicy = :forbid) : G::Graph
  graph = G::Graph.new(texture_registry(cycles))
  graph.apply_json(ops(<<-JSON))
    [
      {"op": "add_node", "id": "noise", "type": "perlin", "position": [0, 0]},
      {"op": "add_node", "id": "lv", "type": "levels", "position": [200, 0]},
      {"op": "add_node", "id": "mixer", "type": "blend", "position": [400, 0]},
      {"op": "connect", "from": "noise.out", "to": "lv.in"},
      {"op": "connect", "from": ["lv", "out"], "to": ["mixer", "a"]}
    ]
    JSON
  graph
end

describe G::Graph do
  it "applies a batch atomically, advances the revision and returns an inverse that restores the tree" do
    graph = sample_graph
    graph.revision.should eq(1)
    before = graph.tree
    inverse = graph.apply_json(ops(<<-JSON))
      [
        {"op": "move_nodes", "nodes": ["noise", "lv"], "delta": [10, -5]},
        {"op": "set_property", "node": "noise", "name": "scale", "value": 4},
        {"op": "set_title", "node": "lv", "title": "Contrast"},
        {"op": "remove_node", "id": "mixer"},
        {"op": "group", "id": "g1", "title": "Base", "nodes": ["noise", "lv"]},
        {"op": "add_comment", "id": "c1", "text": "tweak me", "rect": [0, 200, 120, 60]},
        {"op": "update_group", "id": "g1", "title": "Base noise", "color": "#335577ff"},
        {"op": "update_comment", "id": "c1", "text": "done"}
      ]
      JSON
    graph.revision.should eq(2)
    graph.node("noise").x.should eq(10.0)
    graph.node("noise").properties["scale"].should eq(JSON::Any.new(4_i64))
    graph.node("lv").title.should eq("Contrast")
    graph.node?("mixer").should be_nil
    graph.edges.size.should eq(1)
    group = must(graph.group?("g1"))
    group.title.should eq("Base noise")
    group.color.should eq("#335577ff")
    group.rect.x.should eq(10.0 - G::AddGroup::GROUP_PADDING)
    must(graph.comment?("c1")).text.should eq("done")

    graph.apply_json(inverse)
    graph.tree.should eq(before)
    graph.revision.should eq(3)
  end

  it "restores edges and group memberships when a removed node comes back" do
    graph = sample_graph
    graph.apply_json(ops(%([{"op": "group", "id": "g", "nodes": ["lv", "noise"], "rect": [-20, -40, 500, 200]}])))
    before = graph.tree
    inverse = graph.apply([G::RemoveNode.new("lv")])
    graph.edges.should be_empty
    must(graph.group?("g")).nodes.should eq(["noise"])
    restore = inverse.first.as(G::AddNode)
    restore.edges.size.should eq(2)
    restore.groups.should eq(["g"])
    graph.apply(inverse)
    graph.tree.should eq(before)
  end

  it "rolls back every earlier operation when one in the batch fails" do
    graph = sample_graph
    before = graph.tree
    error = expect_raises(G::Error) do
      graph.apply_json(ops(<<-JSON))
        [
          {"op": "remove_node", "id": "noise"},
          {"op": "move_nodes", "nodes": ["lv"], "delta": [5, 5]},
          {"op": "connect", "from": "lv.out", "to": "nowhere.in"}
        ]
        JSON
    end
    error.code.should eq("unknown_node")
    error.path.should eq("$[2]")
    graph.tree.should eq(before)
    graph.revision.should eq(1)
  end

  it "guards a batch with the expected revision" do
    graph = sample_graph
    error = expect_raises(G::Error) { graph.apply([G::MoveNodes.new(["lv"], 1.0, 1.0)], expected_revision: 0_u64) }
    error.code.should eq("revision_conflict")
    graph.apply([G::MoveNodes.new(["lv"], 1.0, 1.0)], expected_revision: 1_u64)
    graph.revision.should eq(2)
  end

  it "replaces the edge held by a single input and undoes the replacement" do
    graph = sample_graph
    graph.apply([G::AddNode.new("n2", "perlin", 0.0, 100.0)])
    before = graph.tree
    inverse = graph.apply([G::Connect.new(ref("n2.out"), ref("lv.in"))])
    graph.edges_into(ref("lv.in")).map(&.from).should eq([ref("n2.out")])
    inverse.map(&.op).should eq(["disconnect", "connect"])
    graph.apply(inverse)
    graph.tree.should eq(before)
  end

  it "keeps every edge on a multiple input and disconnects by target or by source" do
    graph = sample_graph
    graph.apply_json(ops(<<-JSON))
      [
        {"op": "add_node", "id": "m", "type": "mix"},
        {"op": "connect", "from": "noise.out", "to": "m.in"},
        {"op": "connect", "from": "lv.out", "to": "m.in"}
      ]
      JSON
    graph.edges_into(ref("m.in")).size.should eq(2)
    inverse = graph.apply_json(ops(%([{"op": "disconnect", "to": "m.in"}])))
    graph.edges_into(ref("m.in")).should be_empty
    inverse.size.should eq(2)
    graph.apply_json(inverse)
    graph.apply_json(ops(%([{"op": "disconnect", "from": "noise.out"}])))
    graph.edges_from(ref("noise.out")).should be_empty
    expect_raises(G::Error, /No edge/) { graph.apply_json(ops(%([{"op": "disconnect", "from": "noise.out"}]))) }
  end

  it "parses and serializes documents sorted by id" do
    registry = texture_registry
    source = <<-JSON
      {"nodes": {"b": {"type": "levels", "position": [1, 2]}, "a": {"type": "perlin", "title": "Seed",
      "properties": {"scale": 3}}}, "edges": [{"from": "a.out", "to": ["b", "in"]}],
      "groups": {"g": {"title": "G", "rect": [0, 0, 10, 10], "nodes": ["b", "a"]}},
      "comments": {"c": {"text": "hi", "rect": [5, 5, 50, 20], "color": "#ff0000ff"}}}
      JSON
    graph = G::Graph.parse(registry, source)
    tree = graph.tree
    tree["nodes"].as_h.keys.should eq(["a", "b"])
    tree["edges"][0]["from"].should eq(JSON.parse(%(["a", "out"])))
    tree["groups"]["g"]["nodes"].should eq(JSON.parse(%(["a", "b"])))
    G::Graph.parse(registry, graph.to_json).tree.should eq(tree)
    expect_raises(G::Error, /unknown node/) { G::Graph.parse(registry, %({"nodes": {}, "edges": [{"from": "x.out", "to": "y.in"}]})) }
    expect_raises(G::Error, /Invalid id/) { G::Graph.parse(registry, %({"nodes": {"a.b": {"type": "perlin"}}})) }
  end

  it "reports structured errors for malformed operations" do
    graph = sample_graph
    {
      %({"op": "explode"})                                       => "unknown_operation",
      %({"op": "add_node", "type": "perlin"})                    => "missing_field",
      %({"op": "add_node", "id": "x", "type": "?"})              => "unknown_node_type",
      %({"op": "add_node", "id": "lv", "type": "perlin"})        => "duplicate_id",
      %({"op": "add_node", "id": "a b", "type": "perlin"})       => "invalid_id",
      %({"op": "connect", "from": "noise", "to": "lv.in"})       => "invalid_value",
      %({"op": "move_nodes", "nodes": ["zz"], "delta": [1, 1]})  => "unknown_node",
      %({"op": "ungroup", "id": "zz"})                           => "unknown_group",
      %({"op": "add_comment", "id": "c", "rect": [0, 0, -1, 4]}) => "out_of_range",
      %({"op": "group", "id": "g"})                              => "missing_field",
    }.each do |json, code|
      error = expect_raises(G::Error) { graph.apply_json([JSON.parse(json)]) }
      error.code.should eq(code)
    end
    graph.revision.should eq(1)
  end
end

describe "connection validation" do
  it "accepts exact matches, records implicit conversions and rejects mismatches" do
    graph = sample_graph
    graph.apply([G::AddNode.new("b2", "blend"), G::AddNode.new("lv2", "levels")])
    graph.check_connection(ref("lv.out"), ref("b2.b")).conversion.should eq("gray_to_color")
    graph.check_connection(ref("lv.out"), ref("b2.b")).converted?.should be_true
    mismatch = graph.check_connection(ref("b2.out"), ref("lv2.in"))
    mismatch.ok?.should be_false
    mismatch.code.should eq("type_mismatch")
    graph.check_connection(ref("lv2.in"), ref("lv.in")).code.should eq("direction")
    graph.check_connection(ref("noise.out"), ref("lv.in")).code.should eq("duplicate")
    graph.check_connection(ref("noise.nope"), ref("lv2.in")).code.should eq("unknown_port")
    graph.check_connection(ref("noise.out"), ref("lv2.in")).replaces.should be_empty
    graph.check_connection(ref("lv2.out"), ref("lv.in")).replaces.size.should eq(1)
  end

  it "forbids cycles, allows them per graph kind, or requires a breaker node" do
    forbid = sample_graph
    forbid.apply([G::AddNode.new("l2", "levels"), G::Connect.new(ref("lv.out"), ref("l2.in"))])
    forbid.check_connection(ref("l2.out"), ref("lv.in")).code.should eq("cycle")
    forbid.check_connection(ref("lv.out"), ref("lv.in")).code.should eq("cycle")

    allow = sample_graph(:allow)
    allow.apply([G::AddNode.new("l2", "levels"), G::Connect.new(ref("lv.out"), ref("l2.in"))])
    allow.check_connection(ref("l2.out"), ref("lv.in")).ok?.should be_true

    breakers = sample_graph(:through_breakers)
    breakers.apply([G::AddNode.new("l2", "levels"), G::AddNode.new("d", "delay"),
                    G::Connect.new(ref("lv.out"), ref("l2.in"))])
    breakers.check_connection(ref("l2.out"), ref("lv.in")).code.should eq("cycle")
    breakers.apply([G::Connect.new(ref("l2.out"), ref("d.in"))])
    breakers.check_connection(ref("d.out"), ref("lv.in")).ok?.should be_true
    breakers.apply([G::Connect.new(ref("d.out"), ref("lv.in"))])
    breakers.validate.map(&.code).should_not contain("cycle")
    breakers.topological_order.index!("d").should be > breakers.topological_order.index!("l2")
  end

  it "types reroute nodes through their connections" do
    graph = sample_graph
    graph.apply([G::AddNode.new("r", "reroute"), G::AddNode.new("l2", "levels"), G::AddNode.new("b2", "blend")])
    graph.effective_type(ref("r.out")).should eq("any")
    graph.check_connection(ref("r.out"), ref("b2.b")).ok?.should be_true
    graph.apply([G::Connect.new(ref("noise.out"), ref("r.in"))])
    graph.effective_type(ref("r.out")).should eq("gray")
    graph.check_connection(ref("r.out"), ref("l2.in")).conversion.should be_nil
    graph.check_connection(ref("r.out"), ref("b2.b")).conversion.should eq("gray_to_color")
  end
end

describe "graph queries" do
  it "orders nodes topologically, walks dependencies and reports cycles" do
    graph = sample_graph
    graph.apply([G::AddNode.new("other", "perlin")])
    graph.topological_order.should eq(["noise", "lv", "mixer", "other"])
    graph.upstream("mixer").should eq(Set{"noise", "lv"})
    graph.downstream("noise").should eq(Set{"lv", "mixer"})
    cyclic = sample_graph(:allow)
    cyclic.apply([G::Connect.new(ref("lv.out"), ref("lv.in"))])
    expect_raises(G::Error, /cycle/) { cyclic.topological_order }
    cyclic.validate.map(&.code).should_not contain("cycle")
  end

  it "validates unknown types, ports, multiplicity, required inputs, mismatches and cycles" do
    registry = texture_registry
    source = <<-JSON
      {"nodes": {"x": {"type": "gone"}, "b": {"type": "blend"}, "l": {"type": "levels"}, "n": {"type": "perlin"},
      "n2": {"type": "perlin"}}, "edges": [{"from": "n.out", "to": "l.in"}, {"from": "n2.out", "to": "l.in"},
      {"from": "b.out", "to": "l.in"}, {"from": "n.bogus", "to": "b.b"}, {"from": "x.out", "to": "b.b"},
      {"from": "l.in", "to": "n.out"}],
      "groups": {"g": {"rect": [0, 0, 1, 1], "nodes": ["ghost"]}}}
      JSON
    graph = G::Graph.parse(registry, source)
    codes = graph.validate.map(&.code)
    codes.should contain("unknown_node_type")
    codes.should contain("too_many_edges")
    codes.should contain("unconnected_input")
    codes.should contain("unknown_port")
    codes.should contain("type_mismatch")
    codes.should contain("direction")
    codes.should contain("unknown_node")
    expect_raises(G::Error) { graph.validate! }
    graph.apply([G::SetProperty.new("b", "a", JSON::Any.new("#ffffffff"))])
    graph.validate.map(&.code).should_not contain("unconnected_input")
    sample_graph.validate.should be_empty
  end

  it "allocates unique ids" do
    graph = sample_graph
    graph.unique_id("noise").should eq("noise_2")
    graph.unique_id("fresh").should eq("fresh")
    graph.unique_id("odd name!").should eq("odd_name_")
  end
end

describe G::Registry do
  it "searches by fuzzy text and by compatible port type" do
    registry = texture_registry
    registry.search("perl").first.type.id.should eq("perlin")
    registry.search("cloud").map(&.type.id).should eq(["perlin"])
    registry.search("pn").map(&.type.id).should contain("perlin")
    registry.search("zzz").should be_empty
    from_gray = registry.search("", {"gray", G::PortDirection::Out})
    ids = from_gray.map(&.type.id)
    ids.should contain("levels")
    ids.should contain("blend")
    ids.should_not contain("perlin")
    ids.index!("levels").should be < ids.index!("blend")
    from_gray.find!(&.type.id.==("blend")).conversion.should eq("gray_to_color")
    into_color = registry.search("", {"color", G::PortDirection::In}).map(&.type.id)
    into_color.should contain("blend")
    into_color.should contain("perlin")
    expect_raises(ArgumentError) { registry.register(G::NodeType.new("perlin", "Again")) }
    expect_raises(G::Error) { registry["missing"] }
  end
end

describe G::Clipboard do
  it "copies nodes with internal edges and pastes them with fresh ids as one undoable batch" do
    graph = sample_graph
    graph.apply([G::AddComment.new("note", "hi", G::Rect.new(0.0, 0.0, 100.0, 40.0))])
    text = G::Clipboard.copy(graph, ["noise", "lv"], ["note"])
    paste = must(G::Clipboard.paste(graph, text, 30.0, 30.0))
    paste.nodes.should eq(["lv_2", "noise_2"])
    paste.comments.should eq(["note_2"])
    before = graph.tree
    inverse = graph.apply(paste.operations)
    graph.node("noise_2").x.should eq(30.0)
    graph.edges_into(ref("lv_2.in")).map(&.from).should eq([ref("noise_2.out")])
    graph.edges_into(ref("mixer.a")).size.should eq(1)
    graph.apply(inverse)
    graph.tree.should eq(before)
    G::Clipboard.paste(graph, "not json").should be_nil
    G::Clipboard.paste(graph, %({"format": "other"})).should be_nil
    other_kind = G::Graph.new(G::Registry.new("logic"))
    G::Clipboard.paste(other_kind, text).should be_nil
  end
end

describe G::History do
  it "undoes and redoes batches" do
    graph = sample_graph
    history = G::History.new(graph)
    start = graph.tree
    history.apply([G::MoveNodes.new(["noise"], 5.0, 0.0)])
    moved = graph.tree
    history.can_undo?.should be_true
    history.undo.should be_true
    graph.tree.should eq(start)
    history.redo.should be_true
    graph.tree.should eq(moved)
    history.undo
    history.apply([G::SetTitle.new("lv", "x")])
    history.can_redo?.should be_false
    history.redo.should be_false
  end
end

describe G::Schema do
  it "describes documents and every operation" do
    names = G::Schema.operations["items"]["oneOf"].as_a.map(&.["properties"].["op"].["const"].as_s)
    names.should eq(G::Operation::NAMES.to_a)
    G::Schema.document(texture_registry)["properties"]["nodes"]["additionalProperties"]["properties"]["type"]["enum"]
      .as_a.map(&.as_s).should contain("perlin")
  end

  it "round-trips every operation through JSON" do
    list = [
      G::AddNode.new("a", "perlin", 1.0, 2.0, title: "T", properties: {"k" => JSON::Any.new(1_i64)},
        edges: [G::Edge.new(ref("a.out"), ref("b.in"))], groups: ["g"]),
      G::RemoveNode.new("a"), G::MoveNodes.new(["a"], 1.0, 2.0, groups: ["g"], comments: ["c"]),
      G::Connect.new(ref("a.out"), ref("b.in")), G::Disconnect.new(ref("b.in")), G::Disconnect.new(from: ref("a.out")),
      G::SetProperty.new("a", "k", JSON::Any.new(2_i64)), G::SetProperty.new("a", "k"), G::SetTitle.new("a", nil),
      G::AddGroup.new("g", "G", ["a"], rect: G::Rect.new(0.0, 0.0, 5.0, 5.0), color: "#fff"), G::Ungroup.new("g"),
      G::UpdateGroup.new("g", title: "H", nodes: [] of String), G::AddComment.new("c", "t", G::Rect.new(0.0, 0.0, 1.0, 1.0)),
      G::RemoveComment.new("c"), G::UpdateComment.new("c", text: "u", color: ""),
    ] of G::Operation
    list.each do |operation|
      json = operation.to_json
      G::Operation.from_json(JSON.parse(json)).to_json.should eq(json)
    end
  end
end
