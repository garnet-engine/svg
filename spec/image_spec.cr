require "spec"
require "../src/garnet-svg"

private def svg_image_primitives(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::PrimitiveOp)
  result = [] of Garnet::Graphics::PrimitiveOp
  drawing.each do |operation|
    case operation
    when Garnet::Graphics::PrimitiveOp
      result << operation
    when Garnet::Graphics::LayerOp
      result.concat(svg_image_primitives(operation.content))
      result.concat(svg_image_primitives(operation.mask.not_nil!)) if operation.mask
    when Garnet::Graphics::PictureOp
      result.concat(svg_image_primitives(operation.content))
    end
  end
  result
end

it "resolves SVG images into ordinary textured drawing primitives" do
  texture = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 1, Bytes[255, 0, 0, 255, 0, 0, 255, 255]))
  requested = [] of String
  resolver = ->(href : String) do
    requested << href
    texture
  end
  document = Garnet::SVG::Document.parse(%(<svg width="24" height="12"><image href="asset.png" x="2" y="3" width="16" height="6" preserveAspectRatio="none"/></svg>), image_resolver: resolver)
  requested.should eq(["asset.png"])
  image = svg_image_primitives(document.drawing).find { |operation| operation.primitive.is_a?(Garnet::Graphics::MeshPrimitive) }.not_nil!
  image.transform.transform(0_f32, 0_f32).should eq({2_f32, 3_f32})
  image.transform.transform(1_f32, 1_f32).should eq({18_f32, 9_f32})
  draws = [] of Garnet::Graphics::Draw
  image.primitive.each_draw { |draw| draws << draw }
  draws.first.material.region.texture.resource.should be(texture.resource)
  draws.first.material.sampler.filter.should eq(Garnet::Graphics::Filter::Linear)
end

it "applies intrinsic aspect mapping and accepts legacy image href" do
  texture = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(2, 1, Bytes.new(8, 255_u8)))
  resolver = ->(_href : String) { texture }
  document = Garnet::SVG::Document.parse(%(<svg xmlns:xlink="http://www.w3.org/1999/xlink" width="20" height="20"><image xlink:href="old.png" x="2" y="2" width="12" height="12"/></svg>), image_resolver: resolver)
  image = svg_image_primitives(document.drawing).find { |operation| operation.primitive.is_a?(Garnet::Graphics::MeshPrimitive) }.not_nil!
  image.transform.transform(0_f32, 0_f32).should eq({2_f32, 5_f32})
  image.transform.transform(1_f32, 1_f32).should eq({14_f32, 11_f32})
end

it "requires an image resolver and validates image geometry" do
  expect_raises(ArgumentError, "resolver") do
    Garnet::SVG::Document.parse(%(<svg><image href="asset.png" width="2" height="2"/></svg>))
  end
  texture = Garnet::Graphics::Texture.new(Garnet::Graphics::Image.new(1, 1, Bytes[255, 255, 255, 255]))
  resolver = ->(_href : String) { texture }
  [
    %(<svg><image width="2" height="2"/></svg>),
    %(<svg><image href="asset.png" width="-1" height="2"/></svg>),
    %(<svg><image href="asset.png" width="2" height="2" preserveAspectRatio="bad"/></svg>),
  ].each do |source|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(source, image_resolver: resolver) }
  end
end

describe "Garnet::SVG::Document.load" do
  it "loads from a content source and resolves images through sources and a decoder" do
    svg = %(<svg width="24" height="12"><image href="asset.rgba" width="16" height="6"/></svg>)
    info = Garnet::Graphics::ImageInfo.new(2, 1)
    pixels = Garnet::Content::MemorySource.new(Bytes[255, 0, 0, 255, 0, 0, 255, 255])
    requested = [] of String
    resolve = ->(href : String) do
      requested << href
      pixels.as(Garnet::Content::Source)
    end
    document = Garnet::SVG::Document.load(Garnet::Content::MemorySource.new(svg.to_slice),
      resolve: resolve, decoder: Garnet::Graphics::RGBA8Decoder.new(info))
    requested.should eq(["asset.rgba"])
    document.width.should eq(24_f32)
    image = svg_image_primitives(document.drawing).find { |operation| operation.primitive.is_a?(Garnet::Graphics::MeshPrimitive) }.not_nil!
    draws = [] of Garnet::Graphics::Draw
    image.primitive.each_draw { |draw| draws << draw }
    draws.first.material.region.texture.resource.source.should be(pixels)

    expect_raises(ArgumentError, "byte limit") { Garnet::SVG::Document.load(Garnet::Content::MemorySource.new(svg.to_slice), max_bytes: 8) }
    expect_raises(ArgumentError, "decoder") { Garnet::SVG::Document.load(Garnet::Content::MemorySource.new(svg.to_slice), resolve: resolve) }
    importer = Garnet::Content::Importer.default?("svg").should_not be_nil
    importer.extensions.should eq([".svg"])
  end
end
