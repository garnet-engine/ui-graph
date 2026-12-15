require "spec"
require "garnet-text-harfbuzz"
require "harfbuzz/testing"
require "../src/garnet-ui-graph/testing"

alias UG = Garnet::UIGraph

private def must(value : T?) : T forall T
  value.should_not be_nil
  value.as(T)
end

private def editor_family : Garnet::Text::FontFamily
  font = Garnet::Text::HarfBuzzFont.new(Garnet::Content::FileSource.new(HarfBuzz::Testing::SANS))
  Garnet::Text::FontFamily.new([font.as(Garnet::Text::Font)])
end

private def editor_registry : UG::Registry
  types = UG::TypeSystem.new.allow_conversion("float", "vec3")
  registry = UG::Registry.new("matgraph", types: types)
  registry.register(UG::NodeType.new("constant", "Constant", [UG::PortSpec.output("value", "float")], category: "Inputs"))
  registry.register(UG::NodeType.new("color", "Color", [UG::PortSpec.output("rgb", "vec3")], category: "Inputs"))
  registry.register(UG::NodeType.new("multiply", "Multiply", [
    UG::PortSpec.input("a", "float"), UG::PortSpec.input("b", "float"), UG::PortSpec.output("out", "float"),
  ], category: "Math", keywords: ["times"]))
  registry.register(UG::NodeType.new("output", "Surface Output", [
    UG::PortSpec.input("base_color", "vec3"), UG::PortSpec.input("roughness", "float"),
  ], category: "Output"))
  registry
end

# A graph with constant -> multiply.a, and an output node, plus a log of
# every batch the editor emits (applied through a history, as a host would).
private class Host
  getter graph : UG::Graph
  getter history : UG::History
  getter editor : UG::GraphEditor
  getter batches = [] of Array(UG::Operation)
  getter activated = [] of String

  def initialize
    @graph = UG::Graph.new(editor_registry)
    @graph.apply_json(JSON.parse(<<-JSON).as_a)
      [
        {"op": "add_node", "id": "k", "type": "constant", "position": [40, 40]},
        {"op": "add_node", "id": "mul", "type": "multiply", "position": [260, 40]},
        {"op": "add_node", "id": "out", "type": "output", "position": [480, 60]},
        {"op": "connect", "from": "k.value", "to": "mul.a"}
      ]
      JSON
    @history = UG::History.new(@graph)
    @editor = UG::GraphEditor.new(@graph, editor_family)
    @editor.minimap = false
    @editor.on_edit = ->(operations : Array(UG::Operation)) { @batches << operations; @history.apply(operations); nil }
    @editor.on_activate = ->(id : String) { @activated << id; nil }
    @editor.on_undo = -> { @history.undo; nil }
    @editor.on_redo = -> { @history.redo; nil }
  end
end

private def with_driver(width = 800, height = 500, &)
  host = Host.new
  driver = UG::GraphTestDriver.new(host.editor, width, height)
  begin
    yield host, driver
  ensure
    driver.close
  end
end

private def port(text : String) : UG::PortRef
  node, _, name = text.partition('.')
  UG::PortRef.new(node, name)
end

