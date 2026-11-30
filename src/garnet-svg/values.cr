module Garnet::SVG
  # Strict number-list grammar for transforms, point lists and viewBox values.
  def self.numbers(text : String) : Array(Float64)
    values = [] of Float64
    offset = 0
    loop do
      while offset < text.bytesize && {9, 10, 13, 32}.includes?(text.byte_at(offset))
        offset += 1
      end
      break if offset == text.bytesize
      match = /\G[+-]?(?:\d+\.?\d*|\.\d+)(?:[eE][+-]?\d+)?/.match(text, offset)
      raise ArgumentError.new("Invalid SVG number list: #{text}") unless match
      value = match[0].to_f64?
      raise ArgumentError.new("SVG number must be finite") unless value && value.finite?
      values << value
      offset += match[0].bytesize
      before = offset
      while offset < text.bytesize && {9, 10, 13, 32}.includes?(text.byte_at(offset))
        offset += 1
      end
      break if offset == text.bytesize
      if text.byte_at(offset) == 44
        offset += 1
        raise ArgumentError.new("Trailing comma in SVG number list") if text.byte_slice(offset).strip.empty?
      elsif before == offset
        raise ArgumentError.new("Expected SVG number separator")
      end
    end
    values
  end

  def self.length(text : String) : Float32
    value = text.strip
    value = value[0...-2] if value.ends_with?("px")
    scalar(value)
  end

  def self.scalar(value : String) : Float32
    list = numbers(value)
    raise ArgumentError.new("Expected one SVG number") unless list.size == 1
    result = list.first.to_f32
    raise ArgumentError.new("SVG length exceeds Float32 range") unless result.finite?
    result
  end

  def self.parse_transform(text : String) : Garnet::Math::Mat4
    matrix = Garnet::Math::Mat4.identity
    offset = 0
    while offset < text.bytesize
      rest = text.byte_slice(offset)
      break if rest.strip.empty?
      match = /\G\s*([a-zA-Z]+)\s*\(([^()]*)\)/.match(text, offset)
      raise ArgumentError.new("Invalid SVG transform") unless match
      args = numbers(match[2]).map(&.to_f32)
      raise ArgumentError.new("SVG transform exceeds Float32 range") unless args.all?(&.finite?)
      op = Garnet::Math::Mat4.identity
      case match[1]
      when "matrix"
        raise ArgumentError.new("matrix requires six values") unless args.size == 6
        op[0, 0], op[1, 0], op[0, 1], op[1, 1], op[0, 3], op[1, 3] = args[0], args[1], args[2], args[3], args[4], args[5]
      when "translate", "scale"
        raise ArgumentError.new("translate/scale require one or two values") unless (1..2).includes?(args.size)
        op = match[1] == "translate" ? op.translate(args[0], args[1]? || 0_f32) : op.scale(args[0], args[1]? || args[0])
      when "rotate"
        raise ArgumentError.new("rotate requires one or three values") unless args.size == 1 || args.size == 3
        angle = (args[0] % 360)*::Math::PI.to_f32/180
        op = args.size == 1 ? op.rotate_z(angle) : op.translate(args[1], args[2]).rotate_z(angle).translate(-args[1], -args[2])
      when "skewX", "skewY"
        raise ArgumentError.new("skew requires one value") unless args.size == 1
        tangent = ::Math.tan((args[0] % 180)*::Math::PI.to_f32/180)
        op[match[1] == "skewX" ? 0 : 1, match[1] == "skewX" ? 1 : 0] = tangent
      else
        raise ArgumentError.new("Unsupported SVG transform #{match[1]}")
      end
      matrix = matrix * op
      raise ArgumentError.new("SVG transform numeric range exceeded") unless matrix.to_a.all?(&.finite?)
      offset += match[0].bytesize
      while offset < text.bytesize && {9, 10, 13, 32}.includes?(text.byte_at(offset))
        offset += 1
      end
      if offset < text.bytesize && text.byte_at(offset) == 44
        offset += 1
        raise ArgumentError.new("Trailing transform separator") if text.byte_slice(offset).strip.empty?
      end
    end
    matrix
  end

  def self.solid_color(text : String) : Garnet::Color?
    value = text.strip.downcase
    return nil if value == "none"
    names = {"black" => "000000", "white" => "ffffff", "red" => "ff0000", "green" => "008000", "blue" => "0000ff", "yellow" => "ffff00", "cyan" => "00ffff", "magenta" => "ff00ff", "gray" => "808080", "grey" => "808080", "transparent" => "00000000"}
    hex = names[value]? || (value.starts_with?("#") ? value[1..] : nil)
    raise ArgumentError.new("Unsupported SVG solid color #{text}") unless hex && {3, 4, 6, 8}.includes?(hex.size) && hex.matches?(/\A[0-9a-f]+\z/)
    hex = hex.chars.map { |c| "#{c}#{c}" }.join if hex.size <= 4
    channels = [0, 2, 4].map do |i|
      srgb = hex[i, 2].to_i(16)/255.0
      (srgb <= 0.04045 ? srgb/12.92 : ((srgb + 0.055)/1.055)**2.4).to_f32
    end
    Garnet::Color.new(channels[0], channels[1], channels[2], hex.size == 8 ? hex[6, 2].to_i(16)/255_f32 : 1_f32)
  end
end
