module Radbas::Mail::IMAP
  # A message sequence number or UID set, such as `1:*` or `2,4:7`.
  #
  # ```
  # SequenceSet.new([1, 2, 3, 7]).to_s # => "1:3,7"
  # SequenceSet.new(5..).to_s          # => "5:*"
  # ```
  struct SequenceSet
    FORMAT = /\A(\d+|\*)(:(\d+|\*))?(,(\d+|\*)(:(\d+|\*))?)*\z/

    # The set in IMAP syntax.
    getter string : String

    # All messages: `1:*`.
    def self.all : self
      new("1:*")
    end

    def self.new(set : SequenceSet) : self
      set
    end

    # Parses and validates IMAP syntax.
    def initialize(@string : String)
      raise ArgumentError.new("Invalid sequence set: #{@string.inspect}") unless FORMAT.matches?(@string)
    end

    def initialize(number : Int)
      raise ArgumentError.new("Invalid sequence number: #{number}") unless number > 0
      @string = number.to_s
    end

    # An inclusive or exclusive range. An endless range ends at `*`.
    def initialize(range : Range)
      first = range.begin || raise ArgumentError.new("Sequence range needs a start")
      last = range.end
      if last.nil?
        @string = "#{first}:*"
        return
      end
      last -= 1 if range.excludes_end?
      raise ArgumentError.new("Empty sequence range: #{range}") if last < first
      @string = first == last ? first.to_s : "#{first}:#{last}"
    end

    # A list of numbers, compacted into ranges.
    def initialize(numbers : Enumerable(Int))
      sorted = numbers.to_a.sort.uniq!
      raise ArgumentError.new("Empty sequence set") if sorted.empty?
      raise ArgumentError.new("Invalid sequence number: #{sorted.first}") unless sorted.first > 0
      runs = sorted.chunk_while { |previous, number| number == previous + 1 }
      @string = runs.join(',') { |run| run.size == 1 ? run.first.to_s : "#{run.first}:#{run.last}" }
    end

    # The ranges in order of appearance. `*` is not allowed here.
    def ranges : Array(Range(UInt32, UInt32))
      @string.split(',').map do |part|
        first_text, _, last_text = part.partition(':')
        first = parse_number(first_text)
        last = last_text.empty? ? first : parse_number(last_text)
        first <= last ? first..last : last..first
      end
    end

    # Expands the set into numbers, keeping the order of the ranges.
    def to_a : Array(UInt32)
      ranges.flat_map(&.to_a)
    end

    def includes?(number : Int) : Bool
      ranges.any?(&.includes?(number))
    end

    def to_s(io : IO) : Nil
      io << @string
    end

    private def parse_number(text : String) : UInt32
      text.to_u32? || raise ArgumentError.new("Cannot expand #{@string.inspect}")
    end
  end
end
