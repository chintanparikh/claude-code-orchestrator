# frozen_string_literal: true

module Orchestrator
  # Loads guidelines from the guidelines directory
  # Provides all guidelines to Claude - Claude decides what's relevant based on detected stack
  class GuidelinesLoader
    attr_reader :guidelines_dir, :logger

    def initialize(guidelines_dir = nil)
      config = Orchestrator.config
      # Prefer instance-local snapshot if it exists
      if guidelines_dir
        @guidelines_dir = guidelines_dir
      elsif config.instance_id && config.instance_guidelines_dir && File.directory?(config.instance_guidelines_dir)
        @guidelines_dir = config.instance_guidelines_dir
      else
        @guidelines_dir = config.guidelines_dir
      end
      @logger = Orchestrator.logger
    end

    # Load all guidelines as a formatted string for prompt injection
    # Claude will use what's relevant based on detected tech stack
    def load_all
      return "" unless guidelines_dir && File.directory?(guidelines_dir)

      files = Dir.glob(File.join(guidelines_dir, "**/*.md"))
      return "" if files.empty?

      logger.info("Loading #{files.count} guideline files...")

      parts = []
      files.each do |file|
        relative_path = file.sub(guidelines_dir + "/", "")
        content = File.read(file)

        # Skip empty files
        next if content.strip.empty?

        parts << format_guideline(relative_path, content)
      end

      parts.join("\n\n")
    end

    # Load guidelines and return as array of hashes (for more structured access)
    def load_as_array
      return [] unless guidelines_dir && File.directory?(guidelines_dir)

      files = Dir.glob(File.join(guidelines_dir, "**/*.md"))

      files.map do |file|
        relative_path = file.sub(guidelines_dir + "/", "")
        content = File.read(file)

        {
          path: relative_path,
          name: File.basename(file, ".md"),
          content: content,
          size: content.length
        }
      end.reject { |g| g[:content].strip.empty? }
    end

    # Get a summary of available guidelines (for display/logging)
    def summary
      return "No guidelines directory found" unless guidelines_dir && File.directory?(guidelines_dir)

      files = Dir.glob(File.join(guidelines_dir, "**/*.md"))
      return "No guideline files found" if files.empty?

      file_list = files.map do |f|
        name = f.sub(guidelines_dir + "/", "")
        size = File.size(f)
        "- #{name} (#{format_size(size)})"
      end

      "Guidelines (#{files.count} files):\n#{file_list.join("\n")}"
    end

    # Check if any guidelines exist
    def any?
      return false unless guidelines_dir && File.directory?(guidelines_dir)

      Dir.glob(File.join(guidelines_dir, "**/*.md")).any?
    end

    # Load guidelines with optional filtering by keyword
    # This is a convenience method - Claude does the real filtering
    def load_filtered(keywords: [])
      all = load_as_array
      return load_all if keywords.empty?

      relevant = all.select do |g|
        keywords.any? do |kw|
          g[:name].downcase.include?(kw.downcase) ||
            g[:path].downcase.include?(kw.downcase) ||
            g[:content].downcase.include?(kw.downcase)
        end
      end

      return load_all if relevant.empty? # Fall back to all if no matches

      relevant.map { |g| format_guideline(g[:path], g[:content]) }.join("\n\n")
    end

    private

    def format_guideline(path, content)
      <<~GUIDELINE
        ### Guideline: #{path}

        #{content}
      GUIDELINE
    end

    def format_size(bytes)
      if bytes < 1024
        "#{bytes}B"
      elsif bytes < 1024 * 1024
        "#{(bytes / 1024.0).round(1)}KB"
      else
        "#{(bytes / (1024.0 * 1024)).round(1)}MB"
      end
    end
  end
end
