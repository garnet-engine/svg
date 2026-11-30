module Garnet::SVG
  private class DocumentLoader
    PATTERN_ATTRS = %w(x y width height patternUnits patternContentUnits patternTransform href)

    private record PatternPaint, content : Graphics::Drawing, target : Graphics::RenderTarget,
      mapping : Graphics::PatternMapping, opacity : Float32

    private def pattern_attributes(element)
      ns = element.namespace.try(&.href)
      raise ArgumentError.new("Unsupported pattern namespace") unless ns.nil? || ns == "http://www.w3.org/2000/svg"
      attrs = {} of String => String
      element.attributes.each do |attr|
        if attr.name == "href" && attr.namespace.try(&.href) == "http://www.w3.org/1999/xlink"
          attrs["xlink:href"] = attr.content
          next
        end
        raise ArgumentError.new("Unsupported SVG attribute namespace") unless attr.namespace.nil?
        next if attr.name.starts_with?("data-") || attr.name.starts_with?("aria-")
        raise ArgumentError.new("Unsupported pattern attribute #{attr.name}") unless (PATTERN_ATTRS + STYLE + %w(id class style)).includes?(attr.name)
        attrs[attr.name] = attr.content
      end
      if inline = attrs["style"]?
        inline.split(';').each do |declaration|
          next if declaration.strip.empty?
          pair = declaration.split(':', 2)
          raise ArgumentError.new("Unsupported pattern style") unless pair.size == 2 && STYLE.includes?(pair[0].strip)
        end
      end
      attrs
    end

    private def pattern_template(id : String, active : Set(String), depth : Int32 = 0) : Tuple(Hash(String, String), XML::Node)
      @count += 1
      raise ArgumentError.new("SVG pattern expansion limit exceeded") if @count > @max_elements || depth > @max_depth
      raise ArgumentError.new("Cyclic SVG pattern #{id}") unless active.add?(id)
      begin
        element = @definitions[id]? || raise ArgumentError.new("Missing SVG pattern #{id}")
        raise ArgumentError.new("Unsupported SVG paint server #{element.name}") unless element.name == "pattern"
        attrs = pattern_attributes(element)
        inherited = {} of String => String
        content = element
        if href = attrs["href"]? || attrs["xlink:href"]?
          raise ArgumentError.new("Pattern href requires a local fragment") unless href.starts_with?('#') && href.size > 1
          inherited, content = pattern_template(href[1..], active, depth + 1)
        end
        own_content = element.children.any? { |child| child.element? && !%w(title desc metadata).includes?(child.name) }
        content = element if own_content
        PATTERN_ATTRS.each { |key| inherited[key] = attrs[key] if attrs.has_key?(key) }
        {inherited, content}
      ensure
        active.delete(id)
      end
    end

    private def pattern_paint(id, path, opacity, depth) : PatternPaint?
      raise ArgumentError.new("SVG pattern expansion limit exceeded") if depth > @max_depth
      key = "pattern:#{id}"
      raise ArgumentError.new("Cyclic SVG pattern #{id}") unless @active.add?(key)
      begin
        attrs, source = pattern_template(id, Set(String).new)
        units = attrs["patternUnits"]? || "objectBoundingBox"
        content_units = attrs["patternContentUnits"]? || "userSpaceOnUse"
        raise ArgumentError.new("Unsupported pattern units") unless %w(objectBoundingBox userSpaceOnUse).includes?(units)
        raise ArgumentError.new("Unsupported pattern content units") unless %w(objectBoundingBox userSpaceOnUse).includes?(content_units)
        object_units = units == "objectBoundingBox"
        content_object = content_units == "objectBoundingBox"
        bounds = path.bounds
        if object_units || content_object
          return nil unless bounds && bounds[2] > bounds[0] && bounds[3] > bounds[1]
        end
        object = if bounds
                   Garnet::Math::Mat4.identity.translate(bounds[0].to_f32, bounds[1].to_f32)
                     .scale((bounds[2] - bounds[0]).to_f32, (bounds[3] - bounds[1]).to_f32)
                 else
                   Garnet::Math::Mat4.identity
                 end
        x = gradient_coordinate(attrs["x"]? || "0", 0, object_units)
        y = gradient_coordinate(attrs["y"]? || "0", 1, object_units)
        width = gradient_coordinate(attrs["width"]? || "0", 0, object_units)
        height = gradient_coordinate(attrs["height"]? || "0", 1, object_units)
        raise ArgumentError.new("Negative SVG pattern extent") if width < 0 || height < 0
        return nil if width == 0 || height == 0

        units_to_user = object_units ? object : Garnet::Math::Mat4.identity
        units_to_user *= SVG.parse_transform(attrs["patternTransform"]? || "")
        user_to_units = inverse_affine(units_to_user, "pattern")
        mapping = Graphics::PatternMapping.new(width, height,
          paint_transform(user_to_units, -x, -y), Graphics::PatternExtend::Repeat, Graphics::PatternExtend::Repeat,
          Graphics::Sampler.new(:linear))

        origin = units_to_user.transform(x, y)
        across = units_to_user.transform(x + width, y)
        down = units_to_user.transform(x, y + height)
        physical_width = ::Math.hypot(across[0] - origin[0], across[1] - origin[1])
        physical_height = ::Math.hypot(down[0] - origin[0], down[1] - origin[1])
        raise ArgumentError.new("SVG pattern target exceeds limit") unless physical_width.finite? && physical_height.finite? && physical_width <= 16_384 && physical_height <= 16_384
        target_width = physical_width.ceil.to_i.clamp(1, 16_384)
        target_height = physical_height.ceil.to_i.clamp(1, 16_384)

        content_to_units = if object_units
                             content_object ? Garnet::Math::Mat4.identity : inverse_affine(object, "pattern content")
                           else
                             content_object ? object : Garnet::Math::Mat4.identity
                           end
        raster = Garnet::Math::Mat4.identity.scale(target_width/width, target_height/height).translate(-x, -y)
        source_id = source["id"]? || id
        inherited = resource_style(source, @resource_inherited[source_id]? || {"fill" => "black", "stroke" => "none", "color" => "black"})
        operations = [] of Graphics::DrawingOp
        source.children.each do |child|
          if child.element?
            next if %w(title desc metadata).includes?(child.name)
            operations.concat(node(child, raster*content_to_units, inherited, depth + 1).to_a)
          elsif child.type != XML::Node::Type::COMMENT_NODE && !(child.type == XML::Node::Type::TEXT_NODE && child.content.strip.empty?)
            raise ArgumentError.new("Unsupported SVG pattern content")
          end
        end
        PatternPaint.new(Graphics::Drawing.new(operations), Graphics::RenderTarget.new(target_width, target_height), mapping, opacity)
      ensure
        @active.delete(key)
      end
    end

    private def inverse_affine(matrix : Garnet::Math::Mat4, label : String) : Garnet::Math::Mat4
      a, b, c, d = matrix[0, 0].to_f64, matrix[1, 0].to_f64, matrix[0, 1].to_f64, matrix[1, 1].to_f64
      e, f = matrix[0, 3].to_f64, matrix[1, 3].to_f64
      determinant = a*d - b*c
      raise ArgumentError.new("Singular SVG #{label} transform") unless determinant.finite? && determinant != 0
      result = Garnet::Math::Mat4.identity
      result[0, 0] = (d/determinant).to_f32
      result[1, 0] = (-b/determinant).to_f32
      result[0, 1] = (-c/determinant).to_f32
      result[1, 1] = (a/determinant).to_f32
      result[0, 3] = ((c*f - d*e)/determinant).to_f32
      result[1, 3] = ((b*e - a*f)/determinant).to_f32
      result
    end

    private def paint_transform(matrix : Garnet::Math::Mat4, dx : Float32, dy : Float32)
      Graphics::PaintTransform.new(matrix[0, 0], matrix[1, 0], matrix[0, 1], matrix[1, 1],
        matrix[0, 3] + dx, matrix[1, 3] + dy)
    end
  end
end
