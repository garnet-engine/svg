require "spec"
require "../src/garnet-svg"

private def svg_effects(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::ImageEffect)
  result = [] of Garnet::Graphics::ImageEffect
  drawing.each do |operation|
    case operation
    when Garnet::Graphics::EffectsOp
      result.concat(operation.chain.effects)
      result.concat(svg_effects(operation.content))
    when Garnet::Graphics::LayerOp
      result.concat(svg_effects(operation.content))
    when Garnet::Graphics::PictureOp
      result.concat(svg_effects(operation.content))
    end
  end
  result
end

it "lowers sequential SVG blur and color-matrix primitives to generic effects" do
  document = Garnet::SVG::Document.parse(%(<svg width="40" height="40"><defs><filter id="f" filterUnits="userSpaceOnUse" x="0" y="0" width="40" height="40"><feGaussianBlur stdDeviation="2 3" result="soft"/><feColorMatrix in="soft" type="matrix" values="0 0 0 0 0  0 1 0 0 0  0 0 0 0 0  0 0 0 1 0"/></filter></defs><rect transform="scale(2 1)" x="4" y="4" width="8" height="8" fill="red" filter="url(#f)"/></svg>))
  effects = svg_effects(document.drawing)
  blur = effects[0].as(Garnet::Graphics::GaussianBlur)
  {blur.sigma_x, blur.sigma_y}.should eq({4_f32, 3_f32})
  blur.space.drawing_units?.should be_true
  matrix = effects[1].as(Garnet::Graphics::ColorMatrix)
  matrix.values[6].should eq(1_f32)
end

it "constructs saturate, hue rotation, and luminance-to-alpha matrices" do
  source = %(<svg><defs><filter id="f" display="none"><feColorMatrix type="saturate" values="0"/><feColorMatrix type="hueRotate" values="90"/><feColorMatrix type="luminanceToAlpha"/></filter></defs><rect width="10" height="20" filter="url(#f)"/></svg>)
  effects = svg_effects(Garnet::SVG::Document.parse(source).drawing)
  gray = effects[0].as(Garnet::Graphics::ColorMatrix).values
  gray[0].should be_close(0.213_f32, 1e-5)
  gray[1].should be_close(0.715_f32, 1e-5)
  hue = effects[1].as(Garnet::Graphics::ColorMatrix).values
  hue[0].should be_close(0_f32, 0.001)
  alpha = effects[2].as(Garnet::Graphics::ColorMatrix).values
  alpha[15, 5].should eq([0.2126_f32, 0.7152_f32, 0.0722_f32, 0_f32, 0_f32])
end

it "maps object-relative blur lengths and validates the bounded filter graph" do
  source = %(<svg><defs><filter id="f" primitiveUnits="objectBoundingBox"><feGaussianBlur stdDeviation=".1 .2"/></filter></defs><rect width="10" height="20" filter="url(#f)"/></svg>)
  blur = svg_effects(Garnet::SVG::Document.parse(source).drawing).first.as(Garnet::Graphics::GaussianBlur)
  {blur.sigma_x, blur.sigma_y}.should eq({1_f32, 4_f32})

  [
    %(<filter id="f"><feGaussianBlur in="SourceAlpha" stdDeviation="1"/></filter>),
    %(<filter id="f"><feGaussianBlur stdDeviation="1" edgeMode="wrap"/></filter>),
    %(<filter id="f"><feGaussianBlur stdDeviation="-1"/></filter>),
    %(<filter id="f"><feGaussianBlur stdDeviation="1" x="0"/></filter>),
    %(<filter id="f"><feColorMatrix type="matrix" values="1 0"/></filter>),
    %(<filter id="f"><feColorMatrix type="unknown"/></filter>),
    %(<filter id="f" color-interpolation-filters="sRGB"><feGaussianBlur stdDeviation="1"/></filter>),
  ].each do |filter|
    expect_raises(ArgumentError) do
      Garnet::SVG::Document.parse(%(<svg><defs>#{filter}</defs><rect width="10" height="10" filter="url(#f)"/></svg>))
    end
  end
end
