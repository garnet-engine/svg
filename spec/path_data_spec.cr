require "spec"
require "../src/garnet-svg/path"

alias ParsedVector = Garnet::Vector

describe Garnet::SVG do
  it "parses relative/absolute lines, implicit moveto lines and closed subpaths" do
    path = Garnet::SVG.parse_path("m1 2 3 0h4v5H2V3l-1-1z m10 0 1 0")
    path.contours.first.should eq([{1.0, 2.0}, {4.0, 2.0}, {8.0, 2.0}, {8.0, 7.0}, {2.0, 7.0}, {2.0, 3.0}, {1.0, 2.0}])
    path.contours.last.should eq([{11.0, 2.0}, {12.0, 2.0}])
    Garnet::SVG.parse_path(" \t\r\n").contours.should be_empty
  end

  it "reads compact numbers, exponents and adjacent SVG arc flags" do
    Garnet::SVG.parse_path("M.5-.5L1e1+2.5e-1 20.5.5").contours.first.should eq([{0.5, -0.5}, {10.0, 0.25}, {20.5, 0.5}])
    actual = Garnet::SVG.parse_path("M0 0A5 5 0 0110 0a5 5 0 01-10 0z")
    expected = ParsedVector::Path.build do |p|
      p.move_to(0, 0); p.svg_arc_to(5, 5, 0, false, true, 10, 0)
      p.svg_arc_to(5, 5, 0, false, true, 0, 0); p.close
    end
    actual.contours.should eq(expected.contours)
  end

  it "reflects cubic/quadratic controls only after matching curve commands" do
    actual = Garnet::SVG.parse_path("M0 0c0 10 10 10 10 0s10-10 10 0q5 10 10 0t10 0L50 0T60 0S70 10 80 0")
    expected = ParsedVector::Path.build do |p|
      p.move_to(0, 0); p.curve_to(0, 10, 10, 10, 10, 0)
      p.curve_to(10, -10, 20, -10, 20, 0); p.quadratic_to(25, 10, 30, 0)
      p.quadratic_to(35, -10, 40, 0); p.line_to(50, 0)
      p.quadratic_to(50, 0, 60, 0); p.curve_to(60, 0, 70, 10, 80, 0)
    end
    actual.contours.should eq(expected.contours)
  end

  it "rejects malformed input with byte offsets instead of partial geometry" do
    ["L0 0", "M", "M0", "M,0 0", "M0,,0", "M0 0,", "M0 0,L1 1", "M0 0Z1 1", "M0 0L1e 2", "M0 0R1 1", "M0 0A1 1 0 2 0 1 1", "M0 0L1e999 0", "M0 0\u00a0L1 1"].each do |data|
      error = expect_raises(Garnet::SVG::ParseError) { Garnet::SVG.parse_path(data) }
      error.offset.should be >= 0
      error.offset.should be <= data.bytesize
    end
  end
end

it "supports repeated curve/arc groups and resets reflected controls at subpaths" do
  data = "M0 0 C0 1 1 1 1 0 1 -1 2 -1 2 0 S3 1 3 0 4 -1 4 0 Q5 1 6 0 7 -1 8 0 T10 0 12 0 Z m20 0 t2 0 s2 1 4 0"
  expected = ParsedVector::Path.build do |p|
    p.move_to(0, 0); p.curve_to(0, 1, 1, 1, 1, 0); p.curve_to(1, -1, 2, -1, 2, 0)
    p.curve_to(2, 1, 3, 1, 3, 0); p.curve_to(3, -1, 4, -1, 4, 0)
    p.quadratic_to(5, 1, 6, 0); p.quadratic_to(7, -1, 8, 0)
    p.quadratic_to(9, 1, 10, 0); p.quadratic_to(11, -1, 12, 0); p.close
    p.move_to(20, 0); p.quadratic_to(20, 0, 22, 0); p.curve_to(22, 0, 24, 1, 26, 0)
  end
  Garnet::SVG.parse_path(data).contours.should eq(expected.contours)
  Garnet::SVG.parse_path("M0 0A5 5 0 0110 0 5 5 0 010 0").contours.first.last.should eq({0.0, 0.0})
end

it "bounds parser work and isolates results across parses" do
  first = Garnet::SVG.parse_path("M1 2L3 4")
  Garnet::SVG.parse_path("M9 8L7 6")
  first.contours.first.should eq([{1.0, 2.0}, {3.0, 4.0}])
  expect_raises(Garnet::SVG::ParseError, "segment limit") { Garnet::SVG.parse_path("M0 0 1 1", max_segments: 1) }
  expect_raises(Garnet::SVG::ParseError, "byte limit") { Garnet::SVG.parse_path("M0 0", max_bytes: 2) }
  expect_raises(ArgumentError) { Garnet::SVG.parse_path("", max_segments: 0) }
  error = expect_raises(Garnet::SVG::ParseError) { Garnet::SVG.parse_path("M0 0L?") }
  error.offset.should eq(5)
  expect_raises(Garnet::SVG::ParseError) { Garnet::SVG.parse_path("M1e308 0l1e308 0") }
end

it "roots svg errors in Garnet::Error" do
  Garnet::SVG::Error.new.should be_a(Garnet::Error)
  Garnet::SVG::ParseError.new("bad", 0).should be_a(ArgumentError)
end
