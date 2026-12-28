#!/usr/bin/env crystal
# Pre-commit gate: no credential-shaped strings in the staged added lines,
# ameba must be clean and the compiler must print no warnings (deprecations
# included), over the whole repo, no exceptions. ameba does not see compiler
# warnings, so both run. Commits that touch no Crystal or shard files skip the
# Crystal gate. Enabled by `git config core.hooksPath .githooks`.
require "process"
require "file_utils"
ENV["ZSTD_DESCRIBE_CHECK_LIB"] = "1"
require "./check_describe"

SECRET_PATTERNS = /glpat-[A-Za-z0-9_-]{20,}|gh[pousr]_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|xox[baprs]-[A-Za-z0-9-]{10,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY-----/

def capture(command : String, args : Array(String)) : Tuple(String, Process::Status)
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(command, args, output: stdout, error: stderr)
  text = stdout.to_s
  text += stderr.to_s unless stderr.empty?
  {text, status}
end

def log_tail(text : String, count : Int32 = 40) : String
  lines = text.lines
  (lines.size > count ? lines[(lines.size - count)..] : lines).join("\n")
end

def parse_diff_path(line : String) : String
  raw = line[4..]? || return ""
  if raw.size >= 2 && raw.starts_with?('"') && raw.ends_with?('"')
    raw = raw[1...-1]
  end
  raw.lchop("b/")
end

def snapshot_glob(snapshot : String, pattern : String) : Array(String)
  prefix = snapshot.ends_with?('/') ? snapshot : "#{snapshot}/"
  paths = Dir.glob(File.join(snapshot, pattern))
    .select(&.starts_with?(prefix))
    .map(&.lchop(prefix))
  paths.sort!
end

# The cross-library benchmark harnesses under benchmarks/ optionally require a
# git-ignored vendor checkout. Skip only those whose vendored require is absent.
def optional_vendor_missing?(path : String) : Bool
  File.read(path).each_line do |line|
    match = line.match(/^\s*require\s+"(\.\/vendor\/[^"]+)"/)
    next unless match
    target = File.expand_path(match[1], File.dirname(path))
    target += ".cr" unless target.ends_with?(".cr")
    return true unless File.exists?(target)
  end
  false
end

def remove_snapshot(dir : String) : Nil
  ["lib", File.join("benchmarks", "vendor")].each do |relative|
    link = File.join(dir, relative)
    File.delete(link) if File.symlink?(link)
  end
  FileUtils.rm_rf(dir)
end

def create_snapshot : String
  dir = File.join(Dir.tempdir, "zstd-pre-commit-#{Process.pid}-#{Random.rand(1_000_000_000)}")
  Dir.mkdir_p(dir)
  prefix = dir.ends_with?('/') ? dir : "#{dir}/"
  output, status = capture("git", ["checkout-index", "--all", "--force", "--prefix=#{prefix}"])
  unless status.success?
    remove_snapshot(dir)
    STDERR.puts "pre-commit: could not materialize the staged snapshot"
    STDERR.puts log_tail(output) unless output.empty?
    exit 1
  end
  root = Dir.current
  lib_dir = File.join(root, "lib")
  File.symlink(lib_dir, File.join(dir, "lib")) if File.directory?(lib_dir)
  vendor = File.join(root, "benchmarks", "vendor")
  if File.directory?(vendor) && File.directory?(File.join(dir, "benchmarks"))
    File.symlink(vendor, File.join(dir, "benchmarks", "vendor"))
  end
  dir
end

def typecheck(snapshot : String, label : String, inputs : Array(String)) : Bool
  build_out = IO::Memory.new
  build_err = IO::Memory.new
  build_status = Process.run("crystal", [
    "build", "--no-codegen", "--warnings", "all", "--exclude-warnings", "lib",
    "--error-on-warnings",
  ] + inputs + ["-o", File::NULL], output: build_out, error: build_err, chdir: snapshot)
  return true if build_status.success?
  puts log_tail(build_out.to_s + build_err.to_s)
  STDERR.puts "pre-commit: the compiler reported warnings or errors for #{label}"
  false
