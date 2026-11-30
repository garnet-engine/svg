require "spec"
require "../src/garnet-svg"

it "loads basic SVG documents into immutable drawings with intrinsic targets" do
  doc = Garnet::SVG::Document.parse(%(<svg xmlns="http://www.w3.org/2000/svg" width="40" height="20" viewBox="0 0 20 20"><g fill="#f00" transform="translate(2 3)"><rect width="8" height="6"/><circle cx="10" cy="10" r="3"/></g></svg>))
  doc.target.width.should eq(40)
  doc.target.height.should eq(20)
  doc.drawing.should be_a(Garnet::Graphics::Drawing)
end

it "computes SVG transform lists in order, including pivots, skew and matrices" do
  transform = Garnet::SVG.parse_transform("translate(10,20)scale(2 3)rotate(90)")
  point = transform.transform(1_f32, 0_f32)
  point[0].should be_close(10, 0.0001)
  point[1].should be_close(23, 0.0001)
  Garnet::SVG.parse_transform("rotate(90 10 20)").transform(10_f32, 20_f32).should eq({10_f32, 20_f32})
  point = Garnet::SVG.parse_transform("matrix(1 0 0 1 3 4)skewX(45)").transform(0_f32, 1_f32)
  point[0].should be_close(4, 0.0001)
  point[1].should be_close(5, 0.0001)
  expect_raises(ArgumentError) { Garnet::SVG.parse_transform("scale(1,)junk") }
end

it "rejects unsupported rendering features and XML entity definitions" do
  ["<svg><text>Hello</text></svg>", %(<svg><rect width="2" height="2" fill="url(#paint)"/></svg>),
   %(<svg><g filter="url(#blur)"/></svg>), %(<svg><style>rect { fill: red }</style></svg>),
   %(<svg><rect width="20%" height="2"/></svg>), %(<svg viewBox="0 0 0 2"/>),
   %(<!DOCTYPE svg [<!ENTITY x "hello">]><svg>&x;</svg>), "<svg><g></svg>"].each do |source|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(source) }
  end
end

it "supports primitive shapes and bounds document parsing" do
  doc = Garnet::SVG::Document.parse(%(<svg viewBox="0 0 32 16"><rect x="1" y="1" width="8" height="6" rx="3" ry="2"/><ellipse cx="16" cy="8" rx="4" ry="2"/><line x1="1" y1="10" x2="8" y2="10" stroke="red"/><polyline points="20,2 24,8 28,2"/><polygon points="20,10 24,14 28,10"/></svg>))
  doc.width.should eq(32_f32)
  doc.height.should eq(16_f32)
  expect_raises(ArgumentError, "byte limit") { Garnet::SVG::Document.parse("<svg/>", max_bytes: 2) }
  expect_raises(ArgumentError, "limit") { Garnet::SVG::Document.parse("<svg><g><g/></g></svg>", max_depth: 1) }
  expect_raises(ArgumentError, "limit") { Garnet::SVG::Document.parse("<svg><g/></svg>", max_elements: 1) }
  expect_raises(ArgumentError) { Garnet::SVG::Document.parse(%(<?xml-stylesheet href="style.css"?><svg/>)) }
  expect_raises(ArgumentError) { Garnet::SVG::Document.parse(%(<svg xmlns:p="urn:other"><rect p:fill="red"/></svg>)) }
  Garnet::SVG.solid_color("#808080").not_nil!.red.should be_close(0.21586, 0.0001)
end
