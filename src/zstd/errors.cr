module Zstd
  class Error < Exception
  end

  class CorruptionError < Error
  end

  class UnsupportedError < Error
  end

  class LimitError < Error
  end
end
