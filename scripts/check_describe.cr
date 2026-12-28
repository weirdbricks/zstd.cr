#!/usr/bin/env crystal
# Scans spec/*_spec.cr for duplicate `describe` names. Minitest's
# generated spec classes are named after `describe` strings, so two
# identical names silently reopen/merge one class instead of failing to
# compile (duplicate `it` names do raise, duplicate `describe` names do
# not). Run directly (`crystal run scripts/check_describe.cr`) or from
# pre-commit / CI.
module DescribeNameCheck
  def self.normalize_argument(argument : String) : String
    arg = argument.strip
    if arg.size >= 2 && arg.starts_with?('"') && arg.ends_with?('"')
      arg = arg[1...-1]
      arg = arg.gsub("\\\"", "\"").gsub("\\\\", "\\")
    end
    arg
  end

  def self.describe_name(line : String) : String?
    stripped = line.lstrip
    return if stripped.starts_with?('#')
    unless stripped.starts_with?("describe ") || stripped.starts_with?("describe(")
      return
    end
    rest = stripped["describe".size..].lstrip
    if rest.starts_with?('(')
      rest = rest[1..]
      close = rest.rindex(')')
      return unless close
      argument = rest[0...close]
    else
      # Strip the block opener `do` (with optional trailing comment).
      do_index = rest.rindex(/ do(?:\s|$)/)
      return unless do_index
      argument = rest[0...do_index]
    end
    name = normalize_argument(argument)
    name.empty? ? nil : name
  end

  def self.describe_occurrences(root : String) : Hash(String, Array(String))
    occurrences = Hash(String, Array(String)).new { |hash, key| hash[key] = [] of String }
    Dir.glob(File.join(root, "spec", "*_spec.cr")).sort.each do |path|
      relative = path.lchop(root.ends_with?('/') ? root : "#{root}/")
      File.read_lines(path).each_with_index do |line, index|
        if name = describe_name(line)
          occurrences[name] << "#{relative}:#{index + 1}"
        end
      end
    end
    occurrences
  end

  def self.duplicates(root : String = ".") : Array(String)
    messages = [] of String
    describe_occurrences(root).each do |name, locations|
      next if locations.size < 2
      messages << "duplicate describe name \"#{name}\": #{locations.join(", ")}"
    end
    messages.sort!
    messages
  end

  def self.check(root : String = ".", io : IO = STDOUT) : Bool
    messages = duplicates(root)
    messages.each { |message| io.puts "describe check: #{message}" }
    messages.empty?
  end
end

# `pre-commit` requires this file as a library and sets the guard so the
# check runs on its staged snapshot instead of the working tree.
unless ENV["ZSTD_DESCRIBE_CHECK_LIB"]? == "1"
  root = ARGV.first? || "."
  exit(DescribeNameCheck.check(root) ? 0 : 1)
end
