require "spec"
require "../src/garnet-svg"

private def gradient_paints(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Color | Garnet::Graphics::Gradient | Garnet::Graphics::ImagePattern)
  paints = [] of (Garnet::Color | Garnet::Graphics::Gradient | Garnet::Graphics::ImagePattern)
  drawing.each do |op|
    case op
    when Garnet::Graphics::PrimitiveOp
      paints << op.primitive.as(Garnet::Vector::Shape).paint
    when Garnet::Graphics::LayerOp
      paints.concat(gradient_paints(op.content))
    end
  end
  paints
end

it "maps SVG gradients through object bounds and inherits gradient templates" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><linearGradient id="base"><stop offset="0%" stop-color="red"/><stop offset="100%" stop-color="blue"/></linearGradient><linearGradient id="paint" href="#base" gradientTransform="translate(.25 0)" spreadMethod="reflect"/></defs><rect x="10" y="20" width="40" height="10" fill="url(#paint)" fill-opacity=".5"/></svg>))
  paint = gradient_paints(doc.drawing).first.as(Garnet::Graphics::LinearGradient)
  paint.transform.a.should be_close(0.025, 1e-6)
  paint.transform.e.should be_close(-0.5, 1e-6)
  paint.spread.reflect?.should be_true
  paint.interpolation.srgb?.should be_true
  paint.stops.last.color.alpha.should eq(0.5_f32)
end

it "resolves gradient styles from definition ancestors and clamps stop offsets" do
  doc = Garnet::SVG::Document.parse(%(<svg color="red"><defs color="blue" color-interpolation="linearRGB"><linearGradient id="p" gradientUnits="userSpaceOnUse" x2="20"><stop offset="-1" stop-color="currentColor"/><stop offset="80%" stop-color="red"/><stop offset="20%" style="stop-color:white;stop-opacity:50%"/></linearGradient></defs><rect width="20" height="20" color="green" fill="url(#p)"/></svg>))
  paint = gradient_paints(doc.drawing).first.as(Garnet::Graphics::LinearGradient)
  paint.interpolation.linear_rgb?.should be_true
  paint.stops.map(&.offset).should eq([0_f32, 0.8_f32, 0.8_f32])
  paint.stops.first.color.blue.should eq(1_f32)
  paint.stops.last.color.alpha.should eq(0.5_f32)
end

it "supports centered radial gradients, empty stops and degenerate gradients" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><radialGradient id="p"><stop stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient><linearGradient id="empty"/><linearGradient id="flat" x2="0"><stop stop-color="red"/><stop offset="1" stop-color="blue"/></linearGradient></defs><rect width="20" height="10" fill="url(#p)"/><rect width="2" height="2" fill="url(#empty)"/><rect width="3" height="3" fill="url(#flat)"/></svg>))
  paints = gradient_paints(doc.drawing)
  paints.size.should eq(2)
  radial = paints.first.as(Garnet::Graphics::RadialGradient)
  radial.radius.should eq(0.5_f32)
  radial.transform.d.should be_close(0.1, 1e-6)
  paints.last.as(Garnet::Color).blue.should eq(1_f32)
end

it "maps SVG focal circles to generic two-circle gradients" do
  doc = Garnet::SVG::Document.parse(%(<svg><defs><radialGradient id="p" cx="75%" cy="50%" r="50%" fx="10%" fy="20%" fr="5%" spreadMethod="repeat"><stop stop-color="white"/><stop offset="1" stop-color="black"/></radialGradient></defs><rect x="10" y="20" width="40" height="20" fill="url(#p)"/></svg>))
  paint = gradient_paints(doc.drawing).first.as(Garnet::Graphics::TwoCircleGradient)
  {paint.x0, paint.y0, paint.radius0}.should eq({0.1_f32, 0.2_f32, 0.05_f32})
  {paint.x1, paint.y1, paint.radius1}.should eq({0.75_f32, 0.5_f32, 0.5_f32})
  paint.spread.repeat?.should be_true
  paint.transform.a.should be_close(0.025, 1e-6)
end

it "rejects unsupported or unsafe gradient references and geometry" do
  [%(<linearGradient id="p" href="#p"/>), %(<linearGradient id="p" href="other.svg#x"/>),
   %(<radialGradient id="p" fr="-1"><stop/><stop offset="1"/></radialGradient>),
   %(<linearGradient id="p" gradientTransform="scale(0)"><stop/><stop offset="1"/></linearGradient>),
   %(<linearGradient id="p"><stop unknown="x"/></linearGradient>)].each do |definition|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(%(<svg><defs>#{definition}</defs><rect width="4" height="4" fill="url(#p)"/></svg>)) }
  end
end

it "uses root viewBox dimensions for gradient percentages and supports quoted local URLs" do
  doc = Garnet::SVG::Document.parse(%(<svg width="200" height="100" viewBox="0 0 40 20"><linearGradient id="p" gradientUnits="userSpaceOnUse" x2="50%"><stop/><stop offset="1" stop-color="white"/></linearGradient><rect width="40" height="20" fill="url('#p')"/></svg>))
  gradient_paints(doc.drawing).first.as(Garnet::Graphics::LinearGradient).x1.should eq(20_f32)
end

it "honors inline inherit and stop property defaults in definition styles" do
  doc = Garnet::SVG::Document.parse(%(<svg color="blue" stop-color="red"><defs><linearGradient id="p" color="red" style="color:inherit"><stop stop-color="currentColor"/><stop offset="1" stop-color="inherit"/></linearGradient></defs><rect width="10" height="10" fill="url(#p)"/></svg>))
  paint = gradient_paints(doc.drawing).first.as(Garnet::Graphics::LinearGradient)
  paint.stops.first.color.blue.should eq(1_f32)
  paint.stops.last.color.red.should eq(0_f32)
end

it "bounds repeated gradient expansion and suppresses zero-area object paints" do
  source = %(<svg><defs><linearGradient id="p"><stop/><stop offset="1" stop-color="white"/></linearGradient></defs><rect width="4" height="4" fill="url(#p)"/><rect width="4" height="4" fill="url(#p)"/></svg>)
  expect_raises(ArgumentError, "limit") { Garnet::SVG::Document.parse(source, max_elements: 8) }
  document = Garnet::SVG::Document.parse(%(<svg><defs><linearGradient id="p"><stop/><stop offset="1" stop-color="white"/></linearGradient></defs><path d="M0 0H10" fill="none" stroke="url(#p)"/></svg>))
  gradient_paints(document.drawing).should be_empty
end
