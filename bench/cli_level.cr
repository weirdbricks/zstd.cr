# Shared zstd CLI argument formatting for the benchmark scripts.
module ZstdCliLevel
  # Negative zstd levels are acceleration levels: the CLI spells them
  # `--fast=N`, not `-N` (or the `--N` that plain interpolation produces).
  def self.flag(level : Int32) : String
    level < 0 ? "--fast=#{-level}" : "-#{level}"
  end
end
