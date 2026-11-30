require "spec"
require "../src/garnet-svg"

private def svg_primitives(drawing : Garnet::Graphics::Drawing) : Array(Garnet::Graphics::PrimitiveOp)
  result = [] of Garnet::Graphics::PrimitiveOp
  drawing.each do |op|
    case op
    when Garnet::Graphics::PrimitiveOp then result << op
    when Garnet::Graphics::LayerOp     then result.concat(svg_primitives(op.content))
    end
  end
  result
end

it "expands forward SVG references with instance transforms and inherited paint" do
  doc = Garnet::SVG::Document.parse(%(<svg><use href="#tile" x="3" y="4" transform="scale(2)" fill="red"/><use href="#tile" x="20" fill="blue"/><defs fill="yellow"><g id="tile" transform="translate(1 2)"><rect width="4" height="4"/><rect x="5" width="4" height="4" fill="green"/></g></defs></svg>))
  ops = svg_primitives(doc.drawing)
  ops.size.should eq(4)
  ops[0].transform.transform(0_f32, 0_f32).should eq({8_f32, 12_f32})
  ops[2].transform.transform(0_f32, 0_f32).should eq({21_f32, 2_f32})
  ops[0].primitive.as(Garnet::Vector::Shape).paint.should eq(Garnet::SVG.solid_color("red"))
  ops[2].primitive.as(Garnet::Vector::Shape).paint.should eq(Garnet::SVG.solid_color("blue"))
end

it "supports nested SVG instances and legacy xlink with href precedence" do
  doc = Garnet::SVG::Document.parse(%(<svg xmlns:xlink="http://www.w3.org/1999/xlink"><defs><rect id="tile" width="3" height="3"/><use id="pair" xlink:href="#tile" x="2"/></defs><use href="#pair" xlink:href="#missing" x="5"/></svg>))
  ops = svg_primitives(doc.drawing)
  ops.size.should eq(1)
  ops[0].transform.transform(0_f32, 0_f32).should eq({7_f32, 0_f32})
end

it "rejects invalid SVG references and bounds definitions and expansion" do
  [%(<svg><use href="#missing"/></svg>),
   %(<svg><use href="other.svg#tile"/></svg>),
   %(<svg><g id="same"/><g id="same"/></svg>),
   %(<svg><defs><use id="a" href="#b"/><use id="b" href="#a"/></defs><use href="#a"/></svg>),
   %(<svg id="root"><use href="#root"/></svg>),
   %(<svg><defs id="definition"/><use href="#definition"/></svg>)].each do |source|
    expect_raises(ArgumentError) { Garnet::SVG::Document.parse(source) }
  end
  expect_raises(ArgumentError, "limit") do
    Garnet::SVG::Document.parse(%(<svg><defs><g><g/></g></defs></svg>), max_depth: 2)
  end
  expect_raises(ArgumentError, "limit") do
    Garnet::SVG::Document.parse(%(<svg><defs><g id="a"><rect/><rect/></g></defs><use href="#a"/><use href="#a"/></svg>), max_elements: 8)
  end
end
