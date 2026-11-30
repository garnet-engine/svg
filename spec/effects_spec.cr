require "spec"
require "../src/garnet-svg"

private def svg_effect_layers(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::LayerOp)
  result = [] of Garnet::Graphics::LayerOp
  drawing.each do |op|
    if op.is_a?(Garnet::Graphics::LayerOp)
      result << op
      result.concat(svg_effect_layers(op.content))
    end
  end
  result
end

it "lowers local SVG clipping and masking into ordinary drawing layers" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><clipPath id="c"><circle r="5" cx="5" cy="5"/></clipPath><mask id="m" mask-type="alpha"><rect width="10" height="10" fill="white"/></mask></defs><rect width="10" height="10" clip-path="url(#c)" mask="url(#m)" opacity=".5"/></svg>))
  layers = svg_effect_layers(doc.drawing)
  layers.count { |layer| !layer.mask.nil? }.should eq(3)
  layers.any? { |layer| layer.opacity == 0.5_f32 }.should be_true
end

it "supports object-relative effects on transformed groups and instances" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><clipPath id="c" clipPathUnits="objectBoundingBox"><rect width=".5" height="1"/></clipPath><rect id="shape" width="10" height="10"/></defs><g clip-path="url(#c)"><use href="#shape" transform="rotate(30)"/><rect x="20" width="10" height="10" fill="none"/></g></svg>))
  svg_effect_layers(doc.drawing).count { |layer| !layer.mask.nil? }.should eq(2)
end

it "rejects recursive, missing, external and invalid effect resources" do
  [%(<svg><rect width="4" height="4" clip-path="url(#missing)"/></svg>),
   %(<svg><rect mask="url(other.svg#m)"/></svg>),
   %(<svg><defs><clipPath id="c" clip-path="url(#c)"><rect width="4" height="4"/></clipPath></defs><rect width="4" height="4" clip-path="url(#c)"/></svg>),
   %(<svg><defs><mask id="m"><rect width="4" height="4" mask="url(#m)"/></mask></defs><rect width="4" height="4" mask="url(#m)"/></svg>),
   %(<svg><defs><mask id="m" width="-1"/></defs><rect width="4" height="4" mask="url(#m)"/></svg>),
   %(<svg><defs><clipPath id="c"><g/></clipPath></defs><rect width="4" height="4" clip-path="url(#c)"/></svg>)].each do |source|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(source) }
  end
end

it "bounds effect expansion and accepts empty effect resources" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><clipPath id="c"/><mask id="m" width="0"/></defs><rect width="10" height="10" clip-path="url(#c)"/><rect width="10" height="10" mask="url(#m)"/></svg>))
  svg_effect_layers(doc.drawing).count { |layer| !layer.mask.nil? }.should eq(3)
  source = %(<svg><defs><clipPath id="c"><rect width="10" height="10"/></clipPath></defs><rect width="10" height="10" clip-path="url(#c)"/><rect width="10" height="10" clip-path="url(#c)"/></svg>)
  expect_raises(ArgumentError, "limit") { Garnet::SVG::Document.parse(source, max_elements: 7) }
end
