require "garnet-content"
require "./garnet-svg/path"
require "./garnet-svg/values"
require "./garnet-svg/document"
require "./garnet-svg/gradients"
require "./garnet-svg/patterns"
require "./garnet-svg/filters"
require "./garnet-svg/effects"

Garnet::Content::Importer.register(
  Garnet::Content::Importer.loader("svg", [".svg"], Garnet::SVG::Document))
