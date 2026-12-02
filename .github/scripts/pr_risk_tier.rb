# Gives a pull request a risk tier (low, medium or high) from the paths it changes,
# for .github/workflows/set-pr-risk-tier.yml. A PR gets the highest tier of any file in it.
#
# The path lists are in pr_risk_tier.yml, next to this file:
# Low    ⇒ every changed file is on its low list; the workflow approves it, no review needed.
# High   ⇒ any file on one of its high lists.
# Medium ⇒ everything else, so a new path is medium until someone lists it.
#
# Gemfile.lock is low only on its own and only for patch and minor bumps of gems already
# in it; a new, removed or major-bumped gem makes it high.
require "yaml"

module PrRiskTier
  TIERS = %i[low medium high].freeze

  # low: patterns. high: the reason shown on the PR ⇒ patterns.
  Rules = Struct.new(:low, :high) do
    # Raises on a file of the wrong shape, so a broken edit stops the check
    # instead of quietly making every path medium.
    def self.load(path)
      data = YAML.safe_load_file(path)
      valid = data.is_a?(Hash) && data.keys.sort == %w[high low] && patterns?(data["low"]) &&
        data["high"].is_a?(Hash) && data["high"].all? { |reason, list| reason.is_a?(String) && patterns?(list) }
      raise ArgumentError, "#{File.basename(path)} needs `low` (patterns) and `high` (reason ⇒ patterns), all strings" unless valid

      new(data["low"], data["high"])
    end

    def self.patterns?(list)
      list.is_a?(Array) && list.any? && list.all?(String)
    end
  end

  RULES = Rules.load(File.join(__dir__, "pr_risk_tier.yml"))
  LOCKFILE = "Gemfile.lock".freeze
  LISTED = 20 # paths shown per tier in the report

  Finding = Struct.new(:tier, :path, :reason) do
    def to_s
      [("`#{path}`" if path), reason].compact.join(": ")
    end
  end

  Result = Struct.new(:findings) do
    def tier
      findings.map(&:tier).max_by { |tier| TIERS.index(tier) }
    end

    def to_markdown
      lines = ["**Risk tier: #{tier}**"]
      TIERS.reverse_each do |name|
        found = findings.select { |finding| finding.tier == name }
        next if found.empty?

        lines << "" << "#{name.to_s.capitalize} (#{found.size}):"
        lines.concat(found.first(LISTED).map { |finding| "- #{finding}" })
        lines << "- and #{found.size - LISTED} more" if found.size > LISTED
      end
      lines.join("\n")
    end
  end

  module_function

  # files: the pull request's files as the GitHub API lists them (filename, previous_filename).
  # expected_count: the PR's changed_files, to catch a truncated list.
  def check(files:, expected_count:, base_lock: nil, head_lock: nil)
    if files.size != expected_count
      return Result.new([Finding.new(:high, nil, "the file list is incomplete (#{files.size} of #{expected_count}), too large to classify")])
    end
    return Result.new([Finding.new(:medium, nil, "no changed files")]) if files.empty?

    # A rename counts on both sides: moving code into docs/ deletes code.
    paths = files.flat_map { |file| [file["filename"], file["previous_filename"]] }.compact.uniq
    Result.new(paths.map do |path|
      path == LOCKFILE ? lockfile_finding(paths.one?, base_lock, head_lock) : path_finding(path)
    end)
  end

  def path_finding(path)
    reason, = RULES.high.find { |_, patterns| matches?(patterns, path) }
    return Finding.new(:high, path, reason) if reason

    Finding.new(matches?(RULES.low, path) ? :low : :medium, path, nil)
  end

  def matches?(patterns, path)
    patterns.any? { |pattern| File.fnmatch?(pattern, path, File::FNM_PATHNAME | File::FNM_DOTMATCH | File::FNM_EXTGLOB) }
  end

  def lockfile_finding(alone, base_text, head_text)
    problems = lockfile_problems(base_text, head_text)
    return Finding.new(:high, LOCKFILE, "dependencies: #{problems.join('; ')}") if problems.any?
    return Finding.new(:low, LOCKFILE, "patch and minor gem bumps only") if alone

    Finding.new(:medium, LOCKFILE, "patch and minor gem bumps, low only when it is the only changed file")
  end

  def lockfile_problems(base_text, head_text)
    return ["could not be read"] if base_text.to_s.empty? || head_text.to_s.empty?

    base, head = Lockfile.new(base_text), Lockfile.new(head_text)
    problems = []
    problems << "changed outside its gem versions (sources, dependencies, platforms or Bundler)" if base.rest != head.rest
    (head.gems.keys - base.gems.keys).each { |gem| problems << "#{gem} added" }
    (base.gems.keys - head.gems.keys).each { |gem| problems << "#{gem} removed" }

    bumped = base.gems.select { |gem, version| head.gems.key?(gem) && head.gems[gem] != version }
    bumped.each do |gem, from|
      problem = bump_problem(from, head.gems[gem])
      problems << "#{gem} #{from} ⇒ #{head.gems[gem]} is #{problem}" if problem
    end

    # A new checksum must belong to a bumped gem.
    bumped_names = bumped.keys.map { |gem| gem.split.first }
    stray = (head.checksums - base.checksums).reject { |line| bumped_names.include?(line.split.first) }
    problems << "checksum changed without a version change: #{stray.map { |line| line.split.first }.uniq.join(', ')}" if stray.any?
    problems << "no gem version changed" if bumped.empty? && problems.empty?
    problems
  end

  # nil when the bump is a patch or minor one.
  def bump_problem(from, to)
    old, new = Gem::Version.new(from), Gem::Version.new(to)
    return "not an upgrade" unless new > old
    return "a prerelease" if new.prerelease?

    "a major bump" unless old.segments.first == new.segments.first
  rescue ArgumentError
    "an unreadable version"
  end

  # Gemfile.lock split into the gem versions from rubygems sources, the checksums, and the rest.
  # `rest` keeps every other line (git and path gems, remotes, platforms, dependencies, Bundler),
  # so any difference there is caught by comparing it.
  class Lockfile
    attr_reader :gems, :checksums, :rest

    def initialize(text)
      @gems = {}
      @checksums = []
      @rest = []
      section = nil
      text.each_line do |raw|
        line = raw.chomp
        section = line if line.match?(/\A\S/)
        if section == "GEM" && (match = line.match(/\A {4}(\S+) \((\S+)\)\z/))
          version, platform = match[2].split("-", 2)
          @gems[[match[1], platform].compact.join(" ")] = version
        elsif section == "GEM" && line.start_with?("      ")
          # a gem's own requirements follow from its version
        elsif section == "CHECKSUMS" && line.start_with?("  ")
          @checksums << line.strip
        else
          @rest << line
        end
      end
    end
  end
end

# Prints the report. In GitHub Actions it also sets the step output `tier`.
# Exits 2 when the check itself fails, which leaves that output unset.
if $PROGRAM_NAME == __FILE__
  require "json"

  files_path, expected_count, base_lock_path, head_lock_path = ARGV
  read = ->(path) { File.read(path) if path && File.exist?(path) }
  begin
    result = PrRiskTier.check(
      files: File.readlines(files_path).map { |line| JSON.parse(line) },
      expected_count: Integer(expected_count),
      base_lock: read.call(base_lock_path),
      head_lock: read.call(head_lock_path)
    )
  rescue StandardError => e
    warn "The risk tier check failed: #{e.class}"
    exit 2
  end
  puts result.to_markdown
  File.write(ENV["GITHUB_OUTPUT"], "tier=#{result.tier}\n", mode: "a") if ENV["GITHUB_OUTPUT"]
end
