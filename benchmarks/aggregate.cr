#!/usr/bin/env crystal
# Aggregate CSV outputs from bench_zstd_cr.cr and bench_didactic_drunk.cr
# (and optionally bench_didactic_drunk_prealloc.cr) into a Markdown report.
#
# Usage: crystal run benchmarks/aggregate.cr -- DIR [--out FILE]
#
# Expected file names in DIR: ours_*.csv, drunk_*.csv, optionally
# drunk_prealloc_*.csv. For each (level, pattern, size) cell the minimum
# compress/decompress time across all rows/files is used, matching the
# min-of-runs methodology of the harnesses.
require "./support"

struct Sample
  getter compressed : Int64
  getter compress_ms : Float64
  getter decompress_ms : Float64

  def initialize(@compressed : Int64, @compress_ms : Float64, @decompress_ms : Float64)
  end
end

module BenchmarkReport
  alias Key = Tuple(Int32, String, Int64)
  alias Table = Hash(Key, Sample)

  def self.parse_args(args : Array(String)) : Tuple(String, String?)
    dir = "."
    out_path : String? = nil
    i = 0
    while i < args.size
      case args[i]
      when "--out"
        i += 1
        raise ArgumentError.new("--out needs a value") unless i < args.size
        out_path = args[i]
      when "--help", "-h"
        puts "usage: aggregate.cr [DIR] [--out FILE]"
        exit 0
      else
        if args[i].starts_with?("-")
          raise ArgumentError.new("unknown argument #{args[i]}")
        end
        dir = args[i]
      end
      i += 1
    end
    {dir, out_path}
  end

  def self.load_lib(dir : String, prefix : String, lib_name : String) : Table
    data = Table.new
    files = Dir.glob(File.join(dir, "#{prefix}_*.csv")).sort
    files.each do |path|
      lines = File.read_lines(path)
      next if lines.empty?
      lines.skip(1).each do |line|
        next if line.strip.empty?
        cols = line.split(',')
        unless cols.size == 8
          raise "malformed row in #{path}: #{line}"
        end
        next unless cols[0] == lib_name
        level = cols[1].to_i
        pattern = cols[2]
        size = cols[3].to_i64
        compressed = cols[4].to_i64
        compress_ms = cols[5].to_f
        decompress_ms = cols[6].to_f
        status = cols[7]
        key = {level, pattern, size}
        raise "benchmark failed for #{key} in #{path}: #{status}" unless status == "ok"
        if previous = data[key]?
          unless previous.compressed == compressed
            raise "inconsistent compressed size for #{key} in #{path}: " \
                  "#{previous.compressed} vs #{compressed}"
          end
          c_ms = previous.compress_ms < compress_ms ? previous.compress_ms : compress_ms
          d_ms = previous.decompress_ms < decompress_ms ? previous.decompress_ms : decompress_ms
          data[key] = Sample.new(compressed, c_ms, d_ms)
        else
          data[key] = Sample.new(compressed, compress_ms, decompress_ms)
        end
      end
    end
    data
  end

  def self.mbps(size : Int64, ms : Float64) : Float64
    return 0.0 if ms <= 0.0
    (size / 1_048_576.0) / (ms / 1000.0)
  end

  def self.patterns_for(keys : Array(Key)) : Array(String)
    present = keys.map { |key| key[1] }
    present.uniq!
    ordered = ZstdBenchmark::PATTERNS.select { |pattern| present.includes?(pattern) }
    extras = present - ZstdBenchmark::PATTERNS
    extras.sort!
    extras.each { |pattern| ordered << pattern }
    ordered
  end

  def self.geomean_ratio(ours : Table, drunk : Table, level : Int32) : Tuple(Float64, Float64, Int32)
    c_log = 0.0
    d_log = 0.0
    count = 0
    ours.each do |key, osamp|
      next unless key[0] == level
      next unless dsamp = drunk[key]?
      c_log += Math.log(osamp.compress_ms / dsamp.compress_ms)
      d_log += Math.log(osamp.decompress_ms / dsamp.decompress_ms)
      count += 1
    end
    return {0.0, 0.0, 0} if count == 0
    {Math.exp(c_log / count), Math.exp(d_log / count), count}
  end

  def self.append_headline(lines : Array(String), ours : Table, drunk : Table) : Nil
    headline_key = {3, "text-like", 16_777_216_i64}
    return unless ours.has_key?(headline_key) && drunk.has_key?(headline_key)
    lines << ""
    lines << "## Headline (level 3, 16 MiB)"
    lines << ""
    lines << "| pattern | size ours / drunk (bytes) | compress MB/s ours / drunk | decompress MB/s ours / drunk |"
    lines << "| --- | --- | --- | --- |"
    keys = ours.keys.select do |key|
      key[0] == 3 && key[2] == 16_777_216_i64 && drunk.has_key?(key)
    end
    patterns_for(keys).each do |pattern|
      key = {3, pattern, 16_777_216_i64}
      osamp = ours[key]
      dsamp = drunk[key]
      lines << "| #{pattern} | #{osamp.compressed} / #{dsamp.compressed} | " \
               "#{mbps(key[2], osamp.compress_ms).round(1)} / " \
               "#{mbps(key[2], dsamp.compress_ms).round(1)} | " \
               "#{mbps(key[2], osamp.decompress_ms).round(1)} / " \
               "#{mbps(key[2], dsamp.decompress_ms).round(1)} |"
    end
  end

  def self.levels_for(ours : Table, drunk : Table) : Array(Int32)
    levels = ours.keys.map { |key| key[0] } + drunk.keys.map { |key| key[0] }
    levels.uniq!
    levels.sort!
    levels
  end

  def self.append_ratio_summary(lines : Array(String), ours : Table, drunk : Table, levels : Array(Int32)) : Nil
    return if levels.empty?
    lines << ""
    lines << "## Speed ratio summary"
    lines << ""
    lines << "Geomean time ratio zstd.cr/didactic-drunk across all common cells per " \
             "level (>1 means zstd.cr is slower)."
    lines << ""
    levels.each do |level|
      c_ratio, d_ratio, count = geomean_ratio(ours, drunk, level)
      next if count == 0
      lines << "- Level #{level} (#{count} cells): compress #{c_ratio.round(2)}x, " \
               "decompress #{d_ratio.round(2)}x"
    end
  end

  def self.append_prealloc(lines : Array(String), ours : Table, prealloc : Table) : Nil
    return if prealloc.empty?
    lines << ""
    lines << "## didactic-drunk with preallocated reusable output buffers"
    lines << ""
    lines << "Measures libzstd without per-call output allocation (zstd.cr's current " \
             "Bytes-returning API cannot reuse output buffers)."
    lines << ""
    lines << "| level | pattern | size | zstd.cr c MB/s | prealloc c MB/s | zstd.cr d MB/s | prealloc d MB/s |"
    lines << "| --- | --- | --- | --- | --- | --- | --- |"
    pkeys = prealloc.keys
    pkeys.sort_by! { |key| {key[0], key[1], key[2]} }
    pkeys.each do |key|
      psamp = prealloc[key]
      osamp = ours[key]?
      oc = osamp ? mbps(key[2], osamp.compress_ms).round(1).to_s : "-"
      od = osamp ? mbps(key[2], osamp.decompress_ms).round(1).to_s : "-"
      lines << "| #{key[0]} | #{key[1]} | #{key[2]} | #{oc} | " \
               "#{mbps(key[2], psamp.compress_ms).round(1)} | #{od} | " \
               "#{mbps(key[2], psamp.decompress_ms).round(1)} |"
    end
  end

  def self.append_multithreaded(lines : Array(String), ours : Table, mt : Table) : Nil
    return if mt.empty?
    lines << ""
    lines << "## Multithreaded zstd.cr"
    lines << ""
    lines << "Compress speed with the opt-in worker count (`ours-mt` CSV rows) " \
             "against the default single-threaded encoder; both use one standard frame."
    lines << ""
    lines << "| level | pattern | size | single c MB/s | mt c MB/s | speedup | single d MB/s | mt d MB/s |"
    lines << "| --- | --- | --- | --- | --- | --- | --- | --- |"
    keys = mt.keys.select { |key| ours.has_key?(key) }
    keys.sort_by! { |key| {key[0], key[1], key[2]} }
    keys.each do |key|
      osamp = ours[key]
      msamp = mt[key]
      oc = mbps(key[2], osamp.compress_ms)
      mc = mbps(key[2], msamp.compress_ms)
      speedup = mc > 0 ? mc / oc : 0.0
      lines << "| #{key[0]} | #{key[1]} | #{key[2]} | #{oc.round(1)} | " \
               "#{mc.round(1)} | #{speedup.round(2)}x | " \
               "#{mbps(key[2], osamp.decompress_ms).round(1)} | " \
               "#{mbps(key[2], msamp.decompress_ms).round(1)} |"
    end
  end

  def self.append_level_table(lines : Array(String), ours : Table, drunk : Table, level : Int32) : Nil
    level_keys = ours.keys.select { |key| key[0] == level } +
                 drunk.keys.select { |key| key[0] == level }
    level_keys.uniq!
    common = level_keys.select { |key| ours.has_key?(key) && drunk.has_key?(key) }
    return if common.empty?
    lines << ""
    lines << "### level #{level}"
    lines << ""
    lines << "| pattern | size | ours sz | drunk sz | ours c MB/s | drunk c MB/s | ours d MB/s | drunk d MB/s |"
    lines << "| --- | --- | --- | --- | --- | --- | --- | --- |"
    sizes = common.map { |key| key[2] }
    sizes.uniq!
    sizes.sort!
    patterns_for(common).each do |pattern|
      sizes.each do |size|
        key = {level, pattern, size}
        osamp = ours[key]?
        dsamp = drunk[key]?
        next unless osamp && dsamp
        lines << "| #{pattern} | #{size} | #{osamp.compressed} | #{dsamp.compressed} | " \
                 "#{mbps(size, osamp.compress_ms).round(1)} | " \
                 "#{mbps(size, dsamp.compress_ms).round(1)} | " \
                 "#{mbps(size, osamp.decompress_ms).round(1)} | " \
                 "#{mbps(size, dsamp.decompress_ms).round(1)} |"
      end
    end
  end

  def self.build_report(ours : Table, drunk : Table, prealloc : Table,
                        mt : Table = Table.new) : String
    lines = [] of String
    lines << "# zstd.cr (pure Crystal) vs didactic-drunk/zstd.cr (libzstd binding)"
    lines << ""
    lines << "Times are minimum compress/decompress milliseconds per cell across the " \
             "supplied CSV runs (best-of-reps after warmup); throughput is MiB/s."
    append_headline(lines, ours, drunk)
    levels = levels_for(ours, drunk)
    append_ratio_summary(lines, ours, drunk, levels)
    append_prealloc(lines, ours, prealloc)
    append_multithreaded(lines, ours, mt)
    unless levels.empty?
      lines << ""
      lines << "## Full level tables"
      levels.each { |level| append_level_table(lines, ours, drunk, level) }
    end
    lines << ""
    lines.join("\n")
  end

  def self.run(args : Array(String)) : Nil
    dir, out_path = parse_args(args)
    ours = load_lib(dir, "ours", "ours")
    drunk = load_lib(dir, "drunk", "drunk")
    prealloc = load_lib(dir, "drunk_prealloc", "drunk-prealloc")
    mt = load_lib(dir, "mt", "ours-mt")
    if ours.empty? && drunk.empty? && prealloc.empty? && mt.empty?
      raise "no benchmark CSV files found in #{dir}"
    end
    report = build_report(ours, drunk, prealloc, mt)
    if out_path
      File.write(out_path, report)
      puts "wrote #{out_path}"
    else
      puts report
    end
  end
end

begin
  BenchmarkReport.run(ARGV)
rescue ex
  STDERR.puts ex.message
  exit 1
end
