require "xml"

module Garnet::SVG
  alias ImageResolver = Proc(String, Graphics::Texture)

  class Document
    getter width : Float32, height : Float32
    getter drawing : Graphics::Drawing

    def initialize(@width, @height, @drawing)
      raise ArgumentError.new("Invalid SVG viewport extent") unless {width, height}.all? { |v| v.finite? && 0 < v <= 16384 }
    end

    def target : Graphics::RenderTarget
      Graphics::RenderTarget.new(width.ceil.to_i, height.ceil.to_i)
    end

    # Parses an SVG document subject to byte, element, and nesting limits.
    #
    # Supply *image_resolver* to provide images referenced by the document.
    def self.parse(data : String, max_bytes : Int32 = 1_048_576, max_elements : Int32 = 10_000, max_depth : Int32 = 64, image_resolver : ImageResolver? = nil) : Document
      raise ArgumentError.new("SVG limits must be positive") unless max_bytes > 0 && max_elements > 0 && max_depth > 0
      raise ArgumentError.new("SVG document exceeds byte limit") if data.bytesize > max_bytes
      raise ArgumentError.new("SVG requires UTF-8 XML without DTDs") unless data.valid_encoding? && !data.includes?('\0') && !data.includes?("<!DOCTYPE")
      xml = XML.parse(data, options: XML::ParserOptions::NONET)
      if xml.children.any? { |child| child.type == XML::Node::Type::PI_NODE }
        raise ArgumentError.new("SVG processing instructions are not supported")
      end
      root = xml.root || raise ArgumentError.new("SVG root is missing")
      raise ArgumentError.new("Expected svg root element") unless root.name == "svg"
      DocumentLoader.new(max_elements, max_depth, image_resolver).load(root)
    rescue error : XML::Error
      raise ArgumentError.new("Invalid SVG XML: #{error.message}")
    end

    # Reads and parses an SVG document from *source* with the limits of `.parse`.
    #
    # Reads at most *max_bytes* plus one byte. Supply images either with
    # *image_resolver*, or with *resolve*, which maps each image href to a
    # content source, together with the *decoder* that reads those sources
    # (the same keywords as `Garnet::GLTF.load`). The two forms are exclusive.
    #
    # ```
    # document = Garnet::SVG::Document.load(Garnet::Content::FileSource.new("icon.svg"))
    # document = Garnet::SVG::Document.load(source,
    #   resolve: ->(href : String) { Garnet::Content::FileSource.new(File.join("icons", href)).as(Garnet::Content::Source) },
    #   decoder: Garnet::Graphics::STBDecoder.new)
    # ```
    def self.load(source : Content::Source, max_bytes : Int32 = 1_048_576, max_elements : Int32 = 10_000, max_depth : Int32 = 64,
                  image_resolver : ImageResolver? = nil, *, resolve : Proc(String, Content::Source)? = nil,
                  decoder : Graphics::ImageDecoder? = nil) : Document
      raise ArgumentError.new("SVG limits must be positive") unless max_bytes > 0
      if lookup = resolve
        raise ArgumentError.new("Pass either image_resolver or resolve, not both") if image_resolver
        raise ArgumentError.new("SVG images loaded through resolve require a decoder") unless decoder
        image_resolver = texture_resolver(lookup, decoder)
      end
      data = source.open { |io| IO::Sized.new(io, max_bytes.to_i64 + 1).gets_to_end }
      parse(data, max_bytes, max_elements, max_depth, image_resolver)
    end

    private def self.texture_resolver(resolve : Proc(String, Content::Source), decoder : Graphics::ImageDecoder) : ImageResolver
      ->(href : String) { Graphics::Texture.load(resolve.call(href), decoder) }
    end
  end

  private class DocumentLoader
    private record ViewportOverride, width : Float32?, height : Float32?

    STYLE  = %w(fill stroke color fill-rule fill-opacity stroke-opacity stroke-width stroke-linecap stroke-linejoin stroke-miterlimit stroke-dasharray stroke-dashoffset color-interpolation color-interpolation-filters stop-color stop-opacity clip-rule)
    COMMON = %w(id class style transform opacity display visibility clip-path mask mask-type filter)
    @count = 0
    @indexed = 0
    @definitions = {} of String => XML::Node
    @active = Set(String).new
    @images = {} of String => Graphics::Texture

    def initialize(@max_elements : Int32, @max_depth : Int32, @image_resolver : ImageResolver?)
    end

    def load(root : XML::Node) : Document
      index(root, 0)
      box = root["viewBox"]?.try { |text| parse_view_box(text) }
      width = root["width"]?.try { |text| SVG.length(text) } || box.try(&.[2].to_f32) || 300_f32
      height = root["height"]?.try { |text| SVG.length(text) } || box.try(&.[3].to_f32) || 150_f32
      raise ArgumentError.new("SVG viewport extent must be positive and at most 16384") unless {width, height}.all? { |v| v.finite? && 0 < v <= 16384 }
      @viewport = box ? {box[2].to_f32, box[3].to_f32} : {width, height}
      transform = Garnet::Math::Mat4.identity
      if box
        transform = viewport_transform(box, width, height, root["preserveAspectRatio"]?)
      end
      defaults = {"fill" => "black", "stroke" => "none", "color" => "black"}
      content = node(root, transform, defaults, 0, root: true)
      # The intrinsic viewport clips slice alignment and geometry outside bounds.
      clip = Graphics::Drawing.record do |r|
        r.transform(SVG.parse_transform(root["transform"]? || ""))
        r.fill(Vector::Path.rect(0, 0, width, height), Garnet::Color::WHITE)
      end
      drawing = Graphics::Drawing.new([Graphics::LayerOp.new(content, mask: clip).as(Graphics::DrawingOp)])
      Document.new(width, height, drawing)
    end

    private def index(element : XML::Node, depth : Int32, inherited = {} of String => String, graphical = {"fill" => "black", "stroke" => "none", "color" => "black"})
      @indexed += 1
      raise ArgumentError.new("SVG element/depth limit exceeded") if @indexed > @max_elements || depth > @max_depth
      style = definition_style(element, inherited)
      if id = element["id"]?
        raise ArgumentError.new("Duplicate SVG id #{id}") if @definitions.has_key?(id)
        @definitions[id] = element
        @definition_styles[id] = style
        @resource_inherited[id] = graphical
      end
      graphical = resource_style(element, graphical)
      element.children.each { |child| index(child, depth + 1, style, graphical) if child.element? }
    end

    private def instance(attrs, matrix, style, depth, clipping = false) : Graphics::Drawing
      href = attrs["href"]? || attrs["xlink:href"]? || raise ArgumentError.new("SVG use requires href")
      raise ArgumentError.new("SVG use requires a local fragment reference") unless href.starts_with?('#') && href.size > 1
      id = href[1..]
      target = @definitions[id]? || raise ArgumentError.new("Missing SVG reference #{id}")
      raise ArgumentError.new("Unsupported SVG use target #{target.name}") unless %w(svg symbol g use image path rect circle ellipse line polyline polygon).includes?(target.name)
      raise ArgumentError.new("Clip use must directly reference a shape") if clipping && !%w(path rect circle ellipse line polyline polygon).includes?(target.name)
      raise ArgumentError.new("Cyclic SVG reference #{id}") unless @active.add?(id)
      begin
        viewport_target = %w(svg symbol).includes?(target.name)
        width = viewport_target ? viewport_length?(attrs, "width", 0, positive: true) : dimension?(attrs, "width", positive: true)
        height = viewport_target ? viewport_length?(attrs, "height", 1, positive: true) : dimension?(attrs, "height", positive: true)
        override = ViewportOverride.new(width, height) if viewport_target
        x = viewport_length(attrs, "x", 0, 0_f32)
        y = viewport_length(attrs, "y", 1, 0_f32)
        node(target, matrix.translate(x, y), style, depth + 1, clipping: clipping, viewport_override: override, instanced: true)
      ensure
        @active.delete(id)
      end
    end

    private def node(element : XML::Node, parent : Garnet::Math::Mat4, inherited : Hash(String, String), depth : Int32, root = false, resource = false, clipping = false, viewport_override : ViewportOverride? = nil, instanced = false) : Graphics::Drawing
      @count += 1
      raise ArgumentError.new("SVG element/depth limit exceeded") if @count > @max_elements || depth > @max_depth
      ns = element.namespace.try(&.href)
      raise ArgumentError.new("Unsupported element namespace") unless ns.nil? || ns == "http://www.w3.org/2000/svg"
      return Graphics::Drawing.new([] of Graphics::DrawingOp) if {"title", "desc", "metadata", "linearGradient", "radialGradient", "pattern", "filter"}.includes?(element.name)
      return empty_drawing if !resource && %w(clipPath mask).includes?(element.name)
      return empty_drawing if element.name == "symbol" && !instanced
      local = node_attributes(element, root)
      style = inherited.dup
      STYLE.each do |key|
        if value = local[key]?
          style[key] = value unless value == "inherit"
        end
      end
      matrix = parent
      if value = local["transform"]?
        # Root transform is outside its viewBox transform.
        matrix = root ? SVG.parse_transform(value)*parent : parent*SVG.parse_transform(value)
      end
      display = local["display"]? || "inline"
      raise ArgumentError.new("Unsupported display value") unless {"inline", "none"}.includes?(display)
      visibility = local["visibility"]? || inherited["visibility"]? || "visible"
      raise ArgumentError.new("Unsupported visibility value") unless {"visible", "hidden", "collapse"}.includes?(visibility)
      style["visibility"] = visibility
      return Graphics::Drawing.new([] of Graphics::DrawingOp) if element.name == "defs"
      if !root && %w(svg symbol).includes?(element.name)
        return viewport_node(element, local, matrix, style, depth, resource, clipping, display, viewport_override)
      end
      operations = [] of Graphics::DrawingOp
      operations.concat(instance(local, matrix, style, depth, clipping).to_a) if element.name == "use"
      if element.name == "image"
        image = image_drawing(local, matrix)
        operations.concat(image.to_a) if visibility == "visible"
      end
      if path = shape(element, local)
        if visibility == "visible"
          if clipping
            rule = clip_rule(style["clip-rule"]? || "nonzero")
            operations << Graphics::PrimitiveOp.new(Vector::Shape.new(path, Garnet::Color::WHITE, rule), matrix)
          else
            add_paints(path, style, matrix, operations, depth)
          end
        else
          validate_paints(path, style, depth) unless clipping
        end
      end
      element.children.each do |child|
        if child.element?
          raise ArgumentError.new("Shapes cannot contain graphical children") unless {"svg", "g", "mask", "clipPath"}.includes?(element.name) || {"title", "desc", "metadata"}.includes?(child.name)
          raise ArgumentError.new("Unsupported clipPath child") if element.name == "clipPath" && !%w(path rect circle ellipse line polyline polygon use title desc metadata).includes?(child.name)
          operations.concat(node(child, matrix, style, depth + 1, clipping: clipping).to_a)
        elsif child.type == XML::Node::Type::TEXT_NODE
          raise ArgumentError.new("Unexpected SVG text") unless child.content.strip.empty?
        elsif child.type != XML::Node::Type::COMMENT_NODE
          raise ArgumentError.new("Unsupported SVG XML node")
        end
      end
      opacity = (clipping || (resource && element.name == "mask")) ? 1_f32 : alpha(local["opacity"]? || "1")
      content = apply_effects(element, local, Graphics::Drawing.new(operations), matrix, depth, clipping)
      (display == "none" && !resource) ? Graphics::Drawing.new([] of Graphics::DrawingOp) : Graphics::Drawing.new([Graphics::LayerOp.new(content, opacity).as(Graphics::DrawingOp)])
    end

    private def node_attributes(element, root = false)
      geometry = case element.name
                 when "svg"
                   %w(x y width height viewBox preserveAspectRatio version)
                 when "symbol"              then %w(x y width height viewBox preserveAspectRatio)
                 when "clipPath"            then %w(clipPathUnits)
                 when "mask"                then %w(maskUnits maskContentUnits x y width height)
                 when "g", "defs"           then [] of String
                 when "use"                 then %w(href x y width height)
                 when "image"               then %w(href x y width height preserveAspectRatio)
                 when "path"                then %w(d)
                 when "rect"                then %w(x y width height rx ry)
                 when "circle"              then %w(cx cy r)
                 when "ellipse"             then %w(cx cy rx ry)
                 when "line"                then %w(x1 y1 x2 y2)
                 when "polyline", "polygon" then %w(points)
                 else                            raise ArgumentError.new("Unsupported SVG element #{element.name}")
                 end
      local = {} of String => String
      element.attributes.each do |attr|
        if %w(use image).includes?(element.name) && attr.name == "href" && attr.namespace.try(&.href) == "http://www.w3.org/1999/xlink"
          local["xlink:href"] = attr.content
          next
        end
        raise ArgumentError.new("Unsupported SVG attribute namespace") unless attr.namespace.nil?
        next if attr.name.starts_with?("data-") || attr.name.starts_with?("aria-")
        raise ArgumentError.new("Unsupported SVG attribute #{attr.name}") unless (STYLE + COMMON + geometry).includes?(attr.name)
        local[attr.name] = attr.content
      end
      if inline = local["style"]?
        inline.split(';').each do |declaration|
          next if declaration.strip.empty?
          pair = declaration.split(':', 2)
          raise ArgumentError.new("Invalid inline SVG style") unless pair.size == 2
          key, value = pair[0].strip, pair[1].strip
          raise ArgumentError.new("Unsupported SVG style #{key}") unless (STYLE + %w(opacity display visibility clip-path mask mask-type filter)).includes?(key)
          local[key] = value
        end
      end
      local
    end

    private def dimension(attrs, name, default = 0_f32, positive = false)
      value = attrs[name]?.try { |v| SVG.length(v) } || default
      raise ArgumentError.new("Negative SVG #{name}") if positive && value < 0
      value
    end

    private def dimension?(attrs, name, positive = false) : Float32?
      attrs[name]?.try do |text|
        value = SVG.length(text)
        raise ArgumentError.new("Negative SVG #{name}") if positive && value < 0
        value
      end
    end

    private def viewport_length(attrs, name, axis : Int32, default : Float32, positive = false)
      text = attrs[name]?.try(&.strip)
      return default unless text
      value = if text.ends_with?('%')
                SVG.scalar(text[0...-1])*@viewport[axis]/100_f32
              else
                SVG.length(text)
              end
      raise ArgumentError.new("Negative SVG #{name}") if positive && value < 0
      value
    end

    private def viewport_length?(attrs, name, axis : Int32, positive = false) : Float32?
      return unless attrs[name]?
      viewport_length(attrs, name, axis, 0_f32, positive)
    end

    private def parse_view_box(text)
      box = SVG.numbers(text)
      raise ArgumentError.new("viewBox requires four values and positive extent") unless box.size == 4 && box[2] > 0 && box[3] > 0
      box
    end

    private def viewport_transform(box, width, height, preserve_aspect_ratio)
      sx, sy = width/box[2], height/box[3]
      aspect = (preserve_aspect_ratio || "xMidYMid meet").split
      align = aspect[0]? || ""
      mode = aspect[1]? || "meet"
      valid = align == "none" || align.matches?(/\Ax(Min|Mid|Max)Y(Min|Mid|Max)\z/)
      raise ArgumentError.new("Invalid preserveAspectRatio") unless valid && aspect.size <= 2 && {"meet", "slice"}.includes?(mode)
      sx = sy = (mode == "meet" ? {sx, sy}.min : {sx, sy}.max) unless align == "none"
      tx, ty = -box[0]*sx, -box[1]*sy
      tx += (width - box[2]*sx)*(align.includes?("xMid") ? 0.5 : 1.0) if align.includes?("xMid") || align.includes?("xMax")
      ty += (height - box[3]*sy)*(align.includes?("YMid") ? 0.5 : 1.0) if align.includes?("YMid") || align.includes?("YMax")
      transform = Garnet::Math::Mat4.identity.translate(tx.to_f32, ty.to_f32).scale(sx.to_f32, sy.to_f32)
      raise ArgumentError.new("viewBox transform numeric range exceeded") unless transform.to_a.all?(&.finite?)
      transform
    end

    private def viewport_node(element, attrs, matrix, style, depth, resource, clipping, display, override)
      x = viewport_length(attrs, "x", 0, 0_f32)
      y = viewport_length(attrs, "y", 1, 0_f32)
      width = override.try(&.width) || viewport_length(attrs, "width", 0, @viewport[0], positive: true)
      height = override.try(&.height) || viewport_length(attrs, "height", 1, @viewport[1], positive: true)
      return empty_drawing if width == 0 || height == 0
      box = attrs["viewBox"]?.try { |text| parse_view_box(text) }
      viewport_matrix = matrix.translate(x, y)
      child_matrix = box ? viewport_matrix*viewport_transform(box, width, height, attrs["preserveAspectRatio"]?) : viewport_matrix
      clip = Graphics::Drawing.record do |drawing|
        drawing.transform(viewport_matrix)
        drawing.fill(Vector::Path.rect(0, 0, width, height), Garnet::Color::WHITE)
      end
      old_viewport = @viewport
      @viewport = box ? {box[2].to_f32, box[3].to_f32} : {width, height}
      begin
        operations = [] of Graphics::DrawingOp
        element.children.each do |child|
          if child.element?
            operations.concat(node(child, child_matrix, style, depth + 1, clipping: clipping).to_a)
          elsif child.type == XML::Node::Type::TEXT_NODE
            raise ArgumentError.new("Unexpected SVG text") unless child.content.strip.empty?
          elsif child.type != XML::Node::Type::COMMENT_NODE
            raise ArgumentError.new("Unsupported SVG XML node")
          end
        end
        content = Graphics::Drawing.new([Graphics::LayerOp.new(Graphics::Drawing.new(operations), mask: clip).as(Graphics::DrawingOp)])
        content = apply_effects(element, attrs, content, child_matrix, depth, clipping)
        opacity = clipping ? 1_f32 : alpha(attrs["opacity"]? || "1")
        (display == "none" && !resource) ? empty_drawing : Graphics::Drawing.new([Graphics::LayerOp.new(content, opacity).as(Graphics::DrawingOp)])
      ensure
        @viewport = old_viewport
      end
    end

    private def image_geometry(attrs)
      href = attrs["href"]? || attrs["xlink:href"]? || raise ArgumentError.new("SVG image requires href")
      raise ArgumentError.new("SVG image href cannot be empty") if href.empty?
      texture = @images[href]? || begin
        resolver = @image_resolver || raise ArgumentError.new("SVG image requires an image resolver")
        @images[href] = resolver.call(href)
      end
      x = viewport_length(attrs, "x", 0, 0_f32)
      y = viewport_length(attrs, "y", 1, 0_f32)
      declared_width = viewport_length?(attrs, "width", 0, positive: true)
      declared_height = viewport_length?(attrs, "height", 1, positive: true)
      width = declared_width || declared_height.try { |height| height*texture.width/texture.height } || texture.width.to_f32
      height = declared_height || declared_width.try { |width| width*texture.height/texture.width } || texture.height.to_f32
      {texture, x, y, width, height}
    end

    private def image_drawing(attrs, matrix)
      texture, x, y, width, height = image_geometry(attrs)
      return empty_drawing if width == 0 || height == 0
      box = [0_f64, 0_f64, texture.width.to_f64, texture.height.to_f64]
      viewport_matrix = matrix.translate(x, y)
      image_matrix = viewport_matrix*viewport_transform(box, width, height, attrs["preserveAspectRatio"]?)
      content = Graphics::Drawing.record do |drawing|
        drawing.transform(image_matrix)
        drawing.scale(texture.width.to_f32, texture.height.to_f32)
        drawing.draw_mesh(Graphics::Drawing::QUAD, Graphics::Material.new(Graphics::TextureRegion.new(texture), Graphics::Sampler.new(Graphics::Filter::Linear)))
      end
      clip = Graphics::Drawing.record do |drawing|
        drawing.transform(viewport_matrix)
        drawing.fill(Vector::Path.rect(0, 0, width, height), Garnet::Color::WHITE)
      end
      Graphics::Drawing.new([Graphics::LayerOp.new(content, mask: clip).as(Graphics::DrawingOp)])
    end

    private def shape(element, attrs) : Vector::Path?
      case element.name
      when "path" then SVG.parse_path(attrs["d"]? || "")
      when "rect"
        x, y = dimension(attrs, "x"), dimension(attrs, "y")
        w, h = dimension(attrs, "width", positive: true), dimension(attrs, "height", positive: true)
        rx = dimension(attrs, "rx", dimension(attrs, "ry", positive: true), positive: true)
        ry = dimension(attrs, "ry", rx, positive: true)
        return Vector::Path.build { } if w == 0 || h == 0
        rx, ry = {rx, w/2}.min, {ry, h/2}.min
        return Vector::Path.rect(x, y, w, h) if rx == 0 || ry == 0
        Vector::Path.build do |p|
          p.move_to(x + rx, y); p.line_to(x + w - rx, y); p.svg_arc_to(rx, ry, 0, false, true, x + w, y + ry)
          p.line_to(x + w, y + h - ry); p.svg_arc_to(rx, ry, 0, false, true, x + w - rx, y + h)
          p.line_to(x + rx, y + h); p.svg_arc_to(rx, ry, 0, false, true, x, y + h - ry)
          p.line_to(x, y + ry); p.svg_arc_to(rx, ry, 0, false, true, x + rx, y); p.close
        end
      when "circle", "ellipse"
        x, y = dimension(attrs, "cx"), dimension(attrs, "cy")
        rx = dimension(attrs, element.name == "circle" ? "r" : "rx", positive: true)
        ry = element.name == "circle" ? rx : dimension(attrs, "ry", positive: true)
        return Vector::Path.build { } if rx == 0 || ry == 0
        Vector::Path.build { |p| p.ellipse(x, y, rx, ry, 0, 0, 2*::Math::PI); p.close }
      when "line"
        Vector::Path.build { |p| p.move_to(dimension(attrs, "x1"), dimension(attrs, "y1")); p.line_to(dimension(attrs, "x2"), dimension(attrs, "y2")) }
      when "polygon", "polyline"
        points = SVG.numbers(attrs["points"]? || "")
        raise ArgumentError.new("Odd SVG points list") unless points.size.even?
        Vector::Path.build do |p|
          points.each_slice(2).with_index { |pair, i| i == 0 ? p.move_to(pair[0], pair[1]) : p.line_to(pair[0], pair[1]) }
          p.close if element.name == "polygon" && !points.empty?
        end
      end
    end

    private def alpha(text)
      value = SVG.scalar(text)
      value.clamp(0_f32, 1_f32)
    end

    private def paint(path, text, style, opacity, depth)
      if reference = text.match(/\Aurl\(\s*(['"]?)#([^\s()'"]+)\1\s*\)\z/)
        source = @definitions[reference[2]]? || raise ArgumentError.new("Missing SVG paint server #{reference[2]}")
        return source.name == "pattern" ? pattern_paint(reference[2], path, opacity, depth + 1) : gradient_paint(reference[2], path, opacity)
      end
      value = text == "currentColor" ? style["color"] : text
      color = SVG.solid_color(value)
      color.try { |c| Garnet::Color.new(c.red, c.green, c.blue, c.alpha*opacity) }
    end

    private def validate_paints(path, style, depth)
      paint(path, style["fill"], style, alpha(style["fill-opacity"]? || "1"), depth)
      paint(path, style["stroke"], style, alpha(style["stroke-opacity"]? || "1"), depth)
    end

    private def add_paints(path, style, matrix, operations, depth)
      fill = paint(path, style["fill"], style, alpha(style["fill-opacity"]? || "1"), depth)
      stroke = paint(path, style["stroke"], style, alpha(style["stroke-opacity"]? || "1"), depth)
      rule = case style["fill-rule"]? || "nonzero"
             when "nonzero" then Vector::FillRule::NonZero
             when "evenodd" then Vector::FillRule::EvenOdd
             else                raise ArgumentError.new("Unsupported fill rule")
             end
      if fill
        case fill
        when PatternPaint
          primitive = Vector::Shape.new(path, Garnet::Color.new(1_f32, 1_f32, 1_f32, fill.opacity), rule)
          operations << Graphics::PatternOp.new(fill.content, fill.target, primitive, fill.mapping, matrix)
        else
          operations << Graphics::PrimitiveOp.new(Vector::Shape.new(path, fill, rule), matrix)
        end
      end
      width = dimension(style, "stroke-width", 1_f32, positive: true)
      if stroke && width > 0
        cap = Vector::LineCap.parse(style["stroke-linecap"]? || "butt")
        join = Vector::LineJoin.parse(style["stroke-linejoin"]? || "miter")
        dash = style["stroke-dasharray"]? || "none"
        dashes = dash == "none" ? [] of Float64 : SVG.numbers(dash)
        outline = Vector::Stroke.new(width: width.to_f64, cap: cap, join: join,
          miter_limit: SVG.scalar(style["stroke-miterlimit"]? || "4").to_f64,
          dashes: dashes, dash_offset: SVG.length(style["stroke-dashoffset"]? || "0").to_f64)
        case stroke
        when PatternPaint
          primitive = Vector::StrokedShape.new(path, Garnet::Color.new(1_f32, 1_f32, 1_f32, stroke.opacity), outline)
          operations << Graphics::PatternOp.new(stroke.content, stroke.target, primitive, stroke.mapping, matrix)
        else
          operations << Graphics::PrimitiveOp.new(Vector::StrokedShape.new(path, stroke, outline), matrix)
        end
      end
    end
  end
end
