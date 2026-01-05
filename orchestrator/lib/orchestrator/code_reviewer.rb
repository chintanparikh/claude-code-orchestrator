# frozen_string_literal: true

module Orchestrator
  # Per-feature code review during development
  # Runs as a hook after layer 4 (Integration) completes
  #
  # NOTE: The official Claude Code /code-review command is for PR reviews (uses gh CLI).
  # This class does inline code review during development using direct prompts.
  class CodeReviewer

    attr_reader :feature, :logger, :config, :workspace

    def initialize(feature:)
      @feature = feature
      @logger = Orchestrator.logger
      @config = Orchestrator.config
      @workspace = File.expand_path(@config.workspace)
    end

    # Run inline code review using direct prompts
    # (The official /code-review command is for PR reviews, not development)
    def review
      logger.info("🔍 Running code review for: #{feature["name"]}")

      feature_files = collect_feature_files
      if feature_files.empty?
        logger.detail("No files to review for #{feature["name"]}")
        return { success: true, skipped: true }
      end

      # Build detailed review prompt
      review_prompt = build_detailed_review_prompt(feature_files)

      # Call Claude directly (no skill)
      claude = Claude.new(timeout: 180)  # Uses default opus for thorough code review
      result = claude.call(review_prompt)

      parse_review_result(result)
    rescue StandardError => e
      logger.error("Code review failed: #{e.message}")
      { success: false, error: e.message }
    end

    private

    # Collect files created for this feature based on feature spec
    def collect_feature_files
      files = []
      spec_file = File.join(@config.memory_dir, "feature_specs", "#{feature["id"]}.md")

      if File.exist?(spec_file)
        spec = File.read(spec_file)

        # Extract file paths from spec
        # Patterns: `path/to/file.rb` or path/to/file.rb |
        spec.scan(/`([^`]+\.(rb|tsx?|jsx?|graphql))`/).flatten.each do |path|
          full_path = File.join(@workspace, path)
          files << path if File.exist?(full_path)
        end

        spec.scan(/^(\S+\.(rb|tsx?|jsx?))\s*\|/m).flatten.each do |path|
          full_path = File.join(@workspace, path)
          files << path if File.exist?(full_path)
        end
      end

      files.uniq.take(20)  # Limit to 20 files per review
    end

    def build_detailed_review_prompt(files)
      file_contents = files.map do |path|
        full_path = File.join(@workspace, path)
        content = File.read(full_path)
        "=== #{path} ===\n```\n#{content}\n```"
      end.join("\n\n")

      <<~PROMPT
        You are a senior code reviewer. Review the following code for feature: #{feature["name"]}

        Feature Description: #{feature["description"]}

        FILES TO REVIEW:
        #{file_contents}

        Provide a structured code review covering:

        ## Critical Issues (must fix)
        - Security vulnerabilities
        - Bugs that would cause failures
        - Data integrity issues

        ## Important Issues (should fix)
        - Performance problems
        - Missing error handling
        - Code that doesn't match spec

        ## Suggestions (nice to have)
        - Code style improvements
        - Refactoring opportunities
        - Better patterns to use

        ## Summary
        - Overall assessment (PASS/NEEDS_CHANGES/FAIL)
        - Key files that need attention

        Be specific with file paths and line numbers where applicable.
      PROMPT
    end

    def parse_review_result(result)
      # Extract assessment from result
      assessment = if result =~ /FAIL|Critical Issues.*?-\s+\S/mi
                     :fail
                   elsif result =~ /NEEDS_CHANGES|Important Issues.*?-\s+\S/mi
                     :needs_changes
                   else
                     :pass
                   end

      # Extract issues count
      critical_count = result.scan(/^[-*]\s+.*(?:security|bug|vulnerability|crash|error)/i).count
      important_count = result.scan(/^[-*]\s+.*(?:missing|should|performance|handle)/i).count

      logger.info("Review result: #{assessment.to_s.upcase}")
      logger.detail("  Critical: #{critical_count}, Important: #{important_count}")

      # Log key findings
      if result =~ /## Critical Issues(.*?)(?=##|\z)/mi
        critical_section = ::Regexp.last_match(1).strip
        logger.warn("Critical issues found:\n#{critical_section.lines.take(5).join}") unless critical_section.empty?
      end

      {
        success: true,
        assessment: assessment,
        critical_issues: critical_count,
        important_issues: important_count,
        raw_result: result
      }
    end
  end
end
