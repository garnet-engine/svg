module Garnet::SVG
  # Base class for errors specific to `garnet-svg`.
  #
  # Invalid or unsupported SVG input is the caller's argument, so parsing
  # raises `ArgumentError` (or its `ParseError` subclass) by contract.
  class Error < Garnet::Error
  end

  # Raised by `SVG.parse_path` for malformed path data at byte `#offset`.
  class ParseError < ArgumentError
    getter offset : Int32

    def initialize(message : String, @offset)
      super("#{message} at byte #{offset}")
    end
  end

  def self.parse_path(data : String, max_segments : Int32 = 65_536, max_bytes : Int32 = 1_048_576) : Vector::Path
    raise ArgumentError.new("Parser limits must be positive") unless max_segments > 0 && max_bytes > 0
    raise ParseError.new("Path data exceeds byte limit", 0) if data.bytesize > max_bytes
    PathParser.new(data, max_segments).parse
  end

  # Consumes ASCII SVG path syntax directly, without allocating a token list.
  # The returned path owns geometry only, not the source string or parser state.
  private class PathParser
    @offset = 0
    @segments = 0
    @builder = Vector::Path::Builder.new
    @point : Vector::Point = {0.0, 0.0}
    @start : Vector::Point = {0.0, 0.0}
    @control : Vector::Point? = nil
    @previous = '\0'
    @command : Char? = nil
    @argument_started = false
    @started = false

    def initialize(@data : String, @max_segments : Int32)
    end

    def parse : Vector::Path
      loop do
        whitespace
        break unless byte = peek
        if letter?(byte)
          @command = byte.chr
          @offset += 1
          @argument_started = false
        end
        command = @command || fault("Expected a path command")
        upper = command.upcase
        relative = command.lowercase?
        fault("Path must begin with moveto") unless @started || upper == 'M'
        @segments += 1
        fault("Path exceeds segment limit") if @segments > @max_segments
        control = nil.as(Vector::Point?)
        case upper
        when 'M'
          @point = point(relative)
          @start = @point
          @builder.move_to(*@point)
          @started = true
          @command = relative ? 'l' : 'L'
        when 'L'
          @point = point(relative)
          @builder.line_to(*@point)
        when 'H'
          x = number
          @point = {relative ? @point[0] + x : x, @point[1]}
          @builder.line_to(*@point)
        when 'V'
          y = number
          @point = {@point[0], relative ? @point[1] + y : y}
          @builder.line_to(*@point)
        when 'C', 'S'
          first = upper == 'C' ? point(relative) : reflected('C', 'S')
          second = point(relative)
          endpoint = point(relative)
          @builder.curve_to(*first, *second, *endpoint)
          @point = endpoint
          control = second
        when 'Q', 'T'
          control = upper == 'Q' ? point(relative) : reflected('Q', 'T')
          endpoint = point(relative)
          @builder.quadratic_to(*control, *endpoint)
          @point = endpoint
        when 'A'
          rx, ry, rotation = number, number, number
          large, sweep = flag, flag
          endpoint = point(relative)
          @builder.svg_arc_to(rx, ry, rotation, large, sweep, *endpoint)
          @point = endpoint
        when 'Z'
          @builder.close
          @point = @start
          @command = nil
        else
          fault("Unknown path command #{command}")
        end
        @previous = upper
        @control = control
      end
      @builder.finish
    rescue error : ParseError
      raise error
    rescue error : ArgumentError
      fault(error.message || "Invalid path geometry")
    end

    private def reflected(first : Char, second : Char) : Vector::Point
      if (@previous == first || @previous == second) && (control = @control)
        {2*@point[0] - control[0], 2*@point[1] - control[1]}
      else
        @point
      end
    end

    private def point(relative : Bool) : Vector::Point
      x, y = number, number
      relative ? {@point[0] + x, @point[1] + y} : {x, y}
    end

    private def number : Float64
      separator
      start = @offset
      @offset += 1 if peek == 43 || peek == 45 # optional sign
      digits = consume_digits
      if peek == 46
        @offset += 1
        digits += consume_digits
      end
      fault("Expected a number") if digits == 0
      if peek == 69 || peek == 101
        @offset += 1
        @offset += 1 if peek == 43 || peek == 45
        fault("Expected exponent digits") if consume_digits == 0
      end
      value = @data.byte_slice(start, @offset - start).to_f64?
      fault("Number is outside finite Float64 range") unless value && value.finite?
      value
    end

    private def flag : Bool
      separator
      value = peek
      fault("Arc flag must be 0 or 1") unless value == 48 || value == 49
      @offset += 1
      value == 49
    end

    private def separator
      whitespace
      if @argument_started && peek == 44
        @offset += 1
        whitespace
      end
      @argument_started = true
    end

    private def consume_digits : Int32
      start = @offset
      while byte = peek
        break unless 48 <= byte <= 57
        @offset += 1
      end
      @offset - start
    end

    private def whitespace
      while byte = peek
        break unless byte == 9 || byte == 10 || byte == 13 || byte == 32
        @offset += 1
      end
    end

    private def letter?(byte : UInt8) : Bool
      (65 <= byte <= 90) || (97 <= byte <= 122)
    end

    private def peek : UInt8?
      @offset < @data.bytesize ? @data.byte_at(@offset) : nil
    end

    private def fault(message : String) : NoReturn
      raise ParseError.new(message, @offset)
    end
  end
end