describe UG::GraphEditor do
  it "publishes semantic nodes for nodes, ports, edges and the canvas" do
    with_driver do |host, driver|
      driver.find!("graph-node:mul").label.should eq("Multiply")
      driver.find!("graph-port:mul:a").label.should eq("Multiply a")
      driver.find!("graph-edge:k.value->mul.a").role.should eq(Garnet::UI::Role::Button)
      canvas = driver.find!("graph-canvas")
      canvas.value.should eq("3 nodes, 0 selected")
      host.editor.minimap = true
      host.editor.select_items(["k"])
      driver.find!("graph-minimap")
      driver.find!("graph-canvas").value.should eq("3 nodes, 1 selected")
    end
  end

  it "drags a wire between compatible ports and emits one connect" do
    with_driver do |host, driver|
      from = driver.center("graph-port:mul:out")
      driver.press(*from)
      to = driver.center("graph-port:out:roughness")
      driver.move(from[0] + 20, from[1] + 10)
      host.editor.dragging?.should be_true
      driver.move(*to)
      must(host.editor.wire_feedback).ok?.should be_true
      driver.release
      host.batches.size.should eq(1)
      host.batches.last.map(&.op).should eq(["connect"])
      host.graph.edges_into(port("out.roughness")).map(&.from).should eq([port("mul.out")])
    end
  end

  it "shows live feedback for invalid and converted connections and refuses invalid drops" do
    with_driver do |host, driver|
      host.graph.apply([UG::AddNode.new("c", "color", 40.0, 220.0)])
      driver.refresh
      driver.press(*driver.center("graph-port:c:rgb"))
      driver.move(*driver.center("graph-port:mul:b"))
      feedback = must(host.editor.wire_feedback)
      feedback.ok?.should be_false
      feedback.code.should eq("type_mismatch")
      driver.release
      host.batches.should be_empty

      driver.press(*driver.center("graph-port:k:value"))
      driver.move(*driver.center("graph-port:out:base_color"))
      must(host.editor.wire_feedback).converted?.should be_true
      driver.release
      host.graph.edges_into(port("out.base_color")).size.should eq(1)
    end
  end

  it "drops a wire onto a node body at its first compatible port" do
    with_driver do |host, driver|
      driver.drag("graph-port:k:value", "graph-node:out")
      host.graph.edges_into(port("out.roughness")).map(&.from).should eq([port("k.value")])
    end
  end

  it "picks up a connected input's wire and moves or removes it" do
    with_driver do |host, driver|
      driver.drag("graph-port:mul:a", "graph-port:mul:b")
      host.batches.last.map(&.op).should eq(["disconnect", "connect"])
      host.graph.edges_into(port("mul.b")).map(&.from).should eq([port("k.value")])
      host.graph.edges_into(port("mul.a")).should be_empty

      driver.drag("graph-port:mul:b", {300, 400})
      host.batches.last.map(&.op).should eq(["disconnect"])
      host.graph.edges.should be_empty
      host.editor.search_open?.should be_false
    end
  end

  it "opens a filtered search when a wire is dropped on empty canvas and connects the chosen node" do
    with_driver do |host, driver|
      driver.drag("graph-port:k:value", {300, 380})
      host.editor.search_open?.should be_true
      results = host.editor.search_results.map(&.type.id)
      results.should eq(["multiply", "output"])
      driver.find!("graph-search-result:multiply")
      driver.type("mul")
      host.editor.search_query.should eq("mul")
      driver.find!("graph-search").label.should eq("Search nodes: mul")
      driver.click("graph-search-result:multiply")
      host.editor.search_open?.should be_false
      created = host.editor.selection.nodes.first
      created.should eq("multiply")
      host.batches.last.map(&.op).should eq(["add_node", "connect"])
      host.graph.edges_into(port("multiply.a")).map(&.from).should eq([port("k.value")])
    end
  end

  it "adds nodes from the keyboard search and navigates results" do
    with_driver do |host, driver|
      driver.click_at(600, 400)
      driver.type("o").should be_false
      driver.key(Garnet::Input::Key::W).should be_false
      host.editor.search_open?.should be_false
      driver.key(Garnet::Input::Key::Space).should be_true
      driver.type("o").should be_true
      host.editor.search_open?.should be_true
      driver.key(Garnet::Input::Key::Backspace)
      host.editor.search_query.should eq("")
      count = host.editor.search_results.size
      count.should eq(4)
      driver.key(Garnet::Input::Key::Down)
      driver.key(Garnet::Input::Key::Down)
      host.editor.search_index.should eq(2)
      driver.key(Garnet::Input::Key::Up)
      host.editor.search_index.should eq(1)
      chosen = host.editor.search_results[1].type.id
      driver.key(Garnet::Input::Key::Enter)
      host.graph.nodes.map(&.type).count(chosen).should be >= 1
      host.editor.search_open?.should be_false

      driver.key(Garnet::Input::Key::Space).should be_true
      host.editor.search_open?.should be_true
      driver.key(Garnet::Input::Key::Escape)
      host.editor.search_open?.should be_false
    end
  end

  it "selects by click and box, moves the selection as one batch and snaps" do
    with_driver do |host, driver|
      host.editor.snap = 10.0
      driver.click("graph-node:k")
      host.editor.selection.nodes.should eq(Set{"k"})
      before = host.editor.selection.revision
      driver.click_at(700, 450)
      host.editor.selection.empty?.should be_true
      host.editor.selection.revision.should be > before

      driver.drag({20, 20}, {420, 150})
      host.editor.selection.nodes.should eq(Set{"k", "mul"})

      start = driver.center("graph-node:mul")
      driver.drag(start, {start[0] + 33, start[1] + 18})
      host.batches.size.should eq(1)
      move = host.batches.last.first.as(UG::MoveNodes)
      move.nodes.should eq(["k", "mul"])
      {move.dx, move.dy}.should eq({30.0, 20.0})
      host.graph.node("k").x.should eq(70.0)
    end
  end

  it "adds to the selection with the modifier and toggles a selected node off" do
    with_driver do |host, driver|
      driver.click("graph-node:k")
      driver.modifiers = Garnet::Input::Modifiers::Shift
      driver.click("graph-node:mul")
      host.editor.selection.nodes.should eq(Set{"k", "mul"})
      driver.click("graph-node:k")
      host.editor.selection.nodes.should eq(Set{"mul"})
      driver.click("graph-edge:k.value->mul.a")
      host.editor.selection.edges.size.should eq(1)
      host.editor.selection.nodes.should eq(Set{"mul"})
    end
  end

  it "deletes, copies, pastes, cuts and duplicates through keyboard commands, and routes undo to the host" do
    with_driver do |host, driver|
      driver.click("graph-node:mul")
      driver.key(Garnet::Input::Key::Delete)
      host.graph.node?("mul").should be_nil
      host.graph.edges.should be_empty
      driver.shortcut(Garnet::Input::Key::Z).should be_true
      host.graph.node?("mul").should_not be_nil
      host.graph.edges.size.should eq(1)
      driver.shortcut(Garnet::Input::Key::Z, shift: true)
      host.graph.node?("mul").should be_nil
      driver.shortcut(Garnet::Input::Key::Z)

      driver.shortcut(Garnet::Input::Key::A)
      host.editor.selection.nodes.size.should eq(3)
      text = must(driver.copy)
      driver.move(100, 300)
      driver.paste(text).should be_true
      host.graph.nodes.size.should eq(6)
      host.editor.selection.nodes.should eq(Set{"k_2", "mul_2", "out_2"})
      host.graph.edges_into(port("mul_2.a")).map(&.from).should eq([port("k_2.value")])
      host.graph.node("k_2").x.should be_close(100.0, 0.001)

      driver.shortcut(Garnet::Input::Key::D)
      host.graph.nodes.size.should eq(9)
      cut = must(driver.cut)
      cut.should contain("garnet-ui-graph-clipboard-v1")
      host.graph.nodes.size.should eq(6)
    end
  end

  it "nudges with arrow keys and walks nodes with tab" do
    with_driver do |host, driver|
      driver.key(Garnet::Input::Key::Tab)
      driver.find!("graph-canvas").focused.should be_true
      host.editor.selection.empty?.should be_true
      driver.key(Garnet::Input::Key::Tab)
      host.editor.selection.nodes.should eq(Set{"k"})
      driver.key(Garnet::Input::Key::Tab)
      host.editor.selection.nodes.should eq(Set{"mul"})
      driver.key(Garnet::Input::Key::Tab)
      host.editor.selection.nodes.should eq(Set{"out"})
      driver.key(Garnet::Input::Key::Right)
      host.graph.node("out").x.should eq(490.0)
      driver.key(Garnet::Input::Key::Down, Garnet::Input::Modifiers::Shift)
      host.graph.node("out").y.should eq(160.0)
      driver.key(Garnet::Input::Key::Enter)
      host.activated.should eq(["out"])
      driver.key(Garnet::Input::Key::Escape).should be_true
      host.editor.selection.empty?.should be_true
      driver.key(Garnet::Input::Key::Escape).should be_false
    end
  end

  it "activates on double click and inserts a reroute by double-clicking an edge" do
    with_driver do |host, driver|
      driver.double_click("graph-node:mul")
      host.activated.should eq(["mul"])
      driver.double_click("graph-edge:k.value->mul.a")
      reroute = host.graph.nodes.find!(&.type.==("reroute"))
      host.graph.edges_into(UG::PortRef.new(reroute.id, "in")).map(&.from).should eq([port("k.value")])
      host.graph.edges_into(port("mul.a")).map(&.from).should eq([UG::PortRef.new(reroute.id, "out")])
      host.graph.effective_type(UG::PortRef.new(reroute.id, "out")).should eq("float")
      host.batches.size.should eq(1)
    end
  end

  it "groups the selection, moves a group with its members and resizes it" do
    with_driver do |host, driver|
      host.editor.select_items(["k", "mul"])
      id = must(host.editor.group_selection("Inputs"))
      group = must(host.graph.group?(id))
      group.nodes.should eq(["k", "mul"])
      driver.find!("graph-group:#{id}").label.should eq("Inputs")
      start = driver.center("graph-group:#{id}")
      driver.drag(start, {start[0] + 40, start[1]})
      move = host.batches.last.first.as(UG::MoveNodes)
      move.groups.should eq([id])
      move.nodes.should eq(["k", "mul"])
      host.graph.node("k").x.should eq(80.0)

      rect = must(host.graph.group?(id)).rect
      corner = host.editor.to_screen(rect.x + rect.width - 2, rect.y + rect.height - 2)
      driver.drag({corner[0], corner[1]}, {corner[0] + 50, corner[1] + 30})
      host.batches.last.first.op.should eq("update_group")
      must(host.graph.group?(id)).rect.width.should be_close(rect.width + 50, 0.5)
    end
  end

  it "adds, moves and resizes comments" do
    with_driver do |host, driver|
      driver.move(200, 300)
      id = host.editor.add_comment("Remember to clamp")
      driver.find!("graph-comment:#{id}").label.should eq("Remember to clamp")
      start = driver.center("graph-comment:#{id}")
      driver.drag(start, {start[0] - 20, start[1] - 20})
      host.batches.last.first.as(UG::MoveNodes).comments.should eq([id])
      rect = must(host.graph.comment?(id)).rect
      rect.x.should eq(180.0)
      corner = host.editor.to_screen(rect.x + rect.width - 2, rect.y + rect.height - 2)
      driver.drag({corner[0], corner[1]}, {corner[0] + 40, corner[1]})
      must(host.graph.comment?(id)).rect.width.should be_close(rect.width + 40, 0.5)
    end
  end

  it "pans with the wheel and the pan modifier, zooms about the pointer, and frames content" do
    with_driver do |host, driver|
      editor = host.editor
      driver.wheel(400, 250, 30, 10)
      {editor.origin_x, editor.origin_y}.should eq({10.0, 30.0})
      driver.modifiers = Garnet::UI.primary_modifier
      anchor = editor.to_graph(400.0, 250.0)
      driver.wheel(400, 250, -40)
      editor.zoom.should be > 1.0
      after = editor.to_graph(400.0, 250.0)
      after[0].should be_close(anchor[0], 0.001)
      after[1].should be_close(anchor[1], 0.001)
      driver.modifiers = Garnet::Input::Modifiers::Alt
      before = {editor.origin_x, editor.origin_y}
      driver.drag({300, 300}, {350, 300})
      editor.origin_x.should be_close(before[0] - 50 / editor.zoom, 0.001)
      driver.modifiers = Garnet::Input::Modifiers::None
      host.batches.should be_empty

      editor.frame_all
      bounds = must(editor.content_bounds)
      left = editor.to_screen(bounds.x, bounds.y)
      right = editor.to_screen(bounds.x + bounds.width, bounds.y + bounds.height)
      left[0].should be >= 0
      right[0].should be <= 800
      driver.find!("graph-node:out")
    end
  end

  it "navigates by clicking the minimap" do
    with_driver do |host, driver|
      editor = host.editor
      editor.minimap = true
      driver.refresh
      before = editor.origin_x
      frame = editor.minimap_rect
      driver.click_at(frame.x + frame.width - 2, frame.y + frame.height / 2)
      editor.origin_x.should_not eq(before)
      host.batches.should be_empty
    end
  end

  it "cancels a drag with escape, ignores clicks on the search field and opens search from the context menu" do
    with_driver do |host, driver|
      from = driver.center("graph-port:mul:out")
      driver.press(*from)
      driver.move(from[0] + 60, from[1] + 40)
      host.editor.dragging?.should be_true
      driver.ui.escape.should be_true
      host.editor.dragging?.should be_false
      driver.release
      host.batches.should be_empty

      driver.move(300, 380)
      driver.ui.router.context_menu
      driver.refresh
      host.editor.search_open?.should be_true
      driver.click("graph-search")
      host.editor.search_open?.should be_true
      host.batches.should be_empty
      driver.click_at(700, 60)
      host.editor.search_open?.should be_false
    end
  end

  it "leaves undo shortcuts to the application when no undo hook is set" do
    graph = UG::Graph.new(editor_registry)
    graph.apply([UG::AddNode.new("k", "constant", 0.0, 0.0)])
    driver = UG::GraphTestDriver.new(UG::GraphEditor.new(graph, editor_family), 400, 300)
    driver.click("graph-node:k")
    driver.shortcut(Garnet::Input::Key::Z).should be_false
    driver.shortcut(Garnet::Input::Key::S).should be_false
    driver.ui.router.editing_text?.should be_false
  ensure
    driver.try &.close
  end

  it "lets focus leave the canvas when tab passes the last node" do
    with_driver do |host, driver|
      host.editor.select_items(["out"])
      driver.click("graph-node:out")
      driver.key(Garnet::Input::Key::Tab)
      host.editor.selection.empty?.should be_true
    end
  end

  it "follows graph changes made outside the editor without a host sync" do
    with_driver do |host, driver|
      host.editor.select_items(["mul"])
      host.graph.apply([UG::RemoveNode.new("mul"), UG::AddNode.new("fresh", "constant", 100.0, 300.0)])
      driver.find("graph-node:mul").should be_nil
      driver.find!("graph-node:fresh")
      host.editor.selection.nodes.should be_empty
    end
  end

  it "applies edits directly without a host handler and draws previews and highlights" do
    graph = UG::Graph.new(editor_registry)
    graph.apply([UG::AddNode.new("k", "constant", 0.0, 0.0)])
    editor = UG::GraphEditor.new(graph, editor_family)
    previewed = [] of String
    editor.preview_height = 40.0
    editor.node_preview = ->(node : UG::Node) { previewed << node.id; Garnet::Graphics::Drawing.record { |_| }.as(Garnet::Graphics::Drawing?) }
    editor.node_highlight = ->(_node : UG::Node) { Garnet::Color::WHITE.as(Garnet::Color?) }
    driver = UG::GraphTestDriver.new(editor, 400, 300)
    driver.find!("graph-node:k").bounds.height.should be > 60
    previewed.should contain("k")
    driver.click("graph-node:k")
    driver.key(Garnet::Input::Key::Delete)
    graph.node?("k").should be_nil
  ensure
    driver.try &.close
  end
end

describe UG::EditorGeometry do
  it "separates a return path from its forward connection and keeps the tip facing the input" do
    points = UG::EditorGeometry.directed_points({400.0, 100.0}, {120.0, 100.0})
    points.first.should eq({400.0, 100.0})
    points.last.should eq({120.0, 100.0})
    points[points.size // 2][1].should be > 150.0
    points[-2][0].should be < 120.0
    points[points.size // 2 - 1][0].should be > points[points.size // 2][0]
    UG::EditorGeometry.directed_points({1.0, 1.0}, {200.0, 30.0}).should eq(UG::EditorGeometry.bezier_points({1.0, 1.0}, {200.0, 30.0}))
  end
end
