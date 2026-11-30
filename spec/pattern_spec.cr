require "spec"
require "../src/garnet-svg"

private def pattern_operations(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::PatternOp)
  result = [] of Garnet::Graphics::PatternOp
  drawing.each do |operation|
    case operation
    when Garnet::Graphics::PatternOp
      result << operation
    when Garnet::Graphics::LayerOp
      result.concat(pattern_operations(operation.content))
    when Garnet::Graphics::PictureOp
      result.concat(pattern_operations(operation.content))
    end
  end
  result
end

it "lowers user-space SVG patterns to retained drawing pattern operations" do
  document = Garnet::SVG::Document.parse(%(<svg width="20" height="20"><defs><pattern id="p" patternUnits="userSpaceOnUse" x="1" y="2" width="4" height="5" patternTransform="translate(1 0)"><rect width="2" height="2" fill="red"/></pattern></defs><rect width="20" height="20" fill="url(#p)" fill-opacity=".5"/></svg>))
  operation = pattern_operations(document.drawing).first
  {operation.target.width, operation.target.height}.should eq({4, 5})
  {operation.mapping.width, operation.mapping.height}.should eq({4_f32, 5_f32})
  operation.mapping.transform.e.should be_close(-2_f32, 1e-6)
  operation.primitive.as(Garnet::Vector::Shape).paint.as(Garnet::Color).alpha.should eq(0.5_f32)
  operation.content.size.should be > 0
end

it "maps object-relative tile and content coordinates through geometry bounds" do
  document = Garnet::SVG::Document.parse(%(<svg><defs><pattern id="p" width="25%" height="50%" patternContentUnits="objectBoundingBox"><rect width=".5" height="1" fill="blue"/></pattern></defs><rect x="10" y="20" width="40" height="20" fill="url(#p)"/></svg>))
  operation = pattern_operations(document.drawing).first
  {operation.target.width, operation.target.height}.should eq({10, 10})
  {operation.mapping.width, operation.mapping.height}.should eq({0.25_f32, 0.5_f32})
  operation.mapping.transform.a.should be_close(0.025_f32, 1e-6)
  operation.mapping.transform.d.should be_close(0.05_f32, 1e-6)
end

it "inherits pattern template attributes and content and rejects unsafe references" do
  document = Garnet::SVG::Document.parse(%(<svg><defs><pattern id="base" patternUnits="userSpaceOnUse" width="4" height="4"><rect width="2" height="4" fill="red"/></pattern><pattern id="p" href="#base" x="1"/></defs><rect width="12" height="8" fill="url(#p)"/></svg>))
  operation = pattern_operations(document.drawing).first
  operation.mapping.width.should eq(4_f32)
  operation.content.size.should be > 0
  [%(<pattern id="p" href="#p"/>), %(<pattern id="p" href="external.svg#x"/>), %(<pattern id="p" width="-1" height="2"/>), %(<pattern id="p" width="2" height="2" unknown="x"/>), %(<pattern id="p" width="2" height="2" patternTransform="scale(0)"/>), %(<pattern id="p" width="2" height="2"><rect width="2" height="2" fill="url(#p)"/></pattern>)].each do |definition|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(%(<svg><defs>#{definition}</defs><rect width="4" height="4" fill="url(#p)"/></svg>)) }
  end
end