end

root, root_status = capture("git", ["rev-parse", "--show-toplevel"])
unless root_status.success?
  STDERR.puts "pre-commit: not inside a git repository"
  exit 1
end
Dir.cd(root.strip)

diff, diff_status = capture("git", ["diff", "--cached", "--unified=0", "--diff-filter=ACMR"])
unless diff_status.success?
  STDERR.puts "pre-commit: could not read staged diff"
  exit 1
end

hits = [] of String
file = ""
diff.each_line do |line|
  if line.starts_with?("+++ ")
    file = parse_diff_path(line)
  elsif line.starts_with?("+")
    content = line[1..]? || ""
    if content.matches?(SECRET_PATTERNS)
      snippet = content.size > 120 ? content[0, 120] : content
      hits << "#{file}: #{snippet}"
    end
  end
end
unless hits.empty?
  hits.first(20).each { |hit| puts hit }
  STDERR.puts "pre-commit: staged changes look like they carry real credentials."
  STDERR.puts "pre-commit: redact the value (rotate it first if it is real); --no-verify is for documented false positives only."
  exit 1
end

names, names_status = capture("git", ["diff", "--cached", "--name-only", "--diff-filter=ACMR"])
unless names_status.success?
  STDERR.puts "pre-commit: could not list staged files"
  STDERR.puts log_tail(names) unless names.empty?
  exit 1
end
touches_crystal = names.lines.any? do |name|
  name.ends_with?(".cr") || name == "shard.yml" || name == "shard.lock" || name == ".ameba.yml" ||
    name.ends_with?("/shard.yml") || name.ends_with?("/shard.lock")
end
exit 0 unless touches_crystal

ameba = ENV.fetch("AMEBA", "ameba")
ameba_exe = Process.find_executable(ameba) || (File.exists?(ameba) ? ameba : nil)
if ameba_exe.nil?
  STDERR.puts "pre-commit: ameba not found (install it or set AMEBA=path)"
  exit 1
end

fail = false
stdout = IO::Memory.new
stderr = IO::Memory.new
status = Process.run(ameba_exe, ["--no-color"], output: stdout, error: stderr)
unless status.success?
  puts log_tail(stdout.to_s + stderr.to_s)
  STDERR.puts "pre-commit: ameba is not clean"
  fail = true
end

snapshot = create_snapshot
begin
  unless DescribeNameCheck.check(snapshot, STDERR)
    STDERR.puts "pre-commit: duplicate describe names are not allowed"
    fail = true
  end

  entries = ["src/zstd.cr", "spec/spec_helper.cr"]
  entries.concat(snapshot_glob(snapshot, "spec/*_spec.cr"))
  entries.concat(snapshot_glob(snapshot, "bench/*.cr"))
  entries.concat(snapshot_glob(snapshot, "benchmarks/*.cr"))
  entries.concat(snapshot_glob(snapshot, "scripts/*.cr"))
  entries.uniq!

  entries.each do |entry|
    path = File.join(snapshot, entry)
    next unless File.exists?(path)
    next if entry.starts_with?("benchmarks/") && optional_vendor_missing?(path)
    fail = true unless typecheck(snapshot, entry, [entry])
  end

  combined_specs = ["spec/spec_helper.cr"]
  combined_specs.concat(snapshot_glob(snapshot, "spec/*_spec.cr"))
  if combined_specs.any? { |entry| File.exists?(File.join(snapshot, entry)) }
    fail = true unless typecheck(snapshot, "the combined spec suite", combined_specs)
  end
ensure
  remove_snapshot(snapshot)
end

if fail
  STDERR.puts "pre-commit: fix every finding before committing (no exceptions)."
  exit 1
end
exit 0
