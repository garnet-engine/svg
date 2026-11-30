module Garnet::SVG
  private class DocumentLoader
    @resource_inherited = {} of String => Hash(String, String)
    alias Bounds = Tuple(Float64, Float64, Float64, Float64)

    private def empty_drawing
      Graphics::Drawing.new([] of Graphics::DrawingOp)
    end

    private def resource_style(element, inherited)
      local = {} of String => String
      keys = STYLE + %w(visibility)
      keys.each { |key| local[key] = element[key] if element[key]? }
      if inline = element["style"]?
        inline.split(';').each do |declaration|
          pair = declaration.split(':', 2)
          local[pair[0].strip] = pair[1].strip if pair.size == 2 && keys.includes?(pair[0].strip)
        end
      end
      style = inherited.dup
      local.each { |key, value| style[key] = value unless value == "inherit" }
      style
    end

    private def clip_rule(value)
      case value
      when "nonzero" then Vector::FillRule::NonZero
      when "evenodd" then Vector::FillRule::EvenOdd
      else                raise ArgumentError.new("Unsupported SVG clip-rule")
      end
    end

    # Geometry bounds are unaffected by paint, visibility, clipping or masks.
    # Resource definitions and display:none subtrees do not contribute.
    private def geometry_bounds(element, depth, matrix = Garnet::Math::Mat4.identity, own = true, active = Set(String).new, viewport_override : ViewportOverride? = nil, instanced = false) : Bounds?
      @count += 1
      raise ArgumentError.new("SVG geometry expansion limit exceeded") if @count > @max_elements || depth > @max_depth
      return nil if %w(defs title desc metadata linearGradient radialGradient pattern filter).includes?(element.name)
      return nil if !own && %w(mask clipPath).includes?(element.name)
      return nil if element.name == "symbol" && !instanced
      attrs = node_attributes(element, element.name == "svg")
      return nil if attrs["display"]? == "none" && !%w(mask clipPath).includes?(element.name)
      matrix *= SVG.parse_transform(attrs["transform"]? || "") unless own
      if element.name == "use"
        href = attrs["href"]? || attrs["xlink:href"]? || raise ArgumentError.new("SVG use requires href")
        raise ArgumentError.new("SVG use requires a local fragment") unless href.starts_with?('#') && href.size > 1
        id = href[1..]
        target = @definitions[id]? || raise ArgumentError.new("Missing SVG reference #{id}")
        raise ArgumentError.new("Cyclic SVG geometry reference #{id}") unless active.add?(id)
        begin
          viewport_target = %w(svg symbol).includes?(target.name)
          width = viewport_target ? viewport_length?(attrs, "width", 0, positive: true) : nil
          height = viewport_target ? viewport_length?(attrs, "height", 1, positive: true) : nil
          override = ViewportOverride.new(width, height) if viewport_target
          x = viewport_length(attrs, "x", 0, 0_f32)
          y = viewport_length(attrs, "y", 1, 0_f32)
          return geometry_bounds(target, depth + 1, matrix.translate(x, y), false, active, override, true)
        ensure
          active.delete(id)
        end
      end
      if !own && %w(svg symbol).includes?(element.name)
        x = viewport_length(attrs, "x", 0, 0_f32)
        y = viewport_length(attrs, "y", 1, 0_f32)
        width = viewport_override.try(&.width) || viewport_length(attrs, "width", 0, @viewport[0], positive: true)
        height = viewport_override.try(&.height) || viewport_length(attrs, "height", 1, @viewport[1], positive: true)
        return nil if width == 0 || height == 0
        box = attrs["viewBox"]?.try { |text| parse_view_box(text) }
        child_matrix = matrix.translate(x, y)
        child_matrix *= viewport_transform(box, width, height, attrs["preserveAspectRatio"]?) if box
        old_viewport = @viewport
        @viewport = box ? {box[2].to_f32, box[3].to_f32} : {width, height}
        begin
          result = nil.as(Bounds?)
          element.children.each do |child|
            next unless child.element?
            if bound = geometry_bounds(child, depth + 1, child_matrix, false, active)
              result = result ? { {result[0], bound[0]}.min, {result[1], bound[1]}.min, {result[2], bound[2]}.max, {result[3], bound[3]}.max } : bound
            end
          end
          return result
        ensure
          @viewport = old_viewport
        end
      end
      result = if element.name == "image"
                 _, x, y, width, height = image_geometry(attrs)
                 Vector::Path.rect(x, y, width, height).bounds(matrix)
               else
                 shape(element, attrs).try(&.bounds(matrix))
               end
      element.children.each do |child|
        next unless child.element?
        if bound = geometry_bounds(child, depth + 1, matrix, false, active)
          result = result ? { {result[0], bound[0]}.min, {result[1], bound[1]}.min, {result[2], bound[2]}.max, {result[3], bound[3]}.max } : bound
        end
      end
      result
    end

    private def object_mapping(element, depth) : Garnet::Math::Mat4?
      b = geometry_bounds(element, depth)
      return nil unless b && b[2] > b[0] && b[3] > b[1]
      mapping = Garnet::Math::Mat4.identity.translate(b[0].to_f32, b[1].to_f32).scale((b[2] - b[0]).to_f32, (b[3] - b[1]).to_f32)
      raise ArgumentError.new("SVG object bounds numeric range exceeded") unless mapping.to_a.all?(&.finite?)
      mapping
    end

    private def effect_units(value)
      raise ArgumentError.new("Unsupported SVG effect units") unless %w(userSpaceOnUse objectBoundingBox).includes?(value)
      value == "objectBoundingBox"
    end

    private def apply_effects(element, attrs, content, matrix, depth, clipping)
      if !clipping && (reference = attrs["filter"]?) && reference != "none"
        content = filter_source(reference, element, matrix, depth + 1, content)
      end
      if reference = attrs["clip-path"]?
        unless reference == "none"
          clip, _ = effect_source(reference, "clipPath", element, matrix, depth + 1)
          content = Graphics::Drawing.new([Graphics::LayerOp.new(content, mask: clip).as(Graphics::DrawingOp)])
        end
      end
      if !clipping && (reference = attrs["mask"]?) && reference != "none"
        mask, mode = effect_source(reference, "mask", element, matrix, depth + 1)
        content = Graphics::Drawing.new([Graphics::LayerOp.new(content, mask: mask, mask_mode: mode).as(Graphics::DrawingOp)])
      end
      content
    end

    private def effect_source(reference, kind, element, matrix, depth) : Tuple(Graphics::Drawing, Graphics::MaskMode)
      match = reference.match(/\Aurl\(\s*(['"]?)#([^\s()'"]+)\1\s*\)\z/) || raise ArgumentError.new("SVG effects require a local URL reference")
      id = match[2]
      source = @definitions[id]? || raise ArgumentError.new("Missing SVG effect #{id}")
      raise ArgumentError.new("Expected SVG #{kind}, got #{source.name}") unless source.name == kind
      ns = source.namespace.try(&.href)
      raise ArgumentError.new("Unsupported SVG effect namespace") unless ns.nil? || ns == "http://www.w3.org/2000/svg"
      key = "#{kind}:#{id}"
      raise ArgumentError.new("Cyclic SVG effect #{id}") unless @active.add?(key)
      begin
        attrs = node_attributes(source)
        inherited = @resource_inherited[id]
        if kind == "clipPath"
          mapping = matrix
          if effect_units(attrs["clipPathUnits"]? || "userSpaceOnUse")
            object = object_mapping(element, depth)
            return {empty_drawing, Graphics::MaskMode::Alpha} unless object
            mapping *= object
          end
          return {node(source, mapping, inherited, depth, resource: true, clipping: true), Graphics::MaskMode::Alpha}
        end
        region_object = effect_units(attrs["maskUnits"]? || "objectBoundingBox")
        content_object = effect_units(attrs["maskContentUnits"]? || "userSpaceOnUse")
        object = object_mapping(element, depth) if region_object || content_object
        return {empty_drawing, Graphics::MaskMode::Alpha} if (region_object || content_object) && !object
        x = gradient_coordinate(attrs["x"]? || "-10%", 0, region_object)
        y = gradient_coordinate(attrs["y"]? || "-10%", 1, region_object)
        width = gradient_coordinate(attrs["width"]? || "120%", 0, region_object)
        height = gradient_coordinate(attrs["height"]? || "120%", 1, region_object)
        raise ArgumentError.new("Negative SVG mask extent") if width < 0 || height < 0
        return {empty_drawing, Graphics::MaskMode::Alpha} if width == 0 || height == 0
        region_matrix = region_object ? matrix*object.not_nil! : matrix
        content_matrix = content_object ? matrix*object.not_nil! : matrix
        region = Graphics::Drawing.new([Graphics::PrimitiveOp.new(Vector::Shape.new(Vector::Path.rect(x, y, width, height), Garnet::Color::WHITE), region_matrix).as(Graphics::DrawingOp)])
        drawing = node(source, content_matrix, inherited, depth, resource: true)
        drawing = Graphics::Drawing.new([Graphics::LayerOp.new(drawing, mask: region).as(Graphics::DrawingOp)])
        type = attrs["mask-type"]? || "luminance"
        style = resource_style(source, inherited)
        mode = case type
               when "alpha" then Graphics::MaskMode::Alpha
               when "luminance"
                 case style["color-interpolation"]? || "sRGB"
                 when "sRGB", "auto" then Graphics::MaskMode::LuminanceSRGB
                 when "linearRGB"    then Graphics::MaskMode::Luminance
                 else                     raise ArgumentError.new("Unsupported mask color interpolation")
                 end
               else raise ArgumentError.new("Unsupported SVG mask-type")
               end
        {drawing, mode}
      ensure
        @active.delete(key)
      end
    end
  end
end
