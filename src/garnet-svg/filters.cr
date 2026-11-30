module Garnet::SVG
  private class DocumentLoader
    FILTER_ATTRS    = %w(filterUnits primitiveUnits x y width height)
    PRIMITIVE_ATTRS = %w(in result x y width height)

    private def filter_attributes(element, allowed)
      ns = element.namespace.try(&.href)
      raise ArgumentError.new("Unsupported filter namespace") unless ns.nil? || ns == "http://www.w3.org/2000/svg"
      attrs = {} of String => String
      element.attributes.each do |attr|
        raise ArgumentError.new("Unsupported SVG attribute namespace") unless attr.namespace.nil?
        next if attr.name.starts_with?("data-") || attr.name.starts_with?("aria-")
        permitted = allowed + %w(id class style display color-interpolation-filters)
        raise ArgumentError.new("Unsupported filter attribute #{attr.name}") unless permitted.includes?(attr.name)
        attrs[attr.name] = attr.content
      end
      if inline = attrs["style"]?
        inline.split(';').each do |declaration|
          next if declaration.strip.empty?
          pair = declaration.split(':', 2)
          raise ArgumentError.new("Unsupported filter style") unless pair.size == 2 && %w(display color-interpolation-filters).includes?(pair[0].strip)
          attrs[pair[0].strip] = pair[1].strip
        end
      end
      attrs
    end

    private def filter_source(reference, element, matrix, depth, content) : Graphics::Drawing
      match = reference.match(/\Aurl\(\s*(['"]?)#([^\s()'"]+)\1\s*\)\z/) || raise ArgumentError.new("SVG filters require a local URL reference")
      id = match[2]
      source = @definitions[id]? || raise ArgumentError.new("Missing SVG filter #{id}")
      raise ArgumentError.new("Expected SVG filter, got #{source.name}") unless source.name == "filter"
      raise ArgumentError.new("SVG filter expansion limit exceeded") if depth > @max_depth
      key = "filter:#{id}"
      raise ArgumentError.new("Cyclic SVG filter #{id}") unless @active.add?(key)
      begin
        @count += 1
        raise ArgumentError.new("SVG filter expansion limit exceeded") if @count > @max_elements
        attrs = filter_attributes(source, FILTER_ATTRS)
        interpolation = attrs["color-interpolation-filters"]? ||
                        resource_style(source, @resource_inherited[id])["color-interpolation-filters"]? || "linearRGB"
        raise ArgumentError.new("Only linearRGB SVG filters are supported") unless {"linearRGB", "auto"}.includes?(interpolation)

        filter_object = effect_units(attrs["filterUnits"]? || "objectBoundingBox")
        primitive_object = effect_units(attrs["primitiveUnits"]? || "userSpaceOnUse")
        object = (filter_object || primitive_object) ? object_mapping(element, depth + 1) : nil
        return empty_drawing if (filter_object || primitive_object) && object.nil?

        x = gradient_coordinate(attrs["x"]? || "-10%", 0, filter_object)
        y = gradient_coordinate(attrs["y"]? || "-10%", 1, filter_object)
        width = gradient_coordinate(attrs["width"]? || "120%", 0, filter_object)
        height = gradient_coordinate(attrs["height"]? || "120%", 1, filter_object)
        raise ArgumentError.new("Negative SVG filter extent") if width < 0 || height < 0
        return empty_drawing if width == 0 || height == 0
        units = filter_object ? object.not_nil! : Garnet::Math::Mat4.identity
        region = Graphics::Drawing.new([
          Graphics::PrimitiveOp.new(Vector::Shape.new(Vector::Path.rect(x, y, width, height), Garnet::Color::WHITE), matrix*units).as(Graphics::DrawingOp),
        ])

        effects = filter_chain(source, matrix, object, primitive_object, depth + 1)
        filtered = effects.empty? ? content : Graphics::Drawing.new([
          Graphics::EffectsOp.new(content, Graphics::EffectChain.new(effects)).as(Graphics::DrawingOp),
        ])
        Graphics::Drawing.new([
          Graphics::LayerOp.new(filtered, mask: region).as(Graphics::DrawingOp),
        ])
      ensure
        @active.delete(key)
      end
    end

    private def filter_chain(source, matrix, object, object_units, depth) : Array(Graphics::ImageEffect)
      effects = [] of Graphics::ImageEffect
      previous = "SourceGraphic"
      primitive_index = 0
      source.children.each do |child|
        if child.element?
          next if %w(title desc metadata).includes?(child.name)
          @count += 1
          raise ArgumentError.new("SVG filter expansion limit exceeded") if @count > @max_elements || depth > @max_depth
          allowed = case child.name
                    when "feGaussianBlur" then PRIMITIVE_ATTRS + %w(stdDeviation edgeMode)
                    when "feColorMatrix"  then PRIMITIVE_ATTRS + %w(type values)
                    else                       raise ArgumentError.new("Unsupported SVG filter primitive #{child.name}")
                    end
          attrs = filter_attributes(child, allowed)
          raise ArgumentError.new("Filter primitive subregions are not supported") if %w(x y width height).any? { |name| attrs.has_key?(name) }
          input = attrs["in"]? || previous
          raise ArgumentError.new("SVG filter graph must be a single sequential chain") unless input == previous
          effect = case child.name
                   when "feGaussianBlur" then gaussian_blur(attrs, matrix, object, object_units)
                   else                       color_matrix(attrs)
                   end
          effects << effect if effect
          result = attrs["result"]?
          raise ArgumentError.new("SVG filter result cannot be empty") if result && result.empty?
          previous = result || "__garnet_filter_#{primitive_index}"
          primitive_index += 1
          child.children.each do |node|
            next if node.type == XML::Node::Type::COMMENT_NODE || (node.type == XML::Node::Type::TEXT_NODE && node.content.strip.empty?)
            raise ArgumentError.new("Unsupported SVG filter primitive content")
          end
        elsif child.type != XML::Node::Type::COMMENT_NODE && !(child.type == XML::Node::Type::TEXT_NODE && child.content.strip.empty?)
          raise ArgumentError.new("Unsupported SVG filter content")
        end
      end
      effects
    end

    private def gaussian_blur(attrs, matrix, object, object_units) : Graphics::GaussianBlur?
      values = SVG.numbers(attrs["stdDeviation"]? || "0")
      raise ArgumentError.new("SVG blur needs one or two deviations") unless (1..2).includes?(values.size)
      x = values[0].to_f32
      y = (values[1]? || values[0]).to_f32
      raise ArgumentError.new("Negative SVG blur deviation") if x < 0 || y < 0
      edge = attrs["edgeMode"]? || "none"
      raise ArgumentError.new("Only transparent SVG blur edges are supported") unless edge == "none"
      if object_units
        mapping = object.not_nil!
        x *= mapping[0, 0].abs
        y *= mapping[1, 1].abs
      end
      x, y = transformed_blur(x, y, matrix)
      return nil if x == 0 && y == 0
      Graphics::GaussianBlur.new(x, y, Graphics::BlurSpace::DrawingUnits)
    end

    private def transformed_blur(x, y, matrix) : Tuple(Float32, Float32)
      a, b, c, d = matrix[0, 0], matrix[1, 0], matrix[0, 1], matrix[1, 1]
      epsilon = 1e-5
      if b.abs <= epsilon && c.abs <= epsilon
        return {(x*a.abs).to_f32, (y*d.abs).to_f32}
      end
      length_x = ::Math.hypot(a, b)
      length_y = ::Math.hypot(c, d)
      dot = a*c + b*d
      if (x - y).abs <= epsilon && dot.abs <= epsilon && (length_x - length_y).abs <= epsilon
        sigma = (x*length_x).to_f32
        return {sigma, sigma}
      end
      raise ArgumentError.new("Rotated anisotropic SVG blur is not supported")
    end

    private def color_matrix(attrs) : Graphics::ColorMatrix
      kind = attrs["type"]? || "matrix"
      values = attrs["values"]?.try { |text| SVG.numbers(text).map(&.to_f32) }
      matrix = case kind
               when "matrix"
                 values ||= identity_color_matrix
                 raise ArgumentError.new("SVG color matrix needs twenty values") unless values.size == 20
                 values
               when "saturate"
                 amount = single_filter_value(values, 1_f32, "saturate")
                 saturation_matrix(amount)
               when "hueRotate"
                 degrees = single_filter_value(values, 0_f32, "hueRotate")
                 hue_matrix(degrees)
               when "luminanceToAlpha"
                 raise ArgumentError.new("luminanceToAlpha does not accept values") if values
                 [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0,
                  0.2126, 0.7152, 0.0722, 0, 0].map(&.to_f32)
               else
                 raise ArgumentError.new("Unsupported SVG color matrix type")
               end
      Graphics::ColorMatrix.new(matrix)
    end

    private def single_filter_value(values, default, label)
      return default unless values
      raise ArgumentError.new("SVG #{label} needs one value") unless values.size == 1
      values[0]
    end

    private def identity_color_matrix
      [1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0, 0, 0, 0, 0, 1, 0].map(&.to_f32)
    end

    private def saturation_matrix(s)
      [0.213 + 0.787*s, 0.715 - 0.715*s, 0.072 - 0.072*s, 0, 0,
       0.213 - 0.213*s, 0.715 + 0.285*s, 0.072 - 0.072*s, 0, 0,
       0.213 - 0.213*s, 0.715 - 0.715*s, 0.072 + 0.928*s, 0, 0,
       0, 0, 0, 1, 0].map(&.to_f32)
    end

    private def hue_matrix(degrees)
      angle = degrees*::Math::PI/180
      cosine, sine = ::Math.cos(angle), ::Math.sin(angle)
      [0.213 + 0.787*cosine - 0.213*sine, 0.715 - 0.715*cosine - 0.715*sine, 0.072 - 0.072*cosine + 0.928*sine, 0, 0,
       0.213 - 0.213*cosine + 0.143*sine, 0.715 + 0.285*cosine + 0.140*sine, 0.072 - 0.072*cosine - 0.283*sine, 0, 0,
       0.213 - 0.213*cosine - 0.787*sine, 0.715 - 0.715*cosine + 0.715*sine, 0.072 + 0.928*cosine + 0.072*sine, 0, 0,
       0, 0, 0, 1, 0].map(&.to_f32)
    end
  end
end
