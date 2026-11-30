module Garnet::SVG
  private class DocumentLoader
    GRADIENT_NAMES = %w(linearGradient radialGradient)
    GRADIENT_ATTRS = %w(gradientUnits gradientTransform spreadMethod x1 y1 x2 y2 cx cy r fx fy fr)
    PAINT_STYLES   = %w(color color-interpolation stop-color stop-opacity)
    @definition_styles = {} of String => Hash(String, String)
    @viewport = {300_f32, 150_f32}

    private def definition_style(element, inherited)
      local = {} of String => String
      PAINT_STYLES.each do |name|
        if value = element[name]?
          local[name] = value
        end
      end
      if inline = element["style"]?
        inline.split(';').each do |declaration|
          pair = declaration.split(':', 2)
          if pair.size == 2 && PAINT_STYLES.includes?(pair[0].strip)
            local[pair[0].strip] = pair[1].strip
          end
        end
      end
      defaults = {"color" => "black", "color-interpolation" => "sRGB", "stop-color" => "black", "stop-opacity" => "1"}
      defaults.each do |name, initial|
        value = local[name]? || (%w(color color-interpolation).includes?(name) ? "inherit" : initial)
        defaults[name] = value == "inherit" ? (inherited[name]? || initial) : value
      end
      defaults
    end

    private def gradient_attributes(element, allowed)
      ns = element.namespace.try(&.href)
      raise ArgumentError.new("Unsupported gradient namespace") unless ns.nil? || ns == "http://www.w3.org/2000/svg"
      attrs = {} of String => String
      element.attributes.each do |attr|
        if attr.name == "href" && attr.namespace.try(&.href) == "http://www.w3.org/1999/xlink" && allowed.includes?("href")
          attrs["xlink:href"] = attr.content
          next
        end
        raise ArgumentError.new("Unsupported SVG attribute namespace") unless attr.namespace.nil?
        next if attr.name.starts_with?("data-") || attr.name.starts_with?("aria-")
        raise ArgumentError.new("Unsupported gradient attribute #{attr.name}") unless (allowed + PAINT_STYLES + %w(id class style)).includes?(attr.name)
        attrs[attr.name] = attr.content
      end
      if inline = attrs["style"]?
        inline.split(';').each do |declaration|
          next if declaration.strip.empty?
          pair = declaration.split(':', 2)
          raise ArgumentError.new("Unsupported gradient style") unless pair.size == 2 && PAINT_STYLES.includes?(pair[0].strip)
          attrs[pair[0].strip] = pair[1].strip
        end
      end
      attrs
    end

    # Resolve only template attributes and child content. Presentation properties
    # inherit from the requesting gradient's XML ancestors, not its href target.
    private def gradient_template(id : String, active : Set(String), depth : Int32 = 0) : Tuple(Hash(String, String), Array(XML::Node))
      @count += 1
      raise ArgumentError.new("SVG gradient expansion limit exceeded") if @count > @max_elements || depth > @max_depth
      raise ArgumentError.new("Cyclic SVG gradient #{id}") unless active.add?(id)
      begin
        element = @definitions[id]? || raise ArgumentError.new("Missing SVG gradient #{id}")
        raise ArgumentError.new("Unsupported SVG paint server #{element.name}") unless GRADIENT_NAMES.includes?(element.name)
        geometry = element.name == "linearGradient" ? %w(x1 y1 x2 y2) : %w(cx cy r fx fy fr)
        attrs = gradient_attributes(element, geometry + %w(gradientUnits gradientTransform spreadMethod href))
        inherited = {} of String => String
        stops = [] of XML::Node
        if href = attrs["href"]? || attrs["xlink:href"]?
          raise ArgumentError.new("Gradient href requires a local fragment") unless href.starts_with?('#') && href.size > 1
          inherited, stops = gradient_template(href[1..], active, depth + 1)
        end
        own_stops = [] of XML::Node
        element.children.each do |child|
          if child.element?
            next if %w(title desc metadata).includes?(child.name)
            raise ArgumentError.new("Unsupported gradient child #{child.name}") unless child.name == "stop"
            own_stops << child
          elsif child.type != XML::Node::Type::COMMENT_NODE && !(child.type == XML::Node::Type::TEXT_NODE && child.content.strip.empty?)
            raise ArgumentError.new("Unsupported gradient XML content")
          end
        end
        stops = own_stops unless own_stops.empty?
        GRADIENT_ATTRS.each { |key| inherited[key] = attrs[key] if attrs.has_key?(key) }
        {inherited, stops}
      ensure
        active.delete(id)
      end
    end

    private def fraction(text)
      value = text.strip
      value.ends_with?('%') ? SVG.scalar(value[0...-1])/100 : SVG.scalar(value)
    end

    private def gradient_coordinate(text, axis, object_units)
      value = text.strip
      if value.ends_with?('%')
        extent = object_units ? 1_f32 : (axis == 0 ? @viewport[0] : axis == 1 ? @viewport[1] : ::Math.sqrt((@viewport[0].to_f64**2 + @viewport[1].to_f64**2)/2).to_f32)
        fraction(value)*extent
      else
        object_units ? SVG.scalar(value) : SVG.length(value)
      end
    end

    private def gradient_paint(id, path, opacity) : Garnet::Color | Graphics::Gradient | Nil
      attrs, nodes = gradient_template(id, Set(String).new)
      style = @definition_styles[id]
      interpolation = case style["color-interpolation"]? || "sRGB"
                      when "sRGB", "auto" then Graphics::GradientInterpolation::SRGB
                      when "linearRGB"    then Graphics::GradientInterpolation::LinearRGB
                      else                     raise ArgumentError.new("Unsupported gradient color interpolation")
                      end
      stops = [] of Graphics::GradientStop
      previous = 0_f32
      nodes.each do |node|
        @count += 1
        raise ArgumentError.new("SVG gradient expansion limit exceeded") if @count > @max_elements
        stop = gradient_attributes(node, %w(offset))
        raise ArgumentError.new("Unsupported stop content") if node.children.any? { |child| child.element? || (child.type != XML::Node::Type::COMMENT_NODE && !(child.type == XML::Node::Type::TEXT_NODE && child.content.strip.empty?)) }
        color_text = stop["stop-color"]? || "black"
        color_text = style["stop-color"]? || "black" if color_text == "inherit"
        current = stop["color"]? || style["color"]? || "black"
        current = style["color"]? || "black" if current == "inherit"
        color_text = current if color_text == "currentColor"
        color = SVG.solid_color(color_text) || raise ArgumentError.new("Stop color cannot be none")
        alpha_text = stop["stop-opacity"]? || "1"
        alpha_text = style["stop-opacity"]? || "1" if alpha_text == "inherit"
        color = Garnet::Color.new(color.red, color.green, color.blue, color.alpha*fraction(alpha_text).clamp(0_f32, 1_f32)*opacity)
        previous = {previous, fraction(stop["offset"]? || "0").clamp(0_f32, 1_f32)}.max
        stops << Graphics::GradientStop.new(previous, color)
      end
      units = attrs["gradientUnits"]? || "objectBoundingBox"
      raise ArgumentError.new("Unsupported gradient units") unless %w(objectBoundingBox userSpaceOnUse).includes?(units)
      object_units = units == "objectBoundingBox"
      mapping = Garnet::Math::Mat4.identity
      if object_units
        bounds = path.bounds
        return nil unless bounds && bounds[2] > bounds[0] && bounds[3] > bounds[1]
        mapping = mapping.translate(bounds[0].to_f32, bounds[1].to_f32).scale((bounds[2] - bounds[0]).to_f32, (bounds[3] - bounds[1]).to_f32)
      end
      mapping *= SVG.parse_transform(attrs["gradientTransform"]? || "")
      a, b, c, d, e, f = mapping[0, 0].to_f64, mapping[1, 0].to_f64, mapping[0, 1].to_f64, mapping[1, 1].to_f64, mapping[0, 3].to_f64, mapping[1, 3].to_f64
      determinant = a*d - b*c
      raise ArgumentError.new("Singular SVG gradient transform") unless determinant.finite? && determinant != 0
      inverse = Graphics::PaintTransform.new((d/determinant).to_f32, (-b/determinant).to_f32, (-c/determinant).to_f32, (a/determinant).to_f32, ((c*f - d*e)/determinant).to_f32, ((b*e - a*f)/determinant).to_f32)
      spread = Graphics::GradientSpread.parse(attrs["spreadMethod"]? || "pad")
      element = @definitions[id]
      if element.name == "linearGradient"
        x1 = gradient_coordinate(attrs["x1"]? || "0%", 0, object_units)
        y1 = gradient_coordinate(attrs["y1"]? || "0%", 1, object_units)
        x2 = gradient_coordinate(attrs["x2"]? || "100%", 0, object_units)
        y2 = gradient_coordinate(attrs["y2"]? || "0%", 1, object_units)
        return nil if stops.empty?
        return stops.last.color if stops.size == 1 || (x1 == x2 && y1 == y2)
        Graphics::LinearGradient.new(x1, y1, x2, y2, stops, spread, inverse, interpolation)
      else
        cx = gradient_coordinate(attrs["cx"]? || "50%", 0, object_units)
        cy = gradient_coordinate(attrs["cy"]? || "50%", 1, object_units)
        r = gradient_coordinate(attrs["r"]? || "50%", 2, object_units)
        fx = attrs["fx"]?.try { |v| gradient_coordinate(v, 0, object_units) } || cx
        fy = attrs["fy"]?.try { |v| gradient_coordinate(v, 1, object_units) } || cy
        fr = gradient_coordinate(attrs["fr"]? || "0", 2, object_units)
        raise ArgumentError.new("Negative SVG gradient radius") if r < 0 || fr < 0
        return nil if stops.empty?
        return stops.last.color if stops.size == 1 || r == 0
        return nil if {fx, fy, fr} == {cx, cy, r}
        if fx == cx && fy == cy && fr == 0
          Graphics::RadialGradient.new(cx, cy, r, stops, spread, inverse, interpolation)
        else
          Graphics::TwoCircleGradient.new(fx, fy, fr, cx, cy, r, stops, spread, inverse, interpolation)
        end
      end
    end
  end
end
