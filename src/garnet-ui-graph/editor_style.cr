require "garnet-ui"

module Garnet::UIGraph
  # Colors and metrics of a `GraphEditor`. Port data types and node
  # categories without an explicit color get a stable hue from their name.
  class EditorStyle
    property background = Garnet::Color.new(0.09_f32, 0.10_f32, 0.12_f32, 1_f32)
    property grid = Garnet::Color.new(1_f32, 1_f32, 1_f32, 0.035_f32)
    property grid_major = Garnet::Color.new(1_f32, 1_f32, 1_f32, 0.08_f32)
    property node_fill = Garnet::Color.new(0.15_f32, 0.17_f32, 0.21_f32, 0.97_f32)
    property node_border = Garnet::Color.new(0.30_f32, 0.33_f32, 0.39_f32, 1_f32)
    property selection = Garnet::Color.new(0.98_f32, 0.72_f32, 0.25_f32, 1_f32)
    property focus = Garnet::Color.new(0.34_f32, 0.61_f32, 0.80_f32, 1_f32)
    property text = Garnet::Color.new(0.91_f32, 0.92_f32, 0.95_f32, 1_f32)
    property muted = Garnet::Color.new(0.62_f32, 0.66_f32, 0.72_f32, 1_f32)
    property valid = Garnet::Color.new(0.36_f32, 0.82_f32, 0.48_f32, 1_f32)
    property converted = Garnet::Color.new(0.95_f32, 0.80_f32, 0.30_f32, 1_f32)
    property invalid = Garnet::Color.new(0.91_f32, 0.36_f32, 0.36_f32, 1_f32)
    property group_fill = Garnet::Color.new(0.40_f32, 0.48_f32, 0.62_f32, 0.12_f32)
    property comment_fill = Garnet::Color.new(0.85_f32, 0.78_f32, 0.42_f32, 0.18_f32)
    property box_select = Garnet::Color.new(0.34_f32, 0.61_f32, 0.80_f32, 0.18_f32)
    property minimap_fill = Garnet::Color.new(0.05_f32, 0.06_f32, 0.08_f32, 0.85_f32)
    property popup_fill = Garnet::Color.new(0.13_f32, 0.15_f32, 0.19_f32, 0.98_f32)
    property type_colors = {} of String => Garnet::Color
    property category_colors = {} of String => Garnet::Color

    # Node metrics in graph units.
    property header_height = 24.0
    property row_height = 20.0
    property footer = 6.0
    property pin_radius = 5.0
    property font_size = 12_f32
    property grid_size = 20.0

    def type_color(type : String) : Garnet::Color
      return muted if type == TypeSystem::ANY
      type_colors[type]? || EditorStyle.hue(type, 0.62_f32, 0.78_f32)
    end

    def category_color(category : String) : Garnet::Color
      category_colors[category]? || EditorStyle.hue(category, 0.42_f32, 0.38_f32)
    end

    # A color with a hue derived from *name* (FNV-1a, stable across runs).
    def self.hue(name : String, saturation : Float32, value : Float32) : Garnet::Color
      hash = 2166136261_u32
      name.each_byte { |byte| hash = (hash ^ byte) &* 16777619_u32 }
      h = (hash % 360).to_f32 / 60_f32
      c = value * saturation
      x = c * (1 - ((h % 2) - 1).abs)
      r, g, b = case h.to_i
                when 0 then {c, x, 0_f32}
                when 1 then {x, c, 0_f32}
                when 2 then {0_f32, c, x}
                when 3 then {0_f32, x, c}
                when 4 then {x, 0_f32, c}
                else        {c, 0_f32, x}
                end
      m = value - c
      Garnet::Color.new(r + m, g + m, b + m, 1_f32)
    end

    # Parses `#rrggbb` or `#rrggbbaa`; `nil` when malformed.
    def self.parse_color(text : String?) : Garnet::Color?
      return unless text && text.starts_with?('#') && (text.size == 7 || text.size == 9)
      digits = text[1..]
      return unless digits.each_char.all?(&.hex?)
      channel = ->(index : Int32) { digits[index * 2, 2].to_i(16).to_f32 / 255_f32 }
      Garnet::Color.new(channel.call(0), channel.call(1), channel.call(2), digits.size == 8 ? channel.call(3) : 1_f32)
    end
  end
end
