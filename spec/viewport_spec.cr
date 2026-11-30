require "spec"
require "../src/garnet-svg"

private def viewport_primitives(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::PrimitiveOp)
  result = [] of Garnet::Graphics::PrimitiveOp
  drawing.each do |operation|
    case operation
    when Garnet::Graphics::PrimitiveOp
      result << operation
    when Garnet::Graphics::LayerOp
      result.concat(viewport_primitives(operation.content))
      result.concat(viewport_primitives(operation.mask.not_nil!)) if operation.mask
    when Garnet::Graphics::PictureOp
      result.concat(viewport_primitives(operation.content))
    end
  end
  result
end

private def painted_viewport_primitives(drawing)
  viewport_primitives(drawing).select do |operation|
    shape = operation.primitive.as?(Garnet::Vector::Shape)
    color = shape.try(&.paint.as?(Garnet::Color))
    color && color.red == 1_f32 && color.green == 0_f32 && color.blue == 0_f32
  end
end

it "maps and clips nested SVG viewports" do
  document = Garnet::SVG::Document.parse(%(<svg width="40" height="20"><svg x="10" y="2" width="20" height="10" viewBox="0 0 10 10"><rect width="20" height="10" fill="red"/></svg></svg>))
  primitive = painted_viewport_primitives(document.drawing).first
  primitive.transform.transform(0_f32, 0_f32).should eq({15_f32, 2_f32})
  primitive.transform.transform(10_f32, 10_f32).should eq({25_f32, 12_f32})
  viewport_primitives(document.drawing).size.should be >= 3 # content plus nested and root clips
end

it "supports independent nested scaling and percentage viewport geometry" do
  document = Garnet::SVG::Document.parse(%(<svg width="40" height="20" viewBox="0 0 80 40"><svg x="25%" y="25%" width="50%" height="50%" viewBox="0 0 10 10" preserveAspectRatio="none"><rect width="10" height="10" fill="red"/></svg></svg>))
  primitive = painted_viewport_primitives(document.drawing).first
  primitive.transform.transform(0_f32, 0_f32).should eq({10_f32, 5_f32})
  primitive.transform.transform(10_f32, 10_f32).should eq({30_f32, 15_f32})
end

it "instantiates symbol viewports with use size overrides" do
  source = %(<svg width="32" height="20"><defs><symbol id="tile" viewBox="0 0 10 10"><rect width="10" height="10" fill="red"/></symbol></defs><use href="#tile" x="2" y="3" width="20" height="10"/></svg>)
  document = Garnet::SVG::Document.parse(source)
  painted = painted_viewport_primitives(document.drawing)
  painted.size.should eq(1)
  painted.first.transform.transform(0_f32, 0_f32).should eq({7_f32, 3_f32})
  painted.first.transform.transform(10_f32, 10_f32).should eq({17_f32, 13_f32})
end

it "keeps symbols non-rendering until use creates a viewport instance" do
  source = %(<svg width="40" height="20"><symbol id="tile" viewBox="0 0 4 2"><rect width="4" height="2" fill="red"/></symbol><use href="#tile" x="25%" width="50%" height="50%"/></svg>)
  painted = painted_viewport_primitives(Garnet::SVG::Document.parse(source).drawing)
  painted.size.should eq(1)
  painted.first.transform.transform(0_f32, 0_f32).should eq({10_f32, 0_f32})
  painted.first.transform.transform(4_f32, 2_f32).should eq({30_f32, 10_f32})
end

it "validates nested and instanced viewport extents" do
  Garnet::SVG::Document.parse(%(<svg width="20" height="10"><svg width="0" height="4"><rect width="4" height="4"/></svg></svg>)).drawing.size.should be > 0
  [
    %(<svg width="20" height="10"><svg width="-1" height="4"/></svg>),
    %(<svg width="20" height="10"><svg width="4" height="4" viewBox="0 0 0 2"/></svg>),
    %(<svg width="20" height="10"><defs><symbol id="s" viewBox="0 0 2 2"><rect width="2" height="2"/></symbol></defs><use href="#s" width="-1" height="2"/></svg>),
  ].each { |source| expect_raises(ArgumentError) { Garnet::SVG::Document.parse(source) } }
end
