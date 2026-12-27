module Zstd
  # A parsed zstd dictionary (RFC 8878 section 5).
  #
  # Two forms exist:
  #
  # * **Formatted dictionaries** start with magic `0xEC30A437`
  #   (little-endian bytes `37 A4 30 EC`), followed by a 32-bit
  #   dictionary ID, a Huffman tree description for the literals
  #   entropy table, three FSE table descriptions (in the order
  #   offsets, match lengths, literal lengths), three repeat offsets
  #   (little-endian `UInt32`), and finally the dictionary content,
  #   which is match history preceding every frame's output. Such
  #   dictionaries are usually produced by `zstd --train`.
  # * **Raw-content dictionaries** (issue #23) are any other bytes:
  #   pure history with dictionary ID 0 and no entropy tables.
  #
  # Decoders accept both forms through the usual `dictionary:` option.
  # For a formatted dictionary the entropy tables and repeat offsets
  # seed each frame's decoder state (repeat-mode sequence tables,
  # treeless Huffman literals, and the initial repeat offsets), and
  # the content seeds match history; the entropy section is never
  # emitted as output. Frame dictionary-ID validation follows
  # libzstd: a frame declaring a nonzero ID must be supplied a
  # formatted dictionary with the same ID (otherwise
  # `CorruptionError`); a frame with an absent or zero ID may use any
  # supplied dictionary (raw or formatted). Encoders use only the
  # content as history and, for formatted dictionaries, emit the
  # dictionary ID in the frame header; frames they produce never rely
  # on the dictionary's entropy tables (see `Encoder`).
  class Dictionary
    # Magic number at the start of every formatted dictionary
    # (`0xEC30A437`, stored little-endian).
    MAGIC = 0xEC30A437_u32

    # Dictionary ID (0 for raw-content dictionaries).
    getter id : UInt32
    # Dictionary content: the match history preceding frame output.
    # Policy: the same `Bytes` object is returned; treat as read-only.
    getter content : Bytes
    # Huffman literals table from a formatted dictionary, else nil.
    getter huffman_table : Huffman::DecodeTable?
    # FSE literals-length table from a formatted dictionary, else nil.
    getter ll_table : FSE::DecodeTable?
    # FSE match-length table from a formatted dictionary, else nil.
    getter ml_table : FSE::DecodeTable?
    # FSE offset table from a formatted dictionary, else nil.
    getter of_table : FSE::DecodeTable?
    # Initial repeat offsets {r1, r2, r3} from a formatted
    # dictionary, else the RFC defaults {1, 4, 8}.
    getter repeat_offsets : {UInt32, UInt32, UInt32}
    # The original dictionary bytes exactly as supplied.
    getter bytes : Bytes

    @huffman_table : Huffman::DecodeTable?
    @ll_table : FSE::DecodeTable?
    @ml_table : FSE::DecodeTable?
    @of_table : FSE::DecodeTable?

    def initialize(@id : UInt32, @content : Bytes, @bytes : Bytes,
                   formatted : Bool,
                   @huffman_table : Huffman::DecodeTable? = nil,
                   @ll_table : FSE::DecodeTable? = nil,
                   @ml_table : FSE::DecodeTable? = nil,
                   @of_table : FSE::DecodeTable? = nil,
                   @repeat_offsets : {UInt32, UInt32, UInt32} = {1_u32, 4_u32, 8_u32})
      @formatted = formatted
    end

    # True when these bytes were a formatted (`0xEC30A437`) dictionary.
    def formatted? : Bool
      @formatted
    end

    # True when these bytes were a raw-content dictionary (ID 0, no
    # entropy tables; the bytes themselves are the history).
    def raw? : Bool
      !@formatted
    end

    # True when the dictionary carries a nonzero ID.
    def id? : Bool
      @id != 0
    end

    # Parse *data* as a dictionary. Bytes starting with the formatted
    # magic are parsed strictly (truncation or malformed entropy
    # tables raise `CorruptionError`); anything else is a raw-content
    # dictionary whose content is *data* itself. `nil` and empty
    # inputs yield a nil result (no dictionary), matching the
    # existing `dictionary: Bytes?` semantics.
    def self.parse(data : Bytes?) : Dictionary?
      return if data.nil? || data.empty?
      parse_owned(data.dup)
    end

    # Parses *bytes* that are already an immutable, owned allocation
    # (for example another `Dictionary`'s `bytes`). Unlike `parse`,
    # this shares the backing store instead of copying it, so callers
    # must not expose a mutable caller slice here.
    def self.parse_owned(bytes : Bytes) : Dictionary?
      return if bytes.empty?
      if formatted_magic?(bytes)
        parse_formatted(bytes)
      else
        new(0_u32, bytes, bytes, false)
      end
    end

    # True when *data* starts with the formatted-dictionary magic.
    def self.formatted_magic?(data : Bytes) : Bool
      data.size >= 4 && Zstd.read_u32_le(data, 0) == MAGIC
    end

    # True when *data* is a formatted dictionary (magic present);
    # exposed for callers that want to sniff without parsing.
    def self.formatted?(data : Bytes?) : Bool
      return false if data.nil?
      formatted_magic?(data)
    end

    # The content portion of a formatted dictionary, or *data*
    # itself for a raw dictionary. Empty/nil input yields empty
    # bytes. Raises `CorruptionError` for a malformed formatted
    # dictionary.
    def self.content_bytes(data : Bytes?) : Bytes
      dict = parse(data)
      dict ? dict.content : Bytes.empty
    end

    # Validate a parsed frame header's dictionary ID against the
    # supplied dictionary, following libzstd (RFC 8878 section 5):
    #
    # * frame ID absent (`nil`) or 0: always allowed -- any supplied
    #   dictionary (raw or formatted) is used, and so is no dictionary.
    # * frame ID nonzero: a formatted dictionary with exactly that ID
    #   must have been supplied. A supplied-but-wrong dictionary
    #   (raw, or formatted with a different/zero ID) raises
    #   `CorruptionError` ("dictionary ID mismatch"); no dictionary
    #   at all raises `UnsupportedError` ("missing dictionary ...")
    #   with the same message, preserving the pre-#24 error type for
    #   that case.
    def self.validate_frame_id(frame_id : UInt32?, dict : Dictionary?) : Nil
      return if frame_id.nil? || frame_id == 0
      fid = frame_id
      if dict.nil?
        # No dictionary at all: keep the pre-#24 error type so
        # existing callers matching `UnsupportedError` for
        # "nonzero dictionary id" frames keep working. A supplied
        # but wrong dictionary is corruption (below).
        raise UnsupportedError.new(
          "missing dictionary: frame requires dictionary id #{fid} " \
          "but no dictionary was supplied")
      end
      d = dict
      unless d.formatted? && d.id == fid
        if d.formatted?
          raise CorruptionError.new(
            "dictionary ID mismatch: frame requires dictionary id #{fid} " \
            "but supplied formatted dictionary has id #{d.id}")
        end
        raise CorruptionError.new(
          "dictionary ID mismatch: frame requires dictionary id #{fid} " \
          "but supplied dictionary is a raw-content dictionary (id 0)")
      end
      nil
    end

    private def self.parse_formatted(bytes : Bytes) : Dictionary
      if bytes.size < 8
        raise CorruptionError.new("truncated formatted dictionary id")
      end
      id = Zstd.read_u32_le(bytes, 4)
      # Formatted dictionaries with ID 0 are permitted by the format;
      # they behave like raw dictionaries for frame-ID validation but
      # still carry entropy tables (libzstd loads them as such).
      pos = 8
      if pos >= bytes.size
        raise CorruptionError.new("truncated formatted dictionary Huffman table")
      end
      huffman, consumed = Huffman.read_table(bytes, pos)
      if consumed <= 0 || pos + consumed > bytes.size
        raise CorruptionError.new("invalid formatted dictionary Huffman table size")
      end
      pos += consumed
      of_table, pos = read_fse(bytes, pos, 31, 8, "offset")
      ml_table, pos = read_fse(bytes, pos, 52, 9, "match length")
      ll_table, pos = read_fse(bytes, pos, 35, 9, "literals length")
      if pos + 12 > bytes.size
        raise CorruptionError.new("truncated formatted dictionary repeat offsets")
      end
      repeats = {Zstd.read_u32_le(bytes, pos),
                 Zstd.read_u32_le(bytes, pos + 4),
                 Zstd.read_u32_le(bytes, pos + 8)}
      pos += 12
      # View into the dictionary's owned immutable bytes; no second
      # copy of the content is needed.
      content = bytes[pos, bytes.size - pos]
      # Repeat offsets are match distances into the dictionary content
      # (RFC 8878 section 5): zero, values above the content size, and
      # values above Int32::MAX are malformed. Rejecting here keeps the
      # UInt32-to-Int32 narrowing in the encoders safe and surfaces
      # `CorruptionError` instead of arithmetic overflow.
      content_size = content.size.to_u64
      repeats.each_with_index do |repeat, i|
        if repeat == 0
          raise CorruptionError.new(
            "invalid formatted dictionary repeat offsets: offset #{i + 1} is zero")
        end
        if repeat.to_u64 > content_size
          raise CorruptionError.new(
            "invalid formatted dictionary repeat offsets: offset #{i + 1} " \
            "(#{repeat}) exceeds content size #{content_size}")
        end
      end
      new(id, content, bytes, true, huffman, ll_table, ml_table,
        of_table, repeats)
    end

    private def self.read_fse(bytes : Bytes, pos : Int32, max_symbol : Int32,
                              max_accuracy_log : Int32,
                              kind : String) : {FSE::DecodeTable, Int32}
      if pos >= bytes.size
        raise CorruptionError.new("truncated formatted dictionary #{kind} FSE table")
      end
      slice = bytes[pos, bytes.size - pos]
      begin
        table, consumed = FSE.read_table_description(slice, max_symbol,
          max_accuracy_log)
      rescue ex : CorruptionError
        raise CorruptionError.new(
          "invalid formatted dictionary #{kind} FSE table: #{ex.message}")
      end
      if consumed <= 0 || consumed > slice.size
        raise CorruptionError.new("invalid formatted dictionary #{kind} FSE table size")
      end
      validate_fse(table, max_symbol, max_accuracy_log, kind)
      {table, pos + consumed}
    end

    private def self.validate_fse(table : FSE::DecodeTable, max_symbol : Int32,
                                  max_accuracy_log : Int32, kind : String) : Nil
      accuracy_log = table.accuracy_log
      if accuracy_log < 0 || accuracy_log > max_accuracy_log
        raise CorruptionError.new(
          "invalid formatted dictionary #{kind} FSE accuracy log #{accuracy_log}")
      end
      expected = 1 << accuracy_log
      if table.entries.size != expected
        raise CorruptionError.new("invalid formatted dictionary #{kind} FSE table size")
      end
      table.entries.each do |entry|
        if entry.symbol < 0 || entry.symbol > max_symbol
          raise CorruptionError.new(
            "invalid formatted dictionary #{kind} FSE symbol #{entry.symbol}")
        end
        if entry.nb_bits < 0 || entry.nb_bits > accuracy_log
          raise CorruptionError.new(
            "invalid formatted dictionary #{kind} FSE bit count")
        end
        if entry.baseline < 0 || entry.baseline >= expected
          raise CorruptionError.new(
            "invalid formatted dictionary #{kind} FSE baseline")
        end
      end
      nil
    end
  end
end
