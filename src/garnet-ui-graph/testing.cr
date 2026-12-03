require "garnet-ui/testing"
require "../garnet-ui-graph"

module Garnet::UIGraph
  # Drives a `GraphEditor` through `UI::TestDriver` the way a user would:
  # pointer gestures at the screen positions of semantic test ids, typing
  # and editing commands. For specs of the editor and of the modes built on it.
  #
  # ```
  # driver = UIGraph::GraphTestDriver.new(editor, 800, 600)
  # driver.drag("graph-port:noise:out", "graph-port:levels:in")
  # ```
  class GraphTestDriver
    getter editor : GraphEditor
    getter ui : UI::TestDriver

    def initialize(@editor : GraphEditor, width : Number, height : Number, theme : UI::Theme = UI::Theme.dark)
      root = UI::Widgets.panel(UI::Style.new(layout: Layout::Style.new(width: Layout::Length.percent(100), height: Layout::Length.percent(100))))
      root << editor.entity
      @ui = UI::TestDriver.new(root, width.to_f32, height.to_f32, theme)
      refresh
    end

    # Syncs the editor (as a host does each frame) and lays out again.
    def refresh : UI::Frame
      editor.sync
      ui.refresh
      editor.sync
      ui.refresh
    end

    # The accessibility node with *test_id*, or `nil` when it isn't visible.
    def find(test_id : String) : UI::AccessibilityNode?
      refresh.accessibility.find { |node| node.test_id == test_id }
    end

    def find!(test_id : String) : UI::AccessibilityNode
      find(test_id) || raise ArgumentError.new("No visible UI node #{test_id.inspect}")
    end

    # The center of *test_id* in window coordinates.
    def center(test_id : String) : Tuple(Float32, Float32)
      bounds = find!(test_id).bounds
      {bounds.x + bounds.width / 2, bounds.y + bounds.height / 2}
    end

    def press(x : Number, y : Number) : Nil
      ui.router.move(x.to_f32, y.to_f32)
      ui.router.down
      refresh
    end

    def move(x : Number, y : Number) : Nil
      ui.router.move(x.to_f32, y.to_f32)
      refresh
    end

    def release : Nil
      ui.router.up
      refresh
    end

    # A single click at a window point; never counts as half a double click.
    def click_at(x : Number, y : Number) : Nil
      editor.reset_double_click
      press(x, y)
      release
    end

    def click(test_id : String) : Nil
      click_at(*center(test_id))
    end

    def double_click(test_id : String) : Nil
      double_click_at(*center(test_id))
    end

    def double_click_at(x : Number, y : Number) : Nil
      click_at(x, y)
      press(x, y)
      release
    end

    # Drags between two window points in *steps* moves.
    def drag(from : Tuple, to : Tuple, steps : Int32 = 4) : Nil
      editor.reset_double_click
      press(*from)
      (1..steps).each do |step|
        t = step / steps
        move(from[0] + (to[0] - from[0]) * t, from[1] + (to[1] - from[1]) * t)
      end
      release
    end

    def drag(from : String, to : String, steps : Int32 = 4) : Nil
      drag(center(from), center(to), steps)
    end

    def drag(from : String, to : Tuple, steps : Int32 = 4) : Nil
      drag(center(from), to, steps)
    end

    def type(text : String) : Bool
      handled = ui.type(text)
      refresh
      handled
    end

    def command(command : UI::TextCommand, extend_selection : Bool = false) : Bool
      handled = ui.router.text_command(command, extend_selection)
      refresh
      handled
    end

    def key(key : Symbol) : Nil
      ui.key(key)
      refresh
    end

    def wheel(x : Number, y : Number, delta_y : Number, delta_x : Number = 0) : Nil
      ui.router.move(x.to_f32, y.to_f32)
      ui.router.wheel(x.to_f32, y.to_f32, delta_y.to_f32, delta_x.to_f32)
      refresh
    end

    def copy : String?
      text = nil.as(String?)
      ui.router.copy_text { |value| text = value }
      refresh
      text
    end

    def cut : String?
      text = nil.as(String?)
      ui.router.cut_text { |value| text = value }
      refresh
      text
    end

    def close : Nil
      ui.close
    end
  end
end
